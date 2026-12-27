import Compression
import CryptoKit
import Foundation

/// Wire representation only. The store, conflict detection and retries all see
/// ordinary TraceObjects regardless of which receiver sent the event.
@propertyWrapper
struct HookObjects: Codable {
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
        let p = try container.decode(Packed.self)
        guard p.version == 1, (1...2000).contains(p.count), p.ids.count == 24*p.count,
              (1...393216).contains(p.length), !p.fields.isEmpty else { throw AgentError.invalid }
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
        try container.encode(wrappedValue)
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
                return compression_stream_process(stream,Int32(COMPRESSION_STREAM_FINALIZE.rawValue)) == COMPRESSION_STATUS_END
                    && stream.pointee.src_size == 0 && stream.pointee.dst_size == 1
            }
        }
        guard valid else { throw AgentError.invalid }
        result.removeLast()
        return result
    }
}
