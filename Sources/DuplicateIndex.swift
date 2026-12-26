import Foundation
import CryptoKit

/// Only immutable generation keys and full hashes survive a job. Sample hashes
/// never enter the database and never authorize a removal.
final class DuplicateIndex {
    struct Root {
        let path: String
        let kind: String
        var generation: String?
        var runID: String?
        var started: Double?
        var registered: Int?
    }
    struct Copy: Codable {
        let path, object: String
        let privateBytes: Int64?
        var candidateID: String?
    }
    struct Group: Codable {
        let id, scope: String
        let bytes: Int64
        let copies: [Copy]
        var objects: Int { Set(copies.map(\.object)).count }
        var sameInode: Int { copies.count-objects }
        var shared: Bool { copies.contains { ($0.privateBytes ?? 0) < bytes } }
        var data: JSONObject {
            let details: [JSONObject] = copies.prefix(10).map {
                ["path":$0.path,"privateBytes":nullable($0.privateBytes),"candidateId":nullable($0.candidateID),
                 "objectID":$0.object]
            }
            return ["id":id,"scope":scope,"logicalBytes":bytes,"sameInode":sameInode,
                    "sameContent":objects > 1,"sharedOrUnknown":shared,"copies":details,"count":copies.count,
                    "next":"check","quality":"measured SHA-256 or same inode, APFS private estimated"]
        }
    }
    struct Package {
        let runID, path, generation, hash: String
        let bytes: Int64
    }
    struct Report: Codable {
        let indexedAt, scanAt, examined, excluded: Int
        let readBytes: Int64
        let groups: [Group]
        let remaining: Int
        let resumeCursor: String?
        let reason: String?
        var summary: JSONObject {
            ["indexedAt":indexedAt,"scanAt":scanAt,"examined":examined,"excluded":excluded,"readBytes":readBytes,
             "groups":groups.count,"partial":reason != nil,"reason":nullable(reason),"remaining":remaining,
             "resumeCursor":nullable(resumeCursor)]
        }
    }
    struct File {
        let path: String
        let info: stat
        var inode: String { "\(info.st_dev):\(info.st_ino)" }
        var key: [String] {
            func stamp(_ t: timespec) -> String { "\(t.tv_sec).\(t.tv_nsec)" }
            return [String(info.st_dev),String(info.st_ino),stamp(info.st_birthtimespec),String(info.st_size),
                    stamp(info.st_mtimespec),stamp(info.st_ctimespec),"sha256"]
        }
        var current: Bool {
            var st = stat()
            return lstat(path,&st) == 0 && File(path:path,info:st).key == key &&
                Archive.physical(URL(fileURLWithPath:path)) == path
        }
    }

    var packages = [Package]()
    private let db: AgentStore
    private let project: String
    private let deadline: Date
    private let budget: Int64
    private let cancelled: () -> Bool
    private let own: (String) -> Int64?
    private let progress: (Int,Int,Int64) -> Void
    private var readBytes: Int64 = 0
    private var examined = 0, excluded = 0, visited = 0
    private var reason: String?
    private var deferred = Set<String>()
    private var oversized = Set<String>()
    private var needsLargerBudget = false
    private var files = [File](), bundles = [String:[File]](), invalid = Set<String>()
    private var directories = [String:File]()
    private var hashes = [String:String]()
    private var lastProgress = Date.distantPast
    var afterBlock: ((String) -> Void)?

    init(db: AgentStore, project: String, budget: Int64 = 2048*mib, deadline: Date = Date().addingTimeInterval(30),
         cancelled: @escaping () -> Bool = { false }, own: @escaping (String) -> Int64? = {
            let n = private_size($0)
            return n < 0 ? nil:n
         }, progress: @escaping (Int,Int,Int64) -> Void = { _,_,_ in }) {
        self.db = db; self.project = project; self.budget = budget; self.deadline = deadline
        self.cancelled = cancelled; self.own = own; self.progress = progress
    }

    private func running() throws -> Bool {
        if Date().timeIntervalSince(lastProgress) >= 0.25 {
            if cancelled() { throw AgentError.conflict }
            progress(examined,excluded,readBytes)
            lastProgress = Date()
        }
        if Date() >= deadline { reason = "time_limit" }
        return reason == nil
    }

    private static let types: Set<String> = ["bin","pck","log","cache","tmp","dat","jar","aar","o","so","gz","tgz",
                                             "whl","a","dylib","pyc","ctex","res","mesh","scn","idx","pack","pcm"]
    private func collect(_ path: String, volume: dev_t, package: String? = nil, depth: Int = 0) throws {
        func skip() {
            excluded += 1
            if let package { invalid.insert(package) }
        }
        guard try running() else { return }
        guard visited < 50000, depth < 96 else { reason = "entry_limit"; skip(); return }
        visited += 1
        let name = (path as NSString).lastPathComponent
        var info = stat()
        guard validAgentPath(path), !privateAgentPath(path), !name.lowercased().hasPrefix(".env"),
              !path.lowercased().contains("/.icloud"), !path.hasSuffix(".icloud"),
              lstat(path,&info) == 0, info.st_uid == getuid(), info.st_dev == volume, local_data(&info) != 0,
              Archive.physical(URL(fileURLWithPath:path)) == path else { skip(); return }
        let file = File(path:path,info:info)
        if info.st_mode & S_IFMT == S_IFDIR {
            let app = name.hasSuffix(".app") && package == nil ? path:package
            directories[path] = file
            guard let names = try? FileManager.default.contentsOfDirectory(atPath:path),
                  Set(names).count == names.count else { skip(); invalid.insert(path); return }
            for child in names.sorted() {
                try collect(path+"/"+child,volume:volume,package:app,depth:depth+1)
                if reason != nil { break }
            }
            if !file.current { throw AgentError.conflict }
            return
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { skip(); return }
        let ext = (name as NSString).pathExtension.lowercased()
        if let package {
            let relative = String(path.dropFirst(package.count+1))
            guard relative == "Contents/Info.plist" || relative == "Contents/PkgInfo" ||
                  relative == "Contents/_CodeSignature/CodeResources" ||
                  relative == "Contents/Resources/icon.icns" || relative == "Contents/Resources/PrivacyInfo.xcprivacy" ||
                  relative == "Contents/Resources/Godot-Lizenzen.txt" ||
                  (relative.hasPrefix("Contents/Resources/") && ext == "pck") ||
                  ((path as NSString).deletingLastPathComponent == package+"/Contents/MacOS" && ext.isEmpty &&
                   info.st_mode & 0o111 != 0) else { skip(); return }
            bundles[package,default:[]].append(file)
        } else if !Self.types.contains(ext) { skip(); return }
        if info.st_size >= 16*mib { files.append(file) }
    }

    private func read(_ file: File, sample: Bool) throws -> String? {
        let size = file.info.st_size, bytes: Int64 = sample ? 8192:size
        guard bytes <= budget-readBytes else {
            if bytes > budget {
                oversized.insert(file.inode)
                if bytes <= 8192*mib { needsLargerBudget = true }
            }
            else { deferred.insert(file.inode) }
            return nil
        }
        guard file.current else { return nil }
        let fd = open_local_file(file.path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        func unchanged() -> Bool {
            fstat(fd,&st) == 0 && local_data(&st) != 0 && File(path:file.path,info:st).key == file.key
        }
        guard unchanged() else { return nil }
        var hasher = SHA256(), offset: Int64 = 0
        while offset < bytes {
            guard try running() else { return nil }
            let length = sample ? 4096 : Int(min(mib,bytes-offset))
            let pos = sample && offset > 0 ? size-4096:offset
            var data = Data(count:length)
            let count = data.withUnsafeMutableBytes { pread(fd,$0.baseAddress,length,pos) }
            if count > 0 { readBytes += Int64(count) }
            guard count == length else { return nil }
            hasher.update(data:data)
            afterBlock?(file.path)
            offset += Int64(count)
        }
        guard unchanged(), file.current else { return nil }
        return hasher.finalize().map { String(format:"%02x",$0) }.joined()
    }

    private func cached(_ file: File) throws -> String? {
        if let hash = hashes[file.inode], file.current { return hash }
        guard file.current else { return nil }
        return try db.scalar("""
            SELECT digest FROM file_hashes WHERE device=? AND inode=? AND birthTime=? AND size=? AND mtimeNS=?
            AND ctimeNS=? AND algorithm=?
            """,file.key)
    }

    private func full(_ file: File, now: Int) throws -> String? {
        if let hash = try cached(file) { hashes[file.inode] = hash; return hash }
        guard let hash = try read(file,sample:false) else {
            if !deferred.contains(file.inode) && !oversized.contains(file.inode) { excluded += 1 }
            return nil
        }
        try db.run("INSERT OR REPLACE INTO file_hashes VALUES(?,?,?,?,?,?,?,?,?)",file.key+[hash,String(now)])
        hashes[file.inode] = hash
        return hash
    }

    func build(roots: [Root], scanAt: Int, now: Int, resume: String? = nil,
               candidates: [String:String] = [:]) throws -> Report {
        var volume = stat()
        guard stat(scanRoot,&volume) == 0 else { throw AgentError.store }
        for root in roots.sorted(by: { $0.path < $1.path }) {
            guard ProjectRoot(root.path) != nil, !privateAgentPath(root.path),
                  !overlaps(root.path,Archive.physical(Archive.location())),
                  Archive.testLocation == nil || Archive.permitsTestConfirmation(paths:[root.path]) else { excluded += 1; continue }
            if let generation = root.generation, ArtifactStamp.read(root.path)?.generation != generation {
                excluded += 1; continue
            }
            try collect(root.path,volume:volume.st_dev)
        }
        // Never confirm a package from a partially enumerated tree.
        let enumerationComplete = reason == nil
        let binding = digest([project,String(scanAt)] + files.map { digest([$0.path]+$0.key) } +
                             directories.keys.sorted().map { digest([$0]+directories[$0]!.key) })
        let token = LocalToken(db.secret)
        if let resume, token.open("dup_",resume) != [binding] { throw AgentError.conflict }
        var groups = [Group]()
        func copy(_ file: File) -> Copy {
            let path = file.path
            let candidate = candidates.first { isUnder(path,$0.key) }?.value
            let stable = path.hasSuffix(".log") ? FileObject.indexed(path,file.info):nil
            return Copy(path:path,object:stable ?? digest([db.archiveID,file.inode]),
                        privateBytes:file.info.st_nlink == 1 ? own(path) : nil,candidateID:candidate)
        }
        func add(_ copies: [Copy], scope: String, key: String, size: Int64) {
            guard copies.count > 1 else { return }
            let sorted = copies.sorted { $0.path < $1.path }
            groups.append(Group(id:digest([db.archiveID,project,scope,key]+sorted.map(\.object)),scope:scope,bytes:size,copies:sorted))
        }
        let sizes = Dictionary(grouping:files,by:{ $0.info.st_size })
        // A complete cached generation also acts as a checkpoint. Continue at the
        // first file that lacks a full hash, never in the middle of a digest.
        for size in sizes.keys.sorted(by:>) {
            guard try running() else { break }
            let items = sizes[size]!
            let byID = Dictionary(grouping:items,by:\.inode)
            let ids = byID.keys.sorted()
            guard items.count > 1 else { examined += 1; continue }
            var samples = [String:[File]]()
            for id in ids {
                guard try running() else { break }
                let file = byID[id]![0]
                if let hash = try cached(file) { hashes[id] = hash }
                else if ids.count > 1 {
                    // Sampling a large group can itself consume the budget required
                    // for the first digest. Make durable progress on tight budgets.
                    if size > budget || size > budget - Int64(ids.count)*8192 {
                        _ = try full(file,now:now)
                    } else if let sample = try read(file,sample:true) { samples[sample,default:[]].append(file) }
                    else if reason == nil && !deferred.contains(id) { excluded += 1 }
                }
            }
            let cachedPeer = ids.contains { hashes[$0] != nil }
            for key in samples.keys.sorted() {
                let peers = samples[key]!
                for file in peers where peers.count > 1 || cachedPeer {
                    guard try running() else { break }
                    _ = try full(file,now:now)
                }
            }
            var same = [String:[Copy]]()
            for id in ids {
                let names = byID[id]!.filter(\.current)
                guard !names.isEmpty else { excluded += 1; continue }
                if let hash = hashes[id] { same[hash,default:[]] += names.map(copy) }
                else if names.count > 1 { add(names.map(copy),scope:"inode",key:id,size:size) }
                if (reason == nil && !deferred.contains(id) && !oversized.contains(id)) || hashes[id] != nil { examined += names.count }
            }
            for (hash,copies) in same { add(copies,scope:"file",key:hash,size:size) }
        }
        var complete = [String:[Copy]](), lengths = [String:Int64]()
        for path in bundles.keys.sorted() {
            guard enumerationComplete, try running() else { break }
            let members = bundles[path]!
            guard !invalid.contains(path), let root = directories[path],
                  members.contains(where:{ $0.info.st_size >= 16*mib }),
                  members.contains(where:{ $0.path == path+"/Contents/Info.plist" }),
                  members.contains(where:{ $0.path.hasPrefix(path+"/Contents/MacOS/") }),
                  let bytes = checkedSum(members.map { $0.info.st_size }) else { continue }
            var fields = [String](), privates = [Int64]()
            for member in members {
                guard try running(), let hash = try full(member,now:now) else { break }
                fields += [String(member.path.dropFirst(path.count+1)),hash]
                if member.info.st_nlink == 1, let value = own(member.path) { privates.append(value) }
            }
            guard fields.count == 2*members.count, root.current, members.allSatisfy(\.current) else { continue }
            let hash = digest(fields)
            lengths[hash] = bytes
            complete[hash,default:[]].append(Copy(path:path,object:digest([db.archiveID,root.inode]),
                privateBytes:privates.count == members.count ? checkedSum(privates):nil,
                candidateID:candidates.first { isUnder(path,$0.key) }?.value))
            if let origin = roots.first(where: { isUnder(path,$0.path) && $0.kind == "test-export" }),
               let run = origin.runID, let generation = origin.generation,
               let start = origin.started, let registered = origin.registered,
               ([root] + members).allSatisfy({ part in
                   let t = part.info.st_birthtimespec
                   return Double(t.tv_sec)+Double(t.tv_nsec)/1e9 >= start &&
                       part.info.st_ctimespec.tv_sec <= registered && part.info.st_mtimespec.tv_sec <= registered
               }),
               let project = ProjectRoot(path), ArtifactStamp.read(origin.path)?.generation == generation {
                packages.append(Package(runID:run,path:String(path.dropFirst(project.path.count+1)),
                                        generation:digest(root.key),hash:hash,bytes:bytes))
            }
        }
        for (hash,copies) in complete { add(copies,scope:"package",key:hash,size:lengths[hash]!) }
        let reported = Set(groups.flatMap { $0.copies.map(\.path) })
        guard !cancelled(), directories.values.allSatisfy(\.current),
              files.allSatisfy({ !reported.contains($0.path) || $0.current }),
              bundles.values.joined().allSatisfy(\.current) else { throw AgentError.conflict }
        let sorted = groups.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        let timedOut = reason != nil
        if reason == nil {
            if !deferred.isEmpty { reason = "read_budget" }
            else if !oversized.isEmpty { reason = needsLargerBudget ? "increase_budget" : "file_too_large" }
        }
        let remaining = timedOut ? max(1,files.count-examined) : deferred.count + oversized.count
        return Report(indexedAt:now,scanAt:scanAt,examined:examined,excluded:excluded,readBytes:readBytes,
                      groups:sorted,remaining:remaining,resumeCursor:(!timedOut && deferred.isEmpty) || !enumerationComplete ? nil : token.seal("dup_",[binding]),reason:reason)
    }
}
