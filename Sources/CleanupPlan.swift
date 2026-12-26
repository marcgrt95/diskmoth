import Foundation

/// A proposal from recorded evidence, never authority to remove a directory.
struct CleanupPlan: Codable {
    struct Option: Codable {
        let path: String
        let label: String
        let measureID: String
        let bundleID: String
        let bytes: Int64
        let privateBytes: Int64?
        let lastDeleted: Int?
        let recentDeletes: Int
        let lowReturn: Bool
        var retainedEstimate: Int64?
        var rebuildSeconds: Int64?
        var priority = 0
        var feedback: DecisionHistory.Feedback?
        var suggested = false
        var postponed: Bool { priority == 0 && feedback?.postponed == true }
        var automaticSuggestion: Bool { recentDeletes == 0 && !lowReturn && !postponed && (privateBytes ?? 0) > 0 }
    }

    struct BundleSummary: Codable {
        let id: String
        let title: String
        let count: Int
        let suggestedCount: Int
        let allocatedBytes: Int64
        let privateBytes: Int64
        let suggestedBytes: Int64
        let unknownCount: Int
        let recurringCount: Int
        let lowReturnCount: Int
    }

    // The project label is for presentation only. Every check uses the exact member path.
    static func bundle(for path: String, measure: Measure) -> (String, String) {
        let grouped = measure.kind.hasPrefix("godot-") || ["review-run","legacy-test","build"].contains(measure.kind)
        let project = grouped ? ProjectRoot(path)?.name : nil
        let name = ["cache": dm("Paket-Caches"), "derived": dm("Xcode-Zwischendateien"), "tmp": dm("Temporäre Tests"),
                    "build": dm("Projektpakete")][measure.kind] ?? measure.title
        return (measure.kind + ":" + (project ?? ""), project.map { $0 + " · " + name } ?? name)
    }

    let bundles: [BundleSummary]
    let scanAt: Int
    let evidenceAt: Int
    let options: [Option]
    let privateBytes: Int64
    let allocatedBytes: Int64
    let suggestedBytes: Int64
    let remaining: Int64?
    var requiresCheck = true

    init(advice: Advice, actions: [ActionRecord], settings: Settings, free: Int64?, now: Int,
         ranks: [String:RetentionAnalysis.Rank] = [:], withheld: Set<String> = []) {
        self.init(advice: advice, actions: actions, missing: settings.missing(free: free), now: now,
                  ranks: ranks, maximize: settings.reserve == nil && (free ?? -1) >= 0, withheld:withheld)
    }

    init(advice: Advice, actions: [ActionRecord], missing: Int64?, now: Int,
         ranks: [String:RetentionAnalysis.Rank] = [:], maximize: Bool = false, withheld: Set<String> = [],
         available: (String) -> Bool = { _ in true }) {
        scanAt = advice.scanAt
        evidenceAt = advice.at
        var deletions: [String: [Int]] = [:]
        for record in actions where record.kind == "delete" && record.at <= now {
            for path in Set(record.paths) { deletions[path, default: []].append(record.at) }
        }
        var rows: [Option] = []
        var names: [String: String] = [:]
        for measure in advice.measures where measure.action == "delete" && !measure.outsideGoal {
            for item in measure.members where item.verdict == "neu erzeugbar" && item.bytes > 0 {
                let dates = deletions[item.path] ?? []
                let last = dates.max()
                // If deletion followed the inventory, even a recreated folder has no current size.
                guard last.map({ $0 < advice.scanAt }) ?? true, available(item.path) else { continue }
                let count = dates.filter { now - $0 <= 7 * 86400 }.count
                let own = item.privateBytes.map { min(item.bytes, max(0, $0)) }
                // Manual only when rebuilding would replace a large volume of shared data
                // for less than 10% private space and less than 100 MB of measured gain.
                let lowReturn = own.map { item.bytes >= 64 * mib && $0 < 100_000_000 && $0 < item.bytes / 10 } ?? false
                let (id, name) = Self.bundle(for: item.path, measure: measure)
                names[id] = name
                rows.append(Option(path: item.path, label: item.label ?? measure.title, measureID: measure.id, bundleID: id,
                                   bytes: item.bytes, privateBytes: own, lastDeleted: last, recentDeletes: count, lowReturn: lowReturn,
                                   retainedEstimate: own.flatMap { ranks[item.path]?.estimate($0) },
                                   rebuildSeconds: ranks[item.path]?.seconds,
                                   priority: item.policy?.priority ?? 0,feedback:ranks[item.path]?.feedback))
            }
        }
        // Prefer the narrowest known scope. Never silently widen a selection.
        var scopes = CoverageAudit.Paths()
        for row in rows { scopes.insert(row.path) }
        var roots = Set<String>()
        rows = rows.sorted { $0.path < $1.path }.filter { row in
            let key = CoverageAudit.canonical(row.path)
            return !scopes.parents.contains(key) && roots.insert(key).inserted
        }
        rows.sort {
            if ($0.recentDeletes > 0) != ($1.recentDeletes > 0) { return $0.recentDeletes == 0 }
            if $0.lowReturn != $1.lowReturn { return !$0.lowReturn }
            if ($0.privateBytes ?? 0) > 0 && ($1.privateBytes ?? 0) > 0 && $0.priority != $1.priority { return $0.priority > $1.priority }
            if (($0.privateBytes ?? 0) > 0) != (($1.privateBytes ?? 0) > 0) { return ($0.privateBytes ?? 0) > 0 }
            if $0.postponed != $1.postponed { return !$0.postponed }
            let a = $0.retainedEstimate ?? $0.privateBytes ?? -1
            let b = $1.retainedEstimate ?? $1.privateBytes ?? -1
            if a != b { return a > b }
            let left = $0.rebuildSeconds ?? .max, right = $1.rebuildSeconds ?? .max
            if left != right { return left < right }
            if ($0.feedback?.recurringChoice == true) != ($1.feedback?.recurringChoice == true) {
                return $0.feedback?.recurringChoice == true
            }
            if ($0.privateBytes ?? -1) != ($1.privateBytes ?? -1) { return ($0.privateBytes ?? -1) > ($1.privateBytes ?? -1) }
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.path < $1.path
        }
        func eligible(_ row: Option) -> Bool { row.automaticSuggestion && !withheld.contains(row.path) }
        var gain: Int64 = 0
        if maximize {
            for index in rows.indices where eligible(rows[index]) {
                rows[index].suggested = true
                gain += min(rows[index].privateBytes ?? 0, Int64.max - gain)
            }
        } else if let missing {
            // Skip the search until a single remaining peer could actually finish the plan.
            var largest = [Int:Int64]()
            for row in rows where eligible(row) {
                largest[row.priority] = max(largest[row.priority] ?? 0,row.privateBytes ?? 0)
            }
            for index in rows.indices where gain < missing {
                guard eligible(rows[index]), let own = rows[index].privateBytes else { continue }
                let need = missing - gain
                // Rank multi-step choices, but finish with one smallest sufficient peer.
                if (largest[rows[index].priority] ?? 0) >= need, let end = rows.indices.dropFirst(index).prefix(while: {
                    rows[$0].priority == rows[index].priority && eligible(rows[$0])
                }).filter({ (rows[$0].privateBytes ?? 0) >= need }).min(by: {
                    (rows[$0].privateBytes ?? 0) < (rows[$1].privateBytes ?? 0)
                }) {
                    rows[end].suggested = true
                    gain += rows[end].privateBytes ?? 0
                    break
                }
                rows[index].suggested = true
                gain += min(own,Int64.max-gain)
            }
        }
        let grouped = Dictionary(grouping: rows, by: \.bundleID)
        bundles = grouped.map { id, items in
            let suggested = items.filter(\.suggested)
            return BundleSummary(id: id, title: names[id] ?? id, count: items.count, suggestedCount: suggested.count,
                                 allocatedBytes: items.reduce(0) { $0 + $1.bytes },
                                 privateBytes: items.reduce(0) { $0 + ($1.privateBytes ?? 0) },
                                 suggestedBytes: suggested.reduce(0) { $0 + ($1.privateBytes ?? 0) },
                                 unknownCount: items.filter { $0.privateBytes == nil }.count,
                                 recurringCount: items.filter { $0.recentDeletes > 0 }.count,
                                 lowReturnCount: items.filter(\.lowReturn).count)
        }.sorted { a, b in
            if a.suggestedBytes != b.suggestedBytes { return a.suggestedBytes > b.suggestedBytes }
            if a.privateBytes != b.privateBytes { return a.privateBytes > b.privateBytes }
            return a.id < b.id
        }
        options = rows
        privateBytes = rows.reduce(0) { $0 + ($1.privateBytes ?? 0) }
        allocatedBytes = rows.reduce(0) { $0 + $1.bytes }
        suggestedBytes = gain
        remaining = missing.map { max(0, $0 - gain) }
    }
}
