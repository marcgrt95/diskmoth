import Compression
import CryptoKit
import Foundation

/// Wire representation only. The store, conflict detection and retries all see
/// ordinary TraceObjects regardless of which receiver sent the event.
@propertyWrapper
struct HookObjects: Codable {
    struct Reference: Codable {
        let sample, sha256: String
        func load(_ db: AgentStore) throws -> [TraceObject] {
            let folder = db.directory.deletingLastPathComponent().appendingPathComponent("hooks-v3")
            guard sample.utf8.count == 55, sample.range(of:"^[0-9]{22}-[0-9a-f]{32}$",options:.regularExpression) != nil,
                  Archive.physical(folder) == folder.path else { throw AgentError.invalid }
            let dir = open(folder.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
            guard dir >= 0 else { throw AgentError.store }
            defer { close(dir) }
            var st = stat()
            guard fstat(dir,&st) == 0, st.st_uid == getuid(), st.st_mode & 0o777 == 0o700 else { throw AgentError.store }
            let fd = openat(dir,sample+".sample",O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
            guard fd >= 0 else { throw errno == ENOENT || errno == ELOOP ? AgentError.invalid : AgentError.store }
            defer { close(fd) }
            guard fstat(fd,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
                  st.st_uid == getuid(), st.st_mode & 0o777 == 0o600, (1...524288).contains(st.st_size),
                  let data = try FileHandle(fileDescriptor:fd,closeOnDealloc:false).read(upToCount:524289),
                  data.count == st.st_size, digestHex(SHA256.hash(data:data)) == sha256 else { throw AgentError.invalid }
            guard let value = try? JSONDecoder().decode(HookObjects.self,from:data),
                  value.reference == nil, !value.wrappedValue.isEmpty, value.wrappedValue.count <= 8192 else { throw AgentError.invalid }
            return value.wrappedValue
        }
    }
    private(set) var reference: Reference?
    let wrappedValue: [TraceObject]
    init(wrappedValue: [TraceObject]) { self.wrappedValue = wrappedValue }

    private struct Packed: Decodable {
        let version, count, length: Int
        let ids, fields, checksum: Data
    }
    private struct Columns: Decodable {
        let paths: [String]
        let blocks: [Int64]
        let flags: [UInt8]
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let legacy = try? container.decode([TraceObject].self) {
            wrappedValue = legacy
            return
        }
        if let ref = try? container.decode(Reference.self) {
            reference = ref
            wrappedValue = []
            return
        }
        let p = try container.decode(Packed.self)
        guard p.version == 1, (1...8192).contains(p.count), p.ids.count == 24*p.count,
              (1...1048576).contains(p.length), !p.fields.isEmpty else { throw AgentError.invalid }
        let raw = try Self.inflate(p.fields,length:p.length)
        var hash = SHA256()
        hash.update(data:p.ids)
        hash.update(data:raw)
        guard Data(hash.finalize()) == p.checksum else { throw AgentError.invalid }
        let c = try JSONDecoder().decode(Columns.self,from:raw)
        guard c.paths.count == p.count, c.blocks.count == p.count, c.flags.count == p.count,
              c.blocks.allSatisfy({ (0...(Int64(1)<<46)).contains($0) }),
              c.flags.allSatisfy({ $0 <= 2 }), Set(c.paths).count == p.count else { throw AgentError.invalid }
        let hex = Array("0123456789abcdef".utf8)
        var chars = [UInt8]()
        chars.reserveCapacity(p.ids.count*2)
        for byte in p.ids {
            chars.append(hex[Int(byte >> 4)])
            chars.append(hex[Int(byte & 15)])
        }
        func key(_ offset: Int) -> String {
            String(decoding:chars[offset..<(offset+24)],as:UTF8.self)
        }
        wrappedValue = (0..<p.count).map { i in
            TraceObject(path:c.paths[i],object:key(i*48),generation:key(i*48+24),
                        bytes:c.blocks[i]*512,declared:c.flags[i] == 1,stampOnly:c.flags[i] == 2 ? true:nil)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let reference { try container.encode(reference) } else { try container.encode(wrappedValue) }
    }

    // Raw DEFLATE, hard upper bound checked before allocation. An extra byte
    // distinguishes exact size from an expansion cut off at the declared length.
    private static func inflate(_ source: Data, length: Int) throws -> Data {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity:1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream,COMPRESSION_STREAM_DECODE,COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
            else { throw AgentError.invalid }
        defer { compression_stream_destroy(stream) }
        var result = Data(count:length+1)
        let valid = source.withUnsafeBytes { input in
            result.withUnsafeMutableBytes { output in
                stream.pointee.src_ptr = input.bindMemory(to:UInt8.self).baseAddress!
                stream.pointee.src_size = input.count
                stream.pointee.dst_ptr = output.bindMemory(to:UInt8.self).baseAddress!
                stream.pointee.dst_size = output.count
                // A large expansion may still have buffered output after all input was consumed.
                while true {
                    let before = (stream.pointee.src_size,stream.pointee.dst_size)
                    let status = compression_stream_process(stream,Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    if status == COMPRESSION_STATUS_END {
                        return stream.pointee.src_size == 0 && stream.pointee.dst_size == 1
                    }
                    guard status == COMPRESSION_STATUS_OK, stream.pointee.dst_size > 0,
                          before != (stream.pointee.src_size,stream.pointee.dst_size) else { return false }
                }
            }
        }
        guard valid else { throw AgentError.invalid }
        result.removeLast()
        return result
    }
}
