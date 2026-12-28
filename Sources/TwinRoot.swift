import CryptoKit
import Darwin
import Foundation

/// A place whose files may share blocks: every project, and every folder that ChatGPT keeps for a project.
/// The second kind has no registered tasks, so whoever works anywhere inside blocks the whole folder.
struct TwinRoot {
    let path, name: String
    let worktree: String?
    let open: Bool

    private static let chat = ProjectRoot.home+"/Documents/ChatGPT/"

    init?(_ input: String) {
        if let project = ProjectRoot(input) {
            path = project.path; name = project.name; worktree = project.worktree; open = false
            return
        }
        guard input.hasPrefix(Self.chat), let first = input.dropFirst(Self.chat.count).split(separator:"/",maxSplits:1).first else { return nil }
        name = String(first); path = Self.chat+name; worktree = nil; open = true
    }

    static func all() -> [String] {
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath:chat)) ?? []).sorted().map { chat+$0 }
        return ProjectRoot.all()+folders.filter { DirectoryStamp.read($0) != nil }
    }
}

/// Checksums of small files. The store of the tasks is limited to 64 MB, so tens of thousands of them live in
/// a file of their own. An entry only saves reading: before a swap both files are compared byte by byte.
final class HashBook {
    static let name = "vergleich.bin"
    static let limit = 400_000
    private static let width = 48
    struct Key: Hashable { let a, b: UInt64 }

    private let path: String
    // Keep the 32 digest bytes inline. A Data slice per record would retain
    // a separate allocation and its 16-byte key for every entry in the book.
    private typealias Value = SIMD32<UInt8>
    private var known = [Key:Value](), fresh = Data()
    private var count = 0

    /// Without reading it only adds rows.
    init(_ archive: Archive,reading: Bool = true) {
        path = archive.folder.appendingPathComponent(Self.name).path
        guard reading, let data = try? Data(contentsOf:URL(fileURLWithPath:path)) else { return }
        count = data.count/Self.width
        known.reserveCapacity(count)
        data.withUnsafeBytes { bytes in
            for i in 0..<count {
                let offset = i*Self.width
                let key = Self.key(bytes,offset)
                known[key] = bytes.loadUnaligned(fromByteOffset:offset+16,as:Value.self)
            }
        }
    }

    private static func key(_ bytes: UnsafeRawBufferPointer,_ offset: Int) -> Key {
        Key(a:bytes.loadUnaligned(fromByteOffset:offset,as:UInt64.self),
            b:bytes.loadUnaligned(fromByteOffset:offset+8,as:UInt64.self))
    }
    private static func key(_ data: Data) -> Key {
        data.withUnsafeBytes { key($0,0) }
    }
    private static func raw(_ file: TwinIndex.File, sample: Bool = false) -> Data {
        // Old full keys remain valid. Sample keys can only filter candidates, never prove equality.
        let prefix = sample ? "three-64KiB-v1|" : ""
        return Data(SHA256.hash(data:Data((prefix + file.key.joined(separator:"|")).utf8)).prefix(16))
    }

    func digest(_ file: TwinIndex.File,sample: Bool = false) -> String? {
        known[Self.key(Self.raw(file,sample:sample))].map { value in withUnsafeBytes(of:value) { digestHex($0) } }
    }
    func note(_ file: TwinIndex.File,_ digest: String,sample: Bool = false) {
        guard digest.utf8.count == 64 else { return }
        var bytes = Value()
        for (i,c) in digest.utf8.enumerated() {
            let digit: UInt8
            switch c {
            case 48...57: digit = c-48
            case 65...70: digit = c-55
            case 97...102: digit = c-87
            default: return
            }
            if i.isMultiple(of:2) { bytes[i/2] = digit << 4 }
            else { bytes[i/2] |= digit }
        }
        let raw = Self.raw(file,sample:sample)
        known[Self.key(raw)] = bytes
        fresh.append(raw)
        withUnsafeBytes(of:bytes) { fresh.append(contentsOf:$0) }
        if fresh.count >= 1000*Self.width { save() }
    }

    /// Adds whole rows at the end. A row that a crash cut off is dropped with the next one.
    func save() {
        guard !fresh.isEmpty else { return }
        let fd = open(path,O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var st = stat()
        guard flock(fd,LOCK_EX) == 0, fstat(fd,&st) == 0, st.st_mode & S_IFMT == S_IFREG else { return }
        let end = st.st_size/off_t(Self.width)*off_t(Self.width)
        let done = fresh.withUnsafeBytes { pwrite(fd,$0.baseAddress,$0.count,end) }
        if done == fresh.count { count += fresh.count/Self.width; fresh = Data() } else { ftruncate(fd,end) }
    }

    /// After a complete comparison only versions that still exist are worth keeping.
    func keep(_ files: some Collection<TwinIndex.File>) {
        save()
        guard count > 2*files.count+10_000 || count > Self.limit else { return }
        var data = Data(), rows = 0
        for file in files where rows < Self.limit {
            let raw = Self.raw(file)
            if let hash = known[Self.key(raw)] {
                data.append(raw)
                withUnsafeBytes(of:hash) { data.append(contentsOf:$0) }
                rows += 1
            }
        }
        for file in files where rows < Self.limit && file.size > 262_144 {
            let raw = Self.raw(file,sample:true)
            if let hash = known[Self.key(raw)] {
                data.append(raw)
                withUnsafeBytes(of:hash) { data.append(contentsOf:$0) }
                rows += 1
            }
        }
        if (try? data.write(to:URL(fileURLWithPath:path),options:.atomic)) != nil { count = rows; chmod(path,0o600) }
    }
}
