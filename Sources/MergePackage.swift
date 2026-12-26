import Foundation

/// Live reasons against touching a file. The report, the dialog and every batch of a run
/// ask the same gate, so no caller can work with a looser rule.
struct MergeGate {
    let now, revision: Int
    let quiet: Int
    let locks: [(path: String,lock: SessionLock)]
    let kept, registered, cleanup: [String]
    let unreadable: Bool
    var activity: Activity?
    /// Asking the environment costs more than all other rules together.
    private let testing = Archive.testLocation != nil

    init(_ v: StorageView,db: AgentStore,protection: Protection? = nil,now: Int? = nil,ignoring plan: String = "") throws {
        let p = protection ?? v.protection
        self.now = now ?? v.now
        revision = p.policyRevision
        unreadable = p.unreadable
        quiet = Int(ProcessInfo.processInfo.environment["DISKMOTH_RUHE"] ?? "") ?? 900
        locks = (p.locks ?? []).filter { $0.id != plan }.map { (folded($0.path),$0) }
        // A rule for a category or project reaches single paths through the shared advice.
        let ruled = ((v.advice?.measures ?? [])+(v.advice?.protected ?? [])).flatMap(\.members).filter {
            $0.policy?.reasonCodes.contains { ["keep","deferred"].contains($0) } == true
        }.map(\.path)
        let named = p.preferences.filter { $0.scope == "path" && $0.effect != "prefer" }.map(\.selector)
        kept = (p.paths+named+ruled).map(folded)
        projects = Set(p.preferences.filter { $0.scope == "project" && $0.effect == "keep" }.map {
            ($0.selector as NSString).deletingLastPathComponent
        })
        // An approval belongs to one generation. Replacing an inode would silently void it.
        registered = try db.rows("""
            SELECT canonicalPath FROM artifacts WHERE replacedAt IS NULL
            UNION SELECT path FROM review_cases WHERE state='released' UNION SELECT path FROM plan_claims
            """).filter { validAgentPath($0[0]) }.map { folded($0[0]) }
        // Deleting a folder frees more than merging inside it. Never count both.
        cleanup = (v.cleanup?.options ?? []).map { folded($0.path) }
    }
    let projects: Set<String>

    /// The smallest folder that a build replaces as a whole.
    static func unit(_ path: String) -> String {
        TwinRules.bundle(path) ?? (path as NSString).deletingLastPathComponent
    }

    mutating func observe(_ paths: [String]) {
        // Nobody registers a task in an open folder. There every process anywhere inside counts.
        let open = Set(paths.compactMap { TwinRoot($0) }.filter(\.open).map(\.path))
        let seen = Activity.capture(under:Array(Set(paths.map(Self.unit)).union(open)),objects:true)
        activity = seen
        var used = Set<String>()
        func climb(_ path: String) {
            var part = path[...]
            while !part.isEmpty, used.insert(String(part)).inserted, let cut = part.lastIndex(of:"/") { part = part[..<cut] }
        }
        for p in seen.processes {
            climb(readablePath(p.path))
            if p.pid != getpid(), let cwd = p.cwd { climb(cwd) }
        }
        for file in seen.open where file.pid != getpid() { climb(file.path) }
        inUse = used
    }
    /// Every folder with a process inside, by program, working directory or open file.
    private var inUse = Set<String>()

    struct Hold { let code: String; var until: Int? = nil }

    /// Entries that can matter below one folder. Thousands of files share a few folders, and every folder only
    /// looks at what its parent kept. The rules themselves are asked for each file as before.
    private final class Near {
        struct Part { let kept, registered, cleanup: [String]; let locks: [(path: String,lock: SessionLock)] }
        var parts = [String:Part]()
        func part(_ folder: String,_ whole: Part) -> Part {
            if let hit = parts[folder] { return hit }
            let above = folder == "/" || folder.isEmpty ? whole:part((folder as NSString).deletingLastPathComponent,whole)
            func near(_ path: String) -> Bool { isUnder(path,folder) || isUnder(folder,path) }
            let result = Part(kept:above.kept.filter(near),registered:above.registered.filter(near),cleanup:above.cleanup.filter(near),
                              locks:above.locks.filter { near($0.path) || $0.lock.movedDevice != nil })
            parts[folder] = result
            return result
        }
    }
    private let near = Near()

    func hold(_ file: TwinIndex.File) -> Hold? {
        if let code = TwinRules.excluded(file.path) { return Hold(code:code) }
        guard !unreadable else { return Hold(code:"policy_unreadable") }
        guard !testing || Archive.permitsTestConfirmation(paths:[file.path]) else { return Hold(code:"outside") }
        let path = folded(file.path), root = TwinRoot(file.path)
        let part = near.part((path as NSString).deletingLastPathComponent,.init(kept:kept,registered:registered,cleanup:cleanup,locks:locks))
        if part.kept.contains(where:{ isUnder(path,$0) || isUnder($0,path) }) ||
            root.map({ projects.contains($0.name) }) == true { return Hold(code:"keep") }
        if let lock = part.locks.first(where:{ entry in
            entry.lock.code != "mixed_parent" && isUnder(path,entry.path) || isUnder(entry.path,path) ||
                entry.lock.movedDevice != nil && entry.lock.covers(file.path)
        }) { return Hold(code:lock.lock.code) }
        if part.registered.contains(where:{ isUnder(path,$0) }) { return Hold(code:"registered") }
        if part.cleanup.contains(where:{ isUnder(path,$0) }) { return Hold(code:"cleanup") }
        let last = Int(max(file.modified,file.changed)/1_000_000_000)
        if now-last < quiet { return Hold(code:"recent",until:last+quiet) }
        guard let activity else { return nil }
        guard activity.openFilesRead, activity.processListRead else { return Hold(code:"activity_unknown") }
        if activity.held(file.device,file.inode) || inUse.contains(Self.unit(file.path)) ||
            root.map({ $0.open && inUse.contains($0.path) }) == true { return Hold(code:"process_open") }
        return nil
    }

    /// What has to happen before another look can pay off. nil means the file stays out.
    static func trigger(_ code: String) -> String? {
        switch code {
        case "session_active","session_uncertain","cooldown": return "session_end"
        case "process_open": return "process_end"
        case "recent": return "quiet_period"
        case "pending_review": return "user_review"
        case "activity_unknown": return "access_change"
        case "several": return "all_released"
        case "next_run": return "next_merge"
        default: return nil
        }
    }
}

/// Copies that can share their blocks with one unchanged source. Paths, content, rights and
/// dates stay. The estimate counts only blocks that APFS reports as private to a target.
struct MergePackage {
    struct Item {
        let digest: String
        let source, target: TwinIndex.File
        let bytes: Int64
        var project: String { TwinRoot(target.path)?.name ?? "" }
    }
    struct Held {
        var count = 0
        var bytes: Int64 = 0
        var projects = Set<String>()
        var until: Int?
    }
    let items: [Item]
    let held: [String:Held]
    let at, indexedAt, revision: Int
    let coverage: String

    var bytes: Int64 { items.reduce(0) { $0+$1.bytes } }
    var waiting: [(code: String,held: Held)] {
        held.filter { MergeGate.trigger($0.key) != nil }.map { ($0.key,$0.value) }.sorted {
            $0.held.bytes == $1.held.bytes ? $0.code < $1.code:$0.held.bytes > $1.held.bytes
        }
    }
    var waitingBytes: Int64 { waiting.reduce(0) { $0+$1.held.bytes } }
    var retryAt: Int? { waiting.compactMap(\.held.until).min() }
    /// Bound to the exact versions of every source and target.
    var id: String {
        var fields = [String(TwinIndex.version),String(revision)]
        for item in items {
            fields.append(item.digest)
            for file in [item.source,item.target] {
                fields.append(file.path)
                fields += file.key
                fields += [String(file.mode),String(file.gid)]
            }
        }
        return "m_"+digest(fields)
    }

    struct Group {
        let project: String
        let items: [Item]
        let bytes: Int64
    }
    static func groups(_ items: [Item]) -> [Group] {
        let named = Dictionary(grouping:items,by:\.project).map { name,list in
            Group(project:name,items:list,bytes:list.reduce(0) { $0+$1.bytes })
        }
        return named.sorted { $0.bytes == $1.bytes ? $0.project < $1.project:$0.bytes > $1.bytes }
    }

    /// A goal can leave projects out. Neither side of a pair may touch them.
    func excluding(_ projects: Set<String>,db: AgentStore) throws -> MergePackage {
        guard !projects.isEmpty else { return self }
        let map = try SearchHistory.projectMap(db)
        var known = [String:Bool]()
        func out(_ path: String) -> Bool {
            guard let root = ProjectRoot(path) else { return true }
            if let hit = known[root.path] { return hit }
            let hit = SearchHistory.excluded(path,projects,map,db)
            known[root.path] = hit
            return hit
        }
        // Waiting amounts are sums per reason and cannot be split afterwards.
        return MergePackage(items:items.filter { !out($0.source.path) && !out($0.target.path) },held:[:],at:at,
                            indexedAt:indexedAt,revision:revision,coverage:"partial")
    }

    static func plain(_ file: TwinIndex.File) -> Bool {
        let fd = open_local_file(file.path)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        return sp_plain(fd) == 1 && fstat(fd,&st) == 0 && TwinIndex.File(file.path,st) == file
    }

    static func read(_ v: StorageView,db: AgentStore,index: TwinIndex? = nil,
                     limit: Int = MergeRun.maximum,own: (String) -> Int64 = { private_size($0) }) throws -> MergePackage? {
        guard let index = index ?? v.archive.twins() else { return nil }
        // A changed file drops out here. Its replacement needs a new digest first.
        let live = index.groups.map { ($0.digest,$0.files.filter { TwinIndex.File.read($0.path) == $0 }) }.filter { $0.1.count > 1 }
        var gate = try MergeGate(v,db:db)
        let paths = live.flatMap { $0.1.map(\.path) }
        if !paths.isEmpty { gate.observe(paths) }
        var items = [Item](), held = [String:Held]()
        for (digest,files) in live {
            var ready = [(file: TwinIndex.File,bytes: Int64)](), blocked = [(file: TwinIndex.File,bytes: Int64,hold: MergeGate.Hold)]()
            for file in files {
                let bytes = own(file.path)
                let hold = gate.hold(file) ?? (bytes < 0 || !plain(file) ? .init(code:"attributes"):nil)
                if let hold { blocked.append((file,max(0,bytes),hold)) } else { ready.append((file,bytes)) }
            }
            // Keep the copy that already shares the most, so every target is a full gain.
            ready.sort { ($0.bytes,$0.file.birth,$0.file.path) < ($1.bytes,$1.file.birth,$1.file.path) }
            for target in ready.dropFirst() where TwinRules.worth(target.bytes,target.file.size) {
                items.append(Item(digest:digest,source:ready[0].file,target:target.file,bytes:target.bytes))
            }
            blocked.sort { ($0.bytes,$0.file.path) < ($1.bytes,$1.file.path) }
            func count(_ entry: (file: TwinIndex.File,bytes: Int64,hold: MergeGate.Hold),_ code: String) {
                guard TwinRules.worth(entry.bytes,entry.file.size) else { return }
                var sum = held[code] ?? Held()
                sum.count += 1
                sum.bytes += entry.bytes
                if let root = TwinRoot(entry.file.path) { sum.projects.insert(root.name) }
                if let until = entry.hold.until { sum.until = min(sum.until ?? until,until) }
                held[code] = sum
            }
            // One free copy has to stay as the source. A file that is held for good never becomes it,
            // so an amount only counts if its own event leaves two files or one was free before.
            for entry in blocked where MergeGate.trigger(entry.hold.code) == nil { count(entry,entry.hold.code) }
            let events = Dictionary(grouping:blocked.filter { MergeGate.trigger($0.hold.code) != nil },by:{ MergeGate.trigger($0.hold.code)! })
            var spare = [(file: TwinIndex.File,bytes: Int64,hold: MergeGate.Hold)]()
            for list in events.values {
                for entry in list.dropFirst(ready.isEmpty ? 1:0) { count(entry,entry.hold.code) }
                if ready.isEmpty { spare.append(list[0]) }
            }
            // Single copies behind different events pair up only after all of them.
            spare.sort { ($0.bytes,$0.file.path) < ($1.bytes,$1.file.path) }
            for entry in spare.dropFirst() { count(entry,"several") }
        }
        // The dialog, the goal and the report offer the same list. What exceeds one run comes after it.
        items.sort { $0.bytes == $1.bytes ? $0.target.path < $1.target.path:$0.bytes > $1.bytes }
        if items.count > limit {
            let rest = items[limit...]
            held["next_run"] = Held(count:rest.count,bytes:rest.reduce(0) { $0+$1.bytes },projects:Set(rest.map(\.project)))
            items = Array(items.prefix(limit))
        }
        let complete = index.partial == nil && index.scanAt == v.scan?.at
        return MergePackage(items:items,held:held,at:v.now,indexedAt:index.at,revision:gate.revision,
                            coverage:complete ? "measured":"partial")
    }
}

/// The few values every first answer carries, so an agent needs no second call to decide.
struct MergeBrief: Codable {
    var state = "index_missing"
    var bytes: Int64 = 0, waitingBytes: Int64 = 0
    var count = 0, waitingCount = 0
    var trigger: String? = "next_scan"
    var waitingProjects: [String]?
    var packageID, confirm, coverage: String?
    var comparedAt: Int?

    init(_ package: MergePackage?) {
        guard let package else { return }
        let first = package.waiting.first
        state = !package.items.isEmpty ? "ready":first != nil ? "waiting":"empty"
        bytes = package.bytes; count = package.items.count
        waitingBytes = package.waitingBytes
        waitingCount = package.waiting.reduce(0) { $0+$1.held.count }
        trigger = first.flatMap { MergeGate.trigger($0.code) }
        waitingProjects = first.map { Array($0.held.projects.sorted().prefix(3)) }
        if !package.items.isEmpty { packageID = package.id; confirm = "app" }
        coverage = package.coverage; comparedAt = package.indexedAt
    }
}

extension StorageView {
    func merge() -> MergePackage? { database.flatMap { try? MergePackage.read(self,db:$0) } }
}

/// One answer for app, CLI and MCP. It names what can be merged now, what waits and for which
/// event. Paths of single files appear only when a project or package is asked for.
enum MergeReport {
    static let summary = dm("Gleiche Dateien teilen sich danach ihre Blöcke. Alle Pfade und Inhalte bleiben.")

    static func fields(_ package: MergePackage?) -> JSONObject {
        (try? jsonValue(MergeBrief(package)) as? JSONObject) ?? [:]
    }

    static func read(_ db: AgentStore,_ args: AgentRequest,service: StorageService,local: Bool) throws -> AgentResponse {
        let v = service.view()
        let package = try MergePackage.read(v,db:db)
        let open = try db.rows("""
            SELECT i.targetKey,i.temporaryName,i.reason,p.state FROM clone_items i JOIN clone_plans p ON p.id=i.planID
            WHERE p.ruleVersion=2 AND p.state IN ('active','needs_recovery') AND i.state NOT IN ('completed','failed') ORDER BY i.seq
            """)
        var data = fields(package)
        data["basis"] = "apfs_private"
        if let id = args.id, id != package?.id { throw AgentError("stale",dm("Der Bestand hat sich geändert. Paket neu lesen."),4) }
        let state = data["state"] as? String ?? "empty"
        let detail = args.id != nil || args.project != nil
        let items = (package?.items ?? []).filter { args.project == nil || $0.project == args.project }
            .sorted { $0.bytes == $1.bytes ? $0.target.path < $1.target.path:$0.bytes > $1.bytes }
        let binding = digest([db.archiveID,package?.id ?? "",args.project ?? "",String(detail)])
        var body: JSONObject
        if detail {
            body = try page(items,request:args,binding:binding,token:LocalToken(db.secret)) { item in
                func short(_ file: TwinIndex.File) -> String {
                    TwinRoot(file.path).map { String(file.path.dropFirst($0.path.count+1)) } ?? ""
                }
                return ["project":item.project,"worktree":nullable(TwinRoot(item.target.path)?.worktree),
                        "file":short(item.target),"sourceProject":item.source.path == item.target.path ? "":TwinRoot(item.source.path)?.name ?? "",
                        "source":short(item.source),"bytes":item.bytes]
            }
        } else {
            body = try page(MergePackage.groups(items),request:args,binding:binding,token:LocalToken(db.secret)) { group in
                ["project":group.project,"count":group.items.count,"bytes":group.bytes]
            }
        }
        func rows(_ waiting: Bool) -> [JSONObject] {
            let list = (package?.held ?? [:]).filter { (MergeGate.trigger($0.key) != nil) == waiting }.sorted { a,b in
                a.value.bytes == b.value.bytes ? a.key < b.key:a.value.bytes > b.value.bytes
            }
            return list.map { code,held -> JSONObject in
                ["reason":code,"trigger":nullable(MergeGate.trigger(code)),"count":held.count,"bytes":held.bytes,
                 "projects":Array(held.projects.sorted().prefix(3)),"until":nullable(held.until)]
            }
        }
        body["waiting"] = rows(true)
        body["excluded"] = rows(false)
        if let result = try last(db) { body["lastResult"] = result }
        if !open.isEmpty {
            data["unresolvedCount"] = open.count
            let running = open.contains { $0[3] == "active" }
            if local {
                let folder = Archive.physical(service.archive.folder)+"/ablage/"
                body["unresolved"] = open.prefix(20).map { ["target":$0[0],"kept":folder+$0[1],"reason":$0[2]] as JSONObject }
            }
            body["decision"] = Decision.make("merge",package?.at,running ? "executing":"needs_recovery",
                running ? "executing":open[0][2].isEmpty ? "interrupted":open[0][2],
                running ? dm("DiskMoth legt gerade gleiche Dateien zusammen."):
                    dm("Der Abschluss einzelner Dateien ist offen. Beide Fassungen sind vollständig erhalten. DiskMoth prüft sie erneut."),data)
            return AgentResponse(body)
        }
        let text: String
        switch state {
        case "ready": text = summary+dm(" Der Nutzer bestätigt das Paket in DiskMoth unter „Aufräumen“.")
        case "waiting": text = dm("Gleiche Dateien gefunden. Zurzeit hält sie ein Schutzgrund fest. Der Auslöser für die nächste Prüfung steht dabei.")
        case "index_missing": text = dm("Der Vergleich gleicher Dateien entsteht nach dem nächsten Vollscan.")
        default: text = dm("Keine Kopie ab 64 KB mit eigenem Speicherbedarf gefunden.")
        }
        body["decision"] = Decision.make("merge",package?.at,state,state == "ready" ? "confirmation_required":data["trigger"] as? String ?? state,
                                         text,data,check:package?.items.isEmpty == true ? package?.retryAt:nil)
        return AgentResponse(body)
    }

    /// Estimate, proven blocks and the container reading stay separate values.
    static func last(_ db: AgentStore,action: String? = nil) throws -> JSONObject? {
        guard let p = try db.rows("""
            SELECT id,actionID,updatedAt,freeBefore,freeAfter,state,
              (SELECT freeBytes FROM action_readings x WHERE x.actionID=p.actionID AND phase='five_minutes')
            FROM clone_plans p WHERE ruleVersion=2 AND state!='active' AND (? IS NULL OR actionID=?) ORDER BY confirmedAt DESC,updatedAt DESC LIMIT 1
            """,[action,action]).first else { return nil }
        let sum = try db.rows("""
            SELECT count(*),coalesce(sum(oldPrivateBytes),0),CASE WHEN count(privateAfter)=count(*) THEN coalesce(sum(privateAfter),0) END,
              CASE WHEN count(privateLater)=count(*) THEN sum(privateLater) END,count(privateAfter) FROM clone_items
            WHERE planID=? AND state='completed'
            """,[p[0]])[0]
        let skipped = try db.rows("""
            SELECT reason,count(*) FROM clone_items WHERE planID=? AND state='failed' GROUP BY reason ORDER BY count(*) DESC,reason
            """,[p[0]])
        let before = Int64(p[3]), after = Int64(p[4])
        return ["actionID":p[1],"at":nullable(Int(p[2])),"state":p[5],"count":Int(sum[0]) ?? 0,"measuredCount":Int(sum[4]) ?? 0,"privateBefore":nullable(Int64(sum[1])),
                "privateAfter":nullable(Int64(sum[2])),"privateLater":nullable(Int64(sum[3])),"freeBefore":nullable(before),
                "freeAfter":nullable(after),"freeDeltaBytes":nullable(before.flatMap { a in after.map { $0-a } }),"freeLater":nullable(Int64(p[6])),
                "skipped":skipped.map { ["reason":$0[0],"count":Int($0[1]) ?? 0] as JSONObject }]
    }
}
