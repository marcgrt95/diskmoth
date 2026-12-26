import Compression
import CryptoKit
import Darwin
import Foundation

/// File states that Codex leaves in a repository, one per step of a task. Nothing else points at them.
///
/// Only objects leave that no branch, tag, stash, reflog, index, worktree or lost commit reaches, and only
/// whole files: loose objects, and packs that hold nothing else. A normal clean-up of git would also drop
/// other lost work, so it is never used. The files wait in the private stage until git itself has confirmed
/// that the repository is complete without them. Until then every stop puts files and names back.
/// The index of every worktree is locked for that time, so no "git add" or "git commit" meets a gap.
struct StackCheckpoint {
    struct Ref: Codable, Equatable { let name, object: String }
    struct Part: Codable, Equatable {
        /// Relative to the objects folder.
        let path: String
        let inode: UInt64
        let birth, size, modified: Int64
        let generation: UInt32
    }
    struct Single: Codable, Equatable { let path, object: String; let bytes: Int64 }
    /// A file of the folder that holds the same bytes as an object, and how it looked when it was read.
    typealias Twin = StackTwin
    /// What a card needs. The amount and the names belong to the same reading.
    struct Check {
        let finding: StackCheckpoint?
        let bytes: Int64
        /// The largest first, at most 200.
        let unique: [Single]
        let uniqueCount: Int
        let history: Bool
        let hold: StackGate.Hold?
    }

    let repo: String
    let refs: [Ref]
    let parts: [Part]
    /// Blocks that become free. Objects have no clones, so this is exact.
    let bytes: Int64
    /// Objects that stay because their pack also holds other work.
    let mixed: Int
    /// Every version of a file that the folder does not contain right now. The dialog has to name them.
    let unique: [Single]
    /// Not part of the identity: a file may be saved again with the same content.
    let twins: [Twin]
    /// The repository has no commit at all. These states are the only earlier versions of the project.
    let history: Bool
    let changed: Int

    var id: String {
        digest([history ? "checkpoint-only":"checkpoint-1",repo]+refs.flatMap { [$0.name,$0.object] } +
               parts.flatMap { [$0.path,String($0.inode),String($0.birth),String($0.size),String($0.modified),String($0.generation)] } +
               unique.flatMap { [$0.path,$0.object] })
    }

    static let space = StackIndex.checkpointRefs+"/"

    static func refuse(_ code: String) -> AgentError { AgentError(code,dm("DiskMoth kann die Zwischenstände nicht sicher vom übrigen Projekt trennen."),4) }

    static func git(_ repo: String,_ arguments: [String],timeout: Double = 300,input: Data? = nil) throws -> Data {
        guard let result = execute("/usr/bin/git",["--no-optional-locks","--no-replace-objects","-c","core.hooksPath=/dev/null","-c","core.fsmonitor=false",
                                                  "-c","gc.auto=0","-c","maintenance.auto=false","-C",repo]+arguments,timeout:timeout,
                                   environment:["PATH":"/usr/bin:/bin","HOME":"/var/empty","LC_ALL":"C","GIT_TERMINAL_PROMPT":"0","GIT_NO_LAZY_FETCH":"1",
                                                "GIT_ALLOW_PROTOCOL":"","GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1"],clean:true,input:input),
              result.status == 0 else { throw refuse("git_failed") }
        return result.output
    }
    private static func lines(_ data: Data) -> [String] { String(decoding:data,as:UTF8.self).split(separator:"\n").map(String.init) }
    private static func object(_ s: String) -> Bool { [40,64].contains(s.utf8.count) && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }

    // MARK: Look, never write

    /// Never throws for a repository that has to wait. The reason is in `hold`.
    static func check(_ stack: Stack,db: AgentStore,service: StorageService,cancelled: () -> Bool = { false }) throws -> Check {
        guard stack.sign == .checkpoint else { throw refuse("package_invalid") }
        do {
            // The gate answers in a moment, git reads the whole store.
            if let hold = try held(stack.place,0,db,service,ignoring:"") {
                return Check(finding:nil,bytes:0,unique:[],uniqueCount:0,history:false,hold:hold)
            }
            let found = try read(stack.place,cancelled:cancelled)
            let hold = found.parts.isEmpty ? StackGate.Hold(code:"mixed_pack"):try held(found.repo,found.changed,db,service,ignoring:"")
            return Check(finding:hold == nil ? found:nil,bytes:found.bytes,unique:Array(found.unique.sorted { ($0.bytes,$1.path) > ($1.bytes,$0.path) }.prefix(200)),
                         uniqueCount:found.unique.count,history:found.history,hold:hold)
        } catch let e as AgentError {
            if cancelled() { throw e }
            return Check(finding:nil,bytes:0,unique:[],uniqueCount:0,history:false,hold:.init(code:e.code))
        }
    }

    /// A task in any worktree writes into the same store, wherever that worktree lies.
    private static func held(_ repo: String,_ changed: Int,_ db: AgentStore,_ service: StorageService,ignoring plan: String) throws -> StackGate.Hold? {
        let others = worktrees(repo).compactMap { name -> String? in
            guard !name.isEmpty, let link = try? String(contentsOfFile:repo+"/.git/"+name+"gitdir",encoding:.utf8) else { return nil }
            let folder = readablePath((link.trimmingCharacters(in:.whitespacesAndNewlines) as NSString).deletingLastPathComponent)
            var st = stat()
            return lstat(folder,&st) == 0 ? folder:nil
        }
        var gate = try StackGate(service.view(),db:db,now:service.clock(),ignoring:plan)
        gate.observe([repo]+others)
        // One reason can hide another, so every reason counts, also for a worktree elsewhere.
        return ([repo]+others).lazy.compactMap { gate.hold($0,changed:changed) }.first
    }

    /// Folders below ".git" that hold an index, "" for the main one.
    private static func worktrees(_ repo: String) -> [String] {
        var st = stat()
        let base = repo+"/.git/worktrees"
        return [""]+((try? FileManager.default.contentsOfDirectory(atPath:base)) ?? []).sorted()
            .filter { lstat(base+"/"+$0,&st) == 0 && st.st_mode & S_IFMT == S_IFDIR }.map { "worktrees/"+$0+"/" }
    }

    static func read(_ repo: String,lock: String? = nil,cancelled: () -> Bool = { false }) throws -> StackCheckpoint {
        guard sp_quiet_reads() == 0, StackGate.outside(repo) == nil else { throw refuse("outside") }
        let base = repo+"/.git"
        var st = stat()
        guard lstat(base,&st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid(),
              readablePath(String(decoding:try git(repo,["rev-parse","--path-format=absolute","--git-common-dir"]),as:UTF8.self)
                  .trimmingCharacters(in:.newlines)) == base else { throw refuse("unsupported") }
        func there(_ name: String) -> Bool { lstat(base+"/"+name,&st) == 0 }
        // Borrowed or missing objects: git could not answer for this repository alone.
        guard !["objects/info/alternates","objects/info/http-alternates","shallow"].contains(where:there) else { throw refuse("unsupported") }
        guard !["HEAD.lock","packed-refs.lock","gc.pid","objects/maintenance.lock"].contains(where:there),
              worktrees(repo).allSatisfy({ !there($0+"index.lock") || lock != nil && content(base+"/"+$0+"index.lock") == lock }) else { throw refuse("git_busy") }

        let refs = try lines(git(repo,["for-each-ref","--format=%(objectname) %(refname)",space])).compactMap { line -> Ref? in
            let f = line.split(separator:" ",maxSplits:1).map(String.init)
            return f.count == 2 && object(f[0]) && f[1].hasPrefix(space) ? Ref(name:f[1],object:f[0]):nil
        }.sorted { $0.name < $1.name }
        guard !refs.isEmpty, refs.count <= 1000 else { throw refuse(refs.isEmpty ? "changed":"too_large") }

        let all = try alone(repo), only: Set<String>
        if let all {
            let indexed = Set(lines(try git(repo,["rev-list","--objects","--no-object-names","--indexed-objects"])))
            let ids = all.filter { $0.value.kind == "tree" }.keys.sorted()
            only = Set(ids).union(try trees(repo,ids).values.joined().map(\.object)).intersection(all.keys).subtracting(indexed)
        } else { only = try reachable(repo,refs) }
        guard only.allSatisfy(object) else { throw refuse("git_failed") }

        // Whole files only.
        var names = [String](), covered = Set<String>()
        for id in only where there("objects/"+id.prefix(2)+"/"+id.dropFirst(2)) { names.append(id.prefix(2)+"/"+id.dropFirst(2)); covered.insert(id) }
        let packs = ((try? FileManager.default.contentsOfDirectory(atPath:base+"/objects/pack")) ?? []).sorted()
        guard !packs.contains(where:{ $0.hasSuffix(".promisor") || $0.hasPrefix("tmp_") || $0.hasPrefix("multi-pack-index") }) else { throw refuse("unsupported") }
        for name in packs where name.hasSuffix(".idx") {
            let stem = String(name.dropLast(4)), content = try index(base+"/objects/pack/"+name)
            guard !packs.contains(stem+".keep"), packs.contains(stem+".pack"), !content.isEmpty, content.allSatisfy(only.contains) else { continue }
            names += packs.filter { $0.hasPrefix(stem+".") }.map { "pack/"+$0 }
            covered.formUnion(content)
        }
        guard names.count <= StackSeal.maximum else { throw refuse("too_large") }
        var parts = [Part](), bytes: Int64 = 0, changed = 0
        for name in names.sorted() {
            guard !cancelled() else { throw AgentError.timeout }
            guard let part = Part(at:AT_FDCWD,base+"/objects/"+name,name), lstat(base+"/objects/"+name,&st) == 0,
                  st.st_uid == getuid(), st.st_nlink == 1, st.st_flags == 0 else { throw refuse("unsupported") }
            parts.append(part)
            bytes += Int64(st.st_blocks)*512
            changed = max(changed,Int(part.modified/1_000_000_000),st.st_ctimespec.tv_sec)
        }
        for ref in refs where lstat(base+"/"+ref.name,&st) == 0 { changed = max(changed,st.st_mtimespec.tv_sec) }
        let (unique,twins) = try singles(repo,refs,all?.filter { only.contains($0.key) } ?? objects(repo,only),cancelled)
        return StackCheckpoint(repo:repo,refs:refs,parts:parts,bytes:bytes,mixed:only.subtracting(covered).count,unique:unique,twins:twins,history:all != nil,changed:changed)
    }

    /// Objects that only the refs of the client lead to.
    private static func reachable(_ repo: String,_ refs: [Ref]) throws -> Set<String> {
        // Lost commits and trees are the last net for a person. They count like a branch.
        let lost = try lines(git(repo,["fsck","--connectivity-only","--unreachable","--no-progress"])).compactMap { line -> String? in
            let f = line.split(separator:" ").map(String.init)
            return f.count >= 3 && f[0] == "unreachable" && f[1] != "blob" && object(f[2]) ? f[2]:nil
        }
        guard lost.count <= 5000 else { throw refuse("too_large") }
        let heads = ["ORIG_HEAD","FETCH_HEAD","MERGE_HEAD","CHERRY_PICK_HEAD","REVERT_HEAD","REBASE_HEAD"].compactMap { name in
            (try? git(repo,["rev-parse","-q","--verify",name])).map { String(decoding:$0,as:UTF8.self).trimmingCharacters(in:.newlines) }
        }.filter(object)
        return Set(try lines(git(repo,["rev-list","--objects","--no-object-names"]+Set(refs.map(\.object)).sorted() +
                                      ["--not","--exclude="+space+"*","--all","--reflog","--indexed-objects"]+Set(lost+heads).sorted())))
    }

    /// Object names of one pack, from its index in the second format.
    private static func index(_ path: String) throws -> [String] {
        let data = try Data(contentsOf:URL(fileURLWithPath:path),options:.mappedIfSafe)
        func word(_ at: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(data[at+$1]) } }
        guard data.count > 1032, word(0) == 0xff744f63, word(4) == 2 else { throw refuse("unsupported") }
        let count = word(8+255*4)
        // Names, checksums and offsets per object, then two checksums of the whole. The rest are long offsets.
        let sizes = [20,32].filter { data.count >= 1032+count*($0+8)+2*$0 && (data.count-1032-count*($0+8)-2*$0) % 8 == 0 }
        guard let name = sizes.first(where:{ size in
            let sum = data.suffix(size)
            return Data(size == 20 ? Data(Insecure.SHA1.hash(data:data.dropLast(20))):Data(SHA256.hash(data:data.dropLast(32)))) == sum
        }) else { throw refuse("unsupported") }
        return (0..<count).map { i in data[(1032+i*name)..<(1032+(i+1)*name)].map { String(format:"%02x",$0) }.joined() }
    }

    /// Everything in the store, if nothing in it is history: no commit or tag, not even a lost one, no other ref,
    /// no reflog, no head that git left behind. Then only the client can have written its trees, and it replaces its ref
    /// with every step. The older ones are its own leftovers, not the last net of a person. A blob that no tree names is
    /// different: "git add" leaves one behind each time, so it may be the only earlier version of a file a person wrote.
    private static func alone(_ repo: String) throws -> [String:Object]? {
        guard try lines(git(repo,["for-each-ref","--format=%(refname)"])).allSatisfy({ $0.hasPrefix(space) }) else { return nil }
        func empty(_ folder: String) -> Bool {
            guard let list = FileManager.default.enumerator(atPath:folder) else { return true }
            for case let name as String in list {
                var st = stat()
                guard lstat(folder+"/"+name,&st) == 0, st.st_mode & S_IFMT == S_IFDIR || st.st_size == 0 else { return false }
            }
            return true
        }
        for name in worktrees(repo) {
            let base = repo+"/.git/"+name
            guard let list = try? FileManager.default.contentsOfDirectory(atPath:base), content(base+"HEAD")?.hasPrefix("ref: ") == true,
                  !list.contains(where:{ $0.hasSuffix("_HEAD") || $0.hasPrefix("BISECT_") ||
                      ["AUTO_MERGE","MERGE_AUTOSTASH","rebase-merge","rebase-apply","sequencer"].contains($0) }),
                  empty(base+"logs"), name.isEmpty || empty(base+"refs") else { return nil }
        }
        let all = try objects(repo,nil)
        return all.values.contains { $0.kind != "blob" && $0.kind != "tree" } ? nil:all
    }

    struct Object { let kind: String; let size: Int64 }
    /// Kind and size, in one call for all. Without names it lists the whole store.
    private static func objects(_ repo: String,_ names: Set<String>?) throws -> [String:Object] {
        if names?.isEmpty == true { return [:] }
        var result = [String:Object]()
        for line in lines(try git(repo,["cat-file","--batch-check"]+(names == nil ? ["--batch-all-objects","--unordered"]:[]),
                                  input:names.map { Data(($0.sorted().joined(separator:"\n")+"\n").utf8) })) {
            let f = line.split(separator:" ").map(String.init)
            guard f.count == 3, object(f[0]), let size = Int64(f[2]) else { throw refuse("git_failed") }
            result[f[0]] = Object(kind:f[1],size:size)
        }
        guard names.map({ $0.count == result.count }) ?? true else { throw refuse("git_failed") }
        return result
    }

    private struct Entry { let folder, link: Bool; let name, object: String }
    /// All trees in one call. Each answer is a line with the size, then the raw tree.
    private static func trees(_ repo: String,_ ids: [String]) throws -> [String:[Entry]] {
        guard let length = ids.first.map({ $0.utf8.count/2 }) else { return [:] }
        let raw = [UInt8](try git(repo,["cat-file","--batch"],input:Data((ids.joined(separator:"\n")+"\n").utf8)))
        var result = [String:[Entry]](), at = 0
        while at < raw.count {
            guard let end = raw[at...].firstIndex(of:10) else { throw refuse("git_failed") }
            let f = String(decoding:raw[at..<end],as:UTF8.self).split(separator:" ").map(String.init)
            guard f.count == 3, f[1] == "tree", let size = Int(f[2]), end+1+size < raw.count else { throw refuse("git_failed") }
            var p = end+1, list = [Entry]()
            let stop = p+size
            while p < stop {
                guard let gap = raw[p..<stop].firstIndex(of:32), let zero = raw[gap..<stop].firstIndex(of:0), zero+length < stop else { throw refuse("git_failed") }
                let mode = String(decoding:raw[p..<gap],as:UTF8.self)
                p = zero+1+length
                // The commit of a submodule is not part of this store.
                if mode != "160000" {
                    list.append(Entry(folder:mode == "40000",link:mode == "120000",name:String(decoding:raw[(gap+1)..<zero],as:UTF8.self),
                                      object:raw[(zero+1)..<p].map { String(format:"%02x",$0) }.joined()))
                }
            }
            result[f[0]] = list
            at = stop+1
        }
        guard result.count == ids.count else { throw refuse("git_failed") }
        return result
    }

    /// A version counts as present only if one of its paths holds exactly these bytes right now. Every other one gets a line,
    /// also from a tree that nothing names any more. A blob without a tree has no path, only its size.
    private static func singles(_ repo: String,_ refs: [Ref],_ kinds: [String:Object],_ cancelled: () -> Bool) throws -> (unique: [Single],twins: [Twin]) {
        let trees = try trees(repo,kinds.filter { $0.value.kind == "tree" }.keys.sorted())
        let inner = Set(trees.values.joined().filter(\.folder).map(\.object))
        var paths = [String:[String:Bool]](), seen = Set<String>(), count = 0
        func walk(_ tree: String,_ above: String) throws {
            guard let list = trees[tree], seen.insert(tree+above).inserted else { return }
            for e in list {
                if e.folder { try walk(e.object,above+e.name+"/"); continue }
                guard kinds[e.object] != nil else { continue }
                count += 1
                guard count <= 2_000_000 else { throw refuse("too_large") }
                paths[e.object,default:[:]][above+e.name] = e.link
            }
        }
        for tree in Set(refs.map(\.object)).union(trees.keys.filter { !inner.contains($0) }) { try walk(tree,"") }
        var result = [Single](), twins = [Twin]()
        for (id,o) in kinds where o.kind == "blob" {
            guard !cancelled() else { throw AgentError.timeout }
            var twin: Twin?
            for (path,link) in paths[id] ?? [:] where twin == nil {
                // Looked at before it is read, so a later write always shows.
                let before = look(repo+"/"+path)
                if hash(repo+"/"+path,o.size,link,id.utf8.count) == id { twin = Twin(path:path,look:before) }
            }
            if let twin { twins.append(twin) } else { result.append(Single(path:paths[id]?.keys.min() ?? "",object:id,bytes:o.size)) }
        }
        return (result.sorted { ($0.path,$0.object) < ($1.path,$1.object) },twins)
    }
    private static func look(_ path: String) -> String { StackTwin.look(path) }

    private static func hash(_ path: String,_ size: Int64,_ link: Bool,_ length: Int) -> String? {
        var st = stat(), one = Insecure.SHA1(), two = SHA256()
        guard lstat(path,&st) == 0, st.st_size == size, st.st_mode & S_IFMT == (link ? S_IFLNK:S_IFREG), local_data(&st) != 0 else { return nil }
        func add(_ raw: UnsafeRawBufferPointer) { if length == 40 { one.update(bufferPointer:raw) } else { two.update(bufferPointer:raw) } }
        Array("blob \(size)\0".utf8).withUnsafeBytes(add)
        if link {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath:path) else { return nil }
            Array(target.utf8).withUnsafeBytes(add)
        } else {
            let fd = open_local_file(path)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard StackBytes.pieces(fd,size,{ add($0); return true }) else { return nil }
        }
        return (length == 40 ? Array(one.finalize()):Array(two.finalize())).map { String(format:"%02x",$0) }.joined()
    }

    // MARK: Remove

    private struct Journal: Codable { let refs: [Ref]; let parts: [Part]; let locks: [String]; let twins: [Twin] }

    // MARK: Lock

    /// Says who holds the lock, for a person who finds the file, and for the recovery.
    private static func sign(_ plan: String) -> String { "DiskMoth \(plan)\n" }
    private static func content(_ path: String) -> String? {
        let fd = open(path,O_RDONLY|O_NOFOLLOW_ANY|O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buffer = [UInt8](repeating:0,count:200)
        let n = Darwin.read(fd,&buffer,200)
        return n > 0 ? String(decoding:buffer.prefix(n),as:UTF8.self):nil
    }
    /// Complete from its first moment: written in the stage, then renamed without replacing. A lock without
    /// our words in it would block the repository, and nobody could tell whose it is.
    private static func lock(_ repo: String,_ stage: MergeStage,_ name: String,_ locks: [String]) throws -> String? {
        for (i,path) in locks.enumerated() {
            let folder = open(repo+"/.git/"+(path as NSString).deletingLastPathComponent,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
            guard folder >= 0 else { return "changed" }
            defer { close(folder) }
            let temporary = name+".lock\(i)"
            try write(stage,temporary,Data(sign(String(name.dropLast(2))).utf8))
            if sp_restore(stage.fd,temporary,folder,"index.lock") != 0 {
                let code = errno
                unlinkat(stage.fd,temporary,0)
                return code == EEXIST ? "git_busy":code == EXDEV ? "other_volume":"not_permitted"
            }
        }
        return nil
    }
    private static func unlock(_ repo: String,_ stage: MergeStage,_ name: String,_ locks: [String]) {
        for (i,path) in locks.enumerated() {
            unlinkat(stage.fd,name+".lock\(i)",0)
            if content(repo+"/.git/"+path) == sign(String(name.dropLast(2))) { unlink(repo+"/.git/"+path) }
        }
    }

    /// Only the native app supplies the confirmation. The dialog has to name `unique`.
    static func perform(_ db: AgentStore,service: StorageService,finding: StackCheckpoint,confirm: (StackCheckpoint) -> Bool,
                        cancelled: @escaping () -> Bool = { false },progress: @escaping (StackRun.Step) -> Void = { _ in },
                        checkpoint: @escaping StackRun.Checkpoint = { _,_,_ in }) throws -> StackRun.Report? {
        let repo = finding.repo, plan = randomID("stack_"), name = plan+"-1", stage = try MergeStage(service.archive)
        let unit = StackUnit(path:repo,proof:.chosen,witness:nil,product:nil,bytes:finding.bytes,files:finding.parts.count,born:finding.changed,
                             changed:finding.changed,seal:finding.id,witnessSeal:nil)
        var report = StackRun.Report()
        func free() throws -> StackGate.Hold? {
            let hold = try StackGate.patient(cancelled) { try held(repo,finding.changed,db,service,ignoring:plan) }
            report.saw(hold?.programs ?? [])
            return hold
        }
        /// Under the own lock once more, because an "add" may have used an object until now.
        func blocked(_ lock: String? = nil) throws -> (code: String?,now: StackCheckpoint?) {
            if let hold = try free() { return (hold.code,nil) }
            do {
                let now = try read(repo,lock:lock,cancelled:cancelled)
                return (now.id == finding.id ? nil:"changed",now)
            } catch let e as AgentError { return (cancelled() ? "cancelled":e.code,nil) }
        }
        guard !finding.parts.isEmpty else { throw refuse("nothing_ready") }
        if let code = try blocked().code { report.skip(unit,code); return report }
        guard confirm(finding) else { return nil }
        if let hold = try free() { report.skip(unit,hold.code); return report }

        report.action = randomID("clear_")
        report.before = service.capacityReading()
        let locks = worktrees(repo).map { $0+"index.lock" }
        let now = service.clock(), list = try JSONEncoder().encode(Journal(refs:finding.refs,parts:finding.parts,locks:locks,twins:finding.twins))
        try db.run("PRAGMA synchronous=FULL")
        guard mkdirat(stage.fd,name,0o700) == 0, let object = StackObject.at(stage.fd,name) else { throw AgentError.store }
        try write(stage,name+".list",list)
        try db.transaction {
            let claims = try db.rows("""
                SELECT path FROM plan_claims UNION SELECT targetKey FROM clone_items WHERE state NOT IN ('completed','failed')
                """).map { $0[0] }
            guard !claims.contains(where:{ overlaps($0,repo) }) else { throw AgentError("candidate_reserved",dm("Der Ordner ist schon für einen anderen Vorgang reserviert."),4) }
            try db.run("INSERT INTO clone_plans VALUES(?,?,3,?,?,?,'needs_recovery',?,?,NULL,1,?)",
                       [plan,finding.id,String(try db.revision()),report.action,String(now+86400),String(now),report.before.map(String.init),String(now)])
            try db.run("""
                INSERT INTO clone_items(planID,seq,sourceKey,targetKey,sourceID,targetGeneration,oldPrivateBytes,temporaryName,contentDigest,state)
                VALUES(?,1,?,?,?,?,?,?,?,'swap_intent')
                """,[plan,repo,repo,object.key(stage.volume),mark+finding.id,String(finding.bytes),name,sum(list)])
            try bind(db,plan,false)
            try db.reading(report.action,phase:"before",at:now,free:report.before)
        }
        func ends(_ state: String,_ reason: String) throws {
            try db.run("UPDATE clone_items SET state=?,reason=? WHERE planID=?",[state,reason,plan])
            unlinkat(stage.fd,name+".list",0)
        }
        func back(_ reason: String) throws {
            defer { unlock(repo,stage,name,locks) }
            report.returned = true
            if let trouble = restore(repo,stage,name,finding.refs,finding.parts) {
                try db.run("UPDATE clone_items SET reason=? WHERE planID=?",[trouble,plan])
                report.unresolved.append(.init(path:repo,bytes:finding.bytes,reason:trouble,kept:stage.path+"/"+name))
            } else { try ends("failed",reason); report.skip(unit,reason) }
        }
        do {
            try checkpoint("swap_intent",repo,stage.path+"/"+name)
            var reason = try lock(repo,stage,name,locks), twins = [Twin]()
            if reason == nil {
                try checkpoint("locked",repo,stage.path+"/"+name)
                let look = try blocked(sign(plan))
                reason = look.code; twins = look.now?.twins ?? []
            }
            if reason == nil {
                progress(.init(phase:.moving,done:0,total:1,bytes:0))
                // Names first. A repository never points at an object that is not there.
                for ref in finding.refs where reason == nil {
                    if (try? git(repo,["update-ref","--no-deref","-d",ref.name,ref.object])) == nil { reason = "changed" }
                }
                try checkpoint("unnamed",repo,stage.path+"/"+name)
            }
            if reason == nil {
                reason = try move(repo,stage,name,finding.parts)
                try checkpoint("moved",repo,stage.path+"/"+name)
            }
            if reason == nil {
                let hold = try StackGate.patient(cancelled) {
                    try held(repo,finding.changed,db,service,ignoring:plan) ?? settled(repo,stage,name,finding,cancelled)
                }
                reason = hold?.code
                report.saw(hold?.programs ?? [])
            }
            // The lock is still ours, nobody added a worktree, and every version that counted as present still is.
            if reason == nil {
                if worktrees(repo).map({ $0+"index.lock" }) != locks || locks.contains(where:{ content(repo+"/.git/"+$0) != sign(plan) }) ||
                    twins.contains(where:{ look(repo+"/"+$0.path) != $0.look }) { reason = "changed" }
            }
            if let reason { try back(reason) } else {
                guard sp_flush(stage.fd) == 0 else { throw AgentError.store }
                try db.run("UPDATE clone_items SET state='verified' WHERE planID=?",[plan])
                try checkpoint("verified",repo,stage.path+"/"+name)
                // The last moment for a stop. What the app shows after this may no longer promise a way back.
                if cancelled() { try back("cancelled") } else {
                progress(.init(phase:.removing,done:0,total:1,bytes:0))
                try db.transaction {
                    try bind(db,plan,true)
                    try db.run("UPDATE clone_items SET state='retire_intent' WHERE planID=?",[plan])
                }
                try checkpoint("retire_intent",repo,stage.path+"/"+name)
                let result = clear(stage,name,finding.parts) { try checkpoint($0,repo,stage.path+"/"+name) }
                unlock(repo,stage,name,locks)
                report.bytes = result.bytes
                if let trouble = result.reason {
                    try db.run("UPDATE clone_items SET reason=? WHERE planID=?",[trouble,plan])
                    report.unresolved.append(.init(path:repo,bytes:finding.bytes,reason:trouble,kept:stage.path+"/"+name))
                } else {
                    try ends("completed","")
                    report.removedCount = 1; report.removed = [.init(path:repo,bytes:finding.bytes)]
                }
                }
            }
        } catch {
            try? StackRun.recover(db,archive:service.archive,plan:plan)
            throw error as? AgentError ?? AgentError("needs_recovery",dm("Das Löschen wurde unterbrochen. DiskMoth schließt es beim nächsten Start ab."),4)
        }
        report.after = service.capacityReading()
        try db.transaction {
            try db.run("UPDATE clone_plans SET state=?,freeAfter=?,updatedAt=?,revision=revision+1 WHERE id=?",
                       [!report.unresolved.isEmpty ? "needs_recovery":report.removedCount > 0 ? "completed":"failed",
                        report.after.map(String.init),String(service.clock()),plan])
            try db.reading(report.action,phase:"after",at:service.clock(),free:report.after)
            try db.run("UPDATE meta SET resultRevision=resultRevision+1")
        }
        return report
    }

    /// Tells the recovery of StackRun which rows are ours.
    static let mark = "cp:"
    private static func sum(_ data: Data) -> String { SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() }
    private static func bind(_ db: AgentStore,_ plan: String,_ committed: Bool) throws {
        guard let row = try StackRun.rows(db,plan).first else { throw AgentError.store }
        try db.run("UPDATE clone_items SET metadataDigest=? WHERE planID=?",[StackRun.bond(row,db.secret,committed:committed),plan])
    }
    private static func write(_ stage: MergeStage,_ name: String,_ data: Data) throws {
        let fd = openat(stage.fd,name,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd >= 0 else { throw refuse(errno == ENOSPC ? "disk_full":"store_unavailable") }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        do { try file.write(contentsOf:data) } catch { unlinkat(stage.fd,name,0); throw refuse("disk_full") }
        guard fsync(fd) == 0 else { throw refuse("store_unavailable") }
    }

    private static func objects(_ repo: String) -> Int32 { open(repo+"/.git/objects",O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC) }
    /// The path below the objects folder has exactly one folder in between, "ab" or "pack".
    private static func folder(_ base: Int32,_ part: Part) -> (fd: Int32,name: String)? {
        let f = part.path.split(separator:"/",omittingEmptySubsequences:false).map(String.init)
        guard f.count == 2, f[0] == "pack" || f[0].utf8.count == 2 && f[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !f[1].isEmpty, f[1] != ".", f[1] != ".." else { return nil }
        let fd = openat(base,f[0],O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        return fd < 0 ? nil:(fd,f[1])
    }

    private static func move(_ repo: String,_ stage: MergeStage,_ name: String,_ parts: [Part]) throws -> String? {
        let base = objects(repo), dir = openat(stage.fd,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        defer { if base >= 0 { close(base) }; if dir >= 0 { close(dir) } }
        guard base >= 0, dir >= 0 else { return "changed" }
        for (i,part) in parts.enumerated() {
            guard let (fd,leaf) = folder(base,part) else { return "changed" }
            defer { close(fd) }
            guard Part(at:fd,leaf,part.path) == part else { return "changed" }
            guard sp_restore(fd,leaf,dir,String(i)) == 0 else { return errno == EXDEV ? "other_volume":"not_permitted" }
        }
        return nil
    }

    /// git reuses an object it already has and renews its date. Such a sign means somebody needs it again.
    private static func settled(_ repo: String,_ stage: MergeStage,_ name: String,_ finding: StackCheckpoint,_ cancelled: () -> Bool) throws -> StackGate.Hold? {
        func no(_ code: String) -> StackGate.Hold { .init(code:code) }
        let activity = Activity.capture(under:[stage.path],objects:true)
        guard activity.openFilesRead, activity.processListRead else { return no("activity_unknown") }
        let users = finding.parts.reduce(Set<Int32>()) { $0.union(activity.holding(stage.device,$1.inode)) }
        guard users.isEmpty else { return .init(code:"process_open",programs:activity.names(users)) }
        guard (try? git(repo,["fsck","--connectivity-only","--no-dangling","--no-progress"])) != nil else { return no("still_needed") }
        // The rule for a store without history needs a store without history, up to this moment.
        guard try !finding.history || alone(repo) != nil else { return no("still_needed") }
        // Dates last. A program that wanted an object until now has left its mark.
        let dir = openat(stage.fd,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard dir >= 0 else { return no("changed") }
        defer { close(dir) }
        for (i,part) in finding.parts.enumerated() where Part(at:dir,String(i),part.path) != part { return no("still_needed") }
        return cancelled() ? no("cancelled"):nil
    }

    /// A zlib stream: two bytes of head, deflate, four bytes of checksum. The name of the object is the stronger check.
    private static func inflate(_ fd: Int32,_ length: Int64,_ take: (UnsafeRawBufferPointer) -> Bool) -> Bool {
        let chunk = 256*1024, state = UnsafeMutablePointer<compression_stream>.allocate(capacity:1)
        defer { state.deallocate() }
        var part = [UInt8](repeating:0,count:chunk), out = part, at: Int64 = 2
        let end = length-4
        guard pread(fd,&part,2,0) == 2, part[0] & 15 == 8, part[1] & 32 == 0, (Int(part[0])<<8 | Int(part[1])) % 31 == 0,
              compression_stream_init(state,COMPRESSION_STREAM_DECODE,COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return false }
        defer { compression_stream_destroy(state) }
        while at < end {
            let n = pread(fd,&part,Int(min(Int64(chunk),end-at)),at)
            guard n > 0 else { return false }
            at += Int64(n)
            let done = part.withUnsafeBufferPointer { source -> Bool? in
                state.pointee.src_ptr = source.baseAddress!; state.pointee.src_size = n
                while true {
                    let (status,ok) = out.withUnsafeMutableBytes { target -> (compression_status,Bool) in
                        state.pointee.dst_ptr = target.bindMemory(to:UInt8.self).baseAddress!; state.pointee.dst_size = chunk
                        let status = compression_stream_process(state,at == end ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue):0)
                        let made = chunk-state.pointee.dst_size
                        return (status,made == 0 || take(UnsafeRawBufferPointer(rebasing:target[..<made])))
                    }
                    guard ok, status != COMPRESSION_STATUS_ERROR else { return false }
                    if status == COMPRESSION_STATUS_END { return state.pointee.src_size == 0 && at == end }
                    if state.pointee.dst_size > 0 { return at == end ? false:nil }
                }
            }
            if let done { return done }
        }
        return false
    }

    /// The file is a complete loose object of exactly this name.
    private static func intact(_ path: String,_ id: String) -> Bool {
        let fd = open_local_file(path)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat(), one = Insecure.SHA1(), two = SHA256(), size: Int64 = 0, head = [UInt8](), expected: Int64?
        guard fstat(fd,&st) == 0, st.st_size > 2 else { return false }
        func take(_ part: UnsafeRawBufferPointer) -> Bool {
            if id.utf8.count == 40 { one.update(bufferPointer:part) } else { two.update(bufferPointer:part) }
            size += Int64(part.count)
            if expected == nil {
                head += part.prefix(64-min(64,head.count))
                guard let end = head.firstIndex(of:0) else { return head.count < 64 }
                let f = String(decoding:head[..<end],as:UTF8.self).split(separator:" ")
                guard f.count == 2, ["blob","tree","commit","tag"].contains(f[0]), let n = Int64(f[1]), n >= 0 else { return false }
                expected = Int64(end)+1+n
            }
            return size <= expected!
        }
        guard inflate(fd,st.st_size,take), size == expected else { return false }
        return (id.utf8.count == 40 ? Array(one.finalize()):Array(two.finalize())).map { String(format:"%02x",$0) }.joined() == id
    }

    /// Files first, then the names. nil when everything is back.
    private static func restore(_ repo: String,_ stage: MergeStage,_ name: String,_ refs: [Ref],_ parts: [Part]) -> String? {
        let base = objects(repo), dir = openat(stage.fd,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        defer { if base >= 0 { close(base) }; if dir >= 0 { close(dir) } }
        guard base >= 0 else { return "folder_missing" }
        var trouble: String?
        if dir >= 0 {
            for (i,part) in parts.enumerated() {
                guard let now = Part(at:dir,String(i),part.path) else { continue }
                guard now.inode == part.inode, now.birth == part.birth else { return "identity_unverified" }
                // git removes empty folders on its own.
                if let first = part.path.split(separator:"/").first { mkdirat(base,String(first),0o755) }
                guard let (fd,leaf) = folder(base,part) else { return "folder_missing" }
                defer { close(fd) }
                if sp_restore(dir,String(i),fd,leaf) != 0 {
                    // The name alone proves nothing: the file there may be empty or half written.
                    let there = repo+"/.git/objects/"+part.path, ours = stage.path+"/"+name+"/"+String(i)
                    guard errno == EEXIST else { return "restore_failed" }
                    guard part.path.hasPrefix("pack/") ? StackBytes.same(there,ours):intact(there,part.path.replacingOccurrences(of:"/",with:"")) else {
                        trouble = "original_exists"; continue
                    }
                    guard case .gone = StackExit(stage,name).remove(dir,String(i),i,folder:false,{ Part(at:$0,$1,part.path)?.inode == part.inode }) else { return "restore_failed" }
                }
            }
            if let trouble { return trouble }
            guard unlinkat(stage.fd,name,AT_REMOVEDIR) == 0 else { return "foreign_content" }
        }
        for ref in refs where (try? git(repo,["rev-parse","-q","--verify",ref.name])) == nil {
            guard (try? git(repo,["update-ref","--no-deref",ref.name,ref.object,String(repeating:"0",count:ref.object.utf8.count)])) != nil else { return "restore_failed" }
        }
        fsync(stage.fd)
        return nil
    }

    private static func clear(_ stage: MergeStage,_ name: String,_ parts: [Part],step: @escaping (String) throws -> Void = { _ in }) -> (bytes: Int64,reason: String?) {
        let dir = openat(stage.fd,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard dir >= 0 else { return (0,errno == ENOENT ? nil:"remove_failed") }
        defer { close(dir) }
        var bytes: Int64 = 0
        let exit = StackExit(stage,name)
        for (i,part) in parts.enumerated() {
            var st = stat()
            if fstatat(dir,String(i),&st,AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { continue }
            guard Part(at:dir,String(i),part.path) == part else { return (bytes,"late_change") }
            if i == 0 { do { try step("at_remove") } catch { return (bytes,"remove_failed") } }
            exit.pause = i == 0 ? { try? step("leaving") }:{}
            switch exit.remove(dir,String(i),i,folder:false,{ Part(at:$0,$1,part.path) == part }) {
            case .gone(let own): bytes += own
            case .changed: return (bytes,"late_change")
            case .foreign, .failed: return (bytes,"remove_failed")
            }
            if i == 0 { do { try step("removing") } catch { return (bytes,"remove_failed") } }
        }
        guard unlinkat(stage.fd,name,AT_REMOVEDIR) == 0 else { return (bytes,"foreign_content") }
        fsync(stage.fd)
        return (bytes,nil)
    }

    /// Called by the recovery of StackRun after it has checked the row.
    static func resolve(_ row: [String],_ stage: MergeStage,committed: Bool) -> (state: String?,reason: String,bytes: Int64) {
        let repo = row[3], name = row[5], fd = openat(stage.fd,name+".list",O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
        guard fd >= 0, let data = try? FileHandle(fileDescriptor:fd,closeOnDealloc:true).readToEnd(), sum(data) == row[8],
              let journal = try? JSONDecoder().decode(Journal.self,from:data), journal.refs.allSatisfy({ $0.name.hasPrefix(space) && object($0.object) }),
              journal.locks.allSatisfy({ ($0 == "index.lock" || $0.hasPrefix("worktrees/") && $0.hasSuffix("/index.lock")) && !$0.contains("..") })
        else { return (nil,"journal_invalid",0) }
        defer { unlock(repo,stage,name,journal.locks) }
        if let staged = StackObject.at(stage.fd,name), staged.key(stage.volume) != row[6] { return (nil,"identity_unverified",0) }
        let back = StackExit.collect(stage,name) { fd,item,index in
            let dir = openat(stage.fd,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
            guard dir >= 0 else { return false }
            defer { close(dir) }
            return journal.parts.indices.contains(index) && sp_restore(fd,item,dir,String(index)) == 0
        }
        guard back else { return (nil,"foreign_content",0) }
        // Whole means that every file is here or in its place again. Then it goes back, also after the commit.
        let whole = journal.parts.enumerated().allSatisfy { i,part in
            [stage.path+"/"+name+"/"+String(i),repo+"/.git/objects/"+part.path].contains { p in
                Part(at:AT_FDCWD,p,part.path).map { $0.inode == part.inode && $0.birth == part.birth } == true
            }
        }
        if committed, !whole {
            // A version that counted as present must still be. Otherwise the last copy of it could be in here.
            guard journal.twins.allSatisfy({ look(repo+"/"+$0.path) == $0.look }) else { return (nil,"kept_missing",0) }
            let result = clear(stage,name,journal.parts)
            return result.reason == nil ? ("completed","reconciled",result.bytes):(nil,result.reason!,result.bytes)
        }
        if let trouble = restore(repo,stage,name,journal.refs,journal.parts) { return (nil,trouble,0) }
        return ("failed","restored",0)
    }
}

extension StackCheckpoint.Part {
    init?(at dir: Int32,_ name: String,_ path: String) {
        var st = stat(), generation: UInt32 = 0, rules: UInt32 = 0
        guard fstatat(dir,name,&st,AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT == S_IFREG,
              sp_trait(dir,name,&generation,&rules) == 0, rules == 0 else { return nil }
        self.init(path:path,inode:st.st_ino,birth:Int64(st.st_birthtimespec.tv_sec)*1_000_000_000+Int64(st.st_birthtimespec.tv_nsec),size:st.st_size,
                  modified:Int64(st.st_mtimespec.tv_sec)*1_000_000_000+Int64(st.st_mtimespec.tv_nsec),generation:generation)
    }
}
