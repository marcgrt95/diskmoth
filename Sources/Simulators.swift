import Darwin
import Foundation

/// One simulated device as it lies on the disk. Reading needs neither Xcode nor simctl.
struct SimDevice: Codable, Equatable {
    struct App: Codable, Equatable { let name, id, path: String }
    let udid, name, runtime, path: String
    /// Off is the only state in which the content may go.
    let off: Bool
    let apps: [App]
    /// Last change of the device file or of the data of any app.
    let changed: Int
    /// The folder that a reset replaces. Another number afterwards is the proof that something happened.
    let data: UInt64
    var own: Int64?
    var ownUpper = false, ownPartial = false
    var measuredAt: Int?

    /// What the dialog names. Another app, another content folder or another device needs another dialog.
    var identity: String { digest([udid,name,runtime,path,String(data)]+apps.flatMap { [$0.id,$0.path] }) }

    static var folder: String { ProjectRoot.home+"/Library/Developer/CoreSimulator/Devices" }

    static func all(_ folder: String = folder) -> [SimDevice] {
        ((try? FileManager.default.contentsOfDirectory(atPath:folder)) ?? []).sorted().compactMap { read(folder+"/"+$0) }
    }

    static func read(_ path: String) -> SimDevice? {
        let udid = (path as NSString).lastPathComponent
        var folder = stat(), data = stat(), file = stat()
        guard UUID(uuidString:udid) != nil, udid == udid.uppercased(),
              lstat(path,&folder) == 0, folder.st_mode & S_IFMT == S_IFDIR, folder.st_uid == getuid(),
              lstat(path+"/data",&data) == 0, data.st_mode & S_IFMT == S_IFDIR,
              lstat(path+"/device.plist",&file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_size < 1_000_000,
              let plist = NSDictionary(contentsOfFile:path+"/device.plist"), plist["UDID"] as? String == udid,
              plist["isDeleted"] as? Bool != true else { return nil }
        var changed = max(file.st_mtimespec.tv_sec,data.st_mtimespec.tv_sec)
        for kind in ["Bundle/Application","Data/Application","Shared/AppGroup"] {
            for name in names(path+"/data/Containers/"+kind) {
                for inner in ["","/Documents","/Library"] {
                    var st = stat()
                    if lstat(path+"/data/Containers/"+kind+"/"+name+inner,&st) == 0 { changed = max(changed,st.st_mtimespec.tv_sec) }
                }
            }
        }
        let place = path+"/data/Containers/Bundle/Application"
        let apps = names(place).flatMap { box in
            names(place+"/"+box).filter { $0.hasSuffix(".app") }.map { name -> App in
                let app = place+"/"+box+"/"+name, facts = BundleFacts.read(app)
                return App(name:String((facts?.name ?? (name as NSString).deletingPathExtension).prefix(60)),id:facts?.id ?? "",path:app)
            }
        }.sorted { ($0.name,$0.path) < ($1.name,$1.path) }
        let words = (plist["runtime"] as? String ?? "").components(separatedBy:".").last?.split(separator:"-") ?? []
        let runtime = [words.first.map(String.init) ?? "",words.dropFirst().joined(separator:".")].filter { !$0.isEmpty }.joined(separator:" ")
        return SimDevice(udid:udid,name:String((plist["name"] as? String ?? "Simulator").prefix(60)),runtime:runtime,path:path,
                         off:plist["state"] as? Int == 1,apps:apps,changed:changed,data:UInt64(data.st_ino))
    }
    private static func names(_ path: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath:path)) ?? []).sorted() }

    /// Reuse only a recent estimate, never a previous decision or a list of apps.
    func recentSize(at now: Int) -> Bool {
        guard let measured = measuredAt else { return false }
        return measured > now-OwnSize.lifetime && measured <= now
    }

    func matchesSize(of old: SimDevice, at now: Int) -> Bool {
        guard let measured = old.measuredAt, measured > 0, measured <= now,
              let bytes = old.own, bytes >= 0 else { return false }
        return data == old.data && changed == old.changed && apps == old.apps &&
            path == old.path && udid == old.udid && runtime == old.runtime
    }

    func acceptsSize(of old: SimDevice, at now: Int) -> Bool {
        matchesSize(of:old,at:now) && off == old.off && old.recentSize(at:now)
    }

    /// Seen as a stack with one package, so the same reading serves both.
    var stack: Stack {
        Stack(id:"sim_"+udid,sign:.product,title:name,place:path,members:[.init(path:path,bytes:0,files:0,born:0,changed:changed,folder:true)],
              count:1,bytes:0,restingBytes:0,restingCount:0,days:[])
    }
    mutating func measure(_ cancelled: () -> Bool = { false }) {
        guard let size = try? OwnSize.read(stack,cancelled:cancelled) else { return }
        own = size.bytes; ownUpper = size.upper; ownPartial = size.partial; measuredAt = epoch()
    }
}

/// The only way to reset a device: one UDID, one confirmed dialog, one command, and a look at the result.
struct SimReset {
    enum Outcome: String, Codable { case done, declined, waiting, changed, gone, refused, noEffect = "no_effect", unavailable }
    struct Report: Equatable {
        let outcome: Outcome
        /// Reason of a wait, or the last words of the tool.
        var detail = ""
        var name = ""
        var action = ""
        /// Own space before minus own space after.
        var bytes: Int64 = 0
        var before, after: Int64?
        var freed: Int64? { before.flatMap { a in after.map { $0-a } } }
    }
    typealias Tool = (_ arguments: [String]) -> (status: Int32,output: Data)?

    /// A test may only ever name a set of its own. The person's devices need no set, that is the default.
    static func arguments(_ words: [String],_ device: SimDevice) -> [String]? {
        guard Archive.testLocation != nil else { return device.path.hasPrefix(SimDevice.folder+"/") ? ["simctl"]+words:nil }
        guard Archive.permitsTestConfirmation(paths:[device.path]) else { return nil }
        return ["simctl","--set",(device.path as NSString).deletingLastPathComponent]+words
    }
    /// Without developer tools xcrun would open a dialog of the system, so the folder is asked for first.
    static let xcrun: Tool = { words in
        guard execute("/usr/bin/xcode-select",["-p"])?.status == 0 else { return nil }
        return execute("/usr/bin/xcrun",words,timeout:180)
    }

    /// Why a device has to wait. Programs count that run in it, that hold its files or that build and test right now.
    static func hold(_ device: SimDevice,_ archive: Archive,_ activity: Activity? = nil) -> String? {
        hold(device,Protection.read(from:archive.folder),activity)
    }

    static func building(_ now: Activity) -> Bool {
        now.isRunning(["xcodebuild","xctest","XCTRunner"]) || now.processes.contains { $0.name.hasSuffix("-Runner") }
    }

    static func hold(_ device: SimDevice,_ protection: Protection,_ activity: Activity?,build: Bool? = nil) -> String? {
        guard !protection.unreadable else { return "policy_unreadable" }
        if protection.paths.contains(where:{ overlaps($0,device.path) }) ||
            protection.preferences.contains(where:{ $0.effect != "prefer" && $0.matches(device.path,"simulator") }) { return "keep" }
        guard device.off else { return "booted" }
        let now = activity ?? Activity.capture(under:[device.path])
        guard now.processListRead, now.openFilesRead else { return "activity_unknown" }
        if build ?? building(now) { return "build_running" }
        // Services of the simulator itself look into every device now and then. Programs inside have their files here.
        if !now.users(of:device.path).isEmpty || now.processes.contains(where:{ isUnder(readablePath($0.path),device.path) }) { return "process_open" }
        return nil
    }

    /// The tool knows the state that counts. It also refuses a running device by itself.
    private static func state(_ device: SimDevice,_ tool: Tool) -> (state: String?,missing: Bool) {
        guard let words = arguments(["list","devices","-j"],device), let answer = tool(words), answer.status == 0,
              let body = (try? JSONSerialization.jsonObject(with:answer.output)) as? JSONObject,
              let groups = body["devices"] as? [String:[JSONObject]] else { return (nil,true) }
        return (groups.values.flatMap { $0 }.first { $0["udid"] as? String == device.udid }?["state"] as? String,false)
    }

    static func perform(_ udid: String,archive: Archive,folder: String = SimDevice.folder,tool: Tool = xcrun,
                        free: () -> Int64? = { capacity(at:scanRoot)?.free },activity: (SimDevice) -> Activity? = { _ in nil },confirm: (SimDevice) -> Bool) -> Report {
        guard UUID(uuidString:udid) != nil, var shown = SimDevice.read(folder+"/"+udid) else { return Report(outcome:.gone) }
        if let code = hold(shown,archive,activity(shown)) { return Report(outcome:.waiting,detail:code,name:shown.name) }
        let first = state(shown,tool)
        guard !first.missing else { return Report(outcome:.unavailable,name:shown.name) }
        guard first.state == "Shutdown" else { return Report(outcome:first.state == nil ? .gone:.waiting,detail:"booted",name:shown.name) }
        shown.measure()
        guard shown.own != nil else { return Report(outcome:.refused,detail:"unreadable",name:shown.name) }
        guard confirm(shown) else { return Report(outcome:.declined,name:shown.name) }

        // The dialog can stand open for hours. Everything is asked again, the state last.
        func look() -> Report? {
            guard let now = SimDevice.read(shown.path) else { return Report(outcome:.gone,name:shown.name) }
            if let code = hold(now,archive,activity(now)) { return Report(outcome:.waiting,detail:code,name:shown.name) }
            guard now.identity == shown.identity else { return Report(outcome:.changed,name:shown.name) }
            let last = state(now,tool)
            guard !last.missing else { return Report(outcome:.unavailable,name:shown.name) }
            guard last.state == "Shutdown" else { return Report(outcome:last.state == nil ? .gone:.waiting,detail:"booted",name:shown.name) }
            return nil
        }
        if let stop = look() { return stop }
        guard let words = arguments(["erase",shown.udid],shown) else { return Report(outcome:.refused,detail:"outside",name:shown.name) }
        let before = free(), answer = tool(words)

        // The return value alone proves nothing. The content folder has to be another one, and the apps have to be gone.
        guard var now = SimDevice.read(shown.path) else { return Report(outcome:.gone,name:shown.name,before:before,after:free()) }
        guard now.data != shown.data, shown.apps.allSatisfy({ access($0.path,F_OK) != 0 }) else {
            return Report(outcome:answer?.status == 0 ? .noEffect:.refused,detail:now.off ? "":"booted",name:shown.name)
        }
        now.measure()
        let bytes = max(0,(shown.own ?? 0)-(now.own ?? shown.own ?? 0))
        var after = free()
        // APFS returns blocks shortly after the last name is gone.
        for _ in 0..<12 where (after ?? 0)-(before ?? 0) < bytes*9/10 { usleep(500_000); after = free() }
        return Report(outcome:.done,name:shown.name,action:randomID("sim_"),bytes:bytes,before:before,after:after)
    }
}

/// The words of the confirmation. Kept apart from AppKit so that a test can read every case.
struct SimDialog {
    let title, text, list: String
    let button = dm("Daten löschen und zurücksetzen")

    init(_ d: SimDevice) {
        title = dm("„\(d.name)“ zurücksetzen?")
        let names = d.apps.map(\.name)
        text = [
            dm("Du sparst \(d.ownUpper ? dm("bis zu "):d.ownPartial ? dm("mindestens "):dm("etwa "))\(format(d.own ?? 0)). Gelöschte Daten landen nicht im Papierkorb."),
            names.isEmpty ? dm("Auf dem Gerät ist keine eigene App installiert. Du löschst alle Einstellungen, Fotos und anderen Daten auf dem Gerät endgültig.")
                :dm("Du löschst \(names.count == 1 ? "1 App":"\(names.count) Apps") samt allen Testdaten, Anmeldungen und Einstellungen. Das lässt sich nicht rückgängig machen."),
            dm("Das Gerät selbst bleibt in Xcode. Nach dem nächsten Start belegt es wieder einige GB."),
            dm("DiskMoth prüft direkt vor dem Zurücksetzen noch einmal, ob das Gerät ausgeschaltet ist und niemand damit arbeitet.")
        ].joined(separator:"\n\n")
        let head = [d.name,d.runtime,d.udid].filter { !$0.isEmpty }.joined(separator:" · ")
        let lines = d.apps.map { app in app.id.isEmpty ? app.name:app.name+" · "+app.id }
        list = dm("Gerät\n")+head+"\n\n"+(lines.isEmpty ? dm("Keine eigene App"):dm("Das löschst du\n")+lines.joined(separator:"\n"))
    }
}

/// Reads the devices in the background and runs one confirmed reset.
final class SimDesk {
    struct State: Codable, Equatable {
        struct Item: Codable, Equatable {
            var device: SimDevice
            /// Nothing means ready.
            var hold: String?
        }
        struct Result: Codable, Equatable { let name, outcome, detail: String; let bytes: Int64; let freed: Int64?; let at: Int }
        var items = [Item]()
        var measuring = false
        /// The device in work, and whether its dialog is open.
        var active: String?
        var open = false
        var result: Result?
    }
    static let name = "simulatoren.json"

    private let archive: Archive
    private let changed: (State) -> Void
    private let queue = DispatchQueue(label:"io.github.marcgrt95.diskmoth.simulator",qos:.utility)
    private let lock = NSLock()
    private var stopped = false
    private var state = State()
    private var sizes = [String:SimDevice]()

    init(_ archive: Archive,changed: @escaping (State) -> Void) { self.archive = archive; self.changed = changed }

    private var halted: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    private func flag(_ on: Bool) { lock.lock(); stopped = on; lock.unlock() }
    func stop() { flag(true) }

    /// Restore sizes once for the background preview only. A CLI scan and
    /// the confirmation path still measure devices independently.
    private var restored = false
    func refresh(measure: Bool = false) {
        flag(false)
        queue.async { [self] in
            if !restored {
                restored = true
                let saved = archive.small([State.Item].self,Self.name,most:4*mib) ?? []
                let now = epoch()
                for item in saved where !item.device.ownPartial && item.device.off &&
                    item.device.recentSize(at:now) {
                    sizes[item.device.udid] = item.device
                }
            }
            look(measure)
        }
    }

    private func look(_ measure: Bool) {
        let devices = SimDevice.all(), now = epoch()
        let activity = devices.contains(where:\.off) ? Activity.capture(under:devices.map(\.path)):nil
        let build = activity.map(SimReset.building)
        let due = devices.filter { d in
            guard let old = sizes[d.udid] else { return true }
            // Retain the last known estimate in memory during remeasurement.
            if !d.matchesSize(of:old,at:now) { sizes[d.udid] = nil; return true }
            return !d.acceptsSize(of:old,at:now)
        }

        // All cards belong to one observation. A progress update changes
        // sizes only, not the policy or the list of processes.
        func cards() -> [State.Item] {
            guard !devices.isEmpty else { return [] }
            let protection = Protection.read(from:archive.folder)
            return devices.map { d in
                .init(device:d,hold:SimReset.hold(d,protection,activity,build:build))
            }
        }
        var snapshot = cards()
        func show() {
            state.items = snapshot.map { item in
                var item = item
                if let old = sizes[item.device.udid] {
                    item.device.own = old.own; item.device.ownUpper = old.ownUpper
                    item.device.ownPartial = old.ownPartial; item.device.measuredAt = old.measuredAt
                }
                return item
            }.sorted { a,b in (a.device.own ?? 0) == (b.device.own ?? 0) ? a.device.udid < b.device.udid:(a.device.own ?? 0) > (b.device.own ?? 0) }
            changed(state)
        }
        state.measuring = measure && !due.isEmpty
        show()
        if state.measuring {
            var next = 0.0
            for var d in due {
                if halted { break }
                d.measure { self.halted }
                if d.own != nil { sizes[d.udid] = d }
                let uptime = ProcessInfo.processInfo.systemUptime
                if uptime >= next { show(); next = uptime+0.5 }
            }
            state.measuring = false
            snapshot = cards()
            show()
        }
        archive.keep(state.items,Self.name)
    }

    /// A scan from the terminal waits for the complete answer.
    func complete() { queue.sync { look(true) } }

    func run(_ udid: String,confirm: @escaping (SimDevice) -> Bool,done: @escaping (SimReset.Report) -> Void) {
        flag(true)
        queue.async { [self] in
            flag(false)
            state.active = udid; state.result = nil; changed(state)
            let report = SimReset.perform(udid,archive:archive) { device in
                self.state.open = true; self.changed(self.state)
                defer { self.state.open = false; self.changed(self.state) }
                return confirm(device)
            }
            state.active = nil
            if report.outcome != .declined {
                state.result = .init(name:report.name,outcome:report.outcome.rawValue,detail:report.detail,bytes:report.bytes,freed:report.freed,at:epoch())
            }
            sizes[udid] = nil
            done(report)
            look(true)
        }
    }

    /// For agents: the same cards, no way to act.
    static func report(_ archive: Archive) -> AgentResponse {
        guard let items = archive.small([State.Item].self,name,most:4*mib) else {
            return AgentResponse(["total":0,"items":[],"decision":Decision.make("simulators",nil,"index_missing","index_missing",dm("Die Simulatoren sind noch nicht gemessen."),["trigger":"next_scan"])])
        }
        let ready = items.filter { $0.hold == nil }
        let rows = items.prefix(8).map { item -> JSONObject in
            let d = item.device
            return ["udid":d.udid,"name":d.name,"runtime":d.runtime,"state":item.hold == nil ? "ready":"waiting","reason":nullable(item.hold),
                    "ownBytes":nullable(d.own),"ownIsUpperBound":d.ownUpper,"ownIsLowerBound":d.ownPartial,"apps":d.apps.count,"appNames":d.apps.prefix(4).map { String($0.name.prefix(32)) },"changedAt":d.changed]
        }
        return AgentResponse(["total":items.count,"items":rows,
            "decision":Decision.make("simulators",items.compactMap(\.device.measuredAt).min(),items.isEmpty ? "empty":ready.isEmpty ? "waiting":"ready",ready.isEmpty ? "nothing_ready":"confirmation_required",
                items.isEmpty ? dm("Keine Simulatoren gefunden."):dm("Nur der Nutzer kann den Simulator in der App zurücksetzen. Das Gerät bleibt erhalten. DiskMoth entfernt die Apps und ihre Testdaten."),
                ["unmeasuredCount":items.filter { $0.device.own == nil }.count,"ownBytes":items.reduce(Int64(0)) { $0+($1.device.own ?? 0) },"readyBytes":ready.reduce(Int64(0)) { $0+($1.device.own ?? 0) },"confirm":"app"])])
    }
}
