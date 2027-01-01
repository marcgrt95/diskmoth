import Foundation

enum RunOverlap {
    static func distribution(_ values: [Int64], basis: String, excluded: [String:Int] = [:]) -> JSONObject {
        let v = values.prefix(30).sorted(), n = v.count
        return ["basis":basis,"n":n,"window":30,"excludedByReason":excluded,
            "p50":nullable(n >= 10 ? medianBytes(v):nil),"p90":nullable(n >= 10 ? v[(9*n+9)/10-1]:nil)]
    }
    static func same(_ lhs: String, _ rhs: String, _ a: String, _ b: String) -> Bool {
        overlaps(lhs,rhs) || (!a.isEmpty && a == b)
    }
}

// Confined to the monitor session queue. Never extrapolate missing bytes.
final class RootSchedule {
    private var retries: [String:(after:Int, delay:Int)] = [:]
    func due(_ path: String, at: Int) -> Bool {
        guard let item = retries[path] else { return true }
        return at >= item.after || at < item.after-item.delay
    }
    func record(_ values: [String:RunMeasurement.Value], at: Int) {
        retries = retries.filter { $0.value.after >= at-300 }
        for (path,value) in values {
            if value.bytes != nil { retries[path] = nil; continue }
            let delay = min(120,2*(retries[path]?.delay ?? 5))
            retries[path] = (at+delay,delay)
        }
    }
}

extension AgentStore {
    /// Checkpoint immediately at boundaries. A sample taken under a different peer set
    /// starts a new interval and cannot close the old one retroactively.
    func checkpoint(at: Int, values: [String:RunMeasurement.Value], closing: String? = nil, periodic: Bool = false) throws {
        let active = try rows("""
          SELECT r.id,t.rootID,t.path,t.identity,s.heartbeatAt,s.state FROM runs r
          JOIN run_roots t ON t.runID=r.id JOIN sessions s ON s.id=r.sessionID WHERE r.endedAt IS NULL
          """)
        let boot = SessionIdentity.bootTime().map(String.init) ?? ""
        // Periodic reads touch only sampled roots. Keep *all* potential
        // peers including stale sessions for attribution and every boundary.
        let paths = Dictionary(uniqueKeysWithValues:Set(active.map { $0[2] }).map { ($0,folded($0)) })
        let groups = Dictionary(grouping:active) { $0[2] }
        var nearby = [String:[[String]]]()
        let byIdentity = Dictionary(grouping:active.filter { !$0[3].isEmpty }) { $0[3] }
        for a in active {
            if periodic && (values[a[2]] == nil || a[5] != "active" || !(0..<300).contains(at-(Int(a[4]) ?? 0))) { continue }
            let path = paths[a[2]]!
            if nearby[path] == nil {
                nearby[path] = groups.flatMap { key, rows in
                    let other = paths[key]!
                    return isUnder(path,other) || isUnder(other,path) ? rows : []
                }
            }
            var peers = nearby[path]!.filter { $0[0] != a[0] }
            for other in byIdentity[a[3]] ?? [] where other[0] != a[0] {
                let name = paths[other[2]]!
                if !isUnder(path,name) && !isUnder(name,path) { peers.append(other) }
            }
            let uncertain = ([a]+peers).contains { $0[5] != "active" || !(0..<300).contains(at-(Int($0[4]) ?? 0)) }
            let sharing = uncertain || boot.isEmpty || (a[3].isEmpty && values[a[2]]?.state != "absent") ? "uncertain":peers.isEmpty ? "exclusive":"shared"
            let previous = try rows("""
              SELECT fromSeq,sharing,peerCount,updatedAt,bootID,identity FROM run_windows
              WHERE runID=? AND rootID=? AND toSeq IS NULL ORDER BY fromSeq DESC LIMIT 1
              """,[a[0],a[1]]).first
            let sample = values[a[2]], bytes = sample?.bytes.map(String.init)
            let stamp = String(at), count = String(peers.count)
            let seq = (Int(previous?[0] ?? "") ?? 0)+1
            if let p = previous {
                let gap = at-(Int(p[3]) ?? at)
                let changed = p[1] != sharing || p[2] != count || p[4] != boot || gap < 0 ||
                    (sample?.identity != nil && !p[5].isEmpty && sample?.identity != p[5])
                if changed {
                    try run("""
                      UPDATE run_windows SET toAt=?,toSeq=?,endBytes=?,coverage=?,reason=?,revision=revision+1
                      WHERE runID=? AND rootID=? AND fromSeq=?
                      """,[stamp,String(seq),bytes,bytes == nil ? "partial":"boundary",
                           p[4] != boot ? "boot_changed":"boundary",a[0],a[1],p[0]])
                } else {
                    if sample == nil && closing != a[0] { continue }
                    let reason = gap > 15 ? "sample_gap":bytes == nil ? "root_partial":nil
                    try run("""
                      UPDATE run_windows SET toAt=?,toSeq=?,endBytes=?,sampleCount=sampleCount+?,
                      minimumBytes=CASE WHEN minimumBytes IS NULL OR ?<minimumBytes THEN ? ELSE minimumBytes END,
                      maximumBytes=CASE WHEN maximumBytes IS NULL OR ?>maximumBytes THEN ? ELSE maximumBytes END,
                      maxGap=max(maxGap,CAST(? AS INTEGER)),reason=coalesce(reason,?),updatedAt=?,revision=revision+1
                      WHERE runID=? AND rootID=? AND fromSeq=?
                      """,[closing == a[0] ? stamp:nil,closing == a[0] ? String(seq):nil,bytes,bytes == nil ? "0":"1",
                           bytes,bytes,bytes,bytes,String(gap),reason,stamp,a[0],a[1],p[0]])
                    continue
                }
            }
            if closing == a[0] { continue }
            try run("""
              INSERT INTO run_windows(runID,rootID,fromSeq,fromAt,sharing,peerCount,sampleCount,maxGap,
                startBytes,minimumBytes,maximumBytes,endBytes,coverage,reason,bootID,identity,updatedAt)
              VALUES(?,?,?,?,?,?,?,0,?,?,?,?,?,?,?,?,?)
              """,[a[0],a[1],String(seq),stamp,sharing,count,bytes == nil ? "0":"1",bytes,bytes,bytes,bytes,
                   bytes == nil ? "partial":"measured",bytes == nil ? "missing_boundary":nil,boot,sample?.identity,stamp])
        }
    }

    func sampleWindows(at: Int, service: StorageService? = nil, schedule: RootSchedule? = nil, watcher: Watcher? = nil) throws {
        let work = try rows("""
          SELECT t.path,min(coalesce(w.updatedAt,0)) AS last FROM run_roots t JOIN runs r ON r.id=t.runID
          LEFT JOIN run_windows w ON w.runID=t.runID AND w.rootID=t.rootID AND w.toSeq IS NULL
          JOIN sessions s ON s.id=r.sessionID
          WHERE r.endedAt IS NULL AND s.state='active' AND s.heartbeatAt>? AND s.heartbeatAt<=?
          GROUP BY t.path ORDER BY last,t.path LIMIT 512
          """,[String(at-300),String(at)])
        let due = work.filter { schedule?.due($0[0],at:at) ?? true }
        let paths = watcher?.periodicRoots(due,at:at) ?? due.prefix(8).map { $0[0] }
        guard !paths.isEmpty else { return }
        let values = (Archive.testLocation == nil ? nil:service?.testMeasurement?(paths)) ??
            RunMeasurement.measure(paths,budget:1.5)
        try transaction { try checkpoint(at:at,values:values,periodic:true) }
        schedule?.record(values,at:at)
    }

    func saveQuality(_ balance: SessionSummary) throws {
        let id = balance.runID, reasons = balance.blockers
        let capacity = reasons.allSatisfy { $0 == "overlap" || $0.hasPrefix("root_") } && balance.observedPeak != nil
        let valid = !reasons.contains { $0.hasPrefix("root_") || $0 == "last_contact_only" }
        guard let phase = try rows("SELECT projectID,taskKind,variant FROM runs WHERE id=?",[id]).first else { throw AgentError.store }
        let parameters = try rows("""
          SELECT DISTINCT task,variant,coalesce(platform,''),coalesce(configuration,''),coalesce(toolVersion,'')
          FROM run_steps WHERE runID=? AND task NOT IN ('read','unknown','coding') ORDER BY 1,2,3,4,5
          """,[id])
        let key = phase[2] == "unknown" ? nil:digest(phase + parameters.flatMap { $0 })
        let windows = try rows("""
          SELECT startBytes,maximumBytes,sharing,reason,sampleCount FROM run_windows WHERE runID=?
          """,[id])
        let exclusive = windows.filter { $0[2] == "exclusive" }
        let trusted = valid && !exclusive.isEmpty && exclusive.allSatisfy {
            $0[2] == "exclusive" && $0[3].isEmpty && (Int($0[4]) ?? 0) >= 3
        }
        // Separate maxima of different roots need not coincide.
        let local = trusted && exclusive.count == 1 ? Int64(exclusive[0][1]).flatMap { peak in Int64(exclusive[0][0]).map { peak-$0 } }:nil
        let others = try rows("SELECT startedAt,coalesce(endedAt,?) FROM runs WHERE id<>? AND startedAt<? AND coalesce(endedAt,CAST(? AS INTEGER))>CAST(? AS INTEGER)",
                              [String(balance.to),id,String(balance.to),String(balance.to),String(balance.from)])
        var last = balance.from, together = 0
        for row in others.sorted(by:{ (Int($0[0]) ?? 0) < (Int($1[0]) ?? 0) }) {
            let start = max(last,Int(row[0]) ?? last), end = min(balance.to, Int(row[1]) ?? start)
            together += max(0,end-start)
            last = max(end,last)
        }
        let uncertain = !valid || windows.contains { $0[2] == "uncertain" }
        let duration = max(0,balance.to-balance.from)
        try run("""
          INSERT OR REPLACE INTO run_quality(runID,rootQuality,containerQuality,attributionQuality,phaseKey,
            isolatedSeconds,sharedSeconds,uncertainSeconds,blockers,updatedAt,localPeak) VALUES(?,?,?,?,?,?,?,?,?,?,?)
          """,[id,valid ? "measured":"partial",capacity ? "measured":"partial",
               uncertain ? "uncertain":balance.sharedBytes == nil ? "exclusive":"shared",
               key,String(uncertain ? 0:duration-together),
               String(uncertain ? 0:together),String(uncertain ? duration:0),try encoded(reasons),String(balance.to),local.map(String.init)])
        let group = try groupRuns(id)
        if group.count > 1, group.allSatisfy({ $0[9] == "measured" && $0[10] == "succeeded" && !$0[11].isEmpty }),
           let initial = Int64(group[0][3]), let low = group.compactMap({ Int64($0[4]) }).min() {
            let members = Set(group.map { $0[0] })
            // A–B–C chains are not interchangeable with three simultaneous runs.
            for row in group {
                let peers = try groupRuns(row[0])
                guard Set(peers.map { $0[0] }) == members else { return }
            }
            let key = digest(group.map { $0[11] }.sorted())
            let instance = digest(members.sorted())
            for row in group {
                try run("UPDATE run_quality SET cohortKey=?,cohortPeak=?,cohortID=? WHERE runID=?",
                        [key,String(initial-low),instance,row[0]])
            }
        }
    }

    private func groupRuns(_ id: String) throws -> [[String]] {
        try rows("""
          SELECT r.id,r.startedAt,r.endedAt,r.freeStart,r.freeMinimum,r.netAllocated,r.sharedBytes,
            q.rootQuality,q.attributionQuality,q.containerQuality,r.outcome,q.phaseKey,s.heartbeatAt
          FROM runs base JOIN runs r ON (base.id=r.id OR
            (r.startedAt<coalesce(base.endedAt,base.sampledAt) AND coalesce(r.endedAt,r.sampledAt)>base.startedAt))
          JOIN sessions s ON s.id=r.sessionID LEFT JOIN run_quality q ON q.runID=r.id
          WHERE base.id=? ORDER BY r.startedAt,r.id
          """,[id])
    }

    func overlapReport(_ id: String) throws -> JSONObject {
        let group = try groupRuns(id)
        guard let me = group.first(where:{ $0[0] == id }) else { throw AgentError.invalid }
        let roots = try rows("""
          SELECT t.runID,t.path,t.before,t.after,t.source,t.identity,t.attributedBytes,r.startedAt,r.endedAt
          FROM run_roots t JOIN runs r ON r.id=t.runID JOIN runs base ON base.id=?
          WHERE r.id=base.id OR (r.startedAt<coalesce(base.endedAt,base.sampledAt)
           AND coalesce(r.endedAt,r.sampledAt)>base.startedAt) ORDER BY length(t.path),r.startedAt,r.id
          """,[id])
        var shared = [[String]](), local = [Int64](), peers = [Int64]()
        for r in roots {
            if r[4] == "shared" || roots.contains(where:{ $0[0] != r[0] && RunOverlap.same(r[1],$0[1],r[5],$0[5]) }) {
                if !shared.contains(where:{ RunOverlap.same(r[1],$0[1],r[5],$0[5]) }) { shared.append(r) }
            } else if let delta = Int64(r[6]) {
                if r[0] == id { local.append(delta) } else { peers.append(delta) }
            }
        }
        let pooled = shared.compactMap { r -> Int64? in
            let members = roots.filter { RunOverlap.same(r[1],$0[1],r[5],$0[5]) }
            // Only use actually measured endpoints of the common interval, never
            // the entire lifetime of whichever task happened to finish first.
            guard members.count >= 2, members.allSatisfy({ $0[1] == r[1] || !r[5].isEmpty && $0[5] == r[5] }),
                  let opening = members.max(by:{ (Int($0[7]) ?? 0)<(Int($1[7]) ?? 0) }),
                  let closing = members.min(by:{ (Int($0[8]) ?? 0)<(Int($1[8]) ?? 0) }),
                  let a = Int(opening[7]),let b = Int(closing[8]),a < b,
                  let before = Int64(opening[2]),let after = Int64(closing[3]) else { return nil }
            return after-before
        }
        let peak = Int64(group[0][3]).flatMap { initial in group.compactMap { Int64($0[4]) }.min().map { max(0,initial-$0) } }
        let complete = group.allSatisfy { !$0[2].isEmpty && $0[9] == "measured" && Int64($0[4]) != nil }
        let span = group.compactMap { Int($0[2]) }.max()
        let rootOK = roots.contains { $0[0] == id } && roots.filter { $0[0] == id }.allSatisfy { !$0[2].isEmpty && !$0[3].isEmpty }
        let quality = me[7].isEmpty ? (rootOK ? "measured":"partial"):me[7]
        return ["windowFrom":nullable(Int(group[0][1])),"windowTo":nullable(span),"rootQuality":quality,
                "attributionQuality":me[8].isEmpty ? "unknown":me[8],"containerQuality":complete ? "measured":"partial",
                "localDeltaBytes":nullable(local.isEmpty || quality != "measured" ? nil:checkedSum(local)),
                "peerDeltaBytes":nullable(peers.isEmpty ? nil:checkedSum(peers)),
                "sharedBytes":nullable(pooled.count == shared.count ? checkedSum(pooled):nil),
                "containerPeakBytes":nullable(complete ? peak:nil),"peers":group.count-1]
    }

    func lanes(_ id: String) throws -> [JSONObject] {
        let group = try groupRuns(id)
        var lanes = [JSONObject]()
        for row in group.prefix(12) {
            guard let from = Int(row[1]),let to = Int(row[2]),let label = try scalar(
                "SELECT s.project||' · '||s.client FROM sessions s JOIN runs r ON r.sessionID=s.id WHERE r.id=?",[row[0]]) else { continue }
            let exclusive = try scalar("SELECT sum(attributedBytes) FROM run_roots WHERE runID=? AND source<>'shared'",[row[0]])
            lanes.append(["label":label,"from":from,"to":to,"bytes":nullable(exclusive.flatMap(Int64.init))])
        }
        let shared = try overlapReport(id)
        if let n = shared["sharedBytes"] as? Int64, n != 0, let from = group.compactMap({ Int($0[1]) }).max(),
           let to = group.compactMap({ Int($0[2]) }).min(), from < to {
            lanes.append(["label":dm("Gemeinsame Pfade"),"from":from,"to":to,"bytes":n])
        }
        return lanes
    }

    func combinedPeak(_ demands: [Reserve.Demand], now: Int) throws -> Int64? {
        try combinedDistribution(demands,now:now)?.peak
    }

    func combinedDistribution(_ demands: [Reserve.Demand], now: Int) throws -> (peak:Int64,count:Int)? {
        guard demands.count >= 2, demands.allSatisfy({ !$0.uncertain && $0.variant != "unknown" }) else { return nil }
        var phases = [String]()
        for demand in demands {
            guard let phase = try scalar("""
              SELECT q.phaseKey FROM run_quality q JOIN runs r ON r.id=q.runID
              WHERE r.projectID=? AND r.taskKind=? AND r.variant=? AND q.phaseKey IS NOT NULL AND r.endedAt<=?
              ORDER BY r.endedAt DESC LIMIT 1
              """,[demand.projectID,demand.task,demand.variant,String(now)]) else { return nil }
            phases.append(phase)
        }
        let cohort = try rows("""
          SELECT max(cohortPeak) FROM run_quality WHERE cohortKey=? AND cohortID IS NOT NULL AND updatedAt BETWEEN ? AND ?
          GROUP BY cohortID ORDER BY max(updatedAt) DESC LIMIT 30
          """,[digest(phases.sorted()),String(now-90*86400),String(now)]).compactMap { Int64($0[0]) }
        return (RunOverlap.distribution(cohort,basis:"cohort")["p90"] as? Int64).map { ($0,cohort.count) }
    }

    func models(project: String, task: String, variant: String, now: Int) throws -> JSONObject {
        let builds = try BuildRun.read(self,project:project,now:now)
        let forecast = BuildForecast(builds,task:task,variant:variant)
        let matched = try rows("""
          SELECT q.localPeak,q.cohortPeak,q.cohortKey,q.attributionQuality,r.startedAt,r.endedAt,q.phaseKey,q.cohortID FROM runs r
          JOIN run_quality q ON r.id=q.runID WHERE r.projectID=? AND r.taskKind=? AND r.variant=?
          AND r.outcome='succeeded' AND r.startedAt>=? AND r.endedAt<=? AND q.phaseKey IS NOT NULL
          ORDER BY r.startedAt DESC LIMIT 30
          """,[project,task,variant,String(now-90*86400),String(now)])
        let phase = matched.first?[6]
        let applicable = matched.filter { $0[6] == phase }
        let latest = applicable.first(where:{ !$0[2].isEmpty })?[2]
        let local = applicable.compactMap { Int64($0[0]) }
        var seen = Set<String>()
        let cohort = applicable.filter { $0[2] == latest && !$0[7].isEmpty && seen.insert($0[7]).inserted }.compactMap { Int64($0[1]) }
        return ["isolatedPeak":RunOverlap.distribution(forecast.comparable.map(\.peak),basis:"container",excluded:forecast.excluded),
                "localPeak":RunOverlap.distribution(local,basis:"exclusive_roots",excluded:["unverified":matched.count-local.count]),
                "cohortPeak":RunOverlap.distribution(cohort,basis:"same_cohort",excluded:["other_cohort":matched.count-cohort.count])]
    }
}
