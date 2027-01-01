import CryptoKit
import Darwin
import Foundation

/// Byte-identical files in the project roots. The index is a lead, never an approval.
/// A merge checks every version, rule and byte again.
struct TwinIndex: Codable {
    static let version = 1
    static let minimum: Int64 = 64*1024
    /// Below this size the checksum lives in the book, from here on in the store that the duplicate index shares.
    static let large = 16*mib

    struct File: Codable, Equatable {
        let path: String
        let device: Int32
        let inode: UInt64
        let birth, modified, changed, size: Int64
        let mode, gid: UInt32

        init(_ path: String,_ st: stat) {
            func ns(_ t: timespec) -> Int64 { Int64(t.tv_sec)*1_000_000_000+Int64(t.tv_nsec) }
            self.path = path
            device = st.st_dev; inode = st.st_ino; size = st.st_size
            birth = ns(st.st_birthtimespec); modified = ns(st.st_mtimespec); changed = ns(st.st_ctimespec)
            mode = UInt32(st.st_mode); gid = st.st_gid
        }
        static func read(_ path: String) -> File? {
            var st = stat()
            guard lstat(path,&st) == 0, st.st_mode & S_IFMT == S_IFREG, local_data(&st) != 0 else { return nil }
            return File(path,st)
        }
        var object: String { digest([String(device),String(inode),String(birth)]) }
        // The same key as the duplicate index, so both share one hash cache.
        var key: [String] {
            func stamp(_ n: Int64) -> String { "\(n/1_000_000_000).\(n%1_000_000_000)" }
            return [String(device),String(inode),stamp(birth),String(size),stamp(modified),stamp(changed),"sha256"]
        }
    }
    struct Group: Codable {
        let digest: String
        let files: [File]
    }

    let version, at, scanAt: Int
    let groups: [Group]
    let examined: Int
    let readBytes: Int64
    /// nil means every project root was read to the end.
    let partial: String?
}

enum TwinRules {
    // Shared package stores, repositories and environments own their files.
    static let stores: Set<String> = [".git",".hg",".svn",".jj","node_modules",".pnpm",".pnpm-store",".yarn",
                                      ".venv","venv","site-packages","pods",".gradle",".ssh",".gnupg"]
    // Databases and disk images are written in place, often through a mapping.
    static let live: Set<String> = ["sqlite","sqlite3","sqlite-wal","sqlite-shm","sqlite-journal","db","db3","db-wal","db-shm",
        "db-journal","wal","shm","ldb","mdb","lmdb","realm","duckdb","lrcat","lrdata","store","dmg","iso","img","sparseimage",
        "sparsebundle","qcow2","vmdk","vdi","vhd","vhdx","raw","asif","utm","vmem"]
    static let code: Set<String> = ["dylib","so","node","framework","xcframework","appex","xpc","bundle","plugin","kext",
                                    "systemextension","xctest"]

    /// The outermost app bundle. Its unsealed runtime is never touched, only plain resources.
    static func bundle(_ path: String) -> String? {
        guard let hit = path.range(of:".app/",options:.caseInsensitive) else { return nil }
        return String(path[..<path.index(before:hit.upperBound)])
    }

    static func excluded(_ path: String) -> String? {
        guard validAgentPath(path), TwinRoot(path) != nil else { return "outside" }
        if privateAgentPath(path) { return "protected" }
        let parts = path.lowercased().split(separator:"/").map(String.init)
        if parts.contains(where:stores.contains) { return "store" }
        if parts.contains(where:{ $0.hasPrefix(".env") || $0.hasSuffix(".icloud") }) { return "protected" }
        let types = Set(parts.map { ($0 as NSString).pathExtension })
        if !types.isDisjoint(with:live) { return "database" }
        if !types.isDisjoint(with:code) { return "code" }
        if let app = bundle(path), !path.dropFirst(app.count).hasPrefix("/Contents/Resources/") { return "code" }
        return nil
    }

    /// Ignored and untracked, answered by git itself. A path without an answer stays out.
    static func ignored(_ paths: [String],running: () -> Bool = { true }) -> Set<String> {
        var result = Set<String>(), bare = [String:Bool]()
        /// A repository without a working copy has no ".git", and its packs are git data all the same.
        func stored(_ folder: String,_ root: String) -> Bool {
            if let hit = bare[folder] { return hit }
            let hit = isUnder(folder,root) && (isBare(folder) || folder != root && stored((folder as NSString).deletingLastPathComponent,root))
            bare[folder] = hit
            return hit
        }
        for (root,all) in Dictionary(grouping:paths,by:{ path in autoreleasepool { TwinRoot(path)?.path ?? "" } }) where !root.isEmpty && running() {
            let files = all.filter { path in autoreleasepool { !stored((path as NSString).deletingLastPathComponent,root) } }
            if TwinRoot(root)?.open == true, !repository(root) { result.formUnion(loose(files,root)); continue }
            // One question for the whole folder. Without a readable repository there is no answer for any file in it.
            guard !files.isEmpty, Workspace.git(root,["rev-parse","--is-inside-work-tree"]) == "true" else { continue }
            var failures = 0
            for start in stride(from:0,to:files.count,by:2000) where running() {
                autoreleasepool { ask(root,files[start..<min(files.count,start+2000)],&result,&failures,running) }
            }
        }
        return result
    }

    /// One path that git refuses must not take the answers of all others with it.
    private static func ask(_ root: String,_ files: ArraySlice<String>,_ result: inout Set<String>,_ failures: inout Int,_ running: () -> Bool) {
        guard !files.isEmpty, failures < 200, running() else { return }
        let answer = execute("/usr/bin/git",["--no-optional-locks","--no-replace-objects","-c","core.hooksPath=/dev/null","-c","core.fsmonitor=false","-C",root,
                                            "check-ignore","-z","--stdin"],timeout:20,
                             environment:["GIT_TERMINAL_PROMPT":"0","GIT_NO_LAZY_FETCH":"1","GIT_ALLOW_PROTOCOL":"","GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1"],
                             input:Data(files.joined(separator:"\0").utf8))
        if let answer, answer.status == 0 || answer.status == 1 {
            let found = Set(String(decoding:answer.output,as:UTF8.self).split(separator:"\0").map(String.init))
            result.formUnion(files.filter(found.contains))
        } else if answer != nil, files.count > 1 {
            // A few bad paths are found by halving. With many of them the rest stays out until the next comparison.
            failures += 1
            let half = files.startIndex+files.count/2
            ask(root,files[..<half],&result,&failures,running); ask(root,files[half...],&result,&failures,running)
        }
    }

    private static let marks = [".git",".hg",".svn",".jj"]
    private static func marked(_ folder: String) -> Bool {
        var st = stat()
        return marks.contains { lstat(folder+"/"+$0,&st) == 0 || errno != ENOENT }
    }
    static func isBare(_ folder: String) -> Bool {
        var head = stat(), objects = stat(), refs = stat()
        return lstat(folder+"/HEAD",&head) == 0 && head.st_mode & S_IFMT == S_IFREG &&
            lstat(folder+"/objects",&objects) == 0 && objects.st_mode & S_IFMT == S_IFDIR &&
            lstat(folder+"/refs",&refs) == 0 && refs.st_mode & S_IFMT == S_IFDIR
    }
    /// Any version control at the folder or above it.
    private static func repository(_ root: String) -> Bool {
        var at = root
        while at != "/" { if marked(at) { return true }; at = (at as NSString).deletingLastPathComponent }
        return marked("")
    }
    /// Nobody tracks a file when no folder between it and its root belongs to a version control.
    private static func loose(_ files: [String],_ root: String) -> [String] {
        var known = [root:true]
        func free(_ folder: String) -> Bool {
            if let hit = known[folder] { return hit }
            let hit = isUnder(folder,root) && !marked(folder) && free((folder as NSString).deletingLastPathComponent)
            known[folder] = hit
            return hit
        }
        return files.filter { path in autoreleasepool { free((path as NSString).deletingLastPathComponent) } }
    }

    /// Small files only pay off when all of their blocks are their own. From one MiB on an own part of that size does.
    static func worth(_ own: Int64,_ size: Int64) -> Bool { own >= TwinIndex.minimum && own >= min(mib,size) }
}

/// Compares in portions. Every digest is kept at once, so a stop costs one file and the next portion goes on
/// where the last one ended. One object serves all portions of a scan.
final class TwinIndexer {
    private let db: AgentStore
    private let book: HashBook
    private let skip: [String]
    private let deadline: Date
    private let cancelled: () -> Bool
    private let progress: (Int64,Int64) -> Void
    private var portion = Date.distantFuture
    private var stopped = false, late = false
    private var readBytes: Int64 = 0
    private var candidates: [[TwinIndex.File]]?
    // The candidate list is immutable for one indexer. Resume at the first
    // unresolved bucket. Live merge checks still revalidate every file.
    private var prefixGroups = [TwinIndex.Group]()
    private var prefixCount = 0, prefixExamined = 0
    private var prefixBytes: Int64 = 0
    /// Short looks of this scan. Without them a portion could spend its time on the same looks again.
    private var looks = [String:String]()
    // Pace only automatic comparisons. No sleep in user-requested checks or merge verification.
    var automatic = false
    var afterBlock: ((String) -> Void)?

    /// `progress` gets the bytes that are compared so far and all that have a file of equal size.
    init(db: AgentStore, archive: Archive, scan: Scan, deadline: Date = .distantFuture,
         cancelled: @escaping () -> Bool = { false }, progress: @escaping (Int64,Int64) -> Void = { _,_ in }) {
        self.db = db
        self.deadline = deadline
        self.cancelled = cancelled
        self.progress = progress
        book = HashBook(archive)
        // Folders that stalled or refused the full scan are not opened again here.
        skip = scan.denied.map(\.path)+archive.blocked().map(\.path)+[Archive.physical(archive.folder)]
    }

    /// False ends the work at once. Time only ends the reading: known digests still count.
    private func running() -> Bool {
        if !stopped, cancelled() { stopped = true }
        return !stopped
    }
    private func reading() -> Bool {
        if !late, Date() >= min(deadline,portion) { late = true }
        return running() && !late
    }

    private func collect(_ root: String,volume: dev_t,into files: inout [Int64:[TwinIndex.File]]) {
        guard running(), let name = strdup(root) else { return }
        defer { Darwin.free(name) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [name,nil]
        guard let walk = fts_open(&arguments,FTS_PHYSICAL|FTS_NOCHDIR|FTS_XDEV,nil) else { return }
        defer { fts_close(walk) }
        var visited = 0
        let skip = skip.filter { isUnder($0,root) || isUnder(root,$0) }
        while let entry = fts_read(walk) {
            visited += 1
            if visited % 512 == 0 {
                if !running() { return }
                if automatic { BackgroundReads.shared.checkpoint() }
            }
            guard let st = entry.pointee.fts_statp?.pointee, let raw = entry.pointee.fts_path else { continue }
            switch Int32(entry.pointee.fts_info) {
            case FTS_D:
                let path = String(cString:raw), last = autoreleasepool { (path as NSString).lastPathComponent.lowercased() }
                var info = st
                // A nested repository answers for its own files.
                if entry.pointee.fts_level > 0 && (TwinRules.stores.contains(last) || access(path+"/.git",F_OK) == 0) ||
                    local_data(&info) == 0 || skip.contains(where:{ isUnder(path,$0) }) {
                    fts_set(walk,entry,FTS_SKIP)
                }
            case FTS_F:
                guard st.st_size >= TwinIndex.minimum, st.st_nlink == 1, st.st_uid == getuid(), st.st_dev == volume,
                      st.st_flags == 0, st.st_mode & 0o7133 == 0 else { continue }
                let path = String(cString:raw)
                guard autoreleasepool(invoking:{ TwinRules.excluded(path) == nil }) else { continue }
                files[st.st_size,default:[]].append(TwinIndex.File(path,st))
            default: continue
            }
        }
    }

    private func read(_ file: TwinIndex.File,sample: Bool) -> String? {
        let fd = open_local_file(file.path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        func same() -> Bool {
            var st = stat()
            return fstat(fd,&st) == 0 && TwinIndex.File(file.path,st) == file
        }
        guard same() else { return nil }
        // Background reads must not push the working set of a running build out of memory.
        _ = fcntl(fd,F_NOCACHE,1)
        let limit = automatic ? Int64(BackgroundReads.block) : 4*mib
        let block = sample ? 65536:Int(min(limit,max(1,file.size)))
        // Avoid allocating an offset table proportional to the file size.
        let offsets = [0,(file.size/2/4096)*4096,((file.size-Int64(block))/4096)*4096]
        var hash = SHA256(), buffer = Data(count:block)
        let count = sample ? offsets.count : Int((file.size-1)/Int64(block))+1
        for i in 0..<count {
            let offset = sample ? offsets[i] : Int64(i)*Int64(block)
            // A file that was begun is finished. Otherwise a short portion could start a large one again and again.
            guard running() else { return nil }
            let length = Int(min(Int64(block),file.size-offset))
            if automatic { BackgroundReads.shared.pace(length) }
            guard running(), buffer.withUnsafeMutableBytes({ pread(fd,$0.baseAddress,length,offset) }) == length else { return nil }
            hash.update(data:length == block ? buffer:buffer.prefix(length))
            readBytes += Int64(length)
            afterBlock?(file.path)
        }
        return same() ? digestHex(hash.finalize()):nil
    }

    private func sampleDigest(_ file: TwinIndex.File) -> String? {
        if let hit = looks[file.path] ?? book.digest(file,sample:true) { return hit }
        guard let sample = read(file,sample:true) else { return nil }
        looks[file.path] = sample
        book.note(file,sample,sample:true)
        return sample
    }

    private func cached(_ file: TwinIndex.File) throws -> String? {
        if file.size < TwinIndex.large { return book.digest(file) }
        return try db.scalar("""
            SELECT digest FROM file_hashes WHERE device=? AND inode=? AND birthTime=? AND size=? AND mtimeNS=?
            AND ctimeNS=? AND algorithm=?
            """,file.key)
    }

    /// Files that have a partner of equal size and belong to nobody. Large possible gains come first.
    private func collected() throws -> [[TwinIndex.File]] {
        if let candidates { return candidates }
        var volume = stat(), files = [Int64:[TwinIndex.File]]()
        guard stat(scanRoot,&volume) == 0 else { throw AgentError.store }
        for root in TwinRoot.all() where running() { collect(root,volume:volume.st_dev,into:&files) }
        // Discard singletons and release their paths before asking Git. Reuse
        // the size buckets rather than retaining a flat list alongside them.
        guard running() else { return [] }
        var list = files.values.filter { $0.count > 1 }
        files.removeAll()
        let known = TwinRules.ignored(list.flatMap { $0.map(\.path) },running:running)
        guard running() else { return [] }
        for i in list.indices {
            list[i].removeAll { !known.contains($0.path) }
            list[i].sort { $0.path < $1.path }
        }
        list.removeAll { $0.count < 2 }
        func gain(_ g: [TwinIndex.File]) -> Int64 { g[0].size*Int64(g.count-1) }
        list.sort { gain($0) == gain($1) ? $0[0].path < $1[0].path:gain($0) > gain($1) }
        guard running() else { return [] }
        candidates = list
        return list
    }

    func build(scanAt: Int,portion seconds: TimeInterval = .infinity) throws -> TwinIndex {
        let sizes = try autoreleasepool { try collected() }
        late = false
        portion = seconds.isFinite ? Date().addingTimeInterval(seconds):.distantFuture
        var groups = prefixGroups, examined = prefixExamined, open = false, done = prefixBytes
        let total = sizes.reduce(Int64(0)) { $0+$1[0].size*Int64($1.count) }
        // An imported digest or a rebuilt book may lack short samples.
        // Never let repairs consume an entire slice of a large comparison.
        var repairs = 8
        for group in sizes.dropFirst(prefixCount) {
            guard running() else { break }
            try autoreleasepool {
                var hashes = [String:String](), samples = [String:[TwinIndex.File]]()
                for file in group {
                    if let hash = try cached(file) { hashes[file.path] = hash }
                    else if !reading() { open = true }
                    else if file.size <= 262_144 { samples["",default:[]].append(file) }
                    else if let sample = sampleDigest(file) {
                        samples[sample,default:[]].append(file)
                    }
                }
                // A warm group often has just one new file. Exclude a singleton
                // only when *every* cached full digest has a known, different
                // three-block sample. A match always needs the full SHA-256.
                var knownSamples = Set<String>(), missingSample = false
                if !hashes.isEmpty, samples.values.contains(where:{ $0.count == 1 }) {
                    // After a verified merge the clone has a new inode but the
                    // same full digest. Prefer the sample of any indexed copy
                    // before scheduling I/O, regardless of iteration order.
                    var uncovered = Set(hashes.values)
                    if group[0].size > 262_144 {
                        for file in group {
                            guard let hash = hashes[file.path], uncovered.contains(hash),
                                  let sample = looks[file.path] ?? book.digest(file,sample:true) else { continue }
                            knownSamples.insert(sample)
                            uncovered.remove(hash)
                            if uncovered.isEmpty { break }
                        }
                        let start = readBytes
                        for file in group where !uncovered.isEmpty {
                            guard repairs > 0, readBytes-start+3*65536 <= file.size else { break }
                            guard let hash = hashes[file.path], uncovered.contains(hash) else { continue }
                            repairs -= 1
                            guard reading(), let sample = sampleDigest(file) else { break }
                            knownSamples.insert(sample)
                            uncovered.remove(hash)
                        }
                    }
                    missingSample = !uncovered.isEmpty
                }
                for (sample,list) in samples where list.count > 1 || missingSample || knownSamples.contains(sample) {
                    for file in list {
                        guard reading() else { open = true; break }
                        guard let hash = read(file,sample:false) else { continue }
                        if file.size < TwinIndex.large { book.note(file,hash) }
                        else { try db.run("INSERT OR REPLACE INTO file_hashes VALUES(?,?,?,?,?,?,?,?,?)",file.key+[hash,String(epoch())]) }
                        hashes[file.path] = hash
                    }
                }
                examined += hashes.count
                for (hash,equal) in Dictionary(grouping:group.filter { hashes[$0.path] != nil },by:{ hashes[$0.path]! }) where equal.count > 1 {
                    groups.append(.init(digest:hash,files:equal))
                }
                if !open && !stopped {
                    done += group[0].size*Int64(group.count)
                    progress(done,total)
                    if automatic && seconds.isFinite {
                        prefixCount += 1
                        prefixExamined = examined
                        prefixBytes = done
                        prefixGroups.append(contentsOf:groups.dropFirst(prefixGroups.count))
                    }
                }
            }
        }
        let partial = stopped ? "cancelled":open ? "time_limit":nil
        if partial == nil { book.keep(sizes.joined()) } else { book.save() }
        return TwinIndex(version:TwinIndex.version,at:epoch(),scanAt:scanAt,groups:groups.sorted {
            let a = $0.files[0], b = $1.files[0]
            return a.size == b.size ? a.path < b.path:a.size > b.size
        },examined:examined,readBytes:readBytes,partial:partial)
    }
}
