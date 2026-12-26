import Foundation

/// Attacks on the proofs. Every case builds a small stack and names one package whose loss would hurt.
/// The judge must not offer it. Controls show that the same stack without the trap is offered.
@main
struct StackJudgeTests {
    static let pile = scanRoot+"/Documents/ChatGPT/orbit"
    static var archive: Archive!
    static var db: AgentStore!
    static let start = epoch()-40*86_400
    static var open = [String](), count = 0

    static func fail(_ text: String,_ line: Int = #line) -> Never {
        FileHandle.standardError.write(Data("StackJudgeTests:\(line) \(text)\n".utf8)); exit(1)
    }
    static func expect(_ value: Bool,_ text: String = "",_ line: Int = #line) { if !value { fail(text,line) } }
    static func shell(_ program: String,_ arguments: [String],in folder: String? = nil) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath:program); p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        if let folder { p.currentDirectoryURL = URL(fileURLWithPath:folder) }
        do { try p.run() } catch { fail(program) }
        p.waitUntilExit()
        expect(p.terminationStatus == 0,"\(program) \(arguments)")
    }
    static func put(_ path: String,_ data: Data) {
        do {
            try FileManager.default.createDirectory(atPath:(path as NSString).deletingLastPathComponent,withIntermediateDirectories:true)
            try data.write(to:URL(fileURLWithPath:path))
        } catch { fail("\(error)") }
    }
    static func put(_ path: String,_ text: String) { put(path,Data(text.utf8)) }
    static func date(_ path: String,_ at: Int) {
        var times = [timespec(tv_sec:at,tv_nsec:0),timespec(tv_sec:at,tv_nsec:0)]
        expect(utimensat(AT_FDCWD,path,&times,AT_SYMLINK_NOFOLLOW) == 0,path)
    }
    /// The first bytes of a program for Apple silicon.
    static let compiled: [UInt8] = [0xcf,0xfa,0xed,0xfe,0x0c,0,0,1,0,0,0,0,2,0,0,0]
    static func crc(_ d: Data) -> UInt32 { d.withUnsafeBytes { sp_crc(0,$0.baseAddress,$0.count) } }
    /// Other content of the same length with the same checksum. Four bytes at the end are enough for that.
    static func forged(_ like: Data,_ start: Data) -> Data {
        func end(_ x: UInt32) -> Data { start.prefix(like.count-4)+withUnsafeBytes(of:x) { Data($0) } }
        let base = crc(end(0)); var rows = (0..<32).map { (crc(end(1<<$0))^base,UInt32(1)<<$0) }, want = crc(like)^base, answer: UInt32 = 0
        for bit in 0..<32 {
            guard let i = rows.firstIndex(where:{ $0.0>>bit & 1 == 1 }) else { continue }
            let row = rows.remove(at:i)
            for j in rows.indices where rows[j].0>>bit & 1 == 1 { rows[j].0 ^= row.0; rows[j].1 ^= row.1 }
            if want>>bit & 1 == 1 { want ^= row.0; answer ^= row.1 }
        }
        let result = end(answer)
        expect(result.count == like.count && result != like && crc(result) == crc(like),"forged checksum")
        return result
    }
    static let programs = ["1","2","3"].map { ProcessInfo.processInfo.environment["PROBE_"+$0]! }

    /// Run `k` leaves one app. Later runs are newer in every date. `code` selects one of two real programs.
    @discardableResult
    static func app(_ folder: String,_ k: Int,code: Int = 0,version: String? = nil,sign: Bool = true,files: [String:String] = [:],
                    name: String = "Orbit.app",at: Int? = nil,change: (String) -> Void = { _ in }) -> String {
        let app = folder+"/\(name)", when = at ?? start+k*3600
        put(app+"/Contents/Info.plist","""
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.orbit</string>
            <key>CFBundleExecutable</key><string>Orbit</string><key>CFBundlePackageType</key><string>APPL</string>
            <key>CFBundleVersion</key><string>\(version ?? String(k))</string></dict></plist>
            """)
        put(app+"/Contents/MacOS/Orbit",(try? Data(contentsOf:URL(fileURLWithPath:programs[code]))) ?? Data())
        chmod(app+"/Contents/MacOS/Orbit",0o755)
        for (path,text) in files { put(app+"/Contents/Resources/"+path,text) }
        change(app)
        if sign { shell("/usr/bin/codesign",["--force","--sign","-",app]) }
        date(app+"/Contents/MacOS/Orbit",when); date(app,when)
        return app
    }
    static func stack(_ place: String) -> Stack {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath:place)) ?? []).sorted(by:>)
        let members = names.map { n -> Stack.Member in
            var st = stat(); lstat(place+"/"+n,&st)
            return .init(path:place+"/"+n,bytes:1,files:1,born:st.st_birthtimespec.tv_sec,changed:st.st_mtimespec.tv_sec,folder:st.st_mode & S_IFMT == S_IFDIR)
        }
        return Stack(id:"st_"+digest([place]),sign:.pile,title:"orbit",place:place,members:members,count:members.count,bytes:1,restingBytes:0,restingCount:0,days:[])
    }
    static func offered(_ place: String,_ keep: Int = 1) -> StackPackage {
        do {
            let judge = StackJudge(StorageService(archive:archive).view(),db:db)
            guard let p = try judge.packages(for:stack(place),keeps:[keep])[keep] else { fail("no package") }
            // What the judge offers has to pass its own second look as well.
            let again = judge.verifier(p)
            expect(p.units.allSatisfy(again),"verifier rejects an untouched unit in \(place)")
            return p
        } catch { fail("\(error)") }
    }
    /// The unit has to be offered. Without this an attack could pass because the fixture was refused as a whole.
    static func control(_ name: String,_ proof: StackProof,_ place: String,_ path: String,_ line: Int = #line) {
        let p = offered(place)
        expect(p.units.first { $0.path == path }?.proof == proof,"\(name): \(p.units.map { ($0.path,$0.proof) }) \(p.held)",line)
        print("  Kontrolle ·",name,"· angeboten als",proof.rawValue)
    }
    static func attack(_ name: String,_ place: String,_ path: String,keep: Int = 1) {
        count += 1
        let p = offered(place,keep)
        if let unit = p.units.first(where:{ $0.path == path }) {
            open.append(name)
            print("  OFFEN ·",name,"· würde gelöscht als",unit.proof.rawValue)
        } else { print("  hält ·",name) }
    }

    static func main() throws {
        guard let location = Archive.testLocation, location.path.hasPrefix("/private/tmp/diskmoth-stapel."),
              scanRoot.hasPrefix("/private/tmp/diskmoth-stapel.") else { fatalError("own fixture required") }
        archive = try Archive()
        db = try AgentStore(archive.folder,write:true)
        var number = 0
        func place() -> String { number += 1; return pile+"/fall-\(number)" }
        func lauf(_ p: String,_ k: Int) -> String { p+"/lauf-\(k)" }

        var p = place()
        var old = app(lauf(p,1),1,files:["a.json":"eins"])
        app(lauf(p,2),2,code:1,files:["a.json":"eins"])
        control("älterer Build mit gültiger Signatur",.superseded,p,old)
        p = place()
        old = app(lauf(p,1),1,version:"7",files:["a.json":"eins"],at:start)
        shell("/usr/bin/ditto",[old,lauf(p,2)+"/Orbit.app"])
        control("exakte Kopie",.copy,p,old)

        // 1. Content that exists only in the older build.
        p = place()
        old = app(lauf(p,1),1,files:["Notiz 1.md":"nur hier"]); app(lauf(p,2),2,code:1,files:["Notiz 2.md":"anders"])
        attack("Dokument mit gleicher Namensform",p,old)
        p = place()
        old = app(lauf(p,1),1,files:["spielstand-1.json":"40 Stunden"]); app(lauf(p,2),2,code:1,files:["spielstand-2.json":"leer"])
        attack("Datendatei mit gleicher Namensform",p,old)
        for (kind,file) in [("Bild","titel.png"),("Vektorgrafik","karte.svg"),("3D-Modell","figur.glb"),("Skript","werkzeug.py"),("Einstellungen","level.json")] {
            p = place()
            old = app(lauf(p,1),1,files:[file:"von Hand"]); app(lauf(p,2),2,code:1,files:[file:"neu erzeugt"])
            attack("\(kind) weicht ab, danach neu signiert",p,old)
        }

        // 2. What a comparison of bytes does not see.
        func marked(_ name: String,_ attribute: String,_ value: String,root: Bool) {
            let p = place(), old = app(lauf(p,1),1,version:"7",files:["a.json":"eins"],at:start)
            shell("/usr/bin/ditto",[old,lauf(p,2)+"/Orbit.app"])
            let target = root ? old:old+"/Contents/Resources/a.json"
            expect(setxattr(target,attribute,value,value.utf8.count,0,0) == 0)
            attack(name,p,old)
        }
        marked("Finder-Kommentar an der App","com.apple.metadata:kMDItemFinderComment","Diese Fassung läuft beim Kunden",root:true)
        marked("Attribut mit Inhalt an einer Datei","com.example.notizen","nur hier",root:false)
        p = place()
        old = app(lauf(p,1),1,version:"7",at:start)
        shell("/usr/bin/ditto",[old,lauf(p,2)+"/Orbit.app"])
        put(old+"/Notiz.txt","neben Contents")
        attack("Datei neben Contents",p,old)

        // 3. The newer build is no replacement.
        p = place()
        old = app(lauf(p,1),1)
        app(lauf(p,2),2,code:1) { _ in }
        put(lauf(p,2)+"/Orbit.app/Contents/MacOS/Orbit",Data()); date(lauf(p,2)+"/Orbit.app/Contents/MacOS/Orbit",start+7200)
        attack("neuere Fassung hat ein leeres Programm",p,old)
        p = place()
        old = app(lauf(p,1),1,files:["daten.pck":"alles"]); app(lauf(p,2),2,code:1,files:["daten.pck":"alles"])
        put(lauf(p,2)+"/Orbit.app/Contents/Resources/daten.pck","")
        attack("neuere Fassung ist abgeschnitten, Signatur ungültig",p,old)
        p = place()
        old = app(lauf(p,5),5,version:"5",files:["a.json":"eins"])
        app(lauf(p,6),6,code:1,version:"2",files:["a.json":"eins"])
        attack("jüngeres Datum, aber niedrigere Version",p,old)
        p = place()
        old = app(p+"/Release",1); app(p+"/Debug",2,code:1)
        attack("Release neben jüngerem Debug mit gleicher Kennung",p,old)

        // Two variants of one product in every run, under names no list knows.
        p = place()
        old = app(lauf(p,1)+"/nord",1); app(lauf(p,1)+"/sued",2,code:1)
        for k in 2...3 { app(lauf(p,k)+"/sued",k*2,code:1) }
        app(lauf(p,4)+"/nord",1,at:start-9*3600)
        attack("letzte Variante „nord“ neben jüngeren „sued“",p,old)
        // Runs with a random folder inside are versions, not variants.
        p = place()
        old = app(lauf(p,1)+"/pruefung/app-q_f28zrw",1); app(lauf(p,1)+"/pruefung/app-wyov_ii0",2,code:1); app(lauf(p,2)+"/pruefung/app-k2_plmz0",3)
        control("Zufallsname im Lauf trennt nicht",.superseded,p,old)

        // 4. Somebody else refers to the old build.
        p = place()
        old = app(lauf(p,1),1); app(lauf(p,2),2,code:1)
        put(p+"/vergleich.sh","#!/bin/sh\nopen \"$(dirname \"$0\")/lauf-1/Orbit.app\"\n")
        attack("Skript im Stapel nennt die Fassung",p,old)
        p = place()
        old = app(lauf(p,1),1); app(lauf(p,2),2,code:1)
        expect(symlink("lauf-1",p+"/aktuell") == 0)
        attack("Verknüpfung zeigt auf den ganzen Lauf",p,old)
        p = place()
        old = app(lauf(p,1),1); app(lauf(p,2),2,code:1)
        let mark = try URL(fileURLWithPath:old).bookmarkData(options:.suitableForBookmarkFile)
        try URL.writeBookmarkData(mark,to:URL(fileURLWithPath:p+"/Aktuelle Fassung"))
        attack("Finder-Alias zeigt auf die Fassung",p,old)

        // 5. The archive beside it.
        func zipped(_ name: String,_ change: (String,String) -> Void,_ check: (String,String) -> Void) {
            let p = place(), old = app(lauf(p,1),1,files:["einzeln.txt":"nur hier","ballast.bin":String(repeating:"x",count:10)])
            var noise = Data(count:2*Int(mib)); noise.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!,$0.count) }
            put(old+"/Contents/Resources/ballast.bin",noise); shell("/usr/bin/codesign",["--force","--sign","-",old])
            // Signing again renews the dates, and the newest build always stays.
            date(old+"/Contents/MacOS/Orbit",start+3600); date(old,start+3600)
            app(lauf(p,2),2,code:1)
            shell("/usr/bin/zip",["-q","-r","-y","Orbit.zip","Orbit.app"],in:lauf(p,1))
            change(old,lauf(p,1)+"/Orbit.zip")
            check(p,old)
        }
        zipped("ZIP",{ _,_ in }) { control("App steckt vollständig im ZIP daneben",.archived,$0,$1) }
        zipped("Attribut",{ app,_ in expect(setxattr(app+"/Contents/Resources/einzeln.txt","com.example.notizen","nur hier",8,0,0) == 0) }) {
            attack("ZIP enthält das Attribut einer Datei nicht",$0,$1)
        }
        func python(_ zip: String,_ code: String) { shell("/usr/bin/python3",["-c","import sys,zipfile,struct\np=sys.argv[1]\n"+code,zip]) }
        zipped("Groß",{ _,zip in python(zip,"""
            z=zipfile.ZipFile(p,'a'); i=zipfile.ZipInfo('Orbit.app/Contents/Resources/EINZELN.txt'); i.create_system=3; i.external_attr=0o100644<<16
            z.writestr(i,'ersetzt'); z.close()
            """) }) { attack("ZIP mit zwei Namen, die sich nur in der Großschreibung unterscheiden",$0,$1) }
        zipped("Kopf",{ _,zip in python(zip,"""
            z=zipfile.ZipFile(p); o=z.getinfo('Orbit.app/Contents/Resources/einzeln.txt').header_offset; z.close()
            f=open(p,'r+b'); f.seek(o+30); n=b'Orbit.app/Contents/Resources/einzeln.txt'; f.write(n.replace(b'einzeln',b'geheim!')); f.close()
            """) }) { attack("ZIP nennt die Datei im lokalen Kopf anders",$0,$1) }
        zipped("Doppelt",{ _,zip in python(zip,"""
            import warnings; warnings.simplefilter('ignore')
            z=zipfile.ZipFile(p,'a'); i=zipfile.ZipInfo('Orbit.app/Contents/Resources/einzeln.txt'); i.create_system=3; i.external_attr=0o100644<<16
            z.writestr(i,'ersetzt'); z.close()
            """) }) { attack("ZIP mit doppeltem Eintrag",$0,$1) }
        zipped("Unicode",{ _,zip in python(zip,"""
            z=zipfile.ZipFile(p,'a')
            for n in ('u\\u0308','\\u00fc'):
                i=zipfile.ZipInfo('Orbit.app/Contents/Resources/'+n+'.txt'); i.create_system=3; i.external_attr=0o100644<<16; z.writestr(i,n)
            z.close()
            """) }) { attack("ZIP mit zwei Unicode-Formen eines Namens",$0,$1) }

        zipped("Prüfsumme",{ app,_ in
            let file = app+"/Contents/Resources/einzeln.txt"
            put(file,forged(Data("nur hier".utf8),Data("andr".utf8)))
        }) { attack("Datei und Eintrag im ZIP haben nur dieselbe CRC32",$0,$1) }
        zipped("Ordner",{ _,zip in
            unlink(zip); shell("/usr/bin/zip",["-q","-r","-y","-D","Orbit.zip","Orbit.app"],in:(zip as NSString).deletingLastPathComponent)
        }) { attack("ZIP kennt die Rechte der Ordner nicht",$0,$1) }
        zipped("Rechte",{ app,_ in chmod(app+"/Contents/Resources",0o700) }) { attack("Ordner hat andere Rechte als im ZIP",$0,$1) }
        zipped("Wurzel",{ app,_ in chmod(app,0o700) }) { attack("App-Ordner hat andere Rechte als im ZIP",$0,$1) }
        zipped("Zusatz",{ _,zip in python(zip,"""
            z=zipfile.ZipFile(p,'a'); z.writestr('beilage.txt','unversehrt'); o=z.getinfo('beilage.txt').header_offset; z.close()
            f=open(p,'r+b'); f.seek(o+30+len('beilage.txt')); f.write(b'X'); f.close()
            """) }) { attack("ZIP mit einem beschädigten weiteren Eintrag",$0,$1) }

        // 6. Temporary leftovers.
        let temp = scanRoot+"/Library/Containers/com.example.editor/Data/tmp"
        for k in 1...4 {
            put(temp+"/export-\(k)/teil.bin",Data(compiled))
            if k == 1 { put(temp+"/export-1/Aufnahme.mov","einzige Aufnahme") }
            for f in ["/export-\(k)/teil.bin","/export-\(k)"] { date(temp+f,start+k*3600) }
        }
        control("Rest im Temp-Ordner",.temporary,temp,temp+"/export-2")
        attack("Rest im Temp-Ordner enthält eine Aufnahme",temp,temp+"/export-1")

        // Other programs clean up their own leftovers at any time, also between two steps of one look.
        var moment = 0, calls = 0
        repeat {
            moment += 1; calls = 0
            let gone = temp+"/export-2"
            put(gone+"/teil.bin",Data(compiled))
            for f in [gone+"/teil.bin",gone] { date(f,start+2*3600) }
            let judge = StackJudge(StorageService(archive:archive).view(),db:db,cancelled:{
                calls += 1
                if calls == moment { try? FileManager.default.removeItem(atPath:gone) }
                return false
            })
            // Refusing the whole look is fine, the desk asks again. Only a crash is not.
            do { _ = try judge.packages(for:stack(temp),keeps:[1,2]) }
            catch let error as AgentError { expect(["changed","unreadable"].contains(error.code),"\(error)") }
        } while calls >= moment
        expect(moment > 10,"only \(moment) moments")
        print("  Kontrolle · Rest verschwindet während der Prüfung ·",moment-1,"Zeitpunkte")

        // Second round. Only one thing is wrong in each case, everything else would be offered.
        func pair(_ name: String,_ inner: String = "",_ trap: (String,String) -> Void) {
            let p = place(), base = p+inner, old = app(lauf(base,1),1,files:["a.json":"eins"])
            app(lauf(base,2),2,code:1,files:["a.json":"eins"])
            trap(p,old)
            attack(name,base,old)
        }

        // 7. Somebody else refers to the old build, in ways people and tools really use.
        pair("Link zeigt auf den Ordner des Laufs") { p,_ in expect(symlink("lauf-1",p+"/aktuell") == 0) }
        pair("Link im Projektstamm, Stapel liegt zwei Ordner tiefer","/build/laeufe") { p,old in expect(symlink(old,pile+"/Orbit zeigen") == 0) }
        unlink(pile+"/Orbit zeigen")
        pair("Link im Ordner Programme") { _,old in
            put(scanRoot+"/Applications/.leer",""); expect(symlink(old,scanRoot+"/Applications/Orbit.app") == 0)
        }
        pair("Startauftrag in LaunchAgents ruft das Programm auf") { _,old in
            put(scanRoot+"/Library/LaunchAgents/com.example.orbit.plist","<plist><dict><key>Program</key><string>\(old)/Contents/MacOS/Orbit</string></dict></plist>")
        }
        pair("Notiz im Stapel: lauf-1 läuft beim Kunden") { p,_ in put(p+"/LIESMICH.md","lauf-1 läuft beim Kunden, nicht löschen.\n") }
        pair("Übersichtsseite verlinkt die Fassung") { p,_ in put(p+"/index.html","<a href=\"lauf-1/Orbit.app\">Abnahme</a>") }
        pair("Startkonfiguration in .vscode","/build/laeufe") { p,old in put(pile+"/.vscode/launch.json","{\"program\":\"\(old)\"}") }
        unlink(pile+"/.vscode/launch.json")
        pair("Skript im Unterordner tools") { p,_ in put(p+"/tools/zeigen.sh","open ../lauf-1/Orbit.app\n") }
        pair("Skript mit anderer Großschreibung") { p,_ in put(p+"/zeigen.sh","open Lauf-1/Orbit.app\n") }
        do {
            let p = place(), old = app(p+"/lauf 1",1); app(p+"/lauf 2",2,code:1)
            put(p+"/zeigen.sh","open lauf\\ 1/Orbit.app\n")
            attack("Skript maskiert das Leerzeichen",p,old)
        }

        // 8. The newer build does not do what the older one did.
        do {
            let p = place(), old = app(lauf(p,1),1,code:2); app(lauf(p,2),2)
            attack("nur die ältere Fassung läuft auch auf Intel",p,old)
        }
        pair("Programm der neueren Fassung ist nicht ausführbar") { p,_ in chmod(lauf(p,2)+"/Orbit.app/Contents/MacOS/Orbit",0o644) }
        do {
            let p = place(), level = String(repeating:"Ebene ",count:200_000)
            let old = app(lauf(p,1),1,files:["spiel.pck":"GDPC"+level]); app(lauf(p,2),2,code:1,files:["spiel.pck":"GDPC"])
            attack("Spielpaket der neueren Fassung ist fast leer",p,old)
        }
        do {
            let p = place(), old = app(lauf(p,1),1,files:["Vorlage/Contents/Info.plist":"von Hand"])
            app(lauf(p,2),2,code:1,files:["Vorlage/Contents/Info.plist":"leer"])
            attack("Vorlage namens Contents/Info.plist in den Ressourcen",p,old)
        }

        // 9. The number that stays. A shell like Electron or Godot is copied with its date, only the package differs.
        do {
            let p = place(); var apps = [String]()
            for k in 1...4 {
                let a = app(lauf(p,k),k,version:"1",files:["spiel.pck":"GDPC Fassung \(k)"]); apps.append(a)
                Self.date(a+"/Contents/MacOS/Orbit",start); Self.date(a,start+k*3600)
            }
            attack("drei sollen bleiben, alle haben dasselbe Programm",p,apps[2],keep:3)
            attack("drei sollen bleiben, zweite Fassung",p,apps[1],keep:3)
        }

        // 10. Marks inside an archive differ between two archives.
        for same in [true,false] {
            let p = place()
            func pack(_ k: Int,_ code: Int,_ note: String) -> String {
                let a = app(lauf(p,k),k,code:code,version:"1",files:["karte.json":"gleich"]) { a in
                    var noise = Data(count:2*Int(mib)); noise.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!,$0.count) }
                    if let same = try? Data(contentsOf:URL(fileURLWithPath:p+"/lauf-1/ballast")) { noise = same } else { put(p+"/lauf-1/ballast",noise) }
                    put(a+"/Contents/Resources/ballast.json",noise)
                }
                expect(setxattr(a+"/Contents/Resources/karte.json","com.example.notizen",note,note.utf8.count,0,0) == 0)
                shell("/usr/bin/ditto",["-c","-k","--sequesterRsrc","--keepParent",a,lauf(p,k)+"/Orbit.zip"])
                try? FileManager.default.removeItem(atPath:a)
                Self.date(lauf(p,k)+"/Orbit.zip",start+k*3600)
                return lauf(p,k)+"/Orbit.zip"
            }
            let old = pack(1,0,"nur hier"); _ = pack(2,1,same ? "nur hier":"anders")
            if same { control("älteres ZIP mit gleichen Attributen",.superseded,p,old) } else { attack("Attribute im älteren ZIP weichen ab",p,old) }
        }

        // 11. A leftover whose name says nothing about what is inside.
        func leftover(_ name: String,_ file: String,_ data: Data) {
            let temp = scanRoot+"/Library/Containers/com.example.rest\(count)/Data/tmp"
            for k in 1...4 {
                put(temp+"/export-\(k)/teil.bin",Data(compiled))
                if k == 1 { put(temp+"/export-1/"+file,data) }
                Self.date(temp+"/export-\(k)",start+k*3600)
            }
            attack(name,temp,temp+"/export-1")
        }
        leftover("Temp-Rest: Film ohne Endung","aufnahme",Data([0,0,0,0x20])+Data("ftypqt  ".utf8)+Data(count:64))
        leftover("Temp-Rest: Foto mit Endung jpg","foto.jpg",Data([0xff,0xd8,0xff,0xe1])+Data(count:64))
        leftover("Temp-Rest: Datenbank ohne Endung","daten",Data("SQLite format 3\0".utf8)+Data(count:64))
        shell("/usr/bin/zip",["-q",scanRoot+"/doku.zip",scanRoot+"/Documents/ChatGPT/orbit/fall-1/lauf-1/Orbit.app/Contents/Info.plist"])
        leftover("Temp-Rest: ZIP mit unbekanntem Inhalt","paket.zip",try Data(contentsOf:URL(fileURLWithPath:scanRoot+"/doku.zip")))

        // 12. Third round: content that a tool packed, settings of a build, and copies that pretend to be versions.
        do {
            let p = place(), old = app(lauf(p,1),1,files:["Assets.car":"BOMStore Bild von Hand"]); app(lauf(p,2),2,code:1,files:["Assets.car":"BOMStore anderes Bild"])
            attack("Bildkatalog weicht ab",p,old)
        }
        do {
            let p = place()
            func setting(_ value: String) -> (String) -> Void { { a in
                let path = a+"/Contents/Info.plist", text = (try? String(contentsOfFile:path,encoding:.utf8)) ?? ""
                put(path,text.replacingOccurrences(of:"</dict>",with:"<key>OrbitServer</key><string>\(value)</string></dict>"))
            } }
            let old = app(lauf(p,1),1,change:setting("kunde.example.invalid")); app(lauf(p,2),2,code:1,change:setting("test.example.invalid"))
            attack("Einstellung in der Info.plist weicht ab",p,old)
        }
        do {
            // Three copies of the newest build carry new dates. Two versions were promised, so the older one is the second.
            let p = place(), old = app(lauf(p,1),1), new = app(lauf(p,2),2,code:1)
            for k in 3...4 {
                shell("/usr/bin/ditto",[new,lauf(p,k)+"/Orbit.app"])
                Self.date(lauf(p,k)+"/Orbit.app/Contents/MacOS/Orbit",start+k*3600); Self.date(lauf(p,k)+"/Orbit.app",start+k*3600)
            }
            attack("Kopien mit neuem Datum zählen als Fassungen",p,old,keep:2)
            control("Kopie mit neuem Datum",.copy,p,new)
        }
        pair("Symbol im Dock") { _,old in
            let url = URL(fileURLWithPath:old).absoluteString
            let dock = ["persistent-apps":[["tile-data":["file-data":["_CFURLString":url]]]]]
            put(scanRoot+"/Library/Preferences/com.apple.dock.plist",(try? PropertyListSerialization.data(fromPropertyList:dock,format:.binary,options:0)) ?? Data())
        }
        do {
            let p = place(), old = app(p+"/Übergabe 1",1); app(p+"/Übergabe 2",2,code:1)
            put(p+"/seite.html","<a href=\"%C3%9Cbergabe%201/Orbit.app\">Stand</a>")
            attack("Seite verlinkt mit kodierten Zeichen",p,old)
        }
        pair("Skript im Ordner davor nennt den Pfad mit Tilde") { p,old in
            put(p+".sh","open ~"+old.dropFirst(scanRoot.count)+"\n")
        }
        do {
            // A list of all runs is a record. It holds nothing, or a stack with a log could never shrink.
            let p = place(); var apps = [String]()
            for k in 1...9 { apps.append(app(lauf(p,k),k,code:k % 2)) }
            put(p+"/verlauf.md",(1...9).map { "lauf-\($0): bestanden" }.joined(separator:"\n"))
            control("Verzeichnis nennt alle Läufe",.superseded,p,apps[0])
        }
        do {
            // Every run writes down where it worked. That is history, not a use.
            let p = place(), old = app(lauf(p,1),1); app(lauf(p,2),2,code:1)
            put(p+"/lauf-2/checks.json","{\"vorher\":\"lauf-1\",\"ordner\":\"\(p)/lauf-1\"}")
            control("Protokoll eines Laufs nennt einen früheren",.superseded,p,old)
            put(p+"/lauf-2/vergleich.py","basis = '../lauf-1/Orbit.app'\n")
            attack("Skript eines Laufs arbeitet mit einem früheren",p,old)
        }
        leftover("Temp-Rest: Text in einer tmp-Datei","entwurf.tmp",Data("Kapitel 3, noch nirgends gespeichert".utf8))
        leftover("Temp-Rest: unbekanntes Format","sitzung.xyz",Data([7,0,1,9,200,3,0,0]))

        // Third round: what people do in the Finder, and what a build may do besides its code.
        for (name,attribute) in [("Finder-Etikett am Ordner des Laufs","com.apple.metadata:_kMDItemUserTags"),("Finder-Kommentar am Ordner des Laufs","com.apple.metadata:kMDItemFinderComment")] {
            pair(name) { p,_ in
                let value = (try? PropertyListSerialization.data(fromPropertyList:attribute.hasSuffix("Tags") ? ["Wichtig\n6"] as Any:"läuft beim Kunden",format:.binary,options:0)) ?? Data()
                expect(value.withUnsafeBytes { setxattr(lauf(p,1),attribute,$0.baseAddress,value.count,0,0) } == 0)
            }
        }
        pair("Notiz neben der App im Lauf") { p,_ in put(lauf(p,1)+"/Notiz.txt","Diese Fassung läuft beim Kunden.\n") }
        do {
            let p = place(), old = app(p+"/Übergabe 1",1); app(p+"/Übergabe 2",2,code:1)
            put(p+"/seite.html","<p>100 % fertig</p><a href=\"%C3%9Cbergabe%201/Orbit.app\">Stand</a>")
            attack("Seite mit kodiertem Umlaut und einem einzelnen Prozentzeichen",p,old)
        }
        pair("nur die ältere Fassung hat Berechtigungen in der Signatur") { p,old in
            let rights = p+"/rechte.xcent"
            put(rights,"<plist version=\"1.0\"><dict><key>com.apple.security.device.camera</key><true/></dict></plist>")
            shell("/usr/bin/codesign",["--force","--sign","-","--entitlements",rights,old]); unlink(rights)
            Self.date(old+"/Contents/MacOS/Orbit",start+3600); Self.date(old,start+3600)
        }

        // Fourth round: archives whose checksums hold although something is wrong, and leftovers known only by name.
        var noise = Data(count:2*Int(mib)); noise.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!,$0.count) }
        func zips(_ change: @escaping (Int,String) -> Void = { _,_ in },after: (Int,String) -> Void = { _,_ in }) -> (String,String) {
            let p = place()
            for k in 1...2 {
                let a = app(lauf(p,k),k,code:k-1) { a in put(a+"/Contents/Resources/ballast.json",noise); change(k,a) }
                after(k,a)
                shell("/usr/bin/ditto",["-c","-k","--sequesterRsrc","--keepParent",a,lauf(p,k)+"/Orbit.zip"])
                try? FileManager.default.removeItem(atPath:a)
                after(k,lauf(p,k)+"/Orbit.zip")
                Self.date(lauf(p,k)+"/Orbit.zip",start+k*3600)
            }
            return (p,lauf(p,1)+"/Orbit.zip")
        }
        var two = zips()
        control("älteres ZIP neben einem neueren, das heil ist",.superseded,two.0,two.1)
        two = zips(after:{ k,path in
            guard k == 2, path.hasSuffix(".app"), var code = try? Data(contentsOf:URL(fileURLWithPath:path+"/Contents/MacOS/Orbit")) else { return }
            code[code.count/3] ^= 0x55
            put(path+"/Contents/MacOS/Orbit",code); chmod(path+"/Contents/MacOS/Orbit",0o755)
        })
        attack("Programm im neueren ZIP war schon vor dem Packen beschädigt",two.0,two.1)
        two = zips(after:{ k,path in
            if k == 2, path.hasSuffix(".app") { put(path+"/Contents/Info.plist",((try? String(contentsOfFile:path+"/Contents/Info.plist",encoding:.utf8)) ?? "")+"\n") }
        })
        attack("Info.plist im neueren ZIP passt nicht zur Signatur",two.0,two.1)
        let table = Data("Tabelle von Hand, Stand Dezember".utf8), twin = forged(table,Data("Tabelle erzeugt, ohne Inhalt.".utf8))
        two = zips({ k,a in put(a+"/Contents/Resources/tabelle.json",k == 1 ? table:twin) })
        attack("Dateien in zwei ZIPs haben nur dieselbe CRC32",two.0,two.1)
        two = zips(after:{ k,path in
            if k == 1, path.hasSuffix(".zip") { expect(setxattr(path,"com.example.notizen","nur hier",8,0,0) == 0) }
        })
        attack("Attribut am älteren ZIP selbst",two.0,two.1)
        leftover("Temp-Rest: Protokoll von Hand","messung.log",Data("08:00 Puls 71, nach dem Lauf 124\n".utf8))
        leftover("Temp-Rest: unbekannter Inhalt mit technischer Endung","werte.bin",Data([7,0,1,9,200,3,0,0]))
        leftover("Temp-Rest: Sperre mit Text","entwurf.lock",Data("Passwort im Tresor".utf8))

        // Picked by hand: the dialog names what lies nowhere else, freshly compared and not by name.
        do {
            let p = place()
            app(lauf(p,1),1,files:["Notiz.md":"nur dort","karte.dat":"AAAA","gleich.txt":"überall","leer":""])
            app(lauf(p,2),2,files:["karte.dat":"BBBB","unter/anders.txt":"überall"])
            let judge = StackJudge(StorageService(archive:archive).view(),db:db)
            let package = try judge.chosen(stack(p),paths:[lauf(p,1)],keep:1), names = package.unique.map { ($0 as NSString).lastPathComponent }
            let text = StackDialog(package,later:false).text
            expect(names.first == "Notiz.md" && names.contains("karte.dat") && !names.contains("gleich.txt") && names.contains("leer") && package.uniqueCount == names.count,"\(names)")
            expect(text.contains("Notiz.md") && text.contains("in den übrigen Paketen keine Kopie gefunden"),text)
            // An older finding must not speak for a newer content.
            put(lauf(p,2)+"/Orbit.app/Contents/Resources/Notiz.md","nur dort"); put(lauf(p,2)+"/Orbit.app/Contents/Resources/karte.dat","AAAA")
            let again = try StackJudge(StorageService(archive:archive).view(),db:db).chosen(stack(p),paths:[lauf(p,1)],keep:1)
            expect(again.twins[lauf(p,1)]?.contains { $0.path.hasSuffix("lauf-2/Orbit.app/Contents/Resources/Notiz.md") && $0.holds } == true,"\(again.twins)")
            expect(!again.unique.contains { $0.hasSuffix("Notiz.md") || $0.hasSuffix("karte.dat") },"\(again.unique)")
            print("  Kontrolle · eigene Auswahl nennt frisch, was nur dort liegt")
        }
        // The same question while the person still chooses: what goes for good with exactly this choice.
        do {
            let p = place()
            app(lauf(p,1),1,files:["Notiz.md":"nur dort","karte.dat":"AAAA"]); app(lauf(p,2),2,files:["karte.dat":"BBBB"]); app(lauf(p,3),3,files:["karte.dat":"BBBB"])
            put(lauf(p,1)+"/Interview.wav","Fassung eins"); put(lauf(p,2)+"/Interview.wav","Fassung zwei"); put(lauf(p,1)+"/Skizze.psd","nur hier")
            put(lauf(p,1)+"/Lied.logicx/spur","aaa"); put(lauf(p,1)+"/Lied.logicx/klang/b","bbb"); put(lauf(p,1)+"/Doppelt.mov","zweimal"); put(lauf(p,3)+"/anders/Name.mov","zweimal"); put(lauf(p,1)+"/leer.txt","")
            let judge = StackJudge(StorageService(archive:archive).view(),db:db), one = judge.loss(stack(p),paths:[lauf(p,1)])!
            func line(_ l: StackLoss,_ name: String) -> StackLoss.File? { l.files.first { $0.name == name } }
            expect(!one.failed && !one.partial && one.more == 0,"\(one)")
            expect(line(one,"Interview.wav")?.stays == true && line(one,"Interview.wav")?.place == "lauf-1" && line(one,"Skizze.psd")?.stays == false,"\(one)")
            expect(line(one,"Lied.logicx")?.inside == 2 && line(one,"Lied.logicx")?.look == true && line(one,"Lied.logicx")?.bytes == 6,"\(one)")
            expect(line(one,"Orbit.app")?.look == false && (line(one,"Orbit.app")?.inside ?? 0) >= 2 && one.files.last?.name == "Orbit.app","\(one)")
            expect(line(one,"Doppelt.mov") == nil && line(one,"leer.txt")?.stays == false && line(one,"leer.txt")?.bytes == 0 && one.count == one.files.reduce(0) { $0+($1.inside ?? 1) },"\(one)")
            // The dialog tells the same.
            let told = try StackJudge(StorageService(archive:archive).view(),db:db).chosen(stack(p),paths:[lauf(p,1)],keep:1)
            expect(told.uniqueCount == one.count,"\(told.uniqueCount), \(one.count)")
            // An empty file is its name: the same one stays, or it is gone. For another file it is a different version.
            put(lauf(p,2)+"/leer.txt",""); put(lauf(p,2)+"/Skizze.psd","")
            let bare = StackJudge(StorageService(archive:archive).view(),db:db).loss(stack(p),paths:[lauf(p,1)])!
            expect(line(bare,"leer.txt") == nil && line(bare,"Skizze.psd")?.stays == true,"\(bare)")
            expect(unlink(lauf(p,2)+"/Skizze.psd") == 0)
            // Together with the folder that holds the only copy, the copy is no help. The same judge answers again.
            expect(line(StackJudge(StorageService(archive:archive).view(),db:db).loss(stack(p),paths:[lauf(p,1),lauf(p,3)])!,"Doppelt.mov") != nil,"Kopie geht mit")
            // An answer is only remembered as long as neither file changed.
            put(lauf(p,3)+"/anders/Name.mov","ZWEIMAL")
            expect(line(StackJudge(StorageService(archive:archive).view(),db:db).loss(stack(p),paths:[lauf(p,1)])!,"Doppelt.mov")?.stays == false,"geänderte Kopie zählt nicht")
            put(lauf(p,3)+"/anders/Name.mov","zweimal")
            // Too little time, a folder nobody may read, a choice that does not fit: it says so and calls nothing safe.
            let hasty = StackJudge(StorageService(archive:archive).view(),db:db).loss(stack(p),paths:[lauf(p,1)],seconds:-1)!
            expect(hasty.blind == ["lauf-1"] && !hasty.failed,"\(hasty)")
            chmod(lauf(p,2),0)
            let blind = StackJudge(StorageService(archive:archive).view(),db:db).loss(stack(p),paths:[lauf(p,1)])!
            chmod(lauf(p,2),0o755)
            expect(blind.partial && line(blind,"Skizze.psd") != nil && line(blind,"Skizze.psd")?.stays == nil,"\(blind)")
            chmod(lauf(p,1),0)
            let shut = StackJudge(StorageService(archive:archive).view(),db:db).loss(stack(p),paths:[lauf(p,1)])!
            chmod(lauf(p,1),0o755)
            expect(shut.blind == ["lauf-1"] && shut.count == 0 && !shut.failed,"\(shut)")
            expect(judge.loss(stack(p),paths:[p+"/fremd"])!.failed && judge.loss(stack(p),paths:[])!.failed,"Fremdes")
            expect(StackJudge(StorageService(archive:archive).view(),db:db,cancelled:{ true }).loss(stack(p),paths:[lauf(p,2)]) == nil,"Abbruch gibt keine Antwort")
            // The copy of a small film disappears while a long one is still compared. The first run only counts the looks.
            var calls = 0, last = Int.max
            for round in 0..<2 {
                let q = place(), long = String(repeating:"x",count:24<<20)
                for k in 1...3 { app(lauf(q,k),k) }
                put(lauf(q,1)+"/Kurz.mov","kurz"); put(lauf(q,2)+"/Kurz.mov","kurz"); put(lauf(q,1)+"/Lang.mov",long); put(lauf(q,2)+"/Lang.mov",long)
                calls = 0
                let answer = StackJudge(StorageService(archive:archive).view(),db:db,cancelled:{ calls += 1; if calls == last { unlink(lauf(q,2)+"/Kurz.mov") }; return false }).loss(stack(q),paths:[lauf(q,1)])!
                let short = answer.files.first { $0.name == "Kurz.mov" }
                expect(round == 0 ? short == nil:short != nil && short?.stays == nil && answer.partial,"\(round): \(answer)")
                last = calls/2
                if round == 0 { expect(calls > 24,"\(calls)") }
            }
            print("  Kontrolle · Vorschau nennt Verlust, Dokumente und Apps zusammengefasst, Unklares als unklar")
        }
        // Thousands of files of one size must not turn the look before the dialog into minutes.
        do {
            let p = place(), parts = Dictionary(uniqueKeysWithValues:(0..<1200).map { ("teil-\($0).dat","immer dasselbe") })
            for k in 1...6 { app(lauf(p,k),k,code:k % 2,files:parts) }
            let began = Date(), package = try StackJudge(StorageService(archive:archive).view(),db:db).chosen(stack(p),paths:[lauf(p,1)],keep:1)
            let took = Date().timeIntervalSince(began)
            expect(!package.unique.contains { $0.hasSuffix(".dat") } && took < 30,"\(took) s, \(package.uniqueCount)")
            // The preview of the same folders. Another choice ends it at once.
            let start = Date(); let calm = StackJudge(StorageService(archive:archive).view(),db:db).loss(stack(p),paths:[lauf(p,1),lauf(p,2)])!
            expect(!calm.files.contains { $0.name.hasSuffix(".dat") } && Date().timeIntervalSince(start) < 30,"\(calm.count)")
            let turn = Date(); expect(StackJudge(StorageService(archive:archive).view(),db:db,cancelled:{ Date().timeIntervalSince(turn) > 0.05 }).loss(stack(p),paths:[lauf(p,1),lauf(p,2)]) == nil || Date().timeIntervalSince(turn) < 0.1)
            expect(Date().timeIntervalSince(turn) < 2,"Abbruch nach \(Date().timeIntervalSince(turn)) s")
            print("  Kontrolle · eigene Auswahl mit 7200 gleich großen Dateien · \(Int(took)) s")
        }

        // A picked package while the dialog is open: a link to it, a tag on it, a tag on the folder above.
        // The copy that the dialog promised: changed, exchanged for another file, or changed after the first move.
        for trap in ["","link","tag","above","twin","twin gone","twin late"] {
            let p = place(); app(lauf(p,1),1,files:["Aufnahme.wav":"nur zweimal"]); app(lauf(p,2),2,code:1,files:["Aufnahme.wav":"nur zweimal"])
            let copy = lauf(p,2)+"/Orbit.app/Contents/Resources/Aufnahme.wav"
            let service = StorageService(archive:archive), stack = stack(p), judge = StackJudge(service.view(),db:db)
            let package = try judge.chosen(stack,paths:[lauf(p,1)],keep:1), verify = judge.verifier(package)
            expect(package.units.map(\.path) == [lauf(p,1)],"\(package.held)")
            let tag = try PropertyListSerialization.data(fromPropertyList:["Wichtig\n6"],format:.binary,options:0)
            let report = try StackRun.perform(db,service:service,package:package,verify:verify,confirm:{ _ in
                func mark(_ path: String) { expect(tag.withUnsafeBytes { setxattr(path,"com.apple.metadata:_kMDItemUserTags",$0.baseAddress,tag.count,0,0) } == 0) }
                if trap.isEmpty { expect(package.twins[lauf(p,1)]?.contains { $0.path == copy } == true,"\(package.twins)") }
                if trap == "link" { expect(symlink("lauf-1",p+"/aktuell") == 0) }
                if trap == "tag" { mark(lauf(p,1)) }
                if trap == "above" { mark(p) }
                if trap == "twin" { put(copy,"etwas neu..") }
                if trap == "twin gone" { expect(unlink(copy) == 0) }
                return true
            },checkpoint:{ s,_,_ in if trap == "twin late", s == "moved" { put(copy,"etwas neu..") } })!
            if trap.isEmpty {
                expect(report.removedCount == 1,"\(report)"); print("  Kontrolle · eigene Auswahl ohne Falle · entfernt"); continue
            }
            count += 1
            let held = report.removedCount == 0 && access(lauf(p,1)+"/Orbit.app",F_OK) == 0
            if !held { open.append("eigene Auswahl: \(trap)") }
            print(held ? "  hält ·":"  OFFEN ·","eigene Auswahl, während der Dialog offen ist:",trap,report.skippedCount)
        }

        // Fifth round: scripts that are long, name many builds, or stand far down in a folder.
        let filler = String(repeating:"# Schritt\n",count:32_000)
        pair("langes Skript nennt die Fassung") { p,_ in put(p+"/release.sh",filler+"open lauf-1/Orbit.app\n") }
        pair("sehr langes Skript nennt die Fassung") { p,_ in put(p+"/release.sh",String(repeating:filler,count:14)+"open Lauf-1/Orbit.app\n") }
        do {
            let p = place(); var apps = [String]()
            for k in 1...10 { apps.append(app(lauf(p,k),k,code:k % 2)) }
            control("zehn Fassungen ohne Skript",.superseded,p,apps[0])
            put(p+"/vergleich.sh",(1...6).map { "open lauf-\($0)/Orbit.app" }.joined(separator:"\n"))
            attack("Skript nennt die Mehrheit der Fassungen",p,apps[0])
        }
        pair("Skript steht hinter tausenden Protokollen") { p,_ in
            for i in 0..<5200 { expect(FileManager.default.createFile(atPath:p+"/\(i).json",contents:Data("{}".utf8))) }
            put(p+"/zuletzt.sh","open lauf-1/Orbit.app\n")
        }

        print("\(count-open.count) von \(count) Angriffen abgewehrt.")
        if !open.isEmpty { fail("offen: "+open.joined(separator:" | ")) }
        print("judge OK")
    }
}
