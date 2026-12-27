import Foundation

@main
struct GapChecks {
    static func main() throws {
        guard let folder = Archive.testLocation, folder.path.hasPrefix("/private/tmp/") else { fatalError() }
        let archive = try Archive(folder)
        let start = epoch() - 3 * 86400
        func instant(_ seconds: Int, slept: Int = 0, jumped: Int = 0) -> SamplingInstant {
            .init(at: start + seconds + jumped, continuous: Double(seconds), awake: Double(seconds - slept))
        }
        let zero = instant(0)
        func cause(_ end: SamplingInstant, failures: Int = 0, read: Int = 0) -> GapEvidence? {
            end.evidence(after: start, since: zero, failures: failures, readSeconds: read)
        }
        precondition(cause(instant(180)) == nil)
        precondition(cause(instant(181))?.reason == "delay")
        precondition(cause(instant(200, slept: 175))?.sleepSeconds == 175)
        precondition(cause(instant(15, jumped: 600))?.reason == "clock")
        precondition(cause(instant(190), failures: 4)?.failures == 4)
        precondition(cause(instant(210), read: 191)?.reason == "stale")
        precondition(instant(220).evidence(after: start, since: nil, failures: 0, readSeconds: 0)?.reason == "restart")
        let legacy = try JSONDecoder().decode(Pulse.self, from: Data(#"{"at":30,"free":100,"writers":[]}"#.utf8))
        precondition(legacy.gapEvidence == nil)

        func pulse(_ n: Int, _ free: Int64) -> Pulse {
            .init(at: start + n, free: free, elapsed: nil, writers: [])
        }
        var values = [pulse(0, 100),pulse(10, 500),pulse(205, 200),pulse(210, 900),
                      pulse(220, 1000),pulse(401, 2000),pulse(603, 2000),pulse(613, 1900)]
        values[2].gapEvidence = cause(instant(195, slept: 170))
        let minute = 60 - (start % 60)
        let short = [pulse(minute-175,100),pulse(minute,200),pulse(minute+45,300)]
        let compressed = Archive.compact(short, now: epoch())
        precondition(series(compressed, from:start-200, to:start+600).gaps.isEmpty)
        let saved = Archive.compact(values, now: epoch())
        try archive.save(saved)
        let loaded = archive.pulses()
        let chart = series(loaded, from: start, to: start + 1000, buckets: 1)
        precondition(chart.details.map(\.freeChange) == [-300,1000,0])
        precondition(chart.details.first?.evidence?.reason == "sleep")
        precondition(chart.details.last?.evidence == nil)
        precondition(chart.gaps.flatMap { $0 }.allSatisfy { t in chart.points.contains { $0.at == t } })
        let d = diagnose(from: start+16, to: start+199, archive: archive, pulses: loaded, probes: [])
        precondition(d.gapSeconds == 183 && d.measurementGaps?.first?.freeChange == -300)
        precondition(freshness(archive: archive, pulses: [pulse(0,0),pulse(7600,42)], now:start+7600).gapSeconds == 7200)

        // Real timers with a simulated clock. Block analysis, path lookups and disk writes
        // at the same time. Neither backpressure nor wake-up can fabricate a free-space value.
        let monitor = DispatchQueue(label: "test.monitor")
        let release = DispatchSemaphore(value: 0), blocked = DispatchSemaphore(value: 0)
        let ready = DispatchSemaphore(value: 0), delivered = DispatchSemaphore(value: 0)
        let disk = DispatchSemaphore(value: 0), lookup = DispatchSemaphore(value: 0)
        monitor.async { blocked.signal(); release.wait() }
        blocked.wait()
        var ticks = 0
        var time = 0
        var snapshots = 0
        var final = [Pulse]()
        let recorder = CapacityRecorder(initial: [], consumer: monitor,
            instant: { time += 1; return instant(time * 15) },
            read: {
                ticks += 1
                if ticks == 22 { ready.signal() }
                if (3...16).contains(ticks) { return nil }
                return (Int64(ticks), 10000)
            },
            inspect: { at, free in
                blocked.signal()
                lookup.wait()
                return Pulse(at: at, free: free, elapsed: 15, writers: [])
            },
            persist: { pulses in
                if final.isEmpty { blocked.signal(); disk.wait() }
                final = pulses
            },
            updated: { snapshot in
                snapshots += 1
                if snapshot.pulses.count >= 8 { delivered.signal() }
            })
        recorder.start(interval:.milliseconds(15), leeway:.milliseconds(1))
        for signal in [blocked, blocked, ready] { precondition(signal.wait(timeout:.now()+6) == .success) }
        release.signal()
        disk.signal()
        precondition(delivered.wait(timeout:.now()+3) == .success)
        try recorder.stop()
        lookup.signal()
        monitor.sync { precondition(snapshots >= 1 && snapshots < 10) }
        precondition(final.prefix(4).map(\.free) == [1,2,17,18])
        precondition(final[2].gapEvidence?.reason == "capacity" && final[2].gapEvidence?.failures == 14)
        precondition(final.last!.free >= 22 && Set(final.map(\.at)).count == final.count)
        print("Capacity clock, blocked queues, gap evidence, legacy history, clipping and downsampling OK")
    }
}
