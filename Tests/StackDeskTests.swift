import Foundation

// Rules, timeline, dialog words and agent answers. No file is deleted, everything is artificial.
@main struct StackDeskTests {
    static var failed = 0
    static func check(_ ok: Bool,_ name: String) { if !ok { failed += 1; print("FEHLER",name) } }

    static let day = 86_400
    static let now = 1_797_188_400

    static func stack(_ id: String,_ n: Int,title: String = "Prüfläufe von Nordlicht",week: Int64? = nil,each: Int64 = gb) -> Stack {
        let members = (0..<n).reversed().map { i in
            Stack.Member(path:"/tmp/pendel/\(id)/lauf-\(i)",bytes:each,files:3,born:now-(n-i)*day/3,changed:now-(n-i)*day/3,folder:true)
        }
        let calendar = Calendar.current
        let days = Dictionary(grouping:members) { Int(calendar.startOfDay(for:Date(timeIntervalSince1970:Double($0.born))).timeIntervalSince1970) }
            .map { Stack.Day(day:$0.key,count:$0.value.count,bytes:$0.value.reduce(0) { $0+$1.bytes }) }.sorted { $0.day < $1.day }
        return Stack(id:id,sign:.pile,title:title,place:"/tmp/pendel/"+id,product:nil,members:Array(members.prefix(1000)),count:n,bytes:Int64(n)*each,
                     restingBytes:Int64(n-1)*each,restingCount:n-1,days:days,weekAgo:week,alarmAt:nil,alarmBytes:nil)
    }
    static func package(_ s: Stack,keep: Int,proof: StackProof = .superseded,held: [String:StackPackage.Held] = [:],at: Int = now,revision: Int = 1) -> StackPackage {
        let newest = s.members.prefix(keep).map(\.path)
        let units = s.members.dropFirst(keep).map { m in
            StackUnit(path:m.path,proof:proof,witness:proof == .temporary || proof == .chosen ? nil:newest[0],product:nil,bytes:m.bytes,files:m.files,
                      born:m.born,changed:m.changed,seal:"a",witnessSeal:proof == .temporary || proof == .chosen ? nil:"b")
        }
        return StackPackage(stack:s,units:units,gain:units.reduce(0) { $0+$1.bytes },possible:0,held:held,kept:newest,unique:[],uniqueCount:0,keep:keep,at:at,revision:revision)
    }

    static func fixtureIndex(_ archive: Archive,_ stacks: [Stack],at: Int,visible: Int64 = 0) throws -> StackIndex {
        let scan = Scan(from:at-1,at:at,day:0,visible:visible,newBytes:0,files:0,directories:0,deniedCount:0,vanished:0,denied:[],entries:[],groups:[])
        var stamp: String?
        try archive.save(scan) { stamp = $0 }
        precondition(stamp != nil)
        return StackIndex(rules:StackIndex.rules,at:at,scanAt:at,stacks:stacks,curves:[:],partial:false,generation:randomID("i_"),scanStamp:stamp)
    }

    static func files(_ sample: Stack) throws -> Stack {
        let place = scanRoot+"/Downloads/"+sample.id
        let members = try sample.members.enumerated().map { n,m -> Stack.Member in
            let path = place+"/file-\(n)"
            try FileManager.default.createDirectory(atPath:path,withIntermediateDirectories:true)
            try Data(repeating:UInt8(n),count:4096).write(to:URL(fileURLWithPath:path+"/sample"))
            var st = stat()
            precondition(lstat(path,&st) == 0)
            return .init(path:path,bytes:m.bytes,files:1,born:st.st_birthtimespec.tv_sec,changed:m.changed,folder:true)
        }
        return Stack(id:sample.id,sign:.pile,title:sample.title,place:place,members:members,count:members.count,
                     bytes:sample.bytes,restingBytes:sample.restingBytes,restingCount:sample.restingCount,days:sample.days,weekAgo:sample.weekAgo)
    }

    static func confirmed(_ stack: Stack,_ archive: Archive,held: [String:StackPackage.Held] = [:]) -> StackCheck {
        let policy = Protection.read(from:archive.folder)
        var start = timespec()
        precondition(clock_gettime(CLOCK_REALTIME,&start) == 0)
        var c = StackCheck(package(stack,keep:3,held:held,at:epoch(),revision:policy.policyRevision))
        c.checkedFromSec = start.tv_sec; c.checkedFromNsec = start.tv_nsec
        c.previewLocks = StackEvidence.LockSnapshot(policy.locks ?? []).preview(stack,c)
        return c
    }

    static func proofTests(_ archive: Archive,_ db: AgentStore) throws {
        let stack = try files(self.stack("backs",5)), at = epoch()
        let index = try fixtureIndex(archive,[stack],at:at)
        try archive.save(index)
        let row = confirmed(stack,archive)
        func save(_ c: StackCheck) throws {
            try archive.save(StackChecks(scanAt:at,items:[c],generation:index.generation))
        }
        try save(row)
        let policy = Protection.read(from:archive.folder)
        func valid(_ policy: Protection) -> Bool {
            StackEvidence(policy:policy,rules:StackRules(),skips:[:],now:epoch()).validated(row,for:stack) != nil
        }
        check(valid(policy),"Aktueller Beleg")
        let positive = StackAftermath.read(stack.place,archive:archive)
        check(positive?["bytes"] as? Int64 == row.gain,"Beleg vor einer Sperre")
        if let positive { check(try jsonBytes(positive).count <= 900,"Kurze Antwort am Aufgabenende") }
        var active = policy
        active.locks = (0..<100).map { SessionLock(path:scanRoot+"/other",code:"session_active",id:String($0)) }
        check(valid(active),"Andere Projekte behalten ihre Auswahl")
        let witness = row.units[0].witness!
        active.locks = [SessionLock(path:witness,code:"session_active",id:"one")]
        let a = StackEvidence.LockSnapshot(active.locks!).preview(stack,row)
        check(!valid(active),"Sperre auf der bleibenden Kopie")
        active.locks = [SessionLock(path:witness,code:"session_active",id:"two")]
        check(StackEvidence.LockSnapshot(active.locks!).preview(stack,row) == a,"Wechsel der Meldung ändert die Vorschau nicht")
        active.locks = []
        check(valid(active),"Neue leere Sperrliste")
        let git = Stack(id:"git-hold",sign:.checkpoint,title:"Git",place:stack.place,members:[],count:0,bytes:0,restingBytes:0,restingCount:0,days:[])
        let gitRow = try StackDesk.judge(git,archive:archive)[3]!
        let fresh = StackEvidence(policy:active,rules:StackRules(),skips:[:],now:epoch())
        check(fresh.current(gitRow,for:git),"Git-Prüfung ohne Sperre")
        active.locks = [SessionLock(path:stack.place,code:"cooldown",id:"after")]
        var heldGit = gitRow
        heldGit.previewLocks = StackEvidence.LockSnapshot(active.locks!).preview(git,gitRow)
        let waiting = StackEvidence(policy:active,rules:StackRules(),skips:[:],now:epoch())
        check(!waiting.current(gitRow,for:git) && waiting.current(heldGit,for:git),"Git-Sperre entwertet den alten Stand")
        check(!fresh.current(heldGit,for:git),"Git nach der Ruhezeit erneut prüfen")
        active.locks = []
        try save(confirmed(stack,archive))
        check(StackAftermath.read(stack.place,archive:archive)?["bytes"] as? Int64 == row.gain,"Erneut geprüft")
        active.policyRevision += 1
        check(!valid(active),"Neue Regeln")
        for (tick,expected) in [(99,true),(100,false),(101,false)] {
            check(StackEvidence.before(timespec(tv_sec:9,tv_nsec:tick),sec:9,nsec:100) == expected,"Zeitgrenze auf die Nanosekunde")
        }
        let seal = try StackSeal.read(witness,removable:false)
        var before = stat(), after = stat()
        check(lstat(witness,&before) == 0,"Beleg vorhanden")
        try Data([1,2,3]).write(to:URL(fileURLWithPath:witness+"/sample"))
        check(lstat(witness,&after) == 0 && before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec &&
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,"Äußerer Stempel unverändert")
        check(try StackSeal.read(witness,removable:false).seal != seal.seal,"Schlussprüfung erkennt geänderten Inhalt")
        try FileManager.default.moveItem(atPath:witness,toPath:witness+"-away")
        check(!valid(policy) && StackReport.brief(archive).readyCount == 0 && StackAftermath.read(stack.place,archive:archive) == nil,"Fehlende Kopie sperrt das ganze Paket")
    }

    static func generationTests(_ archive: Archive,_ db: AgentStore,_ list: [Stack]) throws {
        for delta in [0,1] {
            let at = epoch()-2
            let a = try fixtureIndex(archive,list,at:at)
            try archive.save(a)
            let positive = confirmed(list[0],archive)
            let saved = StackChecks(scanAt:at,items:[positive],generation:a.generation)
            try archive.save(saved)
            check(StackReport.brief(archive).readyCount == 1,"Paket vor Scanwechsel")
            let page = try StackReport.read(db,AgentRequest(limit:1),archive:archive).data["nextPage"] as? String
            let b = try fixtureIndex(archive,list,at:at+delta,visible:1)
            check(!StackEvidence.matches(a,latest:b.scanAt,stamp:b.scanStamp),"Ersetzte Messdatei")
            try archive.save(b)
            if delta == 0 {
                var old = Scan(from:at-1,at:at,day:0,visible:0,newBytes:0,files:0,directories:0,deniedCount:0,vanished:0,denied:[],entries:[],groups:[])
                old.arrivals = StackCollector.Result()
                check(StackIndex.build(old,archive:archive,previous:b,expectedStamp:a.scanStamp) == nil,"Verspäteter Aufbau übernimmt keine Ersatzdatei")
                let missing = StackChecks(scanAt:at,items:[positive])
                check(StackEvidence.accepted(missing,index:b,latest:at,stamp:b.scanStamp,now:epoch()).isEmpty,"Alte Prüfdatei")
                check(StackEvidence.accepted(saved,index:a,latest:at,stamp:a.scanStamp,now:at-1).isEmpty,"Prüfung aus der Zukunft")
                check(!StackEvidence.matches(b,latest:at,stamp:nil),"Unlesbare Messdatei")
            }
            let stale = StackReport.brief(archive)
            check(stale.state == "unchecked" && stale.gainBytes == 0 && stale.laterBytes == 0,"Alter Scan liefert ein Paket")
            let detail = try StackReport.read(db,AgentRequest(id:list[0].id),archive:archive)
            check((detail.data["items"] as? [JSONObject])?.isEmpty == true && detail.warnings.contains("checks_outdated"),"Alte Detailpfade")
            var called = false
            do {
                _ = try StackReport.ask(db,AgentRequest(id:positive.packageID),archive:archive,source:"MCP",now:epoch(),commit:{ called = true; return true })
                check(false,"Alter Wunsch")
            } catch { check((error as? AgentError)?.code == "stale" && !called,"Alter Wunsch erreicht den Dialogweg") }
            do { _ = try StackReport.read(db,AgentRequest(page:page),archive:archive); check(false,"Alte Seite") }
            catch { check((error as? AgentError)?.code == AgentError.conflict.code,"Seitenwechsel") }
            let ordered = list.enumerated().map { n,s in
                (s.id,OwnSize(stackID:s.id,at:epoch(),mark:OwnSize.mark(s),sure:Int64(n+1),shared:0))
            }
            try archive.save(Dictionary(uniqueKeysWithValues:ordered))
            let done = DispatchSemaphore(value:0)
            var desk: StackDesk!
            var incorrect = false, started = false, complete = false
            desk = StackDesk(archive) { state in
                guard !complete else { return }
                if state.ready != 0 || state.gain != 0 || state.later != 0 || state.items.contains(where:{ $0.id == list[0].id && ($0.packageID != nil || !$0.options.isEmpty) }) { incorrect = true }
                if state.checking == list[0].id { started = true; desk.stop() }
                if started && state.checking == nil { complete = true; done.signal() }
            }
            desk.check()
            check(done.wait(timeout:.now()+30) == .success && !incorrect,"Altes Paket während der Prüfung")
            let stored = archive.stackChecks()
            check(stored?.generation == b.generation && stored?.items.contains(where:{ $0.stackID == list[1].id }) == true &&
                  stored?.items.contains(where:{ $0.stackID == list[0].id }) == false,"Teilabbruch ohne Übernahme")
            check(StackReport.brief(try Archive()).readyCount == 0,"Neustart ohne alte Pakete")
            check(StackReport.summary(archive).evidence == nil,"Eine leere Teilprüfung belegt keine Null")
            desk = nil
            let resumed = DispatchSemaphore(value:0)
            var seen = false
            let retry = StackDesk(archive) { state in
                if state.checking == list[0].id { seen = true }
                if seen && state.checking == nil { resumed.signal() }
            }
            retry.refresh()
            retry.wake()
            check(resumed.wait(timeout:.now()+30) == .success,"Verworfene Prüfung ohne neue Messung nachholen")
            let duplicate = StackChecks(scanAt:at,items:[positive,positive],generation:a.generation)
            check(StackEvidence.accepted(duplicate,index:a,latest:at,stamp:a.scanStamp,now:epoch()).isEmpty,"Doppelte Prüfung")
        }
    }

    static func forget(_ archive: Archive) {
        for name in [StackRules.name,StackRules.mark] { try? FileManager.default.removeItem(at:archive.folder.appendingPathComponent(name)) }
    }

    /// Real folders, the real desk. A rule that changes while the dialog is open has to win.
    static func vetoes(_ archive: Archive,_ root: String) throws {
        let files = FileManager.default, place = root+"/Downloads/fund", rulesFile = archive.folder.appendingPathComponent(StackRules.name)
        let paths = (0..<6).map { place+"/lauf-\($0)" }, old = epoch()-9*day
        for (i,path) in paths.enumerated() {
            try files.createDirectory(atPath:path,withIntermediateDirectories:true)
            try Data(repeating:UInt8(i),count:200_000).write(to:URL(fileURLWithPath:path+"/spiel.pck"))
            for item in [path+"/spiel.pck",path] { try files.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(old+i*day))],ofItemAtPath:item) }
        }
        let members = paths.enumerated().reversed().map { i,path in
            Stack.Member(path:path,bytes:200_000,files:1,born:old+i*day,changed:old+i*day,folder:true)
        }
        let repo = root+"/Documents/Code-Projekte/fernglas"
        try files.createDirectory(atPath:repo,withIntermediateDirectories:true)
        func git(_ arguments: String...) -> String {
            let r = execute("/usr/bin/git",["-C",repo,"-c","user.name=Test","-c","user.email=test@example.invalid"]+arguments,timeout:30)
            return r.map { String(decoding:$0.output,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) } ?? ""
        }
        _ = git("init","-q"); try Data("a".utf8).write(to:URL(fileURLWithPath:repo+"/a.txt"))
        _ = git("add","."); _ = git("commit","-qm","base")
        try Data(repeating:7,count:90_000).write(to:URL(fileURLWithPath:repo+"/b.bin"))
        _ = git("add","."); let point = git("commit-tree",git("write-tree"),"-m","schritt")
        _ = git("update-ref",StackCheckpoint.space+"lauf/1",point)
        _ = git("reset","-q")
        func stack(_ id: String,_ sign: Stack.Sign,_ place: String,_ members: [Stack.Member]) -> Stack {
            Stack(id:id,sign:sign,title:id,place:place,members:members,count:members.count,bytes:1_200_000,restingBytes:0,restingCount:0,days:[])
        }
        try archive.save(fixtureIndex(archive,[stack("fund",.pile,place,members),stack("schritte",.checkpoint,repo,[])],at:epoch()))
        // Runs one request to its end and returns the last message.
        func ask(_ start: (StackDesk) -> Void) -> StackDesk.State {
            let done = DispatchSemaphore(value:0), lock = NSLock()
            var last = StackDesk.State(), over = false
            let desk = StackDesk(archive) { state in lock.lock(); last = state; let ready = over; lock.unlock(); if ready { done.signal() } }
            desk.release = { _ in lock.lock(); over = true; lock.unlock() }
            start(desk)
            check(done.wait(timeout:.now()+60) == .success,"Lauf endet")
            lock.lock(); defer { lock.unlock() }
            return last
        }
        func rule(_ change: (inout StackRules) -> Void) { var r = StackRules(); change(&r); try! r.save(archive) }
        let changes: [(String,() -> Void)] = [
            ("nicht lesbar",{ try! Data("{".utf8).write(to:rulesFile) }),
            ("nicht lesbar",{ rule { _ in }; try! files.removeItem(at:rulesFile) }),
            ("behältst",{ rule { $0.silent = ["fund","schritte"] } }),
            ("mehr Fassungen",{ rule { $0.keep = ["fund":5,"schritte":5] } })]
        for (word,change) in changes {
            forget(archive)
            var asked = 0
            var end = ask { $0.run("fund",mode:.now,paths:[paths[0]]) { _,_ in asked += 1; change(); return true } }
            check(asked == 1 && files.fileExists(atPath:paths[0]) && end.message?.contains(word) == true,"Regel nach dem Dialog: \(word), \(asked), \(end.message ?? "-")")
            forget(archive)
            asked = 0
            end = ask { $0.clearSteps("schritte") { _ in asked += 1; change(); return true } }
            check(asked == 1 && git("for-each-ref",StackCheckpoint.space).contains("lauf/1") && end.message?.contains(word) == true,"Zwischenstände: \(word), \(asked), \(end.message ?? "-")")
        }

        // A click while something runs counts at once. The rule itself is written only after the run.
        for (word,click) in [("behalten",{ $0.setSilent($1,true) }),("mehr",{ $0.setKeep($1,5) })] as [(String,(StackDesk,String) -> Void)] {
            for id in ["fund","schritte"] {
                forget(archive)
                var asked = 0
                _ = ask { desk in
                    if id == "fund" { desk.run(id,mode:.now,paths:[paths[0]]) { _,_ in asked += 1; click(desk,id); return true } }
                    else { desk.clearSteps(id) { _ in asked += 1; click(desk,id); return true } }
                }
                check(asked == 1 && files.fileExists(atPath:paths[0]) && git("for-each-ref",StackCheckpoint.space).contains("lauf/1"),"Klick im Lauf: \(word), \(id)")
                for _ in 0..<40 where StackRules.read(archive).veto(id,keep:3) == nil { usleep(100_000) }
                check(StackRules.read(archive).veto(id,keep:3) != nil,"Regel danach gespeichert: \(word), \(id)")
            }
        }

        // The dialog of one stack is open, so the queue stands still. The card of another one still opens at once.
        forget(archive)
        try Data(count:300_000).write(to:URL(fileURLWithPath:paths[1]+"/ueberfahrt.mp4"))
        do {
            let lock = NSLock(), done = DispatchSemaphore(value:0)
            var seen = StackDesk.State(), took: Double?, worth: StackWorth?
            let desk = StackDesk(archive) { state in lock.lock(); seen = state; lock.unlock() }
            desk.release = { _ in done.signal() }
            desk.refresh()
            desk.clearSteps("schritte") { _ in
                let began = ProcessInfo.processInfo.systemUptime
                desk.open(["fund"])
                while ProcessInfo.processInfo.systemUptime-began < 10 {
                    lock.lock(); let item = seen.items.first { $0.id == "fund" }, open = seen.open; lock.unlock()
                    if open, item?.picks?.count == 6, took == nil { took = ProcessInfo.processInfo.systemUptime-began }
                    worth = item?.worth
                    if took != nil, worth != nil { break }
                    usleep(20_000)
                }
                return false
            }
            check(done.wait(timeout:.now()+60) == .success,"Lauf endet")
            check(took.map { $0 < 2 } == true,"Liste trotz offenem Dialog nach \(took ?? -1) s")
            check(worth?.own == 1 && worth?.names == ["ueberfahrt.mp4"] && worth?.git == "none" && worth?.members == [paths[1]:1],"\(String(describing:worth))")
            lock.lock(); let kept = seen.items.first { $0.id == "fund" }?.picks?.filter(\.kept).count; lock.unlock()
            check(kept == 3,"Neueste bleiben gesperrt, \(kept ?? -1)")
            // A new scan ends what was said about an open card, even when its size stayed the same.
            try files.removeItem(atPath:paths[1]+"/ueberfahrt.mp4")
            try archive.save(fixtureIndex(archive,[stack("fund",.pile,place,members),stack("schritte",.checkpoint,repo,[])],at:epoch()))
            desk.check()
            var own: Int?
            for _ in 0..<200 { lock.lock(); own = seen.items.first { $0.id == "fund" }?.worth?.own; lock.unlock(); if own == 0 { break }; usleep(50_000) }
            check(own == 0,"Nach dem Scan neu angesehen, \(own ?? -1)")
        }
        // What a choice would cost: the last click wins, a run interrupts, and only listed files may be shown.
        do {
            forget(archive)
            let film = paths[1]+"/ueberfahrt.mp4"
            try Data(count:300_000).write(to:URL(fileURLWithPath:film))
            let lock = NSLock(), done = DispatchSemaphore(value:0)
            var seen = StackDesk.State(), wrong = false
            let desk = StackDesk(archive) { state in
                lock.lock(); defer { lock.unlock() }
                seen = state
                if state.items.contains(where:{ $0.id != "fund" && $0.loss != nil }) { wrong = true }
            }
            desk.release = { _ in done.signal() }
            func loss(_ picks: [String]?,_ seconds: Double = 20) -> StackLoss? {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end { lock.lock(); let now = seen.items.first { $0.id == "fund" }?.loss; lock.unlock(); if let now, now.picks == picks { return now }; usleep(20_000) }
                return nil
            }
            desk.refresh(); desk.weigh("fund",[paths[0]])
            check(loss([paths[0]],1) == nil && desk.views("fund",nil) == nil,"Geschlossene Karte kostet nichts")
            desk.open(["fund"])
            for path in [paths[0],paths[2],paths[1]] { desk.weigh("fund",[path]) }
            let found = loss([paths[1]])
            check(found?.files.contains { $0.path == film && $0.stays == false && $0.look } == true && found?.partial == false,"\(String(describing:found))")
            check(desk.views("fund",film).map { $0.paths.contains(film) && $0.paths[$0.at] == film } == true,"Datei ansehen")
            check(desk.views("fund","/etc/hosts") == nil && desk.views("schritte",film) == nil,"Nur was die Karte nennt")
            for _ in 0..<200 { if desk.views("fund",nil) != nil { break }; usleep(50_000) }
            check(desk.views("fund",nil)?.paths == [film],"Größte zuerst")
            // The comparison stands still while the dialog is open, and the answer comes afterwards.
            desk.clearSteps("schritte") { _ in desk.weigh("fund",[paths[1],paths[2]].sorted()); check(loss([paths[1],paths[2]].sorted(),1.5) == nil && desk.views("fund",nil) == nil,"Pause im Lauf"); return false }
            check(done.wait(timeout:.now()+60) == .success && loss([paths[1],paths[2]].sorted()) != nil,"Danach weiter")
            // Whoever comes back to a choice gets a new look, not the folders of a minute ago.
            desk.weigh("fund",[paths[2]]); _ = loss([paths[2]])
            try Data(count:77).write(to:URL(fileURLWithPath:paths[1]+"/nachtrag.wav"))
            desk.weigh("fund",[paths[1]])
            check(loss([paths[1]])?.files.contains { $0.name == "nachtrag.wav" } == true,"Neue Datei fehlt nicht")
            try files.removeItem(atPath:paths[1]+"/nachtrag.wav")
            // The folder became a link to somewhere else, with a file of the same name.
            let away = root+"/fremd"
            try files.createDirectory(atPath:away,withIntermediateDirectories:true); try Data("geheim".utf8).write(to:URL(fileURLWithPath:away+"/ueberfahrt.mp4"))
            try files.moveItem(atPath:paths[1],toPath:paths[1]+"-weg"); try files.createSymbolicLink(atPath:paths[1],withDestinationPath:away)
            check(desk.views("fund",film) == nil,"Kein Blick durch eine Verknüpfung")
            try files.removeItem(atPath:paths[1]); try files.moveItem(atPath:paths[1]+"-weg",toPath:paths[1]); try files.removeItem(atPath:away)
            check(desk.views("fund",film) != nil,"Danach wieder")
            try files.removeItem(atPath:film)
            check(desk.views("fund",film) == nil,"Weg ist weg")
            lock.lock(); let gone = seen.items.first { $0.id == "fund" }?.gone; lock.unlock(); check(gone == film,"\(gone ?? "-")")
            desk.weigh("fund",[])
            lock.lock(); let rest = seen.items.first { $0.id == "fund" }; lock.unlock(); check(rest?.loss == nil && rest?.gone == nil && !wrong,"Ohne Auswahl keine Antwort")
        }
        for item in [paths[1]] { try files.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(old+day))],ofItemAtPath:item) }
        // What git knows decides which sentence stands there.
        do {
            let work = repo+"/filme", film = work+"/a/szene.mov"
            try files.createDirectory(atPath:work+"/a/Spiel.app/Contents/Resources",withIntermediateDirectories:true)
            try Data(count:9000).write(to:URL(fileURLWithPath:film)); try Data(count:9000).write(to:URL(fileURLWithPath:work+"/a/Spiel.app/Contents/Resources/ton.wav"))
            var w = StackWorth.read([work+"/a"])
            check(w.own == 1 && w.names == ["szene.mov"] && w.git == "outside","nicht gesichert, Ton der App zählt nicht: \(w)")
            try Data("filme/\n".utf8).write(to:URL(fileURLWithPath:repo+"/.git/info/exclude"))
            w = StackWorth.read([work+"/a"]); check(w.git == "ignored","\(w)")
            // Listed is not saved. Only a commit keeps a version.
            _ = git("add","-f","filme"); w = StackWorth.read([work+"/a"]); check(w.git == "unknown" && w.high,"\(w)")
            _ = git("reset","-q"); try files.removeItem(atPath:repo+"/.git/info/exclude")
            check(StackWorth.read([work+"/a"],limit:2).partial,"Grenze heißt nicht vollständig")
            check(StackWorth.read([work+"/fehlt"]).partial,"Fehlendes heißt nicht harmlos")
            check(StackWorth.read([work+"/a"],cancelled:{ true }).partial,"Abbruch heißt nicht vollständig")
            // Texts and tables are named by nobody, but they keep the loud warning.
            let quiet = root+"/Downloads/still"
            try files.createDirectory(atPath:quiet+"/innen",withIntermediateDirectories:true)
            try Data("Text".utf8).write(to:URL(fileURLWithPath:quiet+"/innen/werte.csv"))
            w = StackWorth.read([quiet]); check(w.own == 0 && w.notes && !w.partial,"\(w)")
            var noted = package(stack("fund",.pile,place,members),keep:3,proof:.chosen); noted.worth = w
            check(StackDialog(noted,later:false).text.hasPrefix("Das könnte die einzige Fassung"),"Texte warnen deutlich")
            try files.removeItem(atPath:quiet+"/innen/werte.csv")
            check(StackWorth.read([quiet]) == StackWorth(git:"none"),"wirklich leer")
            chmod(quiet+"/innen",0); check(StackWorth.read([quiet]).partial,"Nicht lesbar heißt nicht harmlos"); chmod(quiet+"/innen",0o755)
            try files.removeItem(atPath:quiet)
            try files.removeItem(atPath:work)
            let safe = root+"/Documents/Code-Projekte/sicher"
            func safely(_ a: String...) { _ = execute("/usr/bin/git",["-C",safe,"-c","user.name=Test","-c","user.email=test@example.invalid"]+a,timeout:30) }
            try files.createDirectory(atPath:safe+"/a/Lied.logicx",withIntermediateDirectories:true); try files.createDirectory(atPath:safe+"/b",withIntermediateDirectories:true)
            safely("init","-q")
            try Data(count:900).write(to:URL(fileURLWithPath:safe+"/a/alt.wav")); try Data(count:500).write(to:URL(fileURLWithPath:safe+"/a/Lied.logicx/spur"))
            try Data("x".utf8).write(to:URL(fileURLWithPath:safe+"/b/main.swift"))
            safely("add","."); safely("commit","-qm","eins")
            w = StackWorth.read([safe+"/a"]); check(w.own == 2 && w.git == "known" && w.high,"\(w)")
            w = StackWorth.read([safe+"/b"]); check(w.own == 0 && w.notes && w.high && w.git == "known","Quelltext warnt deutlich: \(w)")
            // What git says belongs to the files the card names, not to their neighbours.
            try Data("lose".utf8).write(to:URL(fileURLWithPath:safe+"/a/zettel.o"))
            check(StackWorth.read([safe+"/a"]).git == "known","Nachbar ohne Commit ändert nichts")
            try Data(count:800).write(to:URL(fileURLWithPath:safe+"/a/neu.wav")); w = StackWorth.read([safe+"/a"]); check(w.own == 3 && w.git == "some","\(w)")
            try Data(count:80).write(to:URL(fileURLWithPath:safe+"/a/Lied.logicx/neu")); safely("add","a/neu.wav"); safely("commit","-qm","zwei")
            w = StackWorth.read([safe+"/a"]); check(w.git == "some","Dokument nur zum Teil gesichert: \(w)")
            // A proof for an app does not cover the recording beside it.
            let mix = root+"/Downloads/gemischt"
            for n in ["rein/Pendel.app","dazu/Pendel.app"] { try files.createDirectory(atPath:mix+"/"+n,withIntermediateDirectories:true) }
            try Data(count:90).write(to:URL(fileURLWithPath:mix+"/dazu/Interview.wav")); try Data(count:9).write(to:URL(fileURLWithPath:mix+"/rein/.DS_Store"))
            let two = stack("gemischt",.pile,mix,["rein","dazu"].map { Stack.Member(path:mix+"/"+$0,bytes:100,files:1,born:old,changed:old,folder:true) })
            let units = ["rein","dazu"].map { StackUnit(path:mix+"/"+$0+"/Pendel.app",proof:.superseded,witness:mix+"/neu",product:nil,bytes:9,files:1,born:old,changed:old,seal:"a",witnessSeal:"b") }
            let backed = StackCheck(StackPackage(stack:two,units:units,gain:18,possible:0,held:[:],kept:[],unique:[],uniqueCount:0,keep:3,at:now,revision:1))
            let picks = StackDesk.details(two,backed,3).picks
            check(picks.filter(\.proven).map(\.name) == ["rein"],"\(picks)")
            let bare = root+"/Documents/Code-Projekte/leer"
            try files.createDirectory(atPath:bare+"/x",withIntermediateDirectories:true); _ = execute("/usr/bin/git",["-C",bare,"init","-q"],timeout:30)
            check(StackWorth.read([bare+"/x"]).git == "no_commit","ohne Commit")
            // A state of the client is no history, although it is a commit.
            _ = execute("/usr/bin/git",["-C",bare,"-c","user.name=Test","-c","user.email=test@example.invalid","commit","-q","--allow-empty","-m","s"],timeout:30)
            let head = execute("/usr/bin/git",["-C",bare,"rev-parse","HEAD"],timeout:30).map { String(decoding:$0.output,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) } ?? ""
            check(StackWorth.read([bare+"/x"]).git != "no_commit","mit Commit")
            _ = execute("/usr/bin/git",["-C",bare,"update-ref",StackCheckpoint.space+"lauf/1",head],timeout:30)
            let branch = execute("/usr/bin/git",["-C",bare,"symbolic-ref","HEAD"],timeout:30).map { String(decoding:$0.output,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) } ?? ""
            _ = execute("/usr/bin/git",["-C",bare,"update-ref","-d",branch],timeout:30)
            check(StackWorth.read([bare+"/x"]).git == "no_commit","nur Zwischenstände zählen nicht als Verlauf")
        }

        // Whoever cancels gets an answer at the card. A dialog that never opened is something else.
        for id in ["fund","schritte"] {
            for hidden in [false,true] {
                forget(archive)
                let end = ask { desk in
                    if id == "fund" { desk.run(id,mode:.now,paths:[paths[0]]) { _,_ in if hidden { desk.unseen() }; return false } }
                    else { desk.clearSteps(id) { _ in if hidden { desk.unseen() }; return false } }
                }
                check(end.messageID == id && end.messageCalm == !hidden && end.message?.contains(hidden ? "nicht öffnen":"abgebrochen") == true,"\(id), \(hidden): \(end.message ?? "-")")
            }
        }

        // The approval for later asks the same rules, before the run and in its last instant.
        forget(archive)
        let db = try AgentStore(archive.folder,write:true), service = StorageService(archive:archive)
        let pack = try StackJudge(service.view(),db:db).chosen(stack("fund",.pile,place,members),paths:[paths[0]],keep:3)
        guard !pack.isEmpty else { check(false,"Auswahl \(pack.held)"); return }
        for (word,change) in changes {
            for late in [false,true] {
                forget(archive)
                var up = 1000.0, calls = [(package: StackPackage,confirm: StackWatch.Confirm)]()
                let watch = StackWatch(archive,elapsed:{ up },ready:{ calls.append(($1,$2)) },changed:{ _ in })
                check(watch.approve(pack),"vorgemerkt")
                watch.wake(); up += 300
                if late {
                    watch.wake()
                    check(calls.count == 1,"Weg ist frei")
                    change()
                    check(calls.first.map { !$0.confirm($0.package) } == true,"letzter Augenblick: \(word)")
                    watch.finished(pack.id,nil)
                } else { change() }
                watch.wake()
                let state = watch.states[0], broken = word == "nicht lesbar"
                check(calls.count == (late ? 1:0) && state.phase == (broken ? .waiting:.revoked) &&
                      state.waitingFor == (broken ? "policy_unreadable":word == "behältst" ? "kept_by_user":"keep_raised"),"Vormerkung: \(word), \(state.phase), \(state.waitingFor ?? "-")")
            }
        }

        // The day of an approval ends inside the run: the run has to know the moment itself.
        forget(archive)
        sleep(3)
        let end0 = epoch(), box = NSLock()
        var clock = end0-StackWatch.lifetime, up = 1000.0, seen = StackDesk.State()
        let ran = DispatchSemaphore(value:0), approved = DispatchSemaphore(value:0)
        let desk = StackDesk(archive,clock:{ box.lock(); defer { box.unlock() }; return clock },elapsed:{ box.lock(); defer { box.unlock() }; return up }) { state in
            box.lock(); seen = state; let ended = state.result != nil; box.unlock()
            if ended { ran.signal() }
        }
        desk.claim = { true }; desk.release = { _ in approved.signal() }
        desk.run("fund",mode:.later,paths:[paths[0]]) { _,_ in true }
        check(approved.wait(timeout:.now()+60) == .success,"Freigabe")
        box.lock(); clock = end0-1; box.unlock()
        func waiting() -> String? { box.lock(); defer { box.unlock() }; return seen.approvals.first?.waitingFor }
        desk.wake()
        for _ in 0..<120 where waiting() == nil { usleep(500_000) }
        check(waiting() == "second_look","erster Blick: \(waiting() ?? "-")")
        box.lock(); up += 300; box.unlock()
        desk.wake()
        check(ran.wait(timeout:.now()+60) == .success,"vorgemerkter Lauf endet")
        box.lock(); let late = seen.result; box.unlock()
        check(files.fileExists(atPath:paths[0]) && late?.reasons == ["expired":1] && late?.cancelled == false,"Frist reicht in den Lauf: \(late?.reasons ?? [:]) \(late?.count ?? -1)")

        // An approval leaves a note, and only as long as it lives. After a restart the note is a sentence.
        forget(archive); StackNote.write([],archive)
        func settle(_ d: StackDesk,_ test: () -> Bool) -> Bool { for _ in 0..<120 { if test() { return true }; d.refresh(); usleep(250_000) }; return false }
        var view = StackDesk.State(), runs = 0
        func look() -> StackDesk.State { box.lock(); defer { box.unlock() }; return view }
        let first = StackDesk(archive) { state in box.lock(); view = state; box.unlock() }
        var phases = [Int]()
        let start = DispatchSemaphore(value:0); first.release = { _ in start.signal() }
        first.run("fund",mode:.later,paths:[paths[0]]) { _,_ in phases = [look().asking,look().open ? 1:0]; return true }
        check(start.wait(timeout:.now()+60) == .success && phases == [0,1],"Dialog gilt als offen: \(phases)")
        check(settle(first) { StackNote.read(archive).map(\.stackID) == ["fund"] },"Notiz beim Vormerken")
        let note = String(decoding:try Data(contentsOf:archive.folder.appendingPathComponent(StackNote.name)),as:UTF8.self)
        check(!note.contains("lauf-") && !note.contains("s_"),"Notiz nennt kein Paket: "+note)
        check(settle(first) { look().approvals.first?.phase == .waiting },"Vormerkung in der Ansicht")
        first.revoke(look().approvals.first?.packageID ?? "")
        check(StackNote.read(archive).isEmpty,"zurückgezogen, Notiz sofort weg")
        first.run("fund",mode:.later,paths:[paths[0]]) { _,_ in true }
        check(start.wait(timeout:.now()+60) == .success && settle(first) { StackNote.read(archive).count == 1 },"noch einmal vorgemerkt")
        // The same archive, a new app.
        box.lock(); view = .init(); box.unlock()
        let second = StackDesk(archive) { state in box.lock(); view = state; box.unlock() }
        second.claim = { runs += 1; return true }
        check(settle(second) { look().ended.map(\.stackID) == ["fund"] } && look().approvals.isEmpty,"Neustart sagt es")
        second.wake(); second.wake(); sleep(2)
        check(runs == 0 && files.fileExists(atPath:paths[0]),"Notiz löst nichts aus")
        second.clearNotes()
        check(settle(second) { look().ended.isEmpty && access(archive.folder.appendingPathComponent(StackNote.name).path,F_OK) != 0 },"Notiz verschwindet")
        // Forged with everything an attacker might want in it.
        try Data("[{\"stackID\":\"fund\",\"title\":\"x\",\"at\":\(epoch()),\"approved\":true,\"paths\":[\"\(paths[0])\"]},{\"stackID\":\"../x\",\"title\":\"y\",\"at\":1}]".utf8)
            .write(to:archive.folder.appendingPathComponent(StackNote.name))
        let third = StackDesk(archive) { state in box.lock(); view = state; box.unlock() }
        third.claim = { runs += 1; return true }
        third.wake(); sleep(2)
        check(settle(third) { look().ended.count == 1 } && look().approvals.isEmpty && runs == 0 && files.fileExists(atPath:paths[0]),"gefälschte Notiz ist nur Text")
        StackNote.write([],archive)

        // Without a change both ways go through. Otherwise the checks above would prove nothing.
        forget(archive)
        var end = ask { $0.run("fund",mode:.now,paths:[paths[0]]) { _,_ in true } }
        check(!files.fileExists(atPath:paths[0]) && files.fileExists(atPath:paths[1]) && end.result?.count == 1,"ohne Änderung gelöscht: \(end.message ?? "-") \(end.result?.reasons ?? [:])")
        end = ask { $0.clearSteps("schritte") { _ in true } }
        check(git("for-each-ref",StackCheckpoint.space).isEmpty && end.result?.count == 1,"Zwischenstände gelöscht: \(end.message ?? "-") \(end.result?.reasons ?? [:])")
    }

    static func main() throws {
        guard let home = Archive.testLocation, home.path.hasPrefix("/private/tmp/") || home.path.hasPrefix("/tmp/") else { fatalError("eigener Verlauf fehlt") }
        let archive = try Archive()

        // Rules: standard, storage, and a broken file must block instead of falling back to three.
        var rules = StackRules.read(archive)
        check(!rules.unreadable && rules.amount("a") == 3,"Vorgabe drei")
        rules.keep["a"] = 1; rules.silent.insert("b")
        try rules.save(archive)
        check(StackRules.read(archive) == rules,"Regel gespeichert")
        let file = home.appendingPathComponent(StackRules.name)
        for broken in ["{","{\"version\":1,\"keep\":{\"a\":0},\"silent\":[],\"told\":{}}","{\"version\":2,\"keep\":{},\"silent\":[],\"told\":{}}"] {
            try Data(broken.utf8).write(to:file)
            check(StackRules.read(archive).unreadable,"defekte Regel gesperrt")
        }
        check((try? StackRules.read(archive).save(archive)) == nil,"defekte Regel wird nicht überschrieben")
        forget(archive)

        // A deleted file is not a first start. Only a restart leads out, and it keeps the broken file.
        check(!StackRules.read(archive).unreadable,"erster Start frei")
        rules = StackRules(); rules.silent = ["b"]; try rules.save(archive)
        try FileManager.default.removeItem(at:file)
        check(StackRules.read(archive).unreadable && (try? StackRules.read(archive).save(archive)) == nil,"verlorene Regeln sperren")
        try StackRules.restart(archive)
        check(StackRules.read(archive) == StackRules(),"neu begonnen")
        rules.keep["a"] = 5; try rules.save(archive); try StackRules.restart(archive)
        check(StackRules.read(archive) == rules,"lesbare Regeln bleiben beim Neubeginn")
        try Data("{defekt".utf8).write(to:file); try StackRules.restart(archive)
        let aside = try FileManager.default.contentsOfDirectory(atPath:home.path).filter { $0.hasPrefix("stapelregeln.defekt-") }
        check(!StackRules.read(archive).unreadable && aside.count == 1 && (try? Data(contentsOf:home.appendingPathComponent(aside[0]))) == Data("{defekt".utf8),"defekte Datei umbenannt")
        forget(archive)

        // Titles say what lies where. Long parts are cut so that the quote still closes within 48 characters.
        check(StackIndex.title("/Users/muster/Projekte/werkbank/review") == "„review“ in werkbank","Titel: "+StackIndex.title("/Users/muster/Projekte/werkbank/review"))
        let wide = StackIndex.title("/Users/muster/"+String(repeating:"langername",count:5)+"/"+String(repeating:"pruefung",count:6))
        check(wide.count <= 48 && wide.contains("…“ in ") && wide.hasSuffix("…"),"langer Titel: "+wide)
        check(StackIndex.title("/Users/muster/.cache/modelle") == "„modelle“ im Zwischenspeicher","Zwischenspeicher")

        // Growth speaks once per stack and day.
        rules = StackRules()
        let grown = stack("g",12,week:6*gb), small = stack("s",6,week:3*gb), fresh = stack("n",9), clones = stack("k",40,week:gb)
        func own(_ s: Stack,_ sure: Int64,_ shared: Int64 = 0) -> OwnSize {
            OwnSize(stackID:s.id,at:now,mark:OwnSize.mark(s),sure:s.bytes,shared:0,freshSure:sure,freshShared:shared,freshCount:3)
        }
        let sizes = ["g":own(grown,6*gb),"s":own(small,3*gb),"k":own(clones,gb/10)]
        check(rules.due([grown,small,fresh,clones],sizes:sizes,now:now).map(\.stack.id) == ["g"],"nur ab 5 GB eigenem Platz, nie ohne Messung")
        check(rules.due([grown],sizes:sizes,now:now+day-1).isEmpty && rules.due([grown],sizes:sizes,now:now+day).count == 1,"einmal am Tag")
        check(StackDialog.alarm(own(grown,6*gb),gain:nil).hasPrefix("6,0 GB eigenen Speicherplatz") && StackDialog.alarm(own(grown,3*gb,3*gb),gain:nil).hasPrefix("Bis zu 6,0 GB"),"unsicherer Anteil trägt sein Zeichen: "+StackDialog.alarm(own(grown,3*gb,3*gb),gain:nil))
        check([grown,small,clones].ranked(["g":own(grown,0),"k":OwnSize(stackID:"k",at:now,mark:"",sure:1,shared:0)]).map(\.id) == ["g","s","k"],"eigener Platz ordnet")
        check(sizes["g"]!.fits(grown,now:now+60) && !sizes["g"]!.fits(grown,now:now+OwnSize.lifetime) && !sizes["g"]!.fits(small,now:now),"Messung gilt eine Stunde und nur für diesen Stand")
        rules.silent.insert("g")
        check(rules.due([grown],sizes:sizes,now:now+3*day).isEmpty,"behaltene Stapel schweigen")

        check(sizes.matching([grown,stack("s",7,week:3*gb)]).keys.sorted() == ["g"],"eine Messung gilt nur für ihren Stand")

        // The timeline keeps every member: single bars, then days, then weeks.
        let (_,single,unit) = StackDesk.bars(stack("a",20))
        check(unit == "package" && single.count == 20 && single[0].from < single[19].from,"einzelne Pakete, älteste zuerst")
        let big = stack("c",1300)
        let (_,weeks,part) = StackDesk.bars(big)
        check(part == "week" && weeks.count <= StackDesk.columns && weeks.reduce(0) { $0+$1.count } == 1300,"alle 1300 Pakete in Wochen")
        let (_,days,kind) = StackDesk.bars(stack("d",150))
        check(kind == "day" && days.reduce(0) { $0+$1.bytes } == 150*gb,"Tagessummen vollständig")

        // Words of the dialog.
        let p = package(stack("a",20),keep:3)
        let words = StackDialog(p,later:false)
        check(words.title == "17 ältere Builds löschen?" && words.button == "Endgültig löschen","Titel")
        check(words.text.contains("lassen sich nicht wiederherstellen") && !words.text.contains("von Hand"),"ehrlicher Verlust")
        check(p.units.allSatisfy { words.list.contains($0.path) } && words.list.contains("Bleibt\n"),"Liste nennt alles und was bleibt")
        let later = StackDialog(p,later:true)
        check(later.title.hasSuffix("sobald die Aufgaben fertig sind?") && later.button == "Löschen vormerken" && later.text.contains("24 Stunden") && later.text.contains("verfällt"),"Vormerken")
        check(StackDialog(package(stack("a",4),keep:3,proof:.chosen),later:false).text.contains("DiskMoth kann nicht bestätigen, dass du es nicht mehr brauchst"),"Auswahl ohne Beweis")
        // Without a proof the dialog warns first and its button waits for the tick. With one it stays as it was.
        var plain = package(stack("a",4),keep:3,proof:.chosen); plain.worth = StackWorth()
        var rich = plain; rich.worth?.own = 2; rich.worth?.high = true
        let calm = StackDialog(plain,later:false), loud = StackDialog(rich,later:false), blind = StackDialog(package(stack("a",4),keep:3,proof:.chosen),later:false)
        check(loud.text.hasPrefix("Das könnte die einzige Fassung") && blind.text.hasPrefix("Das könnte die einzige Fassung") && calm.text.hasPrefix("Prüfe noch einmal"),"Warnung zuerst")
        check([calm,loud,blind].allSatisfy { $0.tick != nil } && words.tick == nil && later.tick == nil && rich.id == plain.id,"Haken nur ohne Beleg")
        check(StackDialog(package(stack("a",4),keep:3),later:false).title == "1 älteren Build löschen?","Einzahl")
        // What lies nowhere else is named before a person deletes it by hand.
        let own = package(stack("a",4),keep:3,proof:.chosen), only = own.units[0].path+"/Contents/Resources/karte.pck"
        let named = StackPackage(stack:own.stack,units:own.units,gain:0,possible:0,held:[:],kept:own.kept,unique:[only],uniqueCount:8,keep:3,at:now,revision:0)
        let told = StackDialog(named,later:false)
        check(told.text.contains("karte.pck und 7 weitere Dateien") && told.text.contains("in den übrigen Paketen keine Kopie gefunden") && told.list.contains(only),"Einzelstück im Dialog")

        // Agent answers stay below 4 KB, even with long names, and never offer a silent stack.
        let long = String(repeating:"Ä\"\\",count:60)
        let list = try (0..<14).map { try files(stack(String(format:"st_%02d",$0)+String(repeating:"f",count:60),12+$0,title:long,week:gb)) }
        let index = try fixtureIndex(archive,list,at:now)
        try archive.save(index)
        let held = ["session_active":StackPackage.Held(count:4,bytes:gb,until:nil,projects:[long,long,long])]
        try archive.save(StackChecks(scanAt:now,items:list.map { confirmed($0,archive,held:held) },generation:index.generation))
        let db = try AgentStore(archive.folder,write:true)
        var seen = Set<String>(), page: String?, calls = 0
        repeat {
            var args = AgentRequest(); args.page = page
            let answer = try StackReport.read(db,args,archive:archive)
            let bytes = try jsonBytes(AgentResponse.envelope(now) { answer }.object).count
            check(bytes <= 4096,"Antwortgröße \(bytes)")
            for item in answer.data["items"] as? [JSONObject] ?? [] { check(seen.insert(item["id"] as? String ?? "").inserted,"kein Stapel doppelt") }
            page = answer.data["nextPage"] as? String; calls += 1
        } while page != nil && calls < 40
        check(seen.count == 14,"alle Stapel erreichbar")
        let decision = try StackReport.read(db,AgentRequest(),archive:archive).data["decision"] as? JSONObject
        check(decision?["state"] as? String == "ready" && (decision?["gainBytes"] as? Int64 ?? 0) > 0,"erste Antwort reicht")
        rules = StackRules(); rules.silent = Set(list.map(\.id)); try rules.save(archive)
        check(StackReport.brief(archive).gainBytes == 0,"behaltene Stapel zählen nicht")
        try Data("{".utf8).write(to:file)
        check(StackReport.brief(archive).state == "rules_unreadable" && StackReport.brief(archive).gainBytes == 0,"defekte Regel ohne Paket")
        forget(archive)

        // Every stack gets its answer, whatever the number. Git states count with their size and not as the last ones.
        let git = Stack(id:"zwischen",sign:.checkpoint,title:"Zwischenstände",place:"/tmp/pendel/git",members:[],count:0,bytes:300*gb,restingBytes:0,restingCount:0,days:[])
        let many = (0..<44).map { stack("viel-\($0)",4+$0) }+[git]
        let manyIndex = try fixtureIndex(archive,many,at:now)
        try archive.save(manyIndex)
        try archive.save(StackChecks(scanAt:now,items:[],generation:manyIndex.generation))
        check(StackReport.summary(archive).evidence == nil,"Offene Prüfungen sind keine Messung über null Byte")
        let done = DispatchSemaphore(value:0), guardian = NSLock()
        var last = StackDesk.State(), judged = 0
        let desk = StackDesk(archive) { state in
            guardian.lock(); last = state; let open = StackReport.brief(archive).state == "unchecked"; if !open { judged += 1 }; let first = judged == 1; guardian.unlock()
            if first { done.signal() }
        }
        desk.check()
        check(done.wait(timeout:.now()+60) == .success,"nach der Prüfung ist kein Stapel mehr offen")
        guardian.lock()
        check(last.items.count == 45 && last.more == 0 && last.items.allSatisfy { $0.checkedAt != nil },"alle 45 Stapel geprüft und sichtbar: \(last.items.count), \(last.more)")
        check(last.items.first?.id == "zwischen","Zwischenstände stehen nach ihrer Größe")
        guardian.unlock()
        let front = try StackReport.read(db,AgentRequest(),archive:archive).data["items"] as? [JSONObject]
        check(front?.first?["id"] as? String == "zwischen","auch für Agenten zuerst")
        let restoredIndex = try fixtureIndex(archive,list,at:now)
        try archive.save(restoredIndex)

        // A proof chosen by hand never reaches an agent.
        try archive.save(StackChecks(scanAt:now,items:[StackCheck(package(list[0],keep:3,proof:.chosen))],generation:restoredIndex.generation))
        check(StackReport.brief(archive).readyCount == 0,"Auswahl von Hand bleibt in der App")
        do { _ = try StackReport.ask(db,AgentRequest(id:package(list[0],keep:3,proof:.chosen).id),archive:archive,source:"MCP",now:now,commit:{ true }); check(false,"chosen vorgelegt") }
        catch { check((error as? AgentError)?.code == "stale" && StackWish.read(archive,now:now) == nil,"chosen abgelehnt") }
        // Without the running app nothing is offered.
        let current = confirmed(list[0],archive)
        try archive.save(StackChecks(scanAt:now,items:[current],generation:restoredIndex.generation))
        do { _ = try StackReport.ask(db,AgentRequest(id:current.packageID),archive:archive,source:"MCP",now:now,commit:{ true }); check(false,"ohne App vorgelegt") }
        catch { check((error as? AgentError)?.code == "app_unavailable","ohne App kein Vorschlag") }
        try generationTests(archive,db,Array(list.prefix(2)))
        try proofTests(archive,db)
        try vetoes(archive,readablePath(ProcessInfo.processInfo.environment["DISKMOTH_WURZEL"]!))
        print(failed == 0 ? "Stapel: Regeln, Zeitleiste, Dialog und Agentenwege OK":"\(failed) Fehler")
        exit(failed == 0 ? 0:1)
    }
}
