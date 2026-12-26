import Foundation

@main
struct SessionTests {
    static func main() throws {
        let trees = (1...9).map { scanRoot + "/Worktrees/demo/tree\($0)" }
        guard Archive.testLocation != nil, Archive.permitsTestConfirmation(paths:trees) else { fatalError() }
        let archive = try Archive()
        let files = FileManager.default
        func put(_ path: String, _ text: String) throws {
            try files.createDirectory(atPath:(path as NSString).deletingLastPathComponent,withIntermediateDirectories:true)
            try Data(text.utf8).write(to:URL(fileURLWithPath:path))
        }
        let db = try AgentStore(archive.folder,write:true)
        var at = epoch(), free = 60 * gb
        let service = StorageService(archive:archive,clock:{at},capacityReading:{free})
        let owner = randomID("")
        func start(_ tree: String, paths: [String]? = nil) throws -> SessionRecord {
            let args = AgentRequest(requestID:randomID("t_"),client:"codex",root:tree,task:"test")
            return try service.startSession(args,db:db,proof:owner,paths:paths ?? [tree])
        }
        func ensure(_ assertion: @autoclosure () throws -> Bool, line: Int = #line) throws {
            if try !assertion() { fatalError("SessionTests \(line)") }
        }
        var apps = [String](), keep = [String]()
        for (i,tree) in trees.enumerated() {
            let folder = tree + "/builds"
            let foreign = folder + (i < 3 ? "/Original.zip":"/Abgabe/Original.txt")
            try put(foreign,"geschützt")
            keep.append(foreign)
            for n in 1...(i < 7 ? 2 : 1) {
                let app = folder + "/Demo \(n).app"
                apps.append(app)
                let exe = app + "/Contents/MacOS/Demo"
                try put(exe,"fixture")
                precondition(chmod(exe,0o755) == 0)
                try put(app + "/Contents/Resources/Demo.pck","GDPCsynthetic")
                try put(app + "/Contents/Info.plist","<plist version=\"1.0\"><dict><key>CFBundleExecutable</key><string>Demo</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>")
            }
        }
        // The small packages are deliberately below the scanner threshold.
        var scan = try inventory(ScanOptions(root:scanRoot))
        scan.entries = trees.map { Entry(path:$0,bytes:64*mib,newBytes:0,group:"Tests",kind:"dir") }
        scan.at = epoch() - 10
        try archive.save(scan)
        func refresh() throws -> StorageView {
            let raw = service.adviser.evaluate(scan:scan,target:200*gb,free:free)
            try archive.save(raw)
            return service.view()
        }
        at = epoch() + 60
        let first = try refresh()
        let targets = first.candidates()
        try ensure(targets.count == 16 && Set(targets.map(\.path)) == Set(apps))
        let checks = service.adviser.checkCleanup(apps + [trees[0] + "/builds"],scan:scan,free:free)
        try ensure(checks.dropLast().allSatisfy { $0.eligibleForDialog && ($0.bytes ?? 0) > 0 } && checks.last?.eligibleForDialog == false)
        func plan(_ paths: [String]) throws -> PreparedPlan {
            let view = service.view()
            let args = AgentRequest(candidates:view.candidates().filter { paths.contains($0.path) }.map(\.id),
                                    snapshot:view.snapshot,requestID:randomID(""))
            let result = try service.prepare(args,store:db)
            try ensure(result.items.count == paths.count)
            return try db.queue(result.id,now:at)
        }
        let early = try plan([apps[0]])
        var interrupted: SessionRecord!
        let stopped = try PlanCoordinator(service,db:db) { _ in
            interrupted = try! start(trees[0])
            return true
        }.execute(early.id)
        try ensure(stopped.state == "stale" && files.fileExists(atPath:apps[0]))
        let second = try start(trees[0]), sister = try start(trees[1])
        let mission = try Mission.read(db,pulses:[],from:at-60,to:at,now:at,live:Mission.sample(db,now:at))
        try ensure(mission.tracks.count == 3)
        try ensure(mission.tracks.filter { $0.shared && $0.growth == nil }.count == 2)
        try ensure(mission.tracks.first { $0.id == sister.runID }?.growth == 0)
        try ensure(second.projectID == sister.projectID && second.worktreeID != sister.worktreeID)
        try ensure(service.view().candidates().count == 12)
        do { _ = try db.session(second.id,proof:randomID("x")); fatalError() } catch let error as AgentError {
            try ensure(error.code == "not_owner")
        }
        let finished = try service.finishSession(interrupted,db:db,outcome:"succeeded").data
        try ensure(finished["overlap"] as? Bool == true && finished["comparableGrowth"] is NSNull)
        try ensure(service.view().protection.reason(for:apps[0]) != nil)
        let again = try service.finishSession(interrupted,db:db,outcome:"failed").data
        try ensure(again["outcome"] as? String == "succeeded")
        _ = try service.finishSession(second,db:db,outcome:"failed")
        _ = try service.finishSession(sister,db:db,outcome:"cancelled")
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE endedAt IS NOT NULL")
        try first.publishRevision(to:db)
        let current = try refresh()
        try current.publishRevision(to:db)
        let last = try current.currentCursor()!
        let cancelled = StorageService(archive:archive,clock:{at},capacityReading:{free},cancelled:{true})
        do {
            _ = try cancelled.startSession(AgentRequest(requestID:"cancel_test",client:"codex",root:trees[2],task:"test"),
                db:db,proof:owner,paths:[trees[2]])
            fatalError()
        } catch let error as AgentError { try ensure(error.code == "timeout") }
        try ensure(db.scalar("SELECT state FROM sessions WHERE requestID='cancel_test'") == "abandoned")
        let short = try start(trees[2])
        let shortStats = try service.finishSession(short,db:db,outcome:"succeeded").data
        try ensure(shortStats["observedPeak"] is NSNull)
        // The abandoned and short runs above are no longer in cooldown.
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE endedAt IS NOT NULL")
        let crash = try start(trees[2])
        try ensure(Workspace.git(crash.root,["-c","user.name=Test","-c","user.email=test@example.invalid",
            "commit","-q","--allow-empty","-m","fixture"]) != nil)
        try ensure(Workspace.git(crash.root,["rev-parse","HEAD"]) != crash.head)
        at += 1000
        try ensure(crash.status(at) == "uncertain")
        let unverified = Activity(processListRead:true,openFilesRead:false)
        try ensure(!SessionGuard.quiet(crash,now:at,activity:unverified,quietFor:1000,period:900,db:db,processGone:{_ in true}))
        let idle = Activity(processListRead:true,openFilesRead:true)
        try ensure(!SessionGuard.quiet(crash,now:at,activity:idle,quietFor:1000,period:900,db:db,processGone:{_ in false}))
        try ensure(SessionGuard.quiet(crash,now:at,activity:idle,quietFor:1000,period:900,db:db,processGone:{_ in true}))
        try SessionGuard.observe(crash,service:service,db:db,quiet:true,uptime:10)
        at += 100
        try SessionGuard.observe(db.session(crash.id),service:service,db:db,quiet:true,uptime:15)
        try ensure(db.session(crash.id).ended == nil)
        at += 60
        try SessionGuard.observe(db.session(crash.id),service:service,db:db,quiet:true,uptime:75)
        try ensure(db.session(crash.id).state == "abandoned")
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE endedAt IS NOT NULL")
        var series = RunMeasurement.Samples(start:free,minimum:free,count:1,maxGap:0,last:0)
        series.add(49*gb,at:5)
        series.add(free,at:22)
        try ensure(series.peak == 11*gb && series.maxGap == 17)
        let job = try start(trees[3],paths:[trees[3]+"/out",trees[3]+"/out/a"])
        at += 5
        try db.sample(job.runID,free:49*gb,at:at,written:555)
        at += 21
        let stats = try service.finishSession(job,db:db,outcome:"succeeded").data
        try ensure(stats["maxGap"] as? Int == 21 && stats["observedPeak"] as? Int64 == 11*gb)
        try ensure(db.scalar("SELECT count(*) FROM run_roots WHERE runID=?",[job.runID]) == "1")
        print("Spitze 11 GB, Lücke 21 s, offene Nachprüfung", stats["next"]!)
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE endedAt IS NOT NULL")
        let late = try plan([apps[0],apps[1]])
        let bad = apps[0] + "/Contents/Resources/Original.mov"
        let altered = try PlanCoordinator(service,db:db) { _ in
            try! put(bad,"Video")
            return true
        }.execute(late.id)
        try ensure(altered.refused.contains { $0.path == apps[0] } && altered.removed == [apps[1]])
        _ = try PlanCoordinator(service,db:db,confirm:{_ in false}).settle(late.id,final:true)
        try ensure(String(contentsOfFile:bad,encoding:.utf8) == "Video")
        try put(apps[2]+"/Contents/Resources/Demo.pck","kaputt")
        try files.createSymbolicLink(atPath:apps[3]+"/Contents/Extra",withDestinationPath:apps[4])
        try Protection(paths:[apps[4]+"/Contents"]).save(to:archive.folder)
        let next = try refresh()
        try ensure(next.candidates().count == 11)
        try ensure(Set(next.candidates().map(\.path)).isDisjoint(with:apps.prefix(5)))
        let batch = try plan([apps[5],apps[6]])
        let worker = PlanCoordinator(service,db:db,confirm:{ Archive.permitsTestConfirmation(paths:$0.map(\.path)) })
        let removed = try worker.execute(batch.id)
        try ensure(Set(removed.removed) == Set([apps[5],apps[6]]))
        _ = try worker.settle(batch.id,final:true)
        for file in keep { try ensure(String(contentsOfFile:file,encoding:.utf8) == "geschützt") }
        try ensure(files.fileExists(atPath:apps[4]))
        try next.publishRevision(to:db)
        _ = try next.changes(AgentRequest(since:last))
        print("9 gemischte Ordner, 16 Einzelziele, Git, Schutz, Signalwechsel im Dialog und unveränderte Fremddaten geprüft.")
        // A successful test never closes an outstanding user review.
        let real = StorageService(archive:archive)
        let request = AgentRequest(requestID:randomID("t_"),client:"claude",root:trees[4],task:"visual")
        let s = try real.startSession(request,db:db,proof:owner,paths:[trees[4]])
        let output = trees[4] + "/review/Prüfung Äpfel"
        try put(output+"/Test.log","TAP version 13\nok 1")
        let registration = AgentRequest(path:output,kind:"test-log",session:s.id,purpose:"visual-review",retain:"until-review")
        _ = try real.registerArtifacts(s,db:db,args:registration)
        let pending = try db.pendingReviews().first!
        let final = try real.finishSession(s,db:db,outcome:"succeeded")
        try ensure(final.data["pendingReview"] as? Int == 1)
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE id=?",[s.id])
        let blocked = try refresh()
        try ensure(!blocked.candidates().contains { $0.path == output })
        let held = try CleanupInbox.read(db,candidates:blocked.candidates(),now:at,session:s.id)
        try ensure(held.packages[0].outputs[0].state == "review" && held.packages[0].candidates.isEmpty)
        try ensure(ReviewPreview.read(held.packages[0].outputs[0],db:db).names == ["Test.log"])
        try blocked.publishRevision(to:db)
        let cursor = try blocked.currentCursor()!
        try db.completeReview(id:pending.id,generation:pending.generation,now:at)
        try ensure(db.scalar("SELECT replacedAt IS NULL FROM artifacts WHERE id=?",[pending.id]) == "1")
        try ensure(ArtifactInspector.runs(db)[output] != nil)
        let available = try refresh()
        try ensure(available.candidates().contains { $0.path == output })
        let ready = try CleanupInbox.read(db,candidates:available.candidates(),now:at,session:s.id)
        try ensure(ready.packages[0].candidates.map(\.path) == [output])
        try available.publishRevision(to:db)
        let events = try available.changes(AgentRequest(since:cursor)).data["items"] as! [JSONObject]
        try ensure(events.contains { $0["path"] as? String == output && $0["event"] as? String == "nowCandidate" })
        let summary = try service.perform(.summary,AgentRequest(session:s.id))
        try ensure(summary.data["estimatedCandidates"] as? Int == 1)
        try put(output+"/Test.log","TAP version 13\nchanged")
        try ensure((try? ReviewPreview.read(held.packages[0].outputs[0],db:db)) == nil)
        try ensure(!service.adviser.checkCleanup([output],scan:scan,free:free)[0].eligibleForDialog)
        let fixtures = trees[5]+"/review"
        let picture = try real.startSession(AgentRequest(requestID:randomID("t_"),client:"codex",root:trees[5],task:"png"),
            db:db,proof:owner,paths:[trees[5]])
        let png = Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        try files.createDirectory(atPath:fixtures+"/shots",withIntermediateDirectories:true)
        try png.write(to:URL(fileURLWithPath:fixtures+"/shots/frame.png"))
        _ = try ArtifactInspector.manifest(fixtures+"/shots",kind:"screenshot")
        _ = try real.registerArtifacts(picture,db:db,args:AgentRequest(path:fixtures+"/shots",kind:"screenshot",purpose:"proof",retain:"until-review"))
        _ = try real.finishSession(picture,db:db,outcome:"succeeded")
        let preview = try CleanupInbox.read(db,candidates:[],now:at,session:picture.id).packages[0].outputs[0]
        try ensure(ReviewPreview.read(preview,db:db).images.count == 1)
        try db.completeReview(id:preview.id,generation:preview.generation,now:at)
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE id=?",[picture.id])
        try ensure((try? ArtifactInspector.manifest(fixtures+"/shots",kind:"test-log")) == nil)
        try put(fixtures+"/shots/Original.mov","Video")
        try ensure((try? ArtifactInspector.manifest(fixtures+"/shots")) == nil)
        try put(fixtures+"/python/setup.py","print('source')")
        try ensure((try? ArtifactInspector.manifest(fixtures+"/python")) == nil)
        try put(fixtures+"/python-cache/module.cpython-312.pyc","not bytecode")
        try ensure((try? ArtifactInspector.manifest(fixtures+"/python-cache")) == nil)
        try put(fixtures+"/foreign/notes.log","plain notes")
        try ensure((try? ArtifactInspector.manifest(fixtures+"/foreign")) == nil)
        let measured = trees[5]+"/out/result"
        try put(measured+"/value","first")
        let replaced = try real.startSession(AgentRequest(requestID:randomID("t_"),client:"claude",root:trees[5],task:"replace"),
                                              db:db,proof:owner,paths:[measured])
        try files.moveItem(atPath:measured,toPath:measured+"-old")
        try put(measured+"/value","second")
        let replacement = try real.finishSession(replaced,db:db,outcome:"succeeded")
        try ensure(replacement.data["netAllocated"] is NSNull)
        try ensure(db.scalar("SELECT afterState FROM run_roots WHERE runID=?",[replaced.runID]) == "replaced")
        let moved = try real.startSession(
            AgentRequest(requestID:randomID("m_"),client:"codex",root:trees[7],task:"move"),
            db:db,proof:owner,paths:[trees[7]])
        let alternate = trees[7] + "-verschoben"
        try files.moveItem(atPath:trees[7],toPath:alternate)
        try ensure(moved.status(epoch()) == "uncertain")
        try ensure(Protection.read().decision(alternate+"/builds",kind:"godot-builds",eligible:true).verdict == "protected")
        try files.createDirectory(atPath:trees[7],withIntermediateDirectories:true)
        try ensure(!moved.sameRoot())
        try ensure(rmdir(trees[7]) == 0)
        try files.moveItem(atPath:alternate,toPath:trees[7])
        _ = try real.finishSession(moved,db:db,outcome:"cancelled")
        try ensure(overlaps("/Ordner/Äpfel","/Ordner/A\u{0308}pfel/test"))
        try ensure(!overlaps("/Ordner/A","/Ordner/ABC"))
        let denied = trees[6]+"/out/denied"
        try put(denied+"/file","private")
        precondition(chmod(denied,0) == 0)
        defer { chmod(denied,0o700) }
        let value = RunMeasurement.measure([trees[6]+"/out"])[trees[6]+"/out"]!
        try ensure(value.bytes == nil && ["denied","partial"].contains(value.state))
        let missing = trees[7]+"/missing"
        try ensure(RunMeasurement.measure([missing])[missing]?.bytes == 0)
        try ensure(RunMeasurement.measure([missing],budget:0)[missing]?.bytes == nil)
        print("Offene Abnahme bis zur Entscheidung in der App, nowCandidate, entwertete Belege und fehlende Rechte geprüft.")
        // Simulate the mount ID from a previous boot. Never edit real session data.
        let testRoot = trees[8]
        let reboot = try start(testRoot)
        let w = try Workspace(testRoot,archiveID:db.archiveID)
        let previous = w.stamp.device + 1
        let oldProject = "repo_" + digest([db.archiveID,String(previous),String(w.repoInode)])
        let oldTree = "wt_" + digest([oldProject,String(previous),reboot.inode])
        try db.run("UPDATE session_roots SET device=? WHERE sessionID=?",[String(previous),reboot.id])
        try db.run("UPDATE sessions SET projectID=?,worktreeID=? WHERE id=?",[oldProject,oldTree,reboot.id])
        let old = try db.session(reboot.id)
        try ensure(!old.sameRoot())
        try ensure(w.fingerprint != nil)
        try ensure(SessionIdentity.matches(old,workspace:w,db:db,boot:old.heartbeat+1))
        let marker = testRoot + "/changed-after-check"
        try put(marker,"race")
        try db.transaction {
            try ensure(!SessionIdentity.matches(old,workspace:w,db:db,boot:old.heartbeat+1))
        }
        try files.removeItem(atPath:marker)
        try ensure(!SessionIdentity.matches(old,db:db,boot:old.heartbeat))
        try ensure(SessionIdentity.matches(old,db:db,boot:old.heartbeat+1))
        try db.run("UPDATE session_identity SET fingerprint='wrong' WHERE sessionID=?",[old.id])
        try ensure(!SessionIdentity.matches(old,db:db,boot:old.heartbeat+1))
        try db.run("DELETE FROM session_identity WHERE sessionID=?",[old.id])
        try ensure(SessionIdentity.matches(old,db:db,boot:old.heartbeat+1))
        try db.run("UPDATE sessions SET projectID='other' WHERE id=?",[old.id])
        try ensure(!SessionIdentity.matches(db.session(old.id),db:db,boot:old.heartbeat+1))
        try db.run("UPDATE sessions SET projectID=?,worktreeID=? WHERE id=?",[w.projectID,w.worktreeID,old.id])
        try db.run("UPDATE session_roots SET device=? WHERE sessionID=?",[String(w.stamp.device),old.id])
        _ = try service.finishSession(db.session(old.id),db:db,outcome:"cancelled")
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE endedAt IS NOT NULL")

        let firstLost = try start(testRoot)
        let secondLost = try start(testRoot)
        try ensure(!SessionIdentity.canObserve(firstLost,db:db,now:at))
        let boot = SessionIdentity.bootTime()!
        let previousTime = boot - 1800
        for id in [firstLost.id,secondLost.id] {
            try db.run("UPDATE session_roots SET device=? WHERE sessionID=?",[String(previous),id])
            try db.run("""
                UPDATE sessions SET projectID=?,worktreeID=?,startedAt=?,heartbeatAt=?,
                pid=2147483647,processStart='12',state='uncertain' WHERE id=?
                """,[oldProject,oldTree,String(previousTime-60),String(previousTime),id])
        }
        let lost = try db.session(firstLost.id)
        try ensure(SessionGuard.quiet(lost,now:at,activity:idle,quietFor:1000,period:900,db:db))
        try SessionGuard.observe(lost,service:service,db:db,quiet:true,uptime:100)
        try ensure(db.session(lost.id).ended == nil)
        at += 61
        try SessionGuard.observe(db.session(lost.id),service:service,db:db,quiet:true,uptime:161)
        try ensure(db.session(lost.id).state == "abandoned")
        try ensure(db.session(secondLost.id).ended == nil)
        try ensure(!SessionIdentity.canObserve(db.session(secondLost.id),db:db,now:at))
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE id=?",[lost.id])
        let peer = try db.session(secondLost.id)
        try ensure(SessionIdentity.canObserve(peer,db:db,now:at))
        try SessionGuard.observe(peer,service:service,db:db,quiet:true,uptime:162)
        at += 61
        try SessionGuard.observe(db.session(peer.id),service:service,db:db,quiet:true,uptime:223)
        try ensure(db.session(peer.id).state == "abandoned")
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE id=?",[peer.id])

        let task = try start(testRoot)
        let proofDir = testRoot + "/review/check"
        try put(proofDir+"/Test.log","TAP version 13\nok 1")
        _ = try service.registerArtifacts(task,db:db,args:AgentRequest(path:proofDir,kind:"test-log",purpose:"proof",retain:"until-review"))
        func gitTest(_ args: [String]) throws -> String {
            guard let text = Workspace.git(testRoot,["-c","user.name=Test","-c","user.email=test@example.invalid"]+args) else { throw AgentError.invalid }
            return text
        }
        try put(testRoot+"/new.txt","change")
        _ = try gitTest(["add","new.txt"])
        _ = try gitTest(["commit","-qm","change"])
        let head = try gitTest(["rev-parse","HEAD"])
        _ = try service.finishSession(task,db:db,outcome:"succeeded")
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE id=?",[task.id])
        let ref = "refs/remotes/origin/main"
        let original = try gitTest(["rev-parse",ref])
        try ensure(MergeReview.evidence(root:testRoot,head:head) == nil)
        let squash = try gitTest(["commit-tree","HEAD^{tree}","-p",original,"-m","squash"])
        _ = try gitTest(["update-ref",ref,squash])
        try ensure(MergeReview.evidence(root:testRoot,head:head) == "tree")
        try ensure(MergeReview.evidence(root:testRoot,head:head,initial:squash) == nil)
        try ensure(MergeReview.evidence(root:testRoot,head:head,deadline:.distantPast) == nil)
        _ = try gitTest(["update-ref",ref,head])
        try ensure(MergeReview.evidence(root:testRoot,head:head) == "ancestor")
        let history = "HEAD@{310} \(original)\nHEAD@{180} \(head)\nHEAD@{80} \(original)"
        try ensure(MergeReview.historicalHead(history,start:100,end:200,initial:original) == head)
        try ensure(MergeReview.historicalHead(history,start:100,end:120,initial:original) == nil)
        try ensure(MergeReview.historicalHead(history,start:10,end:200,initial:original) == nil)
        try ensure(MergeReview.historicalHead(history,start:100,end:200,initial:head) == nil)
        try ensure(MergeReview.historicalHead("bad",start:100,end:200,initial:original) == nil)
        let proposed = try CleanupInbox.read(db,candidates:[],now:at,session:task.id,suggest:true)
        let hint = proposed.packages[0].outputs[0]
        try ensure(hint.mergeReview?.basis == "ancestor" && hint.state == "review")
        let response = try proposed.report(AgentRequest(session:task.id),view:service.view())
        let details = response.data["items"] as! [JSONObject]
        try ensure(details.first?["suggestedReviews"] as? Int == 1)
        try ensure(proposed.packages[0].candidates.isEmpty && proposed.daily?.count == 0)
        try ensure(db.pendingReviews().contains { $0.id == hint.id })
        try ensure(hint.mergeReview?.manifestChecked == true)
        let logPath = proofDir+"/Test.log"
        let handle = try FileHandle(forWritingTo:URL(fileURLWithPath:logPath))
        try handle.seekToEnd()
        try handle.write(contentsOf:Data("\nok 2".utf8))
        try handle.close()
        try ensure(ArtifactStamp.read(proofDir)?.generation == hint.generation)
        let edited = try CleanupInbox.read(db,candidates:[],now:at,session:task.id,suggest:true)
        try ensure(edited.packages[0].outputs[0].mergeReview == nil)
        try ensure(edited.packages[0].outputs[0].state == "review")
        // Re-seal the synthetic fixture for the remaining, independent checks.
        try db.run("UPDATE artifacts SET manifest=? WHERE id=?",[try ArtifactInspector.manifest(proofDir),hint.id])
        try put(testRoot+"/new.txt","dirty")
        try ensure(CleanupInbox.read(db,candidates:[],now:at,session:task.id,suggest:true).packages[0].outputs[0].mergeReview == nil)
        try put(testRoot+"/new.txt","change")
        let other = try start(testRoot)
        try ensure(!SessionIdentity.idleRoot(task,db:db))
        try ensure(CleanupInbox.read(db,candidates:[],now:at,session:task.id,suggest:true).packages[0].outputs[0].mergeReview == nil)
        _ = try service.finishSession(other,db:db,outcome:"cancelled")
        _ = try gitTest(["update-ref",ref,original])
        print("Neustart, Altbestand, fremde Identität, Merge, Squash, parallele Arbeit und reine Vorschläge geprüft.")
    }
}
