import Darwin
import Foundation

/// Why the last run did not end by itself. Shown until the person has read it.
struct Outage: Codable, Equatable {
    static let name = "ausfall.json"
    /// crash: macOS wrote a report. killed: ended from outside, no report. restart: the Mac itself went down.
    /// open: the report may still come.
    enum Kind: String, Codable { case crash, killed, restart, open }
    let from, to: Int
    var kind: Kind
    var signal, place, stack: String?
    /// Automatic starts within the last hour, and whether that was the limit.
    var restarts = 0
    var stopped = false

    var title: String { dm("DiskMoth war weg") }
    var text: String {
        var parts = [dm("\(period) hat DiskMoth nicht gemessen.")]
        switch kind {
        case .crash: parts.append(dm("Ursache: \(Self.word(signal))\(place.map { dm(", Stelle: \($0)") } ?? "")."))
        case .killed: parts.append(dm("DiskMoth wurde von außen beendet. Es gibt keinen Absturzbericht."))
        case .restart: parts.append(dm("Der Mac hat sich ausgeschaltet oder neu gestartet, bevor sich DiskMoth beenden konnte."))
        case .open: parts.append(dm("Die Ursache steht noch nicht fest."))
        }
        if let stack { parts.append(dm("Zu diesem Zeitpunkt lief die Prüfung für den Stapel \(stack). DiskMoth überspringt ihn, bis du die Prüfung selbst wieder startest.")) }
        if stopped { parts.append(dm("Nach drei Neustarts in einer Stunde startet DiskMoth nicht mehr automatisch.")) }
        return parts.joined(separator:" ")
    }
    private var period: String {
        let days = !Calendar.current.isDate(Date(timeIntervalSince1970:Double(from)),inSameDayAs:Date(timeIntervalSince1970:Double(to)))
        return dm("Von \(clock(from,day:days)) bis \(clock(to,day:days)) Uhr")
    }
    static func word(_ signal: String?) -> String {
        switch signal {
        case "SIGTRAP","SIGILL": return dm("Programmfehler (\(signal!))")
        case "SIGSEGV","SIGBUS": return dm("Zugriff auf einen ungültigen Speicherbereich (\(signal!))")
        case "SIGABRT": return dm("Abbruch wegen eines internen Fehlers (SIGABRT)")
        case let other?: return dm("Absturz (\(other))")
        case nil: return dm("Absturz")
        }
    }
}

/// The report that macOS writes for a crash. Only the few fields that name the run and the cause are used.
struct CrashReport: Equatable {
    let at: Int
    let signal: String?
    let place: String?

    static let folder = NSHomeDirectory()+"/Library/Logs/DiagnosticReports"

    /// `start` is the start mark of the process, so a reused number never matches.
    static func find(pid: Int32,start: String,since: Int,executable: String,folder: String = folder) -> CrashReport? {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath:folder)) ?? []).filter { $0.hasPrefix(executable+"-") && $0.hasSuffix(".ips") }
        for name in names.sorted(by:>).prefix(40) {
            var st = stat()
            let path = folder+"/"+name
            guard lstat(path,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size < 16*Int64(mib), st.st_mtimespec.tv_sec >= since-5,
                  let data = try? Data(contentsOf:URL(fileURLWithPath:path)), let cut = data.firstIndex(of:10),
                  let body = (try? JSONSerialization.jsonObject(with:data[(cut+1)...])) as? JSONObject,
                  (body["pid"] as? NSNumber)?.int32Value == pid, (body["procStartAbsTime"] as? NSNumber)?.stringValue == start else { continue }
            let signal = (body["exception"] as? JSONObject)?["signal"] as? String
            return CrashReport(at:st.st_mtimespec.tv_sec,signal:signal,place:place(body))
        }
        return nil
    }

    /// The topmost function of the program itself. Frames of the system say nothing about the cause.
    private static func place(_ body: JSONObject) -> String? {
        guard let threads = body["threads"] as? [JSONObject], let faulting = body["faultingThread"] as? Int, threads.indices.contains(faulting),
              let frames = threads[faulting]["frames"] as? [JSONObject], let images = body["usedImages"] as? [JSONObject] else { return nil }
        let own = images.firstIndex { $0["name"] as? String == body["procName"] as? String }
        guard let frame = frames.first(where:{ $0["imageIndex"] as? Int == own && own != nil }), let symbol = frame["symbol"] as? String else { return nil }
        return String(symbol.prefix { $0 != "(" }.filter { $0.isLetter || $0.isNumber || " ._:<>-".contains($0) }.prefix(80))
    }
}

/// Tells the next start how this one ended. Written at the start, renewed every minute, closed by every orderly end.
struct RunMark: Codable, Equatable {
    static let name = "laufzeit.json"
    let pid: Int32
    let start, boot, build, executable: String
    let at: Int
    var beat: Int
    var ended = false

    static var session: String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid",nil,&size,nil,0) == 0, size > 0, size < 256 else { return "" }
        var text = [CChar](repeating:0,count:size)
        return sysctlbyname("kern.bootsessionuuid",&text,&size,nil,0) == 0 ? String(cString:text):""
    }
    static var current: RunMark {
        RunMark(pid:getpid(),start:SessionGuard.processStart(getpid()) ?? "",boot:session,build:AgentStore.build,
                executable:(CommandLine.arguments[0] as NSString).lastPathComponent,at:epoch(),beat:epoch())
    }
    static func read(_ archive: Archive) -> RunMark? { archive.small(RunMark.self,name) }
    func same(_ other: RunMark?) -> Bool { other?.pid == pid && other?.start == start }
}

/// A stack during whose check the app went down. Skipped until a person asks for it or a new build arrives.
struct StackSkip: Codable, Equatable {
    static let name = "stapelabsturz.json", marker = "stapelmarke.json"
    let stackID, title, build: String
    let at: Int

    static func all(_ archive: Archive) -> [String:StackSkip] {
        let list = archive.small([StackSkip].self,name) ?? []
        return Dictionary(list.filter { $0.build == AgentStore.build }.map { ($0.stackID,$0) },uniquingKeysWith:{ a,_ in a })
    }
    /// Remembers the stack while `body` looks at it. A crash leaves the mark behind.
    static func guarded<T>(_ stack: Stack,_ archive: Archive,_ body: () throws -> T) rethrows -> T {
        archive.keep(StackSkip(stackID:stack.id,title:String(stack.title.prefix(80)),build:AgentStore.build,at:epoch()),marker)
        defer { archive.drop(marker) }
        return try body()
    }
    static func forget(_ id: String,_ archive: Archive) {
        archive.keep((archive.small([StackSkip].self,name) ?? []).filter { $0.stackID != id },name)
    }
}

/// The switch "Nach einem Absturz neu starten" and the starts that already happened.
struct RestartRule: Codable, Equatable {
    static let name = "neustart.json"
    static let most = 3, span = 3600
    var on = false
    var starts = [Int]()

    static func read(_ archive: Archive) -> RestartRule { archive.small(RestartRule.self,name) ?? RestartRule() }
    func recent(_ now: Int) -> Int { starts.filter { $0 <= now && now-$0 < Self.span }.count }
}

extension Archive {
    func small<T: Decodable>(_ type: T.Type,_ name: String,most: Int64 = 65_536) -> T? {
        let path = folder.appendingPathComponent(name).path
        var st = stat()
        guard lstat(path,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= most,
              let data = FileManager.default.contents(atPath:path) else { return nil }
        return try? JSONDecoder().decode(type,from:data)
    }
    func keep<T: Encodable>(_ value: T,_ name: String) {
        try? JSONEncoder().encode(value).write(to:folder.appendingPathComponent(name),options:.atomic)
    }
    func drop(_ name: String) { unlink(folder.appendingPathComponent(name).path) }
}

/// Knows how the last run ended, and lets a small second process start the app again after a crash.
final class Lifeline {
    private let archive: Archive
    private let reports: String
    private let lock = NSLock()
    private var mark: RunMark?
    private var watcher: pid_t = 0

    init(_ archive: Archive,reports: String = CrashReport.folder) { self.archive = archive; self.reports = reports }

    /// Called once by the process that owns the archive, before its own marks replace the old ones.
    func begin(lastPulse: Int? = nil,abandoned: (pid: Int32,start: String)? = nil) -> Outage? {
        let old = RunMark.read(archive), now = epoch(), new = RunMark.current
        let marked = archive.small(StackSkip.self,StackSkip.marker)
        defer {
            archive.drop(StackSkip.marker)
            lock.lock(); mark = new; lock.unlock()
            archive.keep(new,RunMark.name)
        }
        // Versions before 4.1 only left the number of their process behind, also after an update. Without a report
        // nobody can tell the one from the other, so only a report counts.
        let early = old == nil ? abandoned.flatMap { CrashReport.find(pid:$0.pid,start:$0.start,since:(lastPulse ?? now)-600,executable:"DiskMoth",folder:reports) }:nil
        guard old.map({ !$0.ended }) ?? (early != nil) else { return archive.small(Outage.self,Outage.name) }
        let rule = RestartRule.read(archive), count = rule.recent(now)
        var outage = Outage(from:old?.beat ?? lastPulse ?? now,to:now,kind:.open,restarts:count,stopped:rule.on && count >= RestartRule.most)
        // A report comes first: the app can crash long before the Mac goes down.
        if let old, let report = CrashReport.find(pid:old.pid,start:old.start,since:old.at,executable:old.executable,folder:reports) { outage.apply(report) }
        else if let old, old.boot != new.boot { outage.kind = .restart }
        else if let early { outage.apply(early) }
        // The Mac going down says nothing about the stack.
        if outage.kind != .restart, let marked, marked.build == AgentStore.build {
            outage.stack = marked.title
            var list = Array(StackSkip.all(archive).values.filter { $0.stackID != marked.stackID }.sorted { $0.at < $1.at }.suffix(49))
            list.append(marked)
            archive.keep(list,StackSkip.name)
            // No older answer about this stack may offer a package meanwhile.
            if var checks = archive.stackChecks() { checks.items.removeAll { $0.stackID == marked.stackID }; try? archive.save(checks) }
        }
        archive.keep(outage,Outage.name)
        previous = old
        return outage
    }
    private var previous: RunMark?

    /// macOS needs a moment for its report. Returns the finished answer, at the latest after `patience`.
    func settle(_ outage: Outage,patience: Int = 90) -> Outage {
        guard outage.kind == .open, let old = previous else { return outage }
        var result = outage
        for _ in 0..<patience {
            if let report = CrashReport.find(pid:old.pid,start:old.start,since:old.at,executable:old.executable,folder:reports) { result.apply(report); break }
            sleep(1)
        }
        if result.kind == .open { result.kind = .killed }
        if archive.small(Outage.self,Outage.name) != nil { archive.keep(result,Outage.name) }
        return result
    }

    func beat() { edit { $0.beat = epoch() } }
    /// An orderly end: the person, the end of the session, an update, or a request of the system.
    func end() { edit { $0.ended = true; $0.beat = epoch() } }
    private func edit(_ change: (inout RunMark) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard var now = mark, !now.ended, now.same(RunMark.read(archive)) else { return }
        change(&now); mark = now
        archive.keep(now,RunMark.name)
    }
    func read() { archive.drop(Outage.name) }

    var restarts: Bool { RestartRule.read(archive).on }
    func setRestarts(_ on: Bool) {
        var rule = RestartRule.read(archive)
        rule.on = on
        archive.keep(rule,RestartRule.name)
        watch()
    }

    /// Starts the second process while the switch is on. It has a session of its own, so it outlives a crash,
    /// inherits no descriptor and therefore no lock, and never shows a symbol.
    func watch() {
        guard restarts, let mark else { return }
        if watcher > 0, waitpid(watcher,nil,WNOHANG) == 0 { return }
        var attributes: posix_spawnattr_t?, actions: posix_spawn_file_actions_t?
        posix_spawnattr_init(&attributes); posix_spawn_file_actions_init(&actions)
        defer { posix_spawnattr_destroy(&attributes); posix_spawn_file_actions_destroy(&actions) }
        posix_spawnattr_setflags(&attributes,Int16(POSIX_SPAWN_SETSID|POSIX_SPAWN_CLOEXEC_DEFAULT))
        for fd in Int32(0)...2 { posix_spawn_file_actions_addopen(&actions,fd,"/dev/null",O_RDWR,0) }
        guard let program = Bundle.main.executablePath else { return }
        let words = [program,RestartGuard.command,String(mark.pid),mark.start]
        var arguments = words.map { strdup($0) }+[nil]
        defer { arguments.forEach { free($0) } }
        var pid: pid_t = 0
        if posix_spawn(&pid,program,&actions,&attributes,&arguments,environ) == 0 { watcher = pid }
    }
}

extension Outage {
    mutating func apply(_ report: CrashReport) { kind = .crash; signal = report.signal; place = report.place }
}

/// The second process. It waits for the end of the app and starts it again only after a crash that macOS confirms.
enum RestartGuard {
    static let command = "--waechter"

    enum Answer: Equatable { case no(String), start(Int) }

    /// Everything that speaks against a start, asked right before it.
    static func answer(_ archive: Archive,pid: Int32,start: String,now: Int,report: Bool) -> Answer {
        let rule = RestartRule.read(archive)
        guard rule.on else { return .no(dm("aus")) }
        guard let mark = RunMark.read(archive), mark.pid == pid, mark.start == start else { return .no(dm("läuft schon wieder")) }
        guard !mark.ended else { return .no(dm("ordentlich beendet")) }
        guard mark.boot == RunMark.session else { return .no(dm("Mac neu gestartet")) }
        guard report else { return .no(dm("kein Absturz")) }
        guard archive.owner() == nil, !archive.measuring else { return .no(dm("läuft schon wieder")) }
        let count = rule.recent(now)
        return count < RestartRule.most ? .start(count):.no(dm("dreimal in einer Stunde"))
    }

    static func wait(_ pid: Int32,_ start: String) {
        let queue = kqueue()
        guard queue >= 0 else { return }
        defer { close(queue) }
        var change = kevent(ident:UInt(pid),filter:Int16(EVFILT_PROC),flags:UInt16(EV_ADD|EV_ONESHOT),fflags:NOTE_EXIT,data:0,udata:nil), event = kevent()
        guard kevent(queue,&change,1,nil,0,nil) == 0 else { return }
        // The number may belong to somebody else by now.
        while SessionGuard.processStart(pid) == start {
            var limit = timespec(tv_sec:60,tv_nsec:0)
            let count = kevent(queue,nil,0,&event,1,&limit)
            if count > 0 || count < 0 && errno != EINTR { return }
        }
    }

    static func run(_ words: [String]) -> Int32 {
        guard words.count == 2, let pid = Int32(words[0]), pid > 1, let archive = try? Archive(create:false) else { return 2 }
        signal(SIGHUP,SIG_IGN)
        let start = words[1], bundle = Bundle.main.bundlePath
        wait(pid,start)
        guard bundle.hasSuffix(".app"), let mark = RunMark.read(archive), mark.pid == pid, !mark.ended else { return 0 }
        // A forced end leaves no report. Whoever chose it does not want the app back.
        var report: CrashReport?
        for _ in 0..<120 where report == nil {
            report = CrashReport.find(pid:pid,start:start,since:mark.at,executable:mark.executable)
            if report == nil { sleep(1) }
            // The person was faster. Nothing is left to wait for.
            guard RunMark.read(archive)?.same(mark) == true else { return 0 }
        }
        guard case let .start(count) = answer(archive,pid:pid,start:start,now:epoch(),report:report != nil) else { return 0 }
        sleep([2,15,60][min(count,2)])
        guard case .start = answer(archive,pid:pid,start:start,now:epoch(),report:true) else { return 0 }
        var rule = RestartRule.read(archive)
        rule.starts = rule.starts.filter { epoch()-$0 < RestartRule.span }+[epoch()]
        archive.keep(rule,RestartRule.name)
        // Without a new instance: if the person was faster, macOS only points at the running app.
        let environment = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("DISKMOTH_") }.sorted { $0.key < $1.key }
        let opened = execute("/usr/bin/open",["-g"]+environment.flatMap { ["--env",$0.key+"="+$0.value] }+[bundle,"--args","--background"],timeout:60)
        return opened?.status == 0 ? 0:1
    }
}
