import Foundation

/// A heartbeat protects a root. Only a hook step proves tool activity.
/// No matching on path, PID, agent name or time, including on upgrade.
struct TaskActivity: Codable {
    let activity, capture: String
    let steps, completed, open, missingStarts: Int
    let lastToolAt: Int?
    init(state: String, quiet: Int?, now: Int, counts: [String]?) {
        let row = counts ?? ["0","0","0","","0"]
        steps = Int(row[0]) ?? 0
        completed = Int(row[1]) ?? 0
        missingStarts = Int(row[2]) ?? 0
        open = steps-completed
        lastToolAt = Int(row[3])
        let began = row[4] == "1"
        capture = steps == 0 ? (began ? "started":"heartbeat_only") :
            (!began ? "joined_mid_task" : missingStarts > 0 ? "partial":"steps")
        if state != "active" { activity = quiet == nil ? "uncertain":"orphan_candidate" }
        else if open > 0 { activity = "open" }
        else if let lastToolAt {
            activity = lastToolAt > now ? "uncertain" : now-lastToolAt <= 300 ? "recent":"idle"
        } else { activity = "heartbeat_only" }
    }
}

extension AgentStore {
    /// Separate the visible timeline from artifact registrations, which also live in run_steps.
    func toolCounts() throws -> [String:[String]] {
        let list = try rows("""
          SELECT s.id,count(t.stepID),count(t.endedAt),count(t.stepID)-count(t.startedAt),
                 max(max(coalesce(t.startedAt,t.endedAt),coalesce(t.endedAt,t.startedAt))),
                 EXISTS (SELECT 1 FROM hook_events WHERE sessionID=s.id AND phase='begin' AND state='acknowledged' AND sessionID IS NOT NULL)
          FROM sessions s JOIN runs r ON r.sessionID=s.id
          LEFT JOIN run_steps t ON t.runID=r.id AND t.basis='hook'
          WHERE s.endedAt IS NULL GROUP BY s.id
          """)
        return Dictionary(uniqueKeysWithValues:list.map { ($0[0],Array($0.dropFirst())) })
    }
}
