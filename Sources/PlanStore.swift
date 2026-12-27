import Foundation

struct PreparedPlan: Codable {
    struct Item: Codable {
        let candidateID: String
        let path: String
        let kind: String
        let stamp: DirectoryStamp
        let manifestDigest: String
        let allocated: Int64
        let estimatedPrivateBytes: Int64?
        var scope: OutcomeScope?
        var objectGeneration: String?
    }
    struct Refusal: Codable {
        let path: String
        let code: String
    }
    let id: String
    let archiveID: String
    let build: String
    let requestID: String
    let requestDigest: String
    let snapshotID: String
    let createdAt: Int
    let expiresAt: Int
    let policyRevision: Int
    let policyDigest: String
    let rulesVersion: Int
    let actionID: String
    let title: String
    let items: [Item]
    var resolutionID: String?
    var resolutionRevision: Int?
    var recreated: [String]?
    var recheckCandidates: [String]?
    var source: String?
    var eventAt: Int?
    var state = "prepared"
    var revision = 0
    var removed: [String] = []
    var manual: Bool?
    var removalTimes: [String:Int]?
    var refused: [Refusal] = []
    var unknown: [String] = []
    var freeBefore: Int64?
    var freeAfter: Int64?
    var settledAt: Int?
    var nextCheckAt: Int?
    var final: Bool { !["prepared","queued","checking","awaitingConfirmation","executing","settling"].contains(state) }

    var estimate: Int64? {
        var sum: Int64 = 0
        for item in items {
            guard let size = item.estimatedPrivateBytes, size >= 0, size <= Int64.max - sum else { return nil }
            sum += size
        }
        return sum
    }

    func report(target: Int64, now: Int, detail: Bool = false) throws -> AgentResponse {
        let expired = ["prepared","queued"].contains(state) && expiresAt <= now
        let delta = freeBefore.flatMap { initial in freeAfter.map { $0 - initial } }
        var result: JSONObject = [
            "planID":id,"actionID":actionID,"awaitingUserOpen":state == "queued" && !expired,"state":expired ? "expired" : state,"final":final || expired,
            "count":items.count,"createdAt":createdAt,"expiresAt":expiresAt,"estimatedPrivateBytes":nullable(estimate),
            "removed":removed,"refused":try jsonValue(refused),"unknown":unknown,
            "freeBefore":nullable(freeBefore),"freeAfter":nullable(freeAfter),"freeDelta":nullable(delta),
            "settledAt":nullable(settledAt),"remaining":nullable(Settings(target:target).missing(free:freeAfter)),
            "nextCheckAt":nullable(final || expired ? nil : nextCheckAt),
            "quality":["freeDelta":delta == nil ? "unknown":"APFS/measured during action","estimatedPrivateBytes":"APFS/estimated at preparation"]
        ]
        if let candidates = recheckCandidates, !candidates.isEmpty {
            result["recheckCandidates"] = candidates
            result["requiresNewPlan"] = true
        }
        if detail {
            result["snapshot"] = snapshotID
            result["items"] = items.map { item -> JSONObject in
                ["path":item.path,"candidateId":item.candidateID,"kind":item.kind,
                 "allocatedBytes":item.allocated,"privateBytes":nullable(item.estimatedPrivateBytes)]
            }
        }
        return AgentResponse(result)
    }
}

extension AgentStore {
    func lookup(_ key: String, request: Bool = false) throws -> PreparedPlan? {
        let field = request ? "requestID" : "id"
        guard let row = try rows("SELECT result,state,revision FROM plans WHERE \(field)=?", [key]).first else { return nil }
        var plan = try decoded(PreparedPlan.self,row[0])
        guard plan.archiveID == archiveID, (plan.build == Self.planFormat && plan.rulesVersion == Advice.version || ["interrupted","stale","completed","cancelled","failed","partial","expired"].contains(row[1])),
              (request ? plan.requestID : plan.id) == key, let revision = Int(row[2]) else {
            throw AgentError("version_mismatch",dm("Auftrag und App passen nicht zusammen."))
        }
        plan.state = row[1]
        plan.revision = revision
        return plan
    }

    func plan(_ id: String) throws -> PreparedPlan {
        guard let plan = try lookup(id) else { throw AgentError("plan_missing",dm("Vorschlag nicht gefunden."),3,"status") }
        return plan
    }

    func insert(_ plan: PreparedPlan) throws -> PreparedPlan {
        try transaction {
            if let other = try lookup(plan.requestID,request:true) {
                guard other.requestDigest == plan.requestDigest else { throw AgentError.requestConflict }
                return other
            }
            guard try revision() == plan.policyRevision else { throw AgentError.conflict }
            let locks = try SessionGuard.locks(self,now:plan.createdAt)
            guard !plan.items.contains(where: { item in locks.contains { $0.covers(item.path) } }) else { throw AgentError.conflict }
            try releaseClaims()
            if !plan.items.isEmpty && !plan.final { try bindSelection(plan) }
            try run("INSERT INTO plans VALUES(?,?,?,?,?,?,?,?,?,?,?,?,0)", [
                plan.id,plan.requestID,plan.requestDigest,plan.snapshotID,String(plan.createdAt),String(plan.expiresAt),
                plan.state,"0",String(plan.policyRevision),String(plan.rulesVersion),plan.actionID,try encoded(plan)])
            for item in plan.items {
                try run("INSERT INTO plan_items VALUES(?,?,?,?,?,?,?,?,?,?)", [
                    plan.id,item.candidateID,item.path,String(item.stamp.device),String(item.stamp.inode),
                    String(item.stamp.modified),String(item.stamp.nanoseconds),item.manifestDigest,
                    item.estimatedPrivateBytes.map(String.init),try encoded([item.kind,"regenerable"])])
            }
            return plan
        }
    }

    /// Compare and swap. No transaction spans a check, an alert or a filesystem operation.
    func persist(_ plan: inout PreparedPlan, _ state: String) throws {
        let oldState = plan.state, oldRevision = plan.revision
        var next = plan
        next.state = state
        next.revision += 1
        let payload = try encoded(next)
        try transaction {
            if ["queued","checking","awaitingConfirmation","executing"].contains(state) && oldState != "executing" {
                guard try revision() == plan.policyRevision,
                      try scalar("SELECT blocked FROM plans WHERE id=?", [plan.id]) == "0" else { throw AgentError.conflict }
            }
            guard try run("UPDATE plans SET result=?,state=?,revision=revision+1 WHERE id=? AND revision=? AND state=?",
                          [payload,state,plan.id,String(oldRevision),oldState]) == 1 else { throw AgentError.conflict }
            try journal(next,from:oldState,at:next.eventAt ?? epoch())
            for item in next.items {
                if let at = next.removalTimes?[item.path], next.removed.contains(item.path) {
                    try recordRemoval(item,action:next.actionID,at:at)
                }
            }
            if next.final { try run("UPDATE meta SET resultRevision=resultRevision+1") }
        }
        plan = next
    }

    func queue(_ id: String, now: Int) throws -> PreparedPlan {
        try transaction {
            var item = try plan(id)
            guard item.state == "prepared" else { return item }
            guard item.policyRevision == (try revision()) else { throw AgentError.conflict }
            item.state = item.expiresAt <= now ? "expired" : "queued"
            try run("UPDATE plans SET state=?,revision=revision+1 WHERE id=? AND state='prepared' AND revision=?",
                    [item.state,id,String(item.revision)])
            return item
        }
    }

    func recover(now: Int, archive: Archive) throws {
        // Only the exclusive app owner calls this after launch. A path journalled as
        // unknown is never retried, even when it still exists.
        for row in try rows("SELECT id FROM plans WHERE state IN ('checking','awaitingConfirmation','executing','settling')") {
            do {
                var item = try plan(row[0])
                // Never assign hours of unrelated activity to an interrupted action.
                // Keep only measurements already journalled before shutdown.
                if !item.removed.isEmpty, let before = item.freeBefore {
                    var history = archive.actions()
                    if !history.contains(where:{ $0.id == item.actionID }) {
                        let gone = item.items.filter { item.removed.contains($0.path) }
                        let total = gone.reduce(Int64(0)) { $0 + $1.allocated }
                        history.append(ActionRecord(id:item.actionID,planID:item.id,
                            at:item.removalTimes?.values.max() ?? item.createdAt,title:item.title,
                            paths:item.removed,kind:"delete",open:true,freeBefore:before,freeAfter:item.freeAfter,
                            settledAt:item.settledAt,pathBefore:total,pathAfter:nil,failed:[dm("Vorgang unterbrochen")]))
                        try archive.save(history)
                    }
                }
                item.nextCheckAt = nil
                try persist(&item,"interrupted")
            } catch { try interrupt(row[0]) }
        }
        try run("UPDATE plans SET state='stale',revision=revision+1 WHERE state IN ('prepared','queued') AND rulesVersion<>?",[String(Advice.version)])
        try releaseClaims()
        try reconcileInterrupted(now:now)
        try run("UPDATE jobs SET state='interrupted',revision=revision+1 WHERE state='running'")
        try expire(now)
    }

    /// Only positive proof that the original is intact can release an uncertain
    /// claim. Absence, partial content and replacement never certify a deletion.
    func reconcileInterrupted(now: Int) throws {
        let until = Date().addingTimeInterval(4)
        for row in try rows("""
          SELECT DISTINCT p.id FROM plans p JOIN plan_claims c ON c.planID=p.id
          WHERE p.state IN ('partial','interrupted') ORDER BY p.createdAt DESC
          """) {
            guard Date() < until else { break }
            guard var p = try? plan(row[0]) else { continue }
            let before = p.unknown.count
            for item in p.items where p.unknown.contains(item.path) {
                guard Date() < until, !privateAgentPath(item.path),
                      DirectoryStamp.read(item.path) == item.stamp,
                      (try? TreeManifest.read(item.path,kind:item.kind,deadline:until)) == item.manifestDigest,
                      DirectoryStamp.read(item.path) == item.stamp else { continue }
                p.unknown.removeAll { $0 == item.path }
                p.refused.append(.init(path:item.path,code:"original_intact"))
            }
            if before != p.unknown.count {
                p.eventAt = now
                try persist(&p,p.state)
            }
        }
    }

    func interrupt(_ id: String) throws {
        try run("UPDATE plans SET state='interrupted',revision=revision+1 WHERE id=? AND state IN ('queued','checking','awaitingConfirmation','executing','settling')",[id])
    }

    func expire(_ now: Int) throws {
        try run("UPDATE plans SET state='expired',revision=revision+1 WHERE state IN ('prepared','queued') AND expiresAt<=?",[String(now)])
        try releaseClaims()
        try run("UPDATE jobs SET state='expired',revision=revision+1 WHERE state IN ('queued','running') AND deadline<=?",[String(now)])
    }

    func refresh(scanAt: Int, now: Int) throws -> String {
        try transaction {
            if let id = try scalar("SELECT id FROM jobs WHERE type='refresh' AND state IN ('queued','running') AND deadline>? AND payload=?",
                                   [String(now),String(scanAt)]) { return id }
            let id = randomID("j_")
            try run("INSERT INTO jobs VALUES(?,'refresh',?,?,?,'queued',?,?,0,NULL)",
                    [id,archiveID,digest([archiveID,String(getuid())]),String(scanAt),String(now),String(now+120)])
            return id
        }
    }

    func job(_ id: String, now: Int) throws -> AgentResponse {
        guard let row = try rows("SELECT state,deadline,result,type FROM jobs WHERE id=? AND archiveID=?",
                                 [id,archiveID]).first, let deadline = Int(row[1]) else {
            throw AgentError("job_missing",dm("Prüfauftrag nicht gefunden."))
        }
        let state = deadline <= now && ["queued","running"].contains(row[0]) ? "expired" : row[0]
        if AnalysisJob.kinds.contains(row[3]) {
            let result = try? JSONSerialization.jsonObject(with:Data(row[2].utf8)) as? JSONObject
            return AgentResponse(["jobID":id,"state":state,"type":row[3],"deadline":deadline,
                                  "final":!["queued","running"].contains(state),"result":nullable(result)])
        }
        return AgentResponse(["jobID":id,"state":state,"deadline":deadline,"evidenceAt":nullable(Int(row[2])),
                              "final":!["queued","running"].contains(state)])
    }
}

extension AgentError {
    static let requestConflict = AgentError("request_conflict",dm("Diese Anfrage-ID gehört bereits zu einer anderen Auswahl."),4)
    static let noApp = AgentError("app_unavailable",dm("DiskMoth läuft für dieses Archiv nicht."),3,"assistent --frisch --json")
}
