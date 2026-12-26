import Foundation

enum PreventionTests {
    static func exercise(_ id: String,events: [String],db: AgentStore,service: StorageService) throws -> JSONObject {
        let now = service.clock()
        func expect(_ value: @autoclosure () throws -> Bool,_ line: Int = #line) throws {
            if try !value() { fatalError("3.2 assertion \(line)") }
        }
        let fm = FileManager.default
        if id=="photo-limit" {
            for p in ProviderRegistry.all {
                let key = ProviderRegistry.subject(p,db)
                let entries = [Entry(path:scanRoot+p.roots.last!.0,bytes:gb,newBytes:0,group:"app",kind:"dir")]
                let reading = p.inspect(entries,at:now,subject:key,activity:nil)
                try expect(reading.allocatedBytes==gb && reading.reclaimableBytes==nil)
                try expect(p.inspect(entries,at:now,subject:key,activity:Activity()).state=="needs_permission")
                try expect(p.inspect([],at:now,subject:key,activity:nil).state=="unavailable")
                try ProviderRegistry.save(reading,db)
            }
            let key = ProviderRegistry.subject(ProviderRegistry.all[0],db)
            try ProviderRegistry.lightroom(db,key:key,cache:3*gb,limit:15*gb,expected:5*gb,prior:nil,now:now,free:80*gb,reopened:false)
            try expect(ProviderRegistry.owner("/demo/Adobe/Lightroom/catalog.lrcat")?.id=="lightroom-classic")
            try expect(ProviderRegistry.owner("/demo/Lightroom Library.lrlibrary/Originals")?.id=="lightroom")
            let combined = try ProviderRegistry.report(db,.init(kind:"lightroom"),service:service,refresh:false).data["decision"] as! JSONObject
            try expect(combined["allocatedBytes"] as? Int64 == gb && combined["appReportedBytes"] as? Int64 == 3*gb)
            let action = try db.scalar("SELECT actionID FROM provider_steps LIMIT 1")!
            try ProviderRegistry.lightroom(db,key:key,cache:0,limit:15*gb,expected:nil,prior:action,now:now+5,free:82*gb,reopened:true)
            let after = try db.providerSteps(action)
            try expect(try db.providerReceipt(action)["netFreeDeltaBytes"] as? Int64 == 2*gb)
            let hub = scanRoot+"/.cache/huggingface/hub"
            let folder = hub+"/models--example--demo"
            for name in ["blobs","snapshots/first","snapshots/second"] {
                try fm.createDirectory(atPath:folder+"/"+name,withIntermediateDirectories:true)
            }
            try Data().write(to:URL(fileURLWithPath:folder+"/blobs/a"))
            try Data().write(to:URL(fileURLWithPath:folder+"/blobs/b.incomplete"))
            for name in ["first","second"] {
                try fm.createSymbolicLink(atPath:folder+"/snapshots/"+name+"/weights",withDestinationPath:"../../blobs/a")
            }
            try expect(ProviderRegistry.modelLinks(hub,deadline:Date().addingTimeInterval(1))=="2 Revisionen · 1 gemeinsame Blobs · 1 unvollständig")
            var manager = Activity()
            manager.processListRead = true
            manager.openFilesRead = true
            manager.processes = [RunningProcess(pid:1234,name:"pnpm",path:"/bin/pnpm",cwd:nil)]
            let pkg = ProviderRegistry.all.first{$0.id=="packages"}!
            let item = Entry(path:scanRoot+"/.gradle/caches",bytes:gb,newBytes:0,group:"app",kind:"dir")
            try expect(pkg.inspect([item],at:now,subject:"demo",activity:manager).state=="in_use")

            let raw = ["Containers","Images","Local Volumes","Build Cache"].map{$0+": 5GB, davon freigebbar 0B (0%)"}.joined(separator:"\n")
            try expect(SearchHistory.docker(ProviderRegistry.validatedDocker(raw)).state=="nothing_recoverable")
            try expect(ProviderRegistry.validatedDocker(raw+"\n?")==nil)
            return Dictionary(uniqueKeysWithValues:after.map { ($0["operation"] as! String,$0["state"]!) })
        }

        if id=="display-inputs" {
            let tree = scanRoot+"/Worktrees/demo/display"
            try Data("[application]".utf8).write(to:URL(fileURLWithPath:tree+"/project.godot"))
            try Data("[preset.0]".utf8).write(to:URL(fileURLWithPath:tree+"/export_presets.cfg"))
            let s = try service.startSession(.init(requestID:"ui-test",client:"codex",root:tree,task:"display",variant:"debug"),db:db,proof:"trial",paths:[tree])
            func inputs(_ arch: String = "arm64",_ tool: String = "godot-4.4-abcdef") throws -> String {
                try ReuseEvidence.inputs(s,db,variant:"debug",arch:arch,tool:tool)
            }
            let before = try inputs()
            try fm.createDirectory(atPath:tree+"/.godot/imported",withIntermediateDirectories:true)
            try Data([0]).write(to:URL(fileURLWithPath:tree+"/.godot/imported/texture"))
            try expect(try inputs()==before)
            var changes = 0
            for event in events {
                if event=="asset" { try Data("changed".utf8).write(to:URL(fileURLWithPath:tree+"/test.png")) }
                let changed = try inputs(event=="architecture" ? "x86_64":"arm64",event=="toolchain" ? "godot-4.5-abcdef":"godot-4.4-abcdef")
                if before != changed { changes += 1 }
                if event=="asset" { try fm.removeItem(atPath:tree+"/test.png") }
            }
            let capture = AgentRequest(requestID:"display-in",session:s.id,revision:s.revision,architecture:"arm64",toolchain:"godot-4.4-abcdef")
            try expect(try service.reuseOperation(.reuseCapture,capture,s,db).data["state"] as? String=="captured")
            let path = tree+"/review/screen"
            func put(_ file: String,_ text: String) throws {
                let url = URL(fileURLWithPath:path+"/Demo.app/Contents/"+file)
                try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
                try Data(text.utf8).write(to:url)
            }
            try put("MacOS/Demo","fixture")
            try expect(chmod(path+"/Demo.app/Contents/MacOS/Demo",0o755)==0)
            try put("Resources/Demo.pck","GDPCsynthetic")
            try put("Info.plist","<plist version=\"1.0\"><dict><key>CFBundleExecutable</key><string>Demo</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>")
            let artifact = ArtifactInput(path:path,kind:"test-export",purpose:"display-v1",retain:"until-review")
            _ = try service.registerArtifacts(db.session(s.id),db:db,args:AgentRequest(artifacts:[artifact]))
            _ = try service.finishSession(db.session(s.id),db:db,outcome:"succeeded")
            try ReuseEvidence.verifyNext(db,now:now)
            let pending = try db.pendingReviews().first { $0.path==path }!
            try db.completeReview(id:pending.id,generation:pending.generation,now:now)
            try db.run("UPDATE sessions SET recheckAt=NULL WHERE id=?",[s.id])
            try expect(try db.scalar("SELECT status FROM reusable_outputs WHERE artifactID=?",[pending.id])=="verified")
            let first = scanRoot+"/Worktrees/demo/first-reader", other = scanRoot+"/Worktrees/demo/second-reader"
            for reader in [first,other] {
                for file in ["project.godot","export_presets.cfg"] {
                    try fm.copyItem(atPath:tree+"/"+file,toPath:reader+"/"+file)
                }
            }
            let client = try service.startSession(.init(requestID:"ui-test2",client:"claude",root:first,task:"display",variant:"debug"),db:db,proof:"two",paths:[first])
            var second = capture
            second.session = client.id
            second.revision = client.revision
            _ = try service.reuseOperation(.reuseCapture,second,client,db)
            var current = try db.session(client.id)
            try expect(ReuseEvidence.check(db,current))
            try expect(try ReuseEvidence.available(db,path,except:current.id))
            try expect(try ReuseEvidence.match(db,current,now:now,archive:service.archive) != nil)

            let answer = try service.preflight(.init(session:current.id)).data["decision"] as! JSONObject
            try expect((answer["reuse"] as? JSONObject)?["state"] as? String == "verified_match")
            try expect((answer["forecast"] as? JSONObject)?["p90Bytes"] is NSNull)
            let acquire = AgentRequest(requestID:"lock1",session:current.id,revision:current.revision,artifact:pending.id,generation:pending.generation)
            let lock = try service.reuseOperation(.reuseAcquire,acquire,current,db).data
            let lease = lock["leaseID"] as! String
            try expect(try service.reuseOperation(.reuseAcquire,acquire,current,db).data["leaseID"] as? String==lease)
            do { try db.guardClaims([tree]);fatalError() } catch let e as AgentError { try expect(e.code=="reuse_locked") }
            let peer = try service.startSession(.init(requestID:"ui-test3",client:"codex",root:other,task:"display",variant:"debug"),db:db,proof:"three",paths:[other])
            var shared=second
            shared.session=peer.id; shared.revision=peer.revision
            _ = try service.reuseOperation(.reuseCapture,shared,peer,db)
            var parallel=acquire
            parallel.session=peer.id; parallel.revision=try db.session(peer.id).revision
            let peerLock = try service.reuseOperation(.reuseAcquire,parallel,db.session(peer.id),db).data
            try expect(try db.scalar("SELECT count(*) FROM reuse_leases WHERE state='active'")=="2")
            let owner = try db.session(peer.id)
            _ = try service.reuseOperation(.reuseRelease,AgentRequest(requestID:"release3",session:peer.id,revision:owner.revision,lease:peerLock["leaseID"] as? String),owner,db)
            _ = try service.finishSession(db.session(peer.id),db:db,outcome:"cancelled")
            do { try db.guardClaims([path]);fatalError() } catch let e as AgentError { try expect(e.code=="reuse_locked") }
            let leasedDecision = try service.preflight(.init(session:current.id)).data["decision"] as! JSONObject
            try expect((leasedDecision["reuse"] as? JSONObject)?["state"] as? String=="verified_match")
            try service.heartbeat(db.session(current.id),db:db)
            current = try db.session(client.id)
            let release = AgentRequest(requestID:"release1",session:current.id,revision:current.revision,lease:lease)
            _ = try service.reuseOperation(.reuseRelease,release,current,db)
            try db.guardClaims([tree])
            try db.run("UPDATE reuse_leases SET state='active',expiresAt=? WHERE leaseID=?",[String(now-1),lease])
            try SessionGuard.reconcileLeases(db,now:now,uptime:100)
            try expect(try db.scalar("SELECT state FROM reuse_leases WHERE leaseID=?",[lease])=="uncertain")
            do { try db.guardClaims([path+"/Demo.app"]);fatalError() } catch let e as AgentError { try expect(e.code=="reuse_locked") }
            current = try db.session(client.id)
            _ = try service.reuseOperation(.reuseRelease,AgentRequest(requestID:"release2",session:current.id,revision:current.revision,lease:lease),current,db)
            current = try db.session(client.id)
            var again = acquire
            again.requestID="lock2"
            again.revision=current.revision
            let relocked = try service.reuseOperation(.reuseAcquire,again,current,db).data
            try expect(relocked["leaseID"] as? String != lease)
            try db.blockPlans(under:tree)
            try expect(try db.scalar("SELECT count(*) FROM reuse_leases WHERE state='active'")=="1")
            try BuildShelf.setLimit(5,expected:db.revision(),db:db,project:current.projectID,purpose:"display-v1")
            try expect(try db.scalar("SELECT amount FROM retention_policies WHERE projectID=?",[current.projectID])=="5")
            try expect(try BuildShelf.limit(db)==2)

            try put("Resources/Demo.pck","GDPCdifferent")
            try expect((try? ReuseEvidence.match(db,db.session(client.id),now:now,archive:service.archive))==nil)
            _ = try service.finishSession(db.session(client.id),db:db,outcome:"cancelled")
            try db.run("UPDATE sessions SET recheckAt=NULL WHERE id=?",[client.id])
            try SessionGuard.reconcileLeases(db,now:now+301,uptime:301)
            try expect(try db.scalar("SELECT count(*) FROM reuse_leases WHERE state='uncertain'")=="1")
            try SessionGuard.reconcileLeases(db,now:now+362,uptime:362)
            try db.guardClaims([path])

            let plan = Reserve(free:218*gb,target:200*gb,mode:"test",planned:.init(projectID:"test",project:"test",task:"display",variant:"debug",n:16,peak:14*gb,uncertain:false),
               parallel:[.init(projectID:"parallel",project:"test",task:"display",variant:"debug",n:16,peak:8*gb,uncertain:false)],unknown:0,
               knownDemand:22*gb,projectedFree:196*gb,shortfall:4*gb,soloFree:204*gb,suggestedBytes:nil,candidateIDs:[],patterns:[],next:"review_space")
            let d = plan.decision(at:now)
            try expect(d["availableForJobBytes"] as? Int64 == 210*gb)
            for i in 0..<10 { try expect(try db.notice(plan,at:now+i) == (i==0)) }
            return ["margin":d["goalMarginBytes"]!,"expected":d["projectedFreeBytes"]!,"changes":changes]
        }
        fatalError("unknown scenario \(id)")
    }
}
