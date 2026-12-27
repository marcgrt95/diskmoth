import Foundation

/// A planning scenario, not an allocation or permission to launch a process.
/// Charge each active run its full historical P90. APFS changes observed so far
/// belong to the container and cannot safely be subtracted once per process.
struct Reserve: Codable {
    struct Demand: Codable {
        let projectID, project, task, variant: String
        let n: Int
        let peak: Int64?
        let uncertain: Bool
    }
    struct Pattern: Codable {
        let reason, action, path: String
    }
    let free, target: Int64?
    let mode: String
    let planned: Demand?
    let parallel: [Demand]
    let unknown: Int
    let knownDemand, projectedFree, shortfall, soloFree: Int64?
    let suggestedBytes: Int64?
    let candidateIDs: [String]
    let patterns: [Pattern]
    let next: String
    var reuse: [BuildShelf.Reuse]?
    var headroom: Int64?
    var cohortBytes: Int64?
    var cohortCount: Int?
    var availableForJob: Int64?
    var basis = "Full P90 per registered run, including active runs. No capacity reservation."

    static func mode(_ target: Int64) -> String {
        [0:dm("Ohne Ziel"),100*gb:dm("Alltag"),150*gb:"Coding",200*gb:dm("Videoschnitt"),300*gb:dm("Großproduktion")][target] ?? dm("Eigenes Ziel")
    }

    static func read(_ db: AgentStore, now: Int, free: Int64?, target: Int64,
                     planned: (String,String,String,String)? = nil, excluding: String? = nil,
                     view: StorageView? = nil, details: Bool = false, lookup: Bool = true, head: String? = nil) throws -> Reserve {
        var histories = [String:[BuildRun]]()
        func demand(_ id: String, _ name: String, _ task: String, _ variant: String, uncertain: Bool) throws -> Demand {
            if histories[id] == nil { histories[id] = try BuildRun.read(db,project:id,now:now) }
            let forecast = BuildForecast(histories[id] ?? [],task:task,variant:variant)
            return Demand(projectID:id,project:name,task:task,variant:variant,n:forecast.comparable.count,
                peak:uncertain ? nil : forecast.p90,uncertain:uncertain)
        }
        let job = try planned.map { try demand($0.0,$0.1,$0.2,$0.3,uncertain:false) }
        let rows = try db.rows(AgentStore.sessionQuery + " WHERE s.endedAt IS NULL AND s.id<>? ORDER BY s.startedAt DESC,s.id",
                               [excluding ?? ""])
        var active = [Demand]()
        for row in rows.prefix(32) {
            let item = try SessionRecord(row)
            let variant = try db.scalar("SELECT variant FROM runs WHERE id=?",[item.runID]) ?? "unknown"
            active.append(try demand(item.projectID,item.project,item.task,variant,uncertain:item.status(now) != "active"))
        }
        let all = active + (job.map { [$0] } ?? [])
        let peaks = all.compactMap(\.peak)
        let cohortData = rows.count <= 32 ? try db.combinedDistribution(all,now:now):nil
        let cohort = cohortData?.peak
        let missing = cohort == nil ? all.count-peaks.count + max(0,rows.count-32):0
        let sum = cohort ?? checkedSum(peaks)
        let low = missing == 0 ? free.flatMap { f in sum.flatMap { checkedSum([f,-$0]) } } : nil
        let gap = low.flatMap { checkedSum([target,-$0]) }.map { max(0,$0) }
        let solo = free.flatMap { f in job?.peak.flatMap { checkedSum([f,-$0]) } }
        var choices = [String](), gain: Int64?
        if let view, let gap, gap > 0, let advice = view.advice {
            let plan = CleanupPlan(advice:advice,actions:view.actions,missing:gap,now:now,
                ranks:RetentionAnalysis.ranks(view.archive.folder,advice:advice,now:now))
            let selected = StorageView.candidates(advice:advice,cleanup:plan,archive:view.archive)
                .filter { $0.option.suggested }.prefix(100)
            choices = selected.map(\.id)
            gain = checkedSum(selected.compactMap(\.option.privateBytes))
        }
        var patterns = [Pattern]()
        if details {
            var seen = Set<String>()
            for id in (all.map(\.projectID) + ["local"]).filter({ seen.insert($0).inserted }).prefix(4) {
                let findings = try Prevention.find(db,project:id,now:now)
                for f in findings.prefix(3) where patterns.count < 3 {
                    patterns.append(Pattern(reason:f.basis,action:f.change,path:f.paths.first ?? ""))
                }
            }
        }
        let next: String
        if let free, free < target { next = "below_target" }
        else if let gap {
            if gap == 0 { next = "within_estimate" }
            else if let solo, solo >= target, !active.isEmpty { next = "wait_then_recheck" }
            else { next = "review_space" }
        } else { next = "estimate_unknown" }
        var result = Reserve(free:free,target:Settings(target:target).reserve,mode:mode(target),planned:job,parallel:active,unknown:missing,
            knownDemand:sum,projectedFree:low,shortfall:gap,soloFree:solo,suggestedBytes:gain,
            candidateIDs:choices,patterns:patterns,next:next)
        result.cohortBytes = cohort
        result.cohortCount = cohortData?.count
        result.headroom = free.map { max(0,$0-target) }
        if active.count == rows.count, active.allSatisfy({ $0.peak != nil }),
           let concurrent = checkedSum(active.compactMap(\.peak)), let headroom = result.headroom {
            result.availableForJob = max(0,headroom-concurrent)
        }
        if lookup, let job, !job.projectID.isEmpty, job.variant != "unknown" {
            result.reuse = try? BuildShelf(db,hintsOnly:true).reuse(project:job.projectID,task:job.task,variant:job.variant,
                                                     head:head,db:db,excluding:excluding,hintsOnly:true)
        }
        return result
    }

    var message: String {
        switch next {
        case "below_target": return dm("Schon jetzt unter dem Speicherziel.")
        case "within_estimate": return dm("Reserve reicht im geschätzten Szenario.")
        case "wait_then_recheck": return dm("Parallele Aufgaben abwarten und neu prüfen.")
        case "review_space": return dm("Vor dem Start Speicher prüfen.")
        default: return dm("Bedarf offen. Reserve vor dem Start prüfen.")
        }
    }
}

extension StorageService {
    struct ReservePanel: Codable {
        struct Choice: Codable { let id, projectID, project, task, variant: String }
        let report: Reserve
        let choices: [Choice]
        let selected: String?
    }

    func reservePanel(_ selected: String?) throws -> ReservePanel {
        let current = view()
        guard let db = current.database else { throw AgentError.store }
        let choices = try db.rows("""
            SELECT s.projectID,s.project,r.taskKind,r.variant FROM sessions s JOIN runs r ON r.sessionID=s.id
            WHERE r.endedAt IS NOT NULL AND r.startedAt>=? GROUP BY s.projectID,s.project,r.taskKind,r.variant
            ORDER BY max(r.startedAt) DESC,s.projectID,r.taskKind,r.variant LIMIT 32
            """,[String(current.now-90*86400)]).map { r in
                ReservePanel.Choice(id:digest(r),projectID:r[0],project:r[1],task:r[2],variant:r[3])
            }
        let choice = choices.first { $0.id == selected }
        let plan = choice.map { ($0.projectID,$0.project,$0.task,$0.variant) }
        let report = try Reserve.read(db,now:current.now,free:current.free,target:current.settings.target,
            planned:plan,view:current,details:true)
        return ReservePanel(report:report,choices:choices,selected:choice?.id)
    }

    func preflight(_ args: AgentRequest) throws -> AgentResponse {
        let v = StorageView(archive,now:clock(),free:capacityReading(),forecastOnly:true)
        guard let db = v.database else { throw AgentError.store }
        var plan: (String,String,String,String)?
        var head: String?
        if let session = args.session {
            let s = try db.session(session)
            guard s.ended == nil, s.status(v.now) == "active",
                  let variant = try db.scalar("SELECT variant FROM runs WHERE id=? AND endedAt IS NULL",[s.runID]) else {
                throw AgentError.conflict
            }
            plan = (s.projectID,s.project,s.task,variant)
            head = s.head
        } else if let name = args.project, let task = args.task, let variant = args.variant {
            let id = try db.projectID(name)
            plan = (id ?? "",name,task,variant)
        }
        let report = try Reserve.read(db,now:v.now,free:v.free,target:v.settings.target,planned:plan,
                                      excluding:args.session,view:v,details:true,head:head)
        var data = try jsonValue(report) as? JSONObject ?? [:]
        data["load"] = HealthReport(folder:archive.folder,now:v.now).plan
        data["snapshot"] = v.snapshot
        data["message"] = report.message
        let session = try args.session.map { try db.session($0) }
        let match = session.flatMap { try? ReuseEvidence.cached(db,$0,now:v.now) }
        data["decision"] = report.decision(at:v.now,match:match,revision:session?.revision)
        if let s = session {
            let leases = try db.rows("SELECT artifactID,state,expiresAt FROM reuse_leases WHERE sessionID=? AND state!='released' LIMIT 2",[s.id])
            data["leases"] = leases.map { ["artifactID":$0[0],"state":(Int($0[2]) ?? 0)<=v.now ? "uncertain":$0[1],"expiresAt":nullable(Int($0[2]))] as JSONObject }
        }
        if let plan { data["models"] = try db.models(project:plan.0,task:plan.2,variant:plan.3,now:v.now) }
        data["evidence"] = v.evidence
        return AgentResponse(data,warnings:report.unknown > 0 ? ["incomplete_forecast"] : [])
    }

    func beforeBuild(_ session: SessionRecord, db: AgentStore, includeReuse: Bool = true, startFree: Int64? = nil) throws -> Reserve {
        let variant = try db.scalar("SELECT variant FROM runs WHERE id=?",[session.runID]) ?? "unknown"
        return try Reserve.read(db,now:clock(),free:includeReuse ? capacityReading() : startFree,target:archive.settings().target,
            planned:(session.projectID,session.project,session.task,variant),excluding:session.id,lookup:includeReuse,head:session.head)
    }
}

extension Reserve {
    func decision(at: Int,match: ReuseEvidence.Match? = nil,revision: Int? = nil) -> JSONObject {
        let parallelSum = checkedSum(parallel.compactMap(\.peak))
        let available = parallel.allSatisfy({ $0.peak != nil }) && parallel.count<32 ?
            free.flatMap { f in parallelSum.flatMap{ checkedSum([f,-$0]) } }:nil
        let margin = projectedFree.flatMap { f in target.flatMap{ checkedSum([f,-$0]) } }
        let forecast: JSONObject = ["model":cohortBytes == nil ? "isolatedPeak":"cohortPeak",
            "n":cohortCount ?? planned?.n ?? 0,"required":10,"p90Bytes":nullable(cohortBytes ?? planned?.peak)]
        let reuseState = match != nil ? "verified_match":planned?.task=="build" ? "no_match":reuse?.isEmpty == false ? "inspect":"no_match"
        let reuseInfo: JSONObject = ["state":reuseState,"artifactID":nullable(match?.id),"generation":nullable(match?.generation),"requiresLease":true]
        let fields: JSONObject = ["freeBytes":nullable(free),"targetFreeBytes":nullable(target),"goalMarginBytes":nullable(margin),
            "projectedFreeBytes":nullable(projectedFree),"plannedPeakBytes":nullable(planned?.peak),"knownParallelBytes":nullable(parallelSum),
            "unknownCount":unknown,"availableForJobBytes":nullable(available),"forecast":forecast,"reuse":reuseInfo,
            "basis":"container","quality":projectedFree==nil ? "unknown":"estimated","revision":nullable(revision)]
        let reason = projectedFree == nil ? "incomplete_forecast" : (margin ?? projectedFree ?? 0) < 0
            ? (target == nil ? "insufficient_space" : "below_target") : "within_estimate"
        let line = projectedFree.map { format($0)+" erwartet. "+message } ?? message
        return Decision.make(planned?.projectID ?? "capacity",at,projectedFree==nil ? "unknown":"estimated",reason,
            line+(match==nil ? "":dm(" Geprüfter Darstellungstest verfügbar. Vor Nutzung sperren.")),fields)
    }
}

extension AgentStore {
    @discardableResult
    func notice(_ plan: Reserve,at: Int,artifact: String? = nil,runID: String? = nil) throws -> Bool {
        let target = plan.target ?? 0
        guard let job = plan.planned, let free = plan.free,
              artifact != nil || (plan.projectedFree ?? free)<target else { return false }
        let key = digest([job.projectID,job.task,job.variant,artifact ?? "budget",String(target)])
        let rule = artifact != nil ? "verified_match" : plan.target == nil ? "insufficient_space" : "below_target"
        return try run("""
          INSERT INTO prevention_notices(fingerprint,ruleID,projectID,observedAt,lastDeliveredAt,expiresAt,state,observedResult,task,variant,runID,savedEstimate)
          VALUES(?,?,?,?,?,?,'open',?,?,?,?,?)
          ON CONFLICT(fingerprint) DO UPDATE SET lastDeliveredAt=excluded.lastDeliveredAt,observedAt=excluded.observedAt,
            observedResult=excluded.observedResult,expiresAt=excluded.expiresAt,runID=excluded.runID,savedEstimate=excluded.savedEstimate
          WHERE prevention_notices.expiresAt<=excluded.observedAt OR prevention_notices.observedResult-excluded.observedResult>=1000000000
          """,[key,rule,job.projectID,String(at),String(at),String(at+21600),String(free),job.task,job.variant,runID,String(max(0,target-(plan.projectedFree ?? free)))])==1
    }
}
