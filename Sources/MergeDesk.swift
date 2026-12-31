import Foundation

/// Runs the comparison and the one confirmed merge on its own queue. The monitor keeps
/// measuring meanwhile. A merge stops a running comparison, never the other way round.
final class MergeDesk {
    struct State: Codable, Equatable {
        struct Group: Codable, Equatable { let project: String; let count: Int; let bytes: Int64 }
        struct Wait: Codable, Equatable {
            let reason: String
            let trigger: String?
            let count: Int
            let bytes: Int64
            let projects: [String]
            let until: Int?
        }
        struct Progress: Codable, Equatable { var done = 0, total = 0; var bytes: Int64 = 0; var stopping = false }
        struct Result: Codable, Equatable {
            let count, skipped, unresolved: Int
            let bytes: Int64
            let freed: Int64?
            let cancelled: Bool
            let at: Int
        }
        var state = "index_missing"
        var evidence: Recovery.Evidence?
        var bytes: Int64 = 0, waitingBytes: Int64 = 0
        var count = 0, waitingCount = 0, unresolved = 0
        var groups = [Group](), waiting = [Wait]()
        var comparedAt: Int?
        var comparing = false
        /// Bytes that have a partner of equal size, and how many of them are compared.
        var compared: Int64 = 0, toCompare: Int64 = 0
        /// A person stopped the comparison. The next scan or a click goes on.
        var paused = false
        var progress: Progress?
        var result: Result?
        var message: String?
        var kept: String?
    }

    private let archive: Archive
    private let changed: (State) -> Void
    private let queue = DispatchQueue(label:"io.github.marcgrt95.diskmoth.merge",qos:.utility, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var stopIndex = false, stopRun = false, pending = false
    private var round = 0
    private var state = State()

    init(_ archive: Archive,changed: @escaping (State) -> Void) {
        self.archive = archive
        self.changed = changed
    }

    private func flag(_ change: () -> Void) { lock.lock(); change(); lock.unlock() }
    private func read(_ value: () -> Bool) -> Bool { lock.lock(); defer { lock.unlock() }; return value() }

    /// Compares files of the current scan. Known versions cost no reading, so a stop loses little.
    func compare(_ source: Scan, automatic: Bool = true) {
        // The reader needs only the exclusion list and scan timestamp.
        var slim = source
        slim.arrivals = nil
        slim.residue = nil
        slim.entries = []
        let scan = slim
        var mine = 0
        flag { stopIndex = false; round += 1; mine = round }
        queue.async(qos:automatic ? .utility : .userInitiated,flags:.enforceQoS) { [self, mine] in
            state.paused = false
            guard read({ !stopIndex && round == mine }) else { return }
            // Do not retain the old file list while building its replacement.
            let upToDate = archive.twins().map { $0.scanAt == scan.at && $0.partial == nil } ?? false
            guard !upToDate,
                  let db = try? AgentStore(archive.folder,write:true) else { return refreshNow() }
            state.comparing = true; state.compared = 0; state.toCompare = 0
            changed(state)
            var told = Date.distantPast
            let indexer = TwinIndexer(db:db,archive:archive,scan:scan,cancelled:{ [self] in read { stopIndex || round != mine } },progress:{ [self] done,total in
                state.compared = done; state.toCompare = total
                if Date().timeIntervalSince(told) >= 1 { told = Date(); changed(state) }
            })
            indexer.automatic = automatic
            portion(indexer,scan.at)
        }
    }

    /// Between two portions a merge, a refresh or a newer scan gets its turn.
    private func portion(_ indexer: TwinIndexer,_ at: Int) {
        // A stopped comparison keeps the previous result. Its versions are checked live anyway.
        let index = autoreleasepool { try? indexer.build(scanAt:at,portion:Self.portion) }
        if let index, index.partial != "cancelled" || archive.twins() == nil { try? archive.save(index) }
        if index?.partial == "time_limit" {
            return queue.async(qos:indexer.automatic ? .utility : .userInitiated,flags:.enforceQoS) { [self] in portion(indexer,at) }
        }
        state.comparing = false
        refreshNow()
    }
    static let portion: TimeInterval = 60

    private var nextAutomatic = 0.0
    func refresh(force: Bool = false) {
        guard !read({ let busy = pending; pending = true; return busy }) else { return }
        queue.async { [self] in
            defer { flag { pending = false } }
            guard !state.comparing, force || ProcessInfo.processInfo.systemUptime >= nextAutomatic else { return }
            refreshNow()
        }
    }

    private func refreshNow() {
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            let end = ProcessInfo.processInfo.systemUptime
            nextAutomatic = end + max(60,10*(end-start))
        }
        state.evidence = nil
        let view = StorageService(archive:archive).view()
        guard let db = view.database, let package = try? MergePackage.read(view,db:db) else {
            state.state = "index_missing"
            state.bytes = 0; state.count = 0; state.groups = []
            return changed(state)
        }
        state.evidence = .files(package,scanAt:view.scan?.at)
        state.state = !package.items.isEmpty ? "ready":!package.waiting.isEmpty ? "waiting":"empty"
        state.bytes = package.bytes; state.count = package.items.count
        state.waitingBytes = package.waitingBytes
        state.waitingCount = package.waiting.reduce(0) { $0+$1.held.count }
        state.comparedAt = package.indexedAt
        state.groups = MergePackage.groups(package.items).map { .init(project:$0.project,count:$0.items.count,bytes:$0.bytes) }
        state.waiting = package.waiting.prefix(4).map {
            .init(reason:$0.code,trigger:MergeGate.trigger($0.code),count:$0.held.count,bytes:$0.held.bytes,
                  projects:Array($0.held.projects.sorted().prefix(3)),until:$0.held.until)
        }
        state.unresolved = (try? db.scalar("""
            SELECT count(*) FROM clone_items i JOIN clone_plans p ON p.id=i.planID
            WHERE p.state='needs_recovery' AND i.state NOT IN ('completed','failed')
            """)).flatMap { $0 }.flatMap(Int.init) ?? 0
        // Only a person can judge a version whose place is taken. Show where it lies.
        state.kept = (try? db.scalar("""
            SELECT i.temporaryName FROM clone_items i JOIN clone_plans p ON p.id=i.planID WHERE p.ruleVersion=2 AND p.state='needs_recovery'
            AND i.state NOT IN ('completed','failed') AND i.reason IN ('target_replaced','folder_missing','both_changed') ORDER BY i.seq LIMIT 1
            """)).flatMap { $0 }.map { Archive.physical(archive.folder)+"/ablage/"+$0 }
        changed(state)
    }

    func stop() {
        flag { stopIndex = true; stopRun = true }
        queue.async { [self] in
            // A run that stops is no paused comparison.
            if state.progress == nil, archive.twins()?.partial != nil { state.paused = true }
            changed(state)
        }
    }

    /// Retries files whose old version a program still held at the end of the last run.
    func retry() {
        queue.async { [self] in
            if let db = try? AgentStore(archive.folder,write:true) { try? MergeRun.recover(db,archive:archive) }
            refreshNow()
        }
    }

    func run(confirm: @escaping (MergePackage) -> Bool,done: @escaping (MergeRun.Report?,MergePackage?) -> Void) {
        flag { stopIndex = true; stopRun = false }
        queue.async(qos:.userInitiated,flags:.enforceQoS) { [self] in
            var approved: MergePackage?, report: MergeRun.Report?
            state.message = nil
            do {
                let db = try AgentStore(archive.folder,write:true)
                report = try MergeRun.perform(db,service:StorageService(archive:archive),confirm:{ package in
                    guard confirm(package) else { return false }
                    approved = package
                    self.state.progress = .init(total:package.items.count)
                    self.changed(self.state)
                    return true
                },cancelled:{ [self] in read { stopRun } },progress:{ [self] step in
                    state.progress = .init(done:step.done,total:step.total,bytes:step.bytes,stopping:read { stopRun })
                    changed(state)
                })
            } catch { state.message = (error as? AgentError)?.message ?? dm("Das Zusammenlegen wurde unterbrochen. Alle Dateien sind vollständig.") }
            state.progress = nil
            if let report {
                state.result = .init(count:report.completed,skipped:report.skipped.values.reduce(0,+),unresolved:report.unresolved,
                                     bytes:report.bytes,freed:report.freed,cancelled:report.cancelled,at:epoch())
            }
            refreshNow()
            done(report,approved)
        }
    }
}
