import Foundation
import Darwin

/// Only observations, never a guess about a responsible app or process.
struct GapEvidence: Codable {
    var reason: String
    var failures: Int?
    var sleepSeconds: Int?
    var readSeconds: Int?
}

struct MeasurementGap: Codable {
    let from: Int
    let to: Int
    let freeChange: Int64
    let evidence: GapEvidence?

    static let threshold = 180
    init?(_ a: Pulse, _ b: Pulse) {
        guard b.at - a.at > Self.threshold else { return nil }
        from = a.at
        to = b.at
        freeChange = b.free - a.free
        evidence = b.gapEvidence
    }
}

/// Wall time can jump. Continuous time includes sleep, uptime does not.
struct SamplingInstant {
    let at: Int
    let continuous: Double
    let awake: Double

    static func now() -> Self {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        let factor = Double(scale.numer) / Double(scale.denom) / 1e9
        return Self(at: epoch(), continuous: Double(mach_continuous_time()) * factor,
                    awake: Double(mach_absolute_time()) * factor)
    }

    func evidence(after last: Int?, since previous: Self?, failures: Int, readSeconds: Int) -> GapEvidence? {
        guard let last, at - last > MeasurementGap.threshold else { return nil }
        var result = GapEvidence(reason: "delay", failures: failures > 0 ? failures : nil,
                                 readSeconds: readSeconds >= 15 ? readSeconds : nil)
        if let previous {
            let elapsed = continuous - previous.continuous
            let sleep = Int((elapsed - (awake - previous.awake)).rounded())
            if sleep >= 5 { result.sleepSeconds = sleep }
            if abs(elapsed - Double(at - last)) > 5 { result.reason = "clock" }
            else if sleep >= 5 { result.reason = "sleep" }
            else if failures > 0 { result.reason = "capacity" }
            else if readSeconds >= 15 { result.reason = "stale" }
        } else {
            result.reason = failures > 0 ? "capacity" : "restart"
        }
        return result
    }
}

/// The capacity clock never waits for the monitor, process inspection or compression.
/// Only one process lookup and one writer can be active. Signals merge under load.
final class CapacityRecorder {
    typealias Reading = (free: Int64, total: Int64)
    typealias Inspect = (Int, Int64) -> Pulse
    struct Snapshot {
        var pulses: [Pulse]
        var total: Int64?
        var saveFailed = false
    }

    private let clock = DispatchQueue(label: "diskmoth.capacity", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let io = DispatchQueue(label: "diskmoth.timeline", qos: .utility, autoreleaseFrequency: .workItem)
    private let processes = DispatchQueue(label: "diskmoth.processes", qos: .utility, autoreleaseFrequency: .workItem)
    private let timer: DispatchSourceTimer
    private let delivery: DispatchSourceUserDataAdd
    private let writes: DispatchSourceUserDataAdd
    private let read: () -> Reading?
    private let instant: () -> SamplingInstant
    private let inspect: Inspect
    private let persist: ([Pulse]) throws -> Void
    private var state: Snapshot
    private var last: SamplingInstant?
    private var lastSave: Int?
    private var failures = 0
    private var inspecting = false
    private var fast = false
    private var stopped = false

    init(initial: [Pulse], consumer: DispatchQueue,
         instant: @escaping () -> SamplingInstant = SamplingInstant.now,
         read: @escaping () -> Reading?, inspect: @escaping Inspect,
         persist: @escaping ([Pulse]) throws -> Void,
         updated: @escaping (Snapshot) -> Void) {
        state = Snapshot(pulses: initial)
        self.instant = instant
        self.read = read
        self.inspect = inspect
        self.persist = persist
        timer = DispatchSource.makeTimerSource(queue: clock)
        writes = DispatchSource.makeUserDataAddSource(queue: io)
        delivery = DispatchSource.makeUserDataAddSource(queue: consumer)
        delivery.setEventHandler { [weak self] in
            guard let self, let snapshot = self.snapshot() else { return }
            updated(snapshot)
        }
        writes.setEventHandler { [weak self] in
            guard let self, let snapshot = self.snapshot() else { return }
            do {
                try self.persist(snapshot.pulses)
                self.clock.async { self.state.saveFailed = false }
            } catch {
                self.clock.async {
                    self.state.saveFailed = true
                    self.delivery.add(data: 1)
                }
            }
        }
        timer.setEventHandler { [weak self] in self?.collect() }
    }

    func start(interval: DispatchTimeInterval = .seconds(5), leeway: DispatchTimeInterval = .milliseconds(500)) {
        timer.schedule(deadline: .now(), repeating: interval, leeway: leeway)
        delivery.resume()
        writes.resume()
        timer.resume()
    }

    func setFast(_ enabled: Bool) { clock.async { self.fast = enabled } }
    func scanSamples() -> [Pulse]? { snapshot()?.pulses }

    private func snapshot() -> Snapshot? { clock.sync { stopped ? nil : state } }

    /// Called by the owner before it releases the measurement lock. A late process
    /// result cannot rewrite the final snapshot or a subsequent owner's history.
    func stop() throws {
        let final = clock.sync { () -> [Pulse] in
            stopped = true
            timer.cancel()
            writes.cancel()
            delivery.cancel()
            return state.pulses
        }
        try io.sync { try persist(final) }
    }

    private func collect() {
        guard !stopped else { return }
        let began = instant()
        if let last, !fast && began.continuous - last.continuous < 14 { return }
        guard let reading = read() else {
            failures += 1
            state.total = nil
            delivery.add(data: 1)
            return
        }
        let now = instant()
        // Preserve the sorted archive even if the wall clock moved backwards.
        if let end = state.pulses.last, now.at <= end.at { return }
        let reason = now.evidence(after: state.pulses.last?.at, since: last, failures: failures,
                                  readSeconds: Int(now.continuous - began.continuous))
        failures = 0
        last = now
        state.total = reading.total
        state.pulses.append(Pulse(at: now.at, free: reading.free, elapsed: nil, writers: [], gapEvidence: reason))
        if lastSave == nil || now.at - (lastSave ?? 0) >= 60 || reason != nil {
            state.pulses = Archive.compact(state.pulses, now: now.at)
            lastSave = now.at
            writes.add(data: 1)
        }
        delivery.add(data: 1)
        guard !inspecting else { return }
        inspecting = true
        processes.async { [self] in
            let result = inspect(now.at, reading.free)
            clock.async { [self] in
                inspecting = false
                guard !stopped, let index = state.pulses.lastIndex(where: { $0.at == now.at }) else { return }
                state.pulses[index] = Pulse(at: now.at, free: reading.free, elapsed: result.elapsed,
                                            writers: result.writers, gapEvidence: reason)
            }
        }
    }
}
