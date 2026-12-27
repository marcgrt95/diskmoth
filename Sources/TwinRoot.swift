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
    private var known = [Key:Data](), fresh = Data()
    private var count = 0

    /// Without reading it only adds rows.
    init(_ archive: Archive,reading: Bool = true) {
        path = archive.folder.appendingPathComponent(Self.name).path
        guard reading, let data = try? Data(contentsOf:URL(fileURLWithPath:path)) else { return }
        count = data.count/Self.width
        known.reserveCapacity(count)
        for i in 0..<count {
            let row = data.subdata(in:i*Self.width..<(i+1)*Self.width)
            known[Self.key(row.prefix(16))] = row.suffix(32)
        }
    }

    private static func key(_ data: Data) -> Key {
        data.withUnsafeBytes { Key(a:$0.loadUnaligned(fromByteOffset:0,as:UInt64.self),b:$0.loadUnaligned(fromByteOffset:8,as:UInt64.self)) }
    }
    private static func raw(_ file: TwinIndex.File, sample: Bool = false) -> Data {
        // Old full keys remain valid. Sample keys can only filter candidates, never prove equality.
        let prefix = sample ? "three-64KiB-v1|" : ""
        return Data(SHA256.hash(data:Data((prefix + file.key.joined(separator:"|")).utf8)).prefix(16))
    }

    func digest(_ file: TwinIndex.File,sample: Bool = false) -> String? {
        known[Self.key(Self.raw(file,sample:sample))].map { $0.map { String(format:"%02x",$0) }.joined() }
    }
    func note(_ file: TwinIndex.File,_ digest: String,sample: Bool = false) {
        let bytes = stride(from:0,to:digest.utf8.count,by:2).compactMap { i -> UInt8? in
            let at = digest.index(digest.startIndex,offsetBy:i)
            return UInt8(digest[at..<digest.index(at,offsetBy:2)],radix:16)
        }
        guard bytes.count == 32 else { return }
        let raw = Self.raw(file,sample:sample)
        known[Self.key(raw)] = Data(bytes)
        fresh += raw+Data(bytes)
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
    func keep(_ files: [TwinIndex.File]) {
        save()
        guard count > 2*files.count+10_000 || count > Self.limit else { return }
        var data = Data(), rows = 0
        for file in files where rows < Self.limit {
            let raw = Self.raw(file)
            if let hash = known[Self.key(raw)] { data += raw+hash; rows += 1 }
        }
        for file in files where rows < Self.limit && file.size > 262_144 {
            let raw = Self.raw(file,sample:true)
            if let hash = known[Self.key(raw)] { data += raw+hash; rows += 1 }
        }
        if (try? data.write(to:URL(fileURLWithPath:path),options:.atomic)) != nil { count = rows; chmod(path,0o600) }
    }
}
