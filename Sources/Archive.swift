import Foundation
import Compression

struct Settings: Codable {
    // Zero disables the personal reserve. It never means "target reached".
    let target: Int64
    private let explicitTarget: Bool
    // Older settings omit the threshold. Zero explicitly disables the warning.
    var projectLimit: Int64?
    var growthLimit: Int64 { projectLimit ?? (5 * gb) }
    var reserve: Int64? { target > 0 ? target : nil }
    var cleanupMode: String { reserve == nil ? "maximize" : "target" }

    init(target: Int64 = 0, projectLimit: Int64? = nil) {
        self.target = max(0, target)
        explicitTarget = target > 0
        self.projectLimit = projectLimit
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let saved = try fields.decodeIfPresent(Int64.self, forKey: .target) ?? 0
        let explicit = try fields.decodeIfPresent(Bool.self, forKey: .explicitTarget)
        // Old versions wrote 200 GB even when only the project warning changed.
        // Migration is read-only. A later deliberate choice of 200 GB round-trips.
        self.init(target: saved == 200 * gb && explicit != true ? 0 : saved,
                  projectLimit: try fields.decodeIfPresent(Int64.self, forKey: .projectLimit))
    }

    func missing(free: Int64?) -> Int64? {
        guard let reserve, let free, free >= 0 else { return nil }
        return max(0, reserve - free)
    }
}

struct ProbeRoot: Codable {
    var path: String
    var bytes: Int64
    var before: Int64?
    var complete: Bool
}

/// A targeted re-measurement of the folders that changed while free space jumped.
struct Probe: Codable {
    var at: Int
    var reason: String
    var free: Int64
    var drop: Int64
    var seconds: Int
    /// End of the measurement the growth is compared against (full scan or earlier probe).
    var since: Int
    var roots: [ProbeRoot]
    var changes: [Change]
}

/// One cleanup step with the estimate made before and the space measured after.
struct ActionRecord: Codable {
    var id: String
    var planID: String?
    var at: Int
    var title: String
    var paths: [String]
    /// "delete": removed by DiskMoth after confirmation. "extern": done in another app.
    var kind: String
    var low: Int64?
    var high: Int64?
    var open: Bool
    var freeBefore: Int64
    var freeAfter: Int64?
    var settledAt: Int?
    var pathBefore: Int64?
    var pathAfter: Int64?
    var failed: [String]?
}

struct MarkRoot: Codable {
    var path: String
    var bytes: Int64
    var entries: [Entry]
    var partial: Bool
}

/// A named starting point for a before/after comparison, for example around a build.
struct Mark: Codable {
    var name: String
    var at: Int
    var free: Int64
    var roots: [MarkRoot]
}

struct BlockedFolder: Codable {
    var path: String
    var since: Int
    var reason: String
    var failures: Int?

    var retryAt: Int {
        let delay = [3_600, 21_600, 86_400, 7 * 86_400][min(4, max(1, failures ?? 1)) - 1]
        return since + delay
    }
}

final class Archive {
    let folder: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var cache: [(at: Int, scan: Scan)] = []
    private let cacheLock = NSLock()

    private static let standardFolder = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/DiskMoth", isDirectory: true)

    /// Resolve existing parents too when the test archive itself has not been created yet.
    static func physical(_ url: URL) -> String {
        var ancestor = url.standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            missing.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        let resolved: URL
        if let canonical = realpath(ancestor.path,nil) {
            resolved = URL(fileURLWithPath:String(cString:canonical))
            Darwin.free(canonical)
        } else { resolved = ancestor.resolvingSymlinksInPath() }
        let full = missing.reversed().reduce(resolved) { $0.appendingPathComponent($1) }
        return readablePath(full.path)
    }

    static var testLocation: URL? {
        guard let custom = ProcessInfo.processInfo.environment["DISKMOTH_HOME"], custom.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: custom, isDirectory: true)
        let path = physical(url), standard = physical(standardFolder)
        guard !isUnder(path, standard), !isUnder(standard, path) else { return nil }
        return url
    }

    static func location() -> URL { testLocation ?? standardFolder }

    static func permitsTestConfirmation(paths: [String]) -> Bool {
        guard let archive = testLocation, !paths.isEmpty,
              let root = ProcessInfo.processInfo.environment["DISKMOTH_WURZEL"], root.hasPrefix("/") else { return false }
        let folder = physical(URL(fileURLWithPath: root))
        let temporaryRoots = [URL(fileURLWithPath: "/private/tmp"), FileManager.default.temporaryDirectory].map(physical)
        guard temporaryRoots.contains(where: { folder != $0 && isUnder(folder, $0) }),
              !isUnder(physical(archive), folder) else { return false }
        return paths.allSatisfy {
            let item = physical(URL(fileURLWithPath: $0))
            return item != folder && isUnder(item, folder) && !isUnder(item, physical(archive))
        }
    }

    init(_ folder: URL = Archive.location(), create: Bool = true) throws {
        self.folder = folder
        encoder.outputFormatting = [.sortedKeys]
        if create {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    private func load<T: Decodable>(_ type: T.Type, _ name: String, compressed: Bool = true) -> T? {
        // A monitor turn can read many archives. Release Foundation's compressed
        // and expanded buffers as soon as the decoded value has its own storage.
        autoreleasepool {
            guard let data = try? Data(contentsOf: file(name)) else { return nil }
            if !compressed { return try? decoder.decode(type, from: data) }
            guard let body = try? (data as NSData).decompressed(using: .lzfse) as Data else { return nil }
            return try? decoder.decode(type, from: body)
        }
    }

    private func write<T: Encodable>(_ value: T, _ name: String, compressed: Bool = true) throws {
        try autoreleasepool {
            var data = try encoder.encode(value)
            if compressed { data = try (data as NSData).compressed(using: .lzfse) as Data }
            // These files also identify published revisions. Keep their generation on identical writes.
            if (name.hasSuffix(".scan") || ["empfehlungen.lzfse","nachmessungen.lzfse","massnahmen.json"].contains(name)),
               (try? Data(contentsOf:file(name))) == data { return }
            try data.write(to: file(name), options: .atomic)
        }
    }

    // MARK: Scans

    func scans() -> [Int] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.compactMap { name in
            guard name.hasSuffix(".scan") else { return nil }
            return Int(name.dropLast(5))
        }.sorted()
    }

    func scan(_ at: Int) -> Scan? {
        cacheLock.lock()
        if let hit = cache.first(where: { $0.at == at }) {
            cacheLock.unlock()
            return hit.scan
        }
        cacheLock.unlock()
        guard let scan = load(Scan.self, "\(at).scan") else { return nil }
        cacheLock.lock()
        cache.append((at, scan))
        if cache.count > 2 { cache.removeFirst() }
        cacheLock.unlock()
        return scan
    }

    func latest() -> Scan? { scans().reversed().lazy.compactMap(scan).first }

    // Keep details for the latest scan only. A stale or interrupted write never
    // attaches another scan's evidence, even for two scans in the same second.
    func residue(for scan: Scan) -> ResidueIndex? {
        guard let id = scan.residueID else { return nil }
        if let index = scan.residue, index.id == id, index.at == scan.at { return index }
        guard let index = load(ResidueIndex.self,"projektbestand.lzfse"), index.id == id, index.at == scan.at else { return nil }
        return index
    }

    /// Only the measurement owner calls this on its serial queue. Never replace
    /// history or write an older generation over another in-flight scan.
    func saveContinuation(_ index: ResidueIndex) throws -> Bool {
        guard let latest = latest(), latest.at == index.at, latest.residueID == index.id,
              let current = residue(for:latest),
              (current.gitRevision ?? 0) + 1 == index.gitRevision else { return false }
        try write(index,"projektbestand.lzfse")
        return true
    }

    /// Keeps every scan of the last day, then one per two hours, then one per six hours,
    /// at most 14 days and 60 MiB.
    @discardableResult
    func save(_ scan: Scan) throws -> Bool { try save(scan) { _ in } }

    @discardableResult
    func save(_ scan: Scan,didStore: (String?) -> Void) throws -> Bool {
        var history = scan
        history.residue = nil
        history.arrivals = nil
        try write(history, "\(scan.at).scan")
        didStore(StackEvidence.scanStamp(self,at:scan.at))
        cacheLock.lock()
        cache.removeAll { $0.at == scan.at }
        cacheLock.unlock()
        var kept = Set<Int>()
        var retained: UInt64 = 0
        for (index, at) in scans().reversed().enumerated() {
            let url = file("\(at).scan")
            let age = scan.at - at
            let bucket = age < 86_400 ? at : age < 3 * 86_400 ? -(at / 7_200) : -(at / 21_600) - 1_000_000_000
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let surplus = !kept.insert(bucket).inserted || age > 14 * 86_400
                || retained + UInt64(bytes) > 60 * UInt64(mib)
            if index > 1 && surplus {
                try? FileManager.default.removeItem(at: url)
            } else {
                retained += UInt64(bytes)
            }
        }
        if let index = scan.residue {
            do { try write(index,"projektbestand.lzfse") }
            catch { return false }
        }
        return true
    }

    // MARK: Pulses

    func pulses() -> [Pulse] { load([Pulse].self, "timeline.lzfse") ?? [] }

    /// Pulses older than a day shrink to one per minute without open paths. Seven days are kept.
    static func compact(_ pulses: [Pulse], now: Int) -> [Pulse] {
        var result: [Pulse] = []
        result.reserveCapacity(pulses.count)
        var bucket: [Pulse] = []
        func flush() {
            guard let last = bucket.last else { return }
            if bucket.count == 1 && last.writers.allSatisfy({ $0.paths == nil }) {
                result.append(last)
            } else {
                var totals: [String: Writer] = [:]
                for writer in bucket.flatMap(\.writers) {
                    let key = writer.app + "/" + writer.process + "/" + (writer.cwd.flatMap { ProjectRoot($0)?.path } ?? "")
                    let sum = (totals[key]?.written ?? 0) + writer.written
                    totals[key] = Writer(pid: writer.pid, process: writer.process, app: writer.app, written: sum,
                                         paths: nil, cwd: writer.cwd ?? totals[key]?.cwd)
                }
                let elapsed = bucket.compactMap(\.elapsed).reduce(0, +)
                result.append(Pulse(at: last.at, free: bucket.map(\.free).min() ?? last.free,
                                    elapsed: elapsed > 0 ? elapsed : nil,
                                    writers: Array(totals.values.sorted { $0.written > $1.written }.prefix(8))))
            }
            bucket.removeAll(keepingCapacity: true)
        }
        for (index, pulse) in pulses.enumerated() where pulse.at >= now - 7 * 86_400 {
            // A one-minute bucket could turn a real 150 s pause into a false gap.
            // Keep both neighbours unchanged before reducing older data.
            let boundary = MeasurementGap.threshold - 60
            let edge = (index > 0 && pulse.at - pulses[index-1].at > boundary)
                || (index+1 < pulses.count && pulses[index+1].at - pulse.at > boundary)
            if pulse.at >= now - 86_400 || edge {
                flush()
                result.append(pulse)
            } else {
                if let first = bucket.first, first.at / 60 != pulse.at / 60 { flush() }
                bucket.append(pulse)
            }
        }
        flush()
        return result
    }

    // A single LZFSE stream containing the same JSON array as the original
    // writer. Only the brackets of each encoded batch are replaced. Never
    // split a string or parse a path looking for JSON separators.
    static func streamTimeline(_ part: ArraySlice<Pulse>) throws -> Data {
        var result = Data()
        let stream = try OutputFilter(.compress, using:.lzfse) { block in
            if let block { result.append(block) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try stream.write(Data([0x5b]))
        var rest = part
        while !rest.isEmpty {
            let batch = rest.prefix(256)
            try autoreleasepool {
                let data = try encoder.encode(Array(batch))
                guard data.first == 0x5b, data.last == 0x5d, data.count > 2 else { throw AgentError.store }
                if rest.startIndex != part.startIndex { try stream.write(Data([0x2c])) }
                try stream.write(data.dropFirst().dropLast())
            }
            rest = rest.dropFirst(batch.count)
        }
        try stream.write(Data([0x5d]))
        try stream.finalize()
        return result
    }

    func save(_ pulses: [Pulse]) throws {
        let limit = 12 * Int(mib)
        var part = pulses[...]
        while true {
            let compressed = try autoreleasepool { () throws -> Data in
                if part.count > 256, let data = try? Self.streamTimeline(part), data.count <= limit {
                    return data
                }
                // A different compression ratio must never shorten the history.
                // Recheck with the old encoder before applying the existing cap.
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(Array(part))
                return try (data as NSData).compressed(using: .lzfse) as Data
            }
            if compressed.count <= limit {
                try compressed.write(to: file("timeline.lzfse"), options: .atomic)
                return
            }
            part = part.dropFirst(max(1, part.count / 4))
        }
    }

    // MARK: Small records

    func probes() -> [Probe] { load([Probe].self, "nachmessungen.lzfse") ?? [] }
    func save(_ probes: [Probe], now: Int = epoch()) throws {
        try write(Array(probes.filter { $0.at >= now - 7 * 86_400 }.suffix(300)), "nachmessungen.lzfse")
    }

    func settings() -> Settings { load(Settings.self, "einstellungen.json", compressed: false) ?? Settings() }
    func save(_ settings: Settings) throws { try write(settings, "einstellungen.json", compressed: false) }

    func actions() -> [ActionRecord] { load([ActionRecord].self, "massnahmen.json", compressed: false) ?? [] }
    func save(_ actions: [ActionRecord]) throws {
        try write(Array(actions.suffix(60)), "massnahmen.json", compressed: false)
    }

    func blocked() -> [BlockedFolder] { load([BlockedFolder].self, "blockiert.json", compressed: false) ?? [] }
    func save(_ blocked: [BlockedFolder]) throws { try write(blocked, "blockiert.json", compressed: false) }

    // Only scan times and aggregate issue counts. No additional paths or file contents.
    func auditHistory() -> [CoverageAudit.Record] { load([CoverageAudit.Record].self,"abgleich.lzfse") ?? [] }
    func saveAudit(_ record: CoverageAudit.Record) throws {
        var list = auditHistory()
        if let last = list.last, last.scanAt == record.scanAt && last.counts == record.counts { return }
        list.removeAll { $0.scanAt >= record.scanAt }
        list.append(record)
        try write(Array(list.suffix(30)),"abgleich.lzfse")
    }

    // Paths of byte-identical files, kept beside the other local evidence and never exported whole.
    func twins() -> TwinIndex? {
        load(TwinIndex.self,"zwillinge.lzfse").flatMap { $0.version == TwinIndex.version ? $0:nil }
    }
    func save(_ index: TwinIndex) throws { try write(index,"zwillinge.lzfse") }

    func stacks() -> StackIndex? {
        load(StackIndex.self,"stapel.lzfse").flatMap { $0.version == StackIndex.version ? $0:nil }
    }
    func save(_ index: StackIndex) throws { try write(index,"stapel.lzfse") }
    /// Without the cache, for a pass over the whole history.
    func load(_ at: Int) -> Scan? { load(Scan.self,"\(at).scan") }

    func rawAdvice() -> Advice? {
        guard let item = load(Advice.self, "empfehlungen.lzfse"), item.rulesVersion == Advice.version else { return nil }
        return item
    }
    func advice(free: Int64? = nil, includeProposal: Bool = true) -> Advice? {
        guard let raw = rawAdvice() else { return nil }
        let config = settings()
        let current = Adviser().applying(Protection.read(from: folder), to: raw, target: config.target, free: free)
        guard includeProposal else { return current }
        return current.proposal(in:self,settings:config,free:free ?? raw.free,actions:actions(),now:epoch()).0
    }
    func save(_ advice: Advice) throws { try write(advice, "empfehlungen.lzfse") }

    private func markName(_ name: String) -> String {
        let safe = name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) ? Character($0) : "_" }
        return "marke-" + String(safe.prefix(60)) + ".lzfse"
    }
    func mark(_ name: String) -> Mark? { load(Mark.self, markName(name)) }
    func save(_ mark: Mark) throws {
        try write(mark, markName(mark.name))
        // Old marks are dropped so they cannot pile up.
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("marke-") }
        let dated = names.compactMap { name -> (String, Date)? in
            let date = try? file(name).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return date.map { (name, $0) }
        }.sorted { $0.1 > $1.1 }
        for (name, _) in dated.dropFirst(20) { try? FileManager.default.removeItem(at: file(name)) }
    }

    // MARK: Running app

    // Independent of SQLite. The measuring process must remain unique even
    // when the agent schema cannot be opened.
    static func takeOwnerLock(_ fd: Int32) -> Bool {
        // A legacy PID probe can briefly hold the file. Never steal an existing lock.
        for attempt in 0...4 {
            if flock(fd,LOCK_EX | LOCK_NB) == 0 { return true }
            guard errno == EWOULDBLOCK, attempt < 4 else { return false }
            usleep(10_000)
        }
        return false
    }

    func claimMeasurements() -> Int32 {
        let fd = open(file("monitor.lock").path,O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard fd >= 0 else { return -1 }
        guard Self.takeOwnerLock(fd) else { close(fd); return -1 }
        return fd
    }

    private func locked(_ name: String) -> Bool {
        let fd = open(file(name).path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd,LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    /// A process holds the lock for measurements right now.
    var measuring: Bool { locked("monitor.lock") }
    /// An app left its number and start mark behind and is gone.
    var abandoned: (pid: Int32,start: String)? {
        guard owner() == nil, let tag = try? String(contentsOf:file("app.start"),encoding:.utf8) else { return nil }
        let parts = tag.split(separator:"/")
        return parts.count == 2 ? Int32(parts[0]).map { ($0,String(parts[1])) }:nil
    }

    func claim() {
        let pid = getpid()
        if let birth = SessionGuard.processStart(pid) {
            try? Data("\(pid)/\(birth)".utf8).write(to:file("app.start"),options:.atomic)
        }
        try? Data("\(pid)".utf8).write(to:file("app.pid"),options:.atomic)
    }

    // Keep the result local to this monitor lifetime, including after a crash or PID reuse.
    func publishDiskAccess(_ value: Bool?) {
        let url = file("app.access")
        guard let value, let birth = SessionGuard.processStart(getpid()) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let marker = "\(getpid())/\(birth)/\(value ? 1 : 0)"
        do { try Data(marker.utf8).write(to: url, options: .atomic) }
        catch { try? FileManager.default.removeItem(at: url) }
    }

    func diskAccess(for pid: Int32) -> Bool? {
        guard let birth = SessionGuard.processStart(pid),
              let marker = try? String(contentsOf: file("app.access"), encoding: .utf8) else { return nil }
        if marker == "\(pid)/\(birth)/1" { return true }
        if marker == "\(pid)/\(birth)/0" { return false }
        return nil
    }

    func release() {
        try? FileManager.default.removeItem(at:file("app.access"))
        try? FileManager.default.removeItem(at:file("app.pid"))
        try? FileManager.default.removeItem(at:file("app.start"))
    }
    /// PID of an app instance that is measuring into this archive.
    func owner() -> Int32? {
        guard let text = try? String(contentsOf: file("app.pid"), encoding: .utf8),
              let pid = Int32(text), pid > 1 else { return nil }
        if let tag = try? String(contentsOf:file("app.start"),encoding:.utf8),
           let birth = SessionGuard.processStart(pid) {
            return tag == "\(pid)/\(birth)" ? pid : nil
        }
        if (kill(pid, 0) == 0 || errno == EPERM) && (locked("agent/owner") || locked("monitor.lock")) { return pid }
        return nil
    }

    func size() -> Int64 {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.reduce(0) { $0 + Int64((try? file($1).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

/// Rebuildable presentation data only. Never used to authorize an action.
struct ChartEntry: Codable {
    let key: String
    let mark: TimelineMark
    let sample: ProjectSample
}
extension Archive {
    func chartVersion(_ at: Int) -> String {
        var st = stat()
        guard lstat(file("\(at).scan").path,&st) == 0, st.st_mode & S_IFMT == S_IFREG else { return "" }
        return "\(at)/\(st.st_ino)/\(st.st_size)/\(st.st_mtimespec.tv_sec)/\(st.st_mtimespec.tv_nsec)"
    }
    func chartCache() -> [Int:ChartEntry] {
        load([Int:ChartEntry].self,"chart-v1.lzfse") ?? [:]
    }
    func saveChart(_ data: [Int:ChartEntry]) {
        try? write(data,"chart-v1.lzfse")
    }
}
