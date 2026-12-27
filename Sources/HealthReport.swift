import Foundation

/// The preflight decision concerns additional heavy work only. Existing jobs
/// keep their slots. A historical reading never authorizes a launch.
struct HealthReport {
    let frame: HealthFrame?
    let state: String
    let reserved: Bool
    let requested: Int?

    init(folder: URL, now: Int, at: Int? = nil) {
        requested = at
        let history = try? HealthHistory(folder)
        frame = try? history?.lookup(at:at,now:now)
        if at == nil, let frame, now - frame.at <= HealthHistory.freshness {
            reserved = (try? history?.reserved(frame.at)) == true
        } else { reserved = false }
        if let frame {
            if at != nil { state = "historical" }
            else if now - frame.at > HealthHistory.freshness { state = "stale" }
            else { state = "current" }
        } else { state = "missing" }
    }

    var action: String {
        guard state == "current", let frame else { return "unknown" }
        return reserved ? "wait" : frame.advice
    }

    var plan: JSONObject {
        var answer: JSONObject = ["state":state,"advice":action,"advisory":true]
        if let frame {
            answer["at"] = frame.at
            answer["reason"] = reserved ? "admitted" : frame.reason
            if action == "wait" || action == "limit" { answer["recheckSeconds"] = 15 }
        }
        if let requested { answer["requestedAt"] = requested }
        return answer
    }

    func report(details: Bool) throws -> JSONObject {
        var data = plan
        guard let frame else { return data }
        if details {
            data["sample"] = try jsonValue(frame)
            return data
        }
        data["cpuPercent"] = frame.cpu
        data["memoryBytes"] = frame.ram
        data["memoryTotalBytes"] = frame.total
        data["swapBytes"] = frame.swap
        data["swapDeltaBytes"] = frame.swapDelta
        data["memoryPressure"] = frame.pressure
        data["thermal"] = frame.thermal
        data["gpuPercent"] = frame.gpu
        data["readBytesPerSecond"] = frame.read
        data["writeBytesPerSecond"] = frame.write
        data["durationSeconds"] = frame.duration
        data["unreadable"] = frame.unreadable
        data["unassignedCPU"] = frame.unassignedCPU
        data["skippedDirectories"] = frame.skippedDirectories
        data["alerts"] = try jsonValue(Array(frame.alerts.prefix(2)))
        data["leaders"] = try jsonValue(["app","project","session"].compactMap { kind in
            frame.groups.first { $0.kind == kind }
        })
        return data
    }

    static var executable: String {
        let path = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
        return "'" + path.replacingOccurrences(of:"'",with:"'\\''") + "'"
    }

    enum Admission { case ready, timeout, unavailable }

    /// An explicit --wait bounds the delay before launch. The regular job
    /// scheduler still performs its own admission checks after this gate.
    static func delay(seconds: Int, folder: URL,
                      uptime: () -> Double = { ProcessInfo.processInfo.systemUptime },
                      sleep: (Double) -> Void = { Thread.sleep(forTimeInterval:$0) }) -> Admission {
        let deadline = uptime() + Double(seconds)
        var available = false
        while uptime() < deadline {
            let current = Self(folder:folder,now:epoch())
            available = current.state == "current" && current.action != "unknown"
            let high = (current.frame?.cpu ?? 0) >= 85 || (current.frame?.gpu ?? 0) >= 90
            if let frame = current.frame, available, !high, current.action == "go" || current.action == "watch" {
                if (try? HealthHistory(folder,reserving:true).claim(frame.at)) == true { return .ready }
            }
            sleep(max(0,min(5,deadline - uptime())))
        }
        return available ? .timeout : .unavailable
    }

}

extension StorageService {
    func healthReport(_ args: AgentRequest) throws -> AgentResponse {
        let now = clock()
        guard (args.at ?? now) <= now else { throw AgentError.invalid }
        let load = HealthReport(folder:archive.folder,now:now,at:args.at)
        var data = JSONObject()
        var warnings = [String]()
        // Keep the existing hook report and its decision for old clients.
        // On a fresh machine load monitoring also works before the first hook.
        if args.at == nil {
            do { data = try AgentStore(archive.folder).health(days:args.days ?? 7,now:now) }
            catch {
                guard load.frame != nil, args.days == nil else { throw error }
                warnings.append("hook_report_unavailable")
            }
        }
        data["load"] = try load.report(details:args.at != nil)
        return AgentResponse(data,warnings:warnings)
    }
}
