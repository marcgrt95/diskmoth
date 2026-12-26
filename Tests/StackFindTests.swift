import Foundation

/// What the finder derives from a scan and its history: growth, names, simulators, checkpoints and origin.
@main
struct StackFindTests {
    static var failed = 0, passed = 0
    static func check(_ ok: Bool,_ name: String) { if ok { passed += 1 } else { failed += 1; print("FEHLER",name) } }

    static func main() throws {
        guard let location = Archive.testLocation, location.path.hasPrefix("/private/tmp/diskmoth-stapel.") else { fatalError("own fixture required") }
        let archive = try Archive(), db = try AgentStore(archive.folder,write:true), day = 86_400, now = epoch()

        // Growth: the message comes when five GB were added within seven days, and only as long as that is true.
        func point(_ d: Int,_ g: Int) -> StackIndex.Point { .init(at:now+d*day,bytes:Int64(g)*gb) }
        let slow = (0...30).map { point($0,$0/2) }
        check(StackIndex.episode(slow) == nil,"langsames Wachstum meldet nichts")
        let jump = [point(0,1),point(3,2),point(5,6),point(6,7),point(7,9)]
        check(StackIndex.episode(jump) == point(5,6),"Meldung beim ersten Scan über der Schwelle")
        check(StackIndex.episode(jump+[point(20,9)]) == nil,"ruhiger Stapel meldet nicht weiter")
        check(StackIndex.episode([point(0,1),point(1,7),point(9,7),point(12,14)]) == point(12,14),"neue Phase, neues Datum")
        check(StackIndex.base([point(0,3)],at:now) == nil,"ein einziger Scan kennt kein Wachstum")
        let many = (0..<2000).map { StackIndex.Point(at:now+$0*600,bytes:Int64($0)) }
        check(StackIndex.thin(many).count < 70 && StackIndex.thin(many).last == many.last,"Verlauf bleibt kurz")

        // Name forms.
        for (a,b,same) in [("Entwurf-3365093ad35e","Entwurf-cd072cd89f62",true),("lauf-1","lauf-12",true),("2026-12-01 Export","2026-12-22 Export",true),
                           ("Kunde Berg","Kunde Tal",false),("review-a","review-b",false),("Decade","Facade",false),
                           ("a951bd79-0c1e-4f3a-9a53-1f0c2f5e7a11","d487ab6f-aaaa-4bbb-8ccc-0123456789ab",true)] {
            check((NameForm.text(a) == NameForm.text(b)) == same,"Namensform \(a) / \(b)")
        }

        // Stacks out of arrivals.
        func member(_ path: String,_ d: Int,_ mb: Int64) -> Stack.Member { .init(path:path,bytes:mb*mib,files:3,born:now-d*day,changed:now-d*day,folder:true) }
        func pile(_ path: String,_ n: Int) -> StackCollector.Pile {
            .init(path:path,members:(0..<n).map { member(path+"/p\($0)",$0,100) },count:n,bytes:Int64(n)*100*mib,restingBytes:Int64(n-1)*100*mib,restingCount:n-1,days:nil)
        }
        let home = scanRoot, device = home+"/Library/Developer/CoreSimulator/Devices/ABC"
        try FileManager.default.createDirectory(atPath:device,withIntermediateDirectories:true)
        (["name":"iPhone Probe"] as NSDictionary).write(toFile:device+"/device.plist",atomically:true)
        let store = home+"/Documents/orbit/.git"
        try FileManager.default.createDirectory(atPath:store+"/"+StackIndex.checkpointRefs,withIntermediateDirectories:true)
        var found = StackCollector.Result()
        found.piles = [pile(home+"/Werk/ablage",6),pile(home+"/Werk/ablage/p1/innen",4),pile(device+"/data/Containers/Bundle/Application",5),
                       pile(device+"/data/Library/Caches",9)]
        found.stores = [.init(path:store,bytes:3*gb,files:9,born:now-day,changed:now),.init(path:home+"/Documents/ruhig/.git",bytes:3*gb,files:9,born:now-day,changed:now)]
        var scan = Scan(from:now-60,at:now,day:0,visible:0,newBytes:0,files:0,directories:0,deniedCount:0,vanished:0,denied:[],entries:[],groups:[])
        check(StackIndex.build(scan,archive:archive) == nil,"ohne Vollscan kein neuer Index")
        scan.arrivals = found
        scan.system = SystemReading(volumes:[.init(id:"d1",name:"Daten",role:"Data",bytes:9*gb)])
        guard let index = StackIndex.build(scan,archive:archive) else { return check(false,"Index") }
        check(index.stacks.count == 3,"innerer Stapel und Systemordner des Simulators zählen nicht: \(index.stacks.map(\.title))")
        check(index.stacks.contains { $0.sign == .simulator && $0.title.contains("iPhone Probe") },"Simulator trägt seinen Namen")
        check(index.stacks.filter { $0.sign == .checkpoint }.map(\.place) == [home+"/Documents/orbit"],"Git-Speicher nur mit Zwischenständen")
        check(index.unseen == 9*gb,"unerklärter Rest")
        try archive.save(index)
        check(archive.stacks()?.stacks == index.stacks,"Index überlebt das Speichern")
        // One product in several places follows the same rules as a folder.
        func copies(_ born: [Int]) -> Stack? {
            var other = StackCollector.Result()
            other.bundles = born.enumerated().map { i,at in
                let app = home+"/Ort \(i)/Kompass.app"
                try? FileManager.default.createDirectory(atPath:app+"/Contents",withIntermediateDirectories:true)
                (["CFBundleIdentifier":"test.beispiel.kompass","CFBundleName":"Kompass","CFBundleExecutable":"Kompass"] as NSDictionary).write(toFile:app+"/Contents/Info.plist",atomically:true)
                return .init(path:app,bytes:200*mib,files:5,born:at,changed:at+60)
            }
            var one = scan; one.arrivals = other
            return StackIndex.build(one,archive:archive)?.stacks.first
        }
        check(copies([now-day,now-day+20,now-day+40,now-day+60]) == nil,"vier Fassungen auf einmal sind kein Stapel")
        check(copies([now-5*day,now-2*day]) == nil,"zwei Fassungen sind kein Stapel")
        let spread = copies([now-9*day,now-6*day,now-3*day,now-day])
        check(spread?.restingBytes == 600*mib && spread?.restingCount == 3,"was ruht, zählt ohne die neueste: \(spread?.restingBytes ?? -1)")
        // The next scan continues the curve instead of reading the history again.
        var next = scan
        next.at = now+day
        next.arrivals!.piles[0] = .init(path:found.piles[0].path,members:found.piles[0].members,count:6,bytes:9*gb,restingBytes:8*gb,restingCount:5,days:nil)
        let later = StackIndex.build(next,archive:archive,previous:index)!, grown = later.stacks.first { $0.place == home+"/Werk/ablage" }!
        check(later.curves[grown.id]?.count == 2 && grown.alarmAt == next.at && grown.bytes-(grown.weekAgo ?? 0) > 8*gb,"Wachstum über zwei Scans")

        // A store that a program sorts by checksum is no stack, and neither are the folders inside. Counters are.
        func child(_ name: String,_ i: Int) -> StackCollector.Child {
            let id = NameForm.hash(name)
            return .init(name:name,bytes:40*mib,files:4,born:now-(40-i)*day,changed:now-(40-i)*day+60,folder:true,repo:false,form:id.form,lead:id.lead,shape:[1,2])
        }
        func collect(_ path: String,_ names: [String],inner: Bool = false) -> [String] {
            let c = StackCollector(home:home)
            func folder(_ names: [String]) -> StackCollector.Folder {
                var f = StackCollector.Folder(); f.own = true; f.children = names.enumerated().map { child($1,$0) }; return f
            }
            if inner { _ = c.close(folder((0..<12).map { "lauf-\($0)" }),path:path+"/0a",bytes:12*40*mib) }
            _ = c.close(folder(names),path:path,bytes:Int64(names.count)*40*mib)
            return c.result.piles.map(\.path)
        }
        let codes = (0..<32).map { String(format:"%02x",$0*8+$0%8) }
        check(collect(home+"/Werk/speicher",codes,inner:true).isEmpty,"Ordner 00 bis ff samt Inhalt")
        check(collect(home+"/Werk/laeufe",(1...24).map { String(format:"%02d",$0) },inner:true).count == 2,"gezählte Ordner bleiben ein Stapel")
        check(collect(home+"/Library/Application Support/MobileSync/Backup",(0..<9).map { "00008110-00\(1000+$0)" }).isEmpty,"Geräte-Backup")
        check(index.rules == StackIndex.rules,"Index nennt seine Regeln")

        // Names: a worktree is not its project, and no two stacks share a title.
        let main = home+"/Documents/Code-Projekte/werkbank/review", tree = home+"/Worktrees/werkbank/licht-pruefung/review"
        check(StackIndex.title(main) == "„review“ in werkbank" && StackIndex.title(tree) == "„review“ in werkbank/licht-pruefung","Worktree im Titel: "+StackIndex.title(tree))
        check(StackIndex.title(home+"/.codex/worktrees/a1b2/werkbank/review") == "„review“ in werkbank/a1b2","Worktree von Codex")
        let long = StackIndex.title(home+"/Worktrees/"+String(repeating:"langername",count:4)+"/"+String(repeating:"zweig",count:9)+"/"+String(repeating:"pruefung",count:6))
        check(long.count <= 48 && long.contains("…“ in ") && long.contains("…/"),"langer Worktree: "+long)
        func named(_ title: String,_ place: String,_ product: String? = nil) -> Stack {
            var s = Stack(id:StackIndex.id(product == nil ? .pile:.product,product ?? place),sign:product == nil ? .pile:.product,title:title,place:place,members:[],count:0,bytes:0,restingBytes:0,restingCount:0,days:[])
            s.product = product
            return s
        }
        func titles(_ list: [Stack]) -> [String] {
            let new = StackIndex.distinct(list)
            check(Set(new.map(\.title)).count == list.count && new.allSatisfy { $0.title.count <= 48 },"eindeutig und kurz: \(new.map(\.title))")
            check(new.map(\.id) == list.map(\.id),"Kennung und Reihenfolge bleiben")
            return new.map(\.title)
        }
        check(titles([named("„aus“ in bau","/a/nord/bau/aus"),named("„aus“ in bau","/a/sued/bau/aus"),named("frei","/x")]) == ["„aus“ in bau · nord","„aus“ in bau · sued","frei"],"nächster Ordner unterscheidet")
        check(titles([named("Orbit in 5 Fassungen","/a","de.muster.orbit"),named("Orbit in 5 Fassungen","/a","de.muster.orbit.probe")]).allSatisfy { $0.hasPrefix("Orbit in 5 Fassungen · ") },"gleicher Name, andere Kennung")
        let far = "/a/"+String(repeating:"x",count:30), wide = "„"+String(repeating:"w",count:26)+"“ in "+String(repeating:"p",count:16)
        check(titles([named(wide,far+"1/b"),named(wide,far+"2/b")]).allSatisfy { $0.contains("…") && $0.filter { $0 == "„" }.count == $0.filter { $0 == "“" }.count },"gekürzte Namen treffen sich nicht")
        _ = titles([named("A","/p/q"),named("A","/p/q/r"),named("A","/q/p/r"),named("A · q","/z")])
        let twins = StackCollector.Result(piles:[pile(main,8),pile(tree,8)])
        scan.arrivals = twins
        check(Set(StackIndex.build(scan,archive:archive)?.stacks.map(\.title) ?? []) == ["„review“ in werkbank","„review“ in werkbank/licht-pruefung"],"Hauptprojekt und Worktree im Index")

        // Origin: only a clear majority, only inside the task's folder and only while it ran.
        let place = home+"/Documents/orbit"
        let stack = Stack(id:"p_x",sign:.pile,title:"x",place:place+"/review",members:(0..<8).map { member(place+"/review/p\($0)",$0,500) },
                          count:8,bytes:1,restingBytes:0,restingCount:0,days:[])
        check(try StackOrigin.read(stack,db:db,now:now) == nil,"ohne Aufgaben keine Aussage")
        func task(_ id: String,_ client: String,_ root: String,_ from: Int,_ to: Int) throws {
            try db.run("INSERT INTO sessions(id,requestID,client,state,startedAt,heartbeatAt,endedAt,ownerDigest,revision) VALUES(?,?,?,'succeeded',?,?,?,'x',1)",
                       [id,id,client,String(from),String(to),String(to)])
            let columns = try db.rows("SELECT name,\"notnull\" FROM pragma_table_info('session_roots')")
            let needed = columns.filter { $0[1] == "1" && !["sessionID","canonicalPath"].contains($0[0]) }.map { $0[0] }
            try db.run("INSERT INTO session_roots(\((["sessionID","canonicalPath"]+needed).joined(separator:","))) VALUES(\((["?","?"]+needed.map { _ in "'x'" }).joined(separator:",")))",[id,root])
        }
        for d in 0..<5 { try task("s\(d)","codex",place,now-d*day-600,now-d*day+600) }
        try task("fremd","claude",home+"/Documents/anderswo",now-9*day,now)
        let origin = try StackOrigin.read(stack,db:db,now:now)
        check(origin == StackOrigin(client:"codex",tasks:5,count:5,of:8,bytes:5*500*mib),"fünf von acht Paketen während Codex: \(String(describing:origin))")
        // A second client in the same folder at the same time makes the answer uncertain.
        try task("zwei","claude",place,now-9*day,now)
        check(try StackOrigin.read(stack,db:db,now:now) == nil,"zwei Programme zugleich, keine Aussage")

        print(failed == 0 ? "\(passed) Prüfungen bestanden.":"\(failed) von \(passed+failed) fehlgeschlagen.")
        exit(failed == 0 ? 0:1)
    }
}
