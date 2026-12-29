import Foundation

@main
struct ScenarioTests {
    static func main() throws {
        guard let location = Archive.testLocation, location.path.hasPrefix("/private/tmp/diskmoth-fixtures.") else { fatalError() }
        let release = CommandLine.arguments[1]
        var gate = SamplePathCheck()
        for parent in ["review","review/x","review/Library","review/MobileSync","review/.aws","review/片","review/test.mp4"] {
            for leaf in ["file-42.txt","out","a.MOV","messages","backup","keychains","test","VOICES",".env","../bad","/tmp","bad\\nname","Ä.jpg","a/.git/x","a.png"] {
                let path = "/test/" + parent + "/" + leaf
                precondition(gate.allows(path) == (validAgentPath(path) && !privateAgentPath(path)))
            }
        }
        let archive = try Archive()
        let db = try AgentStore(archive.folder,write:true)
        let fixtures = URL(fileURLWithPath:"Tests/Scenarios")
        let reports = URL(fileURLWithPath:".build/scenarios",isDirectory:true)
        try FileManager.default.createDirectory(at:reports,withIntermediateDirectories:true)
        var count = 0
        for url in try FileManager.default.contentsOfDirectory(at:fixtures,includingPropertiesForKeys:nil).sorted(by:{ $0.path < $1.path }) where url.pathExtension == "json" {
            let item = try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as! JSONObject
            guard Set(item.keys) == ["id","start","events","expect","sinceRelease","schema"],
                  item["schema"] as? Int == 1, let since = item["sinceRelease"] as? String,
                  ["3.0","3.1","3.2","3.3","4.0"].contains(since), let id = item["id"] as? String,
                  id == url.deletingPathExtension().lastPathComponent else { fatalError(url.path) }
            if since > release { continue }
            FileHandle.standardError.write(Data((id+"\n").utf8))
            let began = DispatchTime.now().uptimeNanoseconds
            let report = reports.appendingPathComponent(id+".json")
            let expected = item["expect"]!
            // A crash leaves a failure on disk instead of the previous run's green report.
            let incomplete: JSONObject = ["id":id,"expected":expected,"actual":NSNull(),"error":"interrupted"]
            try jsonBytes(incomplete).write(to:report,options:.atomic)
            let start = item["start"] as! Int
            let events = item["events"] as! [JSONObject]
            var at = start, points = [LossEpisode.Point](), roots = [String:[Int64]](), signals = [String]()
            let service = StorageService(archive:archive,clock:{at},capacityReading:{points.last?.free})
            var gap = false, paths = [LossEpisode.Root]()
            for event in events {
                guard Set(event.keys).isSubset(of:["s","kind","key","bytes"]),
                      let offset = event["s"] as? Int, start+offset >= at, let kind = event["kind"] as? String else { fatalError(id) }
                at = start+offset
                let key = event["key"] as? String ?? ""
                switch kind {
                case "capacity":
                    let point = LossEpisode.Point(at:at,free:event["bytes"] as! Int64)
                    if id != "parallel" {
                        try db.observeLoss(points:points,end:point,last:nil,gap:gap,container:"test",boot:id)
                    }
                    points.append(point)
                case "path","root":
                    let n = event["bytes"] as! Int64
                    paths.append(.init(path:scanRoot+"/"+key,before:gap ? nil:roots[key]?.last,after:n))
                    roots[key,default:[]].append(n)
                case "probe","access": gap = true
                case "hook","crash","restart","git","process","approval","policy","removal","scan":
                    signals.append(key)
                    if let n = event["bytes"] as? Int64 { roots[key] = [n] }
                default: fatalError("Unbekanntes Ereignis \(kind)")
                }
            }
            var actual = JSONObject()
            switch id {
            case "cache-cleared-other-growth":
                let ids = try db.incidentIDs(start,at)
                let decision = try service.perform(.incidents,AgentRequest(id:ids.first)).data["decision"] as! JSONObject
                precondition(decision["freeLossBytes"] as? Int64 == 4_850_000_000)
                actual = LossEpisode.followUp(start:points.first!,end:points.last!,clearedPath:paths.first!.path,
                    observations:paths,decision:decision)
                actual["incidentCount"] = ids.count
                if release >= "3.1" {
                    var event = ActionRecord(id:"ext_demo",at:start,title:"Probe",paths:[paths.first!.path],
                        kind:"extern",open:true,freeBefore:points[0].free,freeAfter:points[1].free,
                        settledAt:points[1].at,pathBefore:paths[0].after,pathAfter:0)
                    try db.external(event)
                    try db.followUp(now:start+305,free:{ points.last!.free })
                    let receipt = try db.receipt(AgentRequest(id:event.id),now:at)
                    precondition(receipt["incidentIDs"] as? [String] == ids)
                    precondition(receipt["netFreeDeltaBytes"] as? Int64 == -2_350_000_000)
                    precondition(receipt["freeDeltaBytes"] as? Int64 == 2_500_000_000)
                    let states = (receipt["items"] as! [JSONObject]).map { $0["state"] as! String }
                    precondition(states == ["external_reported"])
                    event.id = "ext_verified"
                    event.pathBefore = gb
                    try db.external(event)
                    let verified = try db.receipt(AgentRequest(id:event.id),now:at)
                    precondition((verified["items"] as! [JSONObject]).count == 2)
                }
                var control = paths
                control.append(.init(path:paths.first!.path,before:0,after:gb))
                let positive = LossEpisode.followUp(start:points.first!,end:points.last!,clearedPath:paths.first!.path,
                    observations:control,decision:decision)
                precondition(positive["returned"] as? Bool == true)
            case "lost-events":
                try db.lossInterval(from:points.first!,to:points.last!,roots:paths,basis:"probe",visible:nil,other:nil,gap:gap,complete:false)
                let id = try db.scalar("SELECT id FROM loss_episodes WHERE bootID='lost-events'")!
                let response = try service.perform(.incidents,AgentRequest(id:id,focus:"paths")).data
                let decision = response["decision"] as! JSONObject
                let first = (response["items"] as! [JSONObject])[0]
                actual = ["before":first["beforeBytes"]!,"pendingFreeLossBytes":decision["pendingFreeLossBytes"]!,"reason":decision["reasonCode"]!]
            case "parallel":
                var free = points.first!.free
                var latest = false
                at = start
                let measure = StorageService(archive:archive,clock:{at},capacityReading:{free})
                measure.testMeasurement = { paths in
                    var values = [String:RunMeasurement.Value]()
                    for path in paths {
                        let name = (path as NSString).lastPathComponent
                        let bytes = roots[name]!
                        values[path] = .init(state:"present",bytes:latest ? bytes.last!:bytes.first!,identity:name)
                    }
                    return values
                }
                var runs = [SessionRecord]()
                for name in ["a","b"] {
                    let root = scanRoot+"/Documents/Code-Projekte/"+name
                    let args = AgentRequest(requestID:name,client:"codex",root:root,task:"test",variant:"debug")
                    runs.append(try measure.startSession(args,db:db,proof:randomID(""),paths:[root+"/"+name,root+"/shared"]))
                }
                at += 5
                free = points.last!.free
                latest = true
                try db.sampleActive(free:free,at:at)
                try db.sampleWindows(at:at,service:measure)
                at += 5
                for run in runs { _ = try measure.finishSession(run,db:db,outcome:"succeeded") }
                let response = try measure.perform(.run,AgentRequest(id:runs[0].runID))
                let report = response.data["decision"] as! JSONObject
                for k in ["localDeltaBytes","peerDeltaBytes","sharedBytes","containerPeakBytes"] { actual[k] = report[k] }
            case "delivery":
                let root = scanRoot+"/Documents/Code-Projekte/demo"
                let e = HookDelivery(eventID:"one",client:"codex",turnKey:"one",phase:"begin",root:root,task:"coding",
                    variant:"unknown",outcome:"open",hookVersion:"3.0",toolKey:nil,seq:1,occurredAt:start,partial:false,ambiguous:false,objects:[])
                let owner = randomID("")
                let args = AgentRequest(requestID:e.requestID,client:"codex",root:root,task:"coding")
                var session: SessionRecord?, proof: String? = owner
                for event in signals {
                    switch event {
                    case "begin":
                        let state = try e.record(db,action:"receive",proof:proof,now:at)
                        if state == "start" {
                            session = try service.startSession(args,db:db,proof:owner,paths:[root])
                            _ = try e.record(db,action:"attach",proof:proof,now:at)
                        } else { precondition(state == "failed") }
                    case "before_ack": proof = nil
                    case "end": _ = try service.finishSession(session!,db:db,outcome:"cancelled")
                    case "late":
                        let result = try e.record(db,action:"receive",proof:nil,now:at)
                        precondition(result == "failed")
                    default: fatalError()
                    }
                }
                let row = try db.rows("SELECT count(*),count(DISTINCT ownerDigest) FROM sessions WHERE requestID=?",[e.requestID])[0]
                actual = ["runs":Int(row[0])!,"owners":Int(row[1])!]
            case "restart":
                let root = scanRoot+"/Documents/Code-Projekte/restart"
                let args = AgentRequest(requestID:"restart",client:"codex",root:root,task:"test")
                let session = try service.startSession(args,db:db,proof:randomID(""),paths:[root])
                guard signals == ["boot","reused","dirty"] else { fatalError() }
                try Data("changed".utf8).write(to:URL(fileURLWithPath:root+"/dirty"))
                at += 400
                let active = Activity(processListRead:true,openFilesRead:true)
                let quiet = SessionGuard.quiet(session,now:at,activity:active,quietFor:400,period:1,db:db,processGone:{_ in true})
                try SessionGuard.observe(session,service:service,db:db,quiet:quiet,uptime:400)
                let locks = try SessionGuard.locks(db,now:at)
                actual = ["blocked":!quiet && locks.contains(where:{ $0.code == "session_uncertain" && $0.covers(root) })]
                let first = try db.session(session.id)
                let matches = try SessionIdentity.matches(first,db:db,boot:session.heartbeat+10)
                precondition(matches)
                guard let status = Workspace.git(root,["status","--porcelain"]),status.contains("dirty") else { fatalError() }
                try FileManager.default.removeItem(atPath:root+"/dirty")
                let clear = SessionGuard.quiet(first,now:at,activity:active,quietFor:400,period:1,db:db,processGone:{_ in true})
                precondition(clear)
                try SessionGuard.observe(first,service:service,db:db,quiet:clear,uptime:410)
                at += 61
                try SessionGuard.observe(db.session(first.id),service:service,db:db,quiet:clear,uptime:471)
                let ended = try db.session(first.id)
                precondition(ended.state == "abandoned")
                try Data("changed".utf8).write(to:URL(fileURLWithPath:root+"/dirty"))
            case "target-budget":
                let free = roots["free"]![0], growth = roots["growth"]![0]
                let choice = Resolution.select([.init(id:"one",path:"/one",bytes:roots["checked"]![0],rank:1),
                    .init(id:"two",path:"/one/child",bytes:roots["allocated"]![0],rank:1)],need:30*gb)
                let target = checkedSum([free,30*gb])!
                let first = Resolution.balance(target:target,free:free,checked:choice[0].bytes)
                let later = Resolution.balance(target:target,free:free-growth,checked:choice[0].bytes)
                precondition(choice.count == 1 && Resolution.balance(target:target,free:nil,checked:0).missing == nil)
                actual = ["target":target,"afterChecked":first.remaining!,"missingAfterGrowth":later.missing!]
            case "reviews-pages":
                let n = Int(roots["pending"]![0])
                for i in 0..<n {
                    let key = i == 0 ? "A_first":"row_\(i)"
                    try db.run("""
                      INSERT INTO artifacts(id,canonicalPath,generation,kind,purpose,reviewState,lastSeen,retain)
                      VALUES(?,?,?,'test-log','pageDemo','pending',?,'until-review')
                      """,[key,scanRoot+"/page/"+key,key,String(at+i)])
                }
                var seen = [String](), cursor: String?, total = 0
                repeat {
                    let data = try ReviewQueue.report(db,AgentRequest(page:cursor,limit:10,state:"pending"))
                    total = data["total"] as! Int
                    seen += (data["items"] as! [JSONObject]).map { $0["caseID"] as! String }
                    cursor = data["nextPage"] as? String
                    precondition(seen.count <= n)
                } while cursor != nil
                actual = ["total":total,"oldest":seen.first!,"seen":Set(seen).count]
                try db.run("DELETE FROM artifacts WHERE purpose='pageDemo'")
            case "mixed-run":
                let root = scanRoot+"/Documents/Code-Projekte/"+signals[0]
                let ws = try Workspace(root,archiveID:db.archiveID)
                let prefix = "TAP version 13\n# source: test.sh\n# commit: "+ws.head+"\n"
                for tail in ["ok 1\n1..2\n","ok 1\n# screenshot: test-nofile.png\n1..1\n","ok 1\n1..1\nnotes\n"] {
                    precondition(!LegacyRunInspector.matches(prefix+tail,producer:"test.sh",head:ws.head,images:[]))
                }
                precondition(LegacyRunInspector.matches(prefix+"# screenshot: test-demo.png\nok 1\n1..1\n",
                    producer:"test.sh",head:ws.head,images:["test-demo.png"]))
                let run = root+"/review/run", good = run+"/good", video = root+"/review/"+signals[1]
                for path in [good,video] { try FileManager.default.createDirectory(atPath:path,withIntermediateDirectories:true) }
                let report = URL(fileURLWithPath:run+"/"+signals[2]+".md"), film = URL(fileURLWithPath:video+"/Original.mov")
                let log = URL(fileURLWithPath:good+"/test.log")
                let sample = Data("fixture".utf8)
                for url in [report,film] { try sample.write(to:url) }
                try Data("TAP version 13\n# source: test.sh\n# commit: \(ws.head)\nok 1 - suite\n1..1\n".utf8).write(to:log)
                var scan = try inventory(ScanOptions(root:scanRoot))
                scan.entries = [root+"/review"].map { Entry(path:$0,bytes:gb,newBytes:0,group:"test",kind:"dir") }
                try LegacyRunInspector.discover(scan,db:db,now:at)
                let cases = try ReviewQueue.cases(db).filter { $0.origin=="legacy" }
                guard let c = cases.first(where:{ $0.path == good && $0.state == "pending" }) else { fatalError("Kein gültiger Testlauf \(cases)") }
                try ReviewQueue.complete(db,id:c.id,binding:c.binding,now:at)
                let producer = URL(fileURLWithPath:root+"/test.sh")
                let original = try Data(contentsOf:producer)
                try Data("changed".utf8).write(to:producer)
                try LegacyRunInspector.discover(scan,db:db,now:at+1)
                let unavailable = try ReviewQueue.released(db,only:[good],deadline:Date().addingTimeInterval(5))
                let saved = try ReviewQueue.cases(db,id:c.id)
                precondition(unavailable.isEmpty && saved.first?.state=="released")
                try original.write(to:producer)
                let released = try ReviewQueue.released(db,only:nil,deadline:Date().addingTimeInterval(5))
                let unchanged = try Data(contentsOf:report)==sample && Data(contentsOf:film)==sample
                actual = ["eligible":released.count,"blocked":cases.filter { $0.state=="blocked" }.count,"unchanged":unchanged]
                try sample.write(to:log)
                let changed = try ReviewQueue.released(db,only:[good],deadline:Date().addingTimeInterval(5))
                precondition(changed.isEmpty)
            case "partial-confirmation":
                let items = try signals.dropFirst().map { key -> PreparedPlan.Item in
                    let path = scanRoot+"/tmp/"+key
                    try FileManager.default.createDirectory(atPath:path,withIntermediateDirectories:true)
                    return .init(candidateID:key,path:path,kind:"build",stamp:DirectoryStamp.read(path)!,
                                 manifestDigest:key,allocated:gb,estimatedPrivateBytes:gb)
                }
                var p = try db.insert(.init(id:"p_trial",archiveID:db.archiveID,build:AgentStore.planFormat,
                    requestID:id,requestDigest:id,snapshotID:id,createdAt:at,expiresAt:at+600,
                    policyRevision:db.revision(),policyDigest:id,rulesVersion:Advice.version,
                    actionID:"action_trial",title:id,items:items,eventAt:at))
                for state in ["checking","awaitingConfirmation","executing"] { try db.persist(&p,state) }
                p.unknown = [items[0].path]
                try db.persist(&p,"executing")
                p.removed = [items[0].path]
                p.refused = [.init(path:items[1].path,code:"changed")]
                p.unknown = [items[2].path]
                try db.persist(&p,"executing")
                try db.persist(&p,"interrupted")
                let receipt = try db.receipt(AgentRequest(id:p.actionID),now:at)
                let result = (receipt["items"] as! [JSONObject]).compactMap { $0["state"] as? String }
                for name in signals.dropFirst() { actual[name] = result.filter { $0 == name }.count }
                actual["reserved"] = Int(try db.scalar("SELECT count(*) FROM plan_claims WHERE planID=?",[p.id])!)!
            case "unseen-generation":
                let zero = "Images: 40GB, davon freigebbar 0B (0%) · Build Cache: 2GB, davon freigebbar 0.00GB (0%)"
                let docker = SearchHistory.docker(zero)
                precondition(docker.state == "nothing_recoverable")
                precondition(SearchHistory.docker(nil).state=="provider_unavailable")
                precondition(SearchHistory.docker("unerwartet").state=="provider_unavailable")
                let nonzero = SearchHistory.docker("Images: 40GB, davon freigebbar 1.8GB (4%)")
                precondition(nonzero.state=="needs_review" && nonzero.fingerprint != docker.fingerprint)
                var member = Member(path:scanRoot+"/Docker.raw",bytes:40*gb,verdict:"sichten",
                    reasons:["gestern"],providerState:docker.state,providerFingerprint:docker.fingerprint)
                let old = SearchHistory.signature(member,kind:"docker",reason:docker.state)
                member.reasons = ["heute"]
                member.bytes += gb
                precondition(SearchHistory.signature(member,kind:"docker",reason:docker.state) == old)
                var shown = 0, skipped = 0
                for event in signals {
                    let path = scanRoot+"/demo"
                    let area = SearchArea(areaID:SearchHistory.key(db,path,"trial"),path:path,kind:"trial",
                        fingerprint:event=="new" ? "b":"a",reason:"nothing_recoverable",bytes:gb)
                    guard try SearchHistory(db).unseen(area) else { skipped += 1; continue }
                    shown += 1
                    try db.recordArea(area,scan:at,at:at,policy:db.revision(),outcome:area.reason,own:nil,source:id)
                }
                actual = ["shown":shown,"skipped":skipped]
            case "photo-limit","display-inputs":
                actual = try PreventionTests.exercise(id,events:signals,db:db,service:service)
            default: fatalError("Szenario fehlt")
            }
            let bytes = try jsonBytes(actual)
            let ok = try bytes == jsonBytes(expected)
            let duration = Double(DispatchTime.now().uptimeNanoseconds - began)/1_000_000
            let result: JSONObject = ["id":id,"expected":expected,"actual":actual,"durationMs":duration,
                "resultBytes":bytes.count,"error":nullable(ok ? nil:"mismatch")]
            try jsonBytes(result).write(to:report,options:.atomic)
            guard ok else { fatalError("\(id) \(actual)") }
            count += 1
            print(id,"OK")
        }
        precondition(count == (release == "3.0" ? 5:release=="3.1" ? 10:12))
        let q = location.appendingPathComponent("hooks-v3")
        try FileManager.default.createDirectory(at:q,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let warning = q.appendingPathComponent("overflow")
        try Data().write(to:warning)
        HookDelivery.reconcile(db,scannedFrom:epoch()-2)
        precondition(FileManager.default.fileExists(atPath:warning.path))
        let queued = q.appendingPathComponent("pending.json")
        try Data().write(to:queued)
        let complete = epoch()+2
        HookDelivery.reconcile(db,scannedFrom:complete)
        precondition(HookDelivery.gapTime(location) != nil)
        let follow = HookDelivery(eventID:"fresh",client:"codex",turnKey:"test",phase:"begin",root:scanRoot,
            task:"coding",variant:"unknown",outcome:"open",hookVersion:"3.0",toolKey:nil,
            seq:1,occurredAt:complete,partial:false,ambiguous:false,objects:[])
        try JSONEncoder().encode(follow).write(to:queued)
        precondition(chmod(queued.path,0o600) == 0)
        HookDelivery.reconcile(db,scannedFrom:complete+1)
        precondition(HookDelivery.gapTime(location) != nil)
        HookDelivery.reconcile(db,scannedFrom:complete)
        precondition(FileManager.default.fileExists(atPath:queued.path))
        precondition(HookDelivery.gapTime(location) == nil)
        precondition(!FileManager.default.fileExists(atPath:warning.path))
        try FileManager.default.removeItem(at:q)
        let base = 1_800_100_000
        let first = LossEpisode.Point(at:base,free:110*gb)
        let minimum = LossEpisode.Point(at:base+15,free:75*gb)
        let end = LossEpisode.Point(at:base+60,free:80*gb)
        let probe = LossEpisode.Point(at:base+45,free:82*gb)
        try db.observeLoss(points:[first],end:minimum,last:nil,container:"test",boot:"signed")
        let path = scanRoot+"/builds/transient"
        try db.lossInterval(from:first,to:minimum,roots:[.init(path:path,before:0,after:8*gb)],
                            basis:"probe",visible:8*gb,other:nil,gap:false,complete:true)
        try db.lossInterval(from:first,to:probe,roots:[.init(path:path,before:0,after:0)],
                            basis:"scan",visible:22*gb,other:3*gb,gap:false,complete:true)
        try db.observeLoss(points:[first,minimum,probe],end:end,last:probe,container:"test",boot:"signed")
        let ids = try db.incidentIDs(base,end.at)
        precondition(ids.count == 1)
        let decision = try db.incidents(AgentRequest(id:ids[0]))["decision"] as! JSONObject
        let interval = decision["pathInterval"] as! JSONObject
        precondition(interval["residualBytes"] as? Int64 == 3*gb)
        precondition(decision["largestTemporaryBytes"] as? Int64 == 8*gb)
        precondition(decision["pendingFreeLossBytes"] as? Int64 == 2*gb)
        let summed = LossEpisode.sum([.init(path:path,before:0,after:8*gb),.init(path:path+"/child",before:0,after:6*gb)])
        precondition(summed == 8*gb)
        let early = LossEpisode.Point(at:base+5000,free:112*gb)
        let pulse = LossEpisode.Point(at:base+5015,free:110*gb)
        let bottom = LossEpisode.Point(at:base+5030,free:75*gb)
        let after = LossEpisode.Point(at:base+5060,free:82*gb)
        try db.observeLoss(points:[pulse],end:bottom,last:early,container:"test",boot:"earlier")
        try db.lossInterval(from:early,to:after,roots:[.init(path:path,before:0,after:24*gb)],basis:"scan",
                            visible:24*gb,other:3*gb,gap:false,complete:true)
        let earlyID = try db.incidentIDs(pulse.at,after.at)[0]
        let earlier = try db.incidents(AgentRequest(id:earlyID))["decision"] as! JSONObject
        precondition((earlier["preEpisodeInterval"] as? JSONObject)?["freeLossBytes"] as? Int64 == 2*gb)
        precondition((earlier["pathInterval"] as? JSONObject)?["residualBytes"] as? Int64 == 3*gb)
        let pathsReport = try db.incidents(AgentRequest(id:earlyID,focus:"paths"))
        let item = (pathsReport["items"] as! [JSONObject])[0]
        precondition(item["relation"] as? String == "unknown" && item["path"] == nil)
        precondition((pathsReport["decision"] as! JSONObject)["next"] is NSNull)
        let panel = try TracePanel.read(db,now:end.at,previous:nil)
        var selected = panel
        let choice = panel.incidents.first { $0.id == ids[0] }!
        try selected.select(choice.id,revision:choice.revision,service:StorageService(archive:archive))
        let detail = try JSONSerialization.jsonObject(with:Data(selected.detail!.utf8)) as! JSONObject
        guard try jsonBytes(detail["decision"]!) == jsonBytes(db.incidents(AgentRequest(id:choice.id,limit:50,focus:"paths"))["decision"]!) else { fatalError() }
        do {
            try selected.select(choice.id,revision:choice.revision-1,service:StorageService(archive:archive))
            fatalError("Alte Revision angenommen")
        } catch let error as AgentError { precondition(error.status == 4) }
        for n in [9,10] {
            let report = RunOverlap.distribution((1...n).map(Int64.init),basis:"test")
            precondition(n==9 ? report["p90"] is NSNull:report["p90"] as? Int64 == 9)
        }
        let b = LossEpisode.balance(start:110*gb,minimum:75*gb,end:80*gb,pathLoss:28*gb)
        precondition(b["pendingFreeLossBytes"] as? Int64 == 2*gb && b["recoveryBytes"] as? Int64 == 5*gb)
        precondition(Decision.read(.dialog,["id":"p"]) == nil)
        precondition(Decision.read(.health,["days":0]) == nil)
        precondition(Decision.read(.health,["days":7]) != nil)
        if release=="5.0" {
            try testDelivery(archive)
            try storeBudget(location)
        }
        // Simulate SQLITE_FULL on the artificial connection only. A partial write must roll back.
        let oldLimit = try db.scalar("PRAGMA max_page_count")!
        let pages = try db.scalar("PRAGMA page_count")!
        let baseline = try db.scalar("SELECT count(*) FROM loss_episodes")
        try db.run("PRAGMA max_page_count="+pages)
        do {
            try db.transaction {
                try db.run("DELETE FROM loss_episodes")
                try db.run("CREATE TABLE pressure(bytes BLOB)")
                try db.run("INSERT INTO pressure VALUES(zeroblob(8388608))")
            }
            fatalError("Volle Datenbank akzeptiert")
        } catch let error as AgentError { precondition(error.code == "store_full") }
        try db.run("PRAGMA max_page_count="+oldLimit)
        let reopened = try AgentStore(archive.folder,write:false)
        let restored = try reopened.scalar("SELECT count(*) FROM loss_episodes")
        let integrity = try reopened.scalar("PRAGMA integrity_check")
        let foreign = try reopened.rows("PRAGMA foreign_key_check")
        precondition(restored == baseline && integrity == "ok" && foreign.isEmpty)
    }

    static func testDelivery(_ archive: Archive) throws {
        let home = archive.folder.appendingPathComponent("failed-receipt")
        try FileManager.default.createDirectory(at:home,withIntermediateDirectories:false)
        let store = try AgentStore(home,write:true)
        let root = scanRoot+"/Documents/Code-Projekte/demo", proof = randomID("")
        let service = StorageService(archive:archive)
        let who = AgentRequest(requestID:"h_fixture",client:"codex",root:root,task:"coding")
        let s = try service.startSession(who,db:store,proof:proof,paths:[root])
        let events = ["begin","step_begin","step_end"].enumerated().map { n,phase in
            HookDelivery(eventID:"lost\(n)",client:"codex",turnKey:"fixture",phase:phase,root:root,task:"unknown",
                variant:"unknown",outcome:"open",hookVersion:"3.0",toolKey:n==0 ? nil:"lost",
                seq:10+n,occurredAt:epoch(),partial:n==1,ambiguous:false,objects:[])
        }
        let failures = ["BEFORE INSERT ON run_steps",
                        "BEFORE INSERT ON output_traces WHEN NEW.relativePath='review/1905.txt'",
                        "BEFORE UPDATE ON hook_events WHEN NEW.state='recorded'"]
        let objects = (0..<1999).map { TraceObject(path:"review/\($0).txt",object:"o\($0)",generation:"g",bytes:1,declared:false) }
        for (i,whereSQL) in failures.enumerated() {
            let at = epoch(), tool = "step\(i)", id = digest([s.runID,tool])
            let event = HookDelivery(eventID:tool,client:"codex",turnKey:"fixture",phase:"step_begin",root:root,task:"unknown",
                variant:"unknown",outcome:"open",hookVersion:"3.0",toolKey:tool,seq:i+1,occurredAt:at,partial:i==2,ambiguous:false,objects:objects)
            func record(_ action:String) throws -> String {
                try event.record(store,action:action,proof:proof,now:at,retry:action=="retry_wait" ? at+1:nil)
            }
            try store.run("CREATE TEMP TRIGGER fail \(whereSQL) BEGIN SELECT RAISE(ABORT,'forced'); END")
            do { _ = try record("receive"); fatalError("unexpected delivery") }
            catch let error as AgentError { precondition(error.code=="busy") }
            try store.run("DROP TRIGGER fail")
            let state = try store.scalar("SELECT state FROM hook_events WHERE eventID=?",[tool])
            let steps = try store.scalar("SELECT count(*) FROM run_steps WHERE stepID=?",[id])
            let traces = try store.scalar("SELECT count(*) FROM output_traces WHERE stepID=?",[id])
            precondition(state=="received" && steps=="0" && traces=="0")
            let retry = try record("retry_wait"), replay = try record("receive")
            let attempts = try store.scalar("SELECT attempts FROM hook_events WHERE eventID=?",[tool])
            precondition(retry=="retry_wait" && attempts=="1" && replay=="recorded")
            _ = try record("retry_wait")
            let again = try record("receive"), ack = try record("ack"), last = try record("receive")
            let count = try store.scalar("SELECT count(*) FROM output_traces WHERE stepID=?",[id])
            let code = try store.scalar("SELECT code FROM hook_events WHERE eventID=?",[tool])
            precondition(again=="recorded" && ack=="acknowledged" && last==ack && count=="1999")
            precondition(code == (i==2 ? "baseline_missing":""))
        }
        // A genuine SQLITE_FULL may undo every write in the step transaction.
        let heavy = HookDelivery(eventID:"full",client:"codex",turnKey:"fixture",phase:"step_begin",root:root,
            task:"unknown",variant:"unknown",outcome:"open",hookVersion:"3.0",toolKey:"full",seq:9,
            occurredAt:epoch(),partial:false,ambiguous:false,objects:objects)
        let limit = try store.scalar("PRAGMA max_page_count")!
        let pages = try store.scalar("PRAGMA page_count")!
        try store.run("PRAGMA max_page_count="+pages)
        do {
            _ = try heavy.record(store,action:"receive",proof:proof,now:epoch())
            fatalError("expected SQLITE_FULL")
        } catch let error as AgentError { precondition(error.code=="store_full") }
        let partial = try store.scalar("SELECT count(*) FROM run_steps WHERE toolKey='full'")
        precondition(partial=="0")
        try store.run("PRAGMA max_page_count="+limit)
        _ = try heavy.record(store,action:"receive",proof:proof,now:epoch())
        _ = try heavy.record(store,action:"ack",proof:proof,now:epoch())
        let restored = try store.scalar("SELECT count(*) FROM output_traces JOIN run_steps USING(stepID) WHERE toolKey='full'")
        precondition(restored=="1999")
        for event in events {
            _ = try event.record(store,action:"receive",proof:proof,now:epoch())
            if event.phase=="begin" { _ = try event.record(store,action:"attach",proof:proof,now:epoch()) }
        }
        let before = try store.rows("SELECT revision,coverage FROM run_steps WHERE toolKey='lost'")
        try store.run("UPDATE sessions SET endedAt=? WHERE id=?",[String(epoch()),s.id])
        for (i,event) in events.enumerated() {
            let state = try event.record(store,action:i==2 ? "expired":"receive",proof:nil,now:epoch())
            let code = try store.scalar("SELECT code FROM hook_events WHERE eventID=?",[event.eventID])
            precondition(state=="acknowledged" && code==(i==1 ? "baseline_missing":""))
        }
        let after = try store.rows("SELECT revision,coverage FROM run_steps WHERE toolKey='lost'")
        precondition(before==after && before.count==1)
    }

    static func storeBudget(_ location: URL) throws {
        for size:Int64 in [4096,16384] {
            let base = 67108864 / size
            let a = try AgentStore.pageLimit(pageSize:size,pages:base-270,free:nil)
            let b = try AgentStore.pageLimit(pageSize:size,pages:base-270,free:3<<30)
            let c = try AgentStore.pageLimit(pageSize:size,pages:base+3616,free:1<<30)
            let d = try AgentStore.pageLimit(pageSize:size,pages:base+3616,free:(2<<30)+2*size)
            let floor = try AgentStore.pageLimit(pageSize:size,pages:base+3616,free:256<<20)
            precondition(a==base && b==4*base && c==base+3616+4194304/size && d==c && floor==base+3616)
        }
        let home = location.appendingPathComponent("budget")
        try FileManager.default.createDirectory(at:home,withIntermediateDirectories:false)
        guard (capacity(at:home.path)?.free ?? 0) >= 3<<30 else { throw AgentError.store }
        do {
            let store = try AgentStore(home,write:true)
            try store.run("CREATE TABLE probe(data BLOB)")
            try store.transaction {
                while let value = try store.scalar("SELECT (page_count-freelist_count)*page_size FROM pragma_page_count,pragma_page_size,pragma_freelist_count"),
                      let bytes = Int(value), bytes < 60*1048576 {
                    try store.run("INSERT INTO probe VALUES(zeroblob(262144))")
                }
            }
        }
        let store = try AgentStore(home,write:true)
        try store.transaction { _ = try store.run("INSERT INTO probe VALUES(zeroblob(8388608))") }
        let reader = try AgentStore(home)
        let ok = try reader.scalar("PRAGMA integrity_check"), fk = try reader.rows("PRAGMA foreign_key_check")
        let bytes = try reader.scalar("SELECT sum(length(data)) FROM probe")
        precondition((Int(bytes ?? "") ?? 0) > 64*1048576 && ok=="ok" && fk.isEmpty)
    }
}
