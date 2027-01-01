import Foundation

@main
struct HealthTests {
    static func main() throws {
        guard let folder = Archive.testLocation, folder.path.hasPrefix("/private/tmp/"),
              Archive.permitsTestConfirmation(paths:[scanRoot + "/fixture"]) else { fatalError() }
        var quiet = Watcher.QuietRoots()
        let root58 = "/fixture/build"
        func choose(_ at: Int,_ last: Int,_ available: Bool = true) -> [String] {
            quiet.select([[root58,String(last)]],at:at,available:available)
        }
        precondition(choose(100,0) == [root58])
        quiet.change("/fixture/build2/file",lost:false)
        precondition(choose(105,100).isEmpty)
        precondition(choose(110,100) == [root58])
        quiet.change("/fixture/Build/sub/file",lost:false)
        precondition(choose(115,110) == [root58])
        quiet.change("/fixture",lost:false)
        precondition(choose(120,115) == [root58])
        quiet.change("/unrelated",lost:true)
        precondition(choose(125,120) == [root58])
        precondition(choose(130,125,false) == [root58])
        precondition(choose(135,130) == [root58] && choose(140,0) == [root58])
        precondition(choose(110,140) == [root58])
        precondition(ScanPacing.adjustedShare(other:0) == ScanPacing.share)
        precondition(ScanPacing.adjustedShare(other:1) < ScanPacing.share && ScanPacing.adjustedShare(other:1) > 0)
        let schedule54 = RootSchedule()
        let missed54 = RunMeasurement.Value(state:"partial",bytes:nil,identity:nil)
        schedule54.record(["a":missed54],at:100)
        precondition(!schedule54.due("a",at:109) && schedule54.due("b",at:101))
        precondition(schedule54.due("a",at:110) && schedule54.due("a",at:99))
        schedule54.record(["a":missed54],at:110)
        precondition(!schedule54.due("a",at:129) && schedule54.due("a",at:130))
        schedule54.record(["a":RunMeasurement.Value(state:"measured",bytes:0,identity:"test")],at:130)
        precondition(schedule54.due("a",at:131))
        let archive = try Archive(folder)
        try compactScanChecks(archive.folder)
        let timelineFolder = folder.appendingPathComponent("hidden")
        try FileManager.default.createDirectory(at:timelineFolder,withIntermediateDirectories:true)
        var windows = [[Int]]()
        let timeline = HealthTimeline(folder:timelineFolder) { frames, failed in
            precondition(!failed)
            windows.append(frames.map(\.at))
        }
        let tick = epoch()-60
        timeline.setVisible(false)
        for t in [tick,tick+15,tick+30] { timeline.observe(reading(t)) }
        timeline.setVisible(true)
        timeline.setVisible(false)
        timeline.stop()
        let until = Date().addingTimeInterval(3)
        while windows.count < 6 && Date() < until { RunLoop.main.run(until:Date().addingTimeInterval(0.01)) }
        precondition(windows == [[],[tick],[tick+15],[tick+30],[tick,tick+15,tick+30],[tick+30]])
        try timelineBatches(Archive(folder.appendingPathComponent("batches")))
        // Missed timers must not cause a simultaneous burst. A manual
        // comparison pre-empts only its own slot. Shutdown drops the rest.
        var startup = StartupWork()
        precondition(startup.next == .panel && startup.pending(.advice))
        startup.complete(.twins)
        var elapsed = 0.0
        for expected in [StartupWork.Stage.panel,.advice,.stacks,.simulators,.maintenance] {
            precondition(startup.next == expected && expected.delay >= 2)
            elapsed += expected.delay
            startup.complete(expected)
        }
        precondition(elapsed >= 16 && startup.next == nil)
        startup = StartupWork()
        precondition(startup.release(.panel,scanning:true))
        for stage in [StartupWork.Stage.advice,.stacks,.twins,.simulators] {
            precondition(!startup.release(stage,scanning:true) && startup.pending(stage))
        }
        precondition(startup.next == .maintenance && startup.release(.maintenance,scanning:true))
        precondition(startup.next == .advice && startup.release(.advice,scanning:false))
        precondition(!startup.release(.advice,scanning:false))
        startup.finish()
        precondition(startup.next == nil)
        startup.afterInventory()
        startup.afterInventory()
        precondition(!startup.pending(.advice) && startup.next == .stacks)
        startup.complete(.twins)
        precondition(startup.release(.stacks,scanning:false))
        precondition(startup.next == .simulators && startup.release(.simulators,scanning:false))
        precondition(startup.next == nil)
        startup = StartupWork()
        startup.afterInventory()
        precondition(startup.next == .panel && startup.pending(.maintenance))
        let probes = BackgroundReads(start:100)
        precondition(probes.reserve(16,now:100) == 0)
        precondition(probes.reserve(16,now:100) == 1.0/128)
        precondition(probes.reserve(16,now:101) == 0)
        let allowance = BackgroundReads.Allowance()
        precondition(allowance.permits(540 << 20) && !allowance.permits(740 << 20))
        precondition(!allowance.permits(100 << 20))
        var feedback = BackgroundReads.Feedback()
        feedback.update(now:1,read:0)
        feedback.update(now:1.25,read:64 << 20)
        precondition(feedback.until == 9)
        feedback.update(now:2,read:64 << 20)
        precondition(feedback.until == 9)
        feedback.update(now:6,read:512 << 20)
        precondition(feedback.until == 65)
        feedback.update(now:6.25,read:0)
        precondition(feedback.until == 6.25)
        let warming = BackgroundReads(start:100)
        precondition(warming.rate(at:100) == 2 && warming.rate(at:120) == 2 && warming.rate(at:145) == 4)
        precondition(warming.reserve(1<<20,now:100) == 0 && warming.reserve(1<<20,now:100) == 0.5)
        let sharedLimit = BackgroundReads(start:0)
        sharedLimit.setHidden(true)
        precondition(sharedLimit.reserve(1 << 20,now:150) == 0)
        precondition(sharedLimit.reserve(1 << 20,now:150) == 2)
        sharedLimit.setHidden(false)
        precondition(sharedLimit.reserve(1 << 20,now:154) == 0)
        precondition(sharedLimit.reserve(1 << 20,now:154) == 0.25)
        try backgroundReads()
        try rules(archive)
        try diskAccess(archive)
        try HealthProbeTests.run()
        try analysis()
        alerts()
        try history(archive.folder)
        print("Health checks passed")
    }

    // One missing comma or a new array at a batch boundary loses the whole
    // history on restart. Compare with the original writer, including a slice
    // whose start index is nonzero and paths containing JSON punctuation.
    private static func timelineBatches(_ archive: Archive) throws {
        let writer = Writer(pid:42,process:"swift",app:"a/b",written:UInt64.max,
                            paths:["x], [\"\\\n","組/ä"],cwd:"/tmp/fixture")
        let fixture = (0..<517).map { i in
            Pulse(at:1000+i,free:Int64(i),elapsed:i%5,writers:i%2 == 0 ? []:[writer],
                  gapEvidence:i == 259 ? GapEvidence(reason:"sleep",sleepSeconds:230) : nil)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for n in [0,1,255,256,257,512,513] {
            let slice = fixture.dropFirst(3).prefix(n)
            let expected = try encoder.encode(Array(slice))
            let stream = try Archive.streamTimeline(slice)
            let plain = try (stream as NSData).decompressed(using:.lzfse) as Data
            precondition(plain == expected)
            try archive.save(Array(slice))
            let restored = try encoder.encode(archive.pulses())
            precondition(restored == expected)
        }
    }

    private static func backgroundReads() throws {
        precondition(StackDesk.recheckDelay(0) == 5 && StackDesk.recheckDelay(4) == 16)
        precondition(StackDesk.recheckDelay(45) == 60)
        let budget = BackgroundReads(), block = BackgroundReads.block
        // Two queues share one allowance. Idle time does not accumulate burst credit.
        precondition(budget.reserve(block,now:10) == 0)
        precondition(budget.reserve(block,now:10) == 1.0/32)
        precondition(budget.reserve(block,now:10) == 2.0/32)
        precondition(budget.reserve(block,now:15) == 0)
        let a = scanRoot+"/first", b = scanRoot+"/second"
        let bytes = Data(repeating:1,count:2*block+23)
        try bytes.write(to:URL(fileURLWithPath:a))
        try bytes.write(to:URL(fileURLWithPath:b))
        var amounts = [Int]()
        let preview = BackgroundReads.Preview(cancelled:{false},pace:{ amounts.append($0) })
        BackgroundReads.$preview.withValue(preview) {
            precondition(StackBytes.compare(a,b) == true)
            precondition(amounts.reduce(0,+) == bytes.count*2 && amounts.max() == block)
            amounts.removeAll()
            precondition(StackBytes.data(a) == bytes)
            precondition(amounts.reduce(0,+) == bytes.count)
        }
        // A second retention choice can ask the reverse question. The cache
        // belongs only to one automatic preview, never to a final check.
        amounts.removeAll()
        BackgroundReads.$preview.withValue(preview) {
            precondition(StackBytes.compare(b,a) == true && amounts.isEmpty)
        }
        let fresh = BackgroundReads.Preview(cancelled:{false},pace:{ amounts.append($0) })
        BackgroundReads.$preview.withValue(fresh) { precondition(StackBytes.compare(a,b) == true) }
        precondition(amounts.reduce(0,+) == bytes.count*2)
        let stopped = BackgroundReads.Preview(cancelled:{true},pace:{ _ in fatalError() })
        BackgroundReads.$preview.withValue(stopped) { precondition(StackBytes.compare(a,b) == nil) }
        precondition(BackgroundReads.preview == nil && StackBytes.same(a,b))
        var changed = bytes
        changed[changed.endIndex-1] = 2
        try changed.write(to:URL(fileURLWithPath:b))
        amounts.removeAll()
        precondition(BackgroundReads.$preview.withValue(preview) { StackBytes.compare(a,b) } == false)
        precondition(amounts.reduce(0,+) == 4*65536)
        precondition(!StackBytes.same(a,b))
        try bytes.write(to:URL(fileURLWithPath:b),options:.atomic)
        changed = bytes
        changed[changed.count / 2] = 3
        try changed.write(to:URL(fileURLWithPath:b),options:.atomic)
        precondition(BackgroundReads.$preview.withValue(preview) { StackBytes.compare(a,b) } == false)
        try bytes.write(to:URL(fileURLWithPath:b),options:.atomic)
        var cancel = false
        let interrupted = BackgroundReads.Preview(cancelled:{cancel},pace:{ _ in cancel = true })
        precondition(BackgroundReads.$preview.withValue(interrupted) { StackBytes.compare(a,b) } == nil)
        cancel = false
        precondition(BackgroundReads.$preview.withValue(interrupted) { StackBytes.compare(a,b) } == nil)
        let all = Data((0...255).map(UInt8.init))
        precondition(digestHex(all) == all.map { String(format:"%02x",$0) }.joined())
        precondition(digestHex(all.suffix(2)) == "feff" && digestHex(Data()).isEmpty)
    }

    private static func rules(_ archive: Archive) throws {
        let path = scanRoot+"/Documents/Code-Projekte/Demo"
        try FileManager.default.createDirectory(atPath:path,withIntermediateDirectories:true)
        let stamp = DirectoryStamp.read(path)!
        let moved = SessionLock(path:"/missing",code:"session_uncertain",id:"m",movedDevice:stamp.device,movedInode:String(stamp.inode))
        let mixed = SessionLock(path:"/a/b",code:"mixed_parent",id:"p")
        let locks = [mixed,moved,SessionLock(path:"/Ä/Kit",code:"keep",id:"k"),
                     SessionLock(path:"/a/b/dev",code:"keep",id:"d"), SessionLock(path:path,code:"keep",id:"t")]
        for list in [locks,Array(locks.reversed()),locks+[SessionLock(path:"/",code:"keep",id:"root")]] {
            let rule = RuleIndex(locks:list), merge = RuleIndex(locks:list,merge:true)
            for target in ["/","/A","/a","/a/b","/a/b/tmp","/a/b/Dev/1","/ä/kit","/Ä/kitten","/A\u{308}/kit/files",path+"/x","/unknown"] {
                precondition(rule.match(target)?.id == list.first(where: { $0.covers(target) })?.id)
                let key = folded(target)
                let slow = list.first { lock in
                    let root = folded(lock.path)
                    return lock.code != "mixed_parent" && isUnder(key,root) || isUnder(root,key) ||
                        lock.movedDevice != nil && lock.covers(target)
                }
                precondition(merge.match(target,mergePath:key)?.id == slow?.id)
            }
        }
        let siblings = (0..<5000).map { "/x/\($0)/keep" }
        let scope = RuleIndex(siblings,both:true)
        for i in 0..<5000 {
            precondition(scope.contains("/x/\(i)") && !scope.contains("/x/\(i)/other"))
        }
        precondition(Monitor.scanDelay(duration:2) == 300 && Monitor.scanDelay(duration:100) == 600)
        let file = path+"/sample"
        try Data(count:300000).write(to:URL(fileURLWithPath:file))
        let entry = TwinIndex.File.read(file)!, book = HashBook(archive)
        let quick = String(repeating:"ab",count:32)
        book.note(entry,quick,sample:true)
        book.save()
        let next = HashBook(archive)
        precondition(next.digest(entry,sample:true) == quick && next.digest(entry) == nil)
        try Data(count:300001).write(to:URL(fileURLWithPath:file))
        precondition(next.digest(TwinIndex.File.read(file)!,sample:true) == nil)
    }

    private static func diskAccess(_ archive: Archive) throws {
        precondition(DiskAccessProbe.measure() == nil) // Test root, never the system database.
        let fixture = archive.folder.appendingPathComponent("probe")
        precondition(DiskAccessProbe.probe(fixture.path, owner: getuid()) == nil)
        precondition(DiskAccessProbe.failure(EPERM) == false)
        for error in [ENOENT, EACCES, ELOOP, EMFILE, EIO] {
            precondition(DiskAccessProbe.failure(error) == nil)
        }
        try Data().write(to: fixture)
        precondition(DiskAccessProbe.probe(fixture.path, owner: getuid()) == true)
        precondition(DiskAccessProbe.probe(fixture.path, owner: getuid() + 1) == nil)
        precondition(DiskAccessProbe.probe(archive.folder.path, owner: getuid()) == nil)
        let link = archive.folder.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture)
        precondition(DiskAccessProbe.probe(link.path, owner: getuid()) == nil)

        func displayed() -> Bool? { freshness(archive: archive, pulses: []).fullDiskAccess }
        precondition(displayed() == nil)
        archive.claim()
        defer { archive.release() }
        precondition(displayed() == nil)
        for value: Bool? in [true, false, nil, true] {
            archive.publishDiskAccess(value)
            precondition(displayed() == value)
            let other = try Archive(archive.folder, create: false)
            precondition(freshness(archive: other, pulses: []).fullDiskAccess == value)
        }
        let marker = archive.folder.appendingPathComponent("app.access")
        for invalid in ["\(getpid())/stale/1", "invalid", ""] {
            try Data(invalid.utf8).write(to: marker)
            precondition(displayed() == nil)
        }
        archive.publishDiskAccess(true)
        archive.release()
        precondition(!FileManager.default.fileExists(atPath: marker.path) && displayed() == nil)
        archive.publishDiskAccess(true) // Leftover after a crash without a live monitor.
        precondition(displayed() == nil)
    }

    private static func reading(_ at: Int, cpu: Double = 25) -> HealthSample {
        HealthSample(at:at,free:60 * gb,elapsed:15,cpu:cpu,readPerSecond:0,writePerSecond:0,
                     memoryUsed:30 * gb,memoryTotal:32 * gb,swapUsed:12 * gb,pressure:"normal",thermal:"nominal")
    }

    private static func worker(_ n: Int, _ project: String = "Sample") -> HealthProcess {
        HealthProcess(pid:Int32(n),processKey:"key-\(n)",process:"xctest",app:"Codex",project:project,
                      sessionID:"S_\(n)",sessionState:"active",attribution:"session",cpu:10,
                      readPerSecond:0,writePerSecond:0,footprint:400_000,lastStepAt:1)
    }

    private static func analysis() throws {
        var analysis = HealthAnalysis()
        let first = analysis.observe(reading(0))
        precondition(first.advice == "unknown" && first.gap)
        let stable = analysis.observe(reading(15))
        precondition(stable.reason == "normal" && stable.swapDelta == 0 && stable.advice == "go")
        precondition(analysis.observe(reading(30,cpu:97)).reason == "busy")
        precondition(analysis.observe(reading(45,cpu:80)).reason == "busy")
        let high = analysis.observe(reading(60,cpu:96))
        precondition(high.reason == "cpu" && high.duration == 30 && high.advice == "wait")
        let gap = analysis.observe(reading(130,cpu:99))
        precondition(gap.gap && gap.swapDelta == nil && gap.reason == "warming")
        var sample = reading(145)
        sample.pressure = "warning"
        sample.swapUsed = 13 * gb
        let pressure = analysis.observe(sample)
        precondition(pressure.reason == "memory" && pressure.advice == "wait" && pressure.swapDelta == gb)
        sample = reading(160)
        sample.thermal = "serious"
        precondition(analysis.observe(sample).reason == "thermal")
        sample = reading(175)
        sample.pressure = nil
        precondition(analysis.observe(sample).advice == "unknown")
        for (resource, start) in [("gpu",190),("io",250)] {
            for t in stride(from:start,through:start+30,by:15) {
                sample = reading(t)
                if resource == "gpu" { sample.gpu = 95 }
                else { sample.writePerSecond = 400_000_000 }
                let observation = analysis.observe(sample)
                if t == start+30 { precondition(observation.reason == resource && observation.advice == (resource == "io" ? "watch" : "limit")) }
            }
        }
        var a = worker(1), b = worker(2)
        b.cpu = nil
        b.sessionClient = "Claude"
        a.writePerSecond = 123
        var other = worker(3,"B")
        other.app = "Claude"
        other.footprint = 2_000_000
        other.sessionID = nil
        other.attribution = "ambiguous"
        sample = reading(295)
        sample.processes = [a,b,other]
        sample.pressure = "warning"
        let frame = analysis.observe(sample)
        let app = frame.groups.first { $0.kind == "app" && $0.name == "Codex" }!
        precondition(app.count == 2 && app.cpu == 10 && app.write == 123 && app.ram == 800_000)
        precondition(frame.groups.first?.name == "Claude")
        precondition(app.partial && app.writtenBytes == 1845 && app.observedSince == 280)
        precondition(frame.unassignedCPU == 5)
        sample.at += 15
        let again = analysis.observe(sample)
        precondition(again.groups.first { $0.name == "Codex" }?.writtenBytes == 3690)
        sample.at += 120
        precondition(analysis.observe(sample).groups.first { $0.name == "Codex" }?.writtenBytes == nil)
        precondition(analysis.observe(reading(sample.at+15,cpu:84)).advice == "watch")
        precondition(frame.groups.filter { $0.kind == "session" }.count == 2)
        precondition(frame.groups.first { $0.sessionID == b.sessionID }?.name.hasPrefix("Claude · ") == true)
        precondition(frame.groups.first { $0.kind == "project" && $0.name == "B" }?.attribution == "ambiguous")
        let data = String(decoding:try JSONEncoder().encode(frame),as:UTF8.self)
        precondition(!data.contains("processKey") && !data.contains("pid") && !data.contains("key-"))
        let panel = HealthPanel([first,stable],known:[first.at],expanded:true,menu:true,saveFailed:false,now:20)
        precondition(panel.order == [0,15] && panel.samples.count == 1 && !panel.stale)
        let home = HealthPanel([first,stable],known:[],expanded:false,menu:false,saveFailed:true,now:66)
        precondition(home.order == [15] && home.stale && home.saveFailed)
    }

    private static func alerts() {
        func detect(_ process: HealthProcess, extra: [HealthProcess] = []) -> [HealthFrame.Alert] {
            var analysis = HealthAnalysis()
            var frame: HealthFrame?
            for at in stride(from:500,through:815,by:15) {
                var s = reading(at)
                s.processes = [process] + extra
                frame = analysis.observe(s)
            }
            precondition(analysis.observe(reading(1000)).alerts.isEmpty)
            return frame!.alerts
        }
        var idle = worker(1)
        idle.cpu = 0
        precondition(detect(idle).first?.kind == "idle")
        var peer = worker(2)
        peer.sessionID = idle.sessionID
        peer.writePerSecond = 20
        precondition(detect(idle,extra:[peer]).isEmpty)
        idle.process = "claude"
        precondition(detect(idle).isEmpty)
        idle.cpu = 98
        precondition(detect(idle).first?.kind == "busy")
        idle.cpu = 0
        idle.sessionState = "finished"
        idle.isListener = true
        precondition(detect(idle).first?.kind == "server")
        idle.isListener = false
        precondition(detect(idle).first?.kind == "lingering")
        idle.attribution = "step"
        precondition(detect(idle).isEmpty)
        var watcher = ProcessWatch()
        for i in 1...4 {
            var row = worker(i)
            row.sessionID = "S_same"
            var s = reading(15*i)
            s.processes = [row]
            let alerts = watcher.check(s)
            if i < 4 { precondition(alerts.isEmpty) }
            else { precondition(alerts.first?.kind == "restart") }
        }
    }

    private static func history(_ folder: URL) throws {
        let start = epoch() - 8000
        let store = try HealthHistory(folder,write:true)
        var analysis = HealthAnalysis()
        let old = analysis.observe(reading(start-90_000))
        try store.record(old)
        var rows = [HealthFrame]()
        for delta in stride(from:0,through:7995,by:15) where !(7000...7300).contains(delta) {
            var s = reading(start+delta,cpu:delta > 7900 ? 98 : 35)
            s.processes = [worker(1)]
            if delta == 30 { s.cpu = 99 }
            if delta == 45 { s.memoryUsed = 31 * gb }
            if delta == 60 { s.swapUsed = 14 * gb }
            if delta == 75 { s.free = 20 * gb }
            let frame = analysis.observe(s)
            try store.record(frame)
            rows.append(frame)
        }
        let last = rows.last!
        let chart = try HealthHistory(folder).chart(now:last.at)
        precondition(chart.map(\.at) == HealthFrame.compact(rows,now:last.at).map(\.at))
        precondition(chart.count < 200 && chart.last?.at == last.at && chart.filter(\.gap).count == 2)
        let visible = Set(chart.map(\.at))
        for delta in [30,45,60,75] { precondition(visible.contains(start+delta)) }
        let plan = HealthReport(folder:folder,now:last.at)
        precondition(plan.action == "wait")
        var elapsed = 0.0
        let result = HealthReport.delay(seconds:7,folder:folder,uptime:{ elapsed },sleep:{ elapsed += $0 })
        precondition(result == .timeout)
        precondition(elapsed == 7)
        precondition(HealthReport(folder:folder,now:last.at+50).action == "unknown")
        precondition(HealthReport(folder:folder,now:last.at,at:start+7200).state == "missing")
        let history = HealthReport(folder:folder,now:last.at,at:start+30)
        precondition(history.state == "historical" && history.action == "unknown" && history.frame?.at == start+30)
        let archived = try store.lookup(at:old.at,now:last.at)
        precondition(archived == nil)
        let first = try store.claim(last.at)
        let second = try HealthHistory(folder,reserving:true).claim(last.at)
        precondition(first && !second)
        let staleAdmission = try store.claim(last.at-15)
        precondition(!staleAdmission)
        var backlog = HealthBacklog()
        for row in rows.suffix(61) { backlog.enqueue(row) }
        precondition(backlog.pending.count == 60 && backlog.pending[0].gap)
        do {
            try backlog.drain { _ in throw AgentError.store }
            fatalError()
        } catch { precondition(backlog.pending.count == 60) }
        var flushed = [Int]()
        backlog.drain { flushed.append($0.at) }
        precondition(flushed == rows.suffix(60).map(\.at) && backlog.pending.isEmpty)
        let gentle = analysis.observe(reading(last.at+15))
        try store.record(gentle)
        let renewed = try store.claim(gentle.at)
        precondition(renewed)
        let mode = try FileManager.default.attributesOfItem(atPath:folder.appendingPathComponent("load-v1.sqlite").path)
        precondition((mode[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let request = try ToolRegistry.parse(["health","--at",String(start+30),"--json"])
        precondition(request.1.at == start+30)
        for args in [["--at","-1"],["--at","2","--days","2"],["--at","1","--at","1"]] {
            do { _ = try ToolRegistry.parse(["health"]+args+["--json"]); fatalError() }
            catch { precondition((error as? AgentError)?.code == "invalid_arguments") }
        }
    }
}

extension HealthTests {
    static func compactScanChecks(_ folder: URL) throws {
        let key = ResidueIndex.Key(location:.init(project:"test",root:scanRoot),path:scanRoot,kind:"build")
        let part = ResidueIndex.Part(key:key)
        let encoder = JSONEncoder()
        let raw = try encoder.encode(part)
        let fields = try JSONSerialization.jsonObject(with:raw) as! [String:Any]
        precondition(fields["trace"] == nil && fields["pendingGit"] == nil && fields["sessionStorage"] == nil)
        var copy = try JSONDecoder().decode(ResidueIndex.Part.self,from:raw)
        copy.trace = ProjectTrace(firstSeen:10,unchangedSince:10)
        let populated = try encoder.encode(copy)
        let flat = try JSONSerialization.jsonObject(with:populated) as! [String:Any]
        precondition((flat["trace"] as? [String:Any])?["firstSeen"] as? Int == 10)
        let restored = try JSONDecoder().decode(ResidueIndex.Part.self,from:populated)
        copy.trace?.firstSeen = 12
        precondition(part.trace == nil && restored.trace?.firstSeen == 10 && copy.trace?.firstSeen == 12)
        print("part stride",MemoryLayout<ResidueIndex.Part>.stride)
        precondition(MemoryLayout<ResidueIndex.Part>.stride < 384)

        let root = folder.appendingPathComponent("aggregate")
        let fm = FileManager.default
        try fm.createDirectory(at:root.appendingPathComponent("sub"),withIntermediateDirectories:true)
        let file = root.appendingPathComponent("a")
        try Data(repeating:3,count:16384).write(to:file)
        try fm.linkItem(at:file,to:root.appendingPathComponent("sub/b"))
        try fm.createSymbolicLink(at:root.appendingPathComponent("alias"),withDestinationURL:file)
        try Data().write(to:root.appendingPathComponent("empty"))
        try Data(repeating:2,count:8192).write(to:root.appendingPathComponent("sub/c"))
        var options = ScanOptions(root:root.path,includeRoot:true)
        let normal = try inventory(options)
        options.totalsOnly = true
        let small = try inventory(options)
        precondition(normal.visible > 0 && normal.files >= 3 && normal.directories == 2)
        precondition(normal.visible == small.visible && normal.newBytes == small.newBytes)
        precondition(normal.files == small.files && normal.directories == small.directories)
        precondition(normal.deniedCount == small.deniedCount && small.entries.isEmpty)
    }
}
