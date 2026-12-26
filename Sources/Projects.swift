import Foundation

/// A separate breakdown of allocated blocks. Never added to the APFS balance.
struct ProjectDelta: Codable {
    struct Location: Codable {
        let path: String
        let amount: Int64
        let approximate: Bool
    }
    let project: String
    let amount: Int64
    let approximate: Bool
    let locations: [Location]

    private static func project(_ path: String) -> String? {
        guard let root = ProjectRoot(path), root.path == path else { return nil }
        return root.name
    }

    static func compare(_ before: Scan, _ after: Scan) -> [ProjectDelta] {
        guard !before.incomplete, !after.incomplete, before.root == after.root,
              before.deniedCount == before.denied.count, after.deniedCount == after.denied.count else { return [] }
        var names: [String: String] = [:]
        func roots(_ scan: Scan) -> [String: Int64] {
            var sizes: [String: Int64] = [:]
            for entry in scan.entries where entry.kind == "dir" {
                guard let name = project(entry.path) else { continue }
                sizes[entry.path] = entry.bytes
                names[entry.path] = name
            }
            return sizes
        }
        let old = roots(before)
        let new = roots(after)
        let denied = Set((before.denied + after.denied).map(\.path))
        var groups: [String: [Location]] = [:]
        for (root, name) in names {
            let change = (new[root] ?? 0) - (old[root] ?? 0)
            guard change != 0, !denied.contains(where: { isUnder($0, root) || isUnder(root, $0) }) else { continue }
            groups[name, default: []].append(Location(path: root, amount: change, approximate: old[root] == nil || new[root] == nil))
        }
        return groups.compactMap { name, rows -> ProjectDelta? in
            let net = rows.reduce(Int64(0)) { $0 + $1.amount }
            guard abs(net) >= 16 * mib else { return nil }
            return ProjectDelta(project: name, amount: net, approximate: rows.contains(where: \.approximate),
                                locations: rows.sorted { abs($0.amount) > abs($1.amount) })
        }.sorted { abs($0.amount) > abs($1.amount) }
    }
}
