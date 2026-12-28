import CryptoKit
import Darwin
import Foundation

/// Identity without the change time, which every rename updates.
struct FileObject: Equatable {
    let device: Int32
    let inode: UInt64
    let birth, size, modified: Int64

    init(_ st: stat) {
        let file = TwinIndex.File("",st)
        device = file.device; inode = file.inode; birth = file.birth; size = file.size; modified = file.modified
    }
    static func at(_ dir: Int32,_ name: String) -> FileObject? {
        var st = stat()
        guard fstatat(dir,name,&st,AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
        return FileObject(st)
    }
    static func of(_ fd: Int32) -> FileObject? {
        var st = stat()
        return fstat(fd,&st) == 0 ? FileObject(st):nil
    }
    /// Survives a restart. Device numbers do not.
    func key(_ volume: String) -> String { digest([volume,String(inode),String(birth)]) }

    // Used by the duplicate index and the reuse check.
    static func version(_ st: stat) -> String {
        let file = TwinIndex.File("",st)
        return digest([file.object,String(file.size),String(file.modified),String(st.st_uid),String(st.st_gid),
                       String(st.st_mode),String(st.st_flags)])
    }
    static func indexed(_ path: String,_ info: stat) -> String? {
        let fd = open_local_file(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var uuid = [CChar](repeating:0,count:37), current = stat()
        guard fstat(fd,&current) == 0, version(current) == version(info), sp_uuid(fd,&uuid) == 1 else { return nil }
        return FileObject(info).key(String(cString:uuid))
    }
}

/// Folder and file held open. A path alone never identifies what a swap touches.
final class PinnedFile {
    let approved: TwinIndex.File
    let object: FileObject
    let fd, dir: Int32
    let name: String
    private(set) var info = stat()

    init?(_ file: TwinIndex.File) {
        let parent = (file.path as NSString).deletingLastPathComponent
        approved = file
        name = (file.path as NSString).lastPathComponent
        dir = open(parent,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
        fd = dir < 0 ? -1:openat(dir,name,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK)
        var folder = stat()
        let ok = fd >= 0 && fstat(fd,&info) == 0
        object = FileObject(info)
        guard ok, fstat(dir,&folder) == 0, folder.st_uid == getuid(), folder.st_mode & 0o022 == 0,
              folder.st_dev == info.st_dev, sp_plain(fd) == 1, valid else { return nil }
    }
    deinit {
        if fd >= 0 { close(fd) }
        if dir >= 0 { close(dir) }
    }
    /// Still the approved version, still under the approved name.
    var valid: Bool {
        var st = stat()
        return fstat(fd,&st) == 0 && TwinIndex.File(approved.path,st) == approved &&
            TwinIndex.File.read(approved.path) == approved
    }
}

/// Private place for a clone before the swap and for the old version after it.
/// It sits beside the archive, so a project never shows a second file.
final class MergeStage {
    let path, volume: String
    let fd: Int32
    let device: Int32

    init(_ archive: Archive) throws {
        path = Archive.physical(archive.folder)+"/ablage"
        if mkdir(path,0o700) != 0 && errno != EEXIST { throw AgentError.store }
        fd = open(path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
        var st = stat(), uuid = [CChar](repeating:0,count:37)
        let ok = fd >= 0 && fstat(fd,&st) == 0 && st.st_uid == getuid() && st.st_mode & 0o077 == 0
        device = st.st_dev
        guard ok, sp_apfs(fd) == 1, sp_uuid(fd,&uuid) == 1 else {
            volume = ""
            throw AgentError("unsupported",dm("Die Ablage von DiskMoth liegt nicht auf einem lokalen APFS-Volume."),4)
        }
        volume = String(cString:uuid)
    }
    deinit { if fd >= 0 { close(fd) } }
}

enum FileBytes {
    /// Reads to the end. nil when a byte differs, a read fails or the run was stopped.
    static func hash(_ fd: Int32,_ size: Int64,equal other: Int32? = nil,stopped: () -> Bool = { false }) -> String? {
        var hash = SHA256(), left = Data(count:Int(min(4*mib,max(1,size)))), right = other == nil ? Data():left, offset: Int64 = 0
        while offset < size {
            let count = Int(min(Int64(left.count),size-offset))
            guard !stopped(), left.withUnsafeMutableBytes({ pread(fd,$0.baseAddress,count,offset) }) == count else { return nil }
            if let other {
                guard right.withUnsafeMutableBytes({ pread(other,$0.baseAddress,count,offset) }) == count,
                      left.withUnsafeBytes({ a in right.withUnsafeBytes { memcmp(a.baseAddress!,$0.baseAddress!,count) == 0 } })
                else { return nil }
            }
            hash.update(data:count == left.count ? left:left.prefix(count))
            offset += Int64(count)
        }
        var extra: UInt8 = 0
        guard pread(fd,&extra,1,size) == 0 else { return nil }
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }
}

/// Replaces approved copies by APFS clones of one kept source, file by file.
///
/// The order protects content at every point: a complete clone waits in the private stage,
/// one atomic rename exchanges both names, and the old version leaves only after no process
/// holds it and every byte of it is proven to be in place. A stop at any step leaves a
/// complete file at the project path.
final class MergeRun {
    struct Report {
        let action: String
        var completed = 0
        var bytes: Int64 = 0
        var skipped = [String:Int]()
        var unresolved = 0
        var cancelled = false
        var before, after: Int64?
        var freed: Int64? { before.flatMap { a in after.map { $0-a } } }
    }
    struct Step { let done, total: Int; let bytes: Int64 }
    typealias Checkpoint = (_ stage: String,_ target: String,_ staged: String) throws -> Void

    private final class Entry {
        let seq: Int
        let item: MergePackage.Item
        let name: String
        var source, target: PinnedFile!
        var clone: Int32 = -1
        var object: FileObject?
        init(_ seq: Int,_ item: MergePackage.Item,_ name: String) { self.seq = seq; self.item = item; self.name = name }
        /// An open descriptor keeps the blocks of a removed file. Nothing may outlive its batch.
        func release() {
            source = nil; target = nil
            if clone >= 0 { close(clone); clone = -1 }
        }
        deinit { release() }
    }

    /// What one dialog and the journal can hold. The rest follows in the next run.
    static let maximum = 10_000
    /// Files per step, five descriptors each. macOS starts an app with room for 256 of them.
    static let batch: Int = {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE,&limit) == 0 else { return 32 }
        return max(32,min(256,(Int(min(limit.rlim_cur,65_536))-256)/6))
    }()
    private let db: AgentStore
    private let service: StorageService
    private let view: StorageView
    private let stage: MergeStage
    private let package: MergePackage
    private let plan = randomID("clone_")
    private let cancelled: () -> Bool
    private let progress: (Step) -> Void
    private let checkpoint: Checkpoint
    private var report = Report(action:randomID("merge_"))

    private init(_ package: MergePackage,_ view: StorageView,db: AgentStore,service: StorageService,
                 cancelled: @escaping () -> Bool,progress: @escaping (Step) -> Void,checkpoint: @escaping Checkpoint) throws {
        self.package = package; self.view = view; self.db = db; self.service = service
        self.cancelled = cancelled; self.progress = progress; self.checkpoint = checkpoint
        stage = try MergeStage(service.archive)
    }

    /// Only the native app supplies the confirmation. CLI, MCP and stored requests cannot.
    /// The dialog shows exactly the versions that this call may replace. Nothing is added later.
    static func perform(_ db: AgentStore,service: StorageService,confirm: (MergePackage) -> Bool,
                        cancelled: @escaping () -> Bool = { false },progress: @escaping (Step) -> Void = { _ in },
                        checkpoint: @escaping Checkpoint = { _,_,_ in }) throws -> Report? {
        try slim(db)
        let view = service.view()
        let limit = try room(db)
        guard limit > 0 else { throw AgentError("store_full",dm("Kein Platz für weitere Aufträge."),4) }
        guard let found = try MergePackage.read(view,db:db,limit:limit) else {
            throw AgentError("index_missing",dm("Der Vergleich gleicher Dateien fehlt noch."),3)
        }
        let known = TwinRules.ignored(found.items.flatMap { [$0.source.path,$0.target.path] })
        let items = found.items.filter { known.contains($0.source.path) && known.contains($0.target.path) }
        let package = MergePackage(items:items,held:found.held,at:found.at,indexedAt:found.indexedAt,
                                   revision:found.revision,coverage:found.coverage)
        guard !package.items.isEmpty else {
            throw AgentError("nothing_ready",dm("Der Bestand hat sich geändert. Du kannst gerade keine Kopien zusammenlegen."),4)
        }
        guard confirm(package) else { return nil }
        guard try db.revision() == package.revision else {
            throw AgentError("policy_changed",dm("Die Schutzregeln haben sich geändert. Prüfe die Auswahl erneut."),4)
        }
        let run = try MergeRun(package,view,db:db,service:service,cancelled:cancelled,progress:progress,checkpoint:checkpoint)
        return try run.start()
    }

    /// Finished runs keep their reasons and amounts for the receipt. Their paths would fill the store, so only
    /// the latest run keeps them.
    private static func slim(_ db: AgentStore) throws {
        try db.run("""
            UPDATE clone_items SET sourceKey=NULL,targetKey=NULL,sourceID=NULL,targetID=NULL,sourceGeneration=NULL,targetGeneration=NULL,
              contentDigest=NULL,temporaryName=NULL,cloneID=NULL WHERE targetKey IS NOT NULL AND state IN ('completed','failed') AND planID IN
            (SELECT id FROM clone_plans WHERE ruleVersion=2 AND state IN ('completed','failed') AND id NOT IN
              (SELECT id FROM clone_plans WHERE ruleVersion=2 ORDER BY confirmedAt DESC,updatedAt DESC LIMIT 1))
            """)
    }
    /// A run must never end because its journal is full. Half of the free room stays for everything else.
    static func room(_ db: AgentStore) throws -> Int {
        func number(_ name: String) throws -> Int { Int(try db.scalar("PRAGMA "+name) ?? "") ?? 0 }
        return try room(maxPages:number("max_page_count"),pages:number("page_count"),
                        unused:number("freelist_count"),pageSize:number("page_size"))
    }

    static func room(maxPages: Int, pages: Int, unused: Int, pageSize: Int) -> Int {
        let available = max(0,maxPages-pages+unused)
        return max(0,min(maximum,available*pageSize/2/1500))
    }

    private func start() throws -> Report {
        let now = service.clock()
        report.before = service.capacityReading()
        try db.run("PRAGMA synchronous=FULL")
        // Reserve in one transaction. A deletion plan that came first keeps its paths.
        let entries = try db.transaction { () -> [Entry] in
            guard try db.revision() == package.revision else { throw AgentError.conflict }
            let claims = try db.rows("""
                SELECT path FROM plan_claims UNION SELECT targetKey FROM clone_items WHERE state NOT IN ('completed','failed')
                UNION SELECT sourceKey FROM clone_items WHERE state NOT IN ('completed','failed')
                """).map { $0[0] }
            let free = package.items.filter { item in
                !claims.contains { overlaps($0,item.source.path) || overlaps($0,item.target.path) }
            }
            if free.count < package.items.count { report.skipped["reserved"] = package.items.count-free.count }
            guard !free.isEmpty else { throw AgentError("candidate_reserved",dm("Alle Kopien sind schon für andere Vorgänge reserviert."),4) }
            try db.run("INSERT INTO clone_plans VALUES(?,?,2,?,?,?,'active',?,?,NULL,1,?)",
                       [plan,package.id,String(package.revision),report.action,String(now+86400),String(now),
                        report.before.map(String.init),String(now)])
            let list = free.enumerated().map { Entry($0+1,$1,plan+"-"+String($0+1)) }
            for e in list {
                let a = e.item.source, b = e.item.target
                try db.run("""
                    INSERT INTO clone_items(planID,seq,sourceKey,targetKey,sourceID,targetID,sourceGeneration,targetGeneration,
                      contentDigest,oldPrivateBytes,temporaryName,state,projectID) VALUES(?,?,?,?,?,?,?,?,?,?,?,'intent',?)
                    """,[plan,String(e.seq),a.path,b.path,key(a),key(b),digest(a.key),digest(b.key),e.item.digest,
                         String(e.item.bytes),e.name,e.item.project])
            }
            try db.reading(report.action,phase:"before",at:now,free:report.before)
            return list
        }
        do {
            try mark("intent",entries)
            var rest = entries[...]
            while !rest.isEmpty {
                if cancelled() { report.cancelled = true }
                guard !report.cancelled else { try drop(Array(rest),"cancelled"); break }
                var batch = [Entry](), size: Int64 = 0
                while let e = rest.first, batch.count < Self.batch, batch.isEmpty || size+e.item.target.size <= gb {
                    batch.append(e); size += e.item.target.size; rest = rest.dropFirst()
                }
                try process(batch)
                // The stop can arrive within the last step, which then has nothing left to drop.
                if report.skipped["cancelled"] != nil { report.cancelled = true }
                progress(.init(done:entries.count-rest.count,total:entries.count,bytes:report.bytes))
            }
        } catch {
            // The journal decides per file. An error never triggers another swap here.
            try? Self.recover(db,archive:service.archive,plan:plan)
            throw error as? AgentError ?? AgentError("needs_recovery",dm("Das Zusammenlegen wurde unterbrochen. Alle Dateien sind vollständig."),4)
        }
        try finish()
        return report
    }

    private func key(_ file: TwinIndex.File) -> String { digest([stage.volume,String(file.inode),String(file.birth)]) }

    private func mark(_ state: String,_ entries: [Entry]) throws {
        guard !entries.isEmpty else { return }
        if state != "intent" {
            try db.transaction {
                for e in entries {
                    guard try db.run("UPDATE clone_items SET state=?,cloneID=coalesce(?,cloneID) WHERE planID=? AND seq=?",
                                     [state,e.object?.key(stage.volume),plan,String(e.seq)]) == 1 else { throw AgentError.store }
                }
            }
        }
        for e in entries { try checkpoint(state,e.item.target.path,stage.path+"/"+e.name) }
    }

    private func drop(_ entries: [Entry],_ reason: String) throws {
        guard !entries.isEmpty else { return }
        try db.transaction {
            for e in entries {
                try db.run("UPDATE clone_items SET state='failed',reason=? WHERE planID=? AND seq=?",[reason,plan,String(e.seq)])
            }
        }
        report.skipped[reason,default:0] += entries.count
    }

    /// The staged clone was never visible under a project path. If it cannot be removed, the journal stays open.
    private func discard(_ e: Entry,_ reason: String) throws {
        var st = stat()
        if fstatat(stage.fd,e.name,&st,AT_SYMLINK_NOFOLLOW) == 0 {
            guard let object = e.object else { return try keep(e,reason) }
            // A foreign file under this name is not ours to remove.
            if FileObject(st) == object, unlinkat(stage.fd,e.name,0) != 0 { return try keep(e,"remove_failed") }
        } else if errno != ENOENT { return try keep(e,reason) }
        try drop([e],reason)
    }

    /// The approved clone, and nothing else, sits at the project path.
    private func placed(_ e: Entry) -> Bool {
        e.object != nil && FileObject.at(e.target.dir,e.target.name) == e.object && FileObject.of(e.clone) == e.object
    }

    private func gate() throws -> MergeGate {
        try MergeGate(view,db:db,protection:Protection.read(from:service.archive.folder),now:service.clock(),ignoring:plan)
    }

    private func process(_ batch: [Entry]) throws {
        defer { for e in batch { e.release() } }
        let paths = batch.flatMap { [$0.item.source.path,$0.item.target.path] }
        var gate = try gate()
        gate.observe(paths)
        var ready = [Entry]()
        for e in batch {
            if let hold = gate.hold(e.item.source) ?? gate.hold(e.item.target) { try drop([e],hold.code); continue }
            if cancelled() { try drop([e],"cancelled"); continue }
            if let reason = stageClone(e) {
                try discard(e,reason)
                if reason == "no_space" { throw AgentError("no_space",dm("Der Speicherplatz reicht nicht aus, um die Kopie auf dem APFS-Laufwerk anzulegen. Schaffe zuerst etwas Platz."),4) }
            } else { ready.append(e) }
        }
        fsync(stage.fd)
        try mark("staged",ready)
        // Comparing took time. Ask for tasks, rules and open files again before a name changes.
        gate = try self.gate()
        gate.observe(paths)
        // Git may have taken a file into its index while the dialog was open.
        let ignored = TwinRules.ignored(paths)
        ready = try ready.filter { e in
            let tracked = !ignored.contains(e.item.source.path) || !ignored.contains(e.item.target.path)
            guard let code = (gate.hold(e.item.source) ?? gate.hold(e.item.target))?.code ?? (tracked ? "tracked":nil) else { return true }
            try discard(e,code)
            return false
        }
        try mark("swap_intent",ready)
        var swapped = [Entry]()
        for e in ready {
            if cancelled() { try discard(e,"cancelled"); continue }
            if let code = try started(e) { try discard(e,code); continue }
            try checkpoint("before_swap",e.item.target.path,stage.path+"/"+e.name)
            guard e.source.valid, e.target.valid, FileObject.at(stage.fd,e.name) == e.object else {
                try discard(e,"changed"); continue
            }
            try checkpoint("at_swap",e.item.target.path,stage.path+"/"+e.name)
            guard sp_exchange(stage.fd,e.name,e.target.dir,e.target.name) == 0 else {
                try discard(e,errno == EPERM || errno == EACCES ? "not_permitted":"failed"); continue
            }
            // Someone may have replaced the name since the last look. Then their file is in the
            // stage now, and it goes straight back.
            guard FileObject.at(stage.fd,e.name) == e.target.object else {
                if sp_exchange(stage.fd,e.name,e.target.dir,e.target.name) == 0, FileObject.at(stage.fd,e.name) == e.object {
                    try discard(e,"changed")
                } else { try keep(e,"identity_unverified") }
                continue
            }
            fsync(e.target.dir)
            // Not our clone at the path: either a program saved a newer file at once, or someone
            // reached into the stage. Swapping again could hide the newer one, so both stay.
            guard placed(e) else { try keep(e,"target_replaced"); continue }
            swapped.append(e)
            try checkpoint("exchanged",e.item.target.path,stage.path+"/"+e.name)
        }
        fsync(stage.fd)
        try mark("swapped",swapped)
        try settle(swapped)
    }

    private func stageClone(_ e: Entry) -> String? {
        guard let source = PinnedFile(e.item.source), let target = PinnedFile(e.item.target),
              source.object.device == stage.device, target.object.device == stage.device,
              source.object != target.object, source.object.size == target.object.size else { return "changed" }
        e.source = source; e.target = target
        guard TwinRules.worth(private_size(e.item.target.path),target.object.size) else { return "shared" }
        guard sp_clone(source.fd,stage.fd,e.name) == 0 else {
            return errno == ENOSPC || errno == EDQUOT ? "no_space":errno == EPERM || errno == EACCES ? "not_permitted":"failed"
        }
        e.clone = openat(stage.fd,e.name,O_RDWR|O_CLOEXEC|O_NOFOLLOW)
        e.object = FileObject.of(e.clone)
        var look = target.info
        guard e.clone >= 0, sp_adopt(e.clone,&look) == 0 else { return "attributes" }
        e.object = FileObject.of(e.clone)
        guard FileBytes.hash(e.clone,target.object.size,equal:target.fd,stopped:cancelled) == e.item.digest else {
            return cancelled() ? "cancelled":"changed"
        }
        guard source.valid, target.valid, fsync(e.clone) == 0, e.object == FileObject.of(e.clone),
              e.object?.size == target.object.size, e.object?.modified == target.object.modified,
              e.object?.birth == target.object.birth else { return "changed" }
        return nil
    }

    /// Cheap last look for a task that started within this batch, also for a hook that only
    /// reached the queue so far. Work always goes first.
    private func started(_ e: Entry) throws -> String? {
        let paths = [e.item.source.path,e.item.target.path]
        let roots = try db.rows("""
            SELECT canonicalPath FROM session_roots t JOIN sessions s ON s.id=t.sessionID
            WHERE s.endedAt IS NULL OR s.recheckAt IS NOT NULL UNION SELECT path FROM reuse_leases WHERE state!='released'
            """).map { $0[0] }+HookDelivery.queueLocks(db).map(\.path)
        if roots.contains(where:{ root in paths.contains { overlaps(root,$0) } }) { return "session_active" }
        return try db.revision() == package.revision ? nil:"policy_changed"
    }

    private func keep(_ e: Entry,_ reason: String) throws {
        try db.run("UPDATE clone_items SET reason=? WHERE planID=? AND seq=?",[reason,plan,String(e.seq)])
        report.unresolved += 1
    }

    /// The new names are in place. The old version is removed only with proof for every byte.
    private func settle(_ swapped: [Entry]) throws {
        guard let last = swapped.last else { return }
        // One full flush covers all clones of the batch before any original goes.
        guard fcntl(last.clone,F_FULLFSYNC) == 0 || fsync(last.clone) == 0 else { throw AgentError.store }
        var open = swapped, seen = false
        for attempt in 0..<4 where !open.isEmpty {
            if attempt > 0 { usleep(500_000) }
            let activity = Activity.capture(under:[stage.path],objects:true)
            guard activity.openFilesRead else { continue }
            seen = true
            // Nobody can open the old version any more. Without a holder it is final, so the
            // comparison after this point is valid until the removal.
            let free = open.filter { !activity.held($0.target.object.device,$0.target.object.inode) }
            open.removeAll { e in free.contains { $0 === e } }
            var proven = [Entry]()
            for e in free {
                guard placed(e) else { try keep(e,"target_replaced"); continue }
                if FileObject.of(e.target.fd) == e.target.object, FileObject.at(stage.fd,e.name) == e.target.object,
                   FileBytes.hash(e.target.fd,e.target.object.size) == e.item.digest,
                   FileObject.of(e.target.fd) == e.target.object { proven.append(e) }
                else { try giveBack(e,"late_write") }
            }
            try retire(proven)
        }
        for e in open {
            if seen { try giveBack(e,"process_open") } else { try keep(e,"activity_unknown") }
        }
    }

    private func retire(_ entries: [Entry]) throws {
        try mark("retire_intent",entries)
        var gone = [Entry]()
        for e in entries {
            if FileObject.at(stage.fd,e.name) == e.target.object, unlinkat(stage.fd,e.name,0) == 0 { gone.append(e) }
            else { try keep(e,"remove_failed") }
        }
        fsync(stage.fd)
        for e in gone { try checkpoint("retired",e.item.target.path,stage.path+"/"+e.name) }
        let book = HashBook(service.archive,reading:false)
        defer { book.save() }
        try db.transaction {
            for e in gone {
                let own = private_size(e.item.target.path)
                try db.run("UPDATE clone_items SET state='completed',privateAfter=? WHERE planID=? AND seq=?",
                           [own < 0 ? nil:String(own),plan,String(e.seq)])
                // The clone is proven. The next comparison need not read it again.
                var st = stat()
                if fstat(e.clone,&st) == 0, FileObject(st) == e.object {
                    let file = TwinIndex.File(e.item.target.path,st)
                    if file.size < TwinIndex.large { book.note(file,e.item.digest) }
                    else { try db.run("INSERT OR REPLACE INTO file_hashes VALUES(?,?,?,?,?,?,?,?,?)",file.key+[e.item.digest,String(service.clock())]) }
                }
                report.completed += 1
                // Without a reading there is no proven gain.
                if own >= 0 { report.bytes += max(0,e.item.bytes-own) }
            }
        }
    }

    /// A program kept the old version open. It gets its file back while the clone is untouched.
    private func giveBack(_ e: Entry,_ reason: String) throws {
        let activity = Activity.capture(under:[stage.path],objects:true)
        guard activity.openFilesRead, let clone = e.object, !activity.held(clone.device,clone.inode),
              FileObject.of(e.clone) == clone, FileObject.at(e.target.dir,e.target.name) == clone,
              sp_exchange(stage.fd,e.name,e.target.dir,e.target.name) == 0 else { return try keep(e,reason) }
        fsync(e.target.dir); fsync(stage.fd)
        guard Self.removeClone(stage,e.name,clone,digest:e.item.digest) else { return try keep(e,"clone_changed") }
        try drop([e],reason)
    }

    /// Removes a clone from the stage only while nobody holds it and it still has the approved content.
    private static func removeClone(_ stage: MergeStage,_ name: String,_ object: FileObject,digest: String) -> Bool {
        let fd = openat(stage.fd,name,O_RDONLY|O_CLOEXEC|O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let activity = Activity.capture(under:[stage.path],objects:true)
        guard activity.openFilesRead, !activity.held(object.device,object.inode),
              FileObject.of(fd) == object, FileBytes.hash(fd,object.size) == digest,
              FileObject.at(stage.fd,name) == object else { return false }
        return unlinkat(stage.fd,name,0) == 0
    }

    private func finish() throws {
        // APFS returns blocks shortly after the last name is gone.
        var last = service.capacityReading()
        if report.completed > 0, let before = report.before {
            for _ in 0..<8 where (last ?? 0)-before < report.bytes*9/10 {
                usleep(500_000)
                last = service.capacityReading()
            }
        }
        report.after = last
        let now = service.clock()
        try db.transaction {
            let state = report.unresolved > 0 ? "needs_recovery":report.completed > 0 ? "completed":"failed"
            try db.run("UPDATE clone_plans SET state=?,freeAfter=?,updatedAt=?,revision=revision+1 WHERE id=?",
                       [state,last.map(String.init),String(now),plan])
            try db.reading(report.action,phase:"after",at:now,free:last)
            try db.run("UPDATE meta SET resultRevision=resultRevision+1")
        }
    }

    // MARK: After an interruption

    /// Decides every open file by identity and content, never by the last journal step alone.
    /// An unclear case keeps both versions.
    static func recover(_ db: AgentStore,archive: Archive,plan: String? = nil) throws {
        let rows = try db.rows("""
            SELECT i.planID,i.seq,i.state,i.sourceKey,i.targetKey,i.targetID,i.cloneID,i.contentDigest,i.temporaryName,p.actionID
            FROM clone_items i JOIN clone_plans p ON p.id=i.planID WHERE p.ruleVersion=2 AND p.state IN ('active','needs_recovery')
            AND i.state NOT IN ('completed','failed') AND (? IS NULL OR p.id=?) ORDER BY i.planID,i.seq
            """,[plan,plan])
        let open = try db.rows("SELECT id,actionID FROM clone_plans WHERE ruleVersion=2 AND state IN ('active','needs_recovery') AND (? IS NULL OR id=?)",[plan,plan])
        // Version 3.2 knew single pairs only. Their files stay locked, but a run that no longer exists
        // must not block every change of the rules.
        if plan == nil { try db.run("UPDATE clone_plans SET state='needs_recovery' WHERE ruleVersion=1 AND state='active'") }
        guard !open.isEmpty else { return }
        try db.run("PRAGMA synchronous=FULL")
        let stage = try MergeStage(archive)
        let activity = rows.isEmpty ? Activity():Activity.capture(under:[stage.path],objects:true)
        for r in rows {
            let (state,reason) = resolve(r,stage,activity)
            let own = state == "completed" ? private_size(r[4]):-1
            try db.run("UPDATE clone_items SET state=?,reason=?,privateAfter=? WHERE planID=? AND seq=?",
                       [state ?? r[2],reason,own < 0 ? nil:String(own),r[0],r[1]])
        }
        let free = capacity(at:scanRoot)?.free
        for p in open {
            try db.transaction {
                let left = try db.scalar("SELECT 1 FROM clone_items WHERE planID=? AND state NOT IN ('completed','failed') LIMIT 1",[p[0]]) != nil
                let done = try db.scalar("SELECT 1 FROM clone_items WHERE planID=? AND state='completed' LIMIT 1",[p[0]]) != nil
                try db.run("UPDATE clone_plans SET state=?,freeAfter=coalesce(freeAfter,?),updatedAt=?,revision=revision+1 WHERE id=?",
                           [left ? "needs_recovery":done ? "completed":"failed",free.map(String.init),String(epoch()),p[0]])
                if !left { try db.reading(p[1],phase:"after",at:epoch(),free:free) }
                try db.run("UPDATE meta SET resultRevision=resultRevision+1")
            }
        }
    }

    private static func resolve(_ r: [String],_ stage: MergeStage,_ activity: Activity) -> (state: String?,reason: String) {
        let name = r[8], digest = r[7], target = r[4]
        // The journal is a file as well. It may only name what a run could have written.
        guard name == r[0]+"-"+r[1], !name.contains("/"), TwinRules.excluded(target) == nil,
              Archive.testLocation == nil || Archive.permitsTestConfirmation(paths:[target]) else { return (nil,"journal_invalid") }
        let dir = Darwin.open((target as NSString).deletingLastPathComponent,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
        defer { if dir >= 0 { close(dir) } }
        let entry = (target as NSString).lastPathComponent
        let now = dir < 0 ? nil:FileObject.at(dir,entry)
        guard let staged = FileObject.at(stage.fd,name) else {
            var st = stat()
            guard fstatat(stage.fd,name,&st,AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { return (nil,"identity_unverified") }
            return !r[6].isEmpty && now?.key(stage.volume) == r[6] ? ("completed","reconciled"):("failed","interrupted")
        }
        guard activity.openFilesRead else { return (nil,"activity_unknown") }
        guard !activity.held(staged.device,staged.inode) else { return (nil,"process_open") }
        let fd = openat(stage.fd,name,O_RDONLY|O_CLOEXEC|O_NOFOLLOW)
        guard fd >= 0 else { return (nil,"identity_unverified") }
        defer { close(fd) }
        let same = FileObject.of(fd) == staged && FileBytes.hash(fd,staged.size) == digest && FileObject.of(fd) == staged &&
            FileObject.at(stage.fd,name) == staged
        let id = staged.key(stage.volume)
        if id == r[5] {
            let placed = now.map { $0.key(stage.volume) == r[6] } ?? false
            if same && placed {
                return unlinkat(stage.fd,name,0) == 0 ? ("completed","reconciled"):(nil,"identity_unverified")
            }
            // Late writes are in the old version. The clone is only given up while it is untouched.
            if !same, placed, let now, !activity.held(now.device,now.inode), content(target) == digest,
               FileObject.at(dir,entry) == now, sp_exchange(stage.fd,name,dir,entry) == 0 {
                fsync(dir); fsync(stage.fd)
                return removeClone(stage,name,now,digest:digest) ? ("failed","late_write"):(nil,"clone_changed")
            }
            // Nothing is at the path. The old version goes back, unless the name is taken by then.
            var st = stat()
            if now == nil, dir >= 0, fstatat(dir,entry,&st,AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
               sp_restore(stage.fd,name,dir,entry) == 0 {
                fsync(dir); fsync(stage.fd)
                return ("failed","restored")
            }
            return (nil,dir < 0 ? "folder_missing":placed ? "both_changed":"target_replaced")
        }
        // Before the swap or after a return only our clone is in the stage.
        if id == r[6] || r[6].isEmpty && r[2] == "intent" {
            return same && unlinkat(stage.fd,name,0) == 0 ? ("failed","interrupted"):(nil,"clone_changed")
        }
        return (nil,"identity_unverified")
    }

    private static func content(_ path: String) -> String? {
        guard let file = TwinIndex.File.read(path) else { return nil }
        let fd = open_local_file(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let hash = FileBytes.hash(fd,file.size), TwinIndex.File.read(path) == file else { return nil }
        return hash
    }

    /// Later growth shows when a merged file was rewritten and needs its own blocks again.
    static func followUp(_ db: AgentStore,now: Int) throws {
        let rows = try db.rows("""
            SELECT i.planID,i.seq,i.targetKey FROM clone_items i JOIN clone_plans p ON p.id=i.planID
            WHERE p.ruleVersion=2 AND i.state='completed' AND i.targetKey IS NOT NULL AND i.privateLater IS NULL AND p.updatedAt BETWEEN ? AND ? LIMIT 2000
            """,[String(now-86400),String(now-300)])
        guard !rows.isEmpty else { return }
        try db.transaction {
            for r in rows {
                let own = private_size(r[2])
                if own >= 0 { try db.run("UPDATE clone_items SET privateLater=? WHERE planID=? AND seq=?",[String(own),r[0],r[1]]) }
            }
        }
    }
}
