import Foundation

@main
struct BudgetTests {
    static func main() throws {
        let tree = scanRoot + "/Worktrees/demo/tree1"
        guard Archive.testLocation != nil, Archive.permitsTestConfirmation(paths:[tree]) else { fatalError() }
        func ensure(_ assertion: @autoclosure () throws -> Bool, line: Int = #line) throws {
            if try !assertion() { fatalError("BudgetTests \(line)") }
        }
        let archive = try Archive(), free = 218 * gb
        try archive.save(Settings(target:200*gb))
        let db = try AgentStore(archive.folder,write:true)
        var at = epoch() - 600
        let service = StorageService(archive:archive,clock:{at},capacityReading:{free})
        func start(_ variant: String = "debug", path: String? = nil) throws -> SessionRecord {
            let args = AgentRequest(requestID:randomID("t_"),client:"codex",root:tree,task:"test",variant:variant)
            return try service.startSession(args,db:db,proof:randomID("owner"),paths:[path ?? tree])
        }
        @discardableResult
        func finish(_ s: SessionRecord, _ outcome: String = "succeeded") throws -> JSONObject {
            at += 12
            return try service.finishSession(db.session(s.id),db:db,outcome:outcome).data
        }

        for n in 0..<10 {
            let s = try start()
            try ensure(try BuildBudget.load(db,run:s.runID)?.samples == n)
            try db.sampleActive(free:184*gb,at:at+9)
            try db.sampleActive(free:100*gb,at:at+10)
            try ensure(try db.samples(s.runID).count == 2)
            let data = try finish(s)
            try ensure(data["observedPeak"] as? Int64 == 34*gb)
            try ensure((data["outputCheck"] as? JSONObject)?["grantsDeletion"] as? Bool == false)
        }
        let job = try start()
        let estimate = try service.beforeBuild(job,db:db)
        try ensure(estimate.target == 200*gb && estimate.availableForJob == 18*gb)
        try ensure(estimate.shortfall == 16*gb && estimate.projectedFree == 184*gb)
        try ensure(try BuildBudget.warnings(db,free:183*gb).first?.reason == "reserve_crossed")
        try db.sample(job.runID,free:180*gb,at:at+6,written:nil)
        let result = try finish(job)
        let assessment = result["budget"] as? JSONObject
        try ensure(assessment?["state"] as? String == "above" && (assessment?["deviation"] as? NSNumber)?.int64Value == 4*gb)
        try estimateSnapshot(db,job,estimate,at)
        let incomplete = try start()
        let short = try finish(incomplete)
        try ensure((short["budget"] as? JSONObject)?["state"] as? String == "incomplete")
        let spike = try start()
        try db.sample(spike.runID,free:150*gb,at:at+22,written:nil)
        at += 16
        let delayed = try finish(spike)
        let gap = delayed["budget"] as? JSONObject
        try ensure(gap?["state"] as? String == "incomplete" && gap?["deviation"] == nil)
        let one = try start(), two = try start()
        let parallel = try service.beforeBuild(two,db:db)
        try ensure(parallel.projectedFree == 150*gb && parallel.availableForJob == 0)
        let unknown = try start("other")
        let missing = try service.beforeBuild(two,db:db)
        try ensure(missing.projectedFree == nil && missing.availableForJob == nil)
        for s in [one,two,unknown] {
            let end = try finish(s)
            try ensure((end["budget"] as? JSONObject)?["state"] as? String == "parallel")
        }

        func put(_ path: String, _ text: String) throws {
            try FileManager.default.createDirectory(atPath:(path as NSString).deletingLastPathComponent,withIntermediateDirectories:true)
            try Data(text.utf8).write(to:URL(fileURLWithPath:path))
        }
        func build(_ name: String, _ variant: String = "debug", _ outcome: String = "succeeded") throws -> String {
            let path = tree + "/review/" + name
            let s = try start(variant,path:path)
            let app = path + (name == "signed" ? "/Demo-Release.app/Contents" : "/Demo.app/Contents")
            try put(app + "/MacOS/Demo","fixture")
            precondition(chmod(app + "/MacOS/Demo",0o755) == 0)
            try put(app + "/Resources/Demo.pck","GDPCsynthetic")
            try put(app + "/Info.plist","<plist version=\"1.0\"><dict><key>CFBundleExecutable</key><string>Demo</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>")
            let input = ArtifactInput(path:path,kind:"test-export",purpose:"preview",retain:"temporary")
            _ = try service.registerArtifacts(s,db:db,args:AgentRequest(artifacts:[input]))
            let end = try finish(s,outcome)
            try ensure(end["pendingReview"] as? Int == (outcome == "succeeded" ? 0 : 1))
            return path
        }
        let first = try build("one"), second = try build("two"), third = try build("three")
        let other = try build("four","beta"), failed = try build("fail","debug","failed")
        let release = try build("package","release"), signed = try build("signed")
        try db.run("UPDATE sessions SET recheckAt=NULL WHERE endedAt IS NOT NULL")
        let shelf = try BuildShelf(db)
        try ensure(Set(shelf.locks.map(\.path)) == Set([second,third,other,failed,release,signed]))
        try ensure(try SessionGuard.locks(db,now:at).allSatisfy { $0.path != first })
        try ensure(try db.scalar("SELECT retain FROM artifacts WHERE canonicalPath=?",[signed]) == "keep")
        let reuse = try shelf.reuse(project:job.projectID,task:job.task,variant:"debug",head:job.head,db:db)
        try ensure(reuse.map(\.path) == [third,second] && reuse.allSatisfy { $0.sameCommit == true })
        try ensure(try shelf.reuse(project:job.projectID,task:job.task,variant:"debug",head:"different",db:db).isEmpty)
        let active = try start()
        try ensure(try shelf.reuse(project:job.projectID,task:job.task,variant:"debug",head:job.head,db:db).isEmpty)
        try finish(active)
        try put(third + "/Demo.app/Contents/Resources/Demo.pck","GDPCchanged")
        try ensure(try BuildShelf(db).locks.contains { $0.path == first })
        let review = try db.pendingReviews().first { $0.path == failed }!
        try db.completeReview(id:review.id,generation:review.generation,now:at)
        try ensure(try BuildShelf(db).locks.contains { $0.path == failed })
        let revision = Int(try db.scalar("SELECT policyRevision FROM meta")!)!
        try BuildShelf.setLimit(1,expected:revision,db:db)
        try ensure(try !BuildShelf(db).locks.contains { $0.path == first })
        do { try BuildShelf.setLimit(0,expected:revision,db:db); fatalError() } catch let e as AgentError { try ensure(e.code == AgentError.conflict.code) }
        try BuildShelf.setLimit(0,expected:revision+1,db:db)
        try ensure(try BuildShelf(db).locks.contains { $0.path == first })
        for kind in ["screenshot","release-build","test-video","source","final-asset"] {
            let input = ArtifactInput(path:tree+"/review/test",kind:kind,purpose:"test",retain:"temporary")
            try ensure(input.effective == (kind == "screenshot" ? "until-review":"keep"))
        }
        let video = tree + "/review/movie/demo.mov"
        let movie = try start()
        try put(video,"fixture")
        let clip = ArtifactInput(path:video,kind:"test-video",purpose:"preview",retain:"temporary")
        _ = try service.registerArtifacts(movie,db:db,args:AgentRequest(artifacts:[clip]))
        try finish(movie)
        let videoReview = try db.pendingReviews().first { $0.path == video }!
        try db.completeReview(id:videoReview.id,generation:videoReview.generation,now:at)
        try ensure(try SessionGuard.locks(db,now:at).contains { $0.path == video && $0.code == "retained" })
        let inbox = try CleanupInbox.read(db,candidates:[],now:at,session:movie.id)
        try ensure(inbox.packages.first?.outputs.first?.state == "manual_video" && inbox.daily?.count == 0)
        var packet = CleanupInbox.Package(id:"p",client:"codex",project:"demo",projectID:"d",task:"test",outcome:"succeeded",ended:at)
        for (id,path,value) in [("A",first,10),("B",first+"/child",3),("A",first,10),("C",other,0)] {
            packet.outputs.append(.init(id:id,path:path,generation:"g",kind:"test-log",purpose:"test",state:"candidate",candidateID:id,
                                       privateBytes:value == 0 ? nil:Int64(value),bytes:20,preview:false))
        }
        let daily = CleanupInbox.packet([packet],now:at)
        try ensure(daily.count == 2 && daily.candidateIDs == ["A","C"] && daily.unknown == 1 && daily.knownPrivateBytes == 10)
        try ensure(try CleanupInbox.read(db,candidates:[],now:at).packages.first { $0.id == job.id }?.budget?.deviation == 4*gb)
        print("Budget, Messung, parallele Aufgaben, Wiederverwendung, Schutz und Tagesauswahl OK")
    }

    static func estimateSnapshot(_ db: AgentStore, _ s: SessionRecord, _ estimate: Reserve, _ at: Int) throws {
        let saved = try BuildBudget.load(db,run:s.runID)
        try BuildBudget(estimate,at:at,threshold:0).save(db,run:s.runID)
        precondition(saved?.peak == 34*gb && saved?.samples == 10)
        let current = try BuildBudget.load(db,run:s.runID)
        precondition(current?.at == s.started)
    }
}
