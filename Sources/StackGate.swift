import Darwin
import Foundation

/// Live reasons against removing one unit. Judge, dialog, run and stored approval ask the same gate,
/// so no caller can work with a looser rule.
struct StackGate {
    struct Hold: Equatable { let code: String; var until: Int?; var projects: [String] = []; var programs: [String] = [] }

    /// Reasons that end by themselves. A person may decide now and let the removal follow later.
    static let passing: Set<String> = ["session_active","session_uncertain","cooldown","process_open"]

    private let db: AgentStore
    private let base: MergeGate
    private let protection: Protection
    private let claims, linked: [String]
    private let started: [String:Int]
    private var tracked = Set<String>(), checked = Set<String>()
    private(set) var activity: Activity?
    var now: Int { base.now }
    var revision: Int { base.revision }

    /// `v` may be older than the rules. Those and the claims are always read again.
    init(_ v: StorageView,db: AgentStore,now: Int? = nil,ignoring plan: String = "") throws {
        self.db = db
        protection = Protection.read(from:v.archive.folder,now:now ?? epoch())
        base = try MergeGate(v,db:db,protection:protection,now:now,ignoring:plan,stack:true)
        claims = try db.rows("SELECT path FROM plan_claims").map { $0[0] }
        started = Dictionary(try db.rows("SELECT id,startedAt FROM sessions WHERE endedAt IS NULL").compactMap { row in
            Int(row[1]).map { (row[0],$0) }
        },uniquingKeysWith:max)
        linked = Self.references()
    }

    /// Programs that start by themselves point at a fixed path.
    private static func references() -> [String] {
        let folder = NSHomeDirectory()+"/Library/LaunchAgents"
        return ((try? FileManager.default.contentsOfDirectory(atPath:folder)) ?? []).filter { $0.hasSuffix(".plist") }.flatMap { name -> [String] in
            guard let d = NSDictionary(contentsOfFile:folder+"/"+name) else { return [] }
            return ([d["Program"] as? String].compactMap { $0 }+(d["ProgramArguments"] as? [String] ?? [])).filter { $0.hasPrefix("/") }.map(folded)
        }
    }

    /// Without `programs` the answer for a free unit is "activity_unknown". That is enough for an estimate.
    mutating func observe(_ paths: [String],programs: Bool = true) {
        if programs { activity = Activity.capture(under:paths,objects:true) }
        // A file in the index of a repository is work, even if it was only just added.
        for (root,list) in Dictionary(grouping:paths.filter { !checked.contains($0) },by:{ Self.repository($0) ?? "" }) {
            checked.formUnion(list)
            guard !root.isEmpty else { continue }
            for start in stride(from:0,to:list.count,by:100) {
                let part = Array(list[start..<min(list.count,start+100)])
                guard let output = Workspace.git(root,["-c","core.quotePath=false","ls-files","-z","--"]+part.map { ":(top,literal)"+$0.dropFirst(root.count+1) }) else {
                    tracked.formUnion(part); continue
                }
                let files = output.split(separator:"\0").map { root+"/"+$0 }
                for path in part where files.contains(where:{ isUnder($0,path) }) { tracked.insert(path) }
            }
        }
    }
    static func repository(_ path: String) -> String? {
        var folder = (path as NSString).deletingLastPathComponent, info = stat()
        while folder != "/" {
            if lstat(folder+"/.git",&info) == 0 { return folder }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }

    func hold(_ path: String,_ seal: StackSeal? = nil,changed: Int,born: Int? = nil) -> Hold? {
        evaluate(path,seal,changed:changed,born:born,projectProof:nil)
    }

    // Only the project report may discount a stale root. A report cannot create a stack unit.
    var projectGap: Bool { protection.hookGap == true }

    func projectHold(_ path: String,_ seal: StackSeal,proof: String) -> Hold? {
        evaluate(path,seal,changed:seal.changed,born:nil,projectProof:proof)
    }

    // For comparison only. Direct use, refs, tracked files, claims and markers
    // are still checked. This method cannot produce an executable stack unit.
    func comparisonHold(_ path: String,_ seal: StackSeal,proof: String) -> Hold? {
        evaluate(path,seal,changed:seal.changed,born:nil,projectProof:proof,comparison:true)
    }

    private func evaluate(_ path: String,_ seal: StackSeal?,changed: Int,born: Int?,projectProof: String?,comparison: Bool = false) -> Hold? {
        if let code = Self.outside(path) { return Hold(code:code) }
        guard !protection.unreadable else { return Hold(code:"policy_unreadable") }
        // A copy or an unpacked archive keeps old dates. Only the last change of the item itself is honest.
        let changed = max(changed,Self.touched(path))
        let own = folded(path), project = ProjectRoot(path)
        func touches(_ other: String) -> Bool { isUnder(own,other) || isUnder(other,own) }
        if let rule = protection.preferences.first(where:{ $0.effect != "prefer" && $0.matches(path,"stack") }) {
            return Hold(code:rule.effect == "keep" ? "keep":"deferred",until:rule.until)
        }
        if base.kept.contains(own) || project.map({ base.projects.contains($0.name) }) == true { return Hold(code:"keep") }
        if StackMarks.tagged(path) { return Hold(code:"tagged") }
        // Without a look at the index of the repository nobody knows whether the unit is work.
        if tracked.contains(path) || !checked.contains(path) && Self.repository(path) != nil { return Hold(code:"tracked") }
        if linked.contains(where:{ isUnder($0,own) }) { return Hold(code:"referenced") }
        if claims.contains(where:{ overlaps(path,$0) }) { return Hold(code:"reserved") }
        if base.registered.contains(own) {
            guard projectProof == "declared_synthetic_export",
                  (try? ProjectReview.declaration(path,db:db)) == true,
                  let others = try? db.rows("""
                      SELECT canonicalPath FROM artifacts WHERE replacedAt IS NULL AND canonicalPath<>?
                      UNION SELECT path FROM review_cases WHERE state='released'
                      """,[path]), !others.contains(where:{ overlaps($0[0],path) }) else { return Hold(code:"registered") }
        }
        if base.cleanup.contains(own) { return Hold(code:"cleanup") }
        let names = project.map { [$0.name] } ?? []
        // A mixed folder keeps itself. Its parts are judged one by one.
        let stamp = base.locks.contains { $0.lock.movedDevice != nil } ? project.flatMap { DirectoryStamp.read($0.path) } : nil
        let locks = base.locks.filter { entry in
            entry.lock.code == "mixed_parent" ? isUnder(entry.path,own):
                touches(entry.path) || stamp.map { entry.lock.movedDevice == $0.device && entry.lock.movedInode == String($0.inode) } == true
        }
        // The strongest reason counts, so a passing one never hides a permanent one.
        if let lock = locks.first(where:{ !Self.passing.contains($0.lock.code) }) { return Hold(code:lock.lock.code,projects:names) }
        let predatesSessions = locks.allSatisfy { entry in
            guard let start = started[entry.lock.id] else { return false }
            return max(changed,born ?? changed) < start
        }
        let ownerContext = comparison && locks.allSatisfy {
            SessionLock.context.contains($0.lock.code) && $0.lock.movedDevice == nil && $0.lock.path == project?.path
        }
        if !ownerContext, let lock = locks.first, projectProof == nil || !predatesSessions ||
           !ProjectReview.onlyStaleRoots(locks.map(\.lock),path:path,db:db,now:now) {
            // What the running task may have made itself is not up for decision.
            let since = locks.compactMap { started[$0.lock.id] }.min()
            let fresh = lock.lock.code != "cooldown" && (since.map { max(changed,born ?? changed) >= $0 } ?? true)
            return Hold(code:fresh ? "session_output":lock.lock.code,projects:names)
        }
        // A date in the future says nothing about rest.
        if changed > now || (!comparison && changed > now-base.quiet) { return Hold(code:"recent",until:changed > now ? nil:changed+base.quiet) }
        guard let activity, activity.openFilesRead, activity.processListRead else { return Hold(code:"activity_unknown") }
        if Self.used(path,activity) || seal.map({ s in s.entries.contains { $0.regular && activity.held(s.device,$0.inode) } }) == true {
            let pids = (seal?.entries ?? []).filter(\.regular).reduce(activity.working(in:path)) { $0.union(activity.holding(seal!.device,$1.inode)) }
            return Hold(code:"process_open",projects:names,programs:activity.names(pids))
        }
        return nil
    }

    /// Another program often looks for a moment only, for example because it noticed that names are gone. Nothing gets
    /// looser: the last look has to be as clean as the first one would have been.
    static let looks = 5, pause = 2.0
    static func patient(_ cancelled: () -> Bool,_ look: () throws -> Hold?) rethrows -> Hold? {
        for _ in 1..<looks {
            let hold = try look()
            guard hold?.code == "process_open", !cancelled() else { return hold }
            Thread.sleep(forTimeInterval:pause)
        }
        return try look()
    }

    /// `Int.max` for something that is gone. Compare it, never add to it.
    static func touched(_ path: String) -> Int {
        var info = stat()
        return lstat(path,&info) == 0 ? info.st_ctimespec.tv_sec:Int.max
    }

    static func used(_ path: String,_ activity: Activity) -> Bool {
        !activity.users(of:path).isEmpty || activity.processes.contains { $0.pid != getpid() && isUnder(readablePath($0.path),path) }
    }

    static var home: String { scanRoot == dataRoot ? Archive.physical(URL(fileURLWithPath:NSHomeDirectory())):readablePath(scanRoot) }
    static let temporary = Archive.physical(FileManager.default.temporaryDirectory)

    /// Places where no package is ever removed, whatever proof the caller brings.
    static func outside(_ path: String) -> String? {
        guard validAgentPath(path) else { return "outside" }
        let home = Self.home
        if isUnder(path,home) {
            // ~/Documents or ~/Library itself is a place, not a package.
            guard path != home, path.dropFirst(home.count+1).contains("/") else { return "outside" }
        } else {
            guard scanRoot == dataRoot, [temporary,"/private/tmp"].contains(where:{ path != $0 && isUnder(path,$0) }) else { return "outside" }
        }
        guard Archive.testLocation == nil || Archive.permitsTestConfirmation(paths:[path]) else { return "outside" }
        if [Archive.physical(Archive.location()),Archive.location().path,Bundle.main.bundlePath].contains(where:{ overlaps(path,$0) }) { return "own_storage" }
        if privateAgentPath(path) || (path.lowercased()+"/").contains("/library/cloudstorage/") { return "protected" }
        let above = (path as NSString).deletingLastPathComponent.lowercased().split(separator:"/").map(String.init)
        if above.contains(where:TwinRules.stores.contains) { return "store" }
        return above.contains { $0.hasSuffix(".app") } ? "code":nil
    }
}
