import Foundation

/// A proposal is tied to both the registered generation and the current plan member.
struct CleanupInbox: Codable {
    struct Output: Codable {
        let id, path, generation, kind, purpose, state: String
        let candidateID: String?
        let privateBytes, bytes: Int64?
        let preview: Bool
        var mergeReview: MergeReview?
        var postponed: Bool?
        var retainedEstimate: Int64?
        var rebuildSeconds: Int64?
    }
    struct Package: Codable {
        let id, client, project, projectID, task, outcome: String
        let ended: Int
        var budget: BuildBudget.Assessment?
        var outputs = [Output]()
        var candidates: [Output] { outputs.filter { $0.candidateID != nil } }
    }
    let packages: [Package]
    let truncated: Bool
    var keepBuilds: Int?
    struct Daily: Codable {
        let since: Int
        let count, unknown: Int
        let knownPrivateBytes: Int64?
        let candidateIDs: [String]
        let more: Int
        var confirmationRequired = true
    }
    var daily: Daily?

    // Select only disjoint, current options. The packet is a fresh view, never
    // stored authority to delete. Only a user action selects it in the app.
    static func packet(_ packages: [Package], now: Int) -> Daily {
        let today = Int(Calendar.current.startOfDay(for:Date(timeIntervalSince1970:Double(now))).timeIntervalSince1970)
        let sorted = packages.flatMap(\.candidates).filter { $0.postponed != true }.sorted {
            let a = $0.retainedEstimate ?? $0.privateBytes ?? -1, b = $1.retainedEstimate ?? $1.privateBytes ?? -1
            if a != b { return a > b }
            if $0.rebuildSeconds != $1.rebuildSeconds { return ($0.rebuildSeconds ?? .max) < ($1.rebuildSeconds ?? .max) }
            if $0.privateBytes != $1.privateBytes { return ($0.privateBytes ?? -1) > ($1.privateBytes ?? -1) }
            return $0.id < $1.id
        }
        var batch = [Output](), seen = Set<String>(), more = 0
        for output in sorted {
            guard let id = output.candidateID, output.state == "candidate", seen.insert(id).inserted else { continue }
            if batch.count == 100 { more += 1; continue }
            if !batch.contains(where:{ overlaps($0.path,output.path) }) { batch.append(output) }
        }
        return Daily(since:today,count:batch.count,unknown:batch.filter { $0.privateBytes == nil }.count,
                     knownPrivateBytes:checkedSum(batch.compactMap(\.privateBytes)),candidateIDs:batch.compactMap(\.candidateID),more:more)
    }

    static func read(_ db: AgentStore, candidates: [AgentCandidate], now: Int,
                     project: String? = nil, session: String? = nil, suggest: Bool = false) throws -> CleanupInbox {
        let shelf = try BuildShelf(db)
        let history = try SearchHistory(db)
        let reasons = Dictionary(uniqueKeysWithValues:shelf.locks.map { ($0.id,$0.code) })
        let budgetJoin = try BuildBudget.available(db) ? "LEFT JOIN run_budgets b ON b.runID=r.id" : ""
        let estimate = budgetJoin.isEmpty ? "NULL" : "b.estimate"
        let byPath = Dictionary(candidates.map { ($0.path,$0) },uniquingKeysWith:{ first,_ in first })
        let rows = try db.rows("""
            WITH recent AS (
              SELECT id,client,project,projectID,taskKind,state,endedAt,recheckAt FROM sessions
              WHERE endedAt IS NOT NULL AND endedAt>=? AND (? IS NULL OR project=? OR projectID=?)
              AND (? IS NULL OR id=?) ORDER BY endedAt DESC,id LIMIT 201
            )
            SELECT s.id,s.client,s.project,s.projectID,s.taskKind,s.state,s.endedAt,s.recheckAt,
              a.id,a.canonicalPath,a.generation,a.kind,a.purpose,a.reviewState,a.retain,a.manifest,a.registeredBytes,
              max(CASE WHEN x.evidenceKind IN ('verified','declared') THEN 1 ELSE 0 END),
              (SELECT count(DISTINCT y.sessionID) FROM artifact_sources y WHERE y.artifactID=a.id),a.replacedAt,
              \(estimate),r.summary
            FROM recent s JOIN runs r ON r.sessionID=s.id \(budgetJoin)
            LEFT JOIN artifact_sources x ON s.id=x.sessionID
            LEFT JOIN artifacts a ON a.id=x.artifactID
            GROUP BY s.id,a.id ORDER BY s.endedAt DESC,s.id,a.id LIMIT 1001
            """,[String(now-90*86400),project,project,project,session,session])
        var groups = [Package]()
        var eligible = Set<String>()
        var truncated = rows.count > 1000
        for row in rows.prefix(1000) {
            if groups.last?.id != row[0] {
                guard groups.count < 200 else { truncated = true; break }
                groups.append(Package(id:row[0],client:row[1],project:row[2],projectID:row[3],task:row[4],
                                      outcome:row[5],ended:Int(row[6]) ?? 0))
                if !row[20].isEmpty, let budget = try? decoded(BuildBudget.self,row[20]),
                    let summary = try? decoded(SessionSummary.self,row[21]) {
                    groups[groups.count-1].budget = budget.compare(summary)
                }
            }
            guard !row[8].isEmpty else { continue }
            let path = row[9]
            let c = byPath[path]
            let matches = row[19].isEmpty && ArtifactStamp.read(path)?.generation == row[10]
            let state: String
            if !matches { state = "changed" }
            else if row[13] == "pending" { state = "review" }
            else if let reason = reasons[row[8]] { state = reason }
            else if row[11] == "test-video" { state = "manual_video" }
            else if row[13] != "released" || !["temporary","until-finish","until-review"].contains(row[14])
                || ["source","final-asset","unknown","test-audio"].contains(row[11]) || privateAgentPath(path) { state = "keep" }
            else if row[18] != "1" || row[17] != "1" { state = "uncertain" }
            else if row[5] != "succeeded" { state = "incomplete" }
            else if !row[7].isEmpty { state = "cooldown" }
            else if let c, history.suggest(c,db:db,now:now), let hash = c.member.manifest, !hash.isEmpty,
                    let stamp = c.member.stamp, DirectoryStamp.read(path) == stamp,
                    row[15].isEmpty || hash == row[15] { state = "candidate" }
            else { state = "protected" }
            if suggest, state == "review", row[7].isEmpty, row[14] == "until-review",
               row[17] == "1", row[18] == "1", !privateAgentPath(path), !protectedMaterial(path),
               ["test-export","review-evidence","test-log","screenshot"].contains(row[11]) {
                eligible.insert(row[8])
            }
            let candidate = state == "candidate" ? c : nil
            let preview = matches && !row[15].isEmpty && ["screenshot","test-log","review-evidence"].contains(row[11])
            groups[groups.count-1].outputs.append(Output(id:row[8],path:path,generation:row[10],kind:row[11],
                purpose:row[12],state:state,candidateID:candidate?.id,privateBytes:candidate?.option.privateBytes,
                bytes:candidate?.option.bytes ?? Int64(row[16]),preview:preview,
                postponed:candidate?.option.postponed,retainedEstimate:candidate?.option.retainedEstimate,
                rebuildSeconds:candidate?.option.rebuildSeconds))
        }
        if !eligible.isEmpty, let hints = try? MergeReview.suggestions(groups,db:db,eligible:eligible) {
            for i in groups.indices {
                for j in groups[i].outputs.indices {
                    let id = groups[i].outputs[j].id
                    groups[i].outputs[j].mergeReview = hints[id]
                }
            }
        }
        return CleanupInbox(packages:groups,truncated:truncated,keepBuilds:shelf.keep,daily:packet(groups,now:now))
    }

    func report(_ args: AgentRequest, view: StorageView) throws -> AgentResponse {
        // Transient Git hints never influence membership or page order.
        var stable = packages
        for i in stable.indices {
            for j in stable[i].outputs.indices where stable[i].outputs[j].mergeReview != nil {
                stable[i].outputs[j].mergeReview = nil
            }
        }
        let base = CleanupInbox(packages:stable,truncated:truncated,keepBuilds:keepBuilds,daily:daily)
        let binding = digest([view.snapshot,try encoded(base)])
        var data = try page(packages,request:args,binding:binding,token:view.token) { p in
            var item: JSONObject = ["session":p.id,"project":p.project,"projectID":p.projectID,"client":p.client,
                "task":p.task,"outcome":p.outcome,"ended":p.ended,"count":p.outputs.count,"eligible":p.candidates.count,
                "states":Dictionary(grouping:p.outputs,by:\.state).mapValues(\.count),
                "unknown":p.candidates.filter { $0.privateBytes == nil }.count,
                "knownPrivateBytes":nullable(checkedSum(p.candidates.compactMap(\.privateBytes)))]
            let hints = p.outputs.compactMap(\.mergeReview)
            if !hints.isEmpty { item["suggestedReviews"] = hints.count }
            if let budget = p.budget {
                if args.session != nil { item["budget"] = try jsonValue(budget) }
                else { item["budgetState"] = budget.state; item["alerts"] = budget.alerts }
            }
            if args.session != nil {
                item["outputs"] = try p.outputs.prefix(100).map { output -> JSONObject in
                    if privateAgentPath(output.path) { return ["state":"keep","source":"redacted"] }
                    return try jsonValue(output) as? JSONObject ?? [:]
                }
                item["more"] = max(0,p.outputs.count-100)
            }
            return item
        }
        if let daily, args.page == nil, args.session == nil {
            data["daily"] = ["since":daily.since,"count":daily.count,"more":daily.more,"unknown":daily.unknown,
                "knownPrivateBytes":nullable(daily.knownPrivateBytes),"confirmationRequired":true,
                "moreIDs":max(0,daily.count-5),"candidateIDs":Array(daily.candidateIDs.prefix(5))] as JSONObject
        }
        data["keepBuilds"] = nullable(keepBuilds)
        data["snapshot"] = view.snapshot
        data["truncated"] = truncated
        data["evidence"] = view.evidence
        data["next"] = args.session == nil ? "inbox --session" : "check"
        return AgentResponse(data)
    }
}
