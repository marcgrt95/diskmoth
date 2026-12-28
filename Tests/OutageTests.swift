import Foundation

/// How a run ended, what the next start says about it and when the second process may start the app again.
@main struct OutageTests {
    static var failed = 0
    static func check(_ ok: Bool,_ name: String) { if !ok { failed += 1; print("FEHLER",name) } }

    static func main() throws {
        guard let home = Archive.testLocation, home.path.hasPrefix("/private/tmp/diskmoth-ausfall.") else { fatalError("eigener Verlauf fehlt") }
        let archive = try Archive(), files = FileManager.default, reports = home.path+"/berichte", now = epoch()
        try files.createDirectory(atPath:reports,withIntermediateDirectories:true)
        let mine = RunMark.current
        func ended(_ pid: Int32 = 4242,start: String = "777",boot: String = mine.boot,clean: Bool = false,build: String = AgentStore.build) {
            var m = RunMark(pid:pid,start:start,boot:boot,build:build,executable:"DiskMoth",at:now-900,beat:now-300); m.ended = clean
            archive.keep(m,RunMark.name); archive.drop(Outage.name); archive.drop(StackSkip.marker); archive.drop(StackSkip.name)
        }
        func report(_ name: String,pid: Int,start: Int,signal: String) {
            let body: JSONObject = ["pid":pid,"procStartAbsTime":start,"procName":"DiskMoth","faultingThread":1,"exception":["signal":signal],
                "usedImages":[["name":"libfremd"],["name":"DiskMoth"]],
                "threads":[["frames":[]],["frames":[["imageIndex":0,"symbol":"abort"],["imageIndex":1,"symbol":"StackJudge.packages(for:keeps:waiting:)"]]]]]
            let data = Data("{\"app_name\":\"DiskMoth\"}\n".utf8)+(try! JSONSerialization.data(withJSONObject:body))
            try! data.write(to:URL(fileURLWithPath:reports+"/"+name))
        }
        func start(abandoned: (Int32,String)? = nil) -> Outage? { Lifeline(archive,reports:reports).begin(lastPulse:now-120,abandoned:abandoned) }
        func stack(_ id: String) -> Stack { Stack(id:id,sign:.pile,title:"„review“ in nordlicht",place:"/tmp/pendel",members:[],count:3,bytes:gb,restingBytes:gb,restingCount:2,days:[]) }

        // First start, orderly end, older version.
        check(start() == nil,"erster Start sagt nichts")
        ended(clean:true); check(start() == nil,"ordentliches Ende sagt nichts")
        archive.drop(RunMark.name)
        check(start(abandoned:(4100,"55")) == nil,"ein Update von 4.0 ist kein Ausfall")
        archive.drop(RunMark.name); report("DiskMoth-2026-12-22-000000.ips",pid:4100,start:55,signal:"SIGTRAP")
        let older = start(abandoned:(4100,"55"))
        check(older?.kind == .crash && older?.from == now-120,"Absturz von 4.0: \(String(describing:older))")

        // A crash with its report. A report of another run with the same number does not count.
        ended(); report("DiskMoth-2026-12-22-000001.ips",pid:4242,start:1,signal:"SIGSEGV")
        var life = Lifeline(archive,reports:reports), found = life.begin()!
        check(found.kind == .open && found.from == now-300,"fremder Bericht zählt nicht: \(found)")
        DispatchQueue.global().asyncAfter(deadline:.now()+1.5) { report("DiskMoth-2026-12-22-000002.ips",pid:4242,start:777,signal:"SIGTRAP") }
        found = life.settle(found,patience:10)
        check(found.kind == .crash && found.signal == "SIGTRAP" && found.place == "StackJudge.packages","später Bericht: \(found)")
        check(found.text.contains("Programmfehler (SIGTRAP), Stelle: StackJudge.packages.") && found.text.hasPrefix("Von "),found.text)
        check(archive.small(Outage.self,Outage.name) == found,"Ausfall bleibt bis zum Lesen")
        life.end(); check(start() == found,"ungelesen auch nach dem nächsten Start")
        life = Lifeline(archive,reports:reports); _ = life.begin(); life.read(); life.end()
        check(start() == nil,"gelesen ist weg")
        ended(5000,start:"9")
        life = Lifeline(archive,reports:reports); found = life.settle(life.begin()!,patience:1)
        check(found.kind == .killed && found.text.contains("von außen beendet"),"SIGKILL ohne Bericht: "+found.text)

        // The stack in work is skipped, but not when the Mac itself went down, and not for a new build.
        func marked(_ build: String = AgentStore.build) { archive.keep(StackSkip(stackID:"st_a",title:"„review“ in nordlicht",build:build,at:now-300),StackSkip.marker) }
        ended(); marked()
        try archive.save(StackChecks(scanAt:1,items:[StackCheck(StackPackage(stack:stack("st_a"),units:[],gain:0,possible:0,held:[:],kept:[],unique:[],uniqueCount:0,keep:3,at:1,revision:0))],generation:"i_before"))
        found = start()!
        check(found.stack == "„review“ in nordlicht" && StackSkip.all(archive).keys.contains("st_a") && archive.stackChecks()?.items.isEmpty == true,"Stapel übersprungen: \(found)")
        check(archive.stackChecks()?.generation == "i_before","Unveränderte Prüfgeneration")
        check(found.text.contains("DiskMoth überspringt ihn, bis du die Prüfung selbst wieder startest."),found.text)
        check(archive.small(StackSkip.self,StackSkip.marker) == nil,"Marke ist verbraucht")
        StackSkip.forget("st_a",archive); check(StackSkip.all(archive).isEmpty,"auf Wunsch wieder prüfen")
        ended(boot:"anderer Start"); marked(); found = start()!
        check(found.kind == .crash && found.signal == "SIGTRAP" && StackSkip.all(archive).keys.contains("st_a"),"Absturz, danach ging der Mac aus: \(found)")
        ended(6000,start:"12",boot:"anderer Start"); marked(); found = start()!
        check(found.kind == .restart && StackSkip.all(archive).isEmpty,"Neustart des Mac: \(found)")
        ended(); marked("27"); _ = start(); check(StackSkip.all(archive).isEmpty,"Marke eines anderen Builds")
        archive.keep([StackSkip(stackID:"st_b",title:"x",build:"27",at:1)],StackSkip.name); check(StackSkip.all(archive).isEmpty,"neuer Build prüft wieder")
        archive.drop(StackSkip.name)
        StackSkip.guarded(stack("st_c"),archive) { check(archive.small(StackSkip.self,StackSkip.marker)?.stackID == "st_c","Marke steht während der Prüfung") }
        check(archive.small(StackSkip.self,StackSkip.marker) == nil,"Marke danach weg")
        do { try StackSkip.guarded(stack("st_c"),archive) { throw AgentError.timeout } } catch {}
        check(archive.small(StackSkip.self,StackSkip.marker) == nil,"auch nach einem Fehler")

        // Two runs in a row that end inside the same check: the second start leaves the stack out.
        try archive.save(Scan(from:now-1,at:now,day:0,visible:0,newBytes:0,files:0,directories:0,deniedCount:0,vanished:0,denied:[],entries:[],groups:[]))
        try archive.save(StackIndex(rules:StackIndex.rules,at:now,scanAt:now,stacks:[stack("st_a"),stack("st_b")],curves:[:],partial:false,generation:"i_after",scanStamp:StackEvidence.scanStamp(archive,at:now)))
        let db = try AgentStore(archive.folder,write:true)
        ended(); marked(); _ = start()
        let done = DispatchSemaphore(value:0), box = NSLock(); var last = StackDesk.State(), looked = Set<String>()
        let desk = StackDesk(archive) { s in box.lock(); last = s; if let c = s.checking { looked.insert(c) }; let ok = s.items.first { $0.id == "st_b" }?.checkedAt != nil; box.unlock(); if ok { done.signal() } }
        desk.check(); check(done.wait(timeout:.now()+30) == .success,"die anderen Stapel sind geprüft")
        desk.refresh(); usleep(500_000)
        box.lock(); let a = last.items.first { $0.id == "st_a" }; box.unlock()
        check(!looked.contains("st_a") && a?.skipped != nil && a?.checkedAt == nil,"übersprungen und sichtbar: \(looked)")
        let rows = try StackReport.read(db,AgentRequest(),archive:archive).data["items"] as? [JSONObject]
        check(rows?.first { $0["id"] as? String == "st_a" }?["state"] as? String == "skipped_after_crash","Agenten sehen es auch")
        desk.unskip("st_a"); for _ in 0..<60 { usleep(250_000); box.lock(); let ok = last.items.first { $0.id == "st_a" }?.checkedAt != nil; box.unlock(); if ok { break } }
        box.lock(); check(looked.contains("st_a"),"nach dem Klick wieder geprüft"); box.unlock()

        // The second process. Every single reason is enough to stay out.
        ended()
        func ask(_ t: Int = now,pid: Int32 = 4242,report: Bool = true) -> RestartGuard.Answer { RestartGuard.answer(archive,pid:pid,start:"777",now:t,report:report) }
        check(ask() == .no("aus") && !RestartRule.read(archive).on,"ab Werk aus")
        archive.keep(RestartRule(on:true),RestartRule.name)
        check(ask() == .start(0),"Absturz startet neu")
        check(ask(report:false) == .no("kein Absturz"),"SIGKILL nicht")
        check(ask(pid:4243) == .no("läuft schon wieder"),"fremder Lauf")
        archive.keep(RestartRule(on:true,starts:[now-3500,now-60,now-30]),RestartRule.name)
        check(ask() == .no("dreimal in einer Stunde") && ask(now+200) == .start(2),"höchstens drei in einer Stunde")
        found = start()!; check(found.stopped && found.text.contains("Nach drei Neustarts"),found.text)
        archive.keep(RestartRule(on:true),RestartRule.name)
        ended(clean:true); check(ask() == .no("ordentlich beendet"),"wer selbst beendet, bekommt es nicht zurück")
        ended(boot:"x"); check(ask() == .no("Mac neu gestartet"),"nach einem Neustart des Mac nicht")
        ended(); let fd = archive.claimMeasurements(); check(ask() == .no("läuft schon wieder"),"nie eine zweite App"); close(fd)

        // Only the run that owns the mark may change it.
        life = Lifeline(archive,reports:reports); _ = life.begin(); ended(); life.end()
        check(RunMark.read(archive)?.ended == false,"fremde Marke bleibt")
        print(failed == 0 ? "Ausfälle erkennen, Stapel überspringen, Neustart nur nach Absturz OK":"\(failed) Fehler"); exit(failed == 0 ? 0:1)
    }
}
