import Foundation

/// One scenario per process and fixture. Files are invented, the engine and the disk are real.
@main
struct StackTests {
    static let root = scanRoot
    static let pile = scanRoot+"/Documents/ChatGPT/orbit"

    static func expect(_ value: @autoclosure () throws -> Bool,_ text: @autoclosure () -> String = "",_ line: Int = #line) rethrows {
        if try !value() {
            for child in children { child.terminate() }
            FileHandle.standardError.write(Data("StackTests:\(line) \(text())\n".utf8))
            exit(1)
        }
    }
    static var children = [Process]()
    static var archive: Archive!
    static var db: AgentStore!
    static var service: StorageService!

    @discardableResult
    static func put(_ path: String,_ text: String) throws -> String {
        try FileManager.default.createDirectory(atPath:(path as NSString).deletingLastPathComponent,withIntermediateDirectories:true)
        try Data(text.utf8).write(to:URL(fileURLWithPath:path))
        return path
    }
    static func look(_ path: String) -> stat { var st = stat(); expect(lstat(path,&st) == 0,path); return st }
    static func seal(_ path: String,_ removable: Bool = true) -> String {
        do { return try StackSeal.read(path,removable:removable).seal } catch { return (error as? AgentError)?.code ?? "\(error)" }
    }
    static func shell(_ program: String,_ arguments: String...) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath:program); p.arguments = arguments
        try p.run(); p.waitUntilExit()
        expect(p.terminationStatus == 0,"\(program) \(arguments)")
    }

    static func main() throws {
        guard let location = Archive.testLocation, location.path.hasPrefix("/private/tmp/diskmoth-stapel."),
              root.hasPrefix("/private/tmp/diskmoth-stapel.") else { fatalError("own fixture required") }
        defer { for child in children where child.isRunning { child.terminate() } }
        archive = try Archive()
        db = try AgentStore(archive.folder,write:true)
        service = StorageService(archive:archive)
        let arguments = CommandLine.arguments
        switch arguments[1] {
        case "seal": try sealing()
        case "success": try success()
        case "approval": try approval()
        case "race": try race()
        case "open": try opened()
        case "links": try links()
        case "stage": try stageTrouble()
        case "original": try original()
        case "removal": try removal()
        case "journal": try journal()
        case "cancel": try cancel()
        case "places": try places()
        case "crash": try crash(arguments[2])
        case "recover": try recovered(arguments[2])
        case "lostcrash": try lostCrash(arguments[2])
        case "lostrecover": try lostRecovered(arguments[2])
        case "gitlostcrash": try gitCrash(arguments[2])
        case "gitlostrecover": try gitLost()
        case "swap": try swap()
        case "deadline": try deadline()
        case "watch": try watch()
        case "kept": try keptLeaves()
        case "access": try denied(arguments[2])
        case "git": try checkpoints()
        case "history": try withoutHistory()
        case "historycrash": try historyCrash(arguments[2])
        case "historyrecover": try gitRecovered(arguments[2])
        case "gitcrash": try gitCrash(arguments[2])
        case "gitrecover": try gitRecovered(arguments[2])
        case "gain": try gain()
        case "foreign": try foreignVolume()
        case "full": try full(arguments[2])
        case "cost": try cost(Int(arguments[2])!)
        case "gitcost": try gitCost(Int(arguments[2])!)
        default: fatalError("unknown scenario")
        }
        try expect(try db.scalar("PRAGMA integrity_check") == "ok")
        print(arguments[1...].joined(separator:" "),"OK")
    }

    // MARK: Fixture

    static let kept = pile+"/orbit-neu/Orbit.app"
    static var ablage: String { Archive.physical(archive.folder)+"/ablage" }
    static func staged() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath:ablage)) ?? []).sorted() }

    /// Relative path to type, rights and content. Links count as links.
    static func tree(_ path: String) -> [String:String] {
        var result = [String:String]()
        func visit(_ p: String,_ name: String) {
            var st = stat()
            guard lstat(p,&st) == 0 else { return }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                result[name] = "d\(st.st_mode)"
                for child in (try? FileManager.default.contentsOfDirectory(atPath:p)) ?? [] { visit(p+"/"+child,name+"/"+child) }
            case S_IFLNK: result[name] = "l"+((try? FileManager.default.destinationOfSymbolicLink(atPath:p)) ?? "?")
            default: result[name] = "f\(st.st_mode)"+((try? Data(contentsOf:URL(fileURLWithPath:p)).base64EncodedString()) ?? "?")
            }
        }
        visit(path,"")
        return result
    }
    /// The simple judge of these tests. Every entry of the unit has an equal one in the witness.
    static func equal(_ unit: StackUnit) -> Bool {
        guard unit.proof == .copy, let witness = unit.witness else { return unit.proof == .temporary }
        let a = tree(unit.path), b = tree(witness)
        return !a.isEmpty && a.allSatisfy { b[$0.key] == $0.value }
    }
    static func unit(_ path: String,_ proof: StackProof = .copy,witness: String? = kept) throws -> StackUnit {
        let s = try StackSeal.read(path), w = proof == .copy ? witness:nil
        return StackUnit(path:path,proof:proof,witness:w,product:nil,bytes:s.bytes,files:s.files,born:1_700_000_000,changed:s.changed,
                         seal:s.seal,witnessSeal:try w.map { try StackSeal.read($0,removable:false).seal })
    }
    static func package(_ units: [StackUnit],sign: Stack.Sign = .pile) throws -> StackPackage {
        let gain = try SetGain.read(units.map(\.path))
        let stack = Stack(id:"st_test",sign:sign,title:"orbit",place:pile,members:[],count:units.count,bytes:units.reduce(0) { $0+$1.bytes },
                          restingBytes:0,restingCount:0,days:[])
        return StackPackage(stack:stack,units:units,gain:gain.gain,possible:gain.possible,held:[:],kept:access(kept,F_OK) == 0 ? [kept]:[],unique:[],uniqueCount:0,
                            keep:1,at:epoch(),revision:try db.revision())
    }
    /// `count` older builds with the same content, each in its own folder beside something to keep.
    static func builds(_ count: Int) throws -> [String] {
        _ = try bundle(kept)
        return try (0..<count).map { i in
            try put(pile+"/orbit-\(i)/bericht.txt","Bericht \(i)")
            return try bundle(pile+"/orbit-\(i)/Orbit.app")
        }
    }
    @discardableResult
    static func run(_ package: StackPackage,verify: @escaping (StackUnit) -> Bool = equal,cancelled: @escaping () -> Bool = { false },deadline: Int? = nil,
                    confirm: (StackPackage) -> Bool = { _ in true },_ checkpoint: @escaping StackRun.Checkpoint = { _,_,_ in }) throws -> StackRun.Report {
        guard let r = try StackRun.perform(db,service:service,package:package,verify:verify,confirm:confirm,cancelled:cancelled,deadline:deadline,checkpoint:checkpoint)
        else { return StackRun.Report(action:"declined") }
        return r
    }
    /// The whole promise after a refusal: nothing moved, nothing left behind, the reason is named.
    static func untouched(_ report: StackRun.Report,_ paths: [String],_ before: [[String:String]],_ reason: String,_ line: Int = #line) {
        expect(report.removedCount == 0 && report.unresolved.isEmpty && report.skippedCount == [reason:paths.count],"\(report)",line)
        expect(paths.map(tree) == before,"content",line)
        expect(staged().isEmpty,"\(staged())",line)
    }
    static func session(_ project: String,_ key: String) throws {
        try FileManager.default.createDirectory(atPath:project,withIntermediateDirectories:true)
        let st = look(project)
        // It began after every package here was made. Otherwise the gate takes them for its own output.
        let now = String(epoch()), started = String(epoch()+3600)
        try db.run("INSERT INTO sessions(id,requestID,client,taskKind,project,state,startedAt,heartbeatAt,ownerDigest,revision) VALUES(?,?,'codex','build','orbit','active',?,?,'x',0)",
                   [key,key,started,now])
        try db.run("INSERT INTO session_roots(sessionID,canonicalPath,device,inode) VALUES(?,?,?,?)",[key,project,String(st.st_dev),String(st.st_ino)])
    }
    static func holder(_ code: String,_ path: String) throws -> Process {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
        p.arguments = ["-c","import os,sys,time\npath=sys.argv[1]\n"+code+"\nprint('ok',flush=True)\ntime.sleep(120)",path]
        p.standardOutput = out
        try p.run()
        children.append(p)
        expect(out.fileHandleForReading.availableData.count > 0)
        return p
    }

    static func bundle(_ path: String) throws -> String {
        try put(path+"/Contents/Info.plist","<plist/>")
        try put(path+"/Contents/Frameworks/Kit.framework/Versions/A/Kit","kit")
        expect(symlink("A",path+"/Contents/Frameworks/Kit.framework/Versions/Current") == 0)
        expect(symlink("Versions/Current/Kit",path+"/Contents/Frameworks/Kit.framework/Kit") == 0)
        try put(path+"/Contents/MacOS/Orbit","binary")
        return path
    }

    // The seal holds through a rename of the unit. Everything else breaks it, also with old dates.
    static func sealing() throws {
        let app = try bundle(pile+"/one/Orbit.app"), other = pile+"/other"
        try FileManager.default.createDirectory(atPath:other,withIntermediateDirectories:true)
        let first = seal(app), size = first.count
        expect(size == 64,first)
        expect(seal(app) == first)
        usleep(20_000)
        expect(rename(app,other+"/moved") == 0)
        expect(seal(other+"/moved") == first)
        expect(rename(other+"/moved",app) == 0 && seal(app) == first)

        let file = app+"/Contents/MacOS/Orbit"
        var last = first
        func breaks(_ what: String,_ line: Int = #line,_ change: () throws -> Void) rethrows {
            try change()
            let next = seal(app)
            expect(next.count == size && next != last,what+" "+next,line)
            last = next
        }
        func rewrite(_ path: String) {
            let st = look(path)
            let fd = open(path,O_WRONLY)
            expect(fd >= 0 && pwrite(fd,"B",1,0) == 1)
            var times = [st.st_atimespec,st.st_mtimespec]
            expect(futimens(fd,&times) == 0)
            close(fd)
        }
        breaks("write with old dates") { rewrite(file) }
        breaks("mode") { chmod(file,0o755) }
        breaks("mark on a file") { expect(setxattr(file,"com.example.mark","1",1,0,0) == 0) }
        breaks("mark on the root") { expect(setxattr(app,"com.apple.metadata:_kMDItemUserTags","rot",3,0,0) == 0) }
        try breaks("added file") { try put(app+"/Contents/Notiz.txt","von Hand") }
        breaks("removed file") { expect(unlink(app+"/Contents/Notiz.txt") == 0) }
        let link = app+"/Contents/Frameworks/Kit.framework/Kit"
        breaks("link target") { expect(unlink(link) == 0 && symlink("Versions/A/Kit",link) == 0) }
        try breaks("replaced by an equal file") {
            try put(app+"/new","binary"); expect(rename(app+"/new",file) == 0)
        }

        // A single file has no parent in the seal. Its write generation shows what the dates hide.
        let zip = try put(pile+"/one.zip","archive")
        let before = seal(zip)
        expect(before.count == size)
        expect(rename(zip,other+"/z") == 0 && seal(other+"/z") == before && rename(other+"/z",zip) == 0)
        rewrite(zip)
        expect(seal(zip).count == size && seal(zip) != before)

        // What a removal could not finish or must not touch is refused beforehand.
        func refuses(_ code: String,_ path: String = app,_ line: Int = #line) { expect(seal(path) == code,seal(path),line) }
        chflags(file,UInt32(UF_IMMUTABLE)); refuses("locked")
        expect(seal(app,false).count == size)
        chflags(file,0)
        try shell("/bin/chmod","+a","everyone deny delete",file); refuses("access_rule")
        try shell("/bin/chmod","-N",file)
        chmod(app+"/Contents/MacOS",0o555); refuses("not_permitted"); chmod(app+"/Contents/MacOS",0o755)
        chmod(app+"/Contents/MacOS",0); refuses("not_permitted")
        expect(seal(app,false) == "unreadable")
        chmod(app+"/Contents/MacOS",0o755)
        expect(Darwin.link(file,pile+"/outside") == 0); refuses("hard_link")
        unlink(pile+"/outside")
        expect(Darwin.link(file,app+"/Contents/MacOS/Zwei") == 0)
        expect(seal(app).count == size)
        try FileManager.default.createDirectory(atPath:app+"/x/.git",withIntermediateDirectories:true); refuses("repository")
        expect(rmdir(app+"/x/.git") == 0)
        expect(mkfifo(app+"/x/pipe",0o600) == 0); refuses("unsupported"); unlink(app+"/x/pipe")
        // A file mapped for writing has no final state.
        let fd = open(file,O_RDWR), map = mmap(nil,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0)!
        map.storeBytes(of:66,as:UInt8.self)
        refuses("process_open")
        munmap(map,4096); close(fd)
        expect(seal(app).count == size,seal(app))
        // Links in the way and at the root lead nowhere.
        expect(symlink(pile+"/one",pile+"/way") == 0 && symlink(app,pile+"/direct") == 0)
        refuses("unreadable",pile+"/way/Orbit.app"); refuses("unsupported",pile+"/direct")
        refuses("changed",pile+"/missing")
        refuses("own_storage",Archive.physical(Archive.location())+"/x")
    }


    // MARK: Runs

    static func success() throws {
        let apps = try builds(2)
        let zip = try put(pile+"/orbit-1.zip","archive"), twin = try put(pile+"/orbit-9.zip","archive")
        let folder = pile+"/tmp-a"
        try put(folder+"/leer/x.txt",String(repeating:"x",count:50_000))
        let outside = try put(pile+"/original.txt","Original")
        expect(symlink(outside,folder+"/zeiger") == 0)
        let keeps = [kept,twin,outside,pile+"/orbit-0/bericht.txt",pile+"/orbit-1/bericht.txt"], before = keeps.map(tree)
        let found = try package([unit(apps[0]),unit(apps[1]),unit(zip,witness:twin),unit(folder,.temporary)])
        expect(found.sound)
        var order = [String](), shown: StackPackage?, phases = [StackRun.Step.Phase]()
        let report = try StackRun.perform(db,service:service,package:found,verify:equal,confirm:{ shown = $0; return true },
            progress:{ if phases.last != $0.phase { phases.append($0.phase) } },checkpoint:{ stage,_,_ in if order.last != stage { order.append(stage) } })!
        expect(shown?.id == found.id && shown?.gain == found.gain)
        expect(report.removedCount == 4 && report.removed.count == 4 && report.skippedCount.isEmpty && report.unresolved.isEmpty,"\(report)")
        for path in [apps[0],apps[1],zip,folder] { expect(access(path,F_OK) != 0,path) }
        expect(keeps.map(tree) == before)
        expect(staged().isEmpty,"\(staged())")
        expect(order.first == "intent" && order.firstIndex(of:"verified")! < order.firstIndex(of:"retire_intent")!)
        expect(phases.first == .checking && phases.contains(.moving) && phases.last == .removing,"\(phases)")
        expect(report.bytes >= 50_000 && report.bytes <= found.gain,"\(report.bytes) \(found.gain)")
        try expect(try db.rows("SELECT state,count(*) FROM clone_items GROUP BY state") == [["completed","4"]])
        try expect(try db.scalar("SELECT state FROM clone_plans WHERE ruleVersion=3") == "completed")
        try expect(try Int64(db.scalar("SELECT sum(privateUsed) FROM clone_items")!) == report.bytes)
        try db.guardClaims([pile])
        try expect(try StackRun.unresolved(db,archive:archive).isEmpty)
    }

    static func approval() throws {
        let app = try builds(1)[0]
        func attempt(_ reason: String,_ line: Int = #line,change: () throws -> Void,undo: () throws -> Void) throws {
            let found = try package([unit(app)])
            var state = [[String:String]]()
            let report = try run(found,confirm:{ _ in try! change(); state = [tree(app)]; return true })
            untouched(report,[app],state,reason,line)
            try undo()
        }
        let before = [tree(app)]
        try expect(try run(package([unit(app)]),confirm:{ _ in false }).action == "declined")
        expect([tree(app)] == before && staged().isEmpty)
        try expect(try db.scalar("SELECT count(*) FROM clone_plans") == "0")

        let file = app+"/Contents/MacOS/Orbit"
        try attempt("changed",change:{ try put(file,"binarz") },undo:{ try put(file,"binary") })
        try attempt("changed",change:{ try put(app+"/Contents/Notiz.txt","neu") },undo:{ unlink(app+"/Contents/Notiz.txt") })
        try attempt("session_active",change:{ try session(pile+"/orbit-0","s1") },undo:{ try db.run("DELETE FROM sessions") })
        try attempt("witness_changed",change:{ try put(kept+"/Contents/MacOS/Orbit","neuer!") },undo:{ try put(kept+"/Contents/MacOS/Orbit","binary") })
        // The path now leads elsewhere.
        try attempt("unreadable",change:{ expect(rename(pile+"/orbit-0",pile+"/weg") == 0 && symlink(pile+"/weg",pile+"/orbit-0") == 0) },
                    undo:{ unlink(pile+"/orbit-0"); expect(rename(pile+"/weg",pile+"/orbit-0") == 0) })
        // The proof itself is asked again after the dialog.
        var asked = 0
        var report = try run(package([unit(app)]),verify:{ _ in asked += 1; return asked == 1 })
        untouched(report,[app],[tree(app)],"proof_lost")
        expect(asked == 2)
        // A picked unit has no proof, but it is asked about links and tags all the same, also after the dialog.
        asked = 0
        report = try run(package([unit(app,.chosen)]),verify:{ _ in asked += 1; return asked == 1 })
        untouched(report,[app],[tree(app)],"referenced")
        expect(asked == 2)
        // A rule changes while the dialog is open.
        do { _ = try run(package([unit(app)]),confirm:{ _ in try! db.run("UPDATE meta SET policyRevision=policyRevision+1"); return true }); expect(false) }
        catch let e as AgentError { expect(e.code == "policy_changed",e.code) }
        expect(!tree(app).isEmpty && staged().isEmpty)
        // Kept by a person, and already blocked before the dialog: nobody is asked.
        var p = Protection(); p.paths = [pile+"/orbit-0"]; try p.save(to:archive.folder)
        report = try run(package([unit(app)]),confirm:{ _ in expect(false); return true })
        expect(report.action.isEmpty && report.skippedCount == ["keep":1],"\(report)")
        try Protection().save(to:archive.folder)
        // One free and one blocked unit: the dialog shows the free one with its own amount.
        let second = try bundle(pile+"/orbit-5/Orbit.app")
        try session(pile+"/orbit-5","s2")
        let both = try package([unit(app),unit(second)])
        report = try run(both,confirm:{ shown in expect(shown.units.map(\.path) == [app] && shown.gain < both.gain); return true })
        expect(report.removedCount == 1 && access(second,F_OK) == 0 && access(app,F_OK) != 0 && report.skippedCount == ["session_active":1],"\(report)")
        try db.run("DELETE FROM sessions")
        // Broken packages never reach the dialog.
        let u = try unit(second)
        let chain = StackUnit(path:kept,proof:.copy,witness:twin(),product:nil,bytes:1,files:1,born:0,changed:0,seal:"x",witnessSeal:"x")
        for bad in [[u,u],[u,chain],[]] {
            do { _ = try run(raw(bad),confirm:{ _ in expect(false); return true }); expect(false) }
            catch let e as AgentError { expect(e.code == "package_invalid",e.code) }
        }
    }
    static func twin() -> String { pile+"/orbit-8/Orbit.app" }
    static func raw(_ units: [StackUnit]) throws -> StackPackage {
        let p = try package([])
        return StackPackage(stack:p.stack,units:units,gain:0,possible:0,held:[:],kept:[],unique:[],uniqueCount:0,keep:1,at:p.at,revision:p.revision)
    }

    static func race() throws {
        let app = try builds(1)[0], before = [tree(app)]
        func attempt(_ stage: String,_ reason: String,_ change: @escaping (String) throws -> Void,undo: () throws -> Void = {},_ line: Int = #line) throws {
            let report = try run(package([unit(app)])) { s,_,staged in if s == stage { try change(staged) } }
            untouched(report,[app],before,reason,line)
            try undo()
        }
        try attempt("intent","session_active",{ _ in try session(pile+"/orbit-0","a") },undo:{ try db.run("DELETE FROM sessions") })
        try attempt("swap_intent","session_active",{ _ in try session(pile,"b") },undo:{ try db.run("DELETE FROM sessions") })
        // Known in time, so the package never leaves its place, not even for a moment.
        untouched(try run(package([unit(app)])) { s,_,_ in
            if s == "swap_intent" { try session(pile,"b2") }
            expect(s != "moved","moved during a task")
        },[app],before,"session_active")
        try db.run("DELETE FROM sessions")
        try attempt("verified","session_active",{ _ in try session(pile,"c") },undo:{ try db.run("DELETE FROM sessions") })
        try attempt("verified","policy_changed") { _ in try db.run("UPDATE meta SET policyRevision=policyRevision+1") }
        try attempt("moved","witness_changed",{ _ in try put(kept+"/Contents/MacOS/Orbit","neuer!") },undo:{ try put(kept+"/Contents/MacOS/Orbit","binary") })
        try attempt("verified","witness_changed",{ _ in try put(kept+"/Contents/MacOS/Orbit","neuer!") },undo:{ try put(kept+"/Contents/MacOS/Orbit","binary") })

        // Content changes after the rename, by someone who found the stage. The unit returns with the change.
        var report = try run(package([unit(app)])) { s,_,staged in if s == "moved" { try put(staged+"/Contents/MacOS/Orbit","BINARY") } }
        expect(report.skippedCount == ["changed":1] && staged().isEmpty,"\(report)")
        expect(tree(app)["/Contents/MacOS/Orbit"] != before[0]["/Contents/MacOS/Orbit"])
        try put(app+"/Contents/MacOS/Orbit","binary")

        // The name leads to another package in the last instant. That one goes straight back.
        let other = try bundle(pile+"/fremd/Orbit.app")
        try put(other+"/Contents/eigen.txt","eigen")
        report = try run(package([unit(app)])) { s,path,_ in
            if s == "at_move" { expect(rename(path,path+".alt") == 0 && rename(other,path) == 0) }
        }
        expect(report.skippedCount == ["changed":1] && report.unresolved.isEmpty && staged().isEmpty,"\(report)")
        expect(tree(app)["/Contents/eigen.txt"] != nil && tree(app+".alt") == before[0])
        expect(rename(app,other) == 0 && rename(app+".alt",app) == 0)
        report = try run(package([unit(app)])) { s,path,_ in
            if s == "before_move" { expect(rename(path,path+".alt") == 0 && symlink(kept,path) == 0) }
        }
        expect(report.skippedCount == ["changed":1] && staged().isEmpty && access(kept,F_OK) == 0,"\(report)")
        expect(unlink(app) == 0 && rename(app+".alt",app) == 0)
        try expect(try run(package([unit(app)])).removedCount == 1)
    }

    static func opened() throws {
        let app = try builds(1)[0], file = app+"/Contents/MacOS/Orbit", before = [tree(app)]
        for (code,target) in [("f=open(path,'rb')",file),("os.chdir(path)",app+"/Contents"),("d=os.open(path,os.O_RDONLY)",app)] {
            let p = try holder(code,target)
            let report = try run(package([unit(app)]),confirm:{ _ in expect(false,code); return true })
            untouched(report,[app],before,"process_open")
            p.terminate(); p.waitUntilExit()
        }
        // Opened after the last look at the path. The open file is found again in the stage.
        for (code,target) in [("f=open(path,'r+b')",file),("os.chdir(path)",app+"/Contents"),
                              ("import mmap\nf=open(path,'rb');m=mmap.mmap(f.fileno(),0,prot=mmap.PROT_READ);f.close()",file)] {
            var p: Process?
            let report = try run(package([unit(app)])) { s,_,_ in if s == "before_move" { p = try holder(code,target) } }
            untouched(report,[app],before,"process_open")
            p!.terminate(); p!.waitUntilExit()
            expect(report.programs?.isEmpty == false,"\(report.programs ?? [])")
        }
        // Somebody only looks for a moment. The run waits, looks again and finishes.
        var p: Process?
        let report = try run(package([unit(app)])) { s,_,_ in
            if s == "before_move" { p = try holder("f=open(path,'rb')",file); DispatchQueue.global().asyncAfter(deadline:.now()+3) { p?.terminate() } }
        }
        p?.waitUntilExit()
        expect(report.removedCount == 1 && report.skippedCount.isEmpty,"\(report)")
        // Leftovers of an app get no second look: whoever touched one is at work there, although the file is closed again.
        let rest = try bundle(pile+"/rest/Orbit.app"), own = [tree(rest)]
        var visitor: Process?
        let woken = try run(package([unit(rest,.temporary)])) { s,_,_ in
            if s == "before_move" { visitor = try holder("f=open(path,'rb')",rest+"/Contents/MacOS/Orbit"); DispatchQueue.global().asyncAfter(deadline:.now()+1) { visitor?.terminate() } }
        }
        visitor?.waitUntilExit()
        untouched(woken,[rest],own,"process_open")
        // What the app said about the contents reaches the dialog, and only for the packages it shows.
        var pack = try package([unit(rest,.temporary)]), told: StackWorth?
        pack.worth = StackWorth()
        _ = try StackRun.perform(db,service:service,package:pack,verify:{ _ in true },confirm:{ told = $0.worth; return false })
        expect(told == StackWorth(),"\(String(describing:told))")
    }

    static func links() throws {
        _ = try bundle(kept)
        let secret = try put(pile+"/geheim/datei.txt","bleibt"), folder = pile+"/tmp-1"
        try put(folder+"/a.txt","a")
        expect(symlink(pile+"/geheim",folder+"/ordner") == 0 && symlink(secret,folder+"/datei") == 0 && symlink("/",folder+"/wurzel") == 0)
        let before = tree(pile+"/geheim")
        // After the commit a folder of the list turns into a link. The removal does not follow it.
        try put(folder+"/tief/b.txt","b")
        var report = try run(package([unit(folder,.temporary)])) { s,_,staged in
            guard s == "retire_intent" else { return }
            expect(rename(staged+"/tief",staged+"/weg") == 0 && symlink(pile+"/geheim",staged+"/tief") == 0)
        }
        expect(tree(pile+"/geheim") == before)
        expect(report.unresolved.map(\.reason) == ["late_change"] && report.removedCount == 0,"\(report)")
        // The foreign parts stay and are named, also after another start.
        try StackRun.recover(db,archive:archive)
        let open = try StackRun.unresolved(db,archive:archive)
        expect(open.count == 1 && open[0].kept != nil && access(open[0].kept!+"/weg/b.txt",F_OK) == 0,"\(open)")
        expect(tree(pile+"/geheim") == before)
        let next = pile+"/tmp-2"
        try put(next+"/a.txt","a"); expect(symlink(pile+"/geheim",next+"/ordner") == 0)
        report = try run(package([unit(next,.temporary)]))
        expect(report.removedCount == 1 && tree(pile+"/geheim") == before,"\(report)")
    }

    static func stageTrouble() throws {
        let app = try builds(1)[0], before = [tree(app)]
        try expect(try run(package([unit(app)]),confirm:{ _ in false }).action == "declined")
        // Nothing can be created in the stage.
        chmod(ablage,0o500)
        untouched(try run(package([unit(app)])),[app],before,"store_unavailable")
        chmod(ablage,0o700)
        // The place of the package does not allow a rename.
        let report = try run(package([unit(app)])) { s,_,_ in if s == "before_move" { chmod(pile+"/orbit-0",0o500) } }
        chmod(pile+"/orbit-0",0o755)
        untouched(report,[app],before,"not_permitted")
        // A link instead of the stage stops everything before the dialog.
        expect(rename(ablage,ablage+".alt") == 0 && symlink(ablage+".alt",ablage) == 0)
        do { _ = try run(package([unit(app)]),confirm:{ _ in expect(false); return true }); expect(false) }
        catch let e as AgentError { expect(e.code == "unsupported",e.code) }
        unlink(ablage); expect(rename(ablage+".alt",ablage) == 0)
        // A name that is already taken in the stage is never overwritten.
        let taken = try run(package([unit(app)])) { s,_,staged in if s == "before_move" { try put(staged+"/fremd.txt","fremd") } }
        expect(taken.removedCount == 0 && taken.skippedCount == ["failed":1] && [tree(app)] == before,"\(taken)")
        expect(staged().count == 1)
    }

    static func original() throws {
        let app = try builds(1)[0], before = tree(app)
        // Something new appears at the old place while the unit has to go back. Both stay.
        let report = try run(package([unit(app)])) { s,path,_ in
            if s == "verified" { try put(path+"/neu.txt","neu"); try session(pile,"x") }
        }
        expect(report.unresolved.count == 1 && report.unresolved[0].reason == "original_exists","\(report)")
        let place = report.unresolved[0].kept!
        expect(tree(place) == before && tree(app).keys.contains("/neu.txt"))
        do { try db.guardClaims([app]); expect(false) } catch let e as AgentError { expect(e.code == "needs_recovery",e.code) }
        try StackRun.recover(db,archive:archive)
        try expect(try StackRun.unresolved(db,archive:archive).map(\.reason) == ["original_exists"])
        expect(tree(place) == before && tree(app).keys.contains("/neu.txt"))
        // Once the place is free again, the next start puts it back.
        expect(rename(app,app+".neu") == 0)
        try StackRun.recover(db,archive:archive)
        expect(tree(app) == before && staged().isEmpty)
        try expect(try StackRun.unresolved(db,archive:archive).isEmpty)
        try db.guardClaims([app])
        try db.run("DELETE FROM sessions")
        // A new package at the old place is not part of an approval that goes through.
        let done = try run(package([unit(app)])) { s,path,_ in if s == "verified" { try put(path+"/neu.txt","neu") } }
        expect(done.removedCount == 1 && Set(tree(app).keys) == ["","/neu.txt"],"\(done)")
    }

    static func removal() throws {
        let apps = try builds(3)
        // A lock appears after the commit. The rest waits in the stage until it is gone.
        var place = ""
        var report = try run(package([unit(apps[0])])) { s,_,staged in
            if s == "retire_intent" { place = staged; expect(chflags(staged+"/Contents/MacOS/Orbit",UInt32(UF_IMMUTABLE)) == 0) }
        }
        expect(report.removedCount == 0 && report.unresolved.map(\.reason) == ["remove_failed"] && report.unresolved[0].kept == place,"\(report)")
        try StackRun.recover(db,archive:archive)
        expect(access(place+"/Contents/MacOS/Orbit",F_OK) == 0)
        chflags(place+"/Contents/MacOS/Orbit",0)
        try StackRun.recover(db,archive:archive)
        expect(staged().isEmpty,"\(staged())")
        try expect(try db.rows("SELECT state,reason FROM clone_items") == [["completed","reconciled"]])
        // A file that nobody approved keeps its folder.
        report = try run(package([unit(apps[1])])) { s,_,staged in if s == "retire_intent" { try put(staged+"/Contents/neu.txt","neu") } }
        expect(report.unresolved.map(\.reason) == ["foreign_content"],"\(report)")
        expect(Set(tree(report.unresolved[0].kept!).keys) == ["","/Contents","/Contents/neu.txt"])
        // A listed file that changed after the commit stays as well.
        report = try run(package([unit(apps[2])])) { s,_,staged in if s == "retire_intent" { try put(staged+"/Contents/MacOS/Orbit","BINARY") } }
        expect(report.unresolved.map(\.reason) == ["late_change"],"\(report)")
        try expect(try Data(contentsOf:URL(fileURLWithPath:report.unresolved[0].kept!+"/Contents/MacOS/Orbit")) == Data("BINARY".utf8))
        expect(tree(kept).count > 5)
    }

    static func journal() throws {
        let apps = try builds(6), victim = pile+"/wichtig"
        try put(victim+"/a.txt","wichtig")
        let safe = tree(victim)
        struct Stop: Error {}
        /// Leaves one open row at the wanted step, as a crash would.
        func interrupted(_ app: String,_ stage: String,forge: @escaping (String,String) throws -> Void) throws {
            let main = db!, before = try Set(db.rows("SELECT id FROM clone_plans").map { $0[0] })
            _ = try? run(package([unit(app)])) { s,_,staged in
                guard s == stage else { return }
                let id = try main.rows("SELECT id FROM clone_plans").map { $0[0] }.first { !before.contains($0) }!
                try forge(id,staged)
                throw Stop()
            }
        }
        func item(_ path: String) throws -> StackRun.Item? { try StackRun.unresolved(db,archive:archive).first { $0.path == path } }
        func reason(_ code: String,_ path: String,_ line: Int = #line) throws {
            try StackRun.recover(db,archive:archive)
            let open = try item(path)
            expect(open?.reason == code,"\(String(describing:open))",line)
            expect(tree(victim) == safe,"victim",line)
        }
        // Another path, another name, another list, and a commit that never happened.
        try interrupted(apps[0],"swapped") { id,_ in try db.run("UPDATE clone_items SET targetKey=? WHERE planID=?",[victim+"/ziel",id]) }
        try reason("journal_invalid",victim+"/ziel"); expect(access(victim+"/ziel",F_OK) != 0)
        try interrupted(apps[1],"swapped") { id,_ in try db.run("UPDATE clone_items SET temporaryName=? WHERE planID=?",["../../tree/Documents/ChatGPT/orbit/wichtig",id]) }
        try reason("journal_invalid",apps[1])
        try interrupted(apps[2],"swapped") { id,_ in try db.run("UPDATE clone_items SET state='retire_intent' WHERE planID=?",[id]) }
        try reason("journal_invalid",apps[2])
        try expect(try tree(item(apps[2])!.kept!).count == tree(kept).count)
        try interrupted(apps[3],"retire_intent") { _,staged in
            let h = FileHandle(forWritingAtPath:staged+".list")!
            h.seekToEndOfFile(); try h.write(contentsOf:Data("0 33188 1 1 1 1 1 \(Data("x".utf8).base64EncodedString())\n".utf8)); try h.close()
        }
        try reason("journal_invalid",apps[3])
        // Another object lies under the name of the staged unit.
        try interrupted(apps[4],"retire_intent") { _,staged in
            expect(rename(staged,staged+".echt") == 0)
            try put(staged+"/fremd.txt","fremd")
        }
        try reason("identity_unverified",apps[4])
        try expect(try access(item(apps[4])!.kept!+"/fremd.txt",F_OK) == 0)
        // Untouched rows of the same journal are still settled: this unit is whole, so it returns.
        try interrupted(apps[5],"retire_intent") { _,_ in }
        try StackRun.recover(db,archive:archive)
        try expect(try StackRun.unresolved(db,archive:archive).count == 5)
        expect(tree(apps[5]) == tree(kept))
    }

    static func cancel() throws {
        let apps = try builds(40), before = apps.map(tree)
        var stop = false
        // Before the commit a stop returns the whole batch.
        var report = try run(package(apps.map { try unit($0) }),cancelled:{ stop }) { s,_,_ in if s == "moved" { stop = true } }
        expect(report.cancelled && report.removedCount == 0 && report.skippedCount == ["cancelled":40] && staged().isEmpty,"\(report)")
        expect(apps.map(tree) == before)
        // After it the current unit is finished and everything else returns.
        stop = false
        report = try run(package(apps.map { try unit($0) }),cancelled:{ stop }) { s,_,_ in if s == "removing" { stop = true } }
        expect(report.cancelled && report.removedCount == 1 && report.skippedCount == ["cancelled":39] && staged().isEmpty,"\(report)")
        expect(report.skipped.count == 20)
        expect(apps.dropFirst().map(tree) == before.dropFirst().map { $0 })
        stop = false
        report = try run(package(apps.dropFirst().map { try unit($0) }))
        expect(report.removedCount == 39 && staged().isEmpty && !tree(kept).isEmpty,"\(report)")
    }

    static func places() throws {
        let home = StackGate.home
        for path in [home,home+"/Documents","/Applications/Orbit.app","/private/tmp/x","/usr/local/x",home+"/a/../b"] { expect(StackGate.outside(path) != nil,path) }
        expect(StackGate.outside(home+"/Library/Keychains/x") == "protected")
        expect(StackGate.outside(home+"/Library/CloudStorage/Drive/x") == "protected")
        expect(StackGate.outside(home+"/Projekt/.git/objects") == "protected")
        expect(StackGate.outside(home+"/Projekt/node_modules/pkg") == "store")
        expect(StackGate.outside(home+"/Projekt/Orbit.app/Contents") == "code")
        expect(StackGate.outside(home+"/Projekt/Orbit.app") == nil && StackGate.outside(pile+"/lauf-1") == nil)
    }

    // The person confirms while a task still works. The run happens later, for exactly these versions.
    static func watch() throws {
        let apps = try builds(5)
        // The packages below keep a single version. The approval only holds while the rule of the person says so.
        var rules = StackRules(); rules.keep["st_test"] = 1; try rules.save(archive)
        var now = epoch(), uptime = 1000.0, calls = [(id: String,package: StackPackage,confirm: StackWatch.Confirm)](), news = 0
        let watch = StackWatch(archive,clock:{ now },elapsed:{ uptime },ready:{ calls.append(($0,$1,$2)) },changed:{ _ in news += 1 })
        func pass(_ seconds: Int) { now += seconds; uptime += Double(seconds) }
        var state: StackWatch.State { watch.states[0] }
        func execute() throws -> StackRun.Report? {
            let call = calls.removeLast()
            let report = try StackRun.perform(db,service:service,package:call.package,verify:equal,confirm:call.confirm)
            watch.finished(call.id,report)
            return report
        }
        try session(pile,"w1")
        let found = try package([unit(apps[0]),unit(apps[1])])
        expect(watch.approve(found) && state.phase == .waiting && state.expiresAt == now+86400 && news == 1)
        watch.wake(); expect(state.waitingFor == "session_active" && calls.isEmpty,"\(state)")
        // The end of the task is seen once. Only a second look after five minutes counts.
        try db.run("DELETE FROM sessions")
        watch.wake(); expect(state.waitingFor == "second_look" && calls.isEmpty)
        pass(299); watch.wake(); expect(calls.isEmpty)
        // A new task in between starts the count again.
        try session(pile,"w2"); pass(1); watch.wake(); expect(state.waitingFor == "session_active" && calls.isEmpty)
        try db.run("DELETE FROM sessions")
        watch.wake(); expect(calls.isEmpty)
        // Meanwhile one unit changes, and the rules get a new number for another reason.
        try put(apps[1]+"/Contents/Notiz.txt","neu")
        try db.run("UPDATE meta SET policyRevision=policyRevision+1")
        pass(300); watch.wake()
        expect(calls.count == 1 && state.phase == .running && state.dropped.map(\.reason) == ["changed"] && state.count == 1,"\(state)")
        // The approval covers the confirmed versions only.
        let call = calls[0]
        expect(!watch.approve(found))
        try expect(!call.confirm(package([unit(apps[1])])) && !call.confirm(package([unit(apps[0]),unit(apps[2])])) && !call.confirm(raw([])))
        try expect(try execute()!.removedCount == 1 && state.phase == .done && state.report?.removedCount == 1)
        expect(access(apps[0],F_OK) != 0 && access(apps[1]+"/Contents/Notiz.txt",F_OK) == 0)
        try expect(!call.confirm(package([unit(apps[1])])))

        // A task starts between the last look and the run. The approval waits again.
        expect(try! watch.approve(package([unit(apps[2])])))
        watch.wake(); pass(300); watch.wake(); expect(calls.count == 1)
        try session(pile,"w3")
        try expect(try execute()!.action.isEmpty && state.phase == .waiting && access(apps[2],F_OK) == 0)
        try db.run("DELETE FROM sessions")
        // Revoked in the last instant: the run asks and gets a no.
        watch.wake(); pass(300); watch.wake(); expect(calls.count == 1)
        watch.revoke(state.packageID)
        try expect(try execute() == nil && state.phase == .revoked && access(apps[2],F_OK) == 0)
        pass(600); watch.wake(); expect(calls.isEmpty)

        // A changed witness takes everything that leans on it.
        expect(try! watch.approve(package([unit(apps[2]),unit(apps[3])])))
        try put(kept+"/Contents/MacOS/Orbit","neuer!")
        watch.wake()
        expect(state.phase == .done && state.dropped.map(\.reason) == ["witness_changed","witness_changed"] && calls.isEmpty,"\(state)")
        try put(kept+"/Contents/MacOS/Orbit","binary")
        // Kept by a person after the confirmation.
        expect(try! watch.approve(package([unit(apps[2])])))
        var p = Protection(); p.paths = [apps[2]]; try p.save(to:archive.folder)
        watch.wake(); expect(state.phase == .done && state.dropped.map(\.reason) == ["keep"])
        try Protection().save(to:archive.folder)

        // One day, also when somebody sets the clock back.
        expect(try! watch.approve(package([unit(apps[3])])))
        watch.wake(); pass(86400); watch.wake(); expect(state.phase == .expired && calls.isEmpty)
        expect(try! watch.approve(package([unit(apps[3])])))
        uptime += 86400; now += 10; watch.wake(); expect(state.phase == .expired && calls.isEmpty)
        // Nothing of it reaches the disk, and a new start knows nothing.
        try expect(try db.scalar("SELECT count(*) FROM clone_plans WHERE state!='completed'") == "0")
        expect(StackWatch(archive,ready:{ _,_,_ in },changed:{ _ in }).states.isEmpty)
        expect(apps[2...].allSatisfy { access($0,F_OK) == 0 })
    }

    // The process dies at every step. A second process decides afterwards.
    static func crash(_ marker: String) throws {
        let app = try builds(1)[0]
        try run(package([unit(app)])) { stage,_,_ in if stage == marker { kill(getpid(),SIGKILL) } }
        expect(false,"checkpoint not reached")
    }
    static func recovered(_ marker: String) throws {
        let app = pile+"/orbit-0/Orbit.app", whole = tree(kept)
        try StackRun.recover(db,archive:archive)
        try StackRun.recover(db,archive:archive)
        // Whole in the stage means back, also after the commit. Only what had begun is finished.
        let gone = ["removing","removed"].contains(marker)
        expect(tree(app) == (gone ? [:]:whole) && whole.count > 5,marker)
        expect(staged().isEmpty,"\(marker) \(staged())")
        try expect(try db.scalar("SELECT state FROM clone_plans") == (gone ? "completed":"failed"),marker)
        try db.guardClaims([pile])
        expect(tree(pile+"/orbit-0").keys.contains("/bericht.txt"))
        if !gone { try expect(try run(package([unit(app)])).removedCount == 1) }
    }

    // A crash, and before the next start a version leaves that had to stay: the witness, or one the dialog named.
    static let other = pile+"/orbit-zwei/Orbit.app"
    static func lostCrash(_ marker: String) throws {
        let app = try builds(1)[0], stage = marker.split(separator:":")[0]
        _ = try bundle(other)
        let p = try package([unit(app)])
        let both = StackPackage(stack:p.stack,units:p.units,gain:p.gain,possible:p.possible,held:[:],kept:[kept,other],unique:[],uniqueCount:0,keep:2,at:p.at,revision:p.revision)
        try run(both) { s,_,_ in if s == stage { kill(getpid(),SIGKILL) } }
        expect(false,"checkpoint not reached")
    }
    static func lostRecovered(_ marker: String) throws {
        let part = marker.split(separator:":"), lost = part[1] == "witness" ? kept:other, app = pile+"/orbit-0/Orbit.app", whole = tree(kept)
        expect(rename(lost,pile+"/weg") == 0)
        // An empty folder of the way out may remain from the crash. Everything else has to stay as it is.
        func rest() -> [[String:String]] { staged().filter { !$0.contains(".weg-") || tree(ablage+"/"+$0).count > 1 }.map { tree(ablage+"/"+$0) } }
        let left = rest()
        try StackRun.recover(db,archive:archive)
        if part[0] == "retire_intent" {
            expect(tree(app) == whole && staged().isEmpty)
            return
        }
        // Something is gone already. The rest is all that is left of it, so it stays until a person decides.
        for _ in 0..<2 {
            try expect(try StackRun.unresolved(db,archive:archive).map(\.reason) == ["kept_missing"])
            expect(rest() == left && left.count == 2,"\(staged())")
            try StackRun.recover(db,archive:archive)
        }
        expect(rename(pile+"/weg",lost) == 0)
        try StackRun.recover(db,archive:archive)
        try expect(staged().isEmpty && db.scalar("SELECT state FROM clone_plans") == "completed")
    }
    static func gitLost() throws {
        // An empty folder of the way out may remain from the crash. Everything else has to stay as it is.
        func rest() -> [[String:String]] { staged().filter { !$0.contains(".weg-") || tree(ablage+"/"+$0).count > 1 }.map { tree(ablage+"/"+$0) } }
        let left = rest()
        try put(repo+"/zweite.bin","neu")
        try StackRun.recover(db,archive:archive)
        try expect(try StackRun.unresolved(db,archive:archive).map(\.reason) == ["kept_missing"])
        expect(rest() == left && !left.isEmpty)
        expect(access(repo+"/.git/index.lock",F_OK) != 0)
        try git("fsck","--full")
    }

    /// A program holds the folder open and swaps the file in the very moment between the look and the removal.
    static func swap() throws {
        let app = try builds(1)[0], entries = try StackSeal.read(app).entries, i = entries.firstIndex { !$0.folder }!
        var way = [String](), at = Int(entries[i].parent)
        while at > 0 { way.insert(entries[at].name,at:0); at = Int(entries[at].parent) }
        let inner = way.isEmpty ? "":"/"+way.joined(separator:"/"), name = entries[i].name
        var place = "", count = 0
        let report = try run(package([unit(app)])) { s,_,staged in
            guard s == "at_remove" else { return }
            count += 1; place = staged
            let dir = open(staged+inner,O_RDONLY|O_DIRECTORY)
            let fd = openat(dir,"neu",O_WRONLY|O_CREAT|O_EXCL,0o644)
            expect(dir >= 0 && fd >= 0 && write(fd,"fremd",5) == 5 && close(fd) == 0 && renameat(dir,"neu",dir,name) == 0); close(dir)
        }
        expect(count == 1 && report.removedCount == 0 && report.unresolved.map(\.reason) == ["late_change"],"\(report)")
        expect(FileManager.default.contents(atPath:place+inner+"/"+name) == Data("fremd".utf8),"\(staged())")
        expect(staged() == [(place as NSString).lastPathComponent,(place as NSString).lastPathComponent+".list"],"\(staged())")
    }

    /// The approval ends in the middle of a run.
    static func deadline() throws {
        let apps = try builds(2), before = apps.map(tree), end = epoch()+3600
        var now = epoch()
        service = StorageService(archive:archive,clock:{ now })
        func both() throws -> StackPackage { try package(apps.filter { access($0,F_OK) == 0 }.map { try unit($0) }) }
        for stage in ["dialog","swap_intent","verified"] {
            now = epoch()
            let r = try run(both(),deadline:end,confirm:{ _ in if stage == "dialog" { now = end }; return true }) { s,_,_ in
                expect(stage == "verified" || s != "moved")
                if s == stage { now = end }
            }
            expect(!r.cancelled); untouched(r,apps,before,"expired")
        }
        now = end-1
        let r = try run(both(),deadline:end) { s,_,_ in if s == "removed" { now = end } }
        expect(r.removedCount == 1 && r.skippedCount == ["expired":1] && r.unresolved.isEmpty && !r.cancelled && staged().isEmpty,"\(r)")
        expect(apps.filter { access($0,F_OK) == 0 }.count == 1)
    }

    /// The dialog promised that two versions stay. One of them leaves during the run, and it is nobody's witness.
    static func keptLeaves() throws {
        let apps = try builds(34), second = try bundle(pile+"/orbit-zwei/Orbit.app"), away = pile+"/weg"
        func promised() throws -> StackPackage {
            let p = try package(apps.filter { access($0,F_OK) == 0 }.map { try unit($0) })
            return StackPackage(stack:p.stack,units:p.units,gain:p.gain,possible:p.possible,held:[:],kept:[kept,second],unique:[],uniqueCount:0,
                                keep:2,at:p.at,revision:p.revision)
        }
        let before = apps.map(tree)
        for stage in ["dialog","intent","swapped"] {
            var gone = false
            func leave() { if !gone { gone = true; expect(rename(second,away) == 0) } }
            untouched(try run(promised(),confirm:{ _ in if stage == "dialog" { leave() }; return true }) { s,_,_ in if s == stage { leave() } },apps,before,"kept_missing")
            expect(rename(away,second) == 0)
        }
        // Only hollowed out: the folder is still there.
        untouched(try run(promised()) { s,_,_ in if s == "swapped" { unlink(second+"/Contents/MacOS/Orbit") } },apps,before,"kept_missing")
        try put(second+"/Contents/MacOS/Orbit","binary")
        // Between two batches. The first one was complete, the rest stays.
        var removed = 0
        let report = try run(promised()) { s,_,_ in
            expect(s != "moved" || removed < 32,"moved after a promised version had left")
            if s == "removed" { removed += 1; if removed == 32 { expect(rename(second,away) == 0) } }
        }
        expect(report.removedCount == 32 && report.skippedCount == ["kept_missing":2] && report.unresolved.isEmpty,"\(report)")
        expect(apps.filter { access($0,F_OK) == 0 }.count == 2 && staged().isEmpty)
    }

    /// macOS answers EPERM for the data of another app. The runner denies one folder the same way.
    static func denied(_ right: String) throws {
        let app = try builds(1)[0], unit: StackUnit
        if right == "write" { unit = try Self.unit(locked+"/export-1",.temporary) }
        else {
            // Sealed before the right was withdrawn, so the run meets a folder it can no longer read.
            expect(seal(locked+"/export-1") == "needs_access",seal(locked+"/export-1"))
            unit = StackUnit(path:locked+"/export-1",proof:.temporary,witness:nil,product:nil,bytes:4096,files:1,born:1,changed:1,seal:"x",witnessSeal:nil)
        }
        let free = try Self.unit(app), stack = try package([free])
        let both = StackPackage(stack:stack.stack,units:[unit,free],gain:stack.gain,possible:0,held:[:],kept:[kept],unique:[],uniqueCount:0,
                                keep:1,at:stack.at,revision:stack.revision)
        let report = try run(both)
        // The other unit still goes. Nothing is copied, asked for or left half done.
        expect(report.removedCount == 1 && report.skippedCount == ["needs_access":1] && report.unresolved.isEmpty,"\(report)")
        expect(staged().isEmpty,"\(staged())")
    }
    static let locked = scanRoot+"/Library/Containers/com.example.editor/Data/tmp"

    // MARK: Checkpoints of Codex

    static let repo = pile
    @discardableResult
    static func git(_ arguments: String...,index: String? = nil,stdin: String? = nil) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/git")
        p.arguments = ["-c","user.email=test@example.invalid","-c","user.name=Test","-C",repo]+arguments
        if let index { p.environment = ProcessInfo.processInfo.environment.merging(["GIT_INDEX_FILE":index]) { $1 } }
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        let feed = Pipe()
        if stdin != nil { p.standardInput = feed }
        try p.run()
        if let stdin { feed.fileHandleForWriting.write(Data(stdin.utf8)); try feed.fileHandleForWriting.close() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        expect(p.terminationStatus == 0,"git \(arguments)")
        return String(decoding:data,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
    }
    /// A tree of the whole folder under a private name, as the client writes it.
    static func snapshot(_ key: String) throws {
        let index = repo+"/.git/test-index"
        try git("add","-A",index:index)
        let tree = try git("write-tree",index:index)
        unlink(index)
        try git("update-ref",StackIndex.checkpointRefs+"/a/b/"+key,tree)
    }
    static func state() throws -> [String] {
        [try git("for-each-ref"),try git("fsck","--full","--no-progress"),try git("cat-file","--batch-all-objects","--batch-check")]
    }
    /// Commits, a stash, a lost commit, staged work and two checkpoints. One of them is packed on its own.
    static func repository() throws -> (lost: String,staged: String) {
        try put(repo+"/quelle.txt","eins"); try git("init","-q"); try git("add","-A"); try git("commit","-qm","eins")
        try put(repo+"/quelle.txt","verloren"); try git("commit","-qam","verloren")
        // This version is in the lost commit and later in a checkpoint. The commit has to keep it.
        try put(repo+"/geteilt.txt","in beiden"); try git("add","geteilt.txt"); try git("commit","-q","--amend","-m","verloren")
        let lost = try git("rev-parse","HEAD")
        try git("reset","-q","--hard","HEAD~1"); try git("reflog","expire","--expire=now","--all"); unlink(repo+"/.git/ORIG_HEAD")
        try put(repo+"/quelle.txt","gestasht"); try git("stash","-q")
        try put(repo+"/neu.txt","nur im Index"); try git("add","neu.txt")
        let staged = try git("rev-parse",":neu.txt")
        try put(repo+"/build/ausgabe.bin",String(repeating:"abc",count:200_000)); try put(repo+"/notiz.txt","nur im Zwischenstand"); try put(repo+"/entwurf.txt","Fassung 1")
        try put(repo+"/geteilt.txt","in beiden"); try snapshot("t1"); unlink(repo+"/geteilt.txt")
        unlink(repo+"/notiz.txt"); try put(repo+"/entwurf.txt","Fassung 2"); try put(repo+"/zweite.bin",String(repeating:"xyz",count:100_000))
        try snapshot("t2")
        return (lost,staged)
    }
    static func checkpoints() throws {
        let (lost,staged) = try repository()
        // Another worktree of the same repository holds a staged file and a commit on no branch.
        let other = root+"/Documents/ChatGPT/zweig", inner = "nur im zweiten Ordner"
        try git("worktree","add","-q","--detach",other)
        try put(other+"/drueben.txt",inner); try shell("/usr/bin/git","-C",other,"add","drueben.txt")
        let across = try git("hash-object",other+"/drueben.txt")
        try put(repo+"/drueben.txt",inner); try snapshot("t0"); unlink(repo+"/drueben.txt")
        let before = try state(), files = tree(repo).filter { !$0.key.hasPrefix("/.git") }
        let found = try StackCheckpoint.read(repo)
        expect(found.refs.count == 3 && found.mixed == 0)
        let taken = Set(found.parts.map { $0.path.replacingOccurrences(of:"/",with:"") })
        expect(!taken.contains(across),"index of another worktree ignored")
        try expect(!taken.contains(try git("rev-parse",lost+":geteilt.txt")),"lost commit ignored")
        // Every version that exists nowhere else has a name. Files that are still there are not listed.
        expect(found.unique.map(\.path) == ["entwurf.txt","notiz.txt"],"\(found.unique)")
        try expect(try state() == before,"reading changed the repository")
        // No date of access changes on the files of the person. git maps its own objects into memory, and that renews theirs.
        let watched = [repo+"/quelle.txt",repo+"/build/ausgabe.bin",repo+"/entwurf.txt",other+"/drueben.txt"]
        for path in watched {
            var times = [timespec(tv_sec:1_700_000_000,tv_nsec:0),timespec(tv_sec:0,tv_nsec:Int(UTIME_OMIT))]
            expect(utimensat(AT_FDCWD,path,&times,0) == 0)
        }
        _ = try StackCheckpoint.read(repo)
        let touched = watched.filter { look($0).st_atimespec.tv_sec != 1_700_000_000 }
        expect(touched.isEmpty,"\(touched)")
        func run(_ f: StackCheckpoint,confirm: (StackCheckpoint) -> Bool = { _ in true },_ step: @escaping StackRun.Checkpoint = { _,_,_ in }) throws -> StackRun.Report? {
            try StackCheckpoint.perform(db,service:service,finding:f,confirm:confirm,checkpoint:step)
        }
        try expect(try run(found,confirm:{ _ in false }) == nil && state() == before)
        let stack = Stack(id:"st_git",sign:.checkpoint,title:"orbit",place:repo,members:[],count:3,bytes:1,restingBytes:0,restingCount:0,days:[])
        func check() throws -> StackCheckpoint.Check { try StackCheckpoint.check(stack,db:db,service:service) }
        let card = try check()
        expect(card.hold == nil && card.finding?.id == found.id && card.bytes == found.bytes && card.uniqueCount == 2 &&
               card.unique.map(\.path) == ["notiz.txt","entwurf.txt"],"\(card)")
        // A task, a new checkpoint during the dialog, and a program that needs an object again.
        try session(repo,"g1")
        try expect(try check().hold?.code == "session_active" && check().finding == nil)
        try expect(try run(found)!.skippedCount == ["session_active":1] && state() == before)
        try db.run("DELETE FROM sessions")
        for stage in ["unnamed","moved"] {
            try expect(try run(found) { s,_,_ in if s == stage { try session(repo,"g-"+stage) } }!.skippedCount == ["session_active":1])
            try db.run("DELETE FROM sessions")
            try expect(try state() == before,stage)
        }
        // A stop counts until the very last look. After that nothing on the screen may promise a way back.
        var halt = false, phases = [StackRun.Step.Phase]()
        let halted = try StackCheckpoint.perform(db,service:service,finding:found,confirm:{ _ in true },cancelled:{ halt },progress:{ phases.append($0.phase) },
                                                 checkpoint:{ s,_,_ in if s == "verified" { halt = true } })!
        expect(halted.skippedCount == ["cancelled":1] && halted.returned == true && phases == [.moving],"\(halted), \(phases)")
        try expect(try state() == before && Self.staged().isEmpty)
        let used = try run(found) { s,_,staged in if s == "moved" { utimes(staged+"/0",nil) } }!
        expect(used.skippedCount == ["still_needed":1],"\(used)")
        try expect(try state() == before)
        var next = try StackCheckpoint.read(repo)
        // Somebody commits a file whose object only the checkpoint had, right after the look.
        let report = try run(next) { s,_,_ in if s == "swap_intent" { try git("add","entwurf.txt"); try git("commit","-qm","schnell","--","entwurf.txt") } }!
        expect(report.removedCount == 0 && report.unresolved.isEmpty,"\(report)")
        try git("fsck","--full"); try expect(try git("show","HEAD:entwurf.txt") == "Fassung 2")
        // The refused run leaves the objects, a new look no longer counts the committed one.
        next = try StackCheckpoint.read(repo)
        // While objects are missing, git itself refuses to add or commit, here and in the other worktree.
        let calm = try state(), locks = [repo+"/.git/index.lock",repo+"/.git/worktrees/zweig/index.lock"]
        func refused(_ folder: String,_ arguments: String...) throws -> Bool {
            let p = Process(), err = Pipe()
            p.executableURL = URL(fileURLWithPath:"/usr/bin/git"); p.arguments = ["-C",folder,"-c","user.email=t@example.invalid","-c","user.name=T"]+arguments
            p.standardOutput = FileHandle.nullDevice; p.standardError = err
            try p.run()
            let text = String(decoding:err.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
            p.waitUntilExit()
            return p.terminationStatus != 0 && text.contains("index.lock")
        }
        try put(repo+"/spaet.txt","spät")
        // Somebody removes the lock by hand, as git suggests. Then nothing is safe and everything goes back.
        var stopped = try run(next) { s,_,_ in if s == "moved" { unlink(locks[1]) } }!
        expect(stopped.skippedCount == ["changed":1],"\(stopped)"); try expect(try state() == calm)
        // On the way back the name of an object is taken. An equal object is fine, a broken file is not.
        let loose = repo+"/.git/objects/"+next.parts[0].path
        stopped = try run(next) { s,_,staged in if s == "moved" { try shell("/bin/cp",staged+"/0",loose); unlink(locks[1]) } }!
        expect(stopped.skippedCount == ["changed":1] && Self.staged().isEmpty,"\(stopped)"); try expect(try state() == calm)
        next = try StackCheckpoint.read(repo)
        for broken in ["","x\u{1}kein Objekt"] {
            var ours: Data?
            stopped = try run(next) { s,_,staged in
                if s == "moved" { ours = FileManager.default.contents(atPath:staged+"/0"); try put(loose,broken); unlink(locks[1]) }
            }!
            expect(stopped.unresolved.map(\.reason) == ["original_exists"],"\(stopped)")
            expect(FileManager.default.contents(atPath:loose) == Data(broken.utf8) && ours != nil && FileManager.default.contents(atPath:stopped.unresolved[0].kept!+"/0") == ours)
            unlink(loose); try StackRun.recover(db,archive:archive)
            expect(Self.staged().isEmpty); try expect(try state() == calm)
        }
        next = try StackCheckpoint.read(repo)
        // A file that made a version look present is edited in the meantime. Its old content would be lost unnamed.
        let kept = try Data(contentsOf:URL(fileURLWithPath:repo+"/zweite.bin"))
        stopped = try run(next) { s,_,_ in if s == "moved" { try put(repo+"/zweite.bin","neu") } }!
        expect(stopped.skippedCount == ["changed":1],"\(stopped)"); try expect(try state() == calm)
        try kept.write(to:URL(fileURLWithPath:repo+"/zweite.bin"))
        // A program has the store open. For good: everything goes back, and the report says who it was. For a moment: next to nothing happens.
        var reader: Process?
        stopped = try run(next) { s,_,staged in if s == "moved" { reader = try holder("f=open(path,'rb')",staged+"/0") } }!
        expect(stopped.skippedCount == ["process_open":1] && stopped.programs?.isEmpty == false && Self.staged().isEmpty,"\(stopped)"); try expect(try state() == calm)
        reader?.terminate(); reader?.waitUntilExit()
        next = try StackCheckpoint.read(repo)
        // The lock of somebody else is never ours to remove.
        try put(locks[0],"fremd")
        stopped = try run(next)!
        expect(stopped.skippedCount == ["git_busy":1] && FileManager.default.contents(atPath:locks[0]) == Data("fremd".utf8),"\(stopped)")
        unlink(locks[0])
        // It appears just before ours, in the second worktree. Ours in the first one goes, the other one stays.
        stopped = try run(next) { s,_,_ in if s == "swap_intent" { try put(locks[1],"fremd") } }!
        expect(stopped.skippedCount == ["git_busy":1] && access(locks[0],F_OK) != 0 &&
               FileManager.default.contents(atPath:locks[1]) == Data("fremd".utf8),"\(stopped)")
        try expect(try state() == calm)
        try put(locks[1],"")
        stopped = try run(next)!
        expect(stopped.skippedCount == ["git_busy":1] && access(locks[1],F_OK) == 0 && access(locks[0],F_OK) != 0,"\(stopped)")
        unlink(locks[1])
        // A task in the other worktree uses the same store.
        try session(other,"g5")
        try expect(try run(next)!.skippedCount == ["session_active":1]); try db.run("DELETE FROM sessions")
        next = try StackCheckpoint.read(repo)
        var tried = 0
        let done = try run(next) { s,_,_ in
            guard ["locked","unnamed","moved","verified","removing"].contains(s) else { return }
            tried += 1
            try expect(try refused(repo,"add","spaet.txt") && refused(repo,"commit","-qam","x") && refused(other,"add","-A"),s)
        }!
        expect(tried == 5 && locks.allSatisfy { access($0,F_OK) != 0 },"\(tried)")
        try git("add","spaet.txt"); try git("commit","-qm","spät","--","spaet.txt")
        try expect(try git("show","HEAD:spaet.txt") == "spät")
        expect(done.removedCount == 1 && done.unresolved.isEmpty && done.bytes > 0,"\(done)")
        try expect(try git("for-each-ref",StackIndex.checkpointRefs).isEmpty)
        try git("fsck","--full")
        // Everything else is still there: history, stash, staged file, lost commit, folder.
        try expect(try git("show",lost+":quelle.txt") == "verloren" && git("show","stash@{0}:quelle.txt") == "gestasht" && git("cat-file","-p",staged) == "nur im Index" && git("cat-file","-p",across) == inner)
        expect(tree(repo).filter { !$0.key.hasPrefix("/.git") && $0.key != "/spaet.txt" } == files)
        expect(Self.staged().isEmpty,"\(Self.staged())")

        // Packed: a pack goes only if it holds nothing else.
        try put(repo+"/dritte.bin",String(repeating:"pqr",count:150_000)); try snapshot("t3")
        let only = try StackCheckpoint.read(repo), names = only.parts.map { $0.path.replacingOccurrences(of:"/",with:"") }
        try put(root+"/liste",names.joined(separator:"\n")+"\n")
        try shell("/bin/sh","-c","cd '\(repo)' && git pack-objects -q .git/objects/pack/pack < '\(root)/liste' >/dev/null && git prune-packed -q")
        let packed = try StackCheckpoint.read(repo)
        expect(packed.parts.contains { $0.path.hasSuffix(".pack") } && packed.parts.allSatisfy { $0.path.hasPrefix("pack/") } && packed.mixed == 0,"\(packed.parts)")
        try expect(try run(packed)!.removedCount == 1); try git("fsck","--full")
        try put(repo+"/vierte.bin",String(repeating:"stu",count:150_000)); try snapshot("t4"); try git("repack","-qad")
        let shared = try StackCheckpoint.read(repo)
        expect(shared.parts.isEmpty && shared.mixed > 0,"\(shared.parts) \(shared.mixed)")
        try expect(try check().hold?.code == "mixed_pack")
        // Borrowed objects are not ours to judge.
        try put(repo+"/.git/objects/info/alternates","/private/tmp/x\n")
        do { _ = try StackCheckpoint.read(repo); expect(false) } catch let e as AgentError { expect(e.code == "unsupported",e.code) }
        try expect(try check().hold?.code == "unsupported")
    }
    /// A project without any commit. The client replaces its only ref with every step, so older steps have no name.
    /// With `lone` a person has added a file and taken it out of the index again. No tree names that blob.
    @discardableResult
    static func bare(lone: Bool = false) throws -> String {
        try put(repo+"/quelle.txt","eins"); try git("init","-q")
        for step in 1...3 {
            try put(repo+"/export/film.bin",String(repeating:"Fassung \(step) ",count:50_000*step)); try put(repo+"/plan.txt","Plan \(step)")
            try snapshot("t")
        }
        guard lone else { return "" }
        try put(repo+"/vergessen.txt","nur kurz vorgemerkt"); try git("add","vergessen.txt")
        let alone = try git("rev-parse",":vergessen.txt")
        try git("rm","-q","--cached","vergessen.txt"); unlink(repo+"/vergessen.txt")
        return alone
    }
    /// Puts every object into one pack, also those that nothing names.
    static func packAll() throws {
        try put(root+"/liste",git("cat-file","--batch-all-objects","--batch-check=%(objectname)")+"\n")
        try shell("/bin/sh","-c","cd '\(repo)' && git pack-objects -q .git/objects/pack/pack < '\(root)/liste' >/dev/null && git prune-packed -q")
    }
    static func historyCrash(_ marker: String) throws {
        try bare(); try packAll()
        try put(archive.folder.path+"/vorher",state().joined(separator:"\n--\n"))
        let r = try StackCheckpoint.perform(db,service:service,finding:StackCheckpoint.read(repo),confirm:{ _ in true }) { s,_,_ in if s == marker { kill(getpid(),SIGKILL) } }
        expect(false,"checkpoint not reached \(String(describing:r))")
    }
    static func withoutHistory() throws {
        let alone = try bare(lone:true), old = try StackCheckpoint.read(repo)
        func ids(_ f: StackCheckpoint) -> Set<String> { Set(f.parts.map { $0.path.replacingOccurrences(of:"/",with:"") }) }
        let store = Set(try git("cat-file","--batch-all-objects","--batch-check=%(objectname)").split(separator:"\n").map(String.init))
        expect(old.history && ids(old) == store.subtracting([alone]) && old.mixed == 0,"\(old)")
        // Every version that is gone afterwards has a line. The path comes from a tree that nothing names any more.
        func names(_ f: StackCheckpoint) -> [String] { f.unique.map { $0.path+" "+String($0.bytes) } }
        let expected = ["export/film.bin 1000000","export/film.bin 500000","plan.txt 6","plan.txt 6"]
        expect(names(old).sorted() == expected,"\(names(old))")
        // The list is complete: unpack everything that would go and compare it with the folder.
        let present = Set(["quelle.txt","plan.txt","export/film.bin"].map { try! git("hash-object",repo+"/"+$0) })
        let blobs = Set(try git("cat-file","--batch-all-objects","--batch-check=%(objecttype) %(objectname)").split(separator:"\n").filter { $0.hasPrefix("blob") }.map { String($0.dropFirst(5)) })
        expect(Set(old.unique.map(\.object)) == blobs.subtracting(present).subtracting([alone]))

        // One sign of history, and the old rule holds: what nothing names may be the last net of a person.
        let film = try git("hash-object","--stdin-paths",stdin:repo+"/export/film.bin\n"), tree = try git("rev-parse",StackIndex.checkpointRefs+"/a/b/t")
        let lone = Set(old.unique.map(\.object))
        func history(_ what: String,_ make: () throws -> Void,undo: () throws -> Void,_ line: Int = #line) throws {
            try make()
            let f = try StackCheckpoint.read(repo)
            expect(!f.history && ids(f).isDisjoint(with:lone) && f.unique.allSatisfy { !$0.path.isEmpty },what,line)
            try undo()
            try expect(try StackCheckpoint.read(repo).id == old.id,what+" undone",line)
        }
        func loose(_ id: String) -> String { repo+"/.git/objects/"+id.prefix(2)+"/"+id.dropFirst(2) }
        var id = ""
        try history("lost commit",{ id = try git("commit-tree","-m","verloren",tree) },undo:{ unlink(loose(id)) })
        try history("lost tag",{ id = try git("mktag",stdin:"object \(film)\ntype blob\ntag v1\ntagger T <t@example.invalid> 1700000000 +0000\n\nx\n") },undo:{ unlink(loose(id)) })
        try history("light tag",{ try git("tag","v2",film) },undo:{ try git("tag","-d","v2") })
        try history("other ref",{ try git("update-ref","refs/fremd/x",tree) },undo:{ try git("update-ref","-d","refs/fremd/x") })
        try history("reflog",{ try put(repo+"/.git/logs/HEAD","\(film) \(film) T <t> 1700000000 +0000\tx\n") },undo:{ unlink(repo+"/.git/logs/HEAD") })
        try history("old head",{ try put(repo+"/.git/ORIG_HEAD",tree+"\n") },undo:{ unlink(repo+"/.git/ORIG_HEAD") })

        // Loose, everything else goes and the blob of the person stays readable.
        let done = try StackCheckpoint.perform(db,service:service,finding:old,confirm:{ _ in true })!
        try expect(done.removedCount == 1 && git("cat-file","--batch-all-objects","--batch-check=%(objectname)") == alone,"\(done)")
        try expect(try git("cat-file","-p",alone) == "nur kurz vorgemerkt")
        // In one pack, as the client leaves it, that blob keeps all of it. So does a staged file.
        func fresh(lone: Bool) throws { try FileManager.default.removeItem(atPath:repo+"/.git"); try bare(lone:lone) }
        func blocked(_ line: Int = #line) throws {
            let f = try StackCheckpoint.read(repo)
            expect(f.history && f.parts.isEmpty && f.mixed > 0,"\(f.parts)",line)
        }
        try fresh(lone:true); try packAll(); try blocked()
        try fresh(lone:false); try put(repo+"/gemerkt.txt","vorgemerkt"); try git("add","gemerkt.txt"); try packAll(); try blocked()
        try git("rm","-q","--cached","gemerkt.txt"); try blocked()
        unlink(repo+"/gemerkt.txt")
        try fresh(lone:false); try packAll()
        var found = try StackCheckpoint.read(repo)
        let whole = try git("cat-file","--batch-all-objects","--batch-check=%(objectname)").split(separator:"\n").map(String.init)
        expect(found.history && found.parts.count >= 2 && found.parts.allSatisfy { $0.path.hasPrefix("pack/") } && names(found).sorted() == expected,"\(names(found)) \(found.parts)")

        // Two traps before the last look: a first commit and a commit without the index, made by a plumbing command.
        let files = tree_(), before = try state()
        func run(_ step: @escaping StackRun.Checkpoint = { _,_,_ in },_ confirm: (StackCheckpoint) -> Bool = { _ in true }) throws -> StackRun.Report {
            try StackCheckpoint.perform(db,service:service,finding:found,confirm:confirm,checkpoint:step)!
        }
        var report = try run({ s,_,_ in if s == "moved" { id = try git("commit-tree","-m","dazwischen",git("mktree",stdin:"")) } })
        expect(report.removedCount == 0 && report.skippedCount == ["still_needed":1] && report.unresolved.isEmpty,"\(report)")
        unlink(loose(id)); unlink(loose("4b825dc642cb6eb9a060e54bf8d69288fbee4904"))
        try expect(try state() == before)
        report = try run({ _,_,_ in },{ f in
            expect(f.id == found.id && StackDialog(f).text.contains("Das Projekt hat noch keinen Commit") && StackDialog(f).tick != nil)
            try! git("add","plan.txt"); try! git("commit","-qm","erster"); return true
        })
        expect(report.removedCount == 0 && report.skippedCount == ["changed":1] && report.unresolved.isEmpty,"\(report)")
        try git("fsck","--full"); try expect(try git("show","HEAD:plan.txt") == "Plan 3")
        for o in whole { try git("cat-file","-e",o) }

        // Back to a project without a commit, and the real thing.
        try fresh(lone:false); try packAll()
        found = try StackCheckpoint.read(repo)
        report = try run()
        expect(report.removedCount == 1 && report.unresolved.isEmpty && report.bytes > 0,"\(report)")
        try expect(try git("cat-file","--batch-all-objects","--batch-check").isEmpty && git("for-each-ref").isEmpty)
        try git("fsck","--full"); expect(tree_() == files && staged().isEmpty)
        try git("add","plan.txt"); try git("commit","-qm","danach"); try git("fsck","--full")
        // Somebody swaps a file of the stage between the look and the removal.
        try fresh(lone:false); found = try StackCheckpoint.read(repo)
        report = try run({ s,_,staged in
            if s == "at_remove" { try put(staged+"/neu","fremd"); expect(rename(staged+"/neu",staged+"/0") == 0) }
        })
        expect(report.removedCount == 0 && report.unresolved.map(\.reason) == ["late_change"],"\(report)")
        expect(FileManager.default.contents(atPath:report.unresolved[0].kept!+"/0") == Data("fremd".utf8))
    }
    static func tree_() -> [String:String] { tree(repo).filter { !$0.key.hasPrefix("/.git") } }

    static func gitCrash(_ marker: String) throws {
        _ = try repository()
        try git("worktree","add","-q","--detach",root+"/Documents/ChatGPT/zweig")
        try put(archive.folder.path+"/vorher",state().joined(separator:"\n--\n"))
        let r = try StackCheckpoint.perform(db,service:service,finding:StackCheckpoint.read(repo),confirm:{ _ in true }) { s,_,_ in if s == marker { kill(getpid(),SIGKILL) } }
        expect(false,"checkpoint not reached \(String(describing:r))")
    }
    static func gitRecovered(_ marker: String) throws {
        try StackRun.recover(db,archive:archive); try StackRun.recover(db,archive:archive)
        try git("fsck","--full")
        expect([repo+"/.git/index.lock",repo+"/.git/worktrees/zweig/index.lock"].allSatisfy { access($0,F_OK) != 0 },"lock left")
        let gone = marker == "removing", before = try String(contentsOfFile:archive.folder.path+"/vorher",encoding:.utf8)
        expect(staged().isEmpty,"\(staged())")
        if gone { try expect(try git("for-each-ref",StackIndex.checkpointRefs).isEmpty) }
        else { try expect(try state().joined(separator:"\n--\n") == before,marker) }
        try expect(try db.scalar("SELECT state FROM clone_plans") == (gone ? "completed":"failed"))
    }

    // MARK: Own volume

    static func block(_ path: String,_ mb: Int) throws -> String {
        try FileManager.default.createDirectory(atPath:(path as NSString).deletingLastPathComponent,withIntermediateDirectories:true)
        var data = Data(count:mb*Int(mib))
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!,$0.count) }
        try data.write(to:URL(fileURLWithPath:path))
        return path
    }
    /// The promise against the space that really came back, on a volume without other writers.
    static func gain() throws {
        func settled() -> Int64 {
            let fd = open(root,O_RDONLY); sp_flush(fd); close(fd)
            var last = service.capacityReading()!
            for _ in 0..<20 { usleep(300_000); let now = service.capacityReading()!; if now == last { break }; last = now }
            return last
        }
        func removes(_ units: [String],_ name: String,_ line: Int = #line) throws -> (gain: SetGain,report: StackRun.Report,freed: Int64) {
            let found = try package(units.map { try unit($0,.temporary) }), before = settled()
            let report = try run(found)
            expect(report.removedCount == units.count,"\(report)",line)
            let result = (SetGain(gain:found.gain,possible:found.possible),report,settled()-before)
            print(name,"versprochen",found.gain/mib,"MiB, möglich",found.possible/mib,"MiB, im Lauf belegt",report.bytes/mib,"MiB, frei",result.2/mib,"MiB")
            return result
        }
        let near = 2*mib
        // Alone.
        _ = try block(pile+"/a/x",40)
        var r = try removes([pile+"/a"],"einzeln")
        expect(r.gain == SetGain(gain:40*mib,possible:0) && r.report.bytes == 40*mib && abs(r.freed-40*mib) < near)
        // Two clones, both leave.
        let b = try block(pile+"/b/x",40)
        mkdir(pile+"/c",0o755); expect(clonefile(b,pile+"/c/x",0) == 0)
        r = try removes([pile+"/b",pile+"/c"],"beide Klone")
        expect(r.gain == SetGain(gain:0,possible:40*mib) && r.report.bytes == 40*mib && abs(r.freed-40*mib) < near)
        // An untouched clone stays outside. Its count shows it.
        let d = try block(pile+"/d/x",40), stays = pile+"/bleibt"
        mkdir(stays,0o755); expect(clonefile(d,stays+"/x",0) == 0)
        r = try removes([pile+"/d"],"Klon draußen")
        expect(r.gain == SetGain() && r.report.bytes == 0 && abs(r.freed) < near)
        // A changed clone stays outside. APFS counts it nowhere, so the amount is only possible.
        let e = try block(pile+"/e/x",40)
        mkdir(pile+"/f",0o755); expect(clonefile(e,pile+"/f/x",0) == 0 && clonefile(e,stays+"/y",0) == 0)
        let h = FileHandle(forUpdatingAtPath:stays+"/y")!; try h.write(contentsOf:Data([1])); try h.close()
        r = try removes([pile+"/e",pile+"/f"],"geänderter Klon draußen")
        expect(r.gain.gain < mib && r.gain.possible > 39*mib && r.report.bytes < mib && abs(r.freed) < near)
        // Two names of one file count once.
        let g = try block(pile+"/g/x",20); expect(link(g,pile+"/g/y") == 0)
        r = try removes([pile+"/g"],"harter Link")
        expect(r.gain.gain == 20*mib && r.report.bytes == 20*mib && abs(r.freed-20*mib) < near)
    }

    static func foreignVolume() throws {
        let app = try builds(1)[0]
        untouched(try run(package([unit(app)]),confirm:{ _ in expect(false); return true }),[app],[tree(app)],"other_volume")
    }

    /// Archive and packages share one volume that has no space left.
    static func full(_ filler: String) throws {
        let app = try builds(1)[0], before = [tree(app)]
        for i in 0..<30_000 { creat(pile+"/viele/\(i)",0o644).closed(); if i == 0 { mkpath(pile+"/viele"); creat(pile+"/viele/0",0o644).closed() } }
        let many = pile+"/viele", units = try [unit(app),unit(many,.temporary)], found = try package(units)
        let state = before+[tree(many)]
        func fill() {
            let fd = open(filler,O_WRONLY|O_CREAT|O_APPEND,0o600)
            for size in [Int(mib),65536,4096] { let raw = Data(count:size); while raw.withUnsafeBytes({ write(fd,$0.baseAddress!,size) }) == size {} }
            fsync(fd); close(fd)
        }
        var report: StackRun.Report?, code = ""
        do { report = try run(found) { s,_,_ in if s == "intent" { fill() } } } catch { code = (error as? AgentError)?.code ?? "\(error)" }
        // Whatever failed first, list, journal or rename: complete or gone, never half.
        unlink(filler)
        try StackRun.recover(db,archive:archive)
        print("volle Platte:",code,report?.skippedCount ?? [:],"entfernt",report?.removedCount ?? 0)
        expect(staged().isEmpty,"\(staged())")
        for (path,old) in zip([app,many],state) { let now = tree(path); expect(now == old || now.isEmpty,path) }
        try db.guardClaims([pile])
    }

    static func cost(_ count: Int) throws {
        let folder = pile+"/many"
        for i in 0..<count { if i % 50 == 0 { mkdir(folder,0o755); mkpath(folder+"/d\(i/50)") }; creat(folder+"/d\(i/50)/file-\(i).txt",0o644).closed() }
        for _ in 0..<3 {
            var a = rusage(), b = rusage()
            getrusage(RUSAGE_SELF,&a)
            let began = Date()
            let s = try StackSeal.read(folder)
            getrusage(RUSAGE_SELF,&b)
            func ms(_ r: rusage) -> Double { Double(r.ru_utime.tv_sec+r.ru_stime.tv_sec)*1000+Double(r.ru_utime.tv_usec+r.ru_stime.tv_usec)/1000 }
            print(String(format:"%d Dateien, %.0f ms vergangen, %.0f ms Rechenzeit",s.files,Date().timeIntervalSince(began)*1000,ms(b)-ms(a)))
        }
    }
    /// Every step is a new tree of `count` files with 200 KB each. A tenth of them changes per step.
    static func gitCost(_ count: Int) throws {
        try put(repo+"/quelle.txt","eins"); try git("init","-q"); try git("add","-A"); try git("commit","-qm","eins")
        for step in 0..<5 {
            for i in 0..<count where step == 0 || i % 10 == step {
                var data = Data(count:200_000); data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!,$0.count) }
                try put(repo+"/bilder/\(i % 50)/leer",""); try data.write(to:URL(fileURLWithPath:repo+"/bilder/\(i % 50)/\(i).bin"))
            }
            try snapshot("t\(step)")
        }
        func timed<T>(_ name: String,_ work: () throws -> T) rethrows -> T {
            let began = Date(); let r = try work()
            print(String(format:"%@ %.1f s",name,Date().timeIntervalSince(began))); return r
        }
        let found = try timed("Prüfen") { try StackCheckpoint.read(repo) }
        print(found.parts.count,"Teile,",found.bytes/mib,"MiB,",found.unique.count,"Fassungen nur dort")
        var locked: Date?
        let report = try timed("Lauf") { try StackCheckpoint.perform(db,service:service,finding:found,confirm:{ _ in true }) { s,_,_ in
            if s == "locked" { locked = Date() }
            if s == "retire_intent" { print(String(format:"gesperrt bis zum Festschreiben %.1f s",Date().timeIntervalSince(locked!))) }
        } }!
        expect(report.removedCount == 1,"\(report)")
    }
    static func mkpath(_ p: String) { try? FileManager.default.createDirectory(atPath:p,withIntermediateDirectories:true) }
}
extension Int32 { func closed() { close(self) } }
