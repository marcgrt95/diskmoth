import Foundation

/// The immutable run balance never contains a current deletion recommendation.
struct SessionSummary: Codable {
    let runID, sessionID, outcome: String
    let from, to: Int
    let comparableGrowth, observedPeak, sharedBytes: Int64?
    let blockers: [String]
    let overlap: Bool
    let quality: String
    let lastContact: Int
    let sampleCount, maxGap: Int
}

extension AgentStore {
    // Reuse the source ledger. Keep observed caches separate from explicit owner statements.
    // These are inspection hints only, never deletion capabilities or mutable run results.
    func projectHandoffs(through at: Int, session: String? = nil) throws -> [[String]] {
        var parameters = [String(at)]
        if let session { parameters.append(session) }
        return try rows("""
            SELECT DISTINCT a.canonicalPath,a.generation,src.purpose,a.id,a.kind FROM artifacts a
            JOIN artifact_sources src ON src.artifactID=a.id
            JOIN sessions s ON s.id=src.sessionID
            WHERE a.replacedAt IS NULL AND a.reviewState='released'
              AND a.retain='until-finish' AND a.kind IN ('test-export','package-cache','import-cache')
              AND (src.purpose='reproducible-v1' OR
                   (src.purpose='coding' AND a.kind IN ('package-cache','import-cache')))
              AND src.evidenceKind='declared' AND src.retain=a.retain AND src.kind=a.kind
              AND s.state='succeeded' AND s.endedAt<=?
              AND NOT EXISTS (SELECT 1 FROM artifact_sources other
                              WHERE other.artifactID=a.id AND other.sessionID<>s.id)
              \(session == nil ? "" : "AND s.id=?")
            ORDER BY s.endedAt DESC, a.id LIMIT 200
            """,parameters)
    }
}

extension StorageService {
    func finishSession(_ session: SessionRecord, db: AgentStore, outcome: String, observedOrphan: Bool = false) throws -> AgentResponse {
        // Resolve Git outside the write transaction. Inside it, compare the
        // directory identities, Git indirection, peer locks and session revision.
        let marker = session.root + "/.git"
        let markerVersion = observedOrphan ? ArtifactStamp.read(marker)?.generation : nil
        let observed = observedOrphan ? try Workspace(session.root,archiveID:db.archiveID) : nil
        func valid(_ s: SessionRecord) throws -> Bool {
            guard let observed else { return s.sameRoot() }
            guard outcome == "abandoned", let markerVersion,
                  ArtifactStamp.read(marker)?.generation == markerVersion,
                  try SessionIdentity.peersQuiet(s,db:db,now:clock()) else { return false }
            return try SessionIdentity.matches(s,workspace:observed,db:db)
        }
        guard ["succeeded","failed","cancelled","abandoned"].contains(outcome) else { throw AgentError.invalid }
        if session.ended == nil {
            guard try valid(session) else {
                throw AgentError("root_changed",dm("Der Arbeitsordner wurde ersetzt oder verschoben. Schutz bleibt aktiv."),4)
            }
            let paths = try db.rows("SELECT path FROM run_roots WHERE runID=? ORDER BY path",[session.runID]).map { $0[0] }
            var finishedHead: String?
            if outcome == "succeeded",
               let before = Workspace.git(session.root,["rev-parse","--verify","HEAD"]),
               Workspace.git(session.root,["status","--porcelain","--untracked-files=normal"]) == "",
               Workspace.git(session.root,["rev-parse","--verify","HEAD"]) == before {
                finishedHead = before
            }
            let free = outcome == "abandoned" ? nil : capacityReading()
            let end = clock()
            let measured = outcome == "abandoned" ? [:] :
                measureRun(paths)
            guard !cancelled() else { throw AgentError.timeout }
            try db.transaction {
                let current = try db.session(session.id)
                if current.ended != nil { return }
                guard try valid(current), current.revision == session.revision, end >= current.heartbeat else { throw AgentError.conflict }
                if let finishedHead, try SessionIdentity.available(db) {
                    try db.run("UPDATE session_identity SET finishedHead=? WHERE sessionID=?",[finishedHead,current.id])
                }
                var samples = try db.samples(current.runID)
                samples.add(free,at:end)
                var reasons: Set<String> = []
                if samples.start == nil || free == nil { reasons.insert("capacity_missing") }
                if samples.count <= 2 { reasons.insert("no_intermediate_sample") }
                if samples.maxGap > 15 { reasons.insert("sample_gap") }
                if let offset = try db.scalar("SELECT bootOffset FROM runs WHERE id=?",[current.runID]).flatMap(Double.init), offset.isFinite {
                    if abs(Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime - offset) > 2 {
                        reasons.insert("sleep_or_clock_change")
                    }
                } else { reasons.insert("sleep_unknown") }
                if outcome == "abandoned" { reasons.insert("last_contact_only") }
                let overlap = try db.scalar("SELECT overlap FROM runs WHERE id=?",[current.runID]) == "1"
                if overlap { reasons.insert("overlap") }
                let rows = try db.rows("SELECT path,before,beforeState,identity,source FROM run_roots WHERE runID=?",[current.runID])
                var net: Int64?, shared: Int64?, comparable: Int64?
                func add(_ n: Int64, to sum: inout Int64?) throws {
                    let result = (sum ?? 0).addingReportingOverflow(n)
                    guard !result.overflow else { throw AgentError.store }
                    sum = result.partialValue
                }
                for row in rows {
                    let path = row[0]
                    var after = measured[path] ?? RunMeasurement.Value(state:outcome == "abandoned" ? "partial":"replaced")
                    if row[2] == "present", after.state == "present", row[3] != after.identity {
                        after = RunMeasurement.Value(state:"replaced")
                    }
                    var attributable: Int64?
                    if let before = Int64(row[1]), before >= 0, let bytes = after.bytes, bytes >= 0 {
                        let delta = bytes - before
                        try add(delta,to:&net)
                        if row[4] == "shared" { try add(delta,to:&shared) }
                        else {
                            try add(delta,to:&comparable)
                            attributable = delta
                        }
                    } else { reasons.insert("root_" + (after.bytes == nil ? after.state : row[2])) }
                    try db.run("UPDATE run_roots SET after=?,afterState=?,attributedBytes=? WHERE runID=? AND path=?",
                               [after.bytes.map(String.init),after.state,attributable.map(String.init),current.runID,path])
                }
                try db.checkpoint(at:end,values:measured,closing:current.runID)
                let peak = samples.count >= 3 && free != nil ? samples.peak : nil
                let summary = SessionSummary(runID:current.runID,sessionID:current.id,outcome:outcome,
                    from:current.started,to:outcome == "abandoned" ? current.heartbeat : end,
                    comparableGrowth:comparable,observedPeak:peak,sharedBytes:shared,
                    blockers:reasons.sorted(),overlap:overlap,quality:reasons.isEmpty ? "measured":"unknown",
                    lastContact:current.heartbeat,sampleCount:samples.count,maxGap:samples.maxGap)
                try db.run("""
                    UPDATE runs SET endedAt=?,outcome=?,freeMinimum=?,freeEnd=?,observedPeak=?,sampleCount=?,
                    maxGap=?,netAllocated=?,sharedBytes=?,quality=?,blockers=?,summary=? WHERE id=?
                    """,[String(summary.to),outcome,samples.minimum.map(String.init),free.map(String.init),peak.map(String.init),
                         String(samples.count),String(samples.maxGap),net.map(String.init),shared.map(String.init),
                         summary.quality,try encoded(summary.blockers),try encoded(summary),current.runID])
                try db.saveQuality(summary)
                if outcome != "succeeded" {
                    try db.run("""
                        UPDATE artifacts SET reviewState='pending',decidedAt=NULL
                        WHERE replacedAt IS NULL AND kind IN ('test-export','review-evidence','test-log','screenshot','test-video')
                        AND id IN (SELECT artifactID FROM artifact_sources WHERE sessionID=?)
                        """,[current.id])
                }
                try db.run("UPDATE reuse_leases SET state='uncertain' WHERE sessionID=? AND state='active'",[current.id])
                let due = clock() + max(0,adviser.quietPeriod)
                try db.run("UPDATE sessions SET endedAt=?,state=?,recheckAt=?,revision=revision+1 WHERE id=?",
                           [String(end),outcome,String(due),current.id])
                try db.run("""
                    UPDATE artifacts SET reviewState='released' WHERE retain='until-finish' AND reviewState='held'
                    AND id IN (SELECT artifactID FROM artifact_sources WHERE sessionID=?)
                    AND NOT EXISTS (SELECT 1 FROM artifact_sources a JOIN sessions s ON a.sessionID=s.id
                        WHERE a.artifactID=artifacts.id AND (s.endedAt IS NULL OR s.state='abandoned'))
                    """,[current.id])
            }
            // Only the app verifies completed exports, off the hook and CLI paths.
            try? db.signal()
        }
        return try summary(session.id,db:db)
    }

    private func summary(_ id: String, db: AgentStore) throws -> AgentResponse {
        let session = try db.session(id)
        guard let row = try db.rows("""
            SELECT r.summary,s.recheckAt,r.netAllocated FROM runs r JOIN sessions s ON s.id=r.sessionID
            WHERE s.id=? AND r.summary IS NOT NULL
            """,[id]).first else {
                var open = session.report(clock())
                open["budgetWarnings"] = try jsonValue(BuildBudget.warnings(db,free:capacityReading(),run:session.runID))
                try db.addEvidence(&open,id:session.runID,compact:true)
                return AgentResponse(open,warnings:["session_open"])
            }
        let balance = try decoded(SessionSummary.self,row[0])
        var result = try jsonValue(balance) as? JSONObject ?? [:]
        let current = view()
        let outputs = try db.rows("""
            SELECT a.id,a.canonicalPath,a.generation,a.reviewState,a.replacedAt,a.manifest,
                   max(CASE WHEN src.evidenceKind='observed' THEN 0 ELSE 1 END),
                   (SELECT count(DISTINCT other.sessionID) FROM artifact_sources other WHERE other.artifactID=a.id)
            FROM artifacts a JOIN artifact_sources src ON src.artifactID=a.id WHERE src.sessionID=? GROUP BY a.id ORDER BY a.id
            """,[id])
        let waiting = outputs.filter { $0[3] == "pending" }.count
        let deadline = Date().addingTimeInterval(8)
        let registrations = Dictionary(uniqueKeysWithValues:outputs.filter { $0[4].isEmpty && $0[3] == "released" && $0[6] == "1" && $0[7] == "1" }.map { ($0[1],$0) })
        let candidates = current.candidates().filter {
            guard let record = registrations[$0.path], let hash = $0.member.manifest,
                  ArtifactStamp.read($0.path)?.generation == record[2],
                  record[5].isEmpty || record[5] == hash else { return false }
            return (try? TreeManifest.read($0.path,kind:$0.kind,deadline:deadline,cancelled:cancelled)) == hash
        }.sorted { $0.id < $1.id }
        let due = Int(row[1])
        var blockers = balance.blockers
        if waiting > 0 { blockers.append("pending_review") }
        if due != nil { blockers.append("cooldown") }
        if current.evidence != "current" { blockers.append("evidence_" + current.evidence) }
        if outputs.isEmpty { blockers.append("no_registered_output") }
        if outputs.contains(where:{ $0[6] == "0" || $0[7] != "1" }) { blockers.append("attribution_uncertain") }
        if current.protection.locks?.contains(where: { $0.id != id && $0.code.hasPrefix("session_") && overlaps($0.path,session.root) }) == true {
            blockers.append("other_session")
        }
        if let budget = try? BuildBudget.load(db,run:session.runID) {
            result["budget"] = try jsonValue(budget.compare(balance))
        }
        result["outputCheck"] = try outputCheck(session,summary:balance,outputs:outputs,view:current,db:db)
        result["checkedAt"] = current.now
        result["comparableGrowth"] = nullable(balance.comparableGrowth)
        result["netAllocated"] = nullable(Int64(row[2]))
        result["observedPeak"] = nullable(balance.observedPeak)
        result["sharedBytes"] = nullable(balance.sharedBytes)
        let handoff = (try? db.projectHandoffs(through:current.now,session:id)) ?? []
        result["projectHandoff"] = Array(handoff.lazy.filter {
            !privateAgentPath($0[0]) && ArtifactStamp.read($0[0])?.generation == $0[1]
        }.prefix(5).map { ["artifactID":$0[3],"kind":$0[4],
                           "basis":$0[2] == "reproducible-v1" ? "completed_declaration":"completed_cache",
                           "next":"project_review"] })
        result["pendingReview"] = waiting
        result["estimatedCandidates"] = candidates.count
        result["protected"] = outputs.count - candidates.count
        result["candidateIDs"] = candidates.prefix(10).map(\.id)
        result["nextCheckAt"] = nullable(due)
        result["blockers"] = blockers
        result["dialogNext"] = waiting > 0 ? "review_in_app" : due != nil ? "wait_for_evidence" : "check"
        result["projectReview"] = "project_rules_now"
        result["next"] = waiting > 0 ? "review_in_app" : due != nil ? "project_rules_now" :
            current.evidence != "current" ? "refresh" : candidates.isEmpty ? "keep" : "candidates"
        result["source"] = ["observedPeak":"APFS samples","netAllocated":"comparable roots including shared",
                            "comparableGrowth":"observed roots excluding shared, not causal"]
        if let stacks = StackAftermath.read(session.root,archive:archive) { result["stacks"] = stacks }
        try db.addEvidence(&result,id:session.runID,compact:true)
        return AgentResponse(result)
    }

    func sessionReport(_ op: Operation, _ args: AgentRequest, db: AgentStore) throws -> AgentResponse {
        let now = clock()
        if op == .summary { return try summary(args.session!,db:db) }
        let token = LocalToken(db.secret)
        if op == .sessions {
            let rows = try db.rows(AgentStore.sessionQuery + """
                 WHERE s.endedAt IS NULL AND (? IS NULL OR s.project=? OR s.projectID=?) ORDER BY s.startedAt DESC,s.id
                """,[args.project,args.project,args.project])
            let sessions = try rows.map(SessionRecord.init)
            let counts = try db.toolCounts()
            return try AgentResponse(page(sessions,request:args,binding:digest(["sessions",try encoded(rows)] + sessions.map { $0.status(now) }),token:token) {
                item in
                var report = item.report(now)
                report["tracking"] = try jsonValue(TaskActivity(state:item.status(now),quiet:item.quietAt,now:now,counts:counts[item.id]))
                if item.status(now) == "uncertain" {
                    let check = try db.rows("SELECT blocker,lastCheckedAt,nextCheckAt FROM contact_checks WHERE sessionID=? AND lastCheckedAt>=?",
                        [item.id,String(item.heartbeat)]).first
                    report["blocker"] = check?.first ?? "session_uncertain"
                    report["lastCheckedAt"] = nullable(check.flatMap { Int($0[1]) })
                    report["nextCheckAt"] = nullable(check.flatMap { Int($0[2]) })
                }
                return report
            })
        }
        var since = now - 90 * 86400
        if let text = args.since {
            guard text.hasSuffix("h"), let hours = Int(text.dropLast()), (1...2160).contains(hours) else { throw AgentError.invalid }
            since = now - hours * 3600
        }
        let rows = try db.rows("""
            SELECT r.id,r.sessionID,s.project,r.projectID,r.worktreeID,r.taskKind,r.variant,r.startedAt,r.endedAt,
                r.outcome,r.observedPeak,r.netAllocated,r.sharedBytes,r.quality,r.overlap,r.sampleCount,r.maxGap,
                r.freeStart,r.freeMinimum,r.freeEnd,r.ioBytes,r.blockers
            FROM runs r JOIN sessions s ON s.id=r.sessionID
            WHERE (? IS NULL OR r.id=?) AND (? IS NULL OR s.project=? OR s.projectID=?) AND r.startedAt>=?
            ORDER BY r.netAllocated DESC,r.id
            """,[args.id,args.id,args.project,args.project,args.project,String(since)])
        func detail(_ r: [String]) -> JSONObject {
            ["runID":r[0],"sessionID":r[1],"project":r[2],"projectID":r[3],"worktreeID":r[4],"task":r[5],"variant":r[6],
             "from":nullable(Int(r[7])),"to":nullable(Int(r[8])),"outcome":r[9].isEmpty ? "open":r[9],
             "observedPeak":nullable(Int64(r[10])),"netAllocated":nullable(Int64(r[11])),"sharedBytes":nullable(Int64(r[12])),
             "quality":r[13],"overlap":r[14] == "1","sampleCount":Int(r[15]) ?? 0,"maxGap":Int(r[16]) ?? 0,
             "blockers":(try? decoded([String].self,r[21])) ?? []]
        }
        let binding = digest(["runs",try encoded(rows)])
        if op == .runs { return try AgentResponse(page(rows,request:args,binding:binding,token:token,project:detail)) }
        guard let first = rows.first else { throw AgentError("run_missing",dm("Lauf nicht gefunden.")) }
        var result = detail(first)
        result["freeStart"] = nullable(Int64(first[17]))
        result["freeMinimum"] = nullable(Int64(first[18]))
        result["freeEnd"] = nullable(Int64(first[19]))
        result["processIO"] = ["written":nullable(UInt64(first[20])),"source":"child rusage sample, not allocated bytes"] as JSONObject
        let roots = try db.rows("""
            SELECT rootID,path,before,after,beforeState,afterState,attributedBytes,source
            FROM run_roots WHERE runID=? ORDER BY attributedBytes DESC,rootID
            """,[first[0]])
        result["roots"] = try page(roots,request:args,binding:digest([binding,try encoded(roots)]),token:token) { r in
            ["rootID":r[0],"path":r[1],"before":nullable(Int64(r[2])),"after":nullable(Int64(r[3])),
             "beforeState":r[4],"afterState":r[5].isEmpty ? "pending":r[5],"attributedBytes":nullable(Int64(r[6])),"source":r[7]]
        }
        try db.addEvidence(&result,id:first[0],compact:false)
        result["lanes"] = try db.lanes(first[0])
        return AgentResponse(result)
    }
}
