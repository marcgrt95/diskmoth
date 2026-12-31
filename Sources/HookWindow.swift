import Foundation

/// Local baseline, independent of process lifetime. No task IDs or payloads.
struct HookWindow: Codable {
    let build, archive: String
    let since: Int
    let counts: [String:Int]

    private static func file(_ db: AgentStore) -> URL {
        db.directory.appendingPathComponent("hook-window-v1")
    }

    static func read(_ db: AgentStore) -> Self? {
        let path = file(db).path
        let fd = open(path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_size <= 65536, let data = try? FileHandle(fileDescriptor:fd,closeOnDealloc:false).read(upToCount:65537),
              let window = try? JSONDecoder().decode(Self.self,from:data),
              window.archive == db.archiveID, window.build == AgentStore.build,
              window.since >= 0, window.counts.values.allSatisfy({ (0...1_000_000_000).contains($0) })
        else { return nil }
        return window
    }

    // Only the monitor holding the app lock creates an epoch. A CLI call cannot reset it.
    static func begin(_ db: AgentStore, now: Int) {
        guard read(db) == nil else { return }
        guard let faults = try? HookDelivery.readFaults(db,since:now-30*86400) else { return }
        let counts = Dictionary(faults.map { ($0.bucket,$0.count) },uniquingKeysWith:max)
        let value = Self(build:AgentStore.build,archive:db.archiveID,since:now,counts:counts)
        try? JSONEncoder().encode(value).write(to:file(db),options:.atomic)
    }

    func report(_ db: AgentStore, now: Int, queue: [HookDelivery]?) throws -> JSONObject {
        return try report(db,now:now,backlog:HookBacklog(db,queue:queue),faults:try? HookDelivery.readFaults(db,since:since/86400*86400),hasLog:HookDelivery.hasLog(db),known:[:])
    }

    func report(_ db: AgentStore,now: Int,backlog: HookBacklog,faults: [HookDelivery.Fault]?,
                hasLog: Bool,known: [String:HookCoverage],summaries: [String:[[String]]] = [:]) throws -> JSONObject {
        let decreased = (faults ?? []).contains { $0.at/86400 == since/86400 && $0.count < (counts[$0.bucket] ?? 0) }
        let valid = backlog.valid && faults != nil && hasLog && !decreased &&
            since <= now && now-since <= 30*86400
        let faults = (faults ?? []).filter { $0.at >= since }
        let unknown = faults.filter { $0.client == "unknown" }.reduce(0) { $0 + max(0,$1.count - (counts[$1.bucket] ?? 0)) }
        var clients = [JSONObject]()
        for client in ["codex","claude"] {
            let rows = try summaries[client] ?? db.rows("""
                SELECT state,phase,code,count(*),clientVersion FROM hook_events
                WHERE client=? AND occurredAt BETWEEN ? AND ? GROUP BY state,phase,code,clientVersion
                """,[client,String(since),String(now)])
            var errors = 0, ack = 0, total = 0, pending = 0, partial = 0, baselineMissing = 0
            var phases = Set<String>()
            var current = 0, legacy = 0, withLinks = 0, reasons = [String:Int]()
            for f in faults where f.client == client {
                errors += max(0,f.count - (counts[f.bucket] ?? 0))
            }
            for row in rows {
                let n = Int(row[3]) ?? 0
                total += n
                if row[1].hasPrefix("step_") {
                    let modern = row[4] == "3.0.r56" || row[4].hasPrefix("3.0.r56.") || row[4] == "3.0.r54" || row[4].hasPrefix("3.0.r54.") || row[4] == "3.0.r53" || row[4].hasPrefix("3.0.r53.") || row[4] == "3.0.r52" || row[4].hasPrefix("3.0.r52.") || row[4] == "3.0.r51" || row[4].hasPrefix("3.0.r51.")
                    if row[4].contains(".links") { withLinks += n }
                    if row[4] == "3.0.r56" || row[4].hasPrefix("3.0.r56.") { current += n } else { legacy += n }
                    if row[0] == "acknowledged", row[2] == "baseline_missing" {
                        let reason = (modern || row[4].hasPrefix("3.0.r48.")) ? String(row[4].split(separator:".").last ?? "unknown") : "legacy"
                        reasons[["input","index","identity","transport"].contains(reason) ? reason:"unknown",default:0] += n
                    }
                }
                switch row[0] {
                case "acknowledged":
                    ack += n
                    phases.insert(row[1])
                    if !row[2].isEmpty { partial += n }
                    if row[0] == "acknowledged", row[2] == "baseline_missing" { baselineMissing += n }
                case "failed": errors += n
                case "ambiguous": partial += n
                default: pending += n
                }
            }
            for item in backlog.missing where item.client == client && item.occurredAt >= since && item.occurredAt <= now {
                pending += 1; total += 1
            }
            let pairs = try known[client] ?? HookCoverage.read(db,client:client,since:since,through:now)
            let missing = try HookCoverage.withoutSteps(db,client:client,since:since,through:now)
            let receiver = legacy > 0 ? (current > 0 ? "mixed":"legacy") : current > 0 ? "current":"unobserved"
            let state = errors > 0 ? "failing" : (!valid || unknown > 0) ? "unknown" : pending > 0 ? "pending" :
                total == 0 ? "silent" : pairs.consistent && phases.count == 4 && partial == 0 && legacy == 0 && missing == 0 ? "ok" : "partial"
            clients.append(["client":client,"state":state,"received":total,"acknowledged":ack,
                            "receiver":receiver,"signalsExcludingLinks":withLinks,"legacySignals":legacy,"currentSignals":current,"baselineReasons":reasons,
                            "errors":errors,"pending":pending,"partial":partial,"baselineMissing":baselineMissing,
                            "allPhases":phases.isSuperset(of:["begin","step_begin","step_end","end"]),
                            "withoutSteps":missing])
        }
        return ["build":build,"since":since,"clients":clients,"unknownErrors":unknown]
    }
}
extension HookDelivery.Fault {
    var bucket: String { "\(at/86400)-\(client)-\(code)" }
}
