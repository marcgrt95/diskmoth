import Foundation

@main
struct AgentTests {
    static func main() throws {
        guard Archive.testLocation != nil, Archive.permitsTestConfirmation(paths:[scanRoot + "/tmp/test"]) else {
            fatalError("Testgrenze für \(scanRoot) nicht bestätigt")
        }
        let root = scanRoot, files = FileManager.default
        let archive = try Archive()
        var now = epoch() + 120, free = 60 * gb
        let service = StorageService(archive:archive,clock:{now},capacityReading:{free})
        let initial = service.view()
        precondition(initial.storeState == "notInitialized" && initial.missing == nil)
        precondition(!files.fileExists(atPath:archive.folder.appendingPathComponent("agent").path))
        let emptyCleanup = try service.perform(.cleanup,AgentRequest())
        precondition(emptyCleanup.data["estimatedRecoverableGB"] is NSNull)
        precondition(emptyCleanup.data["approvalRequired"] as? Bool == true)
        precondition(!files.fileExists(atPath:archive.folder.appendingPathComponent("agent").path))
        let db = try AgentStore(archive.folder,write:true)
        try Data("\(getpid())".utf8).write(to:archive.folder.appendingPathComponent("app.pid"))
        try Data("\(getpid())/old".utf8).write(to:archive.folder.appendingPathComponent("app.start"))
        precondition(archive.owner() == nil)
        let measuring = archive.claimMeasurements()
        archive.claim()
        precondition(measuring >= 0 && archive.claimMeasurements() < 0 && archive.owner() == getpid())
        close(measuring)
        archive.release()
        // Between its number and the store the app is starting, not a different version.
        do {
            let entry = db.directory.appendingPathComponent("owner")
            let retaken = archive.claimMeasurements()
            archive.claim()
            for (text,code) in [("",  "busy"),(db.ownerTag(1),"busy"),("x/1.0/1/1/\(getpid())","version_mismatch")] {
                try Data(text.utf8).write(to:entry)
                chmod(entry.path,0o600)
                do { _ = try db.connected(archive); fatalError(code) }
                catch let error as AgentError { precondition(error.code == code,error.code) }
            }
            close(retaken)
            archive.release()
        }
        let lock = try db.claimApp()
        defer { close(lock) }
        do { _ = try AgentStore(archive.folder,write:true).claimApp(); fatalError() } catch {}
        func make(_ path: String) throws {
            try files.createDirectory(atPath:path + "/node_modules",withIntermediateDirectories:true)
            try Data([0,1,2]).write(to:URL(fileURLWithPath:path + "/node_modules/paket.bin"))
        }
        let paths = ["Äpfel und Öl", "Zwei", "Drei"].map { root + "/tmp/" + $0 }
        for path in paths { try make(path) }
        let safe = root + "/tmp/Behalten"
        try make(safe)
        try Data([1]).write(to:URL(fileURLWithPath:safe + "/node_modules/Original.mov"))
        let unknown = root + "/tmp/Ungeklärt"
        try make(unknown)
        try Data([1]).write(to:URL(fileURLWithPath:unknown + "/node_modules/eigenes.unbekannt"))
        precondition((try? TreeManifest.read(unknown,kind:"tmp")) == nil)
        let media = ["film.mov","Stimmen/fertig.wav","MobileSync/Backup/gerät/data","CoreSimulator/Devices/a/data","Final.fcpbundle/file"]
        for file in media {
            let url = URL(fileURLWithPath:root + "/" + file)
            try files.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data([1,2,3]).write(to:url)
        }
        var scan = try inventory(ScanOptions(root:root))
        func entry(_ path: String, _ amount: Int64 = 220*mib) -> Entry {
            Entry(path:path,bytes:amount,newBytes:0,group:"Tests",kind:"dir")
        }
        scan.at = epoch() - 60
        scan.free = free
        scan.entries = (paths + [safe]).map { entry($0) }
        scan.denied = [Denial(path:root + "/offen",reason:"Zugriff")]
        scan.deniedCount = 1
        let hiddenRoot = root+"/Library/Messages"
        scan.entries += [entry(hiddenRoot+"/first",912*mib),entry(hiddenRoot+"/second",887*mib)]
        try archive.save(scan)
        let a = Adviser()
        let first = a.evaluate(scan:scan,target:200*gb,free:free)
        try archive.save(first)
        let v = service.view()
        let candidates = v.candidates()
        precondition(Set(candidates.map(\.path)) == Set(paths), "\(v.evidence) \(v.storeState) \(first.measures.flatMap(\.members))")
        let areas = try service.perform(.areas,AgentRequest(limit:50,focus:"blocked")).data
        let redacted = (areas["items"] as! [JSONObject]).filter { $0["kind"] as? String == "private" }
        precondition(redacted.count == 1 && redacted[0]["allocatedBytes"] is NSNull)
        precondition(redacted[0]["changedSinceCheck"] as? Bool == false)
        let clean = try service.perform(.cleanup,AgentRequest(targetGB:50))
        precondition(clean.data["missingGB"] as? Double == 0 && clean.data["next"] as? String == "target_reached")
        precondition(archive.settings().reserve == nil)
        let verified = try service.perform(.quality,AgentRequest(limit:2,fresh:true))
        precondition((verified.data["checked"] as? Int) == 2 && (verified.data["passed"] as? Int) == 2)
        let page1 = try service.perform(.candidates,AgentRequest(limit:1)).data
        let token = page1["nextPage"] as! String
        let page2 = try service.perform(.candidates,AgentRequest(page:token,limit:1)).data
        precondition((page1["items"] as! [JSONObject])[0]["candidateId"] as? String != (page2["items"] as! [JSONObject])[0]["candidateId"] as? String)
        do { _ = try service.perform(.candidates,AgentRequest(kind:"cache",page:token,limit:1)); fatalError() }
        catch let e as AgentError { precondition(e.code == "snapshot_changed") }
        try v.publishRevision(to:db)
        try v.publishRevision(to:db)
        let count = try db.scalar("SELECT count(*) FROM snapshots")
        precondition(count == "1")
        let one = try v.currentCursor()!
        free -= gb
        let two = try service.view().currentCursor()!
        let same = try service.view().changes(AgentRequest(since:one)).data
        precondition(same["freeDelta"] as? Int64 == -gb && same["total"] as? Int == 0)
        precondition(same["pendingFreeLoss"] as? Int64 == gb)
        for token in [one + "x",LocalToken("other").seal("c_",["1"])] {
            do { _ = try v.changes(AgentRequest(since:token)); fatalError() }
            catch let e as AgentError { precondition(e.code == "cursor_invalid") }
        }
        let before = scan
        scan.at += 30
        scan.denied = []
        scan.deniedCount = 0
        scan.entries += [entry(root + "/offen"),entry(root + "/neu"),entry(root + "/tief/eins/zwei")]
        try archive.save(scan)
        try archive.save(a.evaluate(scan:scan,target:200*gb,free:free))
        try service.view().publishRevision(to:db)
        let diff = try service.view().changes(AgentRequest(since:two)).data
        let totals = diff["totals"] as! [String:Int]
        precondition(totals["coverageChanged"] == 1 && totals["created"] == 1 && totals["firstObserved"] == 1)
        precondition(diff["freeDelta"] as? Int64 == 0)
        let again = try service.view().changes(AgentRequest(since:one)).data
        precondition(again["freeDelta"] as? Int64 == -gb)
        let probe = Probe(at:epoch(),reason:"test",free:free,drop:gb,seconds:1,since:scan.at,
                          roots:[ProbeRoot(path:paths[0],bytes:240*mib,complete:true)],changes:[])
        let previous = try service.view().currentCursor()!
        try archive.save([probe],now:now)
        try service.view().publishRevision(to:db)
        let change = try service.view().changes(AgentRequest(since:previous)).data
        precondition((change["totals"] as? [String:Int])?["grew"] == 1)
        try files.removeItem(at:archive.folder.appendingPathComponent("\(before.at).scan"))
        let thin = try StorageView(Archive(),now:now,free:free).changes(AgentRequest(since:one))
        precondition(thin.warnings.contains("path_baseline_missing"))
        now += 604801
        do { _ = try service.view().changes(AgentRequest(since:one)); fatalError() }
        catch let e as AgentError { precondition(e.code == "cursor_expired") }
        now -= 604801
        print("Unabhängige Cursor, gleiche Sekunde, Zugriff, Nachmessung und ausgedünnter Verlauf geprüft.")

        func prepare(_ wanted: [String]) throws -> PreparedPlan {
            let view = service.view()
            let args = AgentRequest(candidates:view.candidates().filter { wanted.contains($0.path) }.map(\.id),
                                    snapshot:view.snapshot,requestID:randomID("test"))
            let plan = try service.prepare(args,store:db)
            let duplicate = try service.prepare(args,store:db)
            precondition(plan.id == duplicate.id && plan.items.count == wanted.count, "\(plan.refused) \(plan.state) \(view.candidates().count)")
            var other = args
            other.snapshot = "changed"
            do { _ = try service.prepare(other,store:db); fatalError() }
            catch let e as AgentError { precondition(e.code == "request_conflict") }
            let queued = try db.queue(plan.id,now:now)
            let second = try db.queue(plan.id,now:now)
            precondition(queued.state == "queued" && second.state == "queued")
            return queued
        }
        func execute(_ p: PreparedPlan, _ decision: @escaping () -> Bool) throws -> PreparedPlan {
            let worker = PlanCoordinator(service,db:db) { members in
                precondition(Archive.permitsTestConfirmation(paths:members.map(\.path)))
                return decision()
            }
            return try worker.execute(p.id)
        }
        func refresh() throws {
            try archive.save(a.evaluate(scan:scan,target:200*gb,free:free))
        }
        let firstPlan = try prepare(paths)
        let cancelled = try execute(firstPlan) { false }
        let repeated = try execute(firstPlan) { fatalError() }
        precondition(cancelled.state == "cancelled" && repeated.state == "cancelled")
        let batch = try DecisionHistory(db,now:now)
        precondition(batch.events.isEmpty)
        let single = try execute(prepare([paths[0]])) { false }
        let history = try DecisionHistory(db,now:now)
        precondition(single.state == "cancelled" && history.events.count == 1)
        precondition(history.events.values.first?.score.cancelled == 1)
        precondition(service.view().cleanup?.options.first { $0.path == paths[0] }?.feedback?.cancelled == 1)
        let held = try prepare(paths)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath:"/bin/sleep")
        holder.arguments = ["90"]
        holder.currentDirectoryURL = URL(fileURLWithPath:paths[1])
        try holder.run()
        defer { if holder.isRunning { holder.terminate() } }
        let active = try execute(held) { fatalError("Aktiver Ordner erreichte den Dialog") }
        precondition(active.state == "stale")
        holder.terminate()
        holder.waitUntilExit()
        let nested = try prepare(paths)
        let deep = URL(fileURLWithPath:paths[2] + "/node_modules/paket.bin")
        try Data([1,2,3,4]).write(to:deep)
        let liveCheck = try service.perform(.quality,AgentRequest(limit:3,fresh:true))
        precondition(liveCheck.data["state"] as? String == "conflict")
        precondition(liveCheck.data["passed"] as? Int == 2)
        let changed = try execute(nested) { fatalError("Geänderter Inhalt erreichte den Dialog") }
        precondition(changed.state == "stale")
        precondition(changed.recheckCandidates?.count == 2 && changed.refused.count == paths.count)
        precondition(changed.refused.filter { $0.code == "new_plan_required" }.count == 2)
        try refresh()
        let late = try execute(prepare(paths)) { now += 601; return true }
        precondition(late.state == "expired")
        now -= 601
        let old = try prepare(paths)
        try files.moveItem(atPath:paths[0],toPath:paths[0]+"-alt")
        try make(paths[0])
        let stale = try execute(old) { fatalError() }
        precondition(stale.state == "stale")
        try refresh()
        let blocked = try execute(prepare(paths)) {
            try! Protection(paths:[paths[0] + "/node_modules/paket.bin"]).save(to:archive.folder)
            return true
        }
        precondition(blocked.state == "stale")
        try Protection().save(to:archive.folder)
        let rule = Preference(id:"test",scope:"path",selector:paths[0],effect:"defer",until:now+50,revision:1)
        let prefer = Preference(id:"first",scope:"category",selector:"tmp",effect:"prefer",until:nil,revision:1)
        let policy = Protection(preferences:[rule,prefer])
        let unclassifiedRun = scanRoot+"/Documents/Code-Projekte/demo/review/run"
        let projectRule = Preference(id:"pr",scope:"project",selector:"demo/build",effect:"keep",until:nil,revision:1)
        let categoryRule = Preference(id:"cr",scope:"category",selector:"build",effect:"defer",until:now+50,revision:1)
        precondition(!policy.unresolvedKindRule(unclassifiedRun))
        precondition(Protection(preferences:[projectRule]).unresolvedKindRule(unclassifiedRun))
        precondition(!Protection(preferences:[projectRule]).unresolvedKindRule(unclassifiedRun.replacingOccurrences(of:"/demo/",with:"/other/")))
        precondition(Protection(preferences:[categoryRule]).unresolvedKindRule(unclassifiedRun))
        precondition(policy.decision(paths[0],kind:"tmp",eligible:true).retryAfter == now+50)
        precondition(policy.decision(paths[1],kind:"tmp",eligible:true).priority == 1)
        precondition(policy.decision(paths[1],kind:"tmp",eligible:false).verdict == "protected")
        precondition(policy.decision(paths[1]+"/clip.mov",kind:"tmp",eligible:true).verdict == "protected")
        let secretPath = root + "/Library/Messages/fixture"
        try Protection(paths:[secretPath]).save(to:archive.folder)
        let hidden = try service.perform(.policy,AgentRequest()).data["items"] as! [JSONObject]
        precondition(hidden.count == 1 && hidden[0]["id"] is NSNull && hidden[0]["selector"] is NSNull)
        try Protection().save(to:archive.folder)
        let waiting = try prepare(paths)
        try db.changePolicy(expected:0,rule:rule)
        let invalidated = try db.plan(waiting.id)
        precondition(invalidated.state == "stale" && service.view().cleanup == nil)
        let staleReport = try service.perform(.cleanup,AgentRequest())
        precondition(staleReport.data["estimatedRecoverableGB"] is NSNull)
        try refresh()
        precondition(!service.view().candidates().contains { $0.path == paths[0] })
        now += 51
        precondition(service.view().candidates().contains { $0.path == paths[0] })
        let restart = try prepare(paths)
        var running = try db.plan(restart.id)
        running.unknown = [paths[0]]
        running.removed = [paths[1]]
        running.freeBefore = free-100
        let expiry = PlanCoordinator(service,db:db) { _ in false }
        let many = root + "/tmp/Frist"
        try make(many)
        for n in 0..<300 {
            try Data([1]).write(to:URL(fileURLWithPath:many+"/node_modules/teil\(n).bin"))
        }
        var entries = [TreeManifest.Record]()
        _ = try TreeManifest.read(many,kind:"tmp",remember:{entries.append($0)})
        var batches = 0
        try TreeManifest.remove(many,records:entries) {
            batches += 1
            if batches == 2 { now += 601 }
            return Archive.permitsTestConfirmation(paths:[many]) && expiry.valid(running,removing:true)
        }
        precondition(batches == 2 && !files.fileExists(atPath:many))
        precondition(!expiry.valid(running) && expiry.valid(running,removing:true))
        now -= 601
        try db.persist(&running,"executing")
        try db.recover(now:now,archive:archive)
        precondition(archive.actions().last?.paths == [paths[1]])
        let interrupted = try db.plan(running.id)
        precondition(interrupted.freeAfter == nil && interrupted.settledAt == nil)
        precondition(interrupted.state == "interrupted" && interrupted.unknown.isEmpty)
        precondition(interrupted.refused.contains { $0.path == paths[0] && $0.code == "original_intact" })
        precondition(!service.view().candidates().contains { $0.path == paths[1] })
        let reserved = try db.scalar("SELECT count(*) FROM plan_claims WHERE planID=?",[running.id])
        precondition(reserved == "0")
        // The journal above simulates a removal. Restore the fixture before the separate partial-removal test.
        try archive.save(archive.actions().filter { $0.id != running.actionID })
        let p = try prepare(paths)
        let partial = try execute(p) {
            try! Data([5,6]).write(to:URL(fileURLWithPath:paths[0]+"/node_modules/paket.bin"))
            return true
        }
        precondition(partial.state == "settling" && Set(partial.removed) == Set(paths.dropFirst()))
        let worker = PlanCoordinator(service,db:db) { _ in fatalError() }
        now += 4
        _ = try worker.settle(p.id,final:false)
        now += 25
        free += 52*mib
        let settled = try worker.settle(p.id,final:true)
        precondition(settled.state == "partial" && settled.refused.first?.path == paths[0])
        let persisted = try AgentStore(archive.folder).plan(p.id)
        precondition(persisted.final && persisted.freeAfter == free)
        let observations = try db.rows("SELECT path FROM outcomes WHERE actionID=?",[p.actionID])
        precondition(Set(observations.map { $0[0] }) == Set(paths.dropFirst()) && observations.count == 2)
        // Even a new file arriving *after* enumeration is never selected by name.
        let test = root + "/tmp/Fest"
        try make(test)
        var records = [TreeManifest.Record]()
        _ = try TreeManifest.read(test,kind:"tmp",remember:{records.append($0)})
        let added = URL(fileURLWithPath:test + "/node_modules/neu.wav")
        try Data([1,2]).write(to:added)
        do {
            try TreeManifest.remove(test,records:records,stillValid:{ Archive.permitsTestConfirmation(paths:[test]) })
            fatalError()
        } catch { precondition(files.fileExists(atPath:added.path)) }
        for file in media {
            let data = try Data(contentsOf:URL(fileURLWithPath:root + "/" + file))
            precondition(data == Data([1,2,3]))
        }
        precondition(files.fileExists(atPath:safe + "/node_modules/Original.mov"))
        precondition(files.fileExists(atPath:paths[0]))
        print("Dialog, Abbruch, Doppelklick, Tausch, Frist, Regelwechsel, Neustart und Teilerfolg geprüft.")

        do {
            let collector = ResidueCollector(home:root,now:scan.at)
            let base = root + "/Documents/Code-Projekte/demo"
            let path = base + "/nested/build"
            let parent = collector.directory(base,parent:nil,repo:true,links:0)!
            let scope = collector.directory(path,parent:parent,repo:false,links:0)!
            func pulse(_ app: String, _ file: String, _ age: Int, elapsed: Int? = 15) -> Pulse {
                let w = Writer(pid:42,process:"NEVER_RECORD_PROCESS",app:app,written:64*1024*1024,paths:[path+"/"+file],cwd:base)
                return Pulse(at:scan.at-age,free:0,elapsed:elapsed,writers:[w])
            }
            collector.graph.prepare([pulse("Claude","new.bin",45),pulse("Codex","output.bin",30),
                pulse("Codex","output.bin",10),pulse("Claude","output.bin",1,elapsed:nil),
                pulse("Claude","key.pem",2),pulse("Xcode","output.bin",86401),pulse("Xcode","hard",3),
                pulse("Xcode","output.bin",-5),pulse("Other","output.bin",1)],at:scan.at)
            for name in ["new.bin","output.bin","key.pem","hard"] {
                collector.add(scope,directory:path,name:name,bytes:4096,changed:scan.at-5,links:name == "hard" ? 2 : 1,
                              duplicate:false,birth:scan.at-(name == "new.bin" ? 45 : 90000))
            }
            let index = collector.finish(at:scan.at)
            let sample = index.parts.first { $0.key.kind == "compiled" }?.trace?.writeSamples
            precondition(sample?.count == 1 && sample?.first?.app == "Codex" && sample?.first?.at == scan.at-10)
            precondition(index.parts.first { $0.key.kind == "protected" }?.trace == nil)
            let serialized = String(decoding:try JSONEncoder().encode(index),as:UTF8.self)
            precondition(!serialized.contains("NEVER_RECORD_PROCESS") && !serialized.contains("output.bin"))
        }
        // A synthetic 2.4-style history with bounded fan-out. No MB-sized fixtures required.
        let template = first.measures.first { $0.action == "delete" }!
        do {
            // Exercise both the in-memory and persisted caps with a small limit.
            let collector = ResidueCollector(home:root,now:scan.at,limit:2)
            let base = root + "/Documents/Code-Projekte/demo"
            let parent = collector.directory(base,parent:nil,repo:true,links:0)!
            for n in 1...10 {
                let path = base + "/review/\(n)/build"
                let scope = collector.directory(path,parent:parent,repo:false,links:0)!
                collector.add(scope,directory:path,name:"output",bytes:Int64(n),changed:scan.at-40*86400,links:1,duplicate:false)
            }
            let index = collector.finish(at:scan.at)
            precondition(index.omittedFiles == 8 && index.omittedBytes == 40)
            precondition(index.parts.map(\.bytes) == [8,7])
            var source = scan, evidence = first, guardGroup = template
            source.residueID = index.id
            evidence.residueID = index.id
            evidence.busyRoots = []
            evidence.protected = []
            guardGroup.members = [Member(path:base + "/REVIEW/8",bytes:8,verdict:"geschützt",reasons:[])]
            evidence.measures = [guardGroup]
            func projection() -> [ResidueReport.Row] {
                ResidueReport(scan:source,index:index,advice:evidence,protection:Protection(),options:[],actions:[])!.rows
            }
            precondition(evidence.scanAt != source.at)
            precondition(projection().allSatisfy { $0.reason == "unverified" })
            evidence.scanAt = source.at
            precondition(projection().map(\.state) == ["protected","review"])
            guardGroup.members[0].path = base + "/review/7/build/safe"
            evidence.measures = [guardGroup]
            precondition(projection().map(\.state) == ["review","protected"])
            evidence.busyRoots = nil
            precondition(projection().allSatisfy { $0.reason == "unverified" })
            evidence.busyRoots = []
            evidence.residueID = "outdated"
            precondition(projection().allSatisfy { $0.reason == "unverified" })
        }

        for n in [58,1000] {
            var measures: [Measure] = []
            for group in 0..<4 {
                var m = template
                m.id = "g\(group)"
                m.kind = ["tmp","cache","build","derived"][group]
                m.members = try stride(from:group,to:n,by:4).map { i in
                    let path = root + "/probe/\(i)"
                    try files.createDirectory(atPath:path,withIntermediateDirectories:true)
                    return Member(path:path,bytes:gb,verdict:"neu erzeugbar",reasons:[],privateBytes:i < 32 ? gb : 0,
                                  stamp:DirectoryStamp.read(path))
                }
                measures.append(m)
            }
            let evidence = Advice(at:now,scanAt:scan.at,target:200*gb,free:60*gb,missing:140*gb,measures:measures,
                                  protected:[],plan:[],planLow:0,planHigh:0,notes:[],rulesVersion:Advice.version,policyRevision:1)
            try archive.save(evidence)
            free = 400*gb
            let entire = service.view()
            precondition(entire.missing == nil && entire.advice?.target == nil && entire.cleanup?.remaining == nil)
            precondition(entire.advice?.plan.count == 4 && entire.cleanup?.suggestedBytes == 32*gb)
            precondition(entire.cleanup?.options.filter(\.suggested).count == 32)
            if n == 58 {
                let c = entire.candidates().first { $0.option.suggested }!
                let area = SearchArea(areaID:SearchHistory.key(db,c.path,c.kind),path:c.path,kind:c.kind,
                    fingerprint:SearchHistory.signature(c.member,kind:c.kind,reason:"candidate"),reason:"candidate",bytes:gb)
                try db.recordArea(area,scan:scan.at,at:now,policy:1,outcome:"check_failed",own:nil,source:"test")
                let waiting = service.view()
                precondition(waiting.cleanup?.suggestedBytes == 31*gb && waiting.cleanup?.options.count == n)
                precondition(waiting.snapshot != entire.snapshot)
                let retry = StorageView(archive,now:now+300,free:free)
                precondition(retry.cleanup?.suggestedBytes == 32*gb)
                try db.recordArea(area,scan:scan.at,at:now+1,policy:1,outcome:"ready",own:gb,source:"test")
            }
            try archive.save(Settings(target:200*gb))
            let reached = service.view()
            precondition(reached.missing == 0 && reached.cleanup?.suggestedBytes == 0)
            precondition(reached.snapshot != entire.snapshot)
            free = 60*gb
            try service.view().publishRevision(to:db)
            for run in ["kalt","warm"] {
                let t = Date()
                let result = AgentResponse.envelope(now) { try StorageView(Archive(create:false),now:now,free:free).status() }
                let bytes = try jsonBytes(result.object).count
                let ms = Int(Date().timeIntervalSince(t)*1000)
                let data = result.object["data"] as! JSONObject
                precondition(bytes < 4096 && data["count"] as? Int == n && data["remaining"] as? Int64 == 108*gb)
                precondition((data["groups"] as? [JSONObject])?.count == 4 && data["suggestedPrivateBytes"] as? Int64 == 32*gb)
                print("\(n) Optionen, \(run), \(bytes) Byte, \(ms) ms")
            }
            if let binary = ProcessInfo.processInfo.environment["DISKMOTH_BENCHMARK"] {
                let runner = Process()
                runner.executableURL = URL(fileURLWithPath:"/usr/bin/env")
                runner.arguments = ["python3","Tests/trace-budget.py",binary,String(n)]
                try runner.run()
                runner.waitUntilExit()
                precondition(runner.terminationStatus == 0)
            }
            let legacy = agentReport(archive:archive,now:now,free:free)
            precondition(legacy.cleanup?.suggestedBytes == 32*gb)
            try archive.save(Settings())
        }
        // Leave current evidence for the transport checks.
        // An inline APFS file may have zero private blocks. Give the CLI fixture a measured allocation.
        try Data(repeating:42,count:Int(24*mib)).write(to:URL(fileURLWithPath:paths[0]+"/node_modules/paket.bin"))
        try db.changePolicy(expected:1,removing:"test")
        now = epoch()
        try refresh()
        let firstTarget = try service.perform(.resolve,AgentRequest(requestID:"claimFirst",gainGB:30)).data
        let firstID = firstTarget["resolutionID"] as! String
        let nextTarget = try service.perform(.resolve,AgentRequest(requestID:"claimSecond",gainGB:30)).data
        let secondID = nextTarget["resolutionID"] as! String
        let eligible = try service.perform(.resolution,AgentRequest(id:firstID,focus:"ready")).data
        let ids = (eligible["items"] as! [JSONObject]).map { $0["candidateId"] as! String }
        precondition(ids.count == 1)
        let frozen = eligible["snapshot"] as! String
        let beforeExposure = try db.scalar("SELECT sum(shownCount) FROM search_exposure")
        _ = try service.perform(.areas,AgentRequest(focus:"all"))
        _ = try service.perform(.resolution,AgentRequest(id:firstID))
        let afterExposure = try db.scalar("SELECT sum(shownCount) FROM search_exposure")
        precondition(beforeExposure != nil && beforeExposure == afterExposure)
        func bind(_ id: String, _ key: String) throws -> PreparedPlan {
            try service.prepare(AgentRequest(candidates:ids,snapshot:frozen,requestID:key,revision:1,resolution:id),store:db)
        }
        let bound = try bind(firstID,"firstPlan")
        do { _ = try bind(secondID,"secondPlan"); fatalError("Doppelte Reservierung") }
        catch let e as AgentError { precondition(e.code=="candidate_reserved" && e.status==4) }
        try db.expire(now+601)
        let secondPlan = try bind(secondID,"secondPlan")
        var rejected = try db.plan(secondPlan.id)
        try db.persist(&rejected,"cancelled")
        let remaining = try db.scalar("SELECT count(*) FROM plan_claims WHERE planID IN (?,?)",[secondPlan.id,bound.id])
        precondition(remaining=="0")
        try db.run("UPDATE resolutions SET nextCheckAt=?,currentJob='fixtureJob' WHERE id=?",[String(now+15),firstID])
        let timed = AgentResponse.envelope(now) {
            try service.perform(.resumeResolution,AgentRequest(requestID:"early",id:firstID,revision:1))
        }
        let refusal = timed.object["error"] as! JSONObject
        precondition(timed.status==4 && refusal["code"] as? String=="not_before" &&
            refusal["nextCheckAt"] as? Int==now+15 && refusal["jobID"] as? String=="fixtureJob")
        try db.closeResolution(firstID,revision:1,now:now)
        try db.closeResolution(secondID,revision:2,now:now)
        try service.view().publishRevision(to:db)
    }
}
