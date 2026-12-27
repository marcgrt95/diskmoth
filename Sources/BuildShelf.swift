import Foundation

/// A protected output does not become a deletion candidate when it ages out.
/// Only the existing policy, manifest and dialog can make that decision.
struct BuildShelf {
    static let limits = [1,2,3,5,0]   // 0 keeps all
    static func limit(_ db: AgentStore) throws -> Int {
        guard try db.scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='build_policy'") != nil else { return 2 }
        guard let value = try db.scalar("SELECT amount FROM build_policy WHERE id=1").flatMap(Int.init),
              limits.contains(value) else { throw AgentError.store }
        return value
    }

    static func setLimit(_ value: Int, expected: Int, db: AgentStore, project: String? = nil, purpose: String? = nil) throws {
        guard limits.contains(value), (project == nil) == (purpose == nil) else { throw AgentError.invalid }
        try db.transaction {
            guard try db.scalar("SELECT 1 FROM clone_plans WHERE state='active'") == nil, try db.scalar("SELECT 1 FROM plans WHERE state IN ('executing','awaitingConfirmation','checking') LIMIT 1") == nil,
                  try db.run("UPDATE meta SET policyRevision=policyRevision+1 WHERE policyRevision=?",[String(expected)]) == 1
            else { throw AgentError.conflict }
            try db.run("CREATE TABLE IF NOT EXISTS build_policy(id INTEGER PRIMARY KEY CHECK(id=1),amount INTEGER NOT NULL)")
            try db.run("INSERT OR IGNORE INTO build_policy VALUES(1,2)")
            if let project, let purpose {
                guard try db.scalar("SELECT 1 FROM artifacts a JOIN artifact_sources x ON x.artifactID=a.id JOIN sessions s ON s.id=x.sessionID WHERE s.projectID=? AND a.purpose=? AND a.kind='test-export'",[project,purpose]) != nil else { throw AgentError.conflict }
                try db.run("INSERT OR REPLACE INTO retention_policies VALUES(?,?,?,?)",[project,purpose,String(value),String(expected+1)])
            } else { try db.run("INSERT OR REPLACE INTO build_policy VALUES(1,?)",[String(value)]) }
            try db.run("UPDATE plans SET state='stale',revision=revision+1 WHERE state IN ('prepared','queued')")
        }
        try? db.signal()
    }

    static func permanent(_ values: String...) -> Bool {
        values.contains { name in
            name.lowercased().split(whereSeparator:{ !$0.isLetter && !$0.isNumber }).contains {
                ["release","distribution","production","appstore","shipping","final","original"].contains($0)
            }
        }
    }

    struct Item {
        let id, path, generation, manifest, project, task, variant, purpose, run, head, worktree: String
        let date: Int
        let verified, current, released, permanent: Bool
        var family: [String] { [project,task,variant,purpose] }
        var qualifies: Bool { current && verified && released && !permanent && variant != "unknown" }
    }
    let keep: Int
    var items = [Item]()
    var locks = [SessionLock]()
    var retained = Set<String>()

    init(_ db: AgentStore, hintsOnly: Bool = false) throws {
        keep = try Self.limit(db)
        let rows = try db.rows("""
            SELECT a.id,a.canonicalPath,a.generation,a.manifest,s.projectID,s.taskKind,r.variant,a.purpose,
                   r.id,s.gitHead,r.endedAt,s.state,a.reviewState,a.retain,
                   max(x.evidenceKind='verified'),count(DISTINCT x.sessionID),count(DISTINCT x.kind),s.worktreeID
            FROM artifacts a JOIN artifact_sources x ON x.artifactID=a.id
            JOIN sessions s ON s.id=x.sessionID JOIN runs r ON r.id=x.runID
            WHERE a.replacedAt IS NULL AND a.kind='test-export'
            GROUP BY a.id ORDER BY max(r.endedAt) DESC,a.id
            """)
        for row in rows {
            guard validAgentPath(row[1]) else { throw AgentError.store }
            let item = Item(id:row[0],path:row[1],generation:row[2],manifest:row[3],project:row[4],task:row[5],
                variant:row[6],purpose:row[7],run:row[8],head:row[9],worktree:row[17],date:Int(row[10]) ?? 0,
                verified:row[11]=="succeeded" && row[14]=="1" && row[15]=="1" && row[16]=="1" && !row[3].isEmpty,
                current:ArtifactStamp.read(row[1])?.generation == row[2],
                released:row[12]=="released" && ["temporary","until-finish","until-review"].contains(row[13]),
                permanent:Self.permanent(row[6],row[7],row[5],(row[1] as NSString).lastPathComponent))
            items.append(item)
            // Tied timestamps belong to one cohort. Only strictly later runs can displace an older build.
        }
        if hintsOnly { return }
        var cutoffs = [[String]:Int]()
        var invalid = Set<String>()
        var overrides = [[String]:Int]()
        for r in try db.rows("SELECT projectID,purpose,amount FROM retention_policies") { overrides[[r[0],r[1]]] = Int(r[2]) }
        let fallback = keep
        func amount(_ key: [String]) -> Int { overrides[[key[0],key[3]]] ?? fallback }
        if keep > 0 || !overrides.isEmpty {
            var dates = [[String]:[String:Int]]()
            let groups = Dictionary(grouping:items.filter(\.qualifies),by:\.family)
            let until = Date().addingTimeInterval(0.35)
            for item in items where item.qualifies && amount(item.family)>0 && (groups[item.family]?.count ?? 0) > amount(item.family) {
                guard Date() < until,
                      (try? TreeManifest.read(item.path,kind:"review-run",deadline:until)) == item.manifest else {
                    invalid.insert(item.id)
                    continue
                }
                dates[item.family,default:[:]][item.run] = item.date
            }
            for (key,values) in dates where values.count >= amount(key) {
                cutoffs[key] = values.values.sorted(by:>)[amount(key)-1]
            }
        }
        for item in items {
            let code: String
            if item.permanent { code = "release_build" }
            else if !item.qualifies || invalid.contains(item.id) { code = "build_unverified" }
            else if amount(item.family) == 0 || item.date >= (cutoffs[item.family] ?? 0) { code = "recent_build" }
            else { continue }
            retained.insert(item.id)
            locks.append(SessionLock(path:item.path,code:code,id:item.id))
        }
    }

    struct Reuse: Codable {
        let path, runID: String
        let at: Int
        let sameCommit: Bool?
        var next = dm("Prüfe den Commit, die Eingaben, deine lokalen Änderungen und die Programmversion, bevor du den Build erneut nutzt.")
    }

    func reuse(project: String, task: String, variant: String, head: String?, db: AgentStore, excluding: String? = nil, hintsOnly: Bool = false) throws -> [Reuse] {
        let deadline = Date().addingTimeInterval(1)
        var choices = [Reuse]()
        for item in items where item.qualifies && item.project == project && item.task == task && item.variant == variant {
            guard Date() < deadline, choices.count < 2 else { break }
            if hintsOnly {
                if head == nil || head == item.head {
                    choices.append(Reuse(path:item.path,runID:item.run,at:item.date,sameCommit:head.map { $0 == item.head }))
                }
                continue
            }
            guard head == nil || head == item.head, ProjectGraph.allowed(item.path),
                  let root = ProjectRoot(item.path),
                  let workspace = try? Workspace(root.path,archiveID:db.archiveID),
                  workspace.worktreeID == item.worktree, workspace.projectID == project, workspace.head == item.head,
                  (try db.scalar("""
                  SELECT 1 FROM session_roots sr JOIN sessions s ON s.id=sr.sessionID
                  WHERE sr.canonicalPath=? AND s.endedAt IS NULL AND s.id<>? LIMIT 1
                  """,[root.path,excluding ?? ""])) == nil,
                  (try? ArtifactInspector.manifest(item.path,deadline:deadline,kind:"test-export")) == item.manifest,
                  ArtifactStamp.read(item.path)?.generation == item.generation else { continue }
            choices.append(Reuse(path:item.path,runID:item.run,at:item.date,sameCommit:head.map { $0 == item.head }))
        }
        return choices
    }
}
