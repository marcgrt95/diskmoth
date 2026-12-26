import Foundation

struct PendingDialog: Codable, Equatable {
    let id, title, source: String
    let count, expiresAt: Int
    let estimate: Int64?
    static func list(_ db: AgentStore, now: Int) throws -> [PendingDialog] {
        try db.rows("SELECT id FROM plans WHERE state='queued' AND expiresAt>? ORDER BY createdAt,id LIMIT 10",[String(now)]).map { r in
            let p = try db.plan(r[0])
            return PendingDialog(id:p.id,title:p.title,source:p.source ?? (p.manual == true ? "App":dm("CLI oder MCP")),
                                 count:p.items.count,expiresAt:p.expiresAt,estimate:p.estimate)
        }
    }
}

struct DecisionPanel: Codable {
    let operation, query, payload: String
    var error: String?
    var serial: String = randomID("page_")
    var stamp: String?
    var busy = false
    var args: AgentRequest? { try? decoded(AgentRequest.self,query) }

    static func read(_ operation: Operation, _ args: AgentRequest, service: StorageService) throws -> Self {
        guard [.providers,.clones,.reviews,.areas,.resolution,.resolutions,.receipt].contains(operation) else { throw AgentError.invalid }
        let data = try service.decisionRequest(operation,args,local:true).data
        return DecisionPanel(operation:operation.rawValue,query:try encoded(args),
                             payload:String(decoding:try jsonBytes(data),as:UTF8.self))
    }

    static func perform(_ input: JSONObject, previous: DecisionPanel?, service: StorageService) throws -> Self {
        guard let command = input["operation"] as? String, let args = input["args"] as? JSONObject else { throw AgentError.invalid }
        if let op = Operation(rawValue:command), [.providers,.clones,.areas,.reviews,.resolutions,.resolution,.receipt].contains(op) {
            let a = try ToolRegistry.validate(op,args)
            return try read(op,a,service:service)
        }
        if command == "recheckClone" {
            guard let previous, previous.operation == "clones", previous.serial == input["serial"] as? String else { throw AgentError.conflict }
            try MergeRun.recover(AgentStore(service.archive.folder,write:true),archive:service.archive)
            return try read(.clones,AgentRequest(),service:service)
        }
        if command == "preflight" {
            let a = try ToolRegistry.validate(.preflight,args)
            var result = try service.preflight(a).data
            let db = try AgentStore(service.archive.folder)
            if let project = try a.session.map({ try db.session($0).projectID }) ?? a.project {
                let amount = try BuildShelf.limit(db)
                result["families"] = try db.rows("""
                    SELECT DISTINCT a.purpose,p.amount FROM artifacts a JOIN artifact_sources x ON a.id=x.artifactID
                    JOIN sessions s ON s.id=x.sessionID LEFT JOIN retention_policies p ON p.projectID=s.projectID AND p.purpose=a.purpose
                    WHERE a.kind='test-export' AND s.projectID=? AND a.replacedAt IS NULL ORDER BY a.purpose LIMIT 10
                    """,[project]).map { ["project":project,"purpose":$0[0],"amount":Int($0[1]) ?? amount] as JSONObject }
            }
            return DecisionPanel(operation:command,query:try encoded(a),payload:String(decoding:try jsonBytes(result),as:UTF8.self))
        }
        if command == "readProvider" || command == "photoReading" || command == "cancelReading" {
            guard previous?.operation == "providers", let key = previous?.args?.id, args["id"] as? String == key,
                  previous?.serial == input["serial"] as? String else { throw AgentError.conflict }
            if command == "readProvider" {
                _ = try service.perform(.refreshProvider,AgentRequest(requestID:randomID("ui_"),subjectID:key))
            } else {
                let db = try AgentStore(service.archive.folder,write:true)
                if command == "cancelReading" {
                    guard let action=args["action"] as? String,
                          try db.run("UPDATE provider_steps SET state='unverified',reason='cancelled',checkedAt=?,revision=revision+1 WHERE actionID=? AND subjectKey=? AND state='waiting'",[String(service.clock()),action,key])>0 else { throw AgentError.conflict }
                } else {
                    try ProviderRegistry.lightroom(db,key:key,cache:args["cache"] as? Int64,limit:args["limit"] as? Int64,
                    expected:args["expected"] as? Int64,prior:args["action"] as? String,now:service.clock(),
                    free:service.capacityReading(),reopened:args["reopened"] as? Bool == true)
                }
            }
            return try read(.providers,AgentRequest(id:key),service:service)
        }
        if command == "resolve" {
            var params = args
            params["requestID"] = randomID("app_")
            let a = try ToolRegistry.validate(.resolve,params)
            let result = try service.perform(.resolve,a).data
            return try read(.resolution,AgentRequest(id:result["resolutionID"] as? String,focus:"ready"),service:service)
        }
        guard let previous, input["serial"] as? String == previous.serial,
              let data = try JSONSerialization.jsonObject(with:Data(previous.payload.utf8)) as? JSONObject else { throw AgentError.conflict }
        let db = try AgentStore(service.archive.folder,write:true)
        if command == "approve" {
            guard previous.operation == "reviews", let selected = args["ids"] as? [String], !selected.isEmpty,
                  let rows = data["items"] as? [JSONObject], Set(selected).count == selected.count,
                  selected.count <= rows.count else { throw AgentError.invalid }
            let chosen = rows.filter { selected.contains($0["caseID"] as? String ?? "") && $0["canReview"] as? Bool == true }
            guard chosen.count == selected.count else { throw AgentError.conflict }
            var changed = false
            for item in chosen {
                guard let id = item["caseID"] as? String, let binding = item["binding"] as? String else { throw AgentError.invalid }
                do { try ReviewQueue.complete(db,id:id,binding:binding,now:service.clock()) }
                catch { changed = true }
            }
            var report = try read(.reviews,AgentRequest(state:"pending"),service:service)
            report.error = changed ? dm("Geänderte Fälle bleiben gesperrt. Prüfe sie erneut."):dm("DiskMoth hat die Abnahme gespeichert und prüft die Belege vor der Auswahl erneut.")
            return report
        }
        guard previous.operation == "resolution", let id = data["resolutionID"] as? String, let rev = data["revision"] as? Int else { throw AgentError.invalid }
        if command == "close" {
            try db.closeResolution(id,revision:rev,now:service.clock())
            return try read(.resolutions,AgentRequest(),service:service)
        }
        if command == "continue" {
            _ = try service.perform(.resumeResolution,AgentRequest(requestID:randomID("app_"),id:id,revision:rev))
        } else if command == "prepare" {
            guard let selected = args["ids"] as? [String], let snapshot = data["snapshot"] as? String,
                  let list = data["items"] as? [JSONObject], !selected.isEmpty,
                  Set(selected).count == selected.count,
                  Set(selected).isSubset(of:Set(list.compactMap { $0["candidateId"] as? String })) else { throw AgentError.invalid }
            let plan = try service.prepare(AgentRequest(candidates:selected,snapshot:snapshot,requestID:randomID("app_"),
                revision:rev,resolution:id),store:db,manualID:randomID("p_"),title:dm("Auswahl zum Speicherziel"))
            guard !plan.final else { throw AgentError.conflict }
            _ = try db.queue(plan.id,now:service.clock())
        } else { throw AgentError.invalid }
        return try read(.resolution,AgentRequest(id:id,focus:"ready"),service:service)
    }
}
