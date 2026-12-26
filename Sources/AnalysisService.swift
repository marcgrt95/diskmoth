import Foundation

extension StorageService {
    func analyze(_ op: Operation, _ args: AgentRequest, channel: SessionChannel) throws -> AgentResponse {
        let now = clock()
        if op == .investigate {
            guard let start = args.from, let end = args.to, start < end, end <= now else { throw AgentError.invalid }
            var data = LossAnalysis.report(from:start,to:end,now:now,archive:archive,currentFree:capacityReading)
            if let db = try? AgentStore(archive.folder) { data["incidentIDs"] = try db.incidentIDs(start,end) }
            if args.fresh == true {
                do {
                    let job = try AnalysisJob.enqueue(op,args:args,view:view(),channel:channel)
                    data["jobID"] = job["jobID"]
                    data["next"] = "job"
                } catch let error as AgentError where error.code == "busy" {
                    data["next"] = "status"
                    return AgentResponse(data,warnings:["analysis_busy"])
                }
            }
            return AgentResponse(data)
        }
        if op == .cancel {
            guard let id = args.id else { throw AgentError.invalid }
            return try AnalysisJob.cancel(id,db:AgentStore(archive.folder,write:true),channel:channel,now:now)
        }
        if op == .duplicates && args.refresh == true {
            return try AgentResponse(AnalysisJob.enqueue(op,args:args,view:view(),channel:channel))
        }
        guard let name = args.project else { throw AgentError.invalid }
        let db: AgentStore?
        do { db = try AgentStore(archive.folder) }
        catch let e as AgentError where e.code == "notInitialized" { db = nil }
        let project = try op == .duplicates ? db?.analysisProject(name,scan:archive.latest()) : db?.projectID(name)
        var data: JSONObject = ["projectID":nullable(project)]
        var warnings = [String]()
        if project == nil { warnings.append("project_unknown") }
        switch op {
        case .forecast:
            guard let task = args.task, let variant = args.variant else { throw AgentError.invalid }
            var runs = [BuildRun]()
            if let db, let project { runs = try BuildRun.read(db,project:project,now:now) }
            let forecast = BuildForecast(runs,task:task,variant:variant)
            if let db, let project { data["models"] = try db.models(project:project,task:task,variant:variant,now:now) }
            data.merge(forecast.report(free:capacityReading(),target:archive.settings().target)) { _,new in new }
            data["task"] = task; data["variant"] = variant
        case .outcomes:
            guard let kind = args.kind else { throw AgentError.invalid }
            var samples = [RetentionAnalysis.Sample]()
            if let db, let project { samples = try RetentionAnalysis.read(db,now:now,project:project,kind:kind) }
            data["kind"] = kind
            data["items"] = RetentionAnalysis.windows.map { h,_ in
                RetentionAnalysis.Stats(samples:samples.filter { $0.horizon == h }).report(h)
            }
            data["total"] = 3; data["nextPage"] = NSNull()
            data["source"] = "90d, measured checkpoints, APFS private estimated, unknown costs null"
        case .duplicates:
            guard let db, let project, let index = try db.duplicateReport(project,now:now) else {
                if args.page != nil { throw AgentError.conflict }
                return AgentResponse(["state":"not_indexed","total":0,"items":[],"nextPage":NSNull()],warnings:warnings)
            }
            data.merge(index.summary) { _,new in new }
            let binding = digest([project,try encoded(index)])
            let items = try page(index.groups,request:args,binding:binding,token:LocalToken(db.secret)) { $0.data }
            data.merge(items) { _,new in new }
            if index.scanAt != archive.scans().last { warnings.append("index_predates_scan") }
        case .prevent:
            var findings = [Prevention.Finding](), locations = [Prevention.Location]()
            if let db, let project {
                findings = try Prevention.find(db,project:project,now:now)
                if args.inspectConfig == true && !findings.isEmpty {
                    locations = try Prevention.inspect(db,project:project,paths:Array(findings.flatMap(\.paths).prefix(60)))
                    if locations.isEmpty { warnings.append("no_config_reference") }
                }
            }
            let all = findings.map { $0.report(project ?? "",locations:locations,inspected:args.inspectConfig == true) }
            let binding = digest([project ?? "unknown",String(decoding:try jsonBytes(all),as:UTF8.self)])
            var query = args
            query.limit = min(3,args.limit ?? 3)
            let token = LocalToken(db?.secret ?? binding)
            let entries = try page(all,request:query,binding:binding,token:token) { $0 }
            data.merge(entries) { _,new in new }
            if findings.isEmpty { warnings.append("insufficient_evidence") }
        default: throw AgentError.invalid
        }
        return AgentResponse(data,warnings:warnings)
    }
}
