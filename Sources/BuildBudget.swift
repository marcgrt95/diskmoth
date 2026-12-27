import Foundation

/// Snapshot before the build. Data about the APFS container and about a path
/// are deliberately separate. Never reconstruct a forecast after the run.
struct BuildBudget: Codable {
    let at: Int
    let free, target, headroom, peak, combined, projected, alertBytes: Int64?
    let availableForJob: Int64?
    let unknown, parallel, samples: Int

    init(_ plan: Reserve, at: Int, threshold: Int64) {
        self.at = at
        free = plan.free
        target = plan.target
        headroom = plan.headroom
        availableForJob = plan.availableForJob
        peak = plan.planned?.peak
        combined = plan.unknown == 0 ? plan.knownDemand : nil
        projected = plan.projectedFree
        unknown = plan.unknown
        parallel = plan.parallel.count
        samples = plan.planned?.n ?? 0
        alertBytes = threshold > 0 ? threshold : nil
    }

    struct Assessment: Codable {
        let start: BuildBudget
        var observed: Int64?
        var deviation: Int64?
        var state: String
        var growth: Int64?
        var alerts: [String]
    }

    func compare(_ result: SessionSummary) -> Assessment {
        let reliable = result.quality == "measured" && result.blockers.isEmpty && !result.overlap &&
            result.outcome == "succeeded" && result.sampleCount >= 3 && result.maxGap <= 15 && result.to-result.from >= 5
        let delta = reliable ? result.observedPeak.flatMap { observed in peak.map { observed - $0 } } : nil
        var alerts = [String]()
        if let delta, delta > 0 { alerts.append("above_forecast") }
        if let threshold = alertBytes, let growth = result.comparableGrowth, growth >= threshold { alerts.append("path_growth") }
        if let floor = target, let f = free, let observed = result.observedPeak, f >= floor, f-observed < floor {
            alerts.append("reserve_crossed")
        }
        let state = result.overlap ? "parallel" : peak == nil ? "no_forecast" : delta == nil ? "incomplete" :
            (delta ?? 0) > 0 ? "above" : "within"
        return Assessment(start:self,observed:result.observedPeak,deviation:delta,state:state,
                          growth:result.comparableGrowth,alerts:alerts)
    }

    struct Warning: Codable {
        let reason: String
        let drop: Int64
        let message: String
        var deliveryID: String?
    }

    func warning(freeNow: Int64?, parallelNow: Bool) -> Warning? {
        guard let free, let freeNow, freeNow >= 0, freeNow < free else { return nil }
        let loss = free - freeNow
        if let target, free >= target, freeNow < target {
            return Warning(reason:"reserve_crossed",drop:loss,message:dm("Der freie Platz ist unter die gewünschte Reserve gefallen."))
        }
        if !parallelNow, parallel == 0, let peak, loss > peak {
            return Warning(reason:"above_forecast",drop:loss,message:dm("Im Container ist mehr Platz verloren gegangen als für den Spitzenbedarf geschätzt."))
        }
        if let alertBytes, loss >= alertBytes {
            return Warning(reason:"rapid_growth",drop:loss,message:dm("Der Platzverlust im Container seit dem Start hat die Warnschwelle erreicht."))
        }
        return nil
    }

    static func available(_ db: AgentStore) throws -> Bool {
        try db.scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='run_budgets'") != nil
    }

    static func load(_ db: AgentStore, run: String) throws -> BuildBudget? {
        guard try available(db), let raw = try db.scalar("SELECT estimate FROM run_budgets WHERE runID=?",[run]) else { return nil }
        return try decoded(Self.self,raw)
    }

    func save(_ db: AgentStore, run: String) throws {
        try db.transaction {
            try db.run("CREATE TABLE IF NOT EXISTS run_budgets(runID TEXT PRIMARY KEY REFERENCES runs(id) ON DELETE CASCADE,estimate TEXT NOT NULL)")
            try db.run("INSERT OR IGNORE INTO run_budgets VALUES(?,?)",[run,try encoded(self)])
        }
    }

    static func warnings(_ db: AgentStore, free: Int64?, run: String? = nil) throws -> [Warning] {
        guard try available(db) else { return [] }
        let rows = try db.rows("""
            SELECT b.estimate,r.overlap FROM run_budgets b JOIN runs r ON r.id=b.runID
            WHERE r.endedAt IS NULL AND (? IS NULL OR r.id=?) ORDER BY r.startedAt DESC,r.id LIMIT 32
            """,[run,run])
        var seen = Set<String>()
        var result = try rows.compactMap { row -> Warning? in
            guard let warning = try decoded(Self.self,row[0]).warning(freeNow:free,parallelNow:row[1] != "0"),
                  seen.insert(warning.reason).inserted else { return nil }
            return warning
        }
        let notices = try db.rows("""
          SELECT DISTINCT n.ruleID,n.savedEstimate,n.fingerprint,n.lastDeliveredAt,n.observedResult FROM prevention_notices n JOIN runs r ON r.projectID=n.projectID AND r.id=n.runID
          WHERE r.endedAt IS NULL AND r.startedAt<=n.observedAt AND n.expiresAt>? AND (? IS NULL OR r.id=?) LIMIT 2
          """,[String(epoch()),run,run])
        for row in notices where seen.insert(row[0]).inserted {
            result.append(Warning(reason:row[0],drop:0,message:row[0]=="verified_match" ?
                dm("Sperre den geprüften Export, bevor du ihn nutzt."):row[0]=="insufficient_space" ?
                dm("Für den Build fehlen voraussichtlich \(format(Int64(row[1]) ?? 0))."):
                dm("Zum Speicherziel fehlen voraussichtlich ")+format(Int64(row[1]) ?? 0)+".",deliveryID:digest(Array(row.dropFirst(2)))))
        }
        return result
    }
}

extension StorageService {
    /// A storage check at completion, supplemented by an inventory after the run.
    /// A matching timestamp alone never grants ownership of a directory.
    func outputCheck(_ s: SessionRecord, summary: SessionSummary, outputs: [[String]], view: StorageView,
                     db: AgentStore) throws -> JSONObject {
        let rows = try db.rows("""
            SELECT path,attributedBytes,beforeState,afterState,source FROM run_roots
            WHERE runID=? ORDER BY attributedBytes DESC,path
            """,[s.runID])
        let roots = rows.filter { $0[4] != "shared" && $0[3] == "present" && (Int64($0[1]) ?? 0) > 0 }
        let reported = Set(outputs.map { $0[1] })
        let unnamed = roots.filter { !reported.contains($0[0]) && $0[0] != s.root && ProjectGraph.allowed($0[0]) }
        var result: JSONObject = ["reported":outputs.count,"growthRoots":roots.count,
            "unreported":Array(unnamed.prefix(3)).map { ["path":$0[0],"growth":Int64($0[1]) ?? 0] as JSONObject },
            "unreportedCount":unnamed.count,"state":"awaiting_scan","grantsDeletion":false]
        if summary.outcome == "abandoned" || !s.sameRoot() { result["state"] = "unavailable"; return result }
        guard let scan = view.scan, scan.from >= summary.to, let index = view.archive.residue(for:scan) else { return result }
        let matches = index.parts.filter { part in
            part.key.location.root == s.root && part.key.path != s.root && part.trace != nil &&
                !["other","protected","managed","git"].contains(part.key.kind) &&
                part.newest >= summary.from && part.newest <= summary.to && !reported.contains(part.key.path) &&
                ProjectGraph.allowed(part.key.path)
        }
        result["state"] = scan.incomplete || scan.deniedCount > 0 || index.omittedFiles > 0 ? "partial" : "scanned"
        result["scanAt"] = scan.at
        result["concurrentCount"] = matches.count
        result["concurrent"] = matches.prefix(3).map { ["path":$0.key.path,"kind":$0.key.kind,"allocated":$0.bytes] as JSONObject }
        return result
    }
}
