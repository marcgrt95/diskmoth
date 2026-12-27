import Foundation

/// A snapshot always represents one observation. Device traffic, per-process I/O
/// and the change in free space have separate sources and are never added together.
struct HealthFrame: Codable {
    let at: Int
    var gap: Bool
    let free: Int64
    let cpu, gpu: Double?
    let ram, total, swap, swapDelta: Int64?
    let pressure, thermal: String?
    let read, write: Double?
    let processCount, unreadable, skippedDirectories: Int
    let unassignedCPU: Double?
    let reason, advice: String
    let duration: Int
    let groups: [Group]
    let alerts: [Alert]

    struct Alert: Codable {
        let kind, name, process: String
        let seconds: Int
    }

    struct Group: Codable {
        let kind, name, process: String
        let sessionID, attribution: String?
        let count: Int
        let partial: Bool
        var writtenBytes: Int64?
        var observedSince: Int?
        let cpu, read, write: Double?
        let ram: Int64?

        private static func sum<T: AdditiveArithmetic>(_ values: [T]) -> T? {
            values.isEmpty ? nil : values.reduce(.zero, +)
        }

        init(_ kind: String, _ key: String, members: [HealthProcess], reason: String) {
            self.kind = kind
            count = members.count
            partial = members.contains {
                $0.cpu == nil || $0.footprint == nil || $0.readPerSecond == nil || $0.writePerSecond == nil
            }
            let first = members.max { a, b in
                a.weight(reason) < b.weight(reason)
            }!
            process = first.process
            sessionID = kind == "session" ? key : nil
            let evidence = Set(members.compactMap(\.attribution))
            if kind == "app" { attribution = first.app.isEmpty ? "direct" : "ancestor" }
            else if evidence.contains("ambiguous") { attribution = "ambiguous" }
            else if evidence.contains("step") { attribution = "step" }
            else if evidence.count == 1 { attribution = evidence.first }
            else { attribution = "cwd" }
            if kind == "session" {
                // A CLI wrapper may belong to Terminal, or even DiskMoth.
                // Keep the registered client separate from the observed app.
                name = [first.sessionClient ?? first.app, first.project, String(key.suffix(8))]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            } else { name = key }
            cpu = Self.sum(members.compactMap(\.cpu)).map { min(100, $0) }
            read = Self.sum(members.compactMap(\.readPerSecond))
            write = Self.sum(members.compactMap(\.writePerSecond))
            ram = Self.sum(members.compactMap(\.footprint))
        }

        func weight(_ reason: String) -> Double {
            if reason == "memory" { return Double(ram ?? 0) }
            if reason == "io" { return (write ?? 0) + (read ?? 0) }
            return cpu ?? 0
        }

        /// Include the largest readers, writers and memory users even when
        /// they do not appear among the largest CPU consumers.
        static func leaders(_ processes: [HealthProcess], reason: String) -> [Self] {
            var result: [Self] = []
            for kind in ["app", "project", "session"] {
                let buckets = Dictionary(grouping: processes) { $0.key(kind) }
                var groups = buckets.compactMap { key, members -> Self? in
                    guard let key, !key.isEmpty else { return nil }
                    return Self(kind,key,members:members,reason:reason)
                }
                groups.sort {
                    let a = $0.weight(reason), b = $1.weight(reason)
                    if a != b { return a > b }
                    if $0.ram != $1.ram { return ($0.ram ?? 0) > ($1.ram ?? 0) }
                    return $0.name < $1.name
                }
                var selected = Array(groups.prefix(kind == "app" ? 8 : 6))
                for metric in [\Self.cpu, \Self.read, \Self.write] {
                    if let top = groups.max(by: { ($0[keyPath:metric] ?? 0) < ($1[keyPath:metric] ?? 0) }),
                       (top[keyPath:metric] ?? 0) > 0, !selected.contains(where: { $0.name == top.name }) {
                        selected.append(top)
                    }
                }
                if let top = groups.max(by: { ($0.ram ?? 0) < ($1.ram ?? 0) }),
                   !selected.contains(where: { $0.name == top.name }) { selected.append(top) }
                result.append(contentsOf:selected)
            }
            return result
        }
    }
}

private extension HealthProcess {
    func key(_ kind: String) -> String? {
        switch kind {
        case "session": return sessionID
        case "project": return project
        default: return app.isEmpty ? process : app
        }
    }

    func weight(_ reason: String) -> Double {
        if reason == "memory" { return Double(footprint ?? 0) }
        if reason == "io" { return (writePerSecond ?? 0) + (readPerSecond ?? 0) }
        return cpu ?? 0
    }
}

/// All state belongs to one sampling stream. Never continue a duration across
/// sleep, an interval with missing counters or another launch of the app.
struct HealthAnalysis {
    private var lastAt: Int?
    private var lastSwap: Int64?
    private var totals = [String:(since:Int,bytes:Int64)]()
    private var since = [String:Int]()
    private var watch = ProcessWatch()

    mutating func observe(_ sample: HealthSample) -> HealthFrame {
        let now = sample.at
        let contiguous = lastAt.map { now > $0 && now - $0 <= HealthHistory.freshness } == true && sample.elapsed != nil
        if !contiguous {
            since.removeAll()
            totals.removeAll()
            watch = ProcessWatch()
        }
        let delta: Int64? = contiguous ? sample.swapUsed.flatMap { value in
            lastSwap.map { value - $0 }
        } : nil
        defer { lastAt = now; lastSwap = sample.swapUsed }
        // Hysteresis avoids repeatedly changing the recommendation at a boundary.
        for (resource, value, high, low) in [
            ("cpu", sample.cpu, 85.0, 75.0), ("gpu", sample.gpu, 90.0, 80.0),
            ("io", sample.traffic, 250_000_000.0, 160_000_000.0)
        ] {
            if let value, value >= (since[resource] == nil ? high : low) {
                since[resource] = since[resource] ?? now
            } else { since[resource] = nil }
        }
        let hot = sample.thermal == "critical" || sample.thermal == "serious"
        let pressure = sample.pressure == "warning" || sample.pressure == "critical"
        since["thermal"] = hot ? since["thermal"] ?? now : nil
        since["memory"] = pressure ? since["memory"] ?? now : nil
        let reason: String
        let advice: String
        if pressure || hot {
            reason = sample.pressure == "critical" || !hot ? "memory" : "thermal"
            advice = hot || sample.pressure == "critical" || (delta ?? 0) >= 128_000_000 ? "wait" : "limit"
        } else if let resource = ["cpu","gpu","io"].first(where: { key in
            since[key].map { now - $0 >= 30 } ?? false
        }) {
            reason = resource
            if resource == "io" { advice = "watch" }
            else { advice = resource == "cpu" && (sample.cpu ?? 0) >= 95 ? "wait" : "limit" }
        } else if !contiguous {
            reason = "warming"
            advice = "unknown"
        } else if sample.cpu == nil || sample.pressure == nil || sample.thermal == nil {
            reason = "unknown"
            advice = "unknown"
        } else if !since.isEmpty || (sample.cpu ?? 0) >= 70 || (sample.gpu ?? 0) >= 80 {
            reason = "busy"
            advice = "watch"
        } else {
            reason = "normal"
            advice = "go"
        }
        let measured = sample.processes.compactMap(\.cpu)
        let residual = measured.isEmpty ? nil : sample.cpu.map { max(0,$0 - measured.reduce(0,+)) }
        var groups = HealthFrame.Group.leaders(sample.processes,reason:reason)
        var next = [String:(since:Int,bytes:Int64)]()
        if contiguous, let previous = lastAt, let seconds = sample.elapsed {
            for index in groups.indices {
                let row = groups[index]
                guard let rate = row.write, let bytes = Int64(exactly:(rate * seconds).rounded()) else { continue }
                let key = row.kind + "/" + (row.sessionID ?? row.name)
                let value = totals[key] ?? (since:previous,bytes:Int64(0))
                let (amount,overflow) = value.bytes.addingReportingOverflow(bytes)
                guard !overflow else { continue }
                groups[index].writtenBytes = amount
                groups[index].observedSince = value.since
                next[key] = (value.since,amount)
            }
        }
        totals = next
        return HealthFrame(at:now, gap:!contiguous, free:sample.free, cpu:sample.cpu, gpu:sample.gpu,
            ram:sample.memoryUsed, total:sample.memoryTotal, swap:sample.swapUsed, swapDelta:delta,
            pressure:sample.pressure, thermal:sample.thermal, read:sample.readPerSecond,
            write:sample.writePerSecond, processCount:sample.processCount, unreadable:sample.unreadable,
            skippedDirectories:sample.skippedDirectories, unassignedCPU:residual,
            reason:reason, advice:advice, duration:now - (since[reason] ?? now),
            groups:groups, alerts:watch.check(sample))
    }
}

private extension HealthSample {
    var traffic: Double? {
        guard let readPerSecond, let writePerSecond else { return nil }
        return readPerSecond + writePerSecond
    }
}
