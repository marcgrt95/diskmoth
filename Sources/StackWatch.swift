import Foundation

/// Decide now, run later. A person confirmed exact versions in the dialog while tasks still worked
/// beside them. The approval lives in the memory of the running app and nowhere else, so no file and
/// no request can create, extend or change it. A restart ends it.
///
/// The caller wakes it on its own queue, when a task ends and every five minutes. It never removes
/// anything itself: it reports that the way is free, and StackRun checks everything once more.
final class StackWatch {
    struct State: Codable, Equatable {
        enum Phase: String, Codable { case waiting, running, done, expired, revoked }
        /// The package that was confirmed. The key for revoke and finished.
        let packageID, stackID, title: String
        /// What is still approved.
        var count: Int
        var bytes: Int64
        let approvedAt, expiresAt: Int
        var phase = Phase.waiting
        var waitingFor: String?
        /// Always complete. A changed unit leaves alone, a changed witness takes every unit that leans on it.
        var dropped = [StackRun.Item]()
        var report: StackRun.Report?
    }
    typealias Confirm = (StackPackage) -> Bool

    static let lifetime = 24*3600
    static let pause = 300

    private struct Approval {
        let package: StackPackage
        var units: [StackUnit]
        var state: State
        /// Counts through sleep and ignores a clock that somebody sets back.
        let began: Double
        var free: Double?
        let token = UUID()
    }
    private let archive: Archive
    private let clock: () -> Int
    private let elapsed: () -> Double
    private let ready: (String,StackPackage,@escaping Confirm) -> Void
    private let changed: ([State]) -> Void
    private let lock = NSLock()
    private var approvals = [String:Approval]()

    init(_ archive: Archive,clock: @escaping () -> Int = { epoch() },
         elapsed: @escaping () -> Double = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC))/1e9 },
         ready: @escaping (String,StackPackage,@escaping Confirm) -> Void,changed: @escaping ([State]) -> Void) {
        self.archive = archive; self.clock = clock; self.elapsed = elapsed
        self.ready = ready; self.changed = changed
    }

    var states: [State] {
        lock.lock(); defer { lock.unlock() }
        return approvals.values.map(\.state).sorted { ($0.approvedAt,$0.packageID) < ($1.approvedAt,$1.packageID) }
    }

    private func edit<T>(_ change: () -> T) -> T {
        lock.lock()
        let result = change()
        lock.unlock()
        changed(states)
        return result
    }

    /// Only after the native dialog showed exactly this package. One approval per stack, the last one counts.
    @discardableResult
    func approve(_ package: StackPackage) -> Bool {
        guard package.sound, !package.isEmpty, package.units.count <= StackRun.maximum else { return false }
        let now = clock()
        return edit {
            guard approvals[package.stack.id]?.state.phase != .running else { return false }
            let state = State(packageID:package.id,stackID:package.stack.id,title:package.stack.title,count:package.units.count,
                              bytes:package.units.reduce(0) { $0+$1.bytes },approvedAt:now,expiresAt:now+Self.lifetime)
            approvals[package.stack.id] = Approval(package:package,units:package.units,state:state,began:elapsed())
            return true
        }
    }

    /// Always possible. A run that already passed its confirmation is stopped by its own cancel.
    func revoke(_ packageID: String,because code: String? = nil) {
        edit {
            guard let key = key(packageID), [.waiting,.running].contains(approvals[key]!.state.phase) else { return }
            approvals[key]!.state.phase = .revoked
            approvals[key]!.state.waitingFor = code
        }
    }

    private func key(_ packageID: String) -> String? { approvals.first { $0.value.state.packageID == packageID }?.key }

    private func expired(_ a: Approval) -> Bool {
        let now = clock()
        return now >= a.state.expiresAt || now < a.state.approvedAt-60 || elapsed()-a.began >= Double(Self.lifetime)
    }

    /// Reasons that end on their own. Everything else takes the unit out for good. A later task may look
    /// like the maker of a unit. The seal tells for sure once that task has ended.
    static let passing = StackGate.passing.union(["session_output","reuse_locked","recent","activity_unknown","reserved",
                                                  "needs_recovery","policy_unreadable","timeout"])

    func wake() {
        lock.lock()
        let waiting = approvals.filter { $0.value.state.phase == .waiting }
        lock.unlock()
        for (key,approval) in waiting.sorted(by:{ $0.value.state.approvedAt < $1.value.state.approvedAt }) { look(key,approval) }
    }

    private func look(_ key: String,_ a: Approval) {
        // Applies the result only to the approval that was looked at. It may be gone or replaced by now.
        func update(_ change: (inout Approval) -> Void) {
            edit {
                guard var now = approvals[key], now.token == a.token, now.state.phase == .waiting else { return }
                change(&now)
                approvals[key] = now
            }
        }
        if expired(a) { return update { $0.state.phase = .expired; $0.state.waitingFor = nil } }
        if let code = StackRules.read(archive).veto(key,keep:a.package.keep) {
            return update {
                if !Self.passing.contains(code) { $0.state.phase = .revoked }
                $0.state.waitingFor = code; $0.free = nil
            }
        }
        guard let db = try? AgentStore(archive.folder), var gate = try? StackGate(StorageService(archive:archive,clock:clock).view(),db:db,now:clock()) else {
            return update { $0.state.waitingFor = "policy_unreadable"; $0.free = nil }
        }
        gate.observe(a.units.map(\.path))
        var units = [StackUnit](), dropped = [StackRun.Item](), hold: String?, witnesses = [String:String]()
        func drop(_ unit: StackUnit,_ reason: String) { dropped.append(.init(path:unit.path,bytes:unit.bytes,reason:reason)) }
        for unit in a.units {
            // A task may still write. Looking at the content pays off only after it.
            if let h = gate.hold(unit.path,changed:unit.changed,born:unit.born) {
                if Self.passing.contains(h.code) { hold = hold ?? h.code; units.append(unit) } else { drop(unit,h.code) }
                continue
            }
            do {
                guard try StackSeal.read(unit.path).seal == unit.seal else { drop(unit,"changed"); continue }
                if let w = unit.witness {
                    if witnesses[w] == nil { witnesses[w] = (try? StackSeal.read(w,removable:false).seal) ?? "" }
                    guard witnesses[w] == unit.witnessSeal else { drop(unit,"witness_changed"); continue }
                }
                units.append(unit)
            } catch {
                let code = (error as? AgentError)?.code ?? "unreadable"
                if Self.passing.contains(code) { hold = hold ?? code; units.append(unit) } else { drop(unit,code) }
            }
        }
        let now = elapsed()
        guard !units.isEmpty, hold == nil, let first = a.free, now-first >= Double(Self.pause) else {
            return update {
                $0.units = units
                $0.state.count = units.count; $0.state.bytes = units.reduce(0) { $0+$1.bytes }
                $0.state.dropped += dropped
                $0.state.waitingFor = units.isEmpty ? nil:hold ?? "second_look"
                $0.free = hold == nil ? $0.free ?? now:nil
                // Nothing of the approval is left.
                if units.isEmpty { $0.state.phase = .done }
            }
        }
        // Rules can get a new number without touching these units. They were just asked again.
        guard let gain = try? SetGain.read(units.map(\.path)) else { return update { $0.free = nil } }
        let p = a.package
        let next = StackPackage(stack:p.stack,units:units,gain:gain.gain,possible:gain.possible,held:[:],kept:p.kept,unique:p.unique,
                                uniqueCount:p.uniqueCount,keep:p.keep,at:clock(),revision:gate.revision)
        var go = false
        update {
            $0.units = units
            $0.state.count = units.count; $0.state.bytes = units.reduce(0) { $0+$1.bytes }
            $0.state.dropped += dropped
            $0.state.waitingFor = nil
            $0.state.phase = .running
            go = true
        }
        guard go else { return }
        ready(a.state.packageID,next) { [weak self] shown in self?.confirms(key,a.token,shown) ?? false }
    }

    /// Stands in for the dialog that already took place. It lets through what was confirmed and nothing else.
    private func confirms(_ key: String,_ token: UUID,_ shown: StackPackage) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let a = approvals[key], a.token == token, a.state.phase == .running, !expired(a),
              shown.stack.id == key, !shown.isEmpty, StackRules.read(archive).veto(key,keep:a.package.keep) == nil else { return false }
        return shown.units.allSatisfy(a.units.contains)
    }

    /// The run itself has to stop when the day is over. A clock that was set back does not win time.
    func deadline(_ packageID: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard let key = key(packageID), let a = approvals[key] else { return nil }
        return min(a.state.expiresAt,clock()+max(0,Self.lifetime-Int(elapsed()-a.began)))
    }

    /// The desk reports how the run ended. Without any removal attempt the approval keeps waiting.
    func finished(_ packageID: String,_ report: StackRun.Report?) {
        edit {
            guard let key = key(packageID), var a = approvals[key], a.state.phase == .running else { return }
            if let report, !report.action.isEmpty { a.state.phase = .done; a.state.report = report }
            else { a.state.phase = .waiting; a.free = nil }
            approvals[key] = a
        }
    }
}
