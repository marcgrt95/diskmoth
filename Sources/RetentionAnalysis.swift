import Foundation

struct OutcomeScope: Codable {
    let projectID, project, worktreeID: String

    static func resolve(_ path: String, db: AgentStore) -> Self? {
        guard let root = ProjectRoot(path) else {
            return Self(projectID:"local",project:"local",worktreeID:"local")
        }
        guard let stamp = DirectoryStamp.read(root.path) else { return nil }
        let identity = [db.archiveID,String(stamp.device),String(stamp.inode)]
        let match = try? db.rows("""
            SELECT DISTINCT s.projectID,s.worktreeID FROM sessions s JOIN session_roots t ON t.sessionID=s.id
            WHERE t.canonicalPath=? AND t.device=? AND t.inode=?
            """,[root.path,identity[1],identity[2]])
        guard let match, match.count <= 1 else { return nil }
        let local = "root_" + digest(identity)
        return Self(projectID:match.first?[0] ?? local,project:root.name,worktreeID:match.first?[1] ?? local)
    }
}

struct RetentionAnalysis {
    static let windows = [(3600,1800),(86400,21600),(604800,86400)]
    struct Sample {
        let projectID, kind, path, state: String
        let removed, horizon: Int
        let observed: Int?
        let baseline, replacement: Int64?
        let rebuild: Int64?
        var firstReturn: Int?
        var valid: Bool { state == "absent" || state == "returned" }
        var retained: Int64? {
            guard valid, let baseline, baseline >= 0, let replacement, replacement >= 0 else { return nil }
            return max(0,baseline-replacement)
        }
        var fraction: Double? {
            guard let baseline, baseline > 0, let retained else { return nil }
            return Double(retained)/Double(baseline)
        }
    }

    struct Stats {
        let samples: [Sample]
        private var usable: [Sample] { samples.filter(\.valid) }
        private var fractions: [Double] { samples.compactMap(\.fraction).sorted() }
        var median: Double? {
            let f = fractions
            return f.isEmpty ? nil : (f[(f.count-1)/2] + f[f.count/2]) / 2
        }
        var qualified: Bool {
            let good = samples.filter { $0.fraction != nil }
            return good.count >= 5 && good.count*10 >= samples.count*7 && Set(good.map { $0.removed/86400 }).count >= 3
        }
        var cost: Int64? { medianBytes(usable.compactMap(\.rebuild)) }
        func report(_ horizon: Int) -> JSONObject {
            let ok = usable, returned = ok.filter { $0.state == "returned" }
            let times = returned.compactMap { s in (s.firstReturn ?? s.observed).map { Int64($0 - s.removed) } }
            return ["horizon":horizon,"n":ok.count,"due":samples.count,"unknown":samples.count-ok.count,
                    "coverage":nullable(samples.isEmpty ? nil : Double(ok.count)/Double(samples.count)),
                    "returnRate":nullable(ok.isEmpty ? nil : Double(returned.count)/Double(ok.count)),
                    "medianTimeToReturn":nullable(medianBytes(times)),"medianRetainedFraction":nullable(median),
                    "retainedEstimate":nullable(medianBytes(samples.compactMap(\.retained))),
                    "privateSamples":fractions.count,"rebuildSeconds":nullable(cost),"downloadBytes":NSNull(),
                    "ranked":horizon == 604800 && qualified,"late":samples.filter { $0.state == "late" }.count]
        }
    }

    static func read(_ db: AgentStore, now: Int, project: String? = nil, kind: String? = nil,
                     horizon: Int? = nil) throws -> [Sample] {
        let rows = try db.rows("""
            WITH horizons(h) AS (VALUES(3600),(86400),(604800))
            SELECT o.projectID,o.kind,o.path,o.removedAt,h,o.baselinePrivate,m.observedAt,m.state,
                   m.replacementPrivate,m.quality,m.replacementBytes,m.rebuildSeconds,
                   (SELECT min(e.observedAt) FROM observations e WHERE e.actionID=o.actionID AND e.candidateID=o.candidateID
                    AND e.state='returned' AND e.quality='measured' AND e.observedAt>=o.removedAt AND e.observedAt<=m.observedAt
                    AND e.replacementBytes>=0 AND (e.replacementPrivate IS NULL OR e.replacementPrivate BETWEEN 0 AND e.replacementBytes))
            FROM outcomes o CROSS JOIN horizons
            LEFT JOIN observations m ON m.actionID=o.actionID AND m.candidateID=o.candidateID AND m.horizon=h
            WHERE o.removedAt>=? AND o.removedAt+h<=CAST(? AS INTEGER) AND (? IS NULL OR o.projectID=?)
              AND (? IS NULL OR o.kind=?) AND (? IS NULL OR h=CAST(? AS INTEGER))
            ORDER BY o.removedAt,o.actionID,o.candidateID,h
            """,[String(now-90*86400),String(now),project,project,kind,kind,horizon.map(String.init),horizon.map(String.init)])
        return try rows.map { r in
            guard let t = Int(r[3]), let h = Int(r[4]), let window = windows.first(where: { $0.0 == h }) else { throw AgentError.store }
            let at = Int(r[6]), size = Int64(r[10]), own = Int64(r[8])
            var state = "unknown"
            if let at, at <= now, at >= t+h {
                if at > t+h+window.1 { state = "late" }
                else if r[9] == "measured", let size, size >= 0 {
                    if r[7] == "absent" && size == 0 && own == 0 { state = "absent" }
                    if r[7] == "returned" && (own == nil || (0...size).contains(own!)) { state = "returned" }
                }
            }
            return Sample(projectID:r[0],kind:r[1],path:r[2],state:state,removed:t,horizon:h,observed:at,
                          baseline:Int64(r[5]),replacement:own,rebuild:Int64(r[11]),firstReturn:Int(r[12]))
        }
    }

    struct Rank {
        let fraction: Double?
        let seconds: Int64?
        var feedback: DecisionHistory.Feedback?
        func estimate(_ bytes: Int64) -> Int64? {
            guard let fraction else { return nil }
            let value = Double(bytes)*fraction
            return value >= Double(Int64.max) ? bytes : Int64(value.rounded(.down))
        }
    }

    static func ranks(_ folder: URL, advice: Advice, now: Int) -> [String:Rank] {
        guard let db = try? AgentStore(folder), let samples = try? read(db,now:now,horizon:604800), let history = try? DecisionHistory(db,now:now) else { return [:] }
        let groups = Dictionary(grouping:samples) { $0.projectID + "|" + $0.kind }.compactMapValues { group -> Rank? in
            let stats = Stats(samples:group)
            guard stats.qualified, let median = stats.median else { return nil }
            return Rank(fraction:median,seconds:stats.cost)
        }
        guard !groups.isEmpty || (!history.partial && !history.events.isEmpty) else { return [:] }
        var result = [String:Rank](), scopes = [String:OutcomeScope]()
        for m in advice.measures where m.action == "delete" {
            for member in m.members {
                let key = ProjectRoot(member.path)?.path ?? "local"
                if scopes[key] == nil { scopes[key] = OutcomeScope.resolve(member.path,db:db) }
                guard let scope = scopes[key] else { continue }
                let identity = DecisionHistory.Key(projectID:scope.projectID,worktreeID:scope.worktreeID,
                                                   kind:m.kind,path:member.path)
                var rank = groups[scope.projectID + "|" + m.kind]
                if !history.partial, let events = history.events[identity] {
                    rank = Rank(fraction:rank?.fraction,seconds:rank?.seconds,feedback:events.score)
                }
                result[member.path] = rank
            }
        }
        return result
    }
}

extension AgentStore {
    /// Called in the same transaction as the first successful journal entry.
    func recordRemoval(_ item: PreparedPlan.Item, action: String, at: Int) throws {
        let scope = item.scope
        try run("INSERT OR IGNORE INTO outcomes VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",[
            action,item.candidateID,item.manifestDigest,scope?.projectID ?? "unknown_"+item.candidateID,item.kind,
            String(at),item.estimatedPrivateBytes.map(String.init),String(item.allocated),digest([archiveID,item.path]),
            scope?.project,item.path,scope?.worktreeID])
    }

    /// The regular monitor tick and publication of new evidence are the observation
    /// points. No inference of absence from a pruned scan and no timer per path.
    func observeOutcomes(_ archive: Archive, now: Int) throws {
        guard try scalar("""
            SELECT 1 FROM outcomes o WHERE removedAt<=? AND
              (SELECT count(*) FROM observations m WHERE m.actionID=o.actionID AND m.candidateID=o.candidateID)
              < CASE WHEN removedAt<=? THEN 3 WHEN removedAt<=? THEN 2 ELSE 1 END LIMIT 1
            """,[String(now-3600),String(now-604800),String(now-86400)]) != nil else { return }
        let policy = Protection.read(from:archive.folder,now:now)
        guard !policy.unreadable else { return }
        let advice = archive.rawAdvice()
        let deadline = Date().addingTimeInterval(2)
        for (h,slack) in RetentionAnalysis.windows {
            let due = try rows("""
                SELECT actionID,candidateID,path,projectID,kind,removedAt,worktreeID,generation
                FROM outcomes o WHERE removedAt<=? AND removedAt>=? AND NOT EXISTS
                  (SELECT 1 FROM observations m WHERE m.actionID=o.actionID AND m.candidateID=o.candidateID AND horizon=?)
                ORDER BY removedAt,actionID,candidateID LIMIT 100
                """,[String(now-h),String(now-90*86400),String(h)])
            for row in due {
                if Date() >= deadline { return }
                let path = row[2]
                guard let removed = Int(row[5]) else { throw AgentError.store }
                let allowed = validAgentPath(path) && isUnder(path,readablePath(scanRoot)) &&
                      !privateAgentPath(path) && !overlaps(path,archive.folder.path) &&
                      (Archive.testLocation == nil || Archive.permitsTestConfirmation(paths:[path]))
                let start = removed+h, late = now > start+slack
                var state = "unknown", observed = now, size: Int64?, own: Int64?, cost: String?
                let scope = allowed ? OutcomeScope.resolve(path,db:self) : nil
                let matching = scope?.projectID == row[3] && scope?.worktreeID == row[6]
                if matching, let advice, advice.scanAt >= start, advice.at >= start, advice.at <= now,
                   advice.at <= start+slack, advice.rulesVersion == Advice.version,
                   let item = advice.measures.filter({ $0.kind == row[4] && $0.action == "delete" })
                       .flatMap(\.members).first(where:{ $0.path == path && $0.verdict == "neu erzeugbar" }),
                   let manifest = item.manifest, manifest != row[7], item.stamp != nil {
                    observed = advice.at
                    state = "returned"; size = item.bytes; own = item.privateBytes
                    cost = try scalar("""
                        SELECT r.endedAt-r.startedAt FROM runs r JOIN run_roots t ON t.runID=r.id
                        WHERE r.projectID=? AND r.worktreeID=? AND t.path=? AND t.beforeState='absent'
                        AND t.afterState='present' AND r.startedAt>=? AND r.endedAt<=? AND r.overlap=0
                        AND r.quality='measured' AND r.outcome='succeeded' AND (SELECT count(*) FROM run_roots WHERE runID=r.id)=1
                        ORDER BY r.endedAt LIMIT 1
                        """,[row[3],row[6],path,row[5],String(observed)])
                } else if matching, policy.decision(path,kind:row[4],eligible:true).verdict == "candidate",
                          Archive.physical(URL(fileURLWithPath:path)) == path {
                    var st = stat()
                    if lstat(path,&st) != 0 && errno == ENOENT,
                       RunMeasurement.measure([path],budget:0.1)[path]?.state == "absent" {
                        state = "absent"; size = 0; own = 0
                    }
                }
                if allowed && state == "unknown" && !late { continue }
                let quality = observed > start+slack ? "late" : state == "unknown" ? "unknown":"measured"
                let inserted = try run("INSERT OR IGNORE INTO observations VALUES(?,?,?,?,?,?,?,?,?)",
                    [row[0],row[1],String(h),String(observed),size.map(String.init),own.map(String.init),state,quality,cost])
                if inserted > 0 { try run("UPDATE meta SET resultRevision=resultRevision+1") }
            }
        }
    }
}
