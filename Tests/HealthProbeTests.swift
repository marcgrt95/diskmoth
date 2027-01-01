import Foundation

/// Called by the synthetic health suite, never against the user's store.
enum HealthProbeTests {
    static func run() throws {
        // A dropped record could hide a writer. Keep device, inode, embedded
        // newline, decomposed accents and the last unterminated field intact.
        var handles = [OpenHandle]()
        forEachHandle(Data()) { _ in fatalError() }
        let stream = "p42\0cA\0\0\nf7\0au\0tREG\0D0xA\0i999\0s3000000000\0n/a\nb\0" +
            "\nf8\0tDIR\0n/e\u{301}\0\np45\0f9\0tREG\0n/end"
        forEachHandle(Data(stream.utf8)) { handles.append($0) }
        precondition(handles.map(\.pid) == [42,42,45] && handles.map(\.process) == ["A","A",""])
        precondition(handles.map(\.path) == ["/a\nb","/é","/end"] && handles[1].type == "DIR")
        precondition(handles[0].device == "0xA" && handles[0].inode == "999" && handles[0].access == "u")
        precondition(handles[0].bytes == 3_000_000_000 && handles[1].bytes == 0 && handles[2].inode.isEmpty)
        let input = Data(stream.utf8)
        for width in 1...input.count {
            var reader = HandleReader(), parsed = [OpenHandle]()
            for start in stride(from:0,to:input.count,by:width) {
                reader.feed(input[start..<min(start+width,input.count)]) { parsed.append($0) }
            }
            reader.finish { parsed.append($0) }
            precondition(reader.valid && reader.received && parsed.count == handles.count)
            for (a,b) in zip(parsed,handles) {
                precondition(a.pid == b.pid && a.process == b.process && a.path.utf8.elementsEqual(b.path.utf8))
                precondition(a.type == b.type && a.device == b.device && a.inode == b.inode && a.access == b.access && a.bytes == b.bytes)
            }
        }
        var bad = HandleReader()
        bad.feed(Data(repeating:1,count:(1 << 20)+1)) { _ in fatalError() }
        precondition(!bad.valid)
        var large = HandleReader(), count = 0
        let record = Data("p42\0cApp\0f9\0tREG\0n/tmp/fixture\0\n".utf8)
        var source = Data()
        for _ in 0..<12000 { source.append(record) }
        let piped = execute("/bin/cat",[],input:source,consume:{ large.feed($0) { _ in count += 1 } })
        large.finish { _ in count += 1 }
        precondition(piped?.status == 0 && piped?.output.isEmpty == true && count == 12000 && large.valid)
        let expired = Activity.capture(under:[scanRoot],deadline:.distantPast,objects:true)
        precondition(!expired.openFilesRead && expired.processes.contains { $0.pid == getpid() })
        func device(_ inode: UInt64 = 10, changed: Int = 100, off: Bool = true) -> SimDevice {
            SimDevice(udid:"id",name:"Test",runtime:"iOS",path:scanRoot,off:off,apps:[],changed:changed,data:inode)
        }
        var previous = device()
        previous.own = 4096; previous.measuredAt = 120
        precondition(device().acceptsSize(of:previous,at:120+OwnSize.lifetime-1))
        precondition(!device().acceptsSize(of:previous,at:120+OwnSize.lifetime))
        precondition(device().matchesSize(of:previous,at:120+OwnSize.lifetime))
        precondition(!device(20).matchesSize(of:previous,at:121))
        precondition(!device().acceptsSize(of:previous,at:119))
        precondition(!device(20).acceptsSize(of:previous,at:121))
        precondition(!device(changed:200).acceptsSize(of:previous,at:121))
        precondition(!device(off:false).acceptsSize(of:previous,at:121))
        var policy = Protection()
        let quiet = Activity(processListRead:true,openFilesRead:true)
        precondition(SimReset.hold(device(),policy,quiet) == nil)
        precondition(SimReset.hold(device(),policy,Activity()) == "activity_unknown")
        precondition(SimReset.hold(device(),policy,quiet,build:true) == "build_running")
        policy.paths = [scanRoot]
        precondition(SimReset.hold(device(),policy,quiet) == "keep")
        policy.unreadable = true
        precondition(SimReset.hold(device(),policy,quiet) == "policy_unreadable")
        host()
        let root = ProjectRoot(scanRoot + "/Worktrees/Probe/test")!
        let peer = ProjectRoot(scanRoot + "/Worktrees/Probe/peer")!
        try processes(root,peer)
        directories(root)
        try registry(root)
        guard let home = Archive.testLocation else { fatalError() }
        try pairedCoverage(Archive())
        let costs = home.appendingPathComponent("costs")
        setenv("DISKMOTH_HOME",costs.path,1)
        defer { setenv("DISKMOTH_HOME",home.path,1) }
        try statementCounts(Archive(costs))
    }

    private static func pairedCoverage(_ archive: Archive) throws {
        let now = 1_800_000_000, db = try AgentStore(archive.folder,write:true)
        try HealthFixture.populate(db,now:now,tasks:3)
        let reader = try AgentStore(archive.folder)
        func rows(_ health: JSONObject) -> [JSONObject] { (health["sinceUpdate"] as! JSONObject)["clients"] as! [JSONObject] }
        let good = try reader.health(days:7,now:now)
        precondition(rows(good).allSatisfy { $0["state"] as? String == "ok" })
        try db.run("DELETE FROM hook_events WHERE eventID IN ('codex_0_2','codex_1_1','claude_0_2','claude_1_1')")
        try db.run("UPDATE hook_events SET toolKey='T_codex_0' WHERE eventID='codex_1_2'")
        try db.run("UPDATE hook_events SET toolKey='T_claude_0' WHERE eventID='claude_1_2'")
        let mixed = try reader.health(days:7,now:now)
        precondition(rows(mixed).allSatisfy { $0["allPhases"] as? Bool == true && $0["state"] as? String == "partial" })
        for client in ["codex","claude"] {
            let counts = try HookCoverage.read(reader,client:client,since:now-180,through:now)
            precondition(counts.brokenTurns == 2 && counts.completeTurns == 1)
        }
        try db.run("DELETE FROM hook_events WHERE eventID NOT LIKE '%_2__'")
        func codex() throws -> JSONObject { rows(try reader.health(days:7,now:now))[0] }
        func expect(_ state: String, _ detail: String = "", line: Int = #line) throws {
            let c = try codex()
            precondition(c["state"] as? String == state,"line \(line) \(detail) expected \(state), got \(c)")
        }
        try expect("ok")
        for (change,undo) in [
            ("UPDATE hook_events SET toolKey='' WHERE eventID='codex_2_0'","UPDATE hook_events SET toolKey=NULL WHERE eventID='codex_2_0'"),
            ("UPDATE run_steps SET basis='registration' WHERE stepID='codex_2'","UPDATE run_steps SET basis='hook' WHERE stepID='codex_2'"),
            ("UPDATE hook_events SET seq=2 WHERE eventID='codex_2_2'","UPDATE hook_events SET seq=3 WHERE eventID='codex_2_2'"),
            ("UPDATE hook_events SET rootKey='other' WHERE eventID='codex_2_2'","UPDATE hook_events SET rootKey='root_codex' WHERE eventID='codex_2_2'"),
            ("UPDATE hook_events SET toolKey=NULL WHERE eventID='codex_2_2'","UPDATE hook_events SET toolKey='T_codex_2' WHERE eventID='codex_2_2'"),
            ("UPDATE run_steps SET coverage='baseline_missing' WHERE stepID='codex_2'","UPDATE run_steps SET coverage='unknown' WHERE stepID='codex_2'"),
            ("UPDATE run_steps SET startedAt=0 WHERE stepID='codex_2'","UPDATE run_steps SET startedAt=1799999881 WHERE stepID='codex_2'"),
            ("INSERT INTO run_steps(stepID,runID,toolKey,basis) VALUES('extra','R_codex_2','extra','hook')","DELETE FROM run_steps WHERE stepID='extra'")
        ] {
            try db.run(change)
            try expect("partial",change)
            try db.run(undo)
            try expect("ok",undo)
        }
        let edge = try HookCoverage.read(reader,client:"codex",since:now-119,through:now)
        precondition(edge.neutralTurns == 1 && edge.brokenTurns == 0 && !edge.consistent)
        let split = try HookCoverage.periods(reader,client:"codex",since:now-180,through:now,update:now-119)
        precondition(split.history.completeTurns == 1 && split.current.neutralTurns == edge.neutralTurns)
        // An update can fall between any pair of consecutive receipts.
        for start in [now-118,now-117] {
            let closed = try HookCoverage.read(reader,client:"codex",since:start,through:now)
            precondition(closed.neutralTurns == 1 && closed.brokenTurns == 0 && !closed.consistent)
        }
        try db.run("UPDATE hook_events SET seq=seq+1 WHERE client='claude'")
        try db.run("""
            INSERT INTO hook_events(eventID,client,clientVersion,turnKey,phase,seq,occurredAt,receivedAt,rootKey,
                                     payloadDigest,sessionID,state,attempts,updatedAt)
            SELECT 'early','claude',clientVersion,turnKey,phase,1,occurredAt-1,receivedAt-1,rootKey,
                   'example',sessionID,state,attempts,updatedAt FROM hook_events WHERE eventID='claude_2_0'
            """)
        let double = try HookCoverage.read(reader,client:"claude",since:now-119,through:now)
        precondition(double.neutralTurns == 1 && double.brokenTurns == 0)
        let full = try HookCoverage.read(reader,client:"claude",since:now-180,through:now)
        precondition(full.completeTurns == 1 && full.consistent)
        try db.run("UPDATE hook_events SET seq=6,occurredAt=? WHERE eventID='early'",[String(now-116)])
        let late = try HookCoverage.read(reader,client:"claude",since:now-180,through:now)
        precondition(late.brokenTurns == 1 && !late.consistent)
        try db.run("DELETE FROM hook_events WHERE eventID='early'")
        try db.run("UPDATE hook_events SET turnKey='other' WHERE eventID='codex_2_0'")
        let orphan = try HookCoverage.read(reader,client:"codex",since:now-119,through:now)
        precondition(orphan.brokenTurns == 1 && !orphan.consistent)
        try db.run("UPDATE hook_events SET turnKey='codex_2' WHERE eventID='codex_2_0'")
        try db.run("UPDATE hook_events SET clientVersion='3.0.r48' WHERE eventID='codex_2_1'")
        let legacy = try reader.health(days:7,now:now)
        precondition(rows(legacy)[0]["receiver"] as? String == "mixed" && rows(legacy)[0]["state"] as? String == "partial")
        precondition((legacy["clients"] as! [JSONObject])[0]["state"] as? String == "ok")
        try db.run("UPDATE hook_events SET clientVersion='3.0.r56',code='baseline_missing' WHERE client='codex' AND phase LIKE 'step%'")
        let missing = try codex()
        precondition(missing["baselineMissing"] as? Int == 2 && missing["errors"] as? Int == 0)
        try db.run("UPDATE hook_events SET code=NULL")
        try HealthFixture.add(db,client:"codex",index:3,phase:0,at:now-30)
        try HealthFixture.add(db,client:"codex",index:3,phase:1,at:now-29)
        try expect("ok")
        try db.run("UPDATE sessions SET heartbeatAt=? WHERE id='S_codex_3'",[String(now-300)])
        try expect("partial")
        try db.run("UPDATE sessions SET heartbeatAt=? WHERE id='S_codex_3'",[String(now-299)])
        try expect("ok")
        let open = try HookCoverage.read(reader,client:"codex",since:now-60,through:now)
        precondition(!open.consistent && open.openTurns == 1)
        try HealthFixture.add(db,client:"codex",index:3,phase:2,at:now-28)
        let crossing = try HookCoverage.read(reader,client:"codex",since:now-29,through:now)
        precondition(crossing.openTurns == 1 && crossing.brokenTurns == 0 && !crossing.consistent)
        try HealthFixture.add(db,client:"codex",index:3,phase:3,at:now-27)
        try expect("ok")
        try db.run("UPDATE hook_events SET state='recorded' WHERE eventID='codex_2_3'")
        try db.run("UPDATE hook_events SET state='recorded' WHERE eventID='codex_3_3'")
        let pending = try reader.health(days:7,now:now)
        let historical = (pending["clients"] as! [JSONObject])[0]
        precondition((historical["missingSignals"] as! [String]).contains("end") && rows(pending)[0]["allPhases"] as? Bool == false)
        try expect("pending")
        let panel = try TracePanel.read(reader,now:now,previous:nil)
        try db.run("UPDATE hook_events SET state='acknowledged' WHERE state='recorded'")
        let changed = try TracePanel.read(reader,now:now,previous:panel)
        let displayed = try JSONSerialization.jsonObject(with:Data(changed.health.utf8)) as! JSONObject
        precondition(rows(displayed)[0]["acknowledged"] as? Int == 8)
        let faults = archive.folder.appendingPathComponent("hooks-v3/faults")
        try Data("{".utf8).write(to:faults)
        chmod(faults.path,0o600)
        let damaged = try TracePanel.read(reader,now:now,previous:changed)
        let unknown = try JSONSerialization.jsonObject(with:Data(damaged.health.utf8)) as! JSONObject
        precondition(rows(unknown).allSatisfy { $0["state"] as? String == "unknown" })
        precondition((unknown["decision"] as! JSONObject)["queued"] is NSNull)
        try expect("unknown")
        let window = db.directory.appendingPathComponent("hook-window-v1")
        try JSONEncoder().encode(HookWindow(build:"50",archive:db.archiveID,since:now-500,counts:[:])).write(to:window)
        HookWindow.begin(db,now:now-180)
        precondition(HookWindow.read(db) == nil)
        func writeFaults(_ entries: JSONObject) throws {
            try JSONSerialization.data(withJSONObject:entries).write(to:faults,options:.atomic)
            chmod(faults.path,0o600)
        }
        let old: JSONObject = ["at":now-240,"code":"oversize","count":2,"client":"codex"]
        try writeFaults(["arbitrary":old])
        HookWindow.begin(db,now:now-180)
        HookWindow.begin(db,now:now-20)
        let active = HookWindow.read(db)!
        precondition(active.since == now-180 && active.build == AgentStore.build)
        try expect("ok")
        let past = try reader.health(days:7,now:now)
        precondition((past["clients"] as! [JSONObject])[0]["diagnosis"] as? String == "failing")
        let overflow = faults.deletingLastPathComponent().appendingPathComponent("overflow")
        try Data("1".utf8).write(to:overflow)
        // The wall clock must never decide which side of the build boundary this fixture lands on.
        try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(active.since-1))],ofItemAtPath:overflow.path)
        try expect("ok")
        let pastGap = try reader.health(days:7,now:now)
        precondition((pastGap["decision"] as! JSONObject)["queued"] is NSNull)
        try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(active.since))],ofItemAtPath:overflow.path)
        try expect("unknown")
        try FileManager.default.removeItem(at:overflow)
        try writeFaults(["one":old,"two":old])
        try expect("unknown")
        for (key,value) in [("count",0 as Any),("client","other" as Any),("code","bad" as Any),("at",-1 as Any)] {
            var invalid = old
            invalid[key] = value
            try writeFaults(["entry":invalid])
            try expect("unknown")
        }
        var decreased = old
        decreased["count"] = 1
        try writeFaults(["entry":decreased])
        try expect("unknown")
        var new = old
        new["at"] = now-1; new["count"] = 3
        try writeFaults(["entry":new])
        let failure = try reader.health(days:7,now:now)
        precondition(rows(failure)[0]["errors"] as? Int == 1 && rows(failure)[1]["state"] as? String == "ok")
        try writeFaults([:])
        for since in [now+1,now-30*86400-1] {
            let w = HookWindow(build:AgentStore.build,archive:db.archiveID,since:since,counts:[:])
            let r = try w.report(reader,now:now,queue:[])
            precondition((r["clients"] as! [JSONObject]).allSatisfy { $0["state"] as? String == "unknown" })
        }
    }

    private static func statementCounts(_ archive: Archive) throws {
        let now = 1_800_000_000, db = try AgentStore(archive.folder,write:true)
        try HealthFixture.populate(db,now:now,tasks:25)
        let reader = try AgentStore(archive.folder)
        let small = try reader.traced { _ = try reader.health(days:7,now:now) }
        try db.transaction {
            for client in ["codex","claude"] {
                for n in 25..<2500 {
                    for phase in 0..<4 { try HealthFixture.add(db,client:client,index:n,phase:phase,at:now-120+phase) }
                }
            }
        }
        let large = try reader.traced {
            let health = try reader.health(days:7,now:now)
            let result = (health["sinceUpdate"] as! JSONObject)["clients"] as! [JSONObject]
            precondition(result.allSatisfy { $0["acknowledged"] as? Int == 10000 && $0["state"] as? String == "ok" })
        }
        precondition(small == large && small > 0)
        let plan = try reader.rows("EXPLAIN QUERY PLAN "+HookCoverage.query,["codex",String(now-180),String(now)])
        precondition(plan.contains { $0.last?.contains("hook_time") == true })
        try JSONEncoder().encode(plan).write(to:archive.folder.appendingPathComponent("health-plan.json"))
        let panel = try TracePanel.read(reader,now:now,previous:nil)
        let cached = try reader.traced { _ = try TracePanel.read(reader,now:now,previous:panel) }
        precondition(cached == 3)
        let window = HookWindow.read(reader)!
        let empty = try reader.traced { _ = try window.report(reader,now:now,queue:[]) }
        func queued(_ i: Int,_ phase: String = "begin") -> HookDelivery {
            HookDelivery(eventID:"q_\(i)",client:"codex",turnKey:"t_\(i)",phase:phase,root:scanRoot,task:"coding",
                         variant:"unknown",outcome:"open",hookVersion:"3.0",toolKey:nil,seq:1,occurredAt:now,partial:false,ambiguous:false,objects:[])
        }
        let duplicate = queued(0)
        try db.run("UPDATE hook_events SET eventID='q_0' WHERE eventID='codex_0_0'")
        let conflict = try window.report(reader,now:now,queue:[duplicate])
        precondition((conflict["clients"] as! [JSONObject])[0]["state"] as? String == "unknown")
        try db.run("UPDATE hook_events SET payloadDigest=? WHERE eventID='q_0'",[try duplicate.payloadDigest()])
        let repeated = try window.report(reader,now:now,queue:[duplicate])
        precondition((repeated["clients"] as! [JSONObject])[0]["state"] as? String == "ok")
        try db.run("UPDATE hook_events SET eventID='codex_0_0' WHERE eventID='q_0'")
        var events = (0..<401).map { queued($0) }
        events.append(queued(0))
        let batches = try reader.traced {
            let result = try window.report(reader,now:now,queue:events)
            let first = (result["clients"] as! [JSONObject])[0]
            precondition(first["received"] as? Int == 10401 && first["pending"] as? Int == 401)
        }
        precondition(batches == empty+2)
        let ambiguous = try window.report(reader,now:now,queue:[queued(0),queued(0,"end")])
        precondition((ambiguous["clients"] as! [JSONObject])[0]["state"] as? String == "unknown")
        print("20 000 Meldungen geprüft. SQL-Aufrufe",large,"bei unverändertem Stand",cached)
    }

    private static func host() {
        let span = UInt64((10 / HealthHost.secondsPerTick).rounded())
        let old = HealthHost(at:100,continuous:1,ticks:.init(user:UInt32.max,system:5,idle:30,nice:2),
                             disks:[1:.init(read:500,written:200),2:.init(read:0,written:0)])
        var now = HealthHost(at:110,continuous:1+span,ticks:.init(user:0,system:6,idle:36,nice:2),
                             disks:[1:.init(read:1_000,written:400),2:.init(read:500,written:0)])
        func sample(_ previous: HealthHost? = old) -> HealthSample {
            var value = HealthSample(at:now.at,free:0)
            now.interval(since:previous,awake:span,into:&value)
            return value
        }
        precondition(sample(nil).cpu == nil && sample(nil).writePerSecond == nil)
        precondition(sample().cpu == 25)
        precondition(abs(sample().readPerSecond! - 100) < 0.001 && abs(sample().writePerSecond! - 20) < 0.001)
        now.disks[2] = nil
        now.disks[3] = .init(read:20_000_000,written:0)
        precondition(sample().writePerSecond == nil && sample().cpu == 25)
        now.disks = [1:.init(read:10,written:250),2:.init(read:0,written:0)]
        precondition(sample().readPerSecond == nil)
        now.continuous += span
        now.at += 10
        precondition(sample().elapsed == nil && sample().cpu == nil)
        now.continuous -= span
        precondition(sample().elapsed == nil)
    }

    private static func processes(_ root: ProjectRoot, _ peer: ProjectRoot) throws {
        var workload = ProcessCounter(started:50,written:0,process:"swift",path:"/bin/swift",parent:10,
            read:1_000,user:100,system:20,footprint:50_000,processKey:"child",own:true,startedAt:160)
        var old = workload
        old.user = 70
        old.system = 10
        old.read = 100
        let wrapper = ProcessCounter(started:40,written:0,process:"daemon",path:"/bin/daemon",parent:8)
        let agent = ProcessCounter(started:5,written:0,process:"Codex",path:"/Applications/Codex.app/bin/agent",parent:1)
        let live = HealthJob(id:"S_active",client:"codex",root:root,pid:10,start:40,state:"active",openStep:155,lastStep:155)
        let finished = HealthJob(id:"S_active",client:"codex",root:root,pid:10,start:40,state:"finished",lastStep:196)
        let hook = HealthJob(id:"S_hook",client:"codex",root:root,pid:123,start:55,state:"active",openStep:155,lastStep:155)
        let other = HealthJob(id:"S_other",client:"codex",root:root,pid:124,start:56,state:"active",openStep:155,lastStep:155)
        var batch = ProcessBatch(current:[8:agent,10:wrapper,19:workload],previous:[19:old],tick:200,since:100,count:4)
        var attribution = HealthAttribution()
        func read(_ jobs: [HealthJob]?, _ roots: [Int32:ProjectRoot] = [:]) -> HealthProcess {
            var value = HealthSample(at:200,free:1,elapsed:10)
            attribution.apply(batch,to:&value,jobs:jobs,roots:roots,cores:4)
            precondition(value.processes.count == batch.current.count)
            precondition(value.unreadable == 4 - batch.current.count)
            return value.processes.first { $0.pid == 19 }!
        }
        let child = read([live,other])
        precondition(child.cpu == 10 && child.readPerSecond == 90 && child.writePerSecond == 0)
        precondition(child.footprint == 50_000 && child.sessionID == live.id && child.app == "Codex")
        precondition(child.lastStepAt == 155 && child.attribution == "session" && child.worktree == "test")
        let outer = HealthJob(id:"S_outer",client:"codex",root:peer,pid:8,start:5,state:"active")
        let nested = read([outer,live],[8:peer])
        precondition(nested.sessionID == live.id && nested.worktree == root.worktree)
        let shared = HealthJob(id:"S_shared",client:"codex",root:peer,pid:10,start:40,state:"active")
        let duplicate = HealthJob(id:"S_duplicate",client:"codex",root:root,pid:10,start:40,state:"active")
        precondition(read([outer,live,shared],[8:peer]).sessionID == nil)
        precondition(read([live,shared],[19:peer]).sessionID == shared.id)
        precondition(read([live,duplicate],[19:root]).sessionID == nil)
        precondition(read([live,shared],[19:root]).sessionID == live.id)
        batch.current[10] = nil
        let blocked = read(nil)
        precondition(blocked.sessionState == nil && blocked.sessionID == nil)
        precondition(attribution.sessions["child"] == live.id)
        let stale = HealthJob(id:live.id,client:"codex",root:root,pid:10,start:40,state:"uncertain")
        precondition(read([stale]).sessionState == nil && attribution.sessions["child"] == live.id)
        let orphan = read([finished])
        precondition(orphan.sessionState == "finished" && orphan.sessionID == live.id)
        let data = try JSONEncoder().encode(orphan)
        precondition(!String(decoding:data,as:UTF8.self).contains(root.path))

        // A new process with the same PID cannot inherit the prior child's
        // membership. Lifetime counters require a start inside this interval.
        batch.current[19] = ProcessCounter(started:60,written:300,process:"node",path:"/bin/node",parent:1,processKey:"new")
        precondition(read(nil).sessionID == nil && attribution.sessions.isEmpty)
        let replaced = read([finished])
        precondition(replaced.cpu == nil && replaced.writePerSecond == nil && replaced.sessionID == nil)
        batch.current[19] = ProcessCounter(started:120,written:300,process:"node",path:"/bin/node",parent:1,processKey:"newer")
        precondition(read([]).writePerSecond == 30)

        batch.current[10] = wrapper
        batch.current[19] = workload
        var later = live
        later.registeredAt = 170
        precondition(read([later]).sessionID == nil)
        let step = read([hook],[19:root])
        precondition(step.sessionID == hook.id && step.attribution == "step")
        let conflict = read([hook,other],[19:root])
        precondition(conflict.sessionID == nil && conflict.attribution == "ambiguous")
        precondition(read([hook],[19:peer]).sessionID == nil)
        precondition(read([hook],[10:root]).attribution == "ancestor")
        precondition(read([live],[19:peer]).attribution == "ambiguous")
        workload.startedAt = 140
        workload.read = 1
        batch.current[19] = workload
        precondition(read([hook],[19:root]).sessionID == nil && read([]).readPerSecond == nil)
        batch.current[10] = ProcessCounter(started:51,written:0,process:"Claude",path:"",parent:1)
        precondition(read([live]).sessionID == nil && read([]).app.isEmpty)
        batch.current[10] = ProcessCounter(started:49,written:0,process:"Claude",path:"",parent:1)
        precondition(read([hook],[19:root]).sessionID == nil && read([]).app == "Claude")
        batch.current[19] = ProcessCounter(started:50,written:0,process:"",path:"",parent:1)
        precondition(read([]).process.isEmpty)
        precondition(ProcessCounter.application("tool","/tmp/demo/.codex/worktrees/demo/bin/tool").isEmpty)
    }

    private static func directories(_ root: ProjectRoot) {
        let counter = ProcessCounter(started:5,written:0,process:"node",path:"/bin/node",parent:1,own:true)
        var batch = ProcessBatch()
        for pid: Int32 in 10...209 { batch.current[pid] = counter }
        var directories = HealthDirectories()
        var probes = Set<Int32>()
        let roots = directories.read(batch,writers:[],at:100,cwd:{ pid in
            probes.insert(pid)
            return pid == 10 || pid == 11 ? root.path : nil
        },start:{ $0 == 10 ? "5" : "6" })
        precondition(roots.count == 1 && roots[10]?.name == "Probe" && probes.count == HealthDirectories.budget)
        batch.previous = batch.current
        let next = directories.read(batch,writers:[],at:105,cwd:{ pid in
            precondition(pid == 10 || !probes.contains(pid))
            return nil
        })
        precondition(next.isEmpty)
        var rotation = HealthDirectories()
        var many = ProcessBatch()
        for pid: Int32 in 1...65 { many.current[pid] = counter }
        many.previous = many.current
        many.current[65]?.user = 200
        many.current[64]?.read = 900
        many.current[63] = ProcessCounter(started:5,written:800,process:"node",path:"/bin/node",parent:1,own:true)
        let one = rotation.read(many,writers:[],at:100,cwd:{ _ in root.path },start:{ _ in "5" })
        precondition(one.count == 64 && rotation.skipped == 1)
        precondition(one[65] != nil && one[64] != nil && one[63] != nil)
        let two = rotation.read(many,writers:[],at:105,cwd:{ _ in root.path },start:{ _ in "5" })
        precondition(two.count == 64 && rotation.skipped == 1 && Set(one.keys).union(two.keys).count == 65)
        let writer = Writer(pid:1,process:"node",app:"",written:100,cwd:root.path)
        let all = rotation.read(many,writers:[writer],at:110,cwd:{ _ in root.path },start:{ _ in "5" })
        precondition(all.count == 65 && rotation.skipped == 0)
    }

    private static func window(_ db: AgentStore,_ archive: Archive) throws {
        let dir = archive.folder.appendingPathComponent("hooks-v3")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let stub = dir.appendingPathComponent(String(repeating:"0",count:22)+"-"+String(repeating:"a",count:32))
        let part = stub.appendingPathExtension("sample"), event = stub.appendingPathExtension("json")
        try Data([1]).write(to:part)
        chmod(part.path,0o600)
        try Data([2]).write(to:event)
        HookDelivery.reapSamples(archive.folder)
        precondition(FileManager.default.fileExists(atPath:part.path))
        try FileManager.default.removeItem(at:event)
        let lock = open(dir.path,O_RDONLY|O_DIRECTORY)
        precondition(lock >= 0 && flock(lock,LOCK_EX|LOCK_NB) == 0)
        HookDelivery.reapSamples(archive.folder)
        precondition(FileManager.default.fileExists(atPath:part.path))
        close(lock)
        HookDelivery.reapSamples(archive.folder)
        precondition(!FileManager.default.fileExists(atPath:part.path))
        let salt = dir.appendingPathComponent("salt")
        try JSONEncoder().encode(String(repeating:"a",count:32)).write(to:salt)
        chmod(salt.path,0o600)
        func fault(_ count: Int,_ at: Int) throws {
            let file = dir.appendingPathComponent("faults")
            try JSONSerialization.data(withJSONObject:["old":["at":at,"code":"oversize","count":count,"client":"codex"]]).write(to:file)
            chmod(file.path,0o600)
        }
        try fault(33,90)
        HookWindow.begin(db,now:100)
        HookWindow.begin(db,now:120)
        let w = HookWindow.read(db)!
        precondition(w.since == 100)
        func result() throws -> JSONObject {
            let report = try w.report(db,now:180,queue:[])
            return (report["clients"] as! [JSONObject])[0]
        }
        var c = try result()
        precondition(c["state"] as? String == "silent")
        for (i,phase) in ["begin","step_begin","step_end","end"].enumerated() {
            try db.run("""
                INSERT INTO hook_events(eventID,client,turnKey,phase,occurredAt,payloadDigest,state,sessionID)
                VALUES(?,'codex','example',?,130,'example','acknowledged','S_fixture')
                """,[String(i),phase])
        }
        c = try result()
        precondition(c["receiver"] as? String == "legacy" && c["state"] as? String == "partial")
        for old in ["3.0.r51", "3.0.r52", "3.0.r53", "3.0.r53.links", "3.0.r54"] {
            try db.run("UPDATE hook_events SET clientVersion=? WHERE phase LIKE 'step_%'",[old])
            c = try result()
            precondition(c["receiver"] as? String == "legacy" && c["state"] as? String == "partial")
        }
        precondition(ScanPacing.delay(cpu:0,elapsed:0.012) == 0)
        precondition(ScanPacing.delay(cpu:1,elapsed:0.012) == 1.5)
        precondition(ScanPacing.delay(cpu:0.1*ScanPacing.share,elapsed:0.012) > 0)
        try db.run("UPDATE hook_events SET clientVersion='3.0.r56' WHERE phase='step_begin'")
        c = try result()
        precondition(c["receiver"] as? String == "mixed")
        try db.run("UPDATE hook_events SET clientVersion='3.0.r56' WHERE phase='step_end'")
        c = try result()
        precondition(c["receiver"] as? String == "current" && c["acknowledged"] as? Int == 4)
        try db.run("UPDATE hook_events SET code='baseline_missing',clientVersion='3.0.r48.transport' WHERE phase='step_end'")
        c = try result()
        precondition(c["state"] as? String == "partial" && c["allPhases"] as? Bool == true)
        precondition((c["baselineReasons"] as? [String:Int])?["transport"] == 1)
        precondition(c["baselineMissing"] as? Int == 1 && c["errors"] as? Int == 0)
        try db.run("UPDATE hook_events SET state='ambiguous' WHERE phase='step_begin'")
        c = try result()
        precondition(c["allPhases"] as? Bool == false && c["partial"] as? Int == 2)
        try db.run("UPDATE hook_events SET state='acknowledged', code=NULL")
        // Old silent records remain visible under sessions, outside the current count.
        try db.run("""
            INSERT INTO sessions(id,client,state,startedAt,heartbeatAt,ownerDigest,pid,processStart)
            VALUES('S_previous','codex','active',50,99,'previous',43,'889')
            """)
        try db.run("INSERT INTO runs(id,sessionID) VALUES('R_previous','S_previous')")
        c = try result()
        precondition(c["withoutSteps"] as? Int == 0)
        try db.run("UPDATE sessions SET heartbeatAt=170 WHERE id='S_previous'")
        c = try result()
        precondition(c["withoutSteps"] as? Int == 1)
        try db.run("DELETE FROM runs WHERE id='R_previous'")
        try db.run("DELETE FROM sessions WHERE id='S_previous'")
        try fault(34,160)
        c = try result()
        precondition(c["errors"] as? Int == 1 && c["state"] as? String == "failing")
        let past = HookDelivery.faults(db,since:0)
        precondition(past.first?.count == 34)
    }

    private static func registry(_ root: ProjectRoot) throws {
        guard let folder = Archive.testLocation, Archive.permitsTestConfirmation(paths:[root.path]) else { fatalError() }
        let location = folder.appendingPathComponent("probe-" + UUID().uuidString)
        let archive = try Archive(location)
        let db = try AgentStore(archive.folder,write:true)
        try FileManager.default.createDirectory(atPath:root.path,withIntermediateDirectories:true)
        let stamp = DirectoryStamp.read(root.path)!
        try db.run("""
            INSERT INTO sessions(id,client,state,startedAt,heartbeatAt,ownerDigest,pid,processStart)
            VALUES('S_fixture','codex','active',50,100,'test',42,'888')
            """)
        try db.run("INSERT INTO session_roots(sessionID,canonicalPath,device,inode) VALUES('S_fixture',?,?,?)",
                   [root.path,String(stamp.device),String(stamp.inode)])
        try db.run("INSERT INTO runs(id,sessionID) VALUES('R_fixture','S_fixture')")
        let extraRoot = try db.run("INSERT OR IGNORE INTO session_roots SELECT * FROM session_roots")
        let extraRun = try db.run("INSERT OR IGNORE INTO runs(id,sessionID) VALUES('R_another','S_fixture')")
        precondition(extraRoot == 0 && extraRun == 0)
        try db.run("INSERT INTO run_steps(stepID,runID,basis,startedAt) VALUES('step','R_fixture','hook',60)")
        func read(_ time: Int, tracking: Set<String> = []) throws -> [HealthJob] {
            try HealthJob.read(db,at:time,tracking:tracking)
        }
        let current = try db.toolCounts()["S_fixture"]
        let recording = TaskActivity(state:"active",quiet:nil,now:150,counts:current)
        precondition(recording.activity == "open" && recording.open == 1 && recording.capture == "joined_mid_task")
        precondition(TaskActivity(state:"active",quiet:nil,now:361,counts:current).activity == "open")
        let done = ["1","1","0","60","1"]
        precondition(TaskActivity(state:"active",quiet:nil,now:361,counts:done).activity == "idle")
        precondition(TaskActivity(state:"active",quiet:nil,now:360,counts:done).activity == "recent")
        precondition(TaskActivity(state:"uncertain",quiet:nil,now:500,counts:current).activity == "uncertain")
        precondition(TaskActivity(state:"uncertain",quiet:420,now:500,counts:current).activity == "orphan_candidate")
        precondition(TaskActivity(state:"active",quiet:nil,now:150,counts:nil).capture == "heartbeat_only")
        try db.run("INSERT INTO run_steps(stepID,runID,basis,startedAt) VALUES('manual','R_fixture','registration',145)")
        let filtered = try db.toolCounts()["S_fixture"]
        precondition(filtered == current)
        try db.run("DELETE FROM run_steps WHERE stepID='manual'")
        try window(db,archive)
        let job = try read(150).first!
        precondition(job.openStep == 60 && job.lastStep == 60 && job.start == 888)
        try db.run("UPDATE run_steps SET startedAt=49")
        let registering = try read(150)
        precondition(registering.first?.openStep == 49)
        try db.run("UPDATE run_steps SET startedAt=10")
        let delayed = try read(150)
        precondition(delayed.first?.openStep == nil && delayed.first?.lastStep == nil)
        let stale = try read(400)
        precondition(stale.first?.state == "uncertain")
        try db.run("UPDATE run_steps SET endedAt=101")
        try db.run("UPDATE sessions SET endedAt=110,state='succeeded'")
        let untracked = try read(150)
        let tracked = try read(150,tracking:["S_fixture"])
        precondition(untracked.isEmpty && tracked.first?.state == "finished" && tracked.first?.lastStep == 101)
        try db.run("UPDATE session_roots SET inode='0'")
        let moved = try read(150,tracking:["S_fixture"])
        precondition(moved.isEmpty)
    }
}
