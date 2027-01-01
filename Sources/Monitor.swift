import Foundation

/// Everything the window shows. The CLI builds its report from the same parts.
struct Board: Codable {
    var merge: MergeDesk.State?
    var stacks: StackDesk.State?
    var simulators: SimDesk.State?
    var traces: TracePanel?
    /// The last run ended without notice. Stays until the person has read it.
    var outage: Outage? { didSet { outageText = outage?.text } }
    private(set) var outageText: String?
    var restarts = false
    var pendingDialogs = [PendingDialog]()
    var decisions: DecisionPanel?
    var decisionBusy = false
    var decisionError: String?
    var reviewCount = 0
    var mission: Mission?
    var reserve: StorageService.ReservePanel?
    var priorities: ProjectPriorities?
    var budgetWarnings: [BuildBudget.Warning] = []
    var inbox: CleanupInbox?
    var sessions: [SessionOverview] = []
    var reviews: [ReviewItem] = []
    var now = 0
    var free: Int64?
    var total: Int64?
    var target: Int64 = 0
    var missing: Int64?
    /// Change of free space per minute over the last five minutes. Negative means losing space.
    var rate: Int64 = 0
    var trend: SpaceTrend?
    var scanning = false
    var probing = false
    var error: String?
    var range = 86_400
    var latestPathAt: Int?
    var pendingFreeLoss: Int64?
    var projectFolders = [String]()
    var inactiveProjectFolders = [String]()
    var projectFoldersUnreadable = false
    var projectReport: ProjectReport?
    var projectWatch: ProjectWatch?
    var projectHours = 24
    var projectLimit: Int64 = 5 * gb
    var history: History?
    var selection: [Int]?
    /// Finer curve around the selected period.
    var zoom: History?
    var diagnosing = false
    var diagnosis: Diagnosis?
    var protection = Protection()
    var cleanup: CleanupPlan?
    var recovery: Recovery?
    var advice: Advice?
    var advising = false
    /// The stack whose dialog opens by itself once the running measurement is through.
    var stackWanted: String?
    var stackPreparing: String?
    var actions: [ActionRecord] = []
    var freshness: Freshness?
    var scanAt: Int?
    var audit: CoverageAudit?
    var learning: [DecisionHistory.Result]?
    var residues: ResidueReport?
    var residueKey: String?
    var message: String?
}

// FSEvents reports physical paths. Use the same spelling for the scan root and its exclusions.
private func physicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { Darwin.free(resolved) }
    return String(cString: resolved)
}

let scanRoot: String = {
    let custom = ProcessInfo.processInfo.environment["DISKMOTH_WURZEL"] ?? ""
    return custom.isEmpty ? dataRoot : physicalPath(custom)
}()

func scanOptions(archive: Archive) -> ScanOptions {
    var options = ScanOptions(root: scanRoot)
    options.sampleArchive = archive
    options.exclude = [readablePath(physicalPath(archive.folder.path))]
    // A previous stall belongs to that Mac. A new archive starts without exclusions.
    let blocked = archive.blocked()
    let seed = ""
    let now = epoch()
    options.retry = retryPaths(blocked, now: now, provider: seed)
    for item in blocked where !options.retry.contains(item.path) {
        let due = item.path == seed ? item.since + 7 * 86_400 : item.retryAt
        let when = due > now ? dm("Erneute Prüfung frühestens am \(clock(due, day: true)).") : dm("Erneute Prüfung steht an.")
        options.skip[item.path] = dm("Übersprungen. \(item.reason) \(when)")
    }
    if let stall = Double(ProcessInfo.processInfo.environment["DISKMOTH_GEDULD"] ?? "") { options.stall = stall }
    return options
}

// Give local projects a chance to recover early, without retrying hundreds of stalls at once.
// Keep a slot for other folders and the original one-week delay for the cloud provider.
func retryPaths(_ blocked: [BlockedFolder], now: Int, provider: String) -> Set<String> {
    let due = blocked.filter { $0.path == provider ? now - $0.since >= 7 * 86_400 : $0.retryAt <= now }
        .sorted { ($0.since, $0.path) < ($1.since, $1.path) }
    var selected = Set(due.lazy.filter { ProjectRoot($0.path) != nil }.prefix(3).map(\.path))
    // Build caches can sit behind hundreds of unrelated stalls. Retry the
    // oldest due ones only. Reserve the next slot for the general queue.
    let caches = due.lazy.filter { item in
        guard let kind = ResidueCollector.knownTool(item.path) else { return false }
        return kind == "tool-cache" || kind == "xcode"
    }
    for item in caches.prefix(5 - selected.count) { selected.insert(item.path) }
    let limit = max(4,selected.count + 1)
    for item in due where selected.count < limit { selected.insert(item.path) }
    return selected
}

func rememberBlocked(_ scan: Scan, archive: Archive, retry: Set<String>) {
    let stalled = scan.blocked.filter { $0.kind == "blocked" }
    guard !stalled.isEmpty || !retry.isEmpty else { return }
    let now = epoch()
    var known = archive.blocked()
    // An inaccessible parent is not evidence that its child recovered.
    if scan.deniedCount == scan.denied.count {
        known.removeAll { item in
            retry.contains(item.path) && !scan.denied.contains { isUnder(item.path, $0.path) }
        }
    }
    for item in stalled {
        let old = known.first { $0.path == item.path }
        known.removeAll { $0.path == item.path }
        known.append(BlockedFolder(path: item.path, since: now, reason: dm("Der Ordner hat die Dateiabfrage blockiert."),
                                   failures: min(4, (old.map { $0.failures ?? 1 } ?? 0) + 1)))
    }
    try? archive.save(known)
}

/// Measures single paths, for before/after comparisons. Files are read directly, folders walked.
func measure(paths: [String], budget: TimeInterval = 30) -> [MarkRoot] {
    paths.map { path in
        var info = stat()
        guard lstat(path, &info) == 0 else { return MarkRoot(path: path, bytes: 0, entries: [], partial: errno != ENOENT) }
        if info.st_mode & S_IFMT != S_IFDIR {
            return MarkRoot(path: path, bytes: Int64(info.st_blocks) * 512, entries: [], partial: false)
        }
        var options = ScanOptions(root: path)
        options.includeRoot = true
        options.budget = budget
        options.stall = 8
        guard let scan = try? inventory(options) else { return MarkRoot(path: path, bytes: 0, entries: [], partial: true) }
        return MarkRoot(path: path, bytes: scan.visible, entries: scan.entries, partial: scan.incomplete || scan.deniedCount > 0)
    }
}

final class Monitor {
    // Foundation temporaries from a scan or panel refresh must not wait for
    // the underlying GCD worker to go idle when new work keeps arriving.
    private let queue = DispatchQueue(label: "io.github.marcgrt95.diskmoth.monitor", qos: .utility, autoreleaseFrequency: .workItem)
    private let scanner = DispatchQueue(label: "io.github.marcgrt95.diskmoth.scan", qos: .utility, autoreleaseFrequency: .workItem)
    private let prober = DispatchQueue(label: "io.github.marcgrt95.diskmoth.nachmessung", qos: .utility, autoreleaseFrequency: .workItem)
    private let analyst = DispatchQueue(label: "io.github.marcgrt95.diskmoth.auswertung", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let diagnostician = DispatchQueue(label: "io.github.marcgrt95.diskmoth.diagnose", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var measurementLock: Int32 = -1
    private var claim: Int32 = -1
    private var wanted: (at: Int,go: () -> Void)?
    private var answering = false
    private var claimTries = 0, revisionFailures = 0
    private var closing = false
    private var signalSource: DispatchSourceFileSystemObject?
    private var executing = false
    private var resumingGit = false
    private var publishing = false
    private var refreshJob: String?
    private var interruptedID: String?
    private var maintenance = 0
    private let revisions = DispatchQueue(label:"io.github.marcgrt95.diskmoth.revisions", qos:.utility, autoreleaseFrequency: .workItem)
    private var recorder: CapacityRecorder?
    private var health: HealthTimeline?
    var onHealth: (([HealthFrame], Bool) -> Void)?
    private var healthVisible = false

    func setHealthVisible(_ enabled: Bool) {
        queue.async { [self] in
            healthVisible = enabled
            updateSampling()
        }
    }

    private func updateSampling() {
        recorder?.setFast(actionObserved || burst || (watching && healthVisible))
    }
    private var live: Mission.Live?
    private let panelQueue = DispatchQueue(label:"io.github.marcgrt95.diskmoth.panel",qos:.utility, autoreleaseFrequency: .workItem)
    private var panelPending = false
    private var panelRevision = 0
    private var lastInbox = "", lastMission = "", lastReserve = ""
    private var lastSample = 0
    private var auditScan: Int?
    private var auditPending = false
    private var auditChecks = [CleanupCheck]()
    private var checkedRevision: String?
    private var plannedBuild: String?
    private var lastComparison = 0
    private func compareChangedProjects(_ result: Scan) {
        let since = lastComparison
        // Never relabel a previous comparison with a new scan timestamp.
        if Archive.testLocation == nil, !watching, watcher.running, !gapPending,
           since > 0, (0..<3600).contains(result.at-since),
           board.merge?.state != "index_missing", board.merge?.comparing == false,
           !watcher.hot(since:since-3).contains(where:{ TwinRoot($0.path) != nil }) {
            desk.refresh()
            return
        }
        lastComparison = result.from
        desk.compare(result)
    }

    private var lastMerge = 0, lastMergeRetry = 0
    private lazy var lifeline = Lifeline(archive)
    // The merge and stack queues emit many progress updates. They affect the
    // estimate, not the inventory, incident history, policies or agent revision.
    private var progressPending = false
    private func progressChanged() {
        guard !progressPending else { return }
        progressPending = true
        queue.asyncAfter(deadline:.now()+0.35) { [self] in
            progressPending = false
            guard !closing else { return }
            updateRecovery()
            let copy = board
            DispatchQueue.main.async { self.update(copy) }
        }
    }

    private lazy var desk = MergeDesk(archive) { [weak self] state in
        guard let self else { return }
        self.queue.async {
            guard self.board.merge != state else { return }
            self.board.merge = state
            self.progressChanged()
        }
    }
    private lazy var stackDesk: StackDesk = {
        let desk = StackDesk(archive) { [weak self] state in
            guard let self else { return }
            self.queue.async {
                guard self.board.stacks != state else { return }
                self.board.stacks = state
                if state.progress != nil { self.board.stackPreparing = nil }
                self.progressChanged()
            }
        }
        // Arrival evidence is consumed only by stack indexing. Do not retain
        // it for the lifetime of a scan once its matching index is durable.
        desk.indexed = { [weak self] at, stamp in
            guard let self else { return }
            self.queue.async {
                guard self.scan?.at == at, self.scanStamp == stamp else { return }
                self.scan?.arrivals = nil
            }
        }
        desk.claim = { [weak self] in self?.queue.sync { self?.beginStack() ?? false } ?? false }
        desk.release = { [weak self] report in self?.endStack(report) }
        desk.alarm = { [weak self] stack,size,gain in self?.onAlarm?(stack,size,gain) }
        return desk
    }()
    private lazy var simDesk = SimDesk(archive) { [weak self] state in
        guard let self else { return }
        self.queue.async {
            guard self.board.simulators != state else { return }
            self.board.simulators = state
            self.progressChanged()
        }
    }
    private let adviser = Adviser()
    private let archive: Archive
    private let watcher: Watcher
    private let update: (Board) -> Void
    private var board = Board()
    private var pulses: [Pulse] = []
    private var probes: [Probe] = []
    private var refreshing = false
    private var rawAdvice: Advice?
    private var scan: Scan?
    private var scanStamp: String?
    private var projects: [ProjectSample] = []
    private var daily: ProjectReport?
    private var marks: [Int: TimelineMark] = [:]
    private var probeScans: [String: Scan] = [:]
    // Use the existing timer. Long-running scans may take many minutes
    // between idle points. Return only unused allocator pages off-queue.
    private var lastRelief = -Double.infinity
    private let reliefGate = DispatchSemaphore(value:1)
    private func releaseIdlePages() {
        let now = ProcessInfo.processInfo.systemUptime
        guard !watching, !executing, now-lastRelief >= 9 else { return }
        var usage = rusage_info_v2()
        guard read_process_usage(getpid(),&usage) == 0, usage.ri_phys_footprint > 115_000_000,
              reliefGate.wait(timeout:.now()) == .success else { return }
        lastRelief = now
        DispatchQueue.global(qos:.utility).async { [reliefGate] in
            malloc_zone_pressure_relief(nil,0)
            reliefGate.signal()
        }
    }

    private var budgetTimer: DispatchSourceTimer?
    private var samplingBudget = false
    private var lastBeat = 0
    private var lastAttempt = 0
    private var lastProbe = 0
    private var burst = false {
        didSet { updateSampling() }
    }
    private var lastGapScan = 0
    private var hookScanFrom: Int?
    private var hookScanDue = false

    // A busy bridge at scan completion must not cost another inventory.
    private func checkHookGap() {
        guard let gap = HookDelivery.gapTime(archive.folder) else {
            hookScanFrom = nil
            hookScanDue = false
            return
        }
        guard let from = hookScanFrom, gap < from, !gapPending else {
            hookScanFrom = nil
            hookScanDue = true
            return
        }
        hookScanDue = false
        if let db = try? AgentStore(archive.folder,write:true) {
            HookDelivery.reconcile(db,scannedFrom:from)
        }
    }
    private var scanGap = 0
    private var actionObserved = false {
        didSet { updateSampling() }
    }
    private var lastCapacityProbe: LossEpisode.Point?
    private var lastWork = 0
    private var gapPending: Bool { watcher.needsScan }
    private var lastProbedEvents = 0
    private var probeFree: Int64?
    private let jump: Int64 = {
        Int64(ProcessInfo.processInfo.environment["DISKMOTH_SPRUNG"] ?? "").map { $0 * mib } ?? gb
    }()
    /// Called with the paths and the estimate before anything is deleted. Runs on the main thread.
    var confirmMerge: ((MergePackage) -> Bool)?
    func stackUnseen() { stackDesk.unseen() }
    var confirmSteps: ((StackCheckpoint) -> Bool)?
    var confirmStack: ((StackPackage,StackDesk.Mode) -> Bool)?
    var confirmSimulator: ((SimDevice) -> Bool)?
    var onAlarm: ((Stack,OwnSize,Int64?) -> Void)?
    var confirm: (([Member],PreparedPlan) -> Bool)?
    var onScan: ((Scan) -> Void)?
    var onOutage: ((Outage) -> Void)?
    /// Another app already owns this archive.
    var onBusy: ((Int32) -> Void)?
    private let panelDemand = PanelDemand()
    func showSystem(_ visible: Bool) {
        queue.async { [self] in
            if panelDemand.show(visible && watching), visible && watching { publish() }
        }
    }
    private var watching = false

    /// The window is open. Recommendations then follow every scan.
    func setWatching(_ visible: Bool) {
        queue.async { [self] in
            watching = visible
            if !visible { panelDemand.show(false) }
            health?.setVisible(visible || Archive.testLocation != nil)
            if !visible && Archive.testLocation == nil {
                board.residues = nil
                board.priorities = nil
                publish(capacityOnly:true)
            }
            if Archive.testLocation == nil { BackgroundReads.shared.setHidden(!visible) }
            updateSampling()
            if visible { board.residueKey = nil; panelRevision &+= 1; publish(); refreshMerge(true); if claim >= 0, !executing, !startup.pending(.stacks) { stackDesk.refresh() } }
            if visible, !startup.pending(.advice), let scan, board.advice?.scanAt != scan.at, !board.advising { refreshAdvice(scan) }
        }
    }

    init(archive: Archive, update: @escaping (Board) -> Void) {
        self.archive = archive
        self.update = update
        watcher = Watcher(ignore: [readablePath(physicalPath(archive.folder.path))])
        adviser.quiet = { [watcher] path in watcher.quiet(under: path) }
        adviser.eventsAvailable = { [watcher] in watcher.running }
    }

    func start() {
        // Check the previous app before taking our own measurement lock.
        guard archive.owner() == nil, case let fd = archive.claimMeasurements(), fd >= 0 else {
            // Between its lock and its number the other app needs an instant.
            for _ in 0..<20 where archive.owner() == nil && archive.measuring { usleep(100_000) }
            if let pid = archive.owner() { onBusy?(pid) }
            board.error = dm("Ein anderer Prozess misst bereits oder der Verlauf ist gesperrt.")
            publish()
            return
        }
        measurementLock = fd
        // Before anything that could go wrong a second time.
        let restoredPulses = archive.pulses()
        let outage = lifeline.begin(lastPulse:restoredPulses.last?.at,abandoned:archive.abandoned)
        board.outage = outage; board.restarts = lifeline.restarts
        // The number has to stand before the long part of the start. A second app would not know whom to yield to.
        archive.claim()
        lifeline.watch()
        do { try attach() }
        catch {
            if (error as? AgentError)?.code == "app_busy" {
                archive.release()
                close(measurementLock)
                measurementLock = -1
                board.error = dm("DiskMoth zeichnet hier bereits Messwerte auf.")
                publish()
                return
            }
            detached(error)
        }
        if let outage, outage.to >= epoch()-60 {
            DispatchQueue.global(qos:.utility).async { [self] in
                let told = lifeline.settle(outage)
                queue.async { [self] in
                    if board.outage != nil { board.outage = told }
                    onOutage?(told)
                    publish()
                }
            }
        }
        if Archive.testLocation == nil { BackgroundReads.shared.setHidden(true) }
        watcher.start([scanRoot == dataRoot ? "/" : scanRoot])
        queue.async { [self] in
            archive.publishDiskAccess(DiskAccessProbe.measure())
            scan = archive.latest()
            scanStamp = scan.flatMap { StackEvidence.scanStamp(archive,at:$0.at) }
            if let latest = scan { scan?.residue = archive.residue(for:latest) }
            let now = epoch()
            pulses = Archive.compact(restoredPulses, now: now)
            let sampler = HealthProbe(folder:archive.folder)
            let timeline = HealthTimeline(folder:archive.folder) { [weak self] frames, failed in
                self?.onHealth?(frames,failed)
            }
            health = timeline
            timeline.setVisible(watching || Archive.testLocation != nil)
            recorder = CapacityRecorder(initial: pulses, consumer: queue,
                read: { capacity(at: scanRoot) },
                inspect: { at, free in
                    let (sample, load) = sampler.sample(at:at,free:free)
                    timeline.observe(load)
                    return Pulse(at: at, free: free, elapsed: sample.elapsed, writers: resolveOpenPaths(sample.writers))
                },
                persist: { [archive] values in try archive.save(values) },
                updated: { [weak self] values in self?.tick(values) })
            recorder?.start()
            updateSampling()
            probes = archive.probes()
            let settings = archive.settings()
            board.target = settings.target
            board.projectLimit = settings.growthLimit
            board.actions = archive.actions()
            let version = Protection.read(from:archive.folder).policyRevision
            rawAdvice = archive.rawAdvice().flatMap { $0.current(for: scan?.at, at: now) && ($0.policyRevision ?? 0) == version ? $0 : nil }
            board.scanAt = scan?.at
            probeFree = scan?.free
            let budgetTimer = DispatchSource.makeTimerSource(queue:queue)
            budgetTimer.schedule(deadline:.now()+5,repeating:.seconds(5),leeway:.milliseconds(500))
            budgetTimer.setEventHandler { [weak self] in self?.resumeStack(); self?.sampleBudget(); self?.releaseIdlePages() }
            self.budgetTimer = budgetTimer
            budgetTimer.resume()
            buildMarks()
            if let scan {
                if scan.residueID == nil || (scan.residue != nil && (scan.residue?.samplesIncluded != true || scan.residue?.supplements != ResidueIndex.supplementVersion)) || archive.stacks()?.rules != StackIndex.rules { beginScan(background:true) }
                else if scan.residue == nil { board.error = dm("Die Übersicht der Projektdateien fehlt. Starte eine neue Messung.") }
            }
            stageStartup()
        }
    }

    private var startup = StartupWork()
    private let chartPacing = ScanPacing()
    private var stageGeneration: UInt64 = 0
    private func stageStartup() {
        guard !closing, let next = startup.next else { return }
        stageGeneration &+= 1
        let generation = stageGeneration
        let hot = ProcessInfo.processInfo.thermalState
        let factor = hot == .serious || hot == .critical ? 2.0 : 1.0
        queue.asyncAfter(deadline:.now()+next.delay*factor) { [weak self] in
            guard let self, !self.closing, self.stageGeneration == generation else { return }
            defer { self.stageStartup() }
            // A manual action or a new inventory may have overtaken this slot.
            guard self.claim >= 0, !self.executing, self.wanted == nil,
                  self.startup.release(next,scanning:self.board.scanning) else { return }
            switch next {
            case .panel: self.schedulePanel()
            case .advice:
                if let scan = self.scan, !self.board.scanning,
                   self.rawAdvice?.current(for:scan.at,at:epoch()) != true {
                    self.refreshAdvice(scan)
                }
            case .stacks:
                if let scan = self.scan, !self.board.scanning { self.stackDesk.check(scan,expectedStamp:self.scanStamp) }
            case .twins:
                if let scan = self.scan, !self.board.scanning { self.desk.compare(scan) }
            case .simulators:
                if self.scan != nil, !self.board.scanning { self.simDesk.refresh(measure:true) }
            case .maintenance:
                self.observeOutcomes()
                self.resumeGit()
            }
        }
    }

    /// Takes the job store for this app. Either all of it succeeds or the claim is given back.
    private var signalPending = false
    private func signalReceived() {
        guard !signalPending else { return }
        signalPending = true
        queue.asyncAfter(deadline:.now()+0.45) { [weak self] in
            guard let self, !self.closing else { return }
            self.signalPending = false
            self.drain()
            if !self.executing, !self.startup.pending(.stacks) {
                self.stackDesk.wake(visible:self.watching || Archive.testLocation != nil)
                if self.watching { self.stackDesk.refresh() }
            }
            self.panelRevision &+= 1
            self.publish()
        }
    }

    private func attach() throws {
        do {
            let store = try AgentStore(archive.folder,write:true)
            claim = try store.claimApp()
            _ = try? store.run("CREATE INDEX IF NOT EXISTS hook_starts ON hook_events(sessionID) WHERE phase='begin' AND state='acknowledged'")
            HookWindow.begin(store,now:epoch())
            try MergeRun.recover(store,archive:archive)
            try StackRun.recover(store,archive:archive)
            try store.recover(now:epoch(),archive:archive)
            try store.maintain(now:epoch())
            maintenance = epoch()
            try store.signal()
            let fd = open(store.directory.appendingPathComponent("signal").path,O_EVTONLY | O_NOFOLLOW)
            if fd >= 0 {
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor:fd,eventMask:[.write,.extend],queue:queue)
                source.setEventHandler { [weak self] in self?.signalReceived() }
                source.setCancelHandler { close(fd) }
                signalSource = source
                source.resume()
            }
        } catch {
            if claim >= 0 { close(claim); claim = -1 }
            throw error
        }
    }

    private static let storeTaken = dm("DiskMoth kann gerade keine Löschdialoge öffnen. Du kannst dein Projekt unabhängig davon prüfen.")
    private static let storeLocked = dm("DiskMoth kann gerade keine Löschdialoge öffnen. Du kannst dein Projekt unabhängig davon prüfen.")
    private static let storeAway = dm("DiskMoth kann gerade keine Löschdialoge öffnen. Du kannst dein Projekt unabhängig davon prüfen.")
    private static let revisionLost = dm("DiskMoth konnte die Messwerte für den nächsten Vergleich nicht speichern.")
    private static let returnLost = dm("DiskMoth konnte nicht prüfen, ob gelöschte Inhalte wieder da sind.")
    private static let tasksLost = dm("DiskMoth konnte die offenen Aufgaben nicht prüfen. Ihre Dateien bleiben bis zur nächsten Prüfung geschützt.")
    private static let lossLost = dm("DiskMoth konnte den Einbruch im Verlauf nicht speichern.")

    /// Takes back a message once the same step has worked again. Other messages stay.
    private func settled(_ notes: String...) {
        if let text = board.error, notes.contains(text) { board.error = nil }
    }

    /// Under heavy load the hooks of other sessions can hold the store for longer than one attempt waits.
    private func detached(_ error: Error) {
        let brief = ["timeout","busy","app_busy"].contains((error as? AgentError)?.code ?? "")
        board.error = brief ? Self.storeTaken:Self.storeLocked
        claimTries += 1
        queue.asyncAfter(deadline:.now()+Double(min(brief ? 30:300,1 << min(claimTries,9)))) { [weak self] in self?.reattach() }
    }

    private func reattach() {
        guard claim < 0, !closing, measurementLock >= 0 else { return }
        do { try attach() }
        catch { detached(error); publish(); return }
        claimTries = 0
        settled(Self.storeTaken,Self.storeLocked)
        // The outstanding startup slots resume now that we own the store.
        // If a manual scan already superseded them, catch up here instead.
        lastWork = 0
        panelRevision &+= 1
        publish()
        guard startup.next == nil else { return }
        if let scan {
            if !board.scanning { desk.compare(scan); stackDesk.check(); simDesk.refresh(measure:true) }
            if rawAdvice?.current(for:scan.at,at:epoch()) != true { refreshAdvice(scan) }
        }
        if watching { refreshMerge(true); stackDesk.refresh() }
    }

    /// Every orderly end passes here first, whatever happens to the rest of the work.
    func leaving() { lifeline.end() }
    func outageRead() { queue.async { [self] in lifeline.read(); board.outage = nil; publish() } }
    func setRestarts(_ on: Bool) { queue.async { [self] in guard measurementLock >= 0 else { return }; lifeline.setRestarts(on); board.restarts = lifeline.restarts; publish() } }
    func recheckStack(_ id: String) { stackDesk.unskip(id) }

    func finish() {
        desk.stop()
        stackDesk.stop()
        simDesk.stop()
        queue.sync {
            closing = true
            chartPacing.expedite()
            startup.finish()
            budgetTimer?.cancel()
            if measurementLock >= 0 { try? recorder?.stop(); health?.stop() }
            signalSource?.cancel()
            // Exit releases the flock. Keep it until then, even if an analyst is still unwinding.
            if measurementLock >= 0 { archive.release() }
        }
        watcher.stop()
    }

    // MARK: Requests from the window

    func openPending(_ id: String, decline: Bool) {
        queue.async { [self] in
            guard claim >= 0, !executing, !board.advising,
                  board.pendingDialogs.contains(where:{ $0.id == id && $0.expiresAt > epoch() }),
                  let db = try? AgentStore(archive.folder,write:true), var p = try? db.plan(id), p.state == "queued" else { return }
            if decline {
                do { try db.persist(&p,"cancelled") } catch { board.message = dm("Die Auswahl hat sich geändert.") }
                publish()
            } else { executePlan(id) }
        }
    }

    // The dialog freezes the list of checked versions. Deletions and rule changes wait meanwhile.
    func mergeTwins() {
        queue.async { [self] in
            guard claim >= 0, !executing, !board.advising, interruptedID == nil else {
                board.message = dm("Eine andere Prüfung läuft noch.")
                return publish()
            }
            executing = true
            board.advising = true
            publish()
            desk.run(confirm:{ package in DispatchQueue.main.sync { self.confirmMerge?(package) ?? false } }) { report, package in
                self.queue.async { [self] in
                    executing = false
                    board.advising = refreshing
                    if let report, package != nil, report.completed > 0, let before = report.before {
                        board.actions.append(ActionRecord(id:report.action,planID:nil,at:epoch(),title:dm("Gleiche Dateien zusammengelegt"),
                            paths:[],kind:"merge",low:report.bytes,high:report.bytes,open:false,freeBefore:before,
                            freeAfter:report.after,settledAt:epoch(),pathBefore:nil,pathAfter:nil,failed:nil))
                        actionObserved = true
                        do { try archive.save(board.actions) } catch { board.error = dm("Aktionsverlauf konnte nicht gespeichert werden.") }
                        board.free = report.after ?? board.free
                        queue.asyncAfter(deadline:.now()+305) { self.observeOutcomes() }
                    }
                    publish()
                    drain()
                    // Blocks changed, paths did not. A new scan renews every other evidence.
                    if report?.completed ?? 0 > 0 { stackDesk.forgetSizes(); lastAttempt = 0; beginScan() }
                    else if let scan { desk.compare(scan) }
                }
            }
        }
    }

    func stopMerge() {
        desk.stop()
        queue.async { self.startup.complete(.twins) }
    }
    /// Goes on after a person stopped the comparison.
    func compareTwins() { queue.async { [self] in if claim >= 0, !executing, let scan { startup.complete(.twins); desk.compare(scan,automatic:false) } } }

    // MARK: Stacks

    /// Deletions, merges and rule changes share one lock. Runs on the monitor queue.
    private func beginStack() -> Bool {
        guard claim >= 0, !executing, !board.advising, !board.scanning, interruptedID == nil else { return false }
        executing = true
        board.advising = true
        // Do not rebuild the inventory, protection and agent reports before
        // starting a check. The stack worker reads the current rules itself.
        if board.stackPreparing != nil { progressChanged() } else { publish() }
        return true
    }

    private func endStack(_ report: StackRun.Report?) {
        queue.async { [self] in
            executing = false
            answering = false
            board.stackPreparing = nil
            board.advising = refreshing
            if let report, report.removedCount > 0, let before = report.before {
                board.actions.append(ActionRecord(id:report.action,planID:nil,at:epoch(),title:dm("Stapel aufgeräumt"),
                    paths:[],kind:"stack",low:report.bytes,high:report.bytes,open:false,freeBefore:before,
                    freeAfter:report.after,settledAt:epoch(),pathBefore:nil,pathAfter:nil,failed:nil))
                actionObserved = true
                do { try archive.save(board.actions) } catch { board.error = dm("Aktionsverlauf konnte nicht gespeichert werden.") }
                board.free = report.after ?? board.free
                queue.asyncAfter(deadline:.now()+305) { self.observeOutcomes() }
            }
            publish()
            drain()
            if report?.removedCount ?? 0 > 0 { lastAttempt = 0; beginScan() }
        }
    }

    func runStack(_ id: String,focus: StackDialogFocus,mode: StackDesk.Mode,paths: [String]? = nil) {
        whenFree(id) { [self] in
            stackDesk.run(id,mode:mode,paths:paths) { package,mode in focus.ask(unseen:self.stackUnseen) { self.confirmStack?(package,mode) ?? false } }
        }
    }

    func clearSteps(_ id: String,focus: StackDialogFocus) {
        whenFree(id) { [self] in
            stackDesk.clearSteps(id) { finding in focus.ask(unseen:self.stackUnseen) { self.confirmSteps?(finding) ?? false } }
        }
    }

    /// Scan and evidence take turns for minutes under load. A click made meanwhile counts and starts right after.
    /// It only leads to the check and the dialog, which still asks.
    private func whenFree(_ id: String,_ go: @escaping () -> Void) {
        queue.async { [self] in
            guard claim >= 0, interruptedID == nil else {
                board.message = dm("DiskMoth kann gerade nicht auf die Aufträge zugreifen. Versuch es gleich noch einmal.")
                return publish()
            }
            // The second half of a double click. Its dialog is already on the way.
            guard !answering, wanted == nil else { return }
            scanPacing?.expedite()
            wanted = (epoch(),go)
            board.stackWanted = id
            resumeStack()
            if wanted != nil { progressChanged() }
        }
    }

    private func resumeStack() {
        guard let next = wanted else { return }
        guard epoch()-next.at < 1200 else {
            wanted = nil; board.stackWanted = nil
            board.message = dm("Die Messung hat zu lange gedauert. Öffne den Dialog noch einmal.")
            return publish()
        }
        guard !executing, !board.advising, !board.scanning else { return }
        board.stackPreparing = board.stackWanted
        wanted = nil; board.stackWanted = nil
        guard beginStack() else { board.stackPreparing = nil; return publish() }
        answering = true
        StackWish.clear(archive)
        next.go()
    }

    func forgetStack() { queue.async { [self] in wanted = nil; board.stackWanted = nil; publish() } }

    /// The app alone calls this. The dialog names the device and its apps.
    func resetSimulator(_ udid: String) {
        queue.async { [self] in
            guard beginStack() else {
                board.message = board.scanning ? dm("Der Vollscan läuft noch. Danach geht es weiter."):dm("Eine andere Prüfung läuft noch.")
                return publish()
            }
            simDesk.run(udid,confirm:{ device in DispatchQueue.main.sync { self.confirmSimulator?(device) ?? false } }) { report in
                self.queue.async { [self] in
                    executing = false
                    board.advising = refreshing
                    if report.outcome == .done, let before = report.before {
                        board.actions.append(ActionRecord(id:report.action,planID:nil,at:epoch(),title:dm("Simulator „\(report.name)“ zurückgesetzt"),
                            paths:[],kind:"simulator",low:report.bytes,high:report.bytes,open:false,freeBefore:before,
                            freeAfter:report.after,settledAt:epoch(),pathBefore:nil,pathAfter:nil,failed:nil))
                        actionObserved = true
                        do { try archive.save(board.actions) } catch { board.error = dm("Aktionsverlauf konnte nicht gespeichert werden.") }
                        board.free = report.after ?? board.free
                        stackDesk.forgetSizes()
                    }
                    publish()
                    drain()
                    if report.outcome == .done { lastAttempt = 0; beginScan() }
                }
            }
        }
    }

    func stopStack() {
        stackDesk.stop()
        queue.async { self.startup.complete(.stacks) }
    }
    func clearStackNotes() { stackDesk.clearNotes() }
    func restartStackRules() { stackDesk.restartRules() }
    func retryStack() {
        queue.async { [self] in
            guard beginStack() else { board.message = dm("Eine andere Prüfung läuft noch."); return publish() }
            stackDesk.retry()
        }
    }
    func openStacks(_ ids: [String]) { stackDesk.open(ids) }
    func weighStack(_ id: String,_ paths: [String]) { stackDesk.weigh(id,paths) }
    func stackViews(_ id: String,_ path: String?) -> (paths: [String],at: Int)? { stackDesk.views(id,path) }
    func keepStack(_ id: String,_ amount: Int) { queue.async { [self] in if !executing { stackDesk.setKeep(id,amount) } } }
    func silenceStack(_ id: String,_ on: Bool) { queue.async { [self] in if !executing { stackDesk.setSilent(id,on) } } }
    func revokeStack(_ id: String) { stackDesk.revoke(id) }
    func declineStack() { StackWish.clear(archive); forgetStack(); stackDesk.refresh() }

    private func refreshMerge(_ force: Bool = false) {
        let now = epoch()
        guard claim >= 0, !executing, force || watching && now-lastMerge >= 60 else { return }
        lastMerge = now
        if !startup.pending(.twins) { desk.refresh(force:force) }
        if !startup.pending(.simulators) { simDesk.refresh() }
    }

    func decision(_ input: JSONObject) {
        queue.async { [self] in
            guard claim >= 0, !executing, !board.decisionBusy else { return }
            let previous = board.decisions
            board.decisionBusy = true
            board.decisionError = nil
            publish()
            analyst.async { [self] in
                do {
                    let result: DecisionPanel
                    result = try DecisionPanel.perform(input,previous:previous,service:StorageService(archive:archive))
                    queue.async { [self] in
                        board.decisions = result
                        board.decisionBusy = false
                        if input["operation"] as? String == "approve", let scan { refreshAdvice(scan) }
                        publish()
                    }
                } catch {
                    let failure = error as? AgentError
                    let text = failure?.nextCheckAt.map {
                        dm("Nächste Prüfung ab ")+DateFormatter.localizedString(from:Date(timeIntervalSince1970:Double($0)),
                            dateStyle:.short,timeStyle:.medium)+"."
                    } ?? failure?.message ?? dm("Der aktuelle Stand fehlt. Starte die Prüfung erneut.")
                    queue.async { [self] in
                        board.decisionError = text
                        board.decisions = previous
                        board.decisionBusy = false
                        publish()
                    }
                }
            }
        }
    }

    func trace(_ id: String, revision: Int) {
        queue.async { [self] in
            do {
                try board.traces?.select(id,revision:revision,service:StorageService(archive:archive))
            } catch {
                board.traces?.detail = nil
                board.traces?.error = dm("Der Eintrag hat sich geändert. Öffne ihn noch einmal.")
            }
            publish()
        }
    }

    func scanNow() { queue.async { self.chartPacing.expedite(); self.scanPacing?.expedite(); self.beginScan() } }
    func currentScan(_ body: @escaping (Scan?) -> Void) { queue.async { body(self.scan) } }

    func setRange(_ seconds: Int) {
        queue.async {
            self.board.range = max(1_800, min(7 * 86_400, seconds))
            self.publish()
        }
    }

    private func refreshProjects() {
        daily = ProjectReport(samples: projects, hours: 24)
        board.projectWatch = daily.map { ProjectWatch($0, limit: board.projectLimit) }
        board.projectReport = board.projectHours == 24 ? daily : ProjectReport(samples: projects, hours: board.projectHours)
    }

    func changeProjectFolder(_ path: String, remove: Bool) {
        queue.async { [self] in
            do {
                guard measurementLock >= 0, claim >= 0, !executing, !board.scanning, !board.advising,
                      board.stacks?.active == nil, !board.decisionBusy else { throw ProjectFolders.Issue.busy }
                let db = try AgentStore(archive.folder,write:true)
                try ProjectFolders.shared.update(path,remove:remove,db:db,revision:board.protection.policyRevision)
                rawAdvice = nil
                board.message = dm("Die Liste ist aktualisiert. DiskMoth misst erneut.")
                // Re-attribute the previous week as well, so adding a parent is not a storage spike.
                buildMarks()
                beginScan()
            } catch let problem as ProjectFolders.Issue {
                board.message = DiskLanguage.lookup(problem.rawValue)
            } catch {
                board.message = DiskLanguage.lookup(ProjectFolders.Issue.failed.rawValue)
            }
            publish()
        }
    }

    func setProjectHours(_ hours: Int) {
        guard [6, 24, 168].contains(hours) else { return }
        queue.async { [self] in
            board.projectHours = hours
            board.projectReport = hours == 24 ? daily : ProjectReport(samples: projects, hours: hours)
            publish()
        }
    }

    func keepBuilds(_ amount: Int, expected: Int, project: String? = nil, purpose: String? = nil) {
        queue.async { [self] in
            guard !executing, claim >= 0, board.protection.policyRevision == expected else { return }
            do {
                try BuildShelf.setLimit(amount,expected:expected,db:AgentStore(archive.folder,write:true),project:project,purpose:purpose)
                board.inbox = nil
                lastInbox = ""
                if let scan { refreshAdvice(scan) }
                board.message = dm("DiskMoth hat deine Auswahl gespeichert und prüft die Belege erneut.")
            } catch { board.message = dm("Die Aufbewahrung bleibt unverändert. Warte, bis die Prüfung abgeschlossen ist.") }
            publish()
        }
    }

    func setProjectLimit(_ value: Int) {
        guard [0, 1, 2, 5, 10, 20].contains(value) else { return }
        queue.async { [self] in
            let bytes = Int64(value) * gb
            do {
                try archive.save(Settings(target: board.target, projectLimit: bytes))
                board.projectLimit = bytes
                board.projectWatch = daily.map { ProjectWatch($0, limit: bytes) }
            } catch {
                board.message = dm("Die Warnschwelle konnte nicht gespeichert werden.")
            }
            publish()
        }
    }

    func planBuild(_ id: String) {
        queue.async { [self] in
            plannedBuild = id.isEmpty ? nil : id
            schedulePanel()
        }
    }


    func setTarget(_ bytes: Int64) {
        queue.async { [self] in
            do {
                let target = bytes == 0 ? 0 : max(gb, bytes)
                try archive.save(Settings(target: target, projectLimit: board.projectLimit))
                board.target = target
                board.reserve = nil
            }
            catch { board.message = dm("Das Ziel konnte nicht gespeichert werden.") }
            // A changed target only changes the proposal. Reuse current evidence.
            if let scan, board.advice?.current(for:scan.at,at:epoch()) != true { refreshAdvice(scan) }
            publish()
        }
    }

    func select(from: Int?, to: Int?) {
        queue.async { [self] in
            guard let from, let to, to > from else {
                board.selection = nil
                board.diagnosing = false
                board.diagnosis = nil
                publish()
                return
            }
            board.selection = [from, to]
            board.diagnosis = nil
            runDiagnosis()
            publish()
        }
    }

    func refreshEvidence() {
        queue.async { if !self.board.advising, let scan = self.scan { self.refreshAdvice(scan) } }
    }

    func keep(_ path: String, enabled: Bool) {
        queue.async { [self] in
            var list = Protection.read(from: archive.folder)
            guard !board.advising, !list.unreadable else {
                board.message = dm("Die Liste „Behalten“ lässt sich gerade nicht ändern.")
                publish()
                return
            }
            if enabled {
                guard board.cleanup?.options.contains(where: { $0.path == path }) == true,
                      !list.paths.contains(path) else { return }
                list.paths.append(path)
            } else {
                guard list.paths.contains(path) else { return }
                list.paths.removeAll { $0 == path }
            }
            do {
                try AgentStore(archive.folder,write:true).changePolicy(expected:list.policyRevision)
                try list.save(to: archive.folder)
                if let scan { refreshAdvice(scan) }
                board.message = enabled ? dm("Dieser Ordner bleibt geschützt.") : dm("Schutz aufgehoben. Es wurde nichts gelöscht.")
                if board.selection != nil { runDiagnosis() }
            } catch {
                board.message = dm("DiskMoth konnte den Schutz nicht speichern. ") + error.localizedDescription
            }
            publish()
        }
    }


    func preference(path: String, scope: String, effect: String, until: Int?) {
        queue.async { [self] in
            guard ["prefer","defer","keep"].contains(effect), effect != "defer" || (until ?? 0) > epoch(),
                  let option = board.cleanup?.options.first(where: { $0.path == path }),
                  let kind = board.advice?.measures.first(where: { $0.id == option.measureID })?.kind,
                  let selector = Preference.selector(scope:scope,path:path,kind:kind) else { return }
            changeRule(Preference(id:randomID("rule_"),scope:scope,selector:selector,effect:effect,
                                  until:effect == "defer" ? until : nil,revision:0),nil)
        }
    }

    func forgetPreference(_ id: String) {
        queue.async { [self] in
            guard board.protection.preferences.contains(where: { $0.id == id }) else { return }
            changeRule(nil,id)
        }
    }

    private func changeRule(_ rule: Preference?, _ removing: String?) {
        do {
            try AgentStore(archive.folder,write:true).changePolicy(expected:board.protection.policyRevision,rule:rule,removing:removing)
            if let scan { refreshAdvice(scan) }
            board.message = dm("Regel gespeichert. DiskMoth prüft die Belege neu.")
        } catch { board.message = dm("DiskMoth konnte die Regel nicht speichern.") }
        publish()
    }

    private func coordinator() throws -> PlanCoordinator {
        let db = try AgentStore(archive.folder,write:true)
        let worker = PlanCoordinator(StorageService(archive:archive,adviser:adviser),db:db) { _ in false }
        worker.prompt = { [weak self] members,plan in
            DispatchQueue.main.sync { self?.confirm?(members,plan) ?? false }
        }
        return worker
    }

    /// The WebView supplies only the selected names. Resolve the generation from the
    /// board it saw. Replacing a directory cannot silently update this selection.
    func delete(_ paths: [String], title: String, planID: String?, inboxIDs: [String]? = nil) {
        queue.async { [self] in
            guard let advice = board.advice, let cleanup = board.cleanup, !board.advising, !executing,
                  !paths.isEmpty, paths.count <= 100, Set(paths).count == paths.count,
                  Set(paths).isSubset(of:Set(cleanup.options.map(\.path))) else {
                board.message = dm("Wähle mindestens einen und höchstens 100 aktuelle Ordner aus.")
                publish()
                return
            }
            let wanted = advice.measures.flatMap(\.members).filter { paths.contains($0.path) }
            let id = planID.flatMap { $0.range(of:"^p_[0-9a-f]{32}$", options:.regularExpression) == nil ? nil : $0 } ?? randomID("p_")
            executePlan(id) { worker in
                let v = worker.service.view()
                guard v.advice?.at == advice.at, v.scan?.at == advice.scanAt else { throw AgentError.conflict }
                let candidates = v.candidates().filter { c in
                    wanted.contains { $0.path == c.path && $0.stamp == c.member.stamp && $0.manifest == c.member.manifest }
                }
                guard candidates.count == paths.count else { throw AgentError.conflict }
                if let inboxIDs {
                    let inbox = try CleanupInbox.read(worker.db,candidates:candidates,now:v.now)
                    let allowed = inbox.packages.flatMap(\.candidates).compactMap(\.candidateID)
                    guard inboxIDs.count == paths.count, Set(inboxIDs) == Set(candidates.map(\.id)),
                          Set(inboxIDs).isSubset(of:Set(allowed)) else { throw AgentError.conflict }
                }
                let args = AgentRequest(candidates:candidates.map(\.id), snapshot:v.snapshot, requestID:"manual_" + id)
                let plan = try worker.service.prepare(args,store:worker.db,manualID:id,title:title)
                guard plan.items.count == paths.count else { throw AgentError.conflict }
                _ = try worker.db.queue(plan.id,now:epoch())
            }
        }
    }

    private func executePlan(_ id: String, prepare: ((PlanCoordinator) throws -> Void)? = nil) {
        guard claim >= 0, !executing, !board.advising, interruptedID == nil else { return }
        executing = true
        board.advising = true
        publish()
        analyst.async { [self] in
            do {
                let worker = try coordinator()
                try prepare?(worker)
                let result = try worker.execute(id)
                queue.async { self.accept(result) }
            } catch {
                queue.async { self.interrupted(id) }
            }
        }
    }

    private func interrupted(_ id: String) {
        interruptedID = id
        executing = false
        board.advising = refreshing
        board.message = dm("Vorgang unterbrochen. Bitte prüfe das Ergebnis erneut.")
        if let db = try? AgentStore(archive.folder,write:true), (try? db.interrupt(id)) != nil { interruptedID = nil }
        publish()
        // The next monitor tick retries persistence. Do not retry the operation.
    }

    private func endPlan(_ message: String?) {
        executing = false
        board.advising = refreshing
        board.message = message
        publish()
        drain()
    }

    private func accept(_ result: PreparedPlan) {
        if result.state == "settling" && result.settledAt == nil && result.nextCheckAt != nil {
            scheduleMeasurement(result.id,final:false)
            queue.asyncAfter(deadline:.now()+300) { self.observeOutcomes() }
            return
        }
        endPlan(result.state == "cancelled" ? dm("Abgebrochen. Es wurde nichts gelöscht.") :
                    dm("Die Auswahl ist nicht mehr aktuell. Prüfe die Belege erneut."))
    }

    private func scheduleMeasurement(_ id: String, final: Bool, retry: Int = 0) {
        queue.asyncAfter(deadline:.now() + .seconds(retry > 0 ? 2 * retry : final ? 25 : 4)) { [self] in
            do {
                let plan = try coordinator().settle(id,final:final)
                let gone = plan.items.filter { plan.removed.contains($0.path) }
                let total = gone.reduce(Int64(0)) { $0 + $1.allocated }
                let exact = gone.allSatisfy { $0.estimatedPrivateBytes != nil }
                let messages = ["snapshot_changed":dm("Messstand geändert"), "directory_changed":dm("Ordner geändert"),
                    "manifest_changed":dm("Inhalt geändert"), "insufficient_evidence":dm("Belege reichen nicht mehr aus"),
                    "keep":dm("Auf der Behalten-Liste"), "pending_review":dm("Abnahme offen"), "protected":dm("Geschützt"),
                    "remove_failed":dm("Entfernen fehlgeschlagen"), "session_active":dm("Aufgabe läuft")]
                let failed = plan.refused.map { $0.path + " · " + (messages[$0.code] ?? $0.code) } + plan.unknown.map { $0 + dm(" · Ausgang offen") }
                if let before = plan.freeBefore {
                    let record = ActionRecord(id:plan.actionID,planID:id,at:board.actions.first(where: { $0.id == plan.actionID })?.at ?? epoch(),
                        title:plan.title,paths:plan.removed,kind:"delete",
                        low:exact ? gone.reduce(0) { $0 + ($1.estimatedPrivateBytes ?? 0) } : nil,high:total,open:!exact,
                        freeBefore:before,freeAfter:plan.freeAfter,settledAt:plan.settledAt,pathBefore:total,pathAfter:0,
                        failed:failed.isEmpty ? nil : failed)
                    board.actions.removeAll { $0.id == record.id }
                    board.actions.append(record)
                    actionObserved = true
                    do { try archive.save(board.actions) } catch { board.error = dm("Aktionsverlauf konnte nicht gespeichert werden.") }
                }
                board.free = plan.freeAfter
                if !final {
                    if !gone.isEmpty || !plan.unknown.isEmpty { rawAdvice = nil; stackDesk.forgetSizes(); lastAttempt = 0; beginScan() }
                    scheduleMeasurement(id,final:true)
                    publish()
                } else {
                    endPlan(failed.isEmpty ? nil : dm("Löschen fehlgeschlagen oder Ergebnis unklar\n") + failed.joined(separator:"\n"))
                }
            } catch {
                if retry < 2 { scheduleMeasurement(id,final:final,retry:retry+1) }
                else { interrupted(id) }
            }
        }
    }

    private var analyzing = false
    private var searchWake: Int?
    private let analyzer = DispatchQueue(label:"io.github.marcgrt95.diskmoth.analysis",qos:.utility, autoreleaseFrequency: .workItem)

    private func startAnalysis(_ db: AgentStore) throws {
        guard !analyzing, let row = try db.rows("""
            SELECT id,type,payload FROM jobs WHERE state='queued' AND type IN ('investigate','duplicates')
            AND archiveID=? AND deadline>? ORDER BY createdAt LIMIT 1
            """,[db.archiveID,String(epoch())]).first else { return }
        let id = row[0], probe = row[1] == "investigate"
        guard !probe || !board.probing,
              try db.run("UPDATE jobs SET state='running',revision=1 WHERE id=? AND state='queued' AND revision=0",[id]) == 1 else { return }
        analyzing = true
        if probe { board.probing = true }
        analyzer.async { [self] in
            do {
                let job = try decoded(AnalysisJob.self,row[2])
                let store = try AgentStore(archive.folder,write:true)
                let view = StorageService(archive:archive).view()
                try job.execute(id:id,type:row[1],view:view,hot:probe ? watcher.hot(since:job.scanAt):[],db:store)
            } catch {
                let code = (error as? AgentError)?.code ?? "analysis_failed"
                let state = code == "snapshot_changed" ? "stale":"failed"
                let detail = try? encoded(["reason":code])
                _ = try? AgentStore(archive.folder,write:true).run("""
                    UPDATE jobs SET state=?,result=?,revision=revision+1 WHERE id=? AND state='running'
                    """,[state,detail,id])
            }
            queue.async { [self] in
                analyzing = false
                if probe { board.probing = false }
                drain()
                publish()
            }
        }
    }

    // Resume only explicit searches. The worker has no route to prepare, queue or
    // approve a plan. The same per-target lock and revision apply to all clients.
    private func advanceSearch(_ db: AgentStore) throws {
        guard !analyzing, !refreshing, !board.decisionBusy,
              let row = try db.rows("""
                SELECT id,revision FROM resolutions WHERE state IN ('examining','waiting_scan')
                AND currentJob IS NOT NULL AND nextCheckAt<=? AND expiresAt>?
                AND NOT EXISTS (SELECT 1 FROM resolution_plans r JOIN plans p ON p.id=r.planID
                WHERE r.resolutionID=resolutions.id AND p.state IN ('prepared','queued','checking','awaitingConfirmation','executing','settling'))
                ORDER BY nextCheckAt,id LIMIT 1
                """,[String(epoch()),String(epoch())]).first, let rev = Int(row[1]) else { return }
        let previous = board.decisions
        analyzing = true
        analyzer.async { [self] in
            let service = StorageService(archive:archive)
            var replacement: DecisionPanel?
            do {
                _ = try service.perform(.resumeResolution,AgentRequest(requestID:randomID("round_"),id:row[0],revision:rev))
                if previous?.operation == "resolution", previous?.args?.id == row[0] {
                    replacement = try DecisionPanel.read(.resolution,AgentRequest(id:row[0],focus:"ready"),service:service)
                }
            } catch let error as AgentError where ["not_before","revision_conflict","snapshot_changed"].contains(error.code) {
                // A competing client owns this revision. It must be free to commit.
            } catch {
                // Stop unattended retries when evidence is unavailable.
                // Leave the active state on a new revision alone.
                if let store = try? AgentStore(archive.folder,write:true) {
                    _ = try? store.run("""
                        UPDATE resolutions SET state='paused',reason='resume_available',currentJob=NULL,
                        nextCheckAt=NULL,revision=revision+1 WHERE id=? AND revision=? AND state IN ('examining','waiting_scan')
                        """,row)
                }
            }
            let report = replacement
            queue.async { [self] in
                analyzing = false
                if let report, !board.decisionBusy, board.decisions?.serial == previous?.serial {
                    board.decisions = report
                    publish()
                }
                queue.asyncAfter(deadline:.now()+1) { self.drain() }
            }
        }
    }

    private func drain() {
        guard claim >= 0, !executing, !board.advising else { return }
        do {
            let store = try AgentStore(archive.folder,write:true)
            settled(Self.storeAway)
            if !startup.pending(.advice), let scan, !refreshing, try store.scalar("SELECT id FROM sessions WHERE recheckAt<=? LIMIT 1",[String(epoch())]) != nil {
                refreshAdvice(scan)
                return
            }
            if let id = interruptedID { try store.interrupt(id); interruptedID = nil }
            try store.expire(epoch())
            // An external client can request a checklist, but only a local click opens it.
            let pending = try PendingDialog.list(store,now:epoch())
            if pending != board.pendingDialogs { board.pendingDialogs = pending; publish() }
            if !analyzing, let due = try store.scalar("""
              SELECT min(nextCheckAt) FROM resolutions WHERE state IN ('examining','waiting_scan')
              AND currentJob IS NOT NULL AND expiresAt>? AND nextCheckAt>?
              """,[String(epoch()),String(epoch())]).flatMap(Int.init), searchWake == nil || due < searchWake! {
                searchWake = due
                queue.asyncAfter(deadline:.now()+Double(max(1,due-epoch()))) { [self] in
                    guard searchWake == due else { return }
                    searchWake = nil
                    drain()
                }
            }
            if let row = try store.rows("SELECT id,payload FROM jobs WHERE state='queued' AND type='refresh' AND archiveID=? ORDER BY createdAt LIMIT 1",
                                        [store.archiveID]).first {
                guard let scan, String(scan.at) == row[1], board.free != nil || scan.free != nil else {
                    try store.run("UPDATE jobs SET state='stale',revision=revision+1 WHERE id=? AND state='queued'",[row[0]])
                    return
                }
                if try store.run("UPDATE jobs SET state='running',revision=revision+1 WHERE id=? AND state='queued'",[row[0]]) == 1 {
                    refreshJob = row[0]
                    refreshAdvice(scan)
                }
            } else {
                try startAnalysis(store)
                try advanceSearch(store)
            }
        } catch { board.error = Self.storeAway }
    }

    private var publishedInputs: String?
    private var nextReconcile = DispatchTime.now()
    private var pendingInputs: String?

    private func recordRevision(_ inputs: String) {
        guard claim >= 0 else { return }
        if publishing { pendingInputs = inputs; return }
        // Only coalesce identical background updates. Any new evidence,
        // policy, proposal or result bypasses the periodic reconciliation.
        if Archive.testLocation == nil, inputs == publishedInputs,
           DispatchTime.now() < nextReconcile { return }
        publishing = true
        revisions.async { [self] in
            var saved = true
            do {
                let store = try AgentStore(archive.folder,write:true)
                let current = StorageService(archive:archive).view()
                try current.publishRevision(to:store)
                if let scan = current.scan { try ProviderRegistry.record(scan,store,archive:archive) }
            } catch { saved = false }
            let done = saved
            queue.async { [self] in
                publishing = false
                // Every reading tries again. A single miss is no news, a lasting one is.
                revisionFailures = done ? 0:revisionFailures+1
                if done { settled(Self.revisionLost) }
                else if revisionFailures >= 3 { board.error = Self.revisionLost }
                publishedInputs = done ? inputs : nil
                nextReconcile = .now() + .seconds(60)
                if let pendingInputs { self.pendingInputs = nil; recordRevision(pendingInputs) }
            }
        }
    }

    /// Notes free space before a step that happens in another app (Final Cut, Finder, Docker).
    func begin(_ id: String) {
        queue.async { [self] in
            guard let item = board.advice?.measures.first(where: { $0.id == id }),
                  let free = capacity(at: scanRoot)?.free else { return }
            board.actions.removeAll { $0.kind == "extern" && $0.freeAfter == nil && $0.title == item.title }
            board.actions.append(ActionRecord(id: randomID("ext_"), at: epoch(), title: item.title,
                                              paths: item.members.filter { $0.verdict != "geschützt" }.map(\.path),
                                              kind: "extern", low: item.estimate.low, high: item.estimate.high,
                                              open: item.estimate.open, freeBefore: free, freeAfter: nil, settledAt: nil,
                                              pathBefore: item.bytes, pathAfter: nil, failed: nil))
            do {
                try archive.save(board.actions)
                if let record = board.actions.last {
                    try AgentStore(archive.folder,write:true).external(record)
                }
            } catch { board.error = dm("DiskMoth konnte die erste Messung nicht vollständig speichern.") }
            publish()
        }
    }

    /// Measures free space and the paths again after the step in the other app.
    func settle(_ id: String) {
        queue.async { [self] in
            guard let index = board.actions.firstIndex(where: { $0.id == id && $0.kind == "extern" && $0.freeAfter == nil }) else { return }
            let paths = board.actions[index].paths
            board.advising = true
            publish()
            analyst.async { [self] in
                let sizes = measure(paths: paths, budget: 20)
                let free = capacity(at: scanRoot)?.free
                queue.async { [self] in
                    board.advising = false
                    if let index = board.actions.firstIndex(where: { $0.id == id }) {
                        board.actions[index].freeAfter = free
                        board.actions[index].settledAt = epoch()
                        if !paths.isEmpty && !sizes.contains(where: \.partial) {
                            board.actions[index].pathAfter = checkedSum(sizes.map(\.bytes))
                        }
                        do {
                            try archive.save(board.actions)
                            try AgentStore(archive.folder,write:true).external(board.actions[index])
                            queue.asyncAfter(deadline:.now()+300) { self.observeOutcomes() }
                        } catch { board.error = dm("DiskMoth konnte die Nachmessung nicht vollständig speichern.") }
                    }
                    lastAttempt = 0
                    publish()
                }
            }
        }
    }

    // MARK: Measuring

    // Coalesce bursts of session signals. Directory walks never run on the pulse
    // or session maintenance queues. Publish only the latest requested projection.
    private func schedulePanel() {
        guard watching, !startup.pending(.panel), claim >= 0, !panelPending else { return }
        panelPending = true
        queue.asyncAfter(deadline:.now()+0.18) { [self] in
            guard watching else { panelPending = false; return }
            let now = epoch(), selected = plannedBuild, revision = panelRevision
            let active = board.sessions.contains { $0.state == "active" }
            let sample = active && (now < lastSample || now-lastSample >= 60)
            let current = board, history = pulses, snapshot = live
            let base = "\(revision)/\(current.scanAt ?? 0)/\(current.advice?.at ?? 0)/\(current.protection.policyRevision)/\(current.sessions.count)"
            let inboxKey = base + "/\(now/60)/\(current.cleanup?.options.count ?? 0)"
            let missionKey = base + "/\(history.last?.at ?? 0)/\(current.range)/\(current.zoom?.from ?? 0)"
            let need = current.reserve?.report.knownDemand ?? 0
            let headroom = (current.free ?? 0) - current.target
            let reserveKey = base + "/\(selected ?? "")/\(current.target)/\(headroom/(128*mib))/\(headroom<need)/\(now/60)"
            let inbox = inboxKey != lastInbox, mission = missionKey != lastMission || sample
            let reserve = reserveKey != lastReserve
            guard inbox || mission || reserve else { panelPending = false; return }
            if sample { lastSample = now }
            panelQueue.async { [self] in
                let store = try? AgentStore(archive.folder)
                let measured = sample ? store.flatMap { try? Mission.sample($0,now:now) } : snapshot
                let packages = inbox ? store.flatMap { db in
                    try? CleanupInbox.read(db,candidates:StorageView.candidates(advice:current.advice,
                        cleanup:current.cleanup,archive:archive),now:now,suggest:true)
                } : nil
                let learning: [DecisionHistory.Result]? = inbox ? store.flatMap { db in
                    guard let history = try? DecisionHistory(db,now:now), !history.partial else { return nil }
                    return try? Array(history.history(db,now:now).prefix(5))
                } : nil
                let tracks = mission ? store.flatMap { db in
                    try? Mission.read(db,pulses:history,from:min(now-current.range,current.zoom?.from ?? now),
                        to:now,now:now,live:measured)
                } : nil
                let report = reserve ? try? StorageService(archive:archive).reservePanel(selected) : nil
                queue.async { [self] in
                    panelPending = false
                    guard watching else { return }
                    guard revision == panelRevision, board.scanAt == current.scanAt, board.target == current.target,
                          board.advice?.at == current.advice?.at, board.range == current.range,
                          board.selection == current.selection, plannedBuild == selected else { schedulePanel(); return }
                    if sample { live = measured }
                    if inbox { lastInbox = inboxKey; board.inbox = packages; board.learning = learning }
                    if mission { lastMission = missionKey; board.mission = tracks }
                    if reserve { lastReserve = reserveKey; board.reserve = (report?.report.target ?? 0) == board.target ? report : nil }
                    let copy = board
                    DispatchQueue.main.async { self.update(copy) }
                }
            }
        }
    }

    private func updateRecovery() {
        if let preview = board.stacks?.evidence,
           preview.scanAt != board.scanAt || preview.indexStamp == nil || preview.indexStamp != StackEvidence.indexStamp(archive) ||
             preview.scanStamp == nil || preview.scanStamp != scanStamp ||
             preview.scanStamp != StackEvidence.scanStamp(archive,at:preview.scanAt) {
            board.stacks?.invalidatePreview()
        }
        board.recovery = Recovery(folders:board.advising ? nil : board.cleanup?.suggestedBytes,
            options:board.cleanup?.options ?? [], stacks:board.stacks?.progress == nil ? board.stacks?.evidence : nil,
            merge:board.merge?.progress == nil ? board.merge?.evidence : nil,
            scanAt:board.scanAt,protection:board.protection,free:board.free)
    }

    private var lastProjection = 0
    private func publish(capacityOnly: Bool = false) {
        // Preserve the menu and all measurements. Rebuild the hidden window
        // only on an explicit invalidation or a periodic reconciliation.
        if capacityOnly && !watching && Archive.testLocation == nil && !executing &&
           board.pendingDialogs.isEmpty && board.message == nil && (0..<60).contains(epoch()-lastProjection) {
            board.now = epoch()
            board.trend = SpaceTrend(pulses,now:board.now)
            board.rate = board.trend?.perMinute ?? 0
            let copy = board
            DispatchQueue.main.async { self.update(copy) }
            return
        }
        lastProjection = epoch()
        let now = epoch()
        board.now = now
        let latest = probes.last { $0.at >= (scan?.at ?? 0) && $0.since >= (scan?.at ?? 0) && $0.at <= now && !$0.roots.isEmpty }
        board.latestPathAt = latest?.at ?? scan?.at
        let measuredFree = latest?.free ?? scan?.free
        board.pendingFreeLoss = board.free.flatMap { free in measuredFree.map { max(0, $0 - free) } }
        let folders = ProjectFolders.shared
        board.projectFolders = folders.paths
        board.projectFoldersUnreadable = folders.unreadable
        let activeFolders = Set(folders.active.map(\.path))
        board.inactiveProjectFolders = board.projectFolders.filter { !activeFolders.contains($0) }
        let settings = Settings(target: board.target)
        board.missing = settings.missing(free: board.free)
        board.protection = Protection.read(from: archive.folder)
        board.budgetWarnings = []
        board.pendingDialogs = []
        var resultRevision = "?"
        if let db = try? AgentStore(archive.folder) {
            resultRevision = (try? db.scalar("SELECT resultRevision FROM meta")) ?? "?"
            board.budgetWarnings = (try? BuildBudget.warnings(db,free:board.free)) ?? []
            board.pendingDialogs = (try? PendingDialog.list(db,now:now)) ?? []
            board.sessions = (try? db.overview(now:now)) ?? []
            if watching || Archive.testLocation != nil {
                board.reviewCount = (try? ReviewQueue.cases(db).filter { $0.state=="pending" }.count) ?? 0
                board.traces = try? TracePanel.read(db,now:now,previous:board.traces,demand:panelDemand)
                board.reviews = (try? db.pendingReviews()) ?? []
            }
        }
        if claim >= 0, let rawAdvice, rawAdvice.current(for: board.scanAt, at: now),
           (rawAdvice.policyRevision ?? 0) == board.protection.policyRevision, !board.protection.unreadable {
            let advice = Adviser().applying(board.protection, to: rawAdvice, target: board.target, free: board.free)
            let proposal = advice.proposal(in:archive,settings:settings,free:board.free,actions:board.actions,now:now)
            board.advice = proposal.0
            board.cleanup = proposal.1
        } else {
            board.advice = nil
            board.cleanup = nil
        }
        updateRecovery()
        let revision = digest([scan?.residueID ?? "",String(board.advice?.at ?? 0),
            board.protection.coverageKey,(try? encoded(board.actions)) ?? "?"] +
            (board.cleanup?.options.map(\.path) ?? []))
        let reportRevision = revision + ":" + String(scan?.residue?.gitRevision ?? 0)
        if board.residueKey != reportRevision {
            board.residueKey = reportRevision
            board.residues = scan.flatMap { ResidueReport(scan:$0,index:$0.residue,advice:board.advice,
                protection:board.protection,options:board.cleanup?.options ?? [],actions:board.actions) }
            board.priorities = board.residues.map {
                ProjectPriorities(report:$0,policy:board.protection,db:try? AgentStore(archive.folder),scan:scan)
            }
            let candidates = StorageView.candidates(advice:board.advice,cleanup:board.cleanup,archive:archive)
            let audit = CoverageAudit(scan:scan,report:board.residues,advice:board.advice,
                                      options:board.cleanup?.options ?? [],candidates:candidates,previous:archive.auditHistory(),
                                      checks:checkedRevision == revision ? auditChecks : [])
            board.audit = audit
            // Audit and CLI remain independent of the window. Rebuild the
            // display rows on open, not on every hidden capacity tick.
            if !watching && Archive.testLocation == nil {
                board.residues = nil
                board.priorities = nil
            }
            if claim >= 0, let record = audit.record {
                do { try archive.saveAudit(record) }
                catch { board.error = dm("Verlauf der Selbstkontrolle konnte nicht gespeichert werden.") }
            }
        }
        if claim >= 0, !startup.pending(.maintenance), let scan, auditScan != scan.at, !auditPending, !executing, !board.advising,
           let plan = board.cleanup, !plan.options.isEmpty {
            sampleDialog(scan,revision:revision,plan:plan)
        }
        board.trend = SpaceTrend(pulses, now: now)
        board.rate = board.trend?.perMinute ?? 0
        if watching || Archive.testLocation != nil {
            let found = findIncidents(pulses, minimum: jump, now: now)
            let from = now - board.range
            let lines = series(pulses, from: from, to: now)
            var shown = marks.values.filter { $0.at >= from }
            shown += probes.filter { $0.at >= from }.map {
                TimelineMark(at: $0.at, kind: "probe", note: dm("Nachmessung: ") + ($0.changes.first.map { "\(format($0.amount, signed: true)) in \($0.path)" } ?? dm("keine Änderung über 16 MiB")))
            }
            shown += board.actions.filter { $0.at >= from && $0.freeAfter != nil }.map {
                TimelineMark(at: $0.at, kind: "action", note: dm("\($0.title): \(format(($0.freeAfter ?? $0.freeBefore) - $0.freeBefore, signed: true)) freier Platz"))
            }
            board.history = History(from: from, to: now, points: lines.points, gaps: lines.gaps, gapDetails: lines.details,
                                    marks: shown.sorted { $0.at < $1.at }, incidents: found.filter { $0.to >= from })
            if let picked = board.selection {
                let margin = max(900, (picked[1] - picked[0]) * 3 / 2)
                let start = picked[0] - margin
                let end = min(now, picked[1] + margin)
                let fine = series(pulses, from: start, to: end)
                board.zoom = History(from: start, to: end, points: fine.points, gaps: fine.gaps, gapDetails: fine.details, marks: [], incidents: [])
            } else {
                board.zoom = nil
            }
            board.freshness = freshness(archive: archive, pulses: pulses, now: now, events: watcher.running)
        }
        schedulePanel()
        let files = ["\(scan?.at ?? 0).scan","empfehlungen.lzfse","nachmessungen.lzfse","massnahmen.json","einstellungen.json"].map { name -> String in
            var st = stat()
            guard lstat(archive.folder.appendingPathComponent(name).path,&st) == 0 else { return "-" }
            return "\(st.st_ino).\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
        }
        let options = board.cleanup?.options.map { $0.path + ":" + String($0.recentDeletes) } ?? []
        recordRevision(digest(files + [revision, String(board.target), resultRevision,
            String(board.protection.policyRevision), String(board.protection.unreadable)] + options))
        let copy = board
        board.message = nil
        DispatchQueue.main.async { self.update(copy) }
    }

    private var observingSessions = false
    private var lastObservation = 0
    private var watchBegan = ProcessInfo.processInfo.systemUptime
    private var lastWatchTick = (epoch(),ProcessInfo.processInfo.systemUptime)
    private let sessionQueue = DispatchQueue(label:"io.github.marcgrt95.diskmoth.sessions",qos:.utility, autoreleaseFrequency: .workItem)

    private func checkSessions(_ at: Int) {
        let uptime = ProcessInfo.processInfo.systemUptime
        let elapsed = uptime - lastWatchTick.1
        if abs(Double(at-lastWatchTick.0)-elapsed) > 3 || elapsed > 90 || !watcher.running {
            watchBegan = uptime
        }
        lastWatchTick = (at,uptime)
        guard !observingSessions, at < lastObservation || at - lastObservation >= 60 else { return }
        observingSessions = true
        lastObservation = at
        let period = adviser.quietPeriod, began = watchBegan
        sessionQueue.async { [self] in
            var failed = false
            defer {
                let done = !failed
                queue.async { self.observingSessions = false; if done { self.settled(Self.tasksLost) } }
            }
            do {
                let db = try AgentStore(archive.folder,write:true)
                try SessionGuard.reconcileLeases(db,now:at,uptime:uptime)
                try ReuseEvidence.verifyNext(db,now:at)
                let suspects = try db.rows(AgentStore.sessionQuery + """
                     LEFT JOIN contact_checks c ON c.sessionID=s.id
                     WHERE s.endedAt IS NULL AND (s.heartbeatAt<=? OR s.heartbeatAt>? OR s.state='uncertain')
                     ORDER BY coalesce(c.lastCheckedAt,0),s.id LIMIT 24
                    """,[String(at-300),String(at)]).map(SessionRecord.init)
                guard !suspects.isEmpty else { return }
                let activity = Activity.capture(under:Array(Set(suspects.map(\.root))))
                var contacts = [(SessionRecord,String?)]()
                let service = StorageService(archive:archive)
                for s in suspects {
                    let seconds = min(Int(uptime-began),watcher.quiet(under:s.root) ?? Int.max)
                    let blocker = SessionGuard.blocker(s,now:at,activity:activity,
                        quietFor:watcher.running ? seconds:nil,period:period,db:db)
                    contacts.append((s,blocker))
                }
                // No filesystem or Git work while holding the SQLite write lock.
                try db.transaction {
                    for (s,blocker) in contacts {
                        try db.run("""
                          INSERT INTO contact_checks(sessionID,blocker,lastCheckedAt,nextCheckAt)
                          SELECT id,?,?,? FROM sessions WHERE id=? AND revision=? AND endedAt IS NULL
                          ON CONFLICT(sessionID) DO UPDATE SET blocker=excluded.blocker,lastCheckedAt=excluded.lastCheckedAt,
                          nextCheckAt=excluded.nextCheckAt,revision=revision+1
                          """,[blocker ?? "second_observation",String(at),String(at+60),s.id,String(s.revision)])
                        if blocker != nil {
                            try db.run("""
                                UPDATE sessions SET state='uncertain',quietAt=NULL,quietUptime=NULL,revision=revision+1
                                WHERE id=? AND revision=? AND endedAt IS NULL
                                AND (state!='uncertain' OR quietAt IS NOT NULL OR quietUptime IS NOT NULL)
                                """,[s.id,String(s.revision)])
                        }
                    }
                }
                for (s,blocker) in contacts where blocker == nil {
                    try SessionGuard.observe(s,service:service,db:db,quiet:true,uptime:uptime)
                }
            } catch {
                failed = true
                queue.async { self.board.error = Self.tasksLost }
            }
        }
    }

    func completeReview(_ id: String, generation: String) {
        queue.async { [self] in
            guard claim >= 0, !executing, board.reviews.contains(where: { $0.id == id && $0.generation == generation }) else { return }
            sessionQueue.async { [self] in
                do {
                    try AgentStore(archive.folder,write:true).completeReview(id:id,generation:generation,now:epoch())
                    queue.async { [self] in
                        board.message = dm("Abnahme abgeschlossen. DiskMoth prüft die Belege erneut.")
                        if let scan { refreshAdvice(scan) }
                        publish()
                    }
                } catch {
                    queue.async { self.board.message = dm("Die Ausgabe hat sich geändert. Bitte erneut prüfen."); self.publish() }
                }
            }
        }
    }

    private var observing = false
    private func observeOutcomes() {
        guard claim >= 0, !observing else { return }
        observing = true
        revisions.async { [self] in
            do {
                let db = try AgentStore(archive.folder,write:true)
                try db.followUp(now:epoch(),free:{ capacity(at:scanRoot)?.free })
                try db.observeOutcomes(archive,now:epoch())
                queue.async { self.settled(Self.returnLost) }
            } catch {
                queue.async { self.board.error = Self.returnLost }
            }
            queue.async { self.observing = false }
        }
    }

    // One rotating sample per full scan. This runs the normal read-only check.
    // No plan, dialog or confirmation can be created on this queue.
    private func sampleDialog(_ scan: Scan, revision: String, plan: CleanupPlan) {
        let options = plan.options
        let paths = (0..<min(3,options.count)).map { options[(scan.at+$0)%options.count].path }
        auditPending = true
        auditScan = scan.at
        analyst.async { [self] in
            let current = StorageService(archive:archive).view()
            let checks = current.scan?.at == scan.at && current.advice?.at == plan.evidenceAt
                ? current.dialogChecks(paths,adviser:Adviser()) : []
            queue.async { [self] in
                auditPending = false
                guard !checks.isEmpty, board.residueKey?.hasPrefix(revision + ":") == true, !executing, claim >= 0 else { return }
                auditChecks = checks
                checkedRevision = revision
                board.residueKey = nil
                publish()
            }
        }
    }

    private let rootSchedule = RootSchedule()
    private func sampleBudget() {
        guard claim >= 0, !samplingBudget, board.sessions.contains(where:{ $0.state == "active" }) else { return }
        samplingBudget = true
        sessionQueue.async { [self] in
            defer { queue.async { self.samplingBudget = false } }
            guard let reading = capacity(at:scanRoot) else { return }
            if let db = try? AgentStore(archive.folder,write:true) {
                try? db.sampleActive(free:reading.free,at:epoch())
                try? db.sampleWindows(at:epoch(),schedule:self.rootSchedule,watcher:self.watcher)
            }
        }
    }

    private func resumeGit() {
        guard claim >= 0, measurementLock >= 0, !resumingGit, !executing, !board.scanning,
              let current = scan?.residue, current.parts.contains(where:{ $0.pendingGit != nil }) else { return }
        resumingGit = true
        scanner.async { [self] in
            var next = current
            let changed = GitInspection.advance(&next,until:Date().addingTimeInterval(4))
            queue.async { [self, next] in
                resumingGit = false
                guard changed, !board.scanning, !executing, claim >= 0, measurementLock >= 0,
                      scan?.at == next.at, scan?.residueID == next.id,
                      scan?.residue?.gitRevision == current.gitRevision else { return }
                do {
                    if try archive.saveContinuation(next) { scan?.residue = next }
                    else { board.error = dm("DiskMoth konnte die Git-Prüfung keinem Scan mehr zuordnen.") }
                } catch { board.error = dm("DiskMoth konnte den Fortschritt der Git-Prüfung nicht speichern.") }
                publish()
            }
        }
    }

    private func tick(_ values: CapacityRecorder.Snapshot) {
        guard !closing else { return }
        let alreadyProcessed = values.total != nil && pulses.last?.at == values.pulses.last?.at
        pulses = values.pulses
        let at = values.total == nil ? epoch() : (values.pulses.last?.at ?? epoch())
        let saveError = dm("DiskMoth konnte den Messverlauf nicht speichern.")
        if values.saveFailed { board.error = saveError }
        else if board.error == saveError { board.error = nil }
        if alreadyProcessed { publish(); return }
        if at - lastBeat >= 60 {
            lastBeat = at
            lifeline.beat()
            if claim >= 0 { HookDelivery.reapSamples(archive.folder) }
            watcher.forget(before: at - 7_200)
        }
        if claim >= 0 && (at < lastWork || at-lastWork >= 14) {
            lastWork = at
            if !board.scanning { checkHookGap() }
            drain()
            checkSessions(at)
            if !startup.pending(.maintenance) {
                observeOutcomes()
                resumeGit()
            }
            refreshMerge()
            if !startup.pending(.stacks) {
                if !executing { stackDesk.wake(visible:watching || Archive.testLocation != nil) }
                if watching { stackDesk.freshen() }
            }
            if (board.merge?.unresolved ?? 0) > 0, !executing, at-lastMergeRetry >= 300 { lastMergeRetry = at; desk.retry() }
        }
        if claim >= 0 && at - maintenance >= 3600 {
            maintenance = at
            try? AgentStore(archive.folder,write:true).maintain(now:at)
        }
        guard let total = values.total, let sample = pulses.last else {
            publish()
            return
        }
        let reading = (free: sample.free, total: total)
        board.free = reading.free
        board.total = reading.total

        // A fast jump is examined right away, limited to the folders that reported events.
        let short = pulses.suffix(9).map(\.free).max() ?? reading.free
        let sinceProbe = (probeFree ?? reading.free) - reading.free
        let prior = pulses.reversed().prefix(while:{ $0.at >= at-1800 }).dropFirst().reversed().map {
            LossEpisode.Point(at:$0.at,free:$0.free)
        }
        let base = lastCapacityProbe ?? scan.flatMap { s in s.free.map { LossEpisode.Point(at:s.at,free:$0) } }
        var due = false
        if claim >= 0, let db = try? AgentStore(archive.folder,write:true),
           let boot = SessionIdentity.bootTime(),
           let volume = try? URL(fileURLWithPath:scanRoot).resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString {
            do {
                let signal = try db.observeLoss(points:prior,end:.init(at:at,free:reading.free),last:base,
                    gap:gapPending,action:actionObserved,build:!board.budgetWarnings.isEmpty,
                    container:volume,boot:String(boot))
                actionObserved = false
                burst = signal.burst
                due = signal.probe
                settled(Self.lossLost)
            } catch { board.error = Self.lossLost }
        }
        if !board.probing && !board.scanning && (due || (at - lastProbe >= 45 && (short - reading.free >= jump || sinceProbe >= 2 * jump))) {
            runProbe(reason: dm("Sprung um \(format(max(short - reading.free, sinceProbe)))"), free: reading.free)
        }

        // The full scan is the reconciliation: hourly, sooner when free space moved.
        let age = at - (scan?.at ?? 0)
        let moved = abs((scan?.free ?? reading.free) - reading.free)
        // Preserve the cheap capacity clock and targeted probes even under constant churn.
        let cooldown = scan.map { Self.scanDelay(duration:$0.at-$0.from) } ?? 120
        if !board.scanning && !board.probing && wanted == nil && at - lastAttempt >= 120
            && (scan == nil || age >= cooldown || age < 0)
            && (((gapPending || hookScanDue) && at-lastGapScan >= 900) || scan == nil || age >= 3_600 || (age >= 900 && moved >= 256 * mib) || moved >= 2 * jump || age < 0) {
            beginScan(background:true)
        } else {
            publish(capacityOnly:true)
        }
    }

    private func runProbe(reason: String, free: Int64) {
        guard let scan else { return }
        var hot = watcher.hot(since: max(lastProbedEvents, scan.at) - 30)
        let writers = pulses.suffix(9).flatMap(\.writers)
        for writer in writers {
            for path in writer.paths ?? [] {
                hot.append(HotFolder(path:(path as NSString).deletingLastPathComponent,events:50,last:epoch()))
            }
        }
        if let db = try? AgentStore(archive.folder),
           let active = try? db.rows("SELECT t.path FROM run_roots t JOIN runs r ON r.id=t.runID WHERE r.endedAt IS NULL LIMIT 8") {
            hot += active.map { HotFolder(path:$0[0],events:20,last:epoch()) }
        }
        let probeGap = watcher.gapVersion
        let roots = probeRoots(hot: hot, scan: scan)
        let attempt = epoch()
        lastProbe = attempt
        guard !roots.isEmpty else { return }
        board.probing = true
        let previousFree = probeFree ?? free
        let earlier = probeScans
        prober.async { [self] in
            let started = Date()
            var results: [ProbeRoot] = []
            var changes: [Change] = []
            var fresh: [String: Scan] = [:]
            var since = scan.at
            for root in roots where Date().timeIntervalSince(started) < 40 {
                // Respect the same exclusions as the full scan, including paths below a skipped parent.
                if scan.denied.contains(where: { isUnder(root, $0.path) }) { continue }
                var options = ScanOptions(root: root)
                for skip in scan.skipped { options.skip[skip.path] = skip.reason }
                options.includeRoot = true
                options.budget = 15
                options.stall = 6
                options.exclude = [readablePath(physicalPath(archive.folder.path))]
                guard FileManager.default.fileExists(atPath: root), let part = try? inventory(options) else { continue }
                var reference = earlier[root].flatMap { $0.at > scan.at ? $0 : nil } ?? scan
                if reference.root == root && !reference.entries.contains(where: { $0.path == root }) {
                    reference.entries.append(Entry(path: root, bytes: reference.visible, newBytes: reference.newBytes,
                                                   group: Category.other, kind: "dir", logical: nil))
                }
                if reference.at > scan.at { since = max(since, reference.at) }
                let comparison = compare(after: part, before: reference, under: root, source: "probe")
                changes += comparison.changes.sorted { abs($0.amount) > abs($1.amount) }.prefix(12)
                results.append(ProbeRoot(path: root, bytes: part.visible,
                                         before: root == reference.root ? reference.visible : reference.entries.first { $0.path == root }?.bytes,
                                         complete: !part.incomplete && part.deniedCount == 0))
                fresh[root] = part
            }
            let measuredFree = capacity(at: scanRoot)?.free ?? free
            let probe = Probe(at: epoch(), reason: reason, free: measuredFree, drop: previousFree - measuredFree,
                              seconds: Int(Date().timeIntervalSince(started)), since: since, roots: results,
                              changes: Array(changes.sorted { abs($0.amount) > abs($1.amount) }.prefix(40)))
            queue.async { [self] in
                board.probing = false
                guard self.scan?.at == scan.at else { publish(); return }
                for (root, part) in fresh where !part.incomplete && part.deniedCount == 0 && part.vanished == 0 {
                    watcher.clearGap(under:root,through:probeGap)
                    probeScans[root] = part
                }
                if probeScans.count > 16 {
                    for key in probeScans.sorted(by: { $0.value.at < $1.value.at }).prefix(probeScans.count - 16).map(\.key) {
                        probeScans[key] = nil
                    }
                }
                if !results.isEmpty {
                    let measured = LossEpisode.Point(at:probe.at,free:measuredFree)
                    let start = lastCapacityProbe ?? scan.free.map { LossEpisode.Point(at:scan.at,free:$0) }
                    if let start, let db = try? AgentStore(archive.folder,write:true) {
                        let samples = results.map { r -> LossEpisode.Root in
                            let basis = earlier[r.path]?.at ?? scan.at
                            let known = r.complete && !watcher.affected(r.path) && abs(start.at-basis) <= 1 && !scan.incomplete && !scan.denied.contains { overlaps($0.path,r.path) }
                            let writer = writers.first { $0.paths?.contains(where:{ isUnder($0,r.path) }) == true }
                            return LossEpisode.Root(path:r.path,before:known ? r.before:nil,after:r.complete ? r.bytes:nil,
                                writer:writer?.processKey.map { digest([db.archiveID,$0]) })
                        }
                        do {
                            try db.lossInterval(from:start,to:measured,roots:samples,basis:"probe",
                                visible:LossEpisode.sum(samples),other:nil,gap:results.allSatisfy { watcher.affected($0.path) },complete:true)
                        } catch { board.error = dm("DiskMoth konnte die Nachmessung nicht zuordnen.") }
                    }
                    lastCapacityProbe = measured
                    lastProbedEvents = attempt
                    probeFree = measuredFree
                    probes.append(probe)
                    try? archive.save(probes)
                    if board.selection != nil { runDiagnosis() }
                }
                publish()
            }
        }
    }

    private var scanPacing: ScanPacing?
    static func scanDelay(duration: Int) -> Int {
        min(1800,max(300, min(300,max(0,duration))*6))
    }

    private func beginScan(background: Bool = false) {
        guard measurementLock >= 0, !board.scanning else { return }
        archive.publishDiskAccess(DiskAccessProbe.measure())
        ProjectFolders.shared.reload()
        scanGap = watcher.gapVersion
        if gapPending || hookScanDue { lastGapScan = epoch() }
        hookScanFrom = nil
        board.scanning = true
        if claim >= 0 { board.error = nil }
        lastAttempt = epoch()
        publish()
        var configured = scanOptions(archive: archive)
        scanPacing = background && scanRoot == dataRoot ? ScanPacing() : nil
        configured.pacing = scanPacing
        configured.scanSamples = { [weak recorder] in recorder?.scanSamples() }
        let options = configured
        scanner.async { [self] in
            let outcome = Result { () throws -> Scan in
                var result = try inventory(options)
                Inspection.complete(&result,archive:archive)
                if scanRoot == dataRoot { result.system = readSystem() }
                return result
            }
            queue.async { [self] in
                scanPacing = nil
                board.scanning = false
                switch outcome {
                case .success(let result):
                    let previous = scan
                    if !result.incomplete {
                        watcher.clearGap(under:result.root ?? readablePath(scanRoot),through:scanGap)
                    }
                    if !result.incomplete && !gapPending && result.free != nil && claim >= 0 {
                        hookScanFrom = result.from
                        checkHookGap()
                    }
                    if let previous, let a = previous.free, let b = result.free,
                       let db = try? AgentStore(archive.folder,write:true) {
                        let diff = compare(after:result,before:previous)
                        let other = LossAnalysis.volumeDelta(previous,result).flatMap {
                            checkedSum($0.filter { $0.role != "Data" }.map(\.amount))
                        }
                        let roots = diff.changes.map { change in
                            LossEpisode.Root(path:change.path,before:change.approx ? nil:change.before,
                                after:change.gone || change.approx && change.amount < 0 ? nil:change.bytes)
                        }
                        do {
                            try db.lossInterval(from:.init(at:previous.at,free:a),to:.init(at:result.at,free:b),
                                roots:roots,basis:"scan",visible:diff.net,other:other,gap:gapPending,
                                complete:LossEpisode.comparable(previous,result) && diff.coverage.isEmpty)
                        } catch { board.error = dm("DiskMoth konnte die Pfadbilanz nicht speichern.") }
                    }
                    lastCapacityProbe = nil
                    scan = result
                    board.scanAt = result.at
                    probeFree = result.free
                    probeScans.removeAll()
                    do {
                        scanStamp = nil
                        if try !archive.save(result,didStore:{ scanStamp = $0 }) {
                            self.scan?.residue = nil
                            board.error = dm("DiskMoth hat die Messung gespeichert. Die Übersicht der Projektdateien ließ sich nicht speichern.")
                        }
                    }
                    catch { board.error = dm("DiskMoth konnte die Messung nicht speichern. \(error.localizedDescription)") }
                    rememberBlocked(result, archive: archive, retry: options.retry)
                    let retained = Set(archive.scans())
                    projects.removeAll { $0.at == result.at || !retained.contains($0.at) || $0.at < result.at - 7 * 86_400 }
                    projects.append(ProjectSample(result))
                    refreshProjects()
                    note(result, after: previous)
                    if background {
                        startup.afterInventory()
                        stageStartup()
                    } else { startup.finish() }
                    if claim >= 0, !executing {
                        if !startup.pending(.twins) { compareChangedProjects(result) }
                        if !startup.pending(.stacks) { stackDesk.check(result,expectedStamp:scanStamp) }
                        if !startup.pending(.simulators) { simDesk.refresh(measure:true) }
                    }
                    // Scope activity must belong to this inventory, even with the window closed.
                    if !startup.pending(.advice), watching || result.residue != nil || epoch() - (rawAdvice?.at ?? 0) >= 1_800 { refreshAdvice(result) }
                    if board.selection != nil { runDiagnosis() }
                    DispatchQueue.main.async { self.onScan?(result) }
                case .failure(let error):
                    board.error = dm("Der Scan wurde abgebrochen. \(error.localizedDescription)")
                }
                publish()
            }
        }
    }

    private func refreshAdvice(_ scan: Scan) {
        guard claim >= 0, !refreshing, let free = board.free ?? scan.free else { return }
        refreshing = true
        let target = board.target
        let policy = Protection.read(from:archive.folder).policyRevision
        let due = (try? AgentStore(archive.folder).rows("SELECT id,revision FROM sessions WHERE recheckAt<=?",[String(epoch())])) ?? []
        board.advising = true
        analyst.async { [self] in
            if let db = try? AgentStore(archive.folder,write:true) {
                try? LegacyRunInspector.discover(scan,db:db,now:epoch())
            }
            let advice = adviser.evaluate(scan: scan, target: target, free: free)
            queue.async { [self] in
                board.advising = executing
                refreshing = false
                let job = refreshJob
                refreshJob = nil
                func finishJob(_ state: String) {
                    if let job, let db = try? AgentStore(archive.folder,write:true) {
                        _ = try? db.run("UPDATE jobs SET state=?,result=?,revision=revision+1 WHERE id=? AND state='running' AND deadline>?",
                                        [state,state == "completed" ? String(advice.at) : nil,job,String(epoch())])
                    }
                }
                guard scan.at == self.scan?.at, scan.residueID == self.scan?.residueID, policy == Protection.read(from:archive.folder).policyRevision else {
                    finishJob("stale")
                    if let newest = self.scan { refreshAdvice(newest) }
                    return
                }
                do {
                    try archive.save(advice)
                    if !due.isEmpty {
                        let db = try AgentStore(archive.folder,write:true)
                        try db.transaction {
                            for row in due {
                                try db.run("UPDATE sessions SET recheckAt=NULL WHERE id=? AND revision=?",row)
                            }
                        }
                    }
                    rawAdvice = advice
                    observeOutcomes()
                    finishJob("completed")
                } catch { finishJob("failed"); board.error = dm("DiskMoth konnte die Belege nicht speichern.") }
                resumeStack()
                drain()
                if board.selection != nil { runDiagnosis() }
                publish()
            }
        }
    }

    private func runDiagnosis() {
        guard let selection = board.selection else { return }
        let window = pulses
        let measured = probes
        board.diagnosing = true
        diagnostician.async { [self] in
            let result = diagnose(from: selection[0], to: selection[1], archive: archive, pulses: window, probes: measured)
            queue.async { [self] in
                guard board.selection == selection else { return }
                board.diagnosing = false
                board.diagnosis = result
                publish()
            }
        }
    }

    // MARK: Marks on the time axis

    private func note(_ scan: Scan, after previous: Scan?) {
        var kind = "scan"
        var text = dm("Vollscan, \(scan.at - scan.from) s")
        if scan.incomplete {
            kind = "partial"
            text = dm("Unvollständiger Scan: ") + scan.blocked.map(\.path).prefix(2).joined(separator: ", ")
        }
        if let previous {
            let changed = coverageChanges(after: scan, before: previous)
            let opened = changed.filter { $0.change == "lesbar" }
            let closed = changed.filter { $0.change != "lesbar" }
            if !opened.isEmpty || !closed.isEmpty {
                kind = "access"
                var parts: [String] = []
                if !opened.isEmpty { parts.append(dm("erstmals lesbare Pfade · \(opened.count) (\(format(opened.compactMap(\.bytes).reduce(0, +))))")) }
                if !closed.isEmpty { parts.append(dm("nicht mehr lesbare Pfade · \(closed.count) (\(format(closed.compactMap(\.bytes).reduce(0, +))))")) }
                text = dm("Zugriff geändert: ") + parts.joined(separator: ", ")
            }
        }
        marks[scan.at] = TimelineMark(at: scan.at, kind: kind, note: text)
    }

    private func buildMarks() {
        let all = archive.scans()
        // The longest window is seven days. Include the immediate predecessor for access changes.
        let start = (all.last ?? epoch()) - 7 * 86_400
        let dates = Array(all.suffix(all.reversed().prefix(while:{ $0 >= start }).count + 1))
        scanner.async { [self] in
            var previous: Scan?
            var built: [Int: TimelineMark] = [:]
            var samples: [ProjectSample] = []
            let scope = digest([StartupWork.chartSchema,Locale.current.identifier,Locale.preferredLanguages.first ?? "",ProjectRoot.home] +
                               ProjectFolders.shared.active.map { $0.prefix + String($0.single) })
            let cached = archive.chartCache()
            var retained = [Int:ChartEntry]()
            var prior: Int?, priorVersion = ""
            for at in dates {
                let version = archive.chartVersion(at)
                let key = digest([scope,priorVersion,version])
                if !version.isEmpty, let old = cached[at], old.key == key, old.sample.at == at, old.mark.at == at {
                    retained[at] = old
                    built[at] = old.mark
                    if at >= start { samples.append(old.sample) }
                    prior = at; priorVersion = version; previous = nil
                    continue
                }
                chartPacing.pause()
                guard let scan = archive.scan(at) else { continue }
                if previous == nil, let prior { previous = archive.scan(prior) }
                prior = at; priorVersion = version
                let sample = ProjectSample(scan)
                if at >= start { samples.append(sample) }
                var kind = "scan"
                var text = dm("Vollscan, \(scan.at - scan.from) s")
                if scan.incomplete { kind = "partial"; text = dm("Unvollständiger Scan") }
                if let previous {
                    let before = Set(previous.denied.filter { $0.kind == nil }.map(\.path))
                    let after = Set(scan.denied.filter { $0.kind == nil }.map(\.path))
                    if before != after {
                        let changed = coverageChanges(after: scan, before: previous)
                        let opened = changed.filter { $0.change == "lesbar" }
                        let closed = changed.filter { $0.change != "lesbar" }
                        var parts: [String] = []
                        if !opened.isEmpty { parts.append(dm("erstmals lesbare Pfade · \(opened.count) (\(format(opened.compactMap(\.bytes).reduce(0, +))))")) }
                        if !closed.isEmpty { parts.append(dm("nicht mehr lesbare Pfade · \(closed.count) (\(format(closed.compactMap(\.bytes).reduce(0, +))))")) }
                        if !parts.isEmpty {
                            kind = "access"
                            text = dm("Zugriff geändert: ") + parts.joined(separator: ", ")
                        }
                    }
                }
                built[at] = TimelineMark(at: at, kind: kind, note: text)
                if let mark = built[at], !version.isEmpty, version == archive.chartVersion(at) {
                    retained[at] = ChartEntry(key:key,mark:mark,sample:sample)
                }
                previous = scan
            }
            if retained.count != cached.count || retained.contains(where:{ cached[$0.key]?.key != $0.value.key }) {
                archive.saveChart(retained)
            }
            queue.async { [self] in
                projects = samples
                refreshProjects()
                marks.merge(built) { current, _ in current }
                publish()
            }
        }
    }
}
