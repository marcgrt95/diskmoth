import Foundation

extension AgentStore {
    func releaseClaims() throws {
        try run("""
          DELETE FROM plan_claims WHERE planID IN
          (SELECT id FROM plans WHERE state IN ('cancelled','expired','completed','stale','failed'))
          """)
    }

    /// This runs in the same transaction as the journal. Never infer success from a
    /// missing path after an interruption.
    func actionEvent(_ p: PreparedPlan,_ item: PreparedPlan.Item,_ state: String,_ at: Int, reason: String? = nil) throws {
        try run("""
          INSERT OR IGNORE INTO action_events(actionID,seq,planID,resolutionID,candidateID,pathKey,generation,kind,state,at,reason,evidenceDigest)
          SELECT ?,coalesce(max(seq),0)+1,?,?,?,?,?,?,?,?,?,? FROM action_events WHERE actionID=?
          """,[p.actionID,p.id,p.resolutionID,item.candidateID,digest([archiveID,item.path]),item.objectGeneration ?? item.manifestDigest,
               item.kind,state,String(at),reason,item.manifestDigest,p.actionID])
    }

    func reading(_ action: String, phase: String, at: Int, free: Int64?, scheduled: Int? = nil) throws {
        let volume = Resolution.volume
        let first = try scalar("SELECT containerID FROM action_readings WHERE actionID=? AND phase='before'",[action])
        let comparable = volume != nil && (first == nil || first == volume)
        let actual = comparable ? free:nil
        let due = scheduled ?? at
        try run("INSERT OR IGNORE INTO action_readings VALUES(?,?,?,?,?,?,?,?)",
                [action,phase,String(due),String(at),volume,actual.map(String.init),
                 actual == nil ? "unknown":at > due+10 ? "late":"measured",
                 volume == nil || free == nil ? "measurement_missing":!comparable ? "container_changed":nil])
    }

    func journal(_ p: PreparedPlan, from previous: String, at now: Int) throws {
        if p.state == "executing" && previous != "executing" {
            try reading(p.actionID,phase:"before",at:now,free:p.freeBefore)
        }
        if p.state == "settling" || previous == "settling" && p.state != "interrupted" {
            let phase = previous == "executing" ? "after":p.final ? "short":"first"
            let due = try scalar("SELECT observedAt FROM action_readings WHERE actionID=? AND phase='after'",[p.actionID]).flatMap(Int.init)
            try reading(p.actionID,phase:phase,at:now,free:p.freeAfter,scheduled:due.map { $0+(p.final ? 29:4) })
        }
        for item in p.items {
            let path = item.path
            if p.state == "awaitingConfirmation" { try actionEvent(p,item,"offered",now) }
            if p.state == "cancelled" { try actionEvent(p,item,previous == "awaitingConfirmation" ? "declined":"cancelled",now) }
            if p.state == "executing" && previous == "awaitingConfirmation" { try actionEvent(p,item,"confirmed",now) }
            if p.unknown.contains(path) {
                try actionEvent(p,item,"started",now)
                if p.state != "executing" { try actionEvent(p,item,"unknown",now,reason:"interrupted_or_partial") }
            } else if let problem = p.refused.first(where:{ $0.path == path }) {
                try actionEvent(p,item,"refused",now,reason:problem.code)
            } else if p.removed.contains(path) {
                try actionEvent(p,item,"removed",p.removalTimes?[path] ?? now)
                if p.recreated?.contains(path) == true { try actionEvent(p,item,"returned",now,reason:"new_generation") }
                try run("UPDATE review_cases SET state='removed' WHERE path=? AND manifestDigest=?",[path,item.manifestDigest])
            } else if p.state == "interrupted" {
                try actionEvent(p,item,"refused",now,reason:"interrupted_before_start")
            }
            if p.final, let id = p.resolutionID {
                let reason = p.unknown.contains(path) ? "unknown":p.removed.contains(path) ? "removed":
                    p.refused.first(where:{ $0.path == path })?.code ?? p.state
                try run("UPDATE resolution_items SET selected=0,stage='blocked',reason=?,nextTrigger='inventory_change' WHERE resolutionID=? AND candidateID=?",
                        [reason,id,item.candidateID])
            }
            if p.final && !p.unknown.contains(path) {
                try run("DELETE FROM plan_claims WHERE planID=? AND path=?",[p.id,path])
                if p.removed.contains(path) {
                    let key = SearchHistory.key(self,path,item.kind)
                    try run("""
                      UPDATE search_checks SET outcome='removed',nextTrigger='inventory_change'
                      WHERE rowid=(SELECT max(rowid) FROM search_checks WHERE areaID=?)
                      """,[key])
                }
            }
        }
        if let id = p.resolutionID, (p.final || ["executing","settling"].contains(p.state)) {
            let reached = p.final && p.state != "interrupted" && p.settledAt != nil
                && (try? target(id)).map { $0.container == Resolution.volume && (p.freeAfter ?? -1) >= $0.target } == true
            let state = reached ? "reached":p.final ? "paused":p.state == "settling" ? "measuring":"executing"
            if p.state != previous {
                try run("""
                  UPDATE resolutions SET state=?,revision=revision+1,reason=?,nextCheckAt=?,expiresAt=? WHERE id=?
                  """,[state,reached ? "target_reached":p.final ? "resume_available":state,p.nextCheckAt.map(String.init),String(now+604800),id])
                try run("UPDATE resolution_items SET selected=0 WHERE resolutionID=?",[id])
            }
        }
    }

    func followUp(now: Int, free: () -> Int64?) throws {
        try MergeRun.followUp(self,now:now)
        let rows = try rows("""
          SELECT a.actionID,a.observedAt FROM action_readings a WHERE phase IN ('after','external') AND observedAt<=?
          AND NOT EXISTS (SELECT 1 FROM action_readings b WHERE b.actionID=a.actionID AND b.phase='five_minutes')
          LIMIT 20
          """,[String(now-300)])
        for r in rows { try reading(r[0],phase:"five_minutes",at:now,free:free(),scheduled:(Int(r[1]) ?? now)+300) }
        let due = try self.rows("""
          SELECT p.id,o.path,o.candidateID FROM outcomes o JOIN plans p ON p.actionID=o.actionID
          WHERE o.removedAt>=? AND NOT EXISTS (SELECT 1 FROM action_events e WHERE e.actionID=o.actionID
          AND e.candidateID=o.candidateID AND e.state='returned') ORDER BY o.removedAt DESC LIMIT 100
          """,[String(now-8*86400)])
        for row in due {
            guard let p = try? plan(row[0]), let item = p.items.first(where:{ $0.candidateID==row[2] }),
                  let original = item.objectGeneration, !privateAgentPath(row[1]),
                  let current = ArtifactStamp.read(row[1]), current.generation != original else { continue }
            let writers = try scalar("""
              SELECT t.stepID FROM output_traces t WHERE t.pathKey=? AND t.firstAt>=? AND t.lastAt<=?
              AND t.relation='exact' AND t.conflict IS NULL ORDER BY t.lastAt LIMIT 1
              """,[digest([archiveID,row[1]]),String(p.removalTimes?[row[1]] ?? now),String(now)])
            try actionEvent(p,item,"returned",now,reason:writers.map { "step_"+$0 } ?? "new_generation")
        }
    }

    // External steps are observations only. They never mint a plan, candidate or permission.
    func external(_ record: ActionRecord) throws {
        guard record.kind == "extern", record.planID == nil else { throw AgentError.invalid }
        try transaction {
            try reading(record.id,phase:"before",at:record.at,free:record.freeBefore)
            guard let at = record.settledAt else { return }
            try reading(record.id,phase:"external",at:at,free:record.freeAfter)
            let verified = record.pathBefore.flatMap { before in record.pathAfter.map { $0 < before } } == true
            for (i,state) in ["external_reported","external_verified"].enumerated() where i == 0 || verified {
                try run("""
                  INSERT OR IGNORE INTO action_events(actionID,seq,candidateID,kind,state,at,reason)
                  VALUES(?,?,?,'extern',?,?,?)
                  """,[record.id,String(i+1),record.id,state,String(at),i == 0 ? "user_report":"path_decreased"])
            }
        }
    }

    private func externalReceipt(_ id: String, _ a: AgentRequest) throws -> JSONObject {
        let events = try rows("SELECT state,at,reason FROM action_events WHERE actionID=? AND kind='extern' ORDER BY seq",[id])
        guard let last = events.last, let at = Int(last[1]) else { throw AgentError.invalid }
        let points = try rows("SELECT phase,observedAt,freeBytes,quality FROM action_readings WHERE actionID=? ORDER BY observedAt,rowid",[id])
        let first = points.first.flatMap { Int($0[1]) } ?? at
        let net = points.first.flatMap { Int64($0[2]) }.flatMap { base in
            points.last.flatMap { Int64($0[2]) }.map { $0-base }
        }
        let lastReading = points.last.flatMap { Int($0[1]) } ?? at
        let delta = points.first.flatMap { Int64($0[2]) }.flatMap { base in
            points.first(where:{ $0[0]=="external" }).flatMap { Int64($0[2]) }.map { $0-base }
        }
        let ids = try incidentIDs(first,max(first+1,lastReading))
        let fields: JSONObject = ["actionID":id,"freeDeltaBytes":nullable(delta),"netFreeDeltaBytes":nullable(net),
            "returned":NSNull(),"followUpState":"external","incidentIDs":Array(ids.prefix(3)),"lastReadingAt":lastReading]
        var report = fields
        report["decision"] = Decision.make(id,at,last[0],last[2],last[0]=="external_verified" ?
            dm("Die Daten belegen jetzt weniger Platz."):dm("Die App hat den externen Schritt erfasst. Ob sich am Pfad etwas geändert hat, ist noch offen."),
            fields,next:ids.first.flatMap { Decision.read(.incidents,["id":$0]) })
        report["readings"] = points.map { r -> JSONObject in
            ["phase":r[0],"at":nullable(Int(r[1])),"freeBytes":nullable(Int64(r[2])),"quality":r[3]]
        }
        let parts = try page(events,request:a,binding:digest([archiveID,id]+events.flatMap { $0 }),token:LocalToken(secret)) {
            ["kind":"extern","state":$0[0],"at":nullable(Int($0[1])),"reason":$0[2]]
        }
        report.merge(parts){ _,b in b }
        return report
    }

    private func mergeReceipt(_ id: String) throws -> JSONObject {
        guard let result = try MergeReport.last(self,action:id) else { throw AgentError.invalid }
        let readings = try rows("SELECT phase,observedAt,freeBytes,quality FROM action_readings WHERE actionID=? ORDER BY observedAt,rowid",[id])
        let count = result["count"] as? Int ?? 0
        var data = result
        data["decision"] = Decision.make(id,result["at"] as? Int,result["state"] as? String ?? "unknown",
            result["privateLater"] is NSNull ? "observing":"complete",
            count == 1 ? dm("Eine Datei teilt sich jetzt ihre Blöcke. Kein Pfad wurde entfernt."):
                dm("\(count) Dateien teilen sich jetzt ihre Blöcke. Kein Pfad wurde entfernt."),result)
        data["readings"] = readings.map { ["phase":$0[0],"at":nullable(Int($0[1])),"freeBytes":nullable(Int64($0[2])),"quality":$0[3]] as JSONObject }
        return data
    }

    func receipt(_ a: AgentRequest,now: Int,local: Bool = false) throws -> JSONObject {
        guard let id = a.id else { throw AgentError.invalid }
        if id.hasPrefix("photo_") { return try providerReceipt(id) }
        if id.hasPrefix("merge_") { return try mergeReceipt(id) }
        guard let key = try scalar("SELECT id FROM plans WHERE actionID=?",[id]) else { return try externalReceipt(id,a) }
        let p = try plan(key)
        let readings = try rows("SELECT phase,scheduledAt,observedAt,freeBytes,quality,reason FROM action_readings WHERE actionID=? ORDER BY observedAt,rowid",[id])
        let events = try rows("SELECT candidateID,state,at,reason FROM action_events WHERE actionID=? ORDER BY seq",[id])
        let samples = try rows("SELECT candidateID,horizon,observedAt,state,quality FROM observations WHERE actionID=? ORDER BY horizon",[id])
        let first = readings.first.flatMap { Int($0[2]) } ?? p.createdAt
        let last = readings.last.flatMap { Int($0[2]) }
        let change = p.freeBefore.flatMap { initial in p.freeAfter.map { $0-initial } }
        let returned = events.contains { $0[1] == "returned" } || samples.contains { $0[3] == "returned" && $0[4] == "measured" }
        let complete = !p.removed.isEmpty && samples.filter { $0[4]=="measured" && $0[1]=="604800" }.count == p.removed.count
        let upcoming = p.items.compactMap { item -> Int? in
            guard let removed = p.removalTimes?[item.path] else { return nil }
            return RetentionAnalysis.windows.compactMap { horizon,slack -> Int? in
                guard !samples.contains(where:{ $0[0] == item.candidateID && $0[1] == String(horizon) }),
                      removed+horizon+slack >= now else { return nil }
                return removed+horizon
            }.min()
        }.min()
        let five = readings.contains { $0[0]=="five_minutes" } ? nil:readings.first(where:{ $0[0]=="after" }).flatMap { Int($0[2]) }.map { $0+300 }
        let next = [p.nextCheckAt,five,upcoming].compactMap { $0 }.min()
        let ids = try incidentIDs(first,max(first+1,last ?? first+1))
        let follow = !p.unknown.isEmpty ? "unknown":next != nil ? "observing":complete || p.removed.isEmpty ? "complete":"incomplete"
        let net = readings.first.flatMap { Int64($0[3]) }.flatMap { base in
            readings.count > 1 ? readings.last.flatMap { Int64($0[3]) }.map { $0-base }:nil
        }
        let fields: JSONObject = ["actionID":id,"planID":p.id,"freeDeltaBytes":nullable(change),
            "netFreeDeltaBytes":nullable(net),
            "returned":nullable(returned ? true:complete ? false:nil),"followUpState":follow,
            "lastReadingAt":nullable(last),"incidentIDs":Array(ids.prefix(3)),"nextCheckAt":nullable(next)]
        var report = fields
        report["decision"] = Decision.make(id,last,p.state,follow,
            returned ? dm("Eine neue Generation wurde beobachtet."):dm("Die Messung gilt für den gesamten Container."),
            fields,next:ids.first.flatMap { Decision.read(.incidents,["id":$0]) },check:next)
        report["readings"] = readings.map { r -> JSONObject in
            ["phase":r[0],"scheduledAt":nullable(Int(r[1])),"at":nullable(Int(r[2])),"freeBytes":nullable(Int64(r[3])),
             "quality":r[4],"reason":r[5]]
        }
        let part = try page(p.items,request:a,binding:digest([archiveID,id,String(p.revision)]+events.flatMap { $0 }+samples.flatMap { $0 }),
                            token:LocalToken(secret)) { item in
            let steps = events.filter { $0[0] == item.candidateID }
            let status = steps.last(where:{ $0[1] != "returned" })
            var row: JSONObject = ["candidateId":item.candidateID,"kind":item.kind,"state":status?[1] ?? p.state,
                "reason":status?[3] ?? "","returnedAt":nullable(steps.first(where:{ $0[1]=="returned" }).flatMap { Int($0[2]) }),
                "events":steps.map { ["state":$0[1],"at":nullable(Int($0[2])),"reason":$0[3]] as JSONObject },
                "observations":samples.filter { $0[0]==item.candidateID }.map {
                    ["horizon":nullable(Int($0[1])),"at":nullable(Int($0[2])),"state":$0[3],"quality":$0[4]] as JSONObject }]
            if local { row["path"] = item.path }
            return row
        }
        report.merge(part){ _,b in b }
        return report
    }
}
