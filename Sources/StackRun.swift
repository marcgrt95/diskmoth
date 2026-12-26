import Darwin
import Foundation

/// A version that was promised to stay, and how it looked when the person agreed.
struct StackStay: Equatable {
    let path: String
    /// For a build every change counts. Leftovers and picked packages may still be in use.
    let whole: Bool
    let look: String

    static func look(_ path: String,_ whole: Bool,_ volume: String,_ cancelled: () -> Bool = { false }) -> String {
        guard let object = StackObject.at(AT_FDCWD,path) else { return "" }
        return object.key(volume)+(whole ? (try? StackSeal.read(path,removable:false,cancelled:cancelled).seal) ?? "":"")
    }
    init(_ path: String,_ whole: Bool,look: String) { self.path = path; self.whole = whole; self.look = look }
    func holds(_ volume: String,_ cancelled: () -> Bool = { false }) -> Bool { !look.isEmpty && Self.look(path,whole,volume,cancelled) == look }
}

/// The frozen list on disk. After a crash it alone says what may still be removed, and what has to be there for that.
enum StackList {
    static func write(_ entries: [StackSeal.Entry],_ stays: [StackStay],_ dir: Int32,_ name: String) throws -> String {
        var text = stays.map { "\($0.whole ? "build":"place") \($0.look) \(Data($0.path.utf8).base64EncodedString())\n" }.joined()
        text.reserveCapacity(entries.count*96)
        for e in entries {
            text += "\(e.parent) \(e.mode) \(e.inode) \(e.birth) \(e.size) \(e.modified) \(e.generation) \(Data(e.name.utf8).base64EncodedString())\n"
        }
        let data = Data(text.utf8)
        let fd = openat(dir,name,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd >= 0 else { throw AgentError(errno == ENOSPC || errno == EDQUOT ? "disk_full":"store_unavailable",dm("DiskMoth konnte die Liste zum Löschen nicht speichern."),4) }
        defer { close(fd) }
        let done = data.withUnsafeBytes { raw -> Bool in
            var at = 0
            while at < raw.count {
                let n = Darwin.write(fd,raw.baseAddress!+at,raw.count-at)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                at += n
            }
            return fsync(fd) == 0
        }
        guard done else {
            let full = errno == ENOSPC || errno == EDQUOT
            unlinkat(dir,name,0)
            throw AgentError(full ? "disk_full":"store_unavailable",dm("DiskMoth konnte die Liste zum Löschen nicht speichern."),4)
        }
        return digest([text])
    }

    /// nil when a single byte differs from what the journal recorded.
    static func read(_ dir: Int32,_ name: String,_ expected: String) -> (entries: [StackSeal.Entry],stays: [StackStay])? {
        let fd = openat(dir,name,O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        guard let data = try? file.readToEnd(), let text = String(data:data,encoding:.utf8), digest([text]) == expected else { return nil }
        var result = [StackSeal.Entry](), stays = [StackStay]()
        for line in text.split(separator:"\n") {
            let f = line.split(separator:" ",omittingEmptySubsequences:false)
            if f.count == 3, result.isEmpty, f[0] == "build" || f[0] == "place" {
                guard let raw = Data(base64Encoded:String(f[2])), let path = String(data:raw,encoding:.utf8) else { return nil }
                stays.append(StackStay(path,f[0] == "build",look:String(f[1])))
                continue
            }
            guard f.count == 8, let parent = Int32(f[0]), parent < result.count, (parent < 0) == result.isEmpty, let mode = UInt16(f[1]),
                  let inode = UInt64(f[2]), let birth = Int64(f[3]), let size = Int64(f[4]), let modified = Int64(f[5]), let generation = UInt32(f[6]),
                  let raw = Data(base64Encoded:String(f[7])), let name = String(data:raw,encoding:.utf8),
                  !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
            result.append(.init(parent:parent,name:name,mode:mode,inode:inode,birth:birth,size:size,modified:modified,generation:generation))
        }
        return result.isEmpty ? nil:(result,stays)
    }
}

/// The way out. An entry leaves its folder by a rename into a fresh one, is looked at again there and only then removed.
/// Whoever still holds the old folder open can swap a file under its name, but no longer between the look and the removal.
final class StackExit {
    enum Result { case gone(Int64), changed, foreign, failed }
    private static let mark = ".weg-"
    private let stage: MergeStage, name: String
    private var fd: Int32 = -1
    /// Tests stop here, between the rename and the removal.
    var pause: () -> Void = {}

    init(_ stage: MergeStage,_ unit: String) { self.stage = stage; name = unit+Self.mark+randomID("") }
    deinit { if fd >= 0 { close(fd); unlinkat(stage.fd,name,AT_REMOVEDIR) } }

    func remove(_ dir: Int32,_ leaf: String,_ index: Int,folder: Bool,_ same: (Int32,String) -> Bool) -> Result {
        if fd < 0 {
            guard mkdirat(stage.fd,name,0o700) == 0 else { return .failed }
            fd = openat(stage.fd,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
            guard fd >= 0 else { return .failed }
        }
        // The number leads back to the list after an interruption.
        let away = String(index)+"."+randomID("")
        guard sp_restore(dir,leaf,fd,away) == 0 else { return errno == ENOENT ? .changed:.failed }
        pause()
        // Something else that took the name goes back to it. If that fails it stays here and is reported.
        guard same(fd,away) else { _ = sp_restore(fd,away,dir,leaf); return .changed }
        var st = stat(), blocks = sp_blocks()
        // The last name of a file returns its blocks, so read them just before.
        if folder || fstatat(fd,away,&st,AT_SYMLINK_NOFOLLOW) != 0 || st.st_mode & S_IFMT != S_IFREG || st.st_nlink != 1 || sp_blocks_at(fd,away,&blocks) != 0 { blocks.own = 0 }
        guard unlinkat(fd,away,folder ? AT_REMOVEDIR:0) == 0 else {
            let code = errno
            _ = sp_restore(fd,away,dir,leaf)
            return code == ENOTEMPTY || code == EEXIST ? .foreign:.failed
        }
        return .gone(max(0,blocks.own))
    }

    /// Brings back what an interruption left on the way. False if something could not return.
    static func collect(_ stage: MergeStage,_ unit: String,_ back: (Int32,String,Int) -> Bool) -> Bool {
        var clean = true
        for name in names(stage.fd,".") where name.hasPrefix(unit+mark) {
            let fd = openat(stage.fd,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
            guard fd >= 0 else { clean = false; continue }
            defer { close(fd) }
            for item in names(fd,".") {
                guard let index = item.split(separator:".").first.flatMap({ Int($0) }), back(fd,item,index) else { clean = false; continue }
            }
            if unlinkat(stage.fd,name,AT_REMOVEDIR) != 0 { clean = false }
        }
        return clean
    }
    private static func names(_ dir: Int32,_ name: String) -> [String] {
        let fd = openat(dir,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard fd >= 0, let list = fdopendir(fd) else { if fd >= 0 { close(fd) }; return [] }
        defer { closedir(list) }
        var result = [String]()
        while let e = readdir(list) {
            let n = withUnsafePointer(to:&e.pointee.d_name) { $0.withMemoryRebound(to:CChar.self,capacity:Int(e.pointee.d_namlen)+1) { String(validatingUTF8:$0) } }
            if let n, n != ".", n != ".." { result.append(n) }
        }
        return result.sorted()
    }
}

/// Removes approved units as a whole or not at all.
///
/// A unit leaves its place by one atomic rename into the private stage. There nobody can reach it by
/// path, so the last check stays true until the end. Only then the journal commits. Before that point
/// every stop puts the unit back, after it every start finishes the frozen list and nothing else.
final class StackRun {
    struct Item: Codable, Equatable {
        let path: String
        let bytes: Int64
        var reason = ""
        /// Where an unresolved unit lies now, if it is not at its path.
        var kept: String?
    }
    struct Report: Codable, Equatable {
        var action = ""
        var removedCount = 0, skippedCount = [String:Int]()
        /// The first twenty. The journal names every unit.
        var removed = [Item](), skipped = [Item]()
        /// Always complete.
        var unresolved = [Item]()
        /// Blocks that belonged to one file alone at the moment it was removed.
        var bytes: Int64 = 0
        var before, after: Int64?
        var cancelled = false
        /// Who had the files open, by the name of the app. Optional, because older reports do not have it.
        var programs: [String]?
        var freed: Int64? { before.flatMap { a in after.map { $0-a } } }

        /// Something was moved and came back. Without it nothing was touched at all.
        var returned: Bool?
        mutating func skip(_ unit: StackUnit,_ reason: String) {
            skippedCount[reason,default:0] += 1
            if skipped.count < 20 { skipped.append(Item(path:unit.path,bytes:unit.bytes,reason:reason)) }
        }
        mutating func saw(_ names: [String]) {
            if !names.isEmpty { programs = Array(Set((programs ?? [])+names).sorted().prefix(3)) }
        }
    }
    struct Step: Codable, Equatable {
        enum Phase: String, Codable { case checking, moving, removing }
        let phase: Phase
        let done, total: Int
        let bytes: Int64
    }
    typealias Checkpoint = (_ stage: String,_ path: String,_ staged: String) throws -> Void

    private final class Entry {
        let seq: Int
        let unit: StackUnit
        let name: String
        var seal: StackSeal
        var list = ""
        var dir: Int32 = -1
        var leaf: String { (unit.path as NSString).lastPathComponent }
        init(_ seq: Int,_ unit: StackUnit,_ name: String,_ seal: StackSeal) { self.seq = seq; self.unit = unit; self.name = name; self.seal = seal }
        func release() { if dir >= 0 { close(dir); dir = -1 } }
        deinit { release() }
    }

    static let maximum = 2000
    private let db: AgentStore
    private let service: StorageService
    private let stage: MergeStage
    private let plan = randomID("stack_")
    private let verify: (StackUnit) -> Bool
    private let cancelled: () -> Bool
    private let progress: (Step) -> Void
    private let checkpoint: Checkpoint
    private var report = Report()
    private var total = 0
    private var twins = [String:[StackTwin]]()
    private var staying = [StackStay]()
    private let deadline: Int?

    private init(_ db: AgentStore,_ service: StorageService,verify: @escaping (StackUnit) -> Bool,cancelled: @escaping () -> Bool,deadline: Int?,
                 progress: @escaping (Step) -> Void,checkpoint: @escaping Checkpoint) throws {
        self.db = db; self.service = service; self.verify = verify
        self.cancelled = cancelled; self.deadline = deadline; self.progress = progress; self.checkpoint = checkpoint
        stage = try MergeStage(service.archive)
    }

    /// Only the native app supplies the confirmation. CLI, MCP and stored requests cannot.
    /// After `deadline` nothing more is committed: what still waits stays, what lies in the stage goes back.
    /// The dialog gets the units that are free right now. nil means the person declined. A report without
    /// an action means that no unit was free and nobody was asked.
    static func perform(_ db: AgentStore,service: StorageService,package: StackPackage,verify: @escaping (StackUnit) -> Bool,
                        confirm: (StackPackage) -> Bool,cancelled: @escaping () -> Bool = { false },
                        deadline: Int? = nil,progress: @escaping (Step) -> Void = { _ in },checkpoint: @escaping Checkpoint = { _,_,_ in }) throws -> Report? {
        guard package.sound, !package.isEmpty, package.units.count <= maximum, [.pile,.product].contains(package.stack.sign) else {
            throw AgentError("package_invalid",dm("Dieses Paket lässt sich nicht prüfen."),4)
        }
        let run = try StackRun(db,service,verify:verify,cancelled:cancelled,deadline:deadline,progress:progress,checkpoint:checkpoint)
        guard try db.revision() == package.revision else { throw changedRules }
        run.twins = package.twins
        let ready = try run.examine(package.units)
        if cancelled() { run.report.cancelled = true; return run.report }
        guard !ready.isEmpty else { return run.report }
        // The dialog names an amount. It has to belong to the units it shows.
        let units = ready.map(\.unit)
        let gain = units.count == package.units.count ? SetGain(gain:package.gain,possible:package.possible):
            try SetGain.read(units.map(\.path),cancelled:cancelled)
        var shown = StackPackage(stack:package.stack,units:units,gain:gain.gain,possible:gain.possible,held:package.held,kept:package.kept,
                                 unique:package.unique,uniqueCount:package.uniqueCount,keep:package.keep,at:package.at,revision:package.revision)
        shown.twins = package.twins
        shown.worth = units.count == package.units.count ? package.worth:package.worth.map { _ in StackWorth.read(units.map(\.path),cancelled:cancelled) }
        guard confirm(shown) else { return nil }
        guard try db.revision() == package.revision else { throw changedRules }
        return try run.start(shown)
    }
    private static let changedRules = AgentError("policy_changed",dm("Die Schutzregeln haben sich geändert. Prüfe die Auswahl erneut."),4)

    private func step(_ phase: Step.Phase,_ done: Int,_ count: Int? = nil) {
        progress(Step(phase:phase,done:done,total:count ?? total,bytes:report.bytes))
    }

    private func gate(_ paths: [String]) throws -> StackGate {
        var gate = try StackGate(service.view(),db:db,now:service.clock(),ignoring:plan)
        gate.observe(paths)
        return gate
    }

    /// Everything again: rules, tasks, open files, content, proof and witness.
    private func examine(_ units: [StackUnit]) throws -> [(unit: StackUnit,seal: StackSeal)] {
        let gate = try gate(units.map(\.path))
        var ready = [(unit: StackUnit,seal: StackSeal)](), witnesses = [String:String]()
        for (i,unit) in units.enumerated() {
            if cancelled() { break }
            step(.checking,i,units.count)
            do {
                if let code = StackGate.outside(unit.path) { report.skip(unit,code); continue }
                let seal = try StackSeal.read(unit.path,cancelled:cancelled)
                guard seal.seal == unit.seal else { report.skip(unit,"changed"); continue }
                guard seal.device == stage.device else { report.skip(unit,"other_volume"); continue }
                if let hold = gate.hold(unit.path,seal,changed:max(unit.changed,seal.changed),born:unit.born) { report.saw(hold.programs); report.skip(unit,hold.code); continue }
                guard try witnessed(unit,&witnesses) else { report.skip(unit,"witness_changed"); continue }
                // A picked unit has no proof to lose, but a link or a tag can appear while the dialog is open.
                guard verify(unit) else { report.skip(unit,unit.proof == .chosen ? "referenced":"proof_lost"); continue }
                ready.append((unit,seal))
            } catch let error as AgentError { if !cancelled() { report.skip(unit,error.code) } }
        }
        step(.checking,units.count,units.count)
        return ready
    }

    /// Someone can delete a version that was promised to stay while a long run goes on. Then nothing more may leave.
    private func remember(_ package: StackPackage) -> Bool {
        let whole = package.units.contains { $0.witness != nil }
        staying = package.kept.map { StackStay($0,whole,look:StackStay.look($0,whole,stage.volume,cancelled)) }
        return staying.allSatisfy { !$0.look.isEmpty }
    }
    private func stays() -> Bool { staying.allSatisfy { $0.holds(stage.volume,cancelled) } }
    /// The witness may be an archive that the package does not name as staying.
    private func needed(_ unit: StackUnit) throws -> [StackStay] {
        guard let witness = unit.witness, let seal = unit.witnessSeal, !staying.contains(where:{ $0.path == witness && $0.whole }) else { return staying }
        guard let object = StackObject.at(AT_FDCWD,witness) else { throw AgentError("witness_changed",dm("Die Fassung zum Vergleichen fehlt."),4) }
        return staying+[StackStay(witness,true,look:object.key(stage.volume)+seal)]
    }
    private var expired: Bool { deadline.map { service.clock() >= $0 } ?? false }

    private func witnessed(_ unit: StackUnit,_ known: inout [String:String]) throws -> Bool {
        // The dialog said that these files exist a second time. That has to be true until the end.
        guard let path = unit.witness else { return unit.proof == .temporary || unit.proof == .chosen && (twins[unit.path] ?? []).allSatisfy(\.holds) }
        if known[path] == nil { known[path] = (try? StackSeal.read(path,removable:false,cancelled:cancelled).seal) ?? "" }
        return !known[path]!.isEmpty && known[path] == unit.witnessSeal
    }

    private func start(_ package: StackPackage) throws -> Report {
        // What fell out before the dialog stays in the report. Otherwise nobody learns why it is still there.
        guard remember(package) else {
            for unit in package.units { report.skip(unit,"kept_missing") }
            return report
        }
        let ready = try examine(package.units)
        if cancelled() { report.cancelled = true; return report }
        guard !ready.isEmpty else { return report }
        report.action = randomID("clear_")
        let now = service.clock()
        report.before = service.capacityReading()
        try db.run("PRAGMA synchronous=FULL")
        // Reserve in one transaction. A plan that came first keeps its paths.
        let entries = try db.transaction { () -> [Entry] in
            guard try db.revision() == package.revision else { throw Self.changedRules }
            let leaving = try db.rows("""
                SELECT path FROM plan_claims UNION SELECT targetKey FROM clone_items WHERE state NOT IN ('completed','failed')
                """).map { $0[0] }
            let staying = try db.rows("SELECT DISTINCT sourceKey FROM clone_items WHERE state NOT IN ('completed','failed')").map { $0[0] }
            // Two runs may lean on the same witness. Neither may take what the other one leans on.
            let free = ready.filter { r in
                let taken = (leaving+staying).contains { overlaps($0,r.unit.path) } ||
                    r.unit.witness.map { w in leaving.contains { overlaps($0,w) } } == true
                if taken { report.skip(r.unit,"reserved") }
                return !taken
            }
            guard !free.isEmpty else { return [] }
            // Open from the start, never 'active'. Version 3.3 cannot finish this rule version, and after a
            // way back an active plan would block every change of the rules there.
            try db.run("INSERT INTO clone_plans VALUES(?,?,3,?,?,?,'needs_recovery',?,?,NULL,1,?)",
                       [plan,package.id,String(package.revision),report.action,String(now+86400),String(now),report.before.map(String.init),String(now)])
            let list = free.enumerated().map { Entry($0+1,$1.unit,plan+"-"+String($0+1),$1.seal) }
            for e in list {
                try db.run("""
                    INSERT INTO clone_items(planID,seq,sourceKey,targetKey,sourceGeneration,targetGeneration,oldPrivateBytes,temporaryName,state,projectID)
                    VALUES(?,?,?,?,?,?,?,?,'intent',?)
                    """,[plan,String(e.seq),e.unit.witness ?? e.unit.path,e.unit.path,e.unit.witnessSeal,e.unit.seal,
                         String(e.unit.bytes),e.name,package.stack.id])
            }
            try db.reading(report.action,phase:"before",at:now,free:report.before)
            return list
        }
        guard !entries.isEmpty else { report.action = ""; return report }
        total = entries.count
        do {
            try each(entries,"intent")
            var rest = entries[...]
            while !rest.isEmpty {
                if cancelled() { report.cancelled = true }
                guard !report.cancelled else { try drop(Array(rest),"cancelled"); break }
                guard !expired else { try drop(Array(rest),"expired"); break }
                guard stays() else { if cancelled() { continue }; try drop(Array(rest),"kept_missing"); break }
                let batch = Array(rest.prefix(32))
                rest = rest.dropFirst(32)
                try process(batch)
            }
        } catch {
            // The journal decides per unit. An error never moves another one here.
            try? Self.recover(db,archive:service.archive,plan:plan)
            throw error as? AgentError ?? AgentError("needs_recovery",dm("Das Löschen wurde unterbrochen. DiskMoth schließt es beim nächsten Start ab."),4)
        }
        try finish()
        return report
    }

    private func each(_ entries: [Entry],_ state: String) throws {
        for e in entries { try checkpoint(state,e.unit.path,stage.path+"/"+e.name) }
    }
    private func mark(_ state: String,_ entries: [Entry]) throws {
        guard !entries.isEmpty else { return }
        try db.transaction {
            for e in entries {
                guard try db.run("UPDATE clone_items SET state=? WHERE planID=? AND seq=?",[state,plan,String(e.seq)]) == 1 else { throw AgentError.store }
            }
        }
        try each(entries,state)
    }
    private func drop(_ entries: [Entry],_ reason: String) throws {
        guard !entries.isEmpty else { return }
        try db.transaction {
            for e in entries {
                try db.run("UPDATE clone_items SET state='failed',reason=? WHERE planID=? AND seq=?",[reason,plan,String(e.seq)])
            }
        }
        for e in entries { unlinkat(stage.fd,e.name+".list",0); report.skip(e.unit,reason) }
    }
    private func keep(_ e: Entry,_ reason: String) throws {
        try db.run("UPDATE clone_items SET reason=? WHERE planID=? AND seq=?",[reason,plan,String(e.seq)])
        var st = stat()
        let there = fstatat(stage.fd,e.name,&st,AT_SYMLINK_NOFOLLOW) == 0
        report.unresolved.append(Item(path:e.unit.path,bytes:e.unit.bytes,reason:reason,kept:there ? stage.path+"/"+e.name:nil))
    }

    /// Cheap last look for a task that started within this batch, also for a hook that only reached the queue.
    private func started(_ e: Entry) throws -> String? {
        let roots = try db.rows("""
            SELECT canonicalPath FROM session_roots t JOIN sessions s ON s.id=t.sessionID
            WHERE s.endedAt IS NULL OR s.recheckAt IS NOT NULL UNION SELECT path FROM reuse_leases WHERE state!='released'
            """).map { $0[0] }+HookDelivery.queueLocks(db).map(\.path)
        return roots.contains { overlaps($0,e.unit.path) } ? "session_active":nil
    }

    private func process(_ batch: [Entry]) throws {
        defer { for e in batch { e.release() } }
        // 1. Ask again, then write down exactly what a removal may touch.
        let gate = try gate(batch.map(\.unit.path))
        var ready = [Entry]()
        for e in batch {
            if let hold = gate.hold(e.unit.path,e.seal,changed:max(e.unit.changed,e.seal.changed),born:e.unit.born) { try drop([e],hold.code); continue }
            do { e.list = try StackList.write(e.seal.entries,needed(e.unit),stage.fd,e.name+".list") }
            catch let error as AgentError { try drop([e],error.code); continue }
            e.dir = open((e.unit.path as NSString).deletingLastPathComponent,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
            guard e.dir >= 0, let folder = StackObject.of(e.dir) else { try drop([e],"changed"); continue }
            try db.run("UPDATE clone_items SET sourceID=?,parentID=?,contentDigest=? WHERE planID=? AND seq=?",
                       [StackObject(e.seal.entries[0]).key(stage.volume),folder.key(stage.volume),e.list,plan,String(e.seq)])
            guard let row = try Self.rows(db,plan,e.seq).first else { throw AgentError.store }
            try db.run("UPDATE clone_items SET metadataDigest=? WHERE planID=? AND seq=?",[Self.bond(row,db.secret),plan,String(e.seq)])
            ready.append(e)
        }
        fsync(stage.fd)
        try mark("swap_intent",ready)

        // 2. One rename per unit. Nothing is copied, on no volume.
        var moved = [Entry]()
        for e in ready {
            if cancelled() { report.cancelled = true }
            if report.cancelled { try drop([e],"cancelled"); continue }
            step(.moving,report.removedCount+moved.count)
            if let code = expired ? "expired":try started(e) { try drop([e],code); continue }
            let expected = StackObject(e.seal.entries[0])
            try checkpoint("before_move",e.unit.path,stage.path+"/"+e.name)
            guard StackObject.at(e.dir,e.leaf) == expected else { try drop([e],"changed"); continue }
            try checkpoint("at_move",e.unit.path,stage.path+"/"+e.name)
            guard sp_restore(e.dir,e.leaf,stage.fd,e.name) == 0 else { try drop([e],Self.refusal(errno)); continue }
            moved.append(e)
            // Someone may have replaced the name since the last look. Their package goes straight back.
            guard StackObject.at(stage.fd,e.name) == expected else {
                moved.removeLast()
                if sp_restore(stage.fd,e.name,e.dir,e.leaf) == 0 { try drop([e],"changed") } else { try keep(e,"identity_unverified") }
                continue
            }
            fsync(e.dir)
            try checkpoint("moved",e.unit.path,stage.path+"/"+e.name)
        }
        fsync(stage.fd)
        try mark("swapped",moved)
        guard !moved.isEmpty else { return }

        // 3. Out of reach by path. Whoever still holds a file shows up now, and the content is final after that.
        func users(_ e: Entry,_ a: Activity) -> Set<Int32> {
            e.seal.entries.filter(\.regular).reduce(a.working(in:stage.path+"/"+e.name)) { $0.union(a.holding(stage.device,$1.inode)) }
        }
        var activity = Activity.capture(under:[stage.path],objects:true)
        // Leftovers of an app only count as such while that app rests. Whoever touched one works there, so it gets no second look.
        var woken = Set<String>()
        func again() -> Bool {
            var wait = false
            for e in moved where !users(e,activity).isEmpty {
                if e.unit.proof == .temporary { woken.insert(e.name); report.saw(activity.names(users(e,activity))) } else { wait = true }
            }
            return wait
        }
        for _ in 1..<StackGate.looks where activity.openFilesRead && activity.processListRead && !cancelled() && again() {
            Thread.sleep(forTimeInterval:StackGate.pause)
            activity = Activity.capture(under:[stage.path],objects:true)
        }
        var proven = [Entry](), witnesses = [String:String]()
        for e in moved {
            var reason: String?
            if cancelled() { report.cancelled = true }
            if report.cancelled { reason = "cancelled" }
            else if !activity.openFilesRead || !activity.processListRead { reason = "activity_unknown" }
            else if woken.contains(e.name) || StackGate.used(stage.path+"/"+e.name,activity) ||
                        e.seal.entries.contains(where:{ $0.regular && activity.held(stage.device,$0.inode) }) { reason = "process_open"; report.saw(activity.names(users(e,activity))) }
            else {
                do {
                    let now = try StackSeal.read(stage.fd,e.name,cancelled:cancelled)
                    if now.seal != e.unit.seal { reason = "changed" }
                    else if try !witnessed(e.unit,&witnesses) { reason = "witness_changed" }
                } catch let error as AgentError { reason = error.code }
            }
            if let reason { try putBack(e,reason) } else { proven.append(e) }
        }
        guard !proven.isEmpty else { return }
        guard stays() else {
            for e in proven { try putBack(e,cancelled() ? "cancelled":"kept_missing") }
            return
        }
        // What stays has to be on the medium before anything goes.
        guard sp_flush(stage.fd) == 0 else {
            for e in proven { try putBack(e,"store_unavailable") }
            return
        }
        try mark("verified",proven)

        // 4. Commit unit by unit. From here on a restart finishes instead of undoing.
        for e in proven {
            if cancelled() { report.cancelled = true }
            if let reason = report.cancelled ? "cancelled":expired ? "expired":try started(e) ?? (db.revision() == gate.revision ? nil:"policy_changed") { try putBack(e,reason); continue }
            var fresh = [String:String]()
            guard try witnessed(e.unit,&fresh) else { try putBack(e,"witness_changed"); continue }
            step(.removing,report.removedCount)
            guard let row = try Self.rows(db,plan,e.seq).first else { throw AgentError.store }
            // The state alone could be flipped. Only this second digest proves that all checks had passed.
            guard try db.run("UPDATE clone_items SET state='retire_intent',metadataDigest=? WHERE planID=? AND seq=? AND state='verified'",
                             [Self.bond(row,db.secret,committed:true),plan,String(e.seq)]) == 1 else { throw AgentError.store }
            try each([e],"retire_intent")
            let result = Self.remove(stage,e.name,e.seal.entries) { try self.checkpoint($0,e.unit.path,self.stage.path+"/"+e.name) }
            report.bytes += result.bytes
            if let reason = result.reason { try keep(e,reason); continue }
            try checkpoint("removed",e.unit.path,stage.path+"/"+e.name)
            try db.run("UPDATE clone_items SET state='completed',privateUsed=? WHERE planID=? AND seq=?",[String(result.bytes),plan,String(e.seq)])
            unlinkat(stage.fd,e.name+".list",0)
            report.removedCount += 1
            if report.removed.count < 20 { report.removed.append(Item(path:e.unit.path,bytes:e.unit.bytes)) }
            step(.removing,report.removedCount)
        }
    }

    private static func refusal(_ code: Int32) -> String {
        switch code {
        case EXDEV: return "other_volume"
        case EPERM: return "needs_access"
        case EACCES: return "not_permitted"
        case ENOENT: return "changed"
        case ENOSPC, EDQUOT: return "disk_full"
        default: return "failed"
        }
    }

    private func putBack(_ e: Entry,_ reason: String) throws {
        guard StackObject.at(stage.fd,e.name) == StackObject(e.seal.entries[0]) else { return try keep(e,"identity_unverified") }
        guard sp_restore(stage.fd,e.name,e.dir,e.leaf) == 0 else { return try keep(e,errno == EEXIST ? "original_exists":"restore_failed") }
        fsync(e.dir); fsync(stage.fd)
        report.returned = true
        try drop([e],reason)
    }

    private static func same(_ dir: Int32,_ leaf: String,_ e: StackSeal.Entry,_ device: Int32) -> Bool {
        var st = stat(), generation: UInt32 = 0, rules: UInt32 = 0
        guard fstatat(dir,leaf,&st,AT_SYMLINK_NOFOLLOW) == 0, st.st_dev == device, StackObject(st) == StackObject(e) else { return false }
        guard e.regular else { return true }
        let modified = Int64(st.st_mtimespec.tv_sec)*1_000_000_000+Int64(st.st_mtimespec.tv_nsec)
        return st.st_size == e.size && modified == e.modified && sp_trait(dir,leaf,&generation,&rules) == 0 && generation == e.generation
    }
    private static func children(_ entries: [StackSeal.Entry]) -> [[Int]] {
        var list = [[Int]](repeating:[],count:entries.count)
        for (i,e) in entries.enumerated() where e.parent >= 0 { list[Int(e.parent)].append(i) }
        return list
    }

    /// Exactly the frozen list, relative to open folders. A name that is not on it stops the folder.
    /// An entry that is already gone was removed before an interruption.
    private static func remove(_ stage: MergeStage,_ name: String,_ entries: [StackSeal.Entry],step: @escaping (String) throws -> Void = { _ in })
        -> (bytes: Int64,reason: String?) {
        let children = children(entries), exit = StackExit(stage,name)
        var bytes: Int64 = 0, reason: String?, first = true, asked = false
        func visit(_ dir: Int32,_ index: Int) {
            let e = entries[index], leaf = index == 0 ? name:e.name
            var st = stat()
            guard fstatat(dir,leaf,&st,AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { reason = reason ?? "remove_failed" }
                return
            }
            guard same(dir,leaf,e,stage.device) else { reason = reason ?? "late_change"; return }
            if e.folder {
                let fd = openat(dir,leaf,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
                guard fd >= 0 else { reason = reason ?? "remove_failed"; return }
                defer { close(fd) }
                guard StackObject.of(fd) == StackObject(e) else { reason = reason ?? "late_change"; return }
                for child in children[index] { visit(fd,child) }
            } else if !asked {
                asked = true
                do { try step("at_remove") } catch { reason = reason ?? "remove_failed"; return }
            }
            exit.pause = first && !e.folder ? { try? step("leaving") }:{}
            switch exit.remove(dir,leaf,index,folder:e.folder,{ same($0,$1,e,stage.device) }) {
            case .gone(let own): bytes += own
            case .changed: reason = reason ?? "late_change"; return
            case .foreign: reason = reason ?? "foreign_content"; return
            case .failed: reason = reason ?? "remove_failed"; return
            }
            if first, !e.folder { first = false; do { try step("removing") } catch { reason = reason ?? "remove_failed" } }
        }
        visit(stage.fd,0)
        fsync(stage.fd)
        return (bytes,reason)
    }

    /// Nothing of the list is missing. What was added or written since then does not matter here, it only goes back as well.
    private static func complete(_ stage: MergeStage,_ name: String,_ entries: [StackSeal.Entry]) -> Bool {
        let children = children(entries)
        func visit(_ dir: Int32,_ index: Int) -> Bool {
            let e = entries[index], leaf = index == 0 ? name:e.name
            guard let object = StackObject.at(dir,leaf) else { return false }
            guard e.folder else { return true }
            guard object == StackObject(e) else { return false }
            let fd = openat(dir,leaf,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            return children[index].allSatisfy { visit(fd,$0) }
        }
        return visit(stage.fd,0)
    }
    /// Puts entries that were on their way out back into their folder.
    private static func collect(_ stage: MergeStage,_ name: String,_ entries: [StackSeal.Entry]) -> Bool {
        StackExit.collect(stage,name) { fd,item,index in
            guard entries.indices.contains(index) else { return false }
            if index == 0 { return sp_restore(fd,item,stage.fd,name) == 0 }
            var way = [Int](), at = Int(entries[index].parent)
            while at >= 0 { way.append(at); at = Int(entries[at].parent) }
            var dir = dup(stage.fd)
            for i in way.reversed() {
                let next = openat(dir,i == 0 ? name:entries[i].name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
                close(dir); dir = next
                guard dir >= 0, StackObject.of(dir) == StackObject(entries[i]) else { if dir >= 0 { close(dir) }; return false }
            }
            defer { close(dir) }
            return sp_restore(fd,item,dir,entries[index].name) == 0
        }
    }

    private func finish() throws {
        // APFS returns blocks shortly after the last name is gone.
        var last = service.capacityReading()
        if report.removedCount > 0, let before = report.before {
            for _ in 0..<8 where (last ?? 0)-before < report.bytes*9/10 { usleep(500_000); last = service.capacityReading() }
        }
        report.after = last
        let now = service.clock()
        try db.transaction {
            let state = !report.unresolved.isEmpty ? "needs_recovery":report.removedCount > 0 ? "completed":"failed"
            try db.run("UPDATE clone_plans SET state=?,freeAfter=?,updatedAt=?,revision=revision+1 WHERE id=?",
                       [state,last.map(String.init),String(now),plan])
            try db.reading(report.action,phase:"after",at:now,free:last)
            try db.run("UPDATE meta SET resultRevision=resultRevision+1")
        }
    }

    // MARK: After an interruption

    static func rows(_ db: AgentStore,_ plan: String?,_ seq: Int? = nil) throws -> [[String]] {
        try db.rows("""
            SELECT i.planID,i.seq,i.sourceKey,i.targetKey,i.targetGeneration,i.temporaryName,i.sourceID,i.parentID,i.contentDigest,i.metadataDigest,i.state
            FROM clone_items i JOIN clone_plans p ON p.id=i.planID WHERE p.ruleVersion=3 AND p.state IN ('active','needs_recovery')
            AND i.state NOT IN ('completed','failed') AND (? IS NULL OR p.id=?) AND (? IS NULL OR i.seq=?) ORDER BY i.planID,i.seq
            """,[plan,plan,seq.map(String.init),seq.map(String.init)])
    }
    /// Ties path, place, content and list of one row together.
    static func bond(_ r: [String],_ secret: String,committed: Bool = false) -> String {
        digest([secret,committed ? "commit":"move"]+r.prefix(9))
    }

    /// A unit that is still whole goes back to its place, also after the commit. If something is gone already, only the
    /// frozen list is finished, and only while everything that was promised to stay is there unchanged.
    /// An unclear case stays in the stage and is reported.
    static func recover(_ db: AgentStore,archive: Archive,plan: String? = nil) throws {
        let open = try db.rows("SELECT id,actionID FROM clone_plans WHERE ruleVersion=3 AND state IN ('active','needs_recovery') AND (? IS NULL OR id=?)",[plan,plan])
        guard !open.isEmpty else { return }
        try db.run("PRAGMA synchronous=FULL")
        let stage = try MergeStage(archive)
        for r in try rows(db,plan) {
            let (state,reason,bytes) = resolve(r,stage,db.secret)
            try db.run("UPDATE clone_items SET state=?,reason=?,privateUsed=coalesce(privateUsed,0)+? WHERE planID=? AND seq=?",
                       [state ?? r[10],reason,String(bytes),r[0],r[1]])
            if state != nil, r[5] == r[0]+"-"+r[1], !r[5].contains("/") { unlinkat(stage.fd,r[5]+".list",0) }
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

    private static func resolve(_ r: [String],_ stage: MergeStage,_ secret: String) -> (state: String?,reason: String,bytes: Int64) {
        let path = r[3], name = r[5]
        // The journal is a file as well. It may only name what a run could have written.
        guard name == r[0]+"-"+r[1], !name.contains("/"), StackGate.outside(path) == nil else { return (nil,"journal_invalid",0) }
        if r[4].hasPrefix(StackCheckpoint.mark) {
            guard bond(r,secret,committed:r[10] == "retire_intent") == r[9] else { return (nil,"journal_invalid",0) }
            return StackCheckpoint.resolve(r,stage,committed:r[10] == "retire_intent")
        }
        let list = r[10] == "intent" ? nil:StackList.read(stage.fd,name+".list",r[8])
        if let list, bond(r,secret,committed:r[10] == "retire_intent") == r[9], !collect(stage,name,list.entries) { return (nil,"foreign_content",0) }
        let staged = StackObject.at(stage.fd,name)
        if staged == nil {
            var st = stat()
            guard fstatat(stage.fd,name,&st,AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { return (nil,"identity_unverified",0) }
        }
        if r[10] == "intent" { return staged == nil ? ("failed","interrupted",0):(nil,"identity_unverified",0) }
        guard bond(r,secret,committed:r[10] == "retire_intent") == r[9] else { return (nil,"journal_invalid",0) }
        if r[10] == "retire_intent" {
            guard let staged else { return ("completed","reconciled",0) }
            guard staged.key(stage.volume) == r[6] else { return (nil,"identity_unverified",0) }
            guard let list else { return (nil,"journal_invalid",0) }
            if !complete(stage,name,list.entries) {
                guard list.stays.allSatisfy({ $0.holds(stage.volume) }) else { return (nil,"kept_missing",0) }
                let result = remove(stage,name,list.entries)
                return result.reason == nil ? ("completed","reconciled",result.bytes):(nil,result.reason!,result.bytes)
            }
        }
        // Still whole. A missing stage entry means that the rename never happened or was undone.
        guard let staged else { return ("failed","interrupted",0) }
        guard staged.key(stage.volume) == r[6] else { return (nil,"identity_unverified",0) }
        let dir = Darwin.open((path as NSString).deletingLastPathComponent,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
        guard dir >= 0 else { return (nil,"folder_missing",0) }
        defer { close(dir) }
        guard StackObject.of(dir)?.key(stage.volume) == r[7] else { return (nil,"folder_missing",0) }
        guard sp_restore(stage.fd,name,dir,(path as NSString).lastPathComponent) == 0 else {
            return (nil,errno == EEXIST ? "original_exists":"restore_failed",0)
        }
        fsync(dir); fsync(stage.fd)
        return ("failed","restored",0)
    }

    /// Units that still wait for a decision, with their place in the stage.
    static func unresolved(_ db: AgentStore,archive: Archive) throws -> [Item] {
        try db.rows("""
            SELECT i.targetKey,i.oldPrivateBytes,i.reason,i.temporaryName FROM clone_items i JOIN clone_plans p ON p.id=i.planID
            WHERE p.ruleVersion=3 AND p.state='needs_recovery' AND i.state NOT IN ('completed','failed') ORDER BY p.confirmedAt,i.planID,i.seq
            """).map { r in
            let kept = Archive.physical(archive.folder)+"/ablage/"+r[3]
            var st = stat()
            return Item(path:r[0],bytes:Int64(r[1]) ?? 0,reason:r[2],kept:lstat(kept,&st) == 0 ? kept:nil)
        }
    }
}

/// Identity of a file, folder or link. A rename keeps it.
struct StackObject: Equatable {
    let inode: UInt64
    let birth: Int64
    let kind: UInt16

    init(_ st: stat) {
        inode = st.st_ino; kind = st.st_mode & S_IFMT
        birth = Int64(st.st_birthtimespec.tv_sec)*1_000_000_000+Int64(st.st_birthtimespec.tv_nsec)
    }
    init(_ e: StackSeal.Entry) { inode = e.inode; birth = e.birth; kind = e.mode & S_IFMT }
    static func at(_ dir: Int32,_ name: String) -> StackObject? {
        var st = stat()
        return fstatat(dir,name,&st,AT_SYMLINK_NOFOLLOW) == 0 ? StackObject(st):nil
    }
    static func of(_ fd: Int32) -> StackObject? {
        var st = stat()
        return fstat(fd,&st) == 0 ? StackObject(st):nil
    }
    func key(_ volume: String) -> String { digest([volume,String(inode),String(birth),String(kind)]) }
}
