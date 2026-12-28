import Foundation

/// Reset of a simulated device. Every device was created by this test in a set of its own.
@main struct SimulatorTests {
    static var failed = 0
    static func check(_ ok: Bool,_ name: String) { if !ok { failed += 1; print("FEHLER",name) } }

    static func main() throws {
        guard let home = Archive.testLocation, home.path.hasPrefix("/private/tmp/diskmoth-simulator."), scanRoot.hasPrefix("/private/tmp/diskmoth-simulator.") else { fatalError("eigener Verlauf fehlt") }
        let archive = try Archive(), set = SimDevice.folder, files = FileManager.default
        let db = try AgentStore(archive.folder,write:true)
        check(set.hasPrefix(scanRoot+"/"),"eigener Gerätesatz")
        try files.createDirectory(atPath:set,withIntermediateDirectories:true)
        // Other sessions may build right now. Their work must not decide about this test, so it brings its own view.
        func calm(_ d: SimDevice) -> Activity? { var a = Activity(); a.processListRead = true; a.openFilesRead = true; return a }
        func simctl(_ words: String...) -> (status: Int32,text: String) {
            let r = execute("/usr/bin/xcrun",["simctl","--set",set]+words,timeout:180)
            return (r?.status ?? -1,String(decoding:r?.output ?? Data(),as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines))
        }
        let runtimes = simctl("list","runtimes","-j").text
        let list = ((try? JSONSerialization.jsonObject(with:Data(runtimes.utf8))) as? JSONObject)?["runtimes"] as? [JSONObject] ?? []
        guard let runtime = list.first(where:{ $0["isAvailable"] as? Bool == true && ($0["identifier"] as? String ?? "").contains("iOS") })?["identifier"] as? String else { fatalError("keine iOS-Runtime") }
        let type = ((list.first { $0["identifier"] as? String == runtime }?["supportedDeviceTypes"] as? [JSONObject])?.first?["identifier"] as? String) ?? "com.apple.CoreSimulator.SimDeviceType.iPhone-16"
        var made = [String]()
        defer { for id in made { _ = simctl("shutdown",id); _ = simctl("delete",id) } }
        func device(_ name: String) -> String { let r = simctl("create",name,type,runtime); guard r.status == 0 else { fatalError("create \(r)") }; made.append(r.text); return r.text }
        /// Files as an installation leaves them. Real blocks, so the gain can be measured.
        func install(_ id: String,_ name: String,_ mb: Int = 40) {
            let box = set+"/\(id)/data/Containers/Bundle/Application/"+UUID().uuidString+"/\(name).app"
            try! files.createDirectory(atPath:box,withIntermediateDirectories:true)
            (["CFBundleIdentifier":"invalid."+name.lowercased(),"CFBundleName":name,"CFBundleExecutable":name] as NSDictionary).write(toFile:box+"/Info.plist",atomically:true)
            var data = Data(count:mb*Int(mib)); data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress,$0.count) }
            try! data.write(to:URL(fileURLWithPath:box+"/karte.bin"))
        }
        func reset(_ id: String,tool: @escaping SimReset.Tool = SimReset.xcrun,activity: @escaping (SimDevice) -> Activity? = calm,_ confirm: (SimDevice) -> Bool = { _ in true }) -> SimReset.Report {
            SimReset.perform(id,archive:archive,tool:tool,activity:activity,confirm:confirm)
        }
        func apps(_ id: String) -> [String] { SimDevice.read(set+"/"+id)?.apps.map(\.name) ?? ["weg"] }

        // The command names the own set and one device. Without a set of its own a test gets no command at all.
        let a = device("Probe A"), b = device("Probe B")
        install(a,"Pendel"); install(a,"Orbit"); install(b,"Nachbar")
        let one = SimDevice.read(set+"/"+a)!
        check(one.apps.map(\.name) == ["Orbit","Pendel"] && one.off && one.name == "Probe A","Karte: \(one)")
        check(SimReset.arguments(["erase",a],one) == ["simctl","--set",set,"erase",a],"genau eine UDID")
        let foreign = SimDevice(udid:a,name:"x",runtime:"",path:"/private/tmp/anderswo/"+a,off:true,apps:[],changed:0,data:1)
        check(SimReset.arguments(["erase",a],foreign) == nil,"außerhalb der Testwurzel kein Befehl")
        for bad in ["all","booted","../"+a,a.lowercased(),""] { check(reset(bad).outcome == .gone,"kein Gerät: \(bad)") }

        // Escape leaves everything.
        var calls = [[String]]()
        let watched: SimReset.Tool = { calls.append($0); return SimReset.xcrun($0) }
        var shown: SimDevice?
        check(reset(a,tool:watched) { shown = $0; return false }.outcome == .declined && !calls.contains { $0.contains("erase") } && apps(a).count == 2,"Abbrechen ändert nichts")
        let words = SimDialog(shown!)
        check(words.list.contains("Pendel · invalid.pendel") && words.list.contains("Orbit") && words.list.contains(a) && words.text.contains("Du löschst 2 Apps samt allen Testdaten") && words.text.contains("wieder einige GB"),words.text+words.list)
        check((shown?.own ?? 0) >= 80*mib,"eigener Platz: \(shown?.own ?? -1)")

        // The way itself. Only this device changes.
        calls = []
        let before = SimDevice.read(set+"/"+b)
        var report = reset(a,tool:watched)
        check(report.outcome == .done && report.bytes >= 80*mib && apps(a).isEmpty,"zurückgesetzt: \(report)")
        check(calls.filter { $0.contains("erase") } == [["simctl","--set",set,"erase",a]],"ein Befehl, ein Gerät: \(calls)")
        check(SimDevice.read(set+"/"+b) == before && files.fileExists(atPath:set+"/"+a+"/device.plist"),"Nachbar unberührt, Gerät bleibt")

        // A new app arrives while the dialog is open: the person did not agree to lose that one.
        install(a,"Pendel",8)
        report = reset(a,tool:watched) { _ in install(a,"Neuling",4); return true }
        check(report.outcome == .changed && apps(a) == ["Neuling","Pendel"],"neue App im Dialog: \(report)")
        // A program starts to use the device meanwhile.
        var looks = 0
        report = reset(a,activity:{ d in
            looks += 1
            var now = calm(d)!
            if looks > 1 { now.open = [OpenFile(pid:1,process:"probe",path:d.path+"/data/x",writing:true)] }
            return now
        })
        check(report.outcome == .waiting && report.detail == "process_open" && apps(a).count == 2,"Programm im Dialog: \(report)")
        report = reset(a,activity:{ d in var now = calm(d)!; now.processes = [RunningProcess(pid:2,name:"xcodebuild",path:"/usr/bin/xcodebuild",cwd:nil)]; return now })
        check(report.outcome == .waiting && report.detail == "build_running","Build wartet: \(report)")
        report = reset(a,activity:{ _ in Activity() }); check(report.outcome == .waiting && report.detail == "activity_unknown","ohne Einblick kein Zurücksetzen")
        let rule = Preference(id:"k",scope:"path",selector:set+"/"+a,effect:"keep",until:nil,revision:0)
        try db.changePolicy(expected:db.revision(),rule:rule)
        check(reset(a).detail == "keep","eigene Regel gilt"); try db.changePolicy(expected:db.revision(),removing:"k")

        // Success without an effect, a refusal, no Xcode, an unreadable answer.
        func fake(_ status: Int32) -> SimReset.Tool { { $0.contains("erase") ? (status,Data()):SimReset.xcrun($0) } }
        report = reset(a,tool:fake(0)); check(report.outcome == .noEffect && report.bytes == 0 && apps(a).count == 2,"Erfolg ohne Wirkung: \(report)")
        report = reset(a,tool:fake(149)); check(report.outcome == .refused && apps(a).count == 2,"Ablehnung: \(report)")
        var asked = 0
        report = reset(a,tool:{ _ in nil }) { _ in asked += 1; return true }; check(report.outcome == .unavailable && asked == 0,"Xcode fehlt: \(report)")
        report = reset(a,tool:{ _ in (72,Data("error".utf8)) }); check(report.outcome == .unavailable,"simctl fehlt: \(report)")
        report = reset(a,tool:{ $0.contains("list") ? (0,Data("{".utf8)):SimReset.xcrun($0) }); check(report.outcome == .unavailable && apps(a).count == 2,"unlesbare Antwort")

        // The device disappears during the dialog.
        let c = device("Probe C"); install(c,"Fern",4)
        report = reset(c,tool:watched) { _ in _ = simctl("delete",c); return true }
        check(report.outcome == .gone,"Gerät verschwindet: \(report)")

        // It starts during the dialog: once seen by the last look, once only by the tool itself.
        let state = { (SimDevice.read(set+"/"+a)?.off).map { $0 ? "aus":"an" } ?? "weg" }
        report = reset(a,tool:watched) { _ in _ = simctl("boot",a); return true }
        check(report.outcome == .waiting && report.detail == "booted" && apps(a).count == 2,"Start im Dialog: \(report), \(state())")
        check(reset(a).detail == "booted","läuft, also wartet es")
        _ = simctl("shutdown",a)
        for _ in 0..<60 where state() != "aus" { usleep(500_000) }
        let late: SimReset.Tool = { words in if words.contains("erase") { _ = simctl("boot",a) }; return SimReset.xcrun(words) }
        report = reset(a,tool:late)
        check([.refused,.waiting].contains(report.outcome) && apps(a).count >= 2,"Start im letzten Augenblick: \(report)")
        _ = simctl("shutdown",a)

        // Cards for the window and for agents. Reading works without Xcode, acting is not offered.
        for _ in 0..<60 where state() != "aus" { usleep(500_000) }
        let box = NSLock(); var last = SimDesk.State()
        let desk = SimDesk(archive) { box.lock(); last = $0; box.unlock() }
        desk.complete()
        box.lock(); let items = last.items; box.unlock()
        check(Set(items.map(\.device.udid)) == [a,b] && items.allSatisfy { $0.device.own != nil },"Karten: \(items.map(\.device.name))")
        let answer = SimDesk.report(archive).data, rows = answer["items"] as? [JSONObject] ?? []
        check(rows.count == 2 && rows.allSatisfy { $0["ownBytes"] is Int64 } && ((try? jsonBytes(answer))?.count ?? 9999) < 4096,"Antwort für Agenten")
        check((answer["decision"] as? JSONObject)?["confirm"] as? String == "app","nur die App bestätigt")
        check(!ToolRegistry.tools.contains { ($0["name"] as? String ?? "").contains("erase") || ($0["name"] as? String ?? "").contains("reset") },"kein Werkzeug zum Zurücksetzen")
        // A new desk may restore a size for the idle neighbour. It must
        // discard even an apparently valid hold from the previous process.
        var saved = items
        if let i = saved.firstIndex(where:{ $0.device.udid == b }) {
            saved[i].device.own = 1234567
            saved[i].device.measuredAt = epoch()
            saved[i].device.ownPartial = false
            saved[i].hold = "old-decision"
            archive.keep(saved,SimDesk.name)
            var first: SimDesk.State?
            let again = SimDesk(archive) { value in if first == nil { first = value } }
            again.refresh(measure:true)
            again.complete() // drain the private queue before reading the first preview
            let neighbour = first?.items.first { $0.device.udid == b }
            check(neighbour?.device.own == 1234567 && neighbour?.hold != "old-decision","Größe übernehmen und Schutz neu prüfen")
        }
        print(failed == 0 ? "Simulatoren im eigenen Gerätesatz OK":"\(failed) Fehler")
        if failed > 0 { for id in made { _ = simctl("shutdown",id); _ = simctl("delete",id) }; exit(1) }
    }
}
