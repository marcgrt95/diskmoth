import Foundation

@main
struct AnalysisTests {
    static func main() throws {
        let project = scanRoot+"/Documents/Code-Projekte/demo"
        guard Archive.testLocation != nil, Archive.permitsTestConfirmation(paths:[project]) else { fatalError() }
        let now = epoch()-30
        let archive = try Archive()
        let service = StorageService(archive:archive,clock:{now},capacityReading:{60*gb})
        let args = AgentRequest(project:"demo",task:"export",variant:"release")
        let empty = try service.perform(.forecast,args)
        precondition(empty.data["state"] as? String == "insufficient_history")
        precondition(!FileManager.default.fileExists(atPath:archive.folder.path+"/agent"))
        let db = try AgentStore(archive.folder,write:true)
        try loss(archive,now:now)
        try forecast(service,db,project:project,now:now,args:args)
        try reserve(service,db,project:project,now:now)
        try retention(db,archive,now:now)
        try audit(archive,now:now)
        try duplicates(db,project,now:now)
        try prevention(service,db,project,now:now)
        try jobs(db,service,archive,project:project,now:now)
        try continuation(archive,root:project,now:epoch())
        try storage(now:now)
    }

    static func storage(now: Int) throws {
        var logs = SessionStorage()
        for i in 0...7 {
            let bytes = SessionStorage.threshold + Int64(i)*10_000_000 + 1
            logs.record(tool:"codex",name:"private-marker.jsonl",allocated:bytes,logical:bytes,
                        changed:now-30*86400,now:now,singleLink:true)
        }
        for (link,size,changed) in [(false,10,now-40*86400),(true,20,now-40*86400),(true,10,0),(true,10,now+1)] {
            logs.record(tool:"claude",name:"private-marker.jsonl",allocated:10,logical:Int64(size),
                        changed:changed,now:now,singleLink:link)
        }
        let text = try encoded(logs)
        precondition(!text.contains("private-marker") && logs.olderPlainFiles == 8)
        precondition(logs.largeFiles == 8 && logs.largest.count == 5 && logs.largest.last?.minimumBytes == SessionStorage.threshold+30_000_000 && logs.largest.first?.ageWeeks == 4)
    }

    static func continuation(_ archive: Archive,root: String,now: Int) throws {
        let identity = GitInspection.identity(root)!
        func make(_ relative: String, _ id: String) -> ResidueIndex.Part {
            let key = ResidueIndex.Key(location:.init(project:"demo",root:root),path:root+"/"+relative,kind:"compiled")
            let trace = ProjectTrace(firstSeen:now,unchangedSince:now,git:"unknown")
            return .init(key:key,bytes:4096,files:1,trace:trace,pendingGit:.init(identity:id,head:nil))
        }
        var scan = try inventory(ScanOptions(root:scanRoot))
        let paths = [make("Makefile",identity),make("out",identity),make("stale","wrong")]
        var index = ResidueIndex(id:"resume",at:now,parts:paths,omittedBytes:0,omittedFiles:0,skippedLinks:0,
                                 sharedNames:0,limited:true,inspectionVersion:1)
        precondition(!GitInspection.advance(&index,until:.distantPast))
        precondition(GitInspection.progress(index).pending == 3)
        scan.at = now
        scan.residue = index
        scan.residueID = index.id
        scan.referencedPaths = paths.map { $0.key.path }
        try archive.save(scan)
        let reopened = try Archive(archive.folder)
        var next = reopened.residue(for:reopened.latest()!)!
        precondition(GitInspection.advance(&next,until:Date().addingTimeInterval(10)))
        let progress = GitInspection.progress(next)
        precondition(progress.pending == 0 && progress.checked == 2 && progress.unavailable == 1)
        precondition(next.parts[0].trace?.git == "tracked" && next.parts[1].trace?.git == "untracked")
        precondition(next.parts[2].trace?.git == "unknown" && next.limited == true)
        let saved = try reopened.saveContinuation(next)
        let repeated = try reopened.saveContinuation(next)
        precondition(saved && !repeated && reopened.latest()?.referencedPaths == scan.referencedPaths)
        precondition(reopened.residue(for:reopened.latest()!)?.gitRevision == 1)
        // A broken checkout eventually stops retrying, even across restarts.
        let broken = scanRoot+"/Documents/Code-Projekte/broken"
        try FileManager.default.createDirectory(atPath:broken,withIntermediateDirectories:true)
        try Data("invalid".utf8).write(to:URL(fileURLWithPath:broken+"/.git"))
        let badKey = ResidueIndex.Key(location:.init(project:"broken",root:broken),path:broken+"/out",kind:"compiled")
        var retry = index
        retry.parts = [.init(key:badKey,bytes:4096,files:1,trace:paths[0].trace,
                             pendingGit:.init(identity:GitInspection.identity(broken)!,head:nil)),paths[0]]
        for turn in 1...3 {
            precondition(GitInspection.advance(&retry,until:Date().addingTimeInterval(10)))
            let stats = GitInspection.progress(retry)
            precondition(stats.checked == 1 && stats.pending == (turn < 3 ? 1 : 0))
        }
        precondition(GitInspection.progress(retry).unavailable == 1)
        precondition(!GitInspection.advance(&retry,until:Date().addingTimeInterval(10)))
        scan.residueID = "another"
        scan.residue = nil
        try reopened.save(scan)
        next.gitRevision = 2
        let stale = try reopened.saveContinuation(next)
        precondition(!stale)
        print("Git-Fortsetzung, Neustart, Identitätswechsel und veraltete Ergebnisse geprüft.")
    }

    static func loss(_ archive: Archive, now: Int) throws {
        let a = now-3600, b = now-600
        var first = try inventory(ScanOptions(root:scanRoot))
        let path = scanRoot+"/Documents"
        first.at = a; first.from = a-10; first.visible = 20*gb; first.free = 95*gb
        first.entries = [Entry(path:path,bytes:gb,newBytes:0,group:"test",kind:"dir")]
        first.system = SystemReading(volumes:[Volume(id:"v",name:"VM",role:"VM",bytes:gb)])
        try archive.save(first)
        var second = first
        second.at = b; second.from = b-10; second.visible += 18*gb; second.free = 65*gb
        second.system = SystemReading(volumes:[Volume(id:"v",name:"VM",role:"VM",bytes:5*gb)],
            snapshots:[APFSSnapshot(name:"5 GB nicht zugeordnet",volume:"Data")],
            deleted:[OpenDeleted(path:"secret.mov",process:"secret",bytes:5*gb)])
        try archive.save(second)
        let probe = Probe(at:now-120,reason:"test",free:63*gb,drop:2*gb,seconds:1,since:b,
                          roots:[ProbeRoot(path:path,bytes:2*gb,complete:true)],changes:[])
        try archive.save([probe],now:now)
        try archive.save([Pulse(at:a,free:95*gb,elapsed:15,writers:[]),
            Pulse(at:b,free:65*gb,elapsed:15,writers:[Writer(pid:1,process:"secret",app:"a",written:UInt64(5*gb))])])
        func report() -> JSONObject {
            LossAnalysis.report(from:a,to:now,now:now,archive:archive,currentFree:{60*gb})
        }
        let data = report(), intervals = data["intervals"] as! [JSONObject]
        precondition(data["unexplained"] as? Int64 == 8*gb && intervals.count == 3)
        precondition(intervals[1]["residual"] as? Int64 == gb && data["pendingFreeLoss"] as? Int64 == 3*gb)
        let serialized = String(decoding:try jsonBytes(data),as:UTF8.self)
        precondition(!serialized.contains("secret") && serialized.contains("sample_gap") && serialized.contains("snapshots"))
        let historic = LossAnalysis.report(from:a,to:b,now:now,archive:archive,currentFree:{fatalError()})
        precondition(historic["pendingFreeLoss"] as? Int64 == 0)
        var different = second
        different.visible += 10*gb
        try archive.save(different)
        precondition(report()["unexplained"] as? Int64 == -2*gb)
        different.partial = true
        try archive.save(different)
        precondition(report()["unexplained"] is NSNull)
        different.partial = false; different.free = nil
        try archive.save(different)
        precondition(report()["unexplained"] is NSNull)
        different.free = second.free; different.system = nil
        try archive.save(different)
        precondition(report()["unexplained"] is NSNull)
        try archive.save(second)
        print("30 GB Verlust, 18 GB Pfade, 4 GB VM, 8 GB offen. Probe und 3 GB danach getrennt.")
    }

    static func forecast(_ service: StorageService,_ db: AgentStore,project: String,now: Int,args: AgentRequest) throws {
        let workspace = try Workspace(project,archiveID:db.archiveID)
        for i in 1...12 {
            let session = "S\(i)", run = "R\(i)", at = now-3000+i*20, peak = Int64(i)*gb
            try db.run("""
                INSERT INTO sessions(id,client,taskKind,projectID,project,worktreeID,gitHead,state,startedAt,
                    heartbeatAt,endedAt,ownerDigest,revision,pid,processStart)
                VALUES(?,'codex','export',?,'demo',?,?,'succeeded',?,?,?,'proof',0,1,'1')
                """,[session,workspace.projectID,workspace.worktreeID,workspace.head,String(at),String(at),String(at+10)])
            try db.run("INSERT INTO session_roots VALUES(?,?,?,?,'worktree')",
                       [session,project,String(workspace.stamp.device),String(workspace.stamp.inode)])
            try db.run("""
                INSERT INTO runs(id,sessionID,projectID,worktreeID,taskKind,variant,startedAt,endedAt,outcome,
                   freeStart,freeMinimum,freeEnd,observedPeak,sampleCount,maxGap,overlap,quality,netAllocated,blockers,bootOffset)
                VALUES(?,?,?,?,'export',?,?,?,'succeeded',60000000000,?,60000000000,?,3,5,?,'measured',0,'[]',1)
                """,[run,session,workspace.projectID,workspace.worktreeID,i == 11 ? "debug":"release",
                     String(at),String(at+10),String(60*gb-peak),String(peak),i == 12 ? "1":"0"])
            if [4,5,9,10,12].contains(i) {
                let report = try service.perform(.forecast,args).data
                precondition(report["n"] as? Int == min(i,10))
                if i < 5 { precondition(report["peakMedian"] is NSNull) }
                if i < 10 { precondition(report["expectedFreeLow"] is NSNull) }
                if i >= 10 {
                    precondition(report["peakMedian"] as? Int64 == 5_500_000_000)
                    precondition(report["peakP90"] as? Int64 == 9*gb && report["expectedFreeLow"] as? Int64 == 51*gb)
                    precondition(report["target"] is NSNull && report["reserveMet"] is NSNull && report["fitsObservedDemand"] as? Bool == true)
                }
                if i == 12 { precondition(report["excluded"] as? [String:Int] == ["overlap":1,"other_variant":1]) }
            }
        }
        let rows = try BuildRun.read(db,project:workspace.projectID,now:now)
        try db.run("UPDATE runs SET bootOffset=NULL WHERE id='R1'")
        let legacy = try BuildRun.read(db,project:workspace.projectID,now:now)
        precondition(legacy.first { $0.id == "R1" }?.exclusion == "sleep_unknown")
        try db.run("UPDATE runs SET bootOffset=1 WHERE id='R1'")
        let low = BuildForecast(rows,task:"export",variant:"release").report(free:gb,target:200*gb)
        precondition(low["possibleShortfall"] as? Int64 == 8*gb && low["reserveMet"] as? Bool == false)
        print("Prognose mit 0, 4, 5, 9 und 10 Läufen, Median 5,5 GB, P90 9 GB, Tiefststand 51 GB.")
    }

    static func reserve(_ service: StorageService,_ db: AgentStore,project: String,now: Int) throws {
        let id = try Workspace(project,archiveID:db.archiveID).projectID
        let planned = (id,"demo","export","release")
        let active = try service.startSession(AgentRequest(requestID:"parallel",client:"claude",root:project,
            task:"export",variant:"release"),db:db,proof:"local",paths:[project])
        let combined = try Reserve.read(db,now:now,free:215*gb,target:200*gb,planned:planned)
        precondition(combined.mode == "Videoschnitt" && combined.shortfall == 3*gb && combined.soloFree == 206*gb)
        precondition(combined.next == "wait_then_recheck" && combined.parallel.count == 1)
        let single = try service.beforeBuild(active,db:db)
        precondition(single.target == nil && single.headroom == single.free && single.shortfall == 0)
        let physical = try Reserve.read(db,now:now,free:10*gb,target:0,planned:planned)
        precondition(physical.target == nil && physical.shortfall == 8*gb && physical.next == "wait_then_recheck")
        let current = try service.perform(.preflight,AgentRequest(session:active.id))
        precondition(current.data["knownDemand"] as? Int64 == 9*gb)
        let byID = try service.perform(.preflight,AgentRequest(project:id,task:"export",variant:"release"))
        precondition(byID.data["knownDemand"] as? Int64 == 18*gb)
        precondition(single.parallel.isEmpty && single.knownDemand == 9*gb)
        let missing = try Reserve.read(db,now:now,free:300*gb,target:150*gb,planned:(id,"demo","other","debug"))
        precondition(missing.shortfall == nil && missing.projectedFree == nil && missing.next == "estimate_unknown")
        let stale = try Reserve.read(db,now:now+301,free:300*gb,target:150*gb,planned:planned)
        precondition(stale.unknown == 1 && stale.parallel.first?.uncertain == true && stale.projectedFree == nil)
        let absent = try Reserve.read(db,now:now,free:nil,target:100*gb)
        precondition(absent.projectedFree == nil && absent.next == "estimate_unknown")
        _ = try service.finishSession(active,db:db,outcome:"cancelled")
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE id=?",[active.id])
        let io = Writer(pid:42,process:"godot",app:"Claude",written:UInt64(gb),cwd:project)
        let pulses = [0,15,150].map { Pulse(at:now-200+$0,free:gb,elapsed:15,writers:[io]) }
        let tracks = Mission.observed(pulses,from:now-300,to:now)
        precondition(tracks.count == 2 && tracks[0].written == 2*gb && tracks[0].growth == nil)
        precondition(tracks.allSatisfy { $0.sessionID == nil && $0.state == "observed" })
        var foreign = io
        foreign.paths = [scanRoot+"/tmp/output"]
        let elsewhere = Pulse(at:now,free:gb,elapsed:15,writers:[foreign])
        precondition(Mission.observed([elsewhere],from:now-60,to:now).isEmpty)
        print("Zwei Spitzen, Warteoption, unklare Session, fehlende Kapazität und getrennte Schreibspuren geprüft.")
    }

    static func retention(_ db: AgentStore,_ archive: Archive,now: Int) throws {
        let base = scanRoot+"/tmp/cache", files = FileManager.default
        try files.createDirectory(atPath:base,withIntermediateDirectories:true)
        let stamp = DirectoryStamp.read(base)!
        let t = now-604800
        for i in 0...8 {
            let item = PreparedPlan.Item(candidateID:"k\(i)",path:base+"/data\(i)",kind:"cache",stamp:stamp,manifestDigest:"old",
                allocated:10*gb,estimatedPrivateBytes:10*gb,scope:OutcomeScope(projectID:"local",project:"local",worktreeID:"local"))
            let at = i < 7 ? t-i*86400 : t
            try db.recordRemoval(item,action:"a",at:at)
            if i < 7 {
                try db.run("INSERT INTO observations VALUES('a',?,604800,?,10000000000,?,'returned','measured',NULL)",
                           [item.candidateID,String(at+604800),i == 5 ? nil:i == 6 ? "11000000000":"8000000000"])
            }
        }
        try Data([1]).write(to:URL(fileURLWithPath:base+"/data8"))
        try db.observeOutcomes(archive,now:now)
        try db.observeOutcomes(archive,now:now)
        let samples = try RetentionAnalysis.read(db,now:now,horizon:604800)
        precondition(samples.count == 9)
        let beforeDue = try RetentionAnalysis.read(db,now:now-1,horizon:604800)
        precondition(beforeDue.count == 6)
        let byName = Dictionary(uniqueKeysWithValues:samples.map { ($0.path,$0) })
        precondition(byName[base+"/data0"]?.retained == 2*gb)
        precondition(byName[base+"/data5"]?.retained == nil && byName[base+"/data6"]?.state == "unknown")
        precondition(byName[base+"/data7"]?.retained == 10*gb && byName[base+"/data8"]?.state == "unknown")
        precondition(!RetentionAnalysis.Stats(samples:samples).qualified)
        let good = Array(samples.filter { $0.fraction != nil }.prefix(5))
        precondition(RetentionAnalysis.Stats(samples:good).qualified)
        let rows = [Member(path:base+"/first",bytes:10*gb,verdict:"neu erzeugbar",reasons:[],privateBytes:10*gb),
                    Member(path:base+"/other",bytes:6*gb,verdict:"neu erzeugbar",reasons:[],privateBytes:6*gb)]
        let measure = Measure(id:"m",kind:"cache",title:"Test",verdict:"neu erzeugbar",bytes:16*gb,
            protectedBytes:0,estimate:Estimate(open:false,basis:"test"),reason:"",evidence:[],step:"",how:[],
            consequences:"",action:"delete",members:rows,expected:0)
        let advice = Advice(at:now,scanAt:now,target:6*gb,free:0,missing:6*gb,measures:[measure],protected:[],
                            plan:[],planLow:0,planHigh:0,notes:[])
        let ranked = CleanupPlan(advice:advice,actions:[],missing:8*gb,now:now,
            ranks:[base+"/first":.init(fraction:0.2,seconds:10)])
        precondition(ranked.options.first?.path == base+"/other" && ranked.suggestedBytes == 10*gb)
        precondition(ranked.options.last?.retainedEstimate == 2*gb && ranked.remaining == 0)
        let small = CleanupPlan(advice:advice,actions:[],missing:gb,now:now,
            ranks:[base+"/other":.init(fraction:0.1,seconds:10)])
        precondition(small.suggestedBytes == 6*gb)
        var events = DecisionHistory.Events()
        events.cancelled = [86401,86403]
        precondition(!events.score.postponed)
        events.cancelled.append(172801)
        precondition(events.score.postponed)
        let skipped = CleanupPlan(advice:advice,actions:[],missing:8*gb,now:now,
            ranks:[base+"/first":.init(fraction:nil,seconds:nil,feedback:events.score)])
        precondition(skipped.suggestedBytes == 6*gb && skipped.options.count == 2 && skipped.remaining == 2*gb)
        let uncapped = CleanupPlan(advice:advice,actions:[],settings:Settings(),free:500*gb,now:now,
            ranks:[base+"/first":.init(fraction:nil,seconds:nil,feedback:events.score)])
        precondition(uncapped.suggestedBytes == 6*gb && uncapped.remaining == nil)
        events.removed = [172802,259201]
        precondition(!events.score.postponed && events.score.recurringChoice)
        let stats = try DecisionHistory(db,now:now).history(db,now:now)
        let item = stats.first { $0.kind == "cache" && $0.projectID == "local" }!
        precondition(item.absent == 1 && item.returned == 6 && item.unknown == 2)
        precondition(item.retainedBytes == 20*gb && item.measured == 6)
        let early = try RetentionAnalysis.read(db,now:now,horizon:3600)
        precondition(early.allSatisfy { $0.state == "late" })
        for i in 0...100 {
            let item = PreparedPlan.Item(candidateID:"skip\(i)",path:"relative/\(i)",kind:"cache",stamp:stamp,
                manifestDigest:"old",allocated:gb,estimatedPrivateBytes:gb,scope:nil)
            try db.recordRemoval(item,action:"invalid",at:t-1)
        }
        try db.observeOutcomes(archive,now:now)
        try db.observeOutcomes(archive,now:now)
        let count = try db.scalar("SELECT count(*) FROM observations WHERE actionID='invalid' AND state='unknown'")
        precondition(count == "303")
        print("Wiederkehr 10 minus 8 GB, Abwesenheit, Ersatz, fehlende und widersprüchliche Werte, verspätete Beobachtung.")
    }

    static func audit(_ archive: Archive, now: Int) throws {
        var scan = try inventory(ScanOptions(root:scanRoot))
        let root = scanRoot+"/Documents/Code-Projekte/demo"
        scan.at = now
        scan.files = 3
        scan.visible = 4*gb
        scan.entries = [Entry(path:root+"2",bytes:gb,newBytes:0,group:"test",kind:"dir")]
        scan.residueID = "fixture"
        var advice = Advice(at:now,scanAt:now,target:gb,free:0,missing:gb,measures:[],protected:[],
                            plan:[],planLow:0,planHigh:0,notes:[])
        advice.busyRoots = []
        advice.residueID = "fixture"
        let key = ResidueIndex.Key(location:.init(project:"demo",root:root),path:root+"/dist",kind:"compiled")
        let part = ResidueIndex.Part(key:key,bytes:gb,files:1,newest:now-10*86400)
        var index = ResidueIndex(id:"fixture",at:now,parts:[part],omittedBytes:0,omittedFiles:0,skippedLinks:0,
                                 sharedNames:0,limited:false,inspectionVersion:1)
        func check() -> CoverageAudit {
            let report = ResidueReport(scan:scan,index:index,advice:advice,protection:Protection(),options:[],actions:[])
            return CoverageAudit(scan:scan,report:report,advice:advice,options:[],candidates:[],previous:archive.auditHistory())
        }
        let partial = check()
        let codes = Set(partial.findings.map(\.code))
        precondition(codes.isSuperset(of:["no_rule_match","large_unindexed","large_uninspected"]))
        precondition(partial.indexedBytes == gb && partial.unassignedBytes == gb && partial.attributedFiles == 0)
        for kind in ["git","protected","managed"] {
            index.parts.append(.init(key:.init(location:key.location,path:root,kind:kind),bytes:gb,files:1))
        }
        scan.files = 4
        let mixed = check()
        precondition(mixed.excluded.count == 3 && mixed.excluded.values.allSatisfy { $0.largeCount == 1 && $0.largeBytes == gb })
        precondition(mixed.indexedFiles == 4 && mixed.eligibleFiles == 1 && mixed.eligibleBytes == gb && mixed.unassignedBytes == gb)
        precondition(mixed.findings.first { $0.code == "large_uninspected" }?.count == 1)
        index.parts.removeFirst()
        precondition(!check().findings.contains { $0.code == "large_uninspected" })
        index.parts = [part]
        try archive.saveAudit(.init(scanAt:now-10,counts:["no_rule_match":1]))
        precondition(check().newCodes.contains("large_unindexed") && !check().newCodes.contains("no_rule_match"))
        index.parts.append(part)
        let conflict = check()
        precondition(conflict.state == "conflict" && conflict.findings.first?.code == "duplicate_group")
        scan.visible = gb
        precondition(check().findings.contains { $0.code == "inventory_mismatch" })
        for i in 0...34 { try archive.saveAudit(.init(scanAt:now+i,counts:["fixture":i])) }
        precondition(archive.auditHistory().count == 30)
        print("Indexgrenzen, Abgleich, Doppelzählung, neue Lücken und Aufbewahrung geprüft.")
    }

    static func duplicates(_ db: AgentStore,_ project: String,now: Int) throws {
        let path = project+"/out", fm = FileManager.default
        try fm.createDirectory(atPath:path,withIntermediateDirectories:true)
        func write(_ name: String, _ byte: UInt8 = 65) throws {
            try Data(repeating:byte,count:Int(16*mib)).write(to:URL(fileURLWithPath:path+"/"+name))
        }
        try write("a.bin"); try write("b.bin"); try write("middle.bin")
        try fm.linkItem(atPath:path+"/a.bin",toPath:path+"/hard.bin")
        try fm.createSymbolicLink(atPath:path+"/link.bin",withDestinationPath:path+"/b.bin")
        try write("Original.mov")
        let middle = try FileHandle(forWritingTo:URL(fileURLWithPath:path+"/middle.bin"))
        try middle.seek(toOffset:UInt64(8*mib)); try middle.write(contentsOf:Data([99])); try middle.close()
        for name in ["sparse.bin","holes.bin"] {
            let url = URL(fileURLWithPath:path+"/"+name)
            try Data().write(to:url)
            let out = try FileHandle(forWritingTo:url)
            try out.truncate(atOffset:UInt64(17*mib)); try out.close()
        }
        let clone = clonefile(path+"/b.bin",path+"/clone.bin",0) == 0
        print("APFS-Klon",clone ? "angelegt":"nicht verfügbar")
        let roots = [DuplicateIndex.Root(path:path,kind:"package-cache")]
        func worker(_ limit: Int64 = 256*mib) -> DuplicateIndex {
            DuplicateIndex(db:db,project:"x",budget:limit,own:{ $0.contains("clone") ? 0 : 16*mib })
        }
        let partial = try worker(mib).build(roots:roots,scanAt:now,now:now)
        precondition(partial.reason == "increase_budget" && partial.resumeCursor == nil && partial.readBytes <= mib)
        let tight = try worker(16*mib).build(roots:roots,scanAt:now,now:now,resume:partial.resumeCursor)
        precondition(tight.readBytes == 16*mib && tight.reason == "read_budget")
        let small = try worker(16*mib).build(roots:roots,scanAt:now,now:now,resume:tight.resumeCursor)
        precondition(small.readBytes == 16*mib && small.remaining < tight.remaining)
        var resumed = small
        for _ in 0..<4 where resumed.resumeCursor != nil {
            resumed = try worker(16*mib).build(roots:roots,scanAt:now,now:now,resume:resumed.resumeCursor)
        }
        precondition(resumed.reason == "increase_budget" && resumed.resumeCursor == nil)
        precondition(resumed.groups.contains { $0.bytes == 16*mib && $0.objects >= 2 })
        let report = try worker().build(roots:roots,scanAt:now,now:now)
        let copies = report.groups.flatMap(\.copies)
        precondition(report.remaining == 0 && report.groups.contains { $0.sameInode == 1 && $0.objects >= 2 })
        precondition(!copies.contains { $0.path.hasSuffix("middle.bin") || $0.path.hasSuffix(".mov") || $0.path.hasSuffix("link.bin") })
        precondition(copies.contains { $0.path.hasSuffix("holes.bin") })
        if clone { precondition(copies.contains { $0.path.hasSuffix("clone.bin") && $0.privateBytes == 0 }) }
        let cached = try worker().build(roots:roots,scanAt:now,now:now)
        precondition(cached.readBytes == 0)
        try write("moving.bin")
        let changing = worker()
        var changed = false
        changing.afterBlock = { file in
            if !changed && file.hasSuffix("moving.bin") {
                changed = true
                let h = try! FileHandle(forWritingTo:URL(fileURLWithPath:file))
                try! h.write(contentsOf:Data([99])); try! h.close()
            }
        }
        let check = try changing.build(roots:roots,scanAt:now,now:now)
        precondition(changed && !check.groups.flatMap(\.copies).contains { $0.path.hasSuffix("moving.bin") })
        for i in 1...2 {
            let app = path+"/Demo\(i).app/Contents"
            try fm.createDirectory(atPath:app+"/MacOS",withIntermediateDirectories:true)
            try Data("plist".utf8).write(to:URL(fileURLWithPath:app+"/Info.plist"))
            try write("Demo\(i).app/Contents/MacOS/Demo",77)
            try fm.setAttributes([.posixPermissions:0o755],ofItemAtPath:app+"/MacOS/Demo")
        }
        let packages = try worker().build(roots:roots,scanAt:now,now:now)
        precondition(packages.groups.contains { $0.scope == "package" })
        try Data([1]).write(to:URL(fileURLWithPath:path+"/Demo2.app/Contents/extra.wav"))
        let mixed = try worker().build(roots:roots,scanAt:now,now:now)
        precondition(!mixed.groups.contains { $0.scope == "package" })
        print("Unabhängige Kopie, Hardlink, Sparse-Datei, Mitte, Änderung, Budget, Fortsetzung und Paketgrenze geprüft.")
    }

    static func prevention(_ service: StorageService,_ db: AgentStore,_ project: String,now: Int) throws {
        let exports = (1...3).map { ["export","release","out/App.app","sha","R\($0)","g\($0)","16000000","1","2"] }
        var changed = exports
        changed[2][3] = "other"
        precondition(Prevention.exports(changed).isEmpty && Prevention.exports(exports).count == 1)
        var reviews = (1...3).map { ["test","dev","review/run\($0)","R\($0)","333333333","1","2"] }
        precondition(Prevention.growth(reviews).isEmpty)
        reviews[2][4] = "333333334"
        precondition(Prevention.growth(reviews).count == 1 && Prevention.growth(Array(reviews.prefix(2))).isEmpty)
        let samples = (1...5).map { i in RetentionAnalysis.Sample(projectID:"p",kind:"cache",path:"/tmp/cache",
            state:i <= 4 ? "returned":"absent",removed:0,horizon:86400,observed:86400,baseline:gb,replacement:gb,rebuild:nil) }
        precondition(Prevention.caches(samples).count == 1 && Prevention.caches(Array(samples.prefix(4))).isEmpty)
        precondition(Prevention.caches([samples[4]]+Array(samples.dropFirst())).isEmpty)
        func peaks(_ n: Int, _ amount: Int64) -> [Prevention.Finding] {
            let runs = (0..<n).map { BuildRun(["R\($0)","x","debug","1","11",String(amount),"0",String(10*gb),
                String(10*gb-amount),String(10*gb),"succeeded","0","3","5","measured","[]","1"],now:now) }
            return Prevention.peaks(runs,paths:[:])
        }
        precondition(peaks(4,2*gb).isEmpty && peaks(5,2*gb-1).isEmpty && peaks(5,2*gb).count == 1)
        func assets(_ amount: Int64) -> [Prevention.Finding] {
            let copies = ["a","b"].map { DuplicateIndex.Copy(path:project+"/out/"+$0,object:$0,privateBytes:amount) }
            let group = DuplicateIndex.Group(id:"id",scope:"file",bytes:16*mib,copies:copies)
            return Prevention.copies(.init(indexedAt:now,scanAt:now,examined:2,excluded:0,readBytes:0,groups:[group],
                                           remaining:0,resumeCursor:nil,reason:nil))
        }
        precondition(assets(16*mib-1).isEmpty && assets(16*mib).count == 1)
        let pid = try db.projectID("demo")!
        for row in exports {
            try db.run("INSERT INTO packages VALUES(?,?,?,?,?,?,?)",[pid,row[4],row[2],row[5],row[3],row[6],String(now)])
        }
        let request = AgentRequest(project:"demo",inspectConfig:true)
        let a = try service.perform(.prevent,request), b = try service.perform(.prevent,request)
        let one = try jsonBytes(a.data), two = try jsonBytes(b.data)
        let text = String(decoding:one,as:UTF8.self)
        precondition(one == two && text.contains("Makefile") && !text.contains("private_marker") && !text.contains(".env"))
        let missing = try Prevention.inspect(db,project:pid,paths:["missing.bin"])
        precondition(missing.isEmpty)
        print("Fünf Muster an den Grenzen, verschiedene Builds, stabile IDs und ausschließlich versionierte Fundstellen geprüft.")
    }

    static func jobs(_ db: AgentStore,_ service: StorageService,_ archive: Archive,project: String,now: Int) throws {
        let fd = try db.claimApp()
        archive.claim()
        defer { archive.release(); close(fd) }
        let a = SessionChannel(mcp:true), b = SessionChannel(mcp:true)
        let query = AgentRequest(project:"demo",refresh:true)
        let job = try service.perform(.duplicates,query,channel:a).data["jobID"] as! String
        let concurrent = try service.perform(.investigate,AgentRequest(project:"demo",from:now-3600,to:now,fresh:true),channel:b)
        precondition(concurrent.data["requested"] != nil && concurrent.data["jobID"] == nil)
        do { _ = try service.perform(.cancel,AgentRequest(id:job),channel:b); fatalError() }
        catch let e as AgentError { precondition(e.code == "not_owner") }
        let cancel = try service.perform(.cancel,AgentRequest(id:job),channel:a)
        precondition(cancel.data["state"] as? String == "cancelled")
        let scan = archive.latest()!
        let output = project+"/out"
        let generation = ArtifactStamp.read(output)!.generation
        try db.run("""
            INSERT INTO artifacts(id,canonicalPath,kind,generation,reviewState,retain)
            VALUES('fixture',?,'package-cache',?,'released','temporary')
            """,[output,generation])
        try db.run("""
            INSERT INTO artifact_sources(artifactID,sessionID,runID,evidenceKind,kind)
            VALUES('fixture','S1','R1','declared','package-cache')
            """)
        let hashJob = try service.perform(.duplicates,query,channel:a).data["jobID"] as! String
        let configHash = try decoded(AnalysisJob.self,db.scalar("SELECT payload FROM jobs WHERE id=?",[hashJob])!)
        try db.run("UPDATE jobs SET state='running',revision=1 WHERE id=?",[hashJob])
        try configHash.execute(id:hashJob,type:"duplicates",view:service.view(),hot:[],db:db)
        let copies = try service.perform(.duplicates,AgentRequest(project:"demo",limit:1)).data
        precondition((copies["total"] as? Int ?? 0) >= 2 && copies["nextPage"] is String)
        let second = try service.perform(.duplicates,AgentRequest(project:"demo",page:copies["nextPage"] as? String,limit:1))
        precondition((second.data["items"] as? [JSONObject])?.count == 1)
        let id = try service.perform(.investigate,AgentRequest(project:"demo",from:now-3600,to:now,fresh:true),channel:a).data["jobID"] as! String
        let config = try decoded(AnalysisJob.self,db.scalar("SELECT payload FROM jobs WHERE id=?",[id])!)
        try db.run("UPDATE jobs SET state='running',revision=1 WHERE id=?",[id])
        let event = HotFolder(path:project+"/out",events:5,last:now)
        try config.execute(id:id,type:"investigate",view:service.view(),hot:[event],db:db)
        let result = try db.job(id,now:now)
        precondition(result.data["state"] as? String == "completed" && archive.latest()?.at == scan.at)
        print("Zwei Besitzer, Abbruch, Übergabe und unveränderte historische Messung geprüft.")
    }
}
