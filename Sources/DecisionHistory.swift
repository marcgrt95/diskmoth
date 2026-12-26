import Foundation

/// Only recorded removals and cancelled single-folder dialogs have an unambiguous
/// path. A batch cancellation says nothing about an individual member.
struct DecisionHistory {
    struct Key: Hashable {
        let projectID, worktreeID, kind, path: String
    }
    struct Events {
        var removed = [Int]()
        var cancelled = [Int]()
        var score: Feedback {
            let since = removed.max() ?? 0
            let days = Set(cancelled.filter { $0 > since }.map { $0/86400 })
            return Feedback(removed:removed.count,cancelled:cancelled.count,
                recurringChoice:Set(removed.map { $0/86400 }).count >= 2 && days.isEmpty,
                postponed:days.count >= 2)
        }
    }
    struct Feedback: Codable {
        let removed, cancelled: Int
        let recurringChoice, postponed: Bool
    }

    var events = [Key:Events]()
    var names = [String:String]()
    var partial = false
    init(_ db: AgentStore, now: Int) throws {
        let interval = [String(now-30*86400),String(now)]
        let actions = try db.rows("""
            SELECT projectID,worktreeID,kind,path,removedAt,project FROM outcomes
            WHERE removedAt BETWEEN ? AND ? ORDER BY removedAt DESC,actionID,candidateID LIMIT 4097
            """,interval)
        partial = actions.count > 4096
        for row in actions.prefix(4096) {
            guard validAgentPath(row[3]), !privateAgentPath(row[3]), let at = Int(row[4]),
                  !row[0].hasPrefix("unknown_"), !row[1].isEmpty else { continue }
            let key = Key(projectID:row[0],worktreeID:row[1],kind:row[2],path:row[3])
            events[key,default:Events()].removed.append(at)
            names[key.projectID] = row[5]
        }
        let plans = try db.rows("""
            SELECT result FROM plans p WHERE state='cancelled' AND createdAt BETWEEN ? AND ?
            AND (SELECT count(*) FROM plan_items WHERE planID=p.id)=1
            AND NOT EXISTS (SELECT 1 FROM action_events e WHERE e.planID=p.id AND e.state='cancelled')
            ORDER BY createdAt DESC,id LIMIT 513
            """,interval)
        partial = partial || plans.count > 512
        for row in plans.prefix(512) {
            guard let plan = try? decoded(PreparedPlan.self,row[0]), plan.archiveID == db.archiveID,
                  plan.state == "cancelled", plan.items.count == 1, plan.removed.isEmpty, plan.unknown.isEmpty,
                  let item = plan.items.first, let scope = item.scope, validAgentPath(item.path),
                  !privateAgentPath(item.path) else { continue }
            let key = Key(projectID:scope.projectID,worktreeID:scope.worktreeID,kind:item.kind,path:item.path)
            events[key,default:Events()].cancelled.append(plan.createdAt)
            names[key.projectID] = scope.project
        }
    }

    struct Result: Codable {
        let project, projectID, kind: String
        var removals = 0, cancellations = 0, postponed = 0
        var absent = 0, returned = 0, unknown = 0, measured = 0
        var retainedBytes: Int64?
        var rebuildSeconds: Int64?
    }

    /// Outcomes cover 90 days. Bytes here are a sum of past observations, not
    /// free capacity or a forecast. A given path can have multiple generations.
    func history(_ db: AgentStore, now: Int) throws -> [Result] {
        let samples = try RetentionAnalysis.read(db,now:now,horizon:604800)
        var projects = names
        for row in try db.rows("SELECT DISTINCT projectID,project FROM outcomes WHERE removedAt BETWEEN ? AND ?",
                               [String(now-90*86400),String(now)]) where !row[1].isEmpty {
            projects[row[0]] = row[1]
        }
        var groups = [[String]:Result]()
        func group(_ id: String, _ kind: String) -> Result {
            groups[[id,kind]] ?? Result(project:projects[id] ?? "local",projectID:id,kind:kind)
        }
        for (key,values) in events {
            var item = group(key.projectID,key.kind)
            item.removals += values.removed.count
            item.cancellations += values.cancelled.count
            if values.score.postponed { item.postponed += 1 }
            groups[[key.projectID,key.kind]] = item
        }
        let valid = samples.filter { !$0.projectID.hasPrefix("unknown_") && validAgentPath($0.path) && !privateAgentPath($0.path) }
        for (key,rows) in Dictionary(grouping:valid,by:{ [$0.projectID,$0.kind] }) {
            var item = group(key[0],key[1])
            item.absent = rows.filter { $0.state == "absent" }.count
            item.returned = rows.filter { $0.state == "returned" }.count
            item.unknown = rows.count - item.returned - item.absent
            let sizes = rows.compactMap(\.retained)
            item.measured = sizes.count
            item.retainedBytes = sizes.isEmpty ? nil : checkedSum(sizes)
            item.rebuildSeconds = RetentionAnalysis.Stats(samples:rows).cost
            groups[key] = item
        }
        return groups.values.sorted {
            if $0.retainedBytes != $1.retainedBytes { return ($0.retainedBytes ?? -1) > ($1.retainedBytes ?? -1) }
            return ($0.project,$0.kind,$0.projectID) < ($1.project,$1.kind,$1.projectID)
        }
    }
}
