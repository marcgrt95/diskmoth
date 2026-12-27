import Foundation

/// These are prompts to inspect progress, never a verdict that a process is stuck.
/// Only lifetime keys are kept between samples. No command lines or environment.
struct ProcessWatch {
    private struct Observation {
        let kind: String
        let since: Int
    }
    private struct Series {
        var generation: String
        var starts: [Int]
    }
    private var active = [String:Observation]()
    private var restarts = [String:Series]()

    private func testRunner(_ name: String) -> Bool {
        ["xctest","pytest","swift-test","jest","vitest","playwright","cargo-test"].contains(name.lowercased())
    }

    private func signal(_ item: HealthProcess, quietSessions: Set<String>) -> (String, Int)? {
        if item.sessionState == "finished", item.attribution == "session" {
            return item.isListener == true ? ("server", 60) : ("lingering", 120)
        }
        guard let cpu = item.cpu, item.readPerSecond == 0, item.writePerSecond == 0 else { return nil }
        // A whole busy core can be just a few percent of a large machine.
        let busy = 85.0 / Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
        if cpu >= busy && (item.sessionID != nil || item.project != nil) { return ("busy", 300) }
        if testRunner(item.process), let id = item.sessionID, quietSessions.contains(id),
           item.sessionState == "active", item.isListener != true { return ("idle", 300) }
        return nil
    }

    mutating func check(_ sample: HealthSample) -> [HealthFrame.Alert] {
        let now = sample.at
        let bySession = Dictionary(grouping: sample.processes.filter { $0.sessionID != nil }) { $0.sessionID! }
        let quiet = Set(bySession.compactMap { id, processes -> String? in
            guard let step = processes.compactMap(\.lastStepAt).max(), now - step >= 300,
                  processes.allSatisfy({ ($0.cpu ?? 100) < 0.02 && $0.readPerSecond == 0 && $0.writePerSecond == 0 })
            else { return nil }
            return id
        })
        var next = [String:Observation]()
        var alerts = [HealthFrame.Alert]()
        var runners = [String:[HealthProcess]]()
        for item in sample.processes {
            guard let id = item.processKey else { continue }
            if (testRunner(item.process) || item.isListener == true), let session = item.sessionID {
                runners[session + "/" + item.process, default: []].append(item)
            }
            guard let (kind, threshold) = signal(item,quietSessions:quiet) else { continue }
            let previous = active[id]
            let start = previous?.kind == kind ? previous?.since ?? now : now
            next[id] = Observation(kind:kind,since:start)
            guard now - start >= threshold else { continue }
            alerts.append(.init(kind:kind, name:item.project ?? item.app, process:item.process, seconds:now-start))
        }
        active = next
        restarts = restarts.filter { now - ($0.value.starts.last ?? 0) <= 120 }
        for (key, members) in runners {
            // Parallel test workers are not successive launches.
            guard members.count == 1, let item = members.first, let id = item.processKey else {
                restarts[key] = nil
                continue
            }
            var series = restarts[key] ?? Series(generation:id,starts:[now])
            if series.generation != id {
                series.starts.removeAll { now - $0 > 120 }
                series.starts.append(now)
                series.generation = id
                if series.starts.count >= 4, let start = series.starts.first {
                    alerts.append(.init(kind:"restart", name:item.project ?? item.app,
                                        process:item.process, seconds:now-start))
                }
            }
            restarts[key] = series
        }
        return Array(alerts.sorted { $0.seconds > $1.seconds }.prefix(5))
    }
}
