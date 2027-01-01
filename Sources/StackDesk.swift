import Foundation

/// What a check of one stack found. Stored for the window and for agents.
/// It never authorizes anything: before the dialog the package is judged again from the disk.
/// File states of Codex in one repository. Its own decision: nothing proves that nobody wants them back.
struct StackSteps: Codable, Equatable {
    struct Single: Codable, Equatable { let path: String; let bytes: Int64 }
    var id = "", reason = ""
    var count = 0, mixed = 0, uniqueCount = 0
    var bytes: Int64 = 0
    var unique = [Single]()
    var projects = [String]()
    /// No commit at all. These states are the only earlier versions of the project.
    var history = false

    init(_ f: StackCheckpoint) {
        history = f.history
        id = f.id; count = f.refs.count; mixed = f.mixed; uniqueCount = f.unique.count; bytes = f.bytes
        unique = f.unique.sorted { $0.bytes == $1.bytes ? $0.path < $1.path:$0.bytes > $1.bytes }.prefix(5).map { .init(path:$0.path,bytes:$0.bytes) }
    }
    init(reason: String,projects: [String] = []) { self.reason = reason; self.projects = projects }
}

struct StackCheck: Codable, Equatable {
    struct Proof: Codable, Equatable { let proof: String; let count: Int; let bytes: Int64 }
    struct Held: Codable, Equatable { let reason: String; let count: Int; let bytes: Int64; let until: Int?; let projects: [String] }
    let stackID: String
    let packageID: String?
    let keep, at, revision: Int
    let gain, possible: Int64
    let units: [StackUnit]
    let held: [Held]
    let kept, unique: [String]
    let uniqueCount: Int
    /// What an approval for later adds: a measured gain, and the projects it waits for.
    var laterGain: Int64 = 0
    var laterProjects = [String]()
    /// Proven units that only wait for running work, by path. They need an approval of their own.
    var waits = [String:Int64]()
    var origin: StackOrigin?
    var steps: StackSteps?
    /// The locks around the stack at the time of the check. Another set means: look again.
    var locks: String?
    var previewLocks: String?
    var checkedFromSec: Int?
    var checkedFromNsec: Int?

    init(_ p: StackPackage,later: StackPackage? = nil) {
        let now = Set(p.units.map(\.path))
        for u in later?.units ?? [] where !now.contains(u.path) { waits[u.path] = u.bytes }
        if let later, !waits.isEmpty {
            laterGain = max(0,later.gain-(p.isEmpty ? 0:p.gain))
            laterProjects = Array(Set(p.held.filter { StackGate.passing.contains($0.key) }.flatMap(\.value.projects)).sorted().prefix(5))
        }
        stackID = p.stack.id; packageID = p.isEmpty ? nil:p.id
        keep = p.keep; at = p.at; revision = p.revision; gain = p.isEmpty ? 0:p.gain; possible = p.isEmpty ? 0:p.possible
        units = p.units; kept = p.kept; unique = Array(p.unique.prefix(200)); uniqueCount = p.uniqueCount
        held = p.held.map { .init(reason:$0.key,count:$0.value.count,bytes:$0.value.bytes,until:$0.value.until,projects:$0.value.projects) }
            .sorted { $0.bytes == $1.bytes ? $0.reason < $1.reason:$0.bytes > $1.bytes }
    }
    var proofs: [Proof] {
        Dictionary(grouping:units,by:\.proof).map { .init(proof:$0.key.rawValue,count:$0.value.count,bytes:$0.value.reduce(0) { $0+$1.bytes }) }
            .sorted { $0.bytes == $1.bytes ? $0.proof < $1.proof:$0.bytes > $1.bytes }
    }
}

struct StackChecks: Codable {
    static let name = "stapelpruefung.lzfse"
    var version = 1
    let scanAt: Int
    var items = [StackCheck]()
    var generation: String? = nil
}

/// An agent may point at a package. The app shows the wish, a person opens the dialog.
struct StackWish: Codable, Equatable {
    static let name = "stapelwunsch.json"
    /// A person may be away for a while. The click checks everything again anyway.
    static let life = 3600
    let stackID, packageID, source: String
    let at: Int
    static func read(_ archive: Archive,now: Int = epoch()) -> StackWish? {
        guard let data = try? Data(contentsOf:archive.folder.appendingPathComponent(name)), data.count < 4096,
              let wish = try? JSONDecoder().decode(StackWish.self,from:data), wish.at <= now, now-wish.at < life else { return nil }
        return wish
    }
    func save(_ archive: Archive) throws { try JSONEncoder().encode(self).write(to:archive.folder.appendingPathComponent(Self.name),options:.atomic) }
    static func clear(_ archive: Archive) { try? FileManager.default.removeItem(at:archive.folder.appendingPathComponent(name)) }
}

extension Archive {
    func stackChecks() -> StackChecks? {
        guard let data = try? Data(contentsOf:folder.appendingPathComponent(StackChecks.name)),
              let raw = try? (data as NSData).decompressed(using:.lzfse) as Data,
              let list = try? JSONDecoder().decode(StackChecks.self,from:raw), list.version == 1 else { return nil }
        return list
    }
    func save(_ checks: StackChecks) throws {
        let data = try (JSONEncoder().encode(checks) as NSData).compressed(using:.lzfse) as Data
        try data.write(to:folder.appendingPathComponent(StackChecks.name),options:.atomic)
    }
}

/// Judges the largest stacks in the background and runs the one confirmed package.
/// Everything happens on one queue, so two runs can never overlap.
final class StackDesk {
    struct State: Codable, Equatable {
        /// One column of the timeline: a single package, or a day or week when there are too many.
        struct Bar: Codable, Equatable {
            let from, to, count: Int
            let bytes: Int64
            var name: String?
        }
        /// The same timeline under another rule. `go` and `kept` run parallel to the bars.
        struct Option: Codable, Equatable {
            let keep, units: Int
            let gain, possible, left: Int64
            var go, wait: [Int64]?
            var kept, goCount: [Int]?
            var proof: [String?]?
        }
        struct Pick: Codable, Equatable { let path, name: String; let at: Int; let bytes: Int64; let kept, proven: Bool; var only = [String]() }
        struct Item: Codable, Equatable {
            let id, title, place, sign: String
            let count: Int
            let bytes: Int64
            let since: Int
            let growth: Int64?
            /// Blocks nobody outside the stack uses, or nothing while the reading is open.
            var own: Int64?
            /// The amount is an upper bound, or a lower one because something could not be read.
            var ownUpper = false, ownPartial = false
            /// Blocks that changed copies share. Nobody can tell whether an original elsewhere holds them.
            var ownLoose: Int64?
            /// The same for the packages of the last seven days.
            var fresh: Int64?
            var freshUpper = false
            let curve: [StackIndex.Point]
            let keep: Int
            let silent: Bool
            var gain: Int64?
            var possible: Int64 = 0
            var units = 0
            var options = [Option]()
            var packageID: String?
            var checkedAt: Int?
            var proofs = [StackCheck.Proof]()
            var held = [StackCheck.Held]()
            var kept = [String]()
            var keptCount = 0
            var unique = [String]()
            var uniqueCount = 0
            /// Units that an approval for later would add.
            var waits = 0
            var laterGain: Int64 = 0
            /// The newest package by name. It tells the person what lies here.
            var latest: String?
            /// Whose tasks were at work while most of the new packages arrived.
            var origin: StackOrigin?
            var steps: StackSteps?
            /// The app went down while it looked at this stack.
            var skipped: Int?
            // Only for the stacks a person opened.
            var bars: [Bar]?
            var unit: String?
            var beyond: Int?
            var picks: [Pick]?
            var worth: StackWorth?
            /// Only for the folders that are picked right now.
            var loss: StackLoss?
            /// A look at a file came to nothing: its path, or nothing for all of them.
            var gone: String?
        }
        struct Result: Codable, Equatable {
            let title: String
            let count, skipped, unresolved: Int
            let bytes: Int64
            let freed: Int64?
            let cancelled: Bool
            let at: Int
            let reasons: [String:Int]
            var steps = false
            var stackID: String?
            /// Who had the files open.
            var programs = [String]()
            /// Something was moved and lies in its place again.
            var returned = false
        }
        var state = "index_missing"
        var evidence: Recovery.Evidence?
        /// At least this much is occupied where DiskMoth cannot look for stacks.
        var unseen: Int64?
        var items = [Item]()
        var more = 0
        /// Own space of all stacks that were read. `sizing` says that some are still open.
        var own: Int64 = 0
        var sizing = false
        /// `later` comes on top of `gain` and leaves out what is already approved.
        var bytes: Int64 = 0, gain: Int64 = 0, later: Int64 = 0
        var ready = 0
        var checking: String?
        var checkedAt: Int?
        var progress: StackRun.Step?
        var stopping = false
        var active: String?
        var approvals = [StackWatch.State]()
        var wish: StackWish?
        var result: Result?
        /// Units a stopped run left in the private stage. Read from the journal, so a restart keeps them.
        var unresolved = [StackRun.Item]()
        var message: String?
        /// The stack a message is about. Without one it concerns the whole page.
        var messageID: String?
        /// An answer of the person, not a fault.
        var messageCalm = false
        /// Broken or gone. Nothing runs until the person starts the rules again.
        var rulesLost = false
        /// Approvals that a restart ended. Words only.
        var ended = [StackNote]()
        /// Packages that are judged before the dialog, or 0. The run counts by itself afterwards.
        var asking = 0
        /// The dialog is open.
        var open = false

        mutating func invalidatePreview() {
            evidence = nil; items = []; more = 0; unseen = nil
            gain = 0; later = 0; ready = 0; checkedAt = nil; wish = nil
            bytes = 0; own = 0; state = "index_missing"
        }
    }
    enum Mode { case now, later }

    /// `shown` only keeps the window responsive. Every stack is checked, whatever the number.
    static let shown = 300, columns = 72, picks = 300

    private let archive: Archive
    private let output: (State) -> Void
    /// The work on `queue` takes minutes. A card a person opens must not wait for it, so its details come from the
    /// stored files on a queue of their own and are laid over the last state. `front` guards everything in this block.
    private let side = DispatchQueue(label:"io.github.marcgrt95.diskmoth.stack.details",qos:.userInitiated, autoreleaseFrequency: .workItem)
    /// Looking into folders takes seconds, so no list waits behind it.
    private let deep = DispatchQueue(label:"io.github.marcgrt95.diskmoth.stack.contents",qos:.userInitiated, autoreleaseFrequency: .workItem)
    private let front = NSLock()
    private var frontGeneration: String?
    private var last = State(), looking = Set<String>(), details = [String:Details](), worths = [String:Worth](), round = 0
    /// A comparison of contents can take a minute. The next choice ends it, a deletion interrupts it: a file the app
    /// itself holds open would look like one in use.
    private let scale = DispatchQueue(label:"io.github.marcgrt95.diskmoth.stack.loss",qos:.userInitiated, autoreleaseFrequency: .workItem)
    private struct Question: Equatable { let id: String; let paths: [String]; let number: Int }
    private var question: Question?, loss: (id: String,value: StackLoss)?, gone: (id: String,path: String)?, asked = 0, holds = 0
    private var weighed: TimeInterval = 0
    struct Details { let bars: [State.Bar]; let unit: String; let beyond: Int; let picks: [State.Pick] }
    private struct Worth { let mark: String; let at: TimeInterval; let value: StackWorth }
    private let queue = DispatchQueue(label:"io.github.marcgrt95.diskmoth.stack",qos:.utility, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var stopCheck = false, stopRun = false, working: String?
    private var state = State()
    private var opened = Set<String>()
    private var index: StackIndex?
    private var indexStamp: String?
    private var checks = [String:[Int:StackCheck]]()
    private var sizes = [String:OwnSize]()
    private var previews = [String:[Int:StackCheck]]()
    private var previewRules = StackRules()

    /// Keep disk lookups off the rendering path. Refresh once per publication,
    /// or for just the stack whose judgement has changed.
    private var validatedAt = -60.0
    private var validatedLocks: String?
    @discardableResult private func validate(_ one: Stack? = nil,throttle: Bool = false) -> StackEvidence {
        let rules = StackRules.read(archive), now = epoch()
        let policy = Protection.read(from:archive.folder,now:now)
        let skipped = StackSkip.all(archive)
        let proof = StackEvidence(policy:policy,rules:rules,skips:skipped,now:now)
        let all = one == nil || rules != previewRules || skipped != skips || previewRevision != policy.policyRevision || policy.unreadable
        let tick = elapsed()
        if throttle, rules == previewRules, skipped == skips, previewRevision == policy.policyRevision,
           !policy.unreadable, !proof.snapshot.moved, validatedLocks == proof.snapshot.key,
           tick >= validatedAt, tick-validatedAt < 5 { return proof }
        if all {
            previews.removeAll()
            validatedAt = tick; validatedLocks = proof.snapshot.key
        }
        previewRules = rules; previewRevision = policy.unreadable ? nil:policy.policyRevision; skips = skipped
        let stacks = all ? (index?.stacks ?? []):[one!]
        for stack in stacks {
            previews[stack.id] = nil
            for (keep,row) in checks[stack.id] ?? [:] {
                scopes[stack.id,default:[]].formUnion(row.units.compactMap(\.witness))
                if let valid = proof.alternative(row,for:stack) { previews[stack.id,default:[:]][keep] = valid }
            }
        }
        return proof
    }
    private var previewRevision: Int?
    private var skips = [String:StackSkip]()
    private var watch: StackWatch!
    private let elapsed: () -> Double
    private var lastWake = -60.0
    /// A run cut the check short. The rest follows after it.
    private var unfinished = false
    /// Set by the monitor. Claims the right to change files, or says no while something else runs.
    var indexed: ((Int,String) -> Void)?
    var claim: (() -> Bool)?
    var release: ((StackRun.Report?) -> Void)?
    var alarm: ((Stack,OwnSize,Int64?) -> Void)?

    init(_ archive: Archive,clock: @escaping () -> Int = { epoch() },elapsed: @escaping () -> Double = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC))/1e9 },
         changed: @escaping (State) -> Void) {
        self.elapsed = elapsed
        self.archive = archive
        output = changed
        over = StackNote.read(archive); noted = over; state.ended = over
        watch = StackWatch(archive,clock:clock,elapsed:elapsed,ready:{ [weak self] id,package,allowed in self?.execute(id,package,allowed) },changed:{ [weak self] list in
            self?.note()
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.state.approvals = list
                self.state.ended = self.remaining
                self.changed(self.state)
            }
        })
    }

    private func changed(_ next: State) {
        front.lock(); defer { front.unlock() }
        last = next
        output(dressed())
    }
    /// Only with `front` held.
    private func dressed() -> State {
        var state = last
        guard let proof = state.evidence, let generation = proof.generation,
              proof.indexStamp != nil, proof.indexStamp == StackEvidence.indexStamp(archive),
              proof.scanStamp == StackEvidence.scanStamp(archive,at:proof.scanAt),
              generation == frontGeneration else { state.invalidatePreview(); return state }
        for i in state.items.indices where looking.contains(state.items[i].id) {
            let id = state.items[i].id
            state.items[i].worth = worths[id]?.value
            if let loss, loss.id == id { state.items[i].loss = loss.value }
            if let gone, gone.id == id { state.items[i].gone = gone.path }
            guard state.items[i].picks == nil, let d = details[id] else { continue }
            state.items[i].bars = d.bars; state.items[i].unit = d.unit; state.items[i].beyond = d.beyond; state.items[i].picks = d.picks
        }
        return state
    }
    /// The list first, it only needs the stored scan. Looking into the folders follows.
    private func prepare(_ ids: [String]) {
        front.lock(); let round = round; front.unlock()
        // After a new scan an answer from before it is worth nothing.
        func wanted(_ id: String) -> Bool { front.lock(); defer { front.unlock() }; return round == self.round && looking.contains(id) }
        func put(_ id: String,_ change: () -> Void) {
            front.lock(); defer { front.unlock() }
            guard round == self.round, looking.contains(id) else { return }
            change(); output(dressed())
        }
        guard let index = archive.stacks(), StackEvidence.current(index,in:archive) else { return }
        front.lock(); let matching = frontGeneration == index.generation; front.unlock()
        guard matching else { return }
        let rules = StackRules.read(archive), stacks = index.stacks.filter { ids.contains($0.id) }
        guard !stacks.isEmpty else { return }
        let known = rules.unreadable ? [:]:StackEvidence.accepted(archive,index:index)
        let proof = StackEvidence(policy:Protection.read(from:archive.folder),rules:rules,skips:StackSkip.all(archive),now:epoch())
        for stack in stacks where wanted(stack.id) {
            let keep = rules.amount(stack.id), d = Self.details(stack,proof.validated(known[stack.id]?[keep],for:stack),keep)
            put(stack.id) { details[stack.id] = d }
        }
        deep.async { [self] in for stack in stacks where stack.sign == .pile || stack.sign == .product {
            let mark = digest([String(stack.bytes),String(stack.count)]+stack.members.flatMap { [$0.path,String($0.changed)] })
            // Contents change without a scan, so a card that opens again after a minute looks again.
            let now = ProcessInfo.processInfo.systemUptime
            front.lock(); let fresh = worths[stack.id].map { $0.mark == mark && now-$0.at < 60 } == true; front.unlock()
            guard !fresh, wanted(stack.id) else { continue }
            var value = StackWorth.read(stack.members.map(\.path),cancelled:{ !wanted(stack.id) })
            if stack.count > stack.members.count { value.partial = true; value.high = true }
            put(stack.id) { worths[stack.id] = Worth(mark:mark,at:now,value:value) }
        } }
    }
    /// After a scan or a deletion nothing older may speak for an open card.
    private func relook() {
        front.lock(); round += 1; frontGeneration = index?.generation; last.invalidatePreview(); worths = [:]; details = [:]; loss = nil; gone = nil; let ids = Array(looking); front.unlock()
        weigh()
        if !ids.isEmpty { side.async { [self] in prepare(ids) } }
    }
    // MARK: What a choice would cost

    /// The folders a person has picked right now. Without any the question is over.
    func weigh(_ id: String,_ paths: [String]) {
        front.lock()
        asked += 1; gone = nil
        question = paths.isEmpty ? nil:Question(id:id,paths:paths,number:asked)
        if loss?.id != id || loss?.value.picks != paths { loss = nil }
        output(dressed())
        front.unlock()
        weigh()
    }
    /// Files change while somebody thinks about them. The old answer stands until the new one is there.
    func freshen() { weigh(after:60) }
    private func weigh(after age: TimeInterval? = nil) {
        scale.async { [self] in
            front.lock(); let now = question, round = round
            let due = loss == nil || age.map { ProcessInfo.processInfo.systemUptime-weighed >= $0 } == true
            let open = now.map { looking.contains($0.id) && due && holds == 0 } == true; front.unlock()
            guard open, let now else { return }
            func current() -> Bool { front.lock(); defer { front.unlock() }; return question == now && self.round == round && holds == 0 && looking.contains(now.id) }
            var value = StackLoss(picks:now.paths); value.failed = true
            if let stack = archive.stacks()?.stacks.first(where:{ $0.id == now.id }) {
                // Always from the disk. Only the comparison of two unchanged files is remembered.
                if let db = try? AgentStore(archive.folder) {
                    guard let found = StackJudge(StorageService(archive:archive).view(),db:db,cancelled:{ !current() }).loss(stack,paths:now.paths) else { return }
                    value = found
                }
            }
            front.lock(); defer { front.unlock() }
            guard question == now, self.round == round, looking.contains(now.id) else { return }
            weighed = ProcessInfo.processInfo.systemUptime
            guard loss?.id != now.id || loss?.value != value else { return }
            loss = (now.id,value); output(dressed())
        }
    }
    /// Before anything asks who uses the files. Comes back when the last one is closed.
    private func hold() { front.lock(); holds += 1; front.unlock(); scale.sync {} }
    private func unhold() { front.lock(); holds -= 1; front.unlock(); weigh() }

    /// What Quick Look may show for this card: the files the page lists, nothing else. The first one is the one that was clicked.
    func views(_ id: String,_ path: String?) -> (paths: [String],at: Int)? {
        // A folder on the way may have become a link to somewhere else. What lies in the cloud is not fetched for a look.
        func there(_ path: String) -> Bool {
            var st = stat()
            guard lstat(path,&st) == 0, [S_IFREG,S_IFDIR].contains(st.st_mode & S_IFMT), local_data(&st) != 0 else { return false }
            let fd = open_local_file(path)
            if fd >= 0 { close(fd) }
            return fd >= 0
        }
        front.lock(); defer { front.unlock() }
        // A film on show would be a file in use.
        guard holds == 0, let proof = last.evidence, proof.indexStamp == StackEvidence.indexStamp(archive),
              proof.scanStamp == StackEvidence.scanStamp(archive,at:proof.scanAt) else { return nil }
        let list = !looking.contains(id) ? []:path == nil ? worths[id]?.value.largest ?? []:loss?.id == id ? loss?.value.files.filter(\.look).map(\.path) ?? []:[]
        if let path, !list.contains(path) { return nil }
        let ready = list.filter(there), at = path == nil ? 0:ready.firstIndex(of:path!)
        gone = ready.isEmpty || at == nil ? (id,path ?? ""):nil
        output(dressed())
        return gone == nil ? (ready,at!):nil
    }

    static func details(_ stack: Stack,_ check: StackCheck?,_ keep: Int) -> Details {
        let (_,bars,unit) = Self.bars(stack), owners = Set(stack.members.map(\.path))
        // A proof for one app says nothing about the recording beside it. Only a folder without anything else counts as proven.
        let backed = Set((check?.units ?? []).map(\.path)), above = backed.reduce(into:Set<String>()) { set, path in
            var p = path
            while p.count > 1, !owners.contains(p) { p = (p as NSString).deletingLastPathComponent; set.insert(p) }
        }
        func covered(_ path: String) -> Bool {
            if backed.contains(path) { return true }
            guard above.contains(path), let names = try? FileManager.default.contentsOfDirectory(atPath:path).filter({ $0 != ".DS_Store" }), !names.isEmpty else { return false }
            return names.allSatisfy { covered(path+"/"+$0) }
        }
        let proven = Set(stack.members.map(\.path).filter(covered))
        // The judge keeps the newest here as well, even where no build tells versions apart.
        let newest = Set(stack.members.prefix(keep).map(\.path))
        let picks = stack.members.sorted { $0.bytes == $1.bytes ? $0.path < $1.path:$0.bytes > $1.bytes }.prefix(Self.picks).map { m in
            State.Pick(path:m.path,name:(m.path as NSString).lastPathComponent,at:m.born,bytes:m.bytes,
                       kept:newest.contains(m.path) || Self.stays(m.path,check),proven:proven.contains(m.path),
                       only:(check?.unique ?? []).filter { isUnder($0,m.path) })
        }
        return Details(bars:bars,unit:unit,beyond:max(0,stack.count-stack.members.count),picks:Array(picks))
    }

    /// Notes of the last start that nobody has read yet, and what the file holds. Both under their own lock.
    private var over = [StackNote](), noted = [StackNote]()
    private let noteLock = NSLock()
    private var remaining: [StackNote] { noteLock.lock(); defer { noteLock.unlock() }; return over }
    /// Live approvals and ended ones share the file. Written at once, not behind a long check: quitting must not
    /// lose a note, and a withdrawn approval must not come back as one that the restart ended.
    private func note(clear: Bool = false) {
        noteLock.lock(); defer { noteLock.unlock() }
        let states = watch.states, touched = Set(states.map(\.stackID))
        over.removeAll { clear || touched.contains($0.stackID) }
        let next = states.filter { [.waiting,.running].contains($0.phase) }.map { StackNote(stackID:$0.stackID,title:$0.title,at:$0.approvedAt) }+over
        guard next != noted else { return }
        noted = next
        StackNote.write(next,archive)
    }
    func clearNotes() { note(clear:true); queue.async { [self] in state.ended = remaining; changed(state) } }

    private func flag(_ change: () -> Void) { lock.lock(); change(); lock.unlock() }
    private func read(_ value: () -> Bool) -> Bool { lock.lock(); defer { lock.unlock() }; return value() }

    // MARK: Checks

    /// Judges the stacks of the current scan, largest first. A stop keeps what is known so far.
    /// The first check after a scan also turns its arrivals into stacks.
    private func adopt(_ candidate: StackIndex?) {
        let stamp = StackEvidence.indexStamp(archive)
        let candidate = candidate.flatMap { value in
            stamp != nil && archive.stacks()?.generation == value.generation && StackEvidence.current(value,in:archive) ? value:nil
        }
        indexStamp = stamp
        let changed = index?.generation != candidate?.generation || index?.scanStamp != candidate?.scanStamp
        index = candidate
        checks = [:]
        if changed { attempts.removeAll(); scopes.removeAll(); state.invalidatePreview(); relook() }
        sizes = archive.ownSizes().matching(candidate?.stacks ?? [])
        if let candidate { checks = StackEvidence.accepted(archive,index:candidate) }
        validate()
    }

    func check(_ scan: Scan? = nil,expectedStamp: String? = nil) {
        flag { stopCheck = false }
        queue.async { [self] in
            unfinished = false
            let previous = archive.stacks()
            if let scan {
                guard let expectedStamp, archive.scans().last == scan.at, StackEvidence.scanStamp(archive,at:scan.at) == expectedStamp else { return }
            }
            // The archive omits arrivals. A queued dialog may interrupt the proof,
            // but must let this scan publish its index before the dialog runs.
            let keepIndexing = { [self] in read { !stopCheck || !stopRun } }
            if let scan, scan.arrivals != nil, previous.map({ !StackEvidence.matches($0,latest:scan.at,stamp:expectedStamp) }) ?? true,
               let fresh = StackIndex.build(scan,archive:archive,previous:previous,expectedStamp:expectedStamp,running:keepIndexing),
               keepIndexing(), StackEvidence.current(fresh,in:archive) {
                do { try archive.save(fresh) } catch { state.messageCalm = false; state.messageID = nil; state.message = dm("Die Stapel konnten nicht gespeichert werden.") }
            }
            attempts.removeAll()
            adopt(archive.stacks().flatMap { StackEvidence.current($0,in:archive) ? $0:nil })
            if let scan, let expectedStamp, let index,
               StackEvidence.matches(index,latest:scan.at,stamp:expectedStamp) {
                indexed?(scan.at,expectedStamp)
            }
            render()
            guard let index else { return }
            var rules = StackRules.read(archive)
            let known = Set(index.stacks.map(\.id)), crashed = StackSkip.all(archive)
            for id in crashed.keys { checks[id] = nil; sizes[id] = nil }
            checks = checks.filter { known.contains($0.key) }
            sizes = sizes.matching(index.stacks)
            measure(index.stacks.filter { !rules.silent.contains($0.id) && crashed[$0.id] == nil })
            for stack in ordered(index.stacks) where !rules.silent.contains(stack.id) && crashed[stack.id] == nil {
                guard !read({ stopCheck }) else { unfinished = true; break }
                // A foreground scan just verified these alternatives. Repeating the
                // same read at background speed would hide the offer for minutes.
                let now = epoch()
                if let rows = previews[stack.id], rows[rules.amount(stack.id)]?.units.isEmpty == false,
                   StackRules.choices.allSatisfy({ keep in
                       guard let row = rows[keep] else { return false }
                       return row.at <= now && row.at > now - 60
                   }) { continue }
                judge(stack)
                if unfinished { break }
            }
            state.checking = nil
            store(index)
            for item in rules.due(index.stacks,sizes:sizes,now:epoch()) {
                if (try? rules.save(archive)) != nil, let size = sizes[item.stack.id] { alarm?(item.stack,size,previews[item.stack.id]?[rules.amount(item.stack.id)]?.gain) }
            }
            render()
        }
    }

    /// Metadata only, so it comes before the proofs. A reading that fails leaves the size open instead of guessing.
    private func measure(_ stacks: [Stack]) {
        let due = stacks.ranked(sizes).filter { sizes[$0.id]?.fits($0,now:epoch()) != true }
        guard !due.isEmpty else { return }
        state.sizing = true
        for stack in due {
            guard !read({ stopCheck }) else { unfinished = true; break }
            let allowance = BackgroundReads.Allowance()
            guard BackgroundReads.shared.checkpoint(allowance) else { unfinished = true; break }
            let size = try? autoreleasepool {
                try StackSkip.guarded(stack,archive) {
                    try OwnSize.read(stack,cancelled:{ [self] in
                        read { stopCheck } || !BackgroundReads.shared.checkpoint(allowance)
                    })
                }
            }
            if allowance.exceeded || read({ stopCheck }) { unfinished = true; break }
            sizes[stack.id] = size
            render()
        }
        state.sizing = false
        try? archive.save(sizes)
        render()
    }

    /// Blocks changed hands without any sign in the stacks: a merge, or a removal somewhere else.
    func forgetSizes() { queue.async { [self] in expireSizes() } }
    private func expireSizes() {
        sizes = [:]
        try? archive.save(sizes)
    }

    private func judge(_ stack: Stack) {
        guard let index, indexStamp == StackEvidence.indexStamp(archive),
              index.scanStamp == StackEvidence.scanStamp(archive,at:index.scanAt) else { unfinished = true; return }
        guard !StackRules.read(archive).unreadable else { checks[stack.id] = nil; return }
        checks[stack.id] = nil; previews[stack.id] = nil
        state.checking = stack.id
        render()
        do {
            let allowance = BackgroundReads.Allowance()
            defer { if allowance.exceeded { unfinished = true } }
            let preview = BackgroundReads.Preview(cancelled:{ [self] in
                read { stopCheck } || allowance.exceeded || !BackgroundReads.shared.checkpoint(allowance)
            }, pace:BackgroundReads.shared.pace)
            guard !preview.cancelled() else { return }
            let list = try StackSkip.guarded(stack,archive) {
                try BackgroundReads.$preview.withValue(preview) {
                    try autoreleasepool {
                        let result = try Self.judge(stack,archive:archive,cancelled:preview.cancelled)
                        guard !preview.cancelled() else { throw AgentError.timeout }
                        return result
                    }
                }
            }
            if !read({ stopCheck }) { checks[stack.id] = list; if stack.sign == .checkpoint, opened.contains(stack.id) { look(stack) } }
        } catch { if !read({ stopCheck }) { checks[stack.id] = nil } }
        validate(stack)
        render()
    }

    /// Also used by a scan from the terminal, so its first answer is complete.
    static func judge(_ stack: Stack,archive: Archive,cancelled: @escaping () -> Bool = { false }) throws -> [Int:StackCheck] {
        guard stack.sign == .pile || stack.sign == .product else {
            let snapshot = autoreleasepool { StackEvidence.LockSnapshot(Protection.read(from:archive.folder,now:epoch()).locks ?? []) }
            let locks = snapshot.value(stack)
            return Dictionary(uniqueKeysWithValues:StackRules.choices.map { keep in
                var check = StackCheck(StackPackage(stack:stack,units:[],gain:0,possible:0,held:["managed":.init(count:stack.count,bytes:stack.bytes)],kept:[],
                                                    unique:[],uniqueCount:0,keep:keep,at:epoch(),revision:0))
                check.locks = locks
                if stack.sign == .checkpoint { check.previewLocks = snapshot.preview(stack,check) }
                return (keep,check)
            })
        }
        // Read before the long look. A lock that ends meanwhile has to count as a change afterwards.
        let snapshot = autoreleasepool { StackEvidence.LockSnapshot(Protection.read(from:archive.folder,now:epoch()).locks ?? []) }
        let locks = snapshot.value(stack)
        let db = try AgentStore(archive.folder)
        let judge = autoreleasepool { StackJudge(StorageService(archive:archive).view(),db:db,cancelled:cancelled) }
        var start = timespec()
        guard clock_gettime(CLOCK_REALTIME,&start) == 0 else { throw AgentError.store }
        let list = try judge.packages(for:stack,keeps:StackRules.choices)
        // A second look only where something waits. It names the units that an approval for later would cover.
        let open = list.values.filter { !StackGate.passing.isDisjoint(with:$0.held.keys) }.map(\.keep).sorted()
        let later = open.isEmpty ? [:]:try judge.packages(for:stack,keeps:open,waiting:true)
        let origin = try? StackOrigin.read(stack,db:db)
        return Dictionary(uniqueKeysWithValues:list.map {
            var check = StackCheck($0.value,later:later[$0.key])
            check.origin = origin; check.locks = locks
            check.previewLocks = snapshot.preview(stack,check)
            check.checkedFromSec = start.tv_sec; check.checkedFromNsec = start.tv_nsec
            return ($0.key,check)
        })
    }

    private func store(_ index: StackIndex) {
        guard self.index?.generation == index.generation, StackEvidence.current(index,in:archive),
              archive.stacks()?.generation == index.generation else { return }
        let rows = index.stacks.flatMap { (checks[$0.id] ?? [:]).sorted { $0.key < $1.key }.map(\.value) }
        try? archive.save(StackChecks(scanAt:index.scanAt,items:rows,generation:index.generation))
    }

    private func look(_ stack: Stack) {
        guard let steps = try? StackSkip.guarded(stack,archive,{ try Self.steps(stack,archive:archive,cancelled:{ [self] in read { stopCheck } }) }), !read({ stopCheck }) else { return }
        for keep in (checks[stack.id] ?? [:]).keys { checks[stack.id]![keep]!.steps = steps }
    }

    /// The lock is asked first. Reading a busy repository would be work for nothing.
    private static func steps(_ stack: Stack,archive: Archive,cancelled: @escaping () -> Bool) throws -> StackSteps {
        let service = StorageService(archive:archive), db = try AgentStore(archive.folder)
        var gate = try StackGate(service.view(),db:db)
        gate.observe([stack.place])
        if let hold = gate.hold(stack.place,changed:0,born:0) { return StackSteps(reason:hold.code,projects:hold.projects) }
        let check = try StackCheckpoint.check(stack,db:db,service:service,cancelled:cancelled)
        if let finding = check.finding { return StackSteps(finding) }
        return StackSteps(reason:check.hold?.code ?? "changed",projects:check.hold?.projects ?? [])
    }

    /// Keep the last witness scope while a lock prevents the judge from
    /// finding the same witness again. Repeating a failed check needs a change.
    private var attempts = [String:String]()
    private var scopes = [String:Set<String>]()
    private func recheck() {
        guard let index, !read({ stopCheck }), StackEvidence.current(index,in:archive),
              indexStamp == StackEvidence.indexStamp(archive) else { return }
        let now = epoch(), proof = validate(throttle:true)
        guard !previewRules.unreadable, let revision = previewRevision else { return }
        var pending = [String:String]()
        for stack in index.stacks {
            let id = stack.id, keep = previewRules.amount(id)
            guard !previewRules.silent.contains(id), skips[id] == nil else { attempts[id] = nil; continue }
            let check = checks[id]?[keep]
            let expired = check.map { row in
                row.held.compactMap(\.until).filter { $0 <= now && $0 > row.at }.max()
            } ?? nil
            let scope = scopes[id] ?? []
            let locks = proof.snapshot.preview(stack,extra:scope)
            let key = digest([index.generation ?? "",String(keep),String(revision),locks,String(expired ?? 0)])
            guard previews[id]?[keep] == nil || expired != nil || (attempts[id] != nil && attempts[id] != key)
            else { continue }
            if attempts[id] != key { pending[id] = key }
        }
        guard !pending.isEmpty else { return }
        for stack in ordered(index.stacks.filter { pending[$0.id] != nil }).prefix(8) where !read({ stopCheck }) {
            attempts[stack.id] = pending[stack.id]
            judge(stack)
        }
        state.checking = nil
        store(index)
        render()
    }

    // A long comparison can overlap hundreds of signals. Render the latest
    // state once when the queue is free, and allow one follow-up during render.
    private var refreshQueued = false
    func refresh() {
        guard read({ if refreshQueued { return false }; refreshQueued = true; return true }) else { return }
        queue.async { [self] in
            flag { refreshQueued = false }
            if index == nil || indexStamp != StackEvidence.indexStamp(archive) || index?.scanStamp != index.flatMap({ StackEvidence.scanStamp(archive,at:$0.scanAt) }) { adopt(archive.stacks()) } else { validate(throttle:true) }
            render()
        }
    }

    /// Details cost space in every update, so only opened stacks carry them.
    func open(_ ids: [String]) {
        let ids = Array(ids.prefix(3))
        front.lock(); looking = Set(ids); details = details.filter { looking.contains($0.key) }
        if let id = question?.id, !looking.contains(id) { question = nil }
        if let id = loss?.id, !looking.contains(id) { loss = nil }
        gone = nil; front.unlock()
        side.async { [self] in prepare(ids) }
        queue.async { [self] in
            opened = Set(ids); render()
            // Reading a repository takes seconds per gigabyte. Only a person who looks is worth it.
            guard !read({ stopCheck }) else { return }
            let crashed = StackSkip.all(archive)
            for stack in archive.stacks()?.stacks ?? [] where stack.sign == .checkpoint && crashed[stack.id] == nil && opened.contains(stack.id) && checks[stack.id]?.values.first?.steps == nil {
                state.checking = stack.id; changed(state)
                look(stack); state.checking = nil
                if let index = index ?? archive.stacks() { store(index) }
                render()
            }
        }
    }

    /// A person wants another try after a crash.
    func unskip(_ id: String) { queue.async { [self] in StackSkip.forget(id,archive); render() }; check() }

    func setKeep(_ id: String,_ amount: Int) {
        guard StackRules.choices.contains(amount) else { return }
        // A confirmation belongs to the rule the person saw.
        halt(id,"keep_changed")
        change { $0.keep[id] = amount == StackRules.standard ? nil:amount }
    }

    func setSilent(_ id: String,_ on: Bool) {
        if on { halt(id,"kept_by_user") }
        change { if on { $0.silent.insert(id) } else { $0.silent.remove(id) } }
        if !on { check() }
    }

    /// What a person kept or raised is unknown now. No older approval may outlive that.
    func restartRules() {
        queue.async { [self] in
            for item in watch.states { watch.revoke(item.packageID,because:"keep_changed") }
            do { state.messageCalm = false; state.messageID = nil; try StackRules.restart(archive); state.message = nil }
            catch { state.message = dm("DiskMoth konnte die Regeln nicht zurücksetzen. Löschen bleibt gesperrt.") }
            render()
        }
        check()
    }

    /// At once, not behind the work that is going on: the rule itself is written only after a run has ended.
    private func halt(_ id: String,_ code: String) {
        let items = watch.states.filter { $0.stackID == id }
        for item in items { watch.revoke(item.packageID,because:code) }
        if read({ working == id }) || items.contains(where:{ $0.phase == .running }) { stop() }
    }

    private func change(_ edit: @escaping (inout StackRules) -> Void) {
        queue.async { [self] in
            var rules = StackRules.read(archive)
            edit(&rules)
            state.messageCalm = false; state.messageID = nil
            do { try rules.save(archive); state.message = nil }
            catch { state.message = dm("Die Regel ließ sich nicht speichern. Die bisherige Regel gilt weiter.") }
            render()
        }
    }

    // MARK: Runs

    func stop() {
        flag { stopCheck = true; stopRun = true }
        queue.async { [self] in changed(state) }
    }

    /// At once, not behind a long check: the approval could still start from there. A run that just began stops too.
    func revoke(_ packageID: String) {
        let runs = watch.states.contains { $0.packageID == packageID && $0.phase == .running }
        watch.revoke(packageID)
        if runs { stop() }
    }
    /// Runs often. A look at open files costs a second, so an approval gets one per minute.
    private var wakeQueued = false
    private var nextRecheck = 0.0
    static func recheckDelay(_ duration: Double) -> Double {
        min(60,max(5,4*duration))
    }
    private var nextHiddenPreview = 0.0
    func wake(visible: Bool = true) {
        guard read({ if wakeQueued { return false }; wakeQueued = true; return true }) else { return }
        queue.async { [self] in
            flag { wakeQueued = false }
            let now = elapsed()
            if now-lastWake >= 60 { lastWake = now; watch.wake() }
            // Only idle-time previews back off. The approval clock above,
            // a new scan and explicit requests stay independent.
            let start = elapsed()
            guard start >= nextRecheck, visible || start >= nextHiddenPreview else { return }
            // Never delay an approved check above. Coalesce only speculative retries.
            if !visible { nextHiddenPreview = start + 300 }
            recheck()
            let end = elapsed()
            nextRecheck = end + Self.recheckDelay(end-start)
        }
    }

    /// Tries again to put back or finish what a stopped run left behind.
    func retry() {
        queue.async { [self] in
            defer { release?(nil); render() }
            state.messageCalm = false; state.messageID = nil
            do { try StackRun.recover(AgentStore(archive.folder,write:true),archive:archive); state.message = nil }
            catch { state.message = dm("DiskMoth konnte die Ablage nicht prüfen. Alles darin bleibt unverändert.") }
        }
    }

    /// Judges the stack again, shows the frozen list and acts on exactly that list.
    /// `expected` is what the person saw. Another result needs another look, not a surprise.
    func run(_ id: String,mode: Mode,paths: [String]? = nil,confirm: @escaping (StackPackage,Mode) -> Bool) {
        flag { stopCheck = true; stopRun = false }
        queue.async { [self] in
            hold()
            var report: StackRun.Report?
            defer {
                unhold()
                state.progress = nil; state.asking = 0; state.active = nil; state.stopping = false; release?(report); render()
                // Without this no lock and no rest period would be noticed again before the next scan.
                flag { stopCheck = false; working = nil }
                if unfinished { check() }
            }
            state.message = nil; state.messageCalm = false; state.messageID = id; state.result = nil
            state.active = id
            flag { working = id }
            state.progress = .init(phase:.checking,done:0,total:0,bytes:0)
            do {
                guard let stack = archive.stacks()?.stacks.first(where:{ $0.id == id }) else {
                    throw AgentError("stale",dm("Der Stapel hat sich geändert. DiskMoth hat die Ansicht aktualisiert."),4)
                }
                state.asking = paths?.count ?? stack.count
                changed(state)
                let rules = StackRules.read(archive)
                guard !rules.unreadable else { throw AgentError("rules_unreadable",dm("Die Regeln für Stapel sind nicht lesbar. Löschen bleibt gesperrt."),3) }
                let db = try AgentStore(archive.folder,write:true), service = StorageService(archive:archive)
                let stopped = { [self] in read { stopRun } }
                var package = try StackSkip.guarded(stack,archive) {
                    try paths.map { try StackJudge(service.view(),db:db,cancelled:stopped).chosen(stack,paths:$0,keep:rules.amount(id)) }
                        ?? StackJudge.packages(for:stack,keeps:[rules.amount(id)],waiting:mode == .later,db:db,service:service,cancelled:stopped)[rules.amount(id)]
                }
                guard !stopped() else { return }
                if paths != nil, let units = package?.units, !units.isEmpty { package?.worth = StackWorth.read(units.map(\.path),cancelled:stopped) }
                guard !stopped() else { return }
                guard let package else { throw AgentError.conflict }
                if paths == nil, mode == .now { validate(stack) }
                // Proven and picked units never share a list. The dialog could not name the difference.
                guard package.sound, package.units.allSatisfy({ ($0.proof == .chosen) == (paths != nil) }) else { throw AgentError.conflict }
                guard !package.isEmpty else { state.message = dm("Du kannst gerade nichts löschen. Beim Stapel siehst du, warum."); return }
                if mode == .later {
                    guard shown({ confirm(package,mode) }) else { return declined(dm("Du hast das Vormerken abgebrochen. Nichts für später vorgemerkt.")) }
                    if !watch.approve(package) { state.message = dm("Für diesen Stapel läuft schon ein Vorgang.") }
                    return
                }
                report = try perform(package,db:db,service:service) { p in self.shown { confirm(p,mode) } && !self.vetoed(id,package.keep) }
                if report == nil { declined() }
            } catch { state.message = (error as? AgentError)?.message ?? dm("Der Vorgang wurde unterbrochen. Die Ansicht zeigt den aktuellen Stand.") }
        }
    }

    /// The bar must not look busy while it waits for a person.
    private func shown(_ dialog: () -> Bool) -> Bool {
        flag { missed = false }
        state.asking = 0; state.open = true; changed(state)
        defer { state.open = false; changed(state) }
        return dialog()
    }

    /// The dialog never opened, for example because another window came to the front. That is no answer of the person.
    func unseen() { flag { missed = true } }
    private var missed = false
    private func declined(_ words: String = dm("Du hast das Löschen abgebrochen. Nichts gelöscht.")) {
        // A rule that changed in between has already said why.
        if let id = state.messageID { attempts[id] = nil }
        guard state.message == nil else { return }
        let missed = read { self.missed }
        state.message = missed ? dm("DiskMoth konnte den Dialog nicht öffnen. Nichts gelöscht."):words
        state.messageCalm = !missed
    }

    /// The dialog can stand open for hours. The rules are read again after its answer.
    private func vetoed(_ id: String,_ keep: Int) -> Bool {
        guard let code = StackRules.read(archive).veto(id,keep:keep) else { return false }
        state.message = code == "policy_unreadable" ? dm("Die Regeln für Stapel sind nicht lesbar. Gelöscht wurde nichts.")
            :code == "kept_by_user" ? dm("Du behältst jetzt den ganzen Stapel. Gelöscht wurde nichts."):dm("Inzwischen sollen mehr Fassungen bleiben. Gelöscht wurde nichts.")
        return true
    }

    private func perform(_ package: StackPackage,db: AgentStore,service: StorageService,deadline: Int? = nil,confirm: (StackPackage) -> Bool) throws -> StackRun.Report? {
        let report = try StackRun.perform(db,service:service,package:package,verify:StackJudge(service.view(),db:db).verifier(package),confirm:confirm,
                                          cancelled:{ [self] in read { stopRun } },deadline:deadline,progress:{ [self] step in
            state.progress = step
            state.stopping = read { stopRun }
            changed(state)
        })
        guard let report else { return nil }
        checks[package.stack.id] = nil; attempts[package.stack.id] = nil
        if report.removedCount > 0 { expireSizes(); relook() }
        state.result = .init(title:package.stack.title,count:report.removedCount,skipped:report.skippedCount.values.reduce(0,+),
                             unresolved:report.unresolved.count,bytes:report.bytes,freed:report.freed,cancelled:report.cancelled,
                             at:epoch(),reasons:report.skippedCount,stackID:package.stack.id,programs:report.programs ?? [],returned:report.returned == true)
        return report
    }

    /// Codex' file states are never part of a package and never approved in advance.
    func clearSteps(_ id: String,confirm: @escaping (StackCheckpoint) -> Bool) {
        flag { stopCheck = true; stopRun = false }
        queue.async { [self] in
            hold()
            var report: StackRun.Report?
            defer {
                unhold()
                state.progress = nil; state.asking = 0; state.active = nil; state.stopping = false; release?(report); render()
                flag { stopCheck = false; working = nil }
                if unfinished { check() }
            }
            state.message = nil; state.messageCalm = false; state.messageID = id; state.result = nil; state.active = id
            flag { working = id }
            state.progress = .init(phase:.checking,done:0,total:1,bytes:0)
            changed(state)
            do {
                // Direct requests can precede the first window refresh.
                if index == nil { adopt(archive.stacks()) }
                guard let index, StackEvidence.current(index,in:archive),
                      indexStamp == StackEvidence.indexStamp(archive),
                      let stack = index.stacks.first(where:{ $0.id == id && $0.sign == .checkpoint }) else {
                    throw AgentError("stale",dm("Der Stapel hat sich geändert. DiskMoth hat die Ansicht aktualisiert."),4)
                }
                let keep = StackRules.read(archive).amount(id)
                guard !vetoed(id,keep) else { return }
                let stopped = { [self] in read { stopRun } }
                let db = try AgentStore(archive.folder,write:true), service = StorageService(archive:archive)
                let check = try StackSkip.guarded(stack,archive) { try StackCheckpoint.check(stack,db:db,service:service,cancelled:stopped) }
                guard !stopped() else { return }
                guard let finding = check.finding else {
                    state.message = dm("Du kannst die Zwischenstände gerade nicht löschen. Den Grund siehst du auf der Karte.")
                    for keep in (checks[id] ?? [:]).keys { checks[id]![keep]!.steps = StackSteps(reason:check.hold?.code ?? "changed",projects:check.hold?.projects ?? []) }
                    return
                }
                // The card tells the same as the dialog, also after a cancel.
                // A scan may have yielded to this click before creating the
                // checkpoint rows. These carry no offer or automatic approval.
                checks[id] = try Self.judge(stack,archive:archive)
                for keep in (checks[id] ?? [:]).keys { checks[id]![keep]!.steps = StackSteps(finding) }
                validate(stack)
                store(index)
                report = try StackCheckpoint.perform(db,service:service,finding:finding,confirm:{ f in self.shown { confirm(f) } && !self.vetoed(id,keep) },cancelled:stopped) { [self] step in
                    state.progress = step; state.stopping = step.phase != .removing && read { stopRun }; changed(state)
                }
                guard let report else { return declined() }
                checks[id] = nil
                if report.removedCount > 0 { expireSizes() }
                state.result = .init(title:stack.title,count:report.removedCount,skipped:report.skippedCount.values.reduce(0,+),
                                     unresolved:report.unresolved.count,bytes:report.bytes,freed:report.freed,cancelled:report.cancelled,
                                     at:epoch(),reasons:report.skippedCount,steps:true,stackID:id,programs:report.programs ?? [],returned:report.returned == true)
                unfinished = true
            } catch { state.message = (error as? AgentError)?.message ?? dm("Der Vorgang wurde unterbrochen. Die Ansicht zeigt den aktuellen Stand.") }
        }
    }

    /// An approval from earlier. The watch lets only the confirmed units through.
    private func execute(_ id: String,_ package: StackPackage,_ allowed: @escaping (StackPackage) -> Bool) {
        queue.async { [self] in
            // Without the right to change files the approval keeps waiting.
            guard claim?() == true else { return watch.finished(id,nil) }
            flag { stopRun = false }
            var report: StackRun.Report?
            hold()
            defer { unhold(); state.progress = nil; state.asking = 0; state.active = nil; state.stopping = false; release?(report); render() }
            state.active = package.stack.id
            state.message = nil; state.messageCalm = false; state.messageID = package.stack.id
            changed(state)
            do { report = try perform(package,db:AgentStore(archive.folder,write:true),service:StorageService(archive:archive),deadline:watch.deadline(id),confirm:allowed) }
            catch { state.message = (error as? AgentError)?.message ?? dm("Ein unbekannter Fehler hat das Löschen der vorgemerkten Pakete abgebrochen.") }
            watch.finished(id,report)
        }
    }

    // MARK: View

    private func ordered(_ stacks: [Stack]) -> [Stack] { stacks.ranked(sizes) }

    private func render() {
        defer { changed(state) }
        state.evidence = nil
        if index == nil, let saved = archive.stacks(), StackEvidence.current(saved,in:archive) { adopt(saved) }
        guard let index, indexStamp != nil, indexStamp == StackEvidence.indexStamp(archive), index.scanStamp == StackEvidence.scanStamp(archive,at:index.scanAt) else { state.invalidatePreview(); return }
        let rules = StackRules.read(archive), now = epoch()
        if rules != previewRules { validate() }
        let list = ordered(index.stacks)
        skips = StackSkip.all(archive)
        let live = list.filter { !rules.silent.contains($0.id) }
        state.items = (live+list.filter { rules.silent.contains($0.id) }).prefix(Self.shown).map { item($0,rules,index) }
        state.more = max(0,list.count-Self.shown)
        state.unseen = index.unseen.flatMap { $0 >= gb ? $0:nil }
        state.bytes = live.reduce(0) { $0+$1.bytes }
        state.own = live.reduce(0) { $0+(sizes[$1.id]?.bytes ?? 0) }
        let available = live.compactMap { stack -> StackCheck? in
            guard skips[stack.id] == nil, checks[stack.id] != nil else { return nil }
            return previews[stack.id]?[rules.amount(stack.id)]
        }
        let ready = RecoverySelection.stacks(available)
        if !rules.unreadable && (live.count == available.count || !ready.isEmpty) {
            state.evidence = .piles(available,scanAt:index.scanAt,complete:live.count == available.count)
        }
        if state.evidence == nil { state.evidence = .init(scanAt:index.scanAt,measured:false) }
        state.evidence?.generation = index.generation
        state.evidence?.indexStamp = indexStamp
        state.evidence?.scanStamp = index.scanStamp
        state.gain = checkedSum(ready.map(\.gain)) ?? 0
        state.ready = state.gain == 0 ? 0:ready.count
        let promised = Set(watch.states.filter { [.waiting,.running].contains($0.phase) }.map(\.stackID))
        let eligible = ready + available.filter { $0.packageID == nil }
        state.later = checkedSum(eligible.filter { !promised.contains($0.stackID) }.map(\.laterGain)) ?? 0
        state.unresolved = (try? StackRun.unresolved(AgentStore(archive.folder),archive:archive)) ?? state.unresolved
        state.checkedAt = available.map(\.at).min()
        state.state = live.isEmpty ? "empty":state.ready > 0 ? "ready":live.contains { previews[$0.id] == nil && skips[$0.id] == nil } ? "open":"waiting"
        state.wish = StackWish.read(archive,now:now).flatMap { wish in !rules.unreadable && skips[wish.stackID] == nil && live.contains {
            $0.id == wish.stackID && ($0.sign == .checkpoint && wish.packageID == $0.id || previews[$0.id]?[rules.amount($0.id)]?.packageID == wish.packageID)
        } ? wish:nil }
        state.rulesLost = rules.unreadable
    }

    private func item(_ stack: Stack,_ rules: StackRules,_ index: StackIndex) -> State.Item {
        let keep = rules.amount(stack.id)
        var item = State.Item(id:stack.id,title:stack.title,place:stack.place,sign:stack.sign.rawValue,count:stack.count,bytes:stack.bytes,
                              since:stack.days.first?.day ?? stack.members.map(\.born).min() ?? index.scanAt,growth:stack.weekAgo.map { stack.bytes-$0 },
                              curve:Self.thin(index.curves[stack.id] ?? []),keep:keep,silent:rules.silent.contains(stack.id))
        item.skipped = skips[stack.id]?.at
        if let size = sizes[stack.id] {
            item.own = size.bytes; item.ownUpper = size.upper; item.ownPartial = size.partial; item.ownLoose = size.more ? size.loose:nil
            item.fresh = size.fresh; item.freshUpper = size.freshUpper
        }
        item.latest = stack.sign == .product ? nil:stack.members.first.map { Self.name($0.path,stack) }
        let known = rules.unreadable || item.skipped != nil || item.silent || checks[stack.id] == nil ? [:]:previews[stack.id] ?? [:]
        let check = stack.sign == .checkpoint && known[keep] != nil ? checks[stack.id]?[keep]:known[keep]
        if let check {
            item.gain = check.gain; item.possible = check.possible; item.units = check.units.count; item.packageID = check.packageID; item.checkedAt = check.at
            item.proofs = check.proofs; item.held = Array(check.held.prefix(6))
            item.waits = check.waits.count; item.laterGain = check.laterGain
            // Every build in a pile may be called the same. The package around it tells them apart.
            let names = check.kept.map { Self.name($0,stack) }.reduce(into:[String]()) { if !$0.contains($1) { $0.append($1) } }
            item.kept = Array(names.prefix(5)); item.keptCount = names.count
            item.unique = Array(check.unique.prefix(8)); item.uniqueCount = check.uniqueCount
            item.origin = check.origin; item.steps = check.steps
        }
        item.options = known.values.sorted { $0.keep < $1.keep }.map {
            .init(keep:$0.keep,units:$0.units.count,gain:$0.gain,possible:$0.possible,left:max(0,stack.bytes-$0.gain))
        }
        if opened.contains(stack.id) {
            let (groups,bars,unit) = Self.bars(stack)
            item.bars = bars; item.unit = unit
            for i in item.options.indices { Self.fill(&item.options[i],known[item.options[i].keep]!,groups,stack.members.prefix(item.options[i].keep).map(\.path)) }
            let d = Self.details(stack,check,keep)
            item.beyond = d.beyond; item.picks = d.picks
        }
        return item
    }

    static func name(_ path: String,_ stack: Stack) -> String {
        guard stack.sign != .product, isUnder(path,stack.place), path != stack.place else { return path }
        return String(path.dropFirst(stack.place.count+1).prefix { $0 != "/" })
    }

    private static func stays(_ path: String,_ check: StackCheck?) -> Bool {
        check?.kept.contains { isUnder($0,path) || isUnder(path,$0) } == true
    }

    static func thin(_ points: [StackIndex.Point]) -> [StackIndex.Point] {
        guard points.count > 24 else { return points }
        return (0..<24).map { points[$0*(points.count-1)/23] }
    }

    /// Oldest first. Single packages while they fit, then days, then weeks. Totals of days and weeks
    /// come from all members, the groups only from the stored ones.
    static func bars(_ stack: Stack,calendar: Calendar = .current) -> ([[Stack.Member]],[State.Bar],String) {
        let members = stack.members.sorted { $0.born == $1.born ? $0.path < $1.path:$0.born < $1.born }
        if stack.count <= columns, members.count == stack.count {
            return (members.map { [$0] },members.map { .init(from:$0.born,to:$0.born,count:1,bytes:$0.bytes,name:($0.path as NSString).lastPathComponent) },"package")
        }
        let week = stack.days.count > columns
        func start(_ at: Int) -> Int {
            let date = Date(timeIntervalSince1970:Double(at))
            return Int((calendar.dateInterval(of:week ? .weekOfYear:.day,for:date)?.start ?? date).timeIntervalSince1970)
        }
        let days = Dictionary(grouping:stack.days) { start($0.day) }, groups = Dictionary(grouping:members) { start($0.born) }
        let list = days.keys.sorted().suffix(columns).map { key -> ([Stack.Member],State.Bar) in
            let part = days[key]!
            return (groups[key] ?? [],.init(from:key,to:part.map(\.day).max() ?? key,count:part.reduce(0) { $0+$1.count },bytes:part.reduce(0) { $0+$1.bytes }))
        }
        return (list.map(\.0),list.map(\.1),week ? "week":"day")
    }

    private static func fill(_ option: inout State.Option,_ check: StackCheck,_ groups: [[Stack.Member]],_ newest: [String]) {
        // A unit lies inside one member or is one. Look its folder up instead of comparing every pair.
        var owner = [String:Int]()
        for (i,group) in groups.enumerated() { for m in group { owner[m.path] = i } }
        func column(_ path: String) -> (Int,String)? {
            var p = path
            while p.count > 1 { if let i = owner[p] { return (i,p) }; p = (p as NSString).deletingLastPathComponent }
            return nil
        }
        var go = [Int64](repeating:0,count:groups.count), proof = [String?](repeating:nil,count:groups.count)
        var going = groups.map { _ in Set<String>() }, kept = going
        for u in check.units { if let (i,m) = column(u.path) { go[i] += u.bytes; going[i].insert(m); proof[i] = proof[i] ?? u.proof.rawValue } }
        var wait = [Int64](repeating:0,count:groups.count)
        for (path,bytes) in check.waits { if let (i,_) = column(path) { wait[i] += bytes } }
        option.wait = wait
        // Where no build tells versions apart, the newest packages stay by date.
        for path in check.kept.isEmpty ? newest:check.kept { if let (i,m) = column(path) { kept[i].insert(m) } }
        option.go = go; option.goCount = going.map(\.count); option.kept = kept.map(\.count); option.proof = proof
    }
}
