import Foundation

@main
struct NachmessungTest {
    static func main() throws {
        let root = scanRoot
        let now = epoch()
        func option(_ path: String, _ amount: Int64?, _ verdict: String = "neu erzeugbar") -> Member {
            Member(path: root + "/" + path, bytes: 100, verdict: verdict, reasons: [], privateBytes: amount)
        }
        let items = [option("a", 9), option("b", 6), option("c", 2), option("a/child", 9), option("a", 9),
                     option("dirty", 99, "geschützt"), option("inspect", 99, "sichten"), option("shared", 0),
                     option("unknown", nil), option("back", 80), option("gone", 50)]
        var group = Measure(id: "tmp", kind: "tmp", title: "Test", verdict: "neu erzeugbar", bytes: 1000,
                            protectedBytes: 0, estimate: Estimate(open: true, basis: ""), reason: "", evidence: [],
                            step: "", how: [], consequences: "", action: "delete", members: items, expected: 0)
        var external = group
        external.action = "app"
        external.members = [option("video", 100)]
        let history = [("back", now - 800), ("back", now - 700), ("gone", now)].map { name, date in
            ActionRecord(id: name, at: date, title: "", paths: [root + "/" + name], kind: "delete", open: true, freeBefore: 0)
        }
        func plan(_ gap: Int64?) -> CleanupPlan {
            let advice = Advice(at: now, scanAt: now - 5, target: 200, free: 0, missing: 200,
                                measures: [group, external], protected: [], plan: [], planLow: 0, planHigh: 0, notes: [])
            return CleanupPlan(advice: advice, actions: history, missing: gap, now: now)
        }
        let result = plan(11)
        precondition(result.options.count == 6 && result.privateBytes == 97 && result.allocatedBytes == 600)
        precondition(result.options.filter(\.suggested).map(\.path) == [root + "/a/child", root + "/c"])
        precondition(result.options.last?.recentDeletes == 2 && result.suggestedBytes == 11)
        precondition(plan(30).remaining == 13 && plan(0).suggestedBytes == 0 && plan(nil).remaining == nil)
        // Simulate an update with a cached plan that had already met the old reserve.
        let legacy = try JSONDecoder().decode(Settings.self,from:Data(#"{"target":200000000000,"projectLimit":0}"#.utf8))
        precondition(legacy.target == 0 && legacy.growthLimit == 0 && legacy.missing(free:400*gb) == nil)
        let explicit = Settings(target:200*gb,projectLimit:7*gb)
        let restored = try JSONDecoder().decode(Settings.self,from:JSONEncoder().encode(explicit))
        precondition(restored.target == 200*gb && restored.growthLimit == 7*gb)
        let cached = Advice(at:now,scanAt:now-5,target:200*gb,free:400*gb,missing:0,
                            measures:[group,external],protected:[],plan:[],planLow:0,planHigh:0,notes:[])
        let all = CleanupPlan(advice:cached,actions:history,settings:legacy,free:400*gb,now:now)
        precondition(all.suggestedBytes == 17 && all.remaining == nil && all.requiresCheck)
        precondition(all.options.filter(\.suggested).map(\.path) == ["a/child","b","c"].map { root + "/" + $0 })
        let met = CleanupPlan(advice:cached,actions:history,settings:restored,free:400*gb,now:now)
        precondition(met.suggestedBytes == 0 && met.remaining == 0)
        let unknownCapacity = CleanupPlan(advice:cached,actions:history,settings:legacy,free:nil,now:now)
        precondition(unknownCapacity.suggestedBytes == 0 && unknownCapacity.remaining == nil)
        let piles = Recovery.Evidence(scanAt:now,groups:[
            .init(revision:0,paths:[root+"/A"],bytes:300,stackID:"overlap"),
            .init(revision:0,paths:[root+"/pile"],bytes:30,stackID:"useful"),
            .init(revision:0,paths:[root+"/pile/child"],bytes:25),
            .init(revision:1,paths:[root+"/old"],bytes:1000)])
        let copies = Recovery.Evidence(scanAt:now,groups:[
            .init(revision:0,paths:[root+"/copy",root+"/pile/a"],bytes:20),
            .init(revision:0,paths:[root+"/B/source",root+"/same"],bytes:12),
            .init(revision:0,paths:[root+"/copy",root+"/kept"],bytes:11),
            .init(revision:0,paths:[root+"/copy",root+"/one"],bytes:6),
            .init(revision:0,paths:[root+"/copy",root+"/two"],bytes:7)])
        let recovery = Recovery(folders:all.suggestedBytes,options:all.options,stacks:piles,merge:copies,
                                scanAt:now,protection:Protection(paths:[root+"/kept"]),free:400*gb)
        precondition(recovery.total == 60 && recovery.stacks == 30 && recovery.merge == 13)
        precondition(recovery.stackID == "useful" && recovery.largestStackBytes == 30)
        let reused = Recovery.Evidence(scanAt:now,groups:[
            .init(revision:0,paths:[root+"/z",root+"/one"],bytes:7),
            .init(revision:0,paths:[root+"/q",root+"/z"],bytes:5)])
        let conflict = Recovery(folders:nil,options:[],stacks:nil,merge:reused,scanAt:now,protection:Protection(),free:gb)
        precondition(conflict.total == 7)
        group.members = [option("cache",17)]
        let cache = plan(17)
        let witness = root+"/safe/w"
        let groups: [Recovery.Evidence.Group] = [
            .init(revision:0,paths:[root+"/a"],bytes:30,stackID:"A",witnesses:[witness]),
            .init(revision:0,paths:[root+"/SAFE"],bytes:25,stackID:"B"),
            .init(revision:0,paths:[root+"/c"],bytes:20,stackID:"C",witnesses:[witness])]
        let pairs = reused.groups + [
            .init(revision:0,paths:[root+"/z",root+"/two"],bytes:6),
            .init(revision:0,paths:[root+"/q",root+"/a/x"],bytes:4),
            .init(revision:0,paths:[root+"/q",witness],bytes:3)]
        for reversed in [false,true] {
            let stacks = Recovery.Evidence(scanAt:now,groups:reversed ? Array(groups.reversed()):groups)
            let merge = Recovery.Evidence(scanAt:now,groups:reversed ? Array(pairs.reversed()):pairs)
            let selected = Recovery(folders:cache.suggestedBytes,options:cache.options,stacks:stacks,merge:merge,scanAt:now,protection:Protection(),free:gb)
            precondition(selected.folders == 17 && selected.stacks == 50 && selected.merge == 13)
            precondition(selected.total == 80 && selected.stackID == "A" && selected.largestStackBytes == 30)
            let overflow = Recovery(folders:Int64.max,options:[],stacks:stacks,merge:nil,scanAt:now,protection:Protection(),free:gb)
            precondition(overflow.total == nil && overflow.stackID == nil)
        }
        var selection = RecoverySelection(options:[])
        precondition(selection.accept(removing:[root+"/foo"],keeping:[root+"/Ä"]))
        precondition(!selection.accept(removing:[root+"/a\u{308}/x"],keeping:[]))
        precondition(selection.accept(removing:[root+"/foobar"],keeping:[root+"/Ä"]))
        precondition(!selection.accept(removing:[root+"/whole"],keeping:[root+"/whole/w"]))
        precondition(selection.accept(removing:[root+"/whole"],keeping:[]))
        precondition(!selection.accept(removing:["/System/Volumes/Data"+root+"/FOO"],keeping:[]))
        let oldPiles = Recovery.Evidence(scanAt:now,groups:[.init(revision:1,paths:[root + "/old"],bytes:88)])
        let expired = Recovery(folders:nil,options:[],stacks:oldPiles,merge:nil,scanAt:now,
                               protection:Protection(),free:gb)
        precondition(expired.stacks == nil && expired.total == nil)
        let serialized = try encoded(piles)
        precondition(!serialized.contains(root) && !serialized.contains("paths"))
        precondition(Recovery(folders:nil,options:[],stacks:piles,merge:copies,scanAt:now+1,
                              protection:Protection(),free:gb).total == nil)
        precondition(Recovery(folders:17,options:[],stacks:piles,merge:copies,scanAt:now,
                              protection:Protection(unreadable:true),free:gb).total == nil)
        group.members = [option("a", nil), option("b", 0)]
        precondition(plan(5).suggestedBytes == 0)
        var shared = option("pakete", 2*mib)
        shared.bytes = 927*mib
        group.members = [shared, option("other", 30)]
        let selective = plan(500*mib)
        precondition(selective.suggestedBytes == 30 && selective.options.last?.lowReturn == true)
        precondition(selective.bundles.first?.lowReturnCount == 1)
        print("Ziel, Auswahl, Rückkehr, Löschzeitpunkt, Klone und geschützte Pfade geprüft.")
        func trend(_ count: Int, spike: Bool = false, gap: Bool = false) -> SpaceTrend? {
            var samples = [Pulse]()
            for i in 0...count {
                let time = now - (count - i)*15 - (gap && i < count-1 ? 600 : 0)
                let loss = spike ? (i < 9 ? Int64(0) : 2*gb) : Int64(i)*60*mib
                samples.append(Pulse(at: time, free: 50*gb-loss, elapsed: 15, writers: []))
            }
            return SpaceTrend(samples, now: now)
        }
        precondition(trend(2) == nil && trend(20, gap: true) == nil)
        precondition(trend(20, spike: true)?.projectedLoss15m == nil)
        precondition(trend(20)?.projectedLoss15m == 3600*mib)
        print("Minutenrate, Pause, einmaliger Sprung und anhaltender Rückgang geprüft.")
        let known = root + "/bekannt"
        let new = root + "/neuer-ordner"
        try FileManager.default.createDirectory(atPath: known, withIntermediateDirectories: false)
        precondition(Archive.permitsTestConfirmation(paths: [known]))
        precondition(!Archive.permitsTestConfirmation(paths: [root]))
        precondition(!Archive.permitsTestConfirmation(paths: [NSHomeDirectory()]))
        var scan = try inventory(ScanOptions(root: root))
        precondition(!scan.entries.contains { $0.path == root })
        let watcher = Watcher(ignore: [Archive.location().path])
        watcher.start([root])
        defer { watcher.stop() }
        precondition(watcher.running, "FSEvents ließ sich nicht starten.")
        try FileManager.default.createDirectory(atPath: new + "/unterordner", withIntermediateDirectories: true)
        try Data(repeating: 71, count: 20 * Int(mib)).write(to: URL(fileURLWithPath: new + "/unterordner/daten"))
        let deadline = Date().addingTimeInterval(12)
        var roots: [String] = []
        while roots.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            roots = probeRoots(hot: watcher.hot(since: now), scan: scan)
        }
        precondition(roots.contains(new) || roots.contains(root), "Kein FSEvent führte zum neuen Ordner unter \(root): \(watcher.hot(since: now).map(\.path))")
        let part = try inventory(ScanOptions(root: roots[0]))
        precondition(part.visible >= 20 * mib)
        let event = HotFolder(path: new + "/unterordner", events: 3, last: now)
        precondition(probeRoots(hot: [event], scan: scan) == [new])
        var volume = scan
        volume.root = nil
        let home = "/Users/beispiel"
        volume.entries = [Entry(path: home, bytes: 100 * gb, newBytes: 0, group: Category.other, kind: "dir")]
        let added = home + "/Aufnahmen"
        let eventOnVolume = HotFolder(path: added + "/roh", events: 2, last: now)
        precondition(probeRoots(hot: [eventOnVolume], scan: volume) == [added])

        // Der erste Verlust um 1,2 GB betraf einen anderen Pfad als die spätere Nachmessung.
        scan.at = now - 900
        scan.free = 5_000 * mib
        let before = scan.entries.first { $0.path == known }!.bytes
        func probe(_ at: Int, _ freeMiB: Int64, _ root: String, _ bytes: Int64, complete: Bool = true) -> Probe {
            Probe(at: at, reason: "Prüfung", free: freeMiB * mib, drop: 0, seconds: 1, since: scan.at,
                  roots: [ProbeRoot(path: root, bytes: bytes, before: nil, complete: complete)], changes: [])
        }
        let first = probe(now - 500, 3_800, known, before)
        let second = probe(now - 200, 3_500, known, before + 300 * mib)
        let third = probe(now - 100, 3_480, new, 20 * mib)
        let archive = try Archive()
        let marker = DirectoryStamp.read(known)!
        var saved = option("bekannt", 80)
        saved.stamp = marker
        group.members = [saved]
        var managed = external
        managed.kind = "backup"
        let record = Advice(at: now, scanAt: scan.at, target: 200, free: 0, missing: 200,
                            measures: [group, managed], protected: [], plan: [], planLow: 0, planHigh: 0,
                            notes: [], rulesVersion: Advice.version)
        precondition(record.current(for: scan.at, at: now) && !record.current(for: scan.at, at: now+7201))
        precondition(!record.current(for: scan.at+1, at: now))
        var oldAdvice = record
        oldAdvice.rulesVersion = Advice.version - 1
        try archive.save(oldAdvice)
        precondition(archive.advice() == nil)
        precondition(!Adviser().applying(Protection(), to: oldAdvice).current(for: scan.at, at: now))
        try archive.save(record)
        precondition(archive.advice()?.plan == ["tmp"])
        let keep = Protection(paths: [known])
        try keep.save(to: archive.folder)
        precondition(Protection.read().reason(for: root) != nil && keep.reason(for: known + "/sub") != nil)
        precondition(keep.reason(for: known + "-extra") == nil)
        precondition(archive.advice()?.plan.isEmpty == true)
        let check = CleanupCheck(path: known, checkedAt: now, scanAt: scan.at, bytes: 42, eligibleForDialog: true, reasons: [])
        let blocked = removeConfirmed([known], checks: [check], stamps: [known: marker])
        precondition(blocked.removed.isEmpty && blocked.refused[known] != nil)
        try Data("defekt".utf8).write(to: archive.folder.appendingPathComponent("behalten.json"))
        precondition(Protection.read().unreadable && archive.advice()?.plan.isEmpty == true)
        try Protection().save(to: archive.folder)
        precondition(archive.advice()?.plan == ["tmp"])
        try FileManager.default.moveItem(atPath: known, toPath: known + "-alt")
        try FileManager.default.createDirectory(atPath: known, withIntermediateDirectories: false)
        precondition(archive.advice()?.plan.isEmpty == true)
        print("Schutzliste, geänderte Identität, defekte Daten, Frist und Geräte-Backups geprüft.")

        func projectEntry(_ suffix: String, _ amount: Int64) -> Entry {
            Entry(path: root + suffix, bytes: amount * mib, newBytes: 0, group: "", kind: "dir")
        }
        let one = "/.codex/worktrees/eins/nord"
        let two = "/Worktrees/nord/zwei"
        var previous = scan
        previous.entries = [projectEntry(one, 100), projectEntry(two, 90)]
        var next = previous
        next.entries = [projectEntry(one, 300), projectEntry(one + "/builds", 270), projectEntry(two, 20),
                        projectEntry("/Documents/Code-Projekte/nord", 40)]
        let projects = ProjectDelta.compare(previous, next)
        precondition(projects.count == 1 && projects[0].amount == 170*mib && projects[0].approximate)
        next.denied.append(Denial(path: root + one + "/teil", reason: "Test"))
        next.deniedCount += 1
        precondition(ProjectDelta.compare(previous, next).first?.amount == -30*mib)
        next.partial = true
        precondition(ProjectDelta.compare(previous, next).isEmpty)
        print("Projektbilanz über drei Arbeitsordner ohne doppelte Unterordner geprüft.")
        precondition(ProjectRoot(root + "/tmp/kopie" + one) == nil)
        precondition(ProjectRoot(root + "/Backups/Documents/Code-Projekte/falsch") == nil)
        precondition(ProjectRoot(root + "/Code-Projekte/Kiosk/.next")?.name == "Kiosk")
        precondition(ProjectRoot(root + one + "/Unterordner" + two)?.path == root + one)
        let custom = root + "/Kunden/Entwicklung"
        let sample = custom + "/Nord"
        let folders = ProjectFolders.shared
        let folderDB = try AgentStore(archive.folder,write:true)
        func selectParent(_ path: String, remove: Bool) throws {
            try folders.update(path,remove:remove,db:folderDB,revision:folderDB.revision())
        }
        try FileManager.default.createDirectory(atPath:sample + "/.git", withIntermediateDirectories:true)
        let alias = root + "/Alias"
        try FileManager.default.createSymbolicLink(atPath:alias,withDestinationPath:custom)
        let subfolder = sample + "/Sources"
        try FileManager.default.createDirectory(atPath:subfolder, withIntermediateDirectories:true)
        for invalid in [root, root+"/Documents", root+"/Library", root+"/Backups", root+"/Worktrees", alias, subfolder] {
            do {
                try selectParent(invalid,remove:false)
                preconditionFailure("Unzulässige Auswahl: " + invalid)
            } catch is ProjectFolders.Issue {}
        }
        let originalRevision = try folderDB.revision()
        do {
            try folders.update(custom,remove:false,db:folderDB,revision:originalRevision + 1)
            preconditionFailure("Veraltete Regelversion akzeptiert")
        } catch let err as AgentError where err.code == "snapshot_changed" {}
        folders.reload()
        precondition(folders.paths.isEmpty && !folders.unreadable)
        try selectParent(custom,remove:false)
        let currentRevision = try folderDB.revision()
        precondition(currentRevision == originalRevision + 1)
        try FileManager.default.createDirectory(atPath:custom + "/Unterordner", withIntermediateDirectories:true)
        folders.reload()
        precondition(folders.paths == [custom] && ProjectRoot.all().contains(sample))
        precondition(ProjectRoot(sample + "/Sources/Projekt")?.name == "Nord")
        precondition(ProjectRoot(custom + "-alt/Nord") == nil && ProjectRoot(custom + "/Film.fcpbundle") == nil)
        do {
            try selectParent(custom+"/Unterordner",remove:false)
            preconditionFailure("Zwei Zuordnungen für denselben Pfad")
        } catch ProjectFolders.Issue.intersecting {}
        try FileManager.default.moveItem(atPath:custom,toPath:custom+"-alt")
        try FileManager.default.createDirectory(atPath:sample,withIntermediateDirectories:true)
        folders.reload()
        precondition(ProjectRoot(sample) == nil)
        do {
            try folders.update(custom,remove:true,db:folderDB,revision:originalRevision)
            preconditionFailure("Veraltete Regelversion beim Entfernen akzeptiert")
        } catch let err as AgentError where err.code == "snapshot_changed" {}
        folders.reload()
        precondition(folders.paths == [custom] && folders.active.isEmpty && !folders.unreadable)
        try selectParent(custom,remove:true)
        folders.reload()
        precondition(folders.paths.isEmpty && FileManager.default.fileExists(atPath:sample))
        let solo = root + "/Documents/Katalog"
        try FileManager.default.createDirectory(atPath:solo + "/.git", withIntermediateDirectories:true)
        try selectParent(solo,remove:false)
        folders.reload()
        let registered = try ProjectFolders.contains(root:solo,db:folderDB)
        let neighbour = try ProjectFolders.contains(root:solo+"2",db:folderDB)
        precondition(registered && !neighbour && ProjectRoot.all().contains(solo))
        precondition(ProjectRoot(solo+"/Sources/Entry")?.name == "Katalog" && ProjectRoot(solo+"2") == nil)
        try FileManager.default.moveItem(atPath:solo + "/.git", toPath:solo + "/kept")
        folders.reload()
        precondition(folders.active.isEmpty && ProjectRoot(solo+"/Sources") == nil)
        try selectParent(solo,remove:true)
        let side = "/Documents/Code-Projekte/nord"
        var initial = previous
        initial.at = now - 7_000
        initial.entries += [projectEntry(one + "/builds", 90), projectEntry(one + "/builds/demo/.git", 50)]
        var middle = initial
        middle.at = now - 4_000
        middle.entries = [projectEntry(one, 800), projectEntry(two, 90), projectEntry("/Worktrees/nord/kurz", 300)]
        var end = next
        end.at = now
        end.partial = false
        end.denied = []
        end.deniedCount = 0
        end.entries.append(projectEntry(side + "/game/.godot/imported", 30))
        let samples = [initial, middle, end].map(ProjectSample.init)
        let day = ProjectReport(samples: samples, hours: 24)!
        let nord = day.rows[0]
        precondition(day.from == initial.at && day.to == now && nord.bytes == 360*mib && nord.delta == 170*mib)
        precondition(nord.parts.compactMap(\.delta).reduce(0,+) == 170*mib)
        precondition(nord.parts.first { $0.name == "Builds" }?.delta == 180*mib)
        precondition(nord.parts.first { $0.name == "Godot-Importe" }?.bytes == 30*mib)
        precondition(nord.jump?.gain == 1000*mib && nord.jump?.from == initial.at && nord.jump?.to == middle.at)
        precondition(nord.peak?.bytes == 1190*mib && nord.peak?.at == middle.at)
        precondition(ProjectWatch(day, limit: 100*mib).leaders.first?.alert == true)
        precondition(ProjectWatch(day, limit: 160*mib).leaders.first?.alert == false)
        precondition(ProjectWatch(day, limit: 0).leaders.first?.alert == false)
        precondition(ProjectReport(samples: [samples[0]], hours: 6)?.rows.first?.delta == nil)
        end.denied = next.denied
        end.deniedCount = 1
        let gaps = ProjectReport(samples: [samples[0], ProjectSample(end)], hours: 24)!.rows[0]
        precondition(gaps.excluded == 1 && gaps.delta == -30*mib && gaps.points.last?.bytes == 60*mib)
        end.partial = true
        precondition(ProjectReport(samples: [samples[0], ProjectSample(end)], hours: 6)?.rows.first?.delta == nil)
        let legacySettings = try JSONDecoder().decode(Settings.self, from: Data(#"{"target":9000000000}"#.utf8))
        precondition(legacySettings.target == 9*gb && legacySettings.growthLimit == 5*gb)
        let stalls = (1...6).map { BlockedFolder(path: root + "/Worktrees/nord/\($0)", since: now-4000, reason: "") }
        let other = BlockedFolder(path: root + "/other", since: now-7000, reason: "")
        let old = BlockedFolder(path: root + "/provider", since: now-9000, reason: "")
        let retry = retryPaths(stalls + [other, old], now: now, provider: old.path)
        precondition(retry.count == 4 && !retry.contains(old.path) && retry.contains(other.path))
        let tools = ["/.cache/uv/archive/pkg", "/Library/pnpm/store/partial", "/Library/Developer/Xcode/DerivedData/app",
                     "/.cache/uv/archive/service", "/.cache/uv/archive/deep", "/.cache/uv/archive/last"]
        let cacheStalls = tools.enumerated().map { n, path in BlockedFolder(path:root+path,since:now-5000+n,reason:"") }
        let queued = (1...174).map { BlockedFolder(path:root + "/other/\($0)",since:now-8000,reason:"") }
        let recovering = retryPaths(queued + cacheStalls + [old],now:now,provider:old.path)
        precondition(recovering.count == 6 && cacheStalls.prefix(5).allSatisfy { recovering.contains($0.path) })
        let mixed = retryPaths(queued + cacheStalls + stalls,now:now,provider:old.path)
        precondition(mixed.count == 6 && stalls.prefix(3).allSatisfy { mixed.contains($0.path) })
        precondition(cacheStalls.prefix(2).allSatisfy { mixed.contains($0.path) })
        let early = BlockedFolder(path:root + "/.cache/uv/wait",since:now-10,reason:"")
        precondition(retryPaths([early,old],now:now,provider:old.path).isEmpty)
        precondition(ResidueCollector.knownTool(root + "/.cache/uv-other/foo") == nil)
        try archive.save([other, old])
        rememberBlocked(initial, archive: archive, retry: [other.path])
        precondition(archive.blocked().map(\.path) == [old.path])
        print("Projektgrößen, Spitzen, Warnungen, Messlücken, Wiederholungen und alte Einstellungen geprüft.")
        try archive.save(scan)
        try archive.save([first, second, third], now: now)
        let report = agentReport(archive: archive, now: now)
        let balance = report.probeBalance!
        precondition(balance.from == scan.at && balance.to == third.at && report.latestPathAt == third.at)
        precondition(balance.measuredGrowth == 320 * mib && balance.openFreeLoss == 1_200 * mib)
        precondition(balance.comparedRoots == 2 && report.pendingFreeLoss != nil)
        let partial = probe(now, 3_480, known, 10 * mib, complete: false)
        let afterPartial = probeBalance(scan: scan, probes: [first, second, third, partial])!
        precondition(afterPartial.comparedRoots == 1 && afterPartial.measuredGrowth == 20 * mib)
        let parent = probe(now, 3_480, root, scan.visible + 320 * mib)
        let combined = probeBalance(scan: scan, probes: [first, second, third, parent])!
        precondition(combined.comparedRoots == 1 && combined.measuredGrowth == 320 * mib)
        print("FSEvents erkennt den neuen Ordner. Der Agentenbericht erhält den offenen Verlust nach weiteren und unvollständigen Messungen.")
    }
}
