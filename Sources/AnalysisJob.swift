import Foundation

struct AnalysisJob: Codable {
    let projectID: String
    let scanAt, revision, budgetMiB: Int
    let resume: String?

    static let kinds = ["investigate","duplicates"]

    static func enqueue(_ operation: Operation, args: AgentRequest, view: StorageView,
                        channel: SessionChannel) throws -> JSONObject {
        guard view.archive.owner() != nil else { throw AgentError.noApp }
        guard let scan = view.scan else { throw AgentError("scan_missing",dm("Vollscan fehlt.")) }
        guard !view.protection.unreadable, let name = args.project else { throw AgentError.invalid }
        let db = try AgentStore(view.archive.folder,write:true)
        guard try db.connected(view.archive) else { throw AgentError.noApp }
        guard let project = try db.analysisProject(name,scan:scan) else {
            throw AgentError("project_missing",dm("Kein bekanntes Projekt."),3,"runs")
        }
        let job = AnalysisJob(projectID:project,scanAt:scan.at,revision:view.protection.policyRevision,
                              budgetMiB:args.budgetMiB ?? 2048,resume:args.resume)
        let id = randomID("j_"), owner = channel.analysisOwner(db)
        try db.transaction {
            try db.expire(view.now)
            guard try db.revision() == job.revision else { throw AgentError.conflict }
            try db.run("INSERT INTO jobs VALUES(?,?,?,?,?,'queued',?,?,0,NULL)",
                       [id,operation.rawValue,db.archiveID,owner,try encoded(job),String(view.now),String(view.now+120)])
        }
        try db.signal()
        return try db.job(id,now:view.now).data
    }

    static func cancel(_ id: String, db: AgentStore, channel: SessionChannel, now: Int) throws -> AgentResponse {
        let owner = channel.analysisOwner(db)
        try db.transaction {
            guard let row = try db.rows("SELECT type,ownerDigest,revision FROM jobs WHERE id=? AND archiveID=?",
                                         [id,db.archiveID]).first, kinds.contains(row[0]), row[1] == owner else {
                throw AgentError("not_owner",dm("Nur eigene Analyseaufträge können abgebrochen werden."),4)
            }
            try db.run("""
                UPDATE jobs SET state='cancelled',revision=revision+1 WHERE id=? AND revision=?
                AND state IN ('queued','running') AND deadline>?
                """,[id,row[2],String(now)])
        }
        return try db.job(id,now:now)
    }

    /// The app resolves the project again, ignoring any client-supplied path.
    func execute(id: String, type: String, view: StorageView, hot: [HotFolder], db: AgentStore) throws {
        guard Self.kinds.contains(type), (1...8192).contains(budgetMiB),
              let scan = view.scan, scan.at == scanAt, !view.protection.unreadable,
              view.protection.policyRevision == revision, scan.deniedCount == scan.denied.count else { throw AgentError.conflict }
        let cutoff = Date().addingTimeInterval(type == "duplicates" ? 30:15)
        let allowed = try db.analysisRoots(projectID,scan:scan)
        guard !allowed.isEmpty else { throw AgentError.conflict }
        let blocked = scan.denied.map(\.path) + view.archive.blocked().map(\.path)
        func safe(_ path: String, _ kind: String) -> Bool {
            guard let root = ProjectRoot(path), allowed.contains(root.path),
                  validAgentPath(path), !privateAgentPath(path), !overlaps(path,Archive.physical(view.archive.folder)),
                  !blocked.contains(where:{ overlaps($0,path) }),
                  view.protection.decision(path,kind:kind,eligible:true).verdict == "candidate",
                  Archive.testLocation == nil || Archive.permitsTestConfirmation(paths:[path]) else { return false }
            return true
        }
        func stopped() -> Bool {
            (try? db.scalar("""
                SELECT 1 FROM jobs WHERE id=? AND archiveID=? AND state='running' AND deadline>?
                AND (SELECT policyRevision FROM meta)=?
                """,[id,db.archiveID,String(epoch()),String(revision)])) != "1"
        }
        func progress(_ examined: Int, _ excluded: Int, _ bytes: Int64) {
            let item: JSONObject = ["examined":examined,"excluded":excluded,"readBytes":bytes]
            if let data = try? jsonBytes(item) {
                _ = try? db.run("UPDATE jobs SET result=? WHERE id=? AND state='running' AND revision=1",
                                 [String(decoding:data,as:UTF8.self),id])
            }
        }
        var result: JSONObject
        var index: String?
        var packages = [DuplicateIndex.Package]()
        if type == "investigate" {
            let changed = hot.filter { folder in ProjectRoot(folder.path).map { allowed.contains($0.path) } ?? false }
            let roots = probeRoots(hot:changed,scan:scan,limit:10)
            var items = [JSONObject]()
            for path in roots {
                guard !stopped(), Date() < cutoff else { break }
                guard safe(path,"probe") else { continue }
                let duration = cutoff.timeIntervalSinceNow
                guard duration > 0, let value = RunMeasurement.measure([path],budget:duration,cancelled:stopped)[path] else { break }
                let baseline = scan.entries.first { $0.path == path }?.bytes
                let delta = baseline.flatMap { old in value.bytes.map { $0-old } }
                items.append(["path":path,"state":value.state,"allocated":nullable(value.bytes),"change":nullable(delta),
                              "quality":value.bytes == nil ? "unknown":"measured"])
                progress(items.count,0,0)
            }
            let complete = items.filter { $0["allocated"] is Int64 }.count
            let reason = Date() >= cutoff ? "time_limit" : roots.isEmpty ? "no_changed_roots" :
                complete < roots.count ? "partial_coverage":nil
            result = ["at":epoch(),"scanAt":scanAt,"source":"current_probe_only","items":items,
                      "roots":roots.count,"complete":complete,"excluded":roots.count-complete,"reason":nullable(reason)]
        } else {
            var roots = [DuplicateIndex.Root]()
            let rows = try db.rows("""
                SELECT a.canonicalPath,a.kind,a.generation,s.runID,s.evidenceKind,t.registeredAt,s.recordedAt FROM artifacts a
                JOIN artifact_sources s ON s.artifactID=a.id JOIN runs r ON r.id=s.runID JOIN sessions t ON t.id=s.sessionID
                WHERE r.projectID=? AND r.outcome='succeeded' AND a.replacedAt IS NULL AND a.reviewState='released'
                  AND a.kind IN ('test-export','test-log','import-cache','package-cache','review-evidence')
                  AND a.kind=s.kind AND s.evidenceKind IN ('declared','verified')
                  AND NOT EXISTS (SELECT 1 FROM artifact_sources other WHERE other.artifactID=a.id AND other.runID!=s.runID)
                ORDER BY length(a.canonicalPath) DESC,a.canonicalPath,s.evidenceKind DESC
                """,[projectID])
            for row in rows where safe(row[0],row[1]) && !roots.contains(where:{ overlaps(row[0],$0.path) }) {
                roots.append(.init(path:row[0],kind:row[1],generation:row[2],runID:row[3],started:Double(row[5]),registered:Int(row[6])))
            }
            var candidates = [String:String]()
            for c in view.candidates() where safe(c.path,c.kind) {
                candidates[c.path] = c.id
                if ["godot-builds","godot-game/.godot/imported","build","review-run","legacy-test"].contains(c.kind),
                   !roots.contains(where:{ overlaps(c.path,$0.path) }) { roots.append(.init(path:c.path,kind:c.kind)) }
            }
            let worker = DuplicateIndex(db:db,project:projectID,budget:Int64(budgetMiB)*mib,deadline:cutoff,
                                        cancelled:stopped,progress:progress)
            let report = try worker.build(roots:roots,scanAt:scanAt,now:view.now,resume:resume,candidates:candidates)
            packages = worker.packages
            index = try encoded(report)
            guard (index?.utf8.count ?? 0) <= 4*1024*1024 else { throw AgentError("index_limit",dm("Zu viele Treffer."),4) }
            result = report.summary
            result["next"] = "duplicates"
            if roots.isEmpty { result["reason"] = "no_eligible_outputs" }
        }
        let data = String(decoding:try jsonBytes(result),as:UTF8.self)
        let current = Protection.read(from:view.archive.folder)
        guard !current.unreadable, current.paths == view.protection.paths,
              view.archive.scans().last == scanAt, !stopped() else { throw AgentError.conflict }
        try db.transaction {
            guard try db.revision() == revision,
                  try db.run("UPDATE jobs SET state='completed',result=?,revision=revision+1 WHERE id=? AND state='running' AND revision=1",
                             [data,id]) == 1 else { throw AgentError.conflict }
            if let index {
                try db.run("INSERT OR REPLACE INTO duplicate_reports VALUES(?,?,?)",[projectID,String(view.now),index])
                for package in packages {
                    try db.run("INSERT OR IGNORE INTO packages VALUES(?,?,?,?,?,?,?)",
                               [projectID,package.runID,package.path,package.generation,package.hash,String(package.bytes),String(view.now)])
                }
            }
        }
    }
}

extension AgentStore {
    func analysisProject(_ name: String, scan: Scan?) throws -> String? {
        if let id = try projectID(name) { return id }
        return scan?.entries.contains { ProjectRoot($0.path)?.name == name } == true ? "inventory_" + digest([archiveID,name]) : nil
    }

    func analysisRoots(_ id: String, scan: Scan) throws -> Set<String> {
        if id.hasPrefix("inventory_") {
            let roots = Set(scan.entries.compactMap { entry -> String? in
                guard let root = ProjectRoot(entry.path), "inventory_"+digest([archiveID,root.name]) == id else { return nil }
                return root.path
            })
            guard roots.count <= 1 else { throw AgentError("ambiguous",dm("Zuerst Projekt über eine Session zuordnen."),4) }
            return roots
        }
        let rows = try self.rows(AgentStore.sessionQuery+" WHERE s.projectID=? ORDER BY s.startedAt DESC",[id])
        let sessions = try rows.map(SessionRecord.init)
        return Set(sessions.filter { $0.sameRoot() }.map(\.root))
    }

    func duplicateReport(_ project: String, now: Int) throws -> DuplicateIndex.Report? {
        guard let data = try scalar("SELECT report FROM duplicate_reports WHERE projectID=? AND indexedAt>=?",
                                    [project,String(now-90*86400)]) else { return nil }
        return try decoded(DuplicateIndex.Report.self,data)
    }
}
