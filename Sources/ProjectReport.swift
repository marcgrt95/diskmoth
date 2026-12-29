import Foundation

/// Identify a checkout by its first enclosing workspace, never by a nested fixture of another workspace.
struct ProjectRoot: Codable {
    let path: String
    let name: String
    let worktree: String?

    // Only the configured home is a workspace. Cloned fixtures in tmp, backups and nested
    // repositories must not become separate projects. A test scan has its own synthetic home.
    static let home = scanRoot == dataRoot ? NSHomeDirectory() : readablePath(scanRoot)
    static let builtInParents = [home + "/Documents/Code-Projekte", home + "/Code-Projekte"]
    private static let main = builtInParents.map { $0 + "/" }
    private static let codex = home + "/.codex/worktrees/"
    private static let trees = home + "/Worktrees/"

    static let reservedParents = builtInParents + [codex, trees, home + "/Documents/ChatGPT/"].map { String($0.dropLast()) }

    // Resolve only branch groups, never recurse into an enclosing checkout.
    static func nestedTree(_ input: String) -> String? {
        guard input.hasPrefix(trees) else { return nil }
        let parts = input.dropFirst(trees.count).split(separator:"/", maxSplits:8)
        guard parts.count >= 3 else { return nil }
        var path = String(trees.dropLast())
        for (i,part) in parts.prefix(8).enumerated() {
            guard !part.hasPrefix("."), !part.lowercased().hasSuffix(".app"),
                  !["library","movies","music","pictures","applications","backups","backups.backupdb","node_modules"].contains(part.lowercased()) else { return nil }
            path += "/" + part
            var info = stat()
            guard lstat(path,&info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            if lstat(path+"/.git",&info) == 0 {
                guard i >= 2, [S_IFDIR,S_IFREG].contains(info.st_mode & S_IFMT),
                      !privateAgentPath(path), DirectoryStamp.read(path) != nil else { return nil }
                return path
            }
            if errno != ENOENT { return nil }
        }
        return nil
    }

    init?(_ input: String) {
        let prefix: String
        if let match = Self.main.first(where: { input.hasPrefix($0) }) { prefix = match }
        else if input.hasPrefix(Self.codex) { prefix = Self.codex }
        else if input.hasPrefix(Self.trees) { prefix = Self.trees }
        else if input.hasPrefix(Self.home + "/"),
                let custom = ProjectFolders.shared.active.first(where: { input.hasPrefix($0.prefix) || ($0.single && input == $0.path) }) {
            if custom.single {
                path = custom.path
                name = (path as NSString).lastPathComponent
                worktree = nil
                return
            }
            prefix = custom.prefix
        }
        else { return nil }

        let primary = prefix != Self.trees && prefix != Self.codex
        let parts = input.dropFirst(prefix.count).split(separator: "/", maxSplits: primary ? 1 : 2)
        guard parts.count >= (primary ? 1 : 2) else { return nil }
        let first = String(parts[0])
        if primary && !Self.main.contains(prefix) {
            guard !first.hasPrefix("."), !first.lowercased().hasSuffix(".app"),
                  !privateAgentPath(prefix + first) else { return nil }
        }
        name = String(parts[prefix == Self.codex ? 1 : 0])
        if prefix == Self.trees, let nested = Self.nestedTree(input) {
            path = nested
            worktree = String(nested.dropFirst((prefix+first+"/").count))
            return
        }
        worktree = primary ? nil : String(parts[prefix == Self.codex ? 0 : 1])
        path = primary ? prefix + name : prefix + String(parts[0]) + "/" + String(parts[1])
    }

    /// Existing roots only. Links and protected children of selected parents are skipped.
    static func all() -> [String] {
        func folders(_ parent: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath:parent)) ?? []).sorted().compactMap { name in
                let path = parent+name
                return DirectoryStamp.read(path) == nil ? nil:path
            }
        }
        let custom = ProjectFolders.shared.active.flatMap { choice in
            choice.single ? [choice.path] : folders(choice.prefix)
        }.filter { ProjectRoot($0)?.path == $0 }
        // TwinIndex walks the group once, including loose files. Per-file
        // attribution resolves the checkout without a second directory walk.
        return main.flatMap(folders) + custom + [codex,trees].flatMap { folders($0).flatMap { folders($0+"/") } }
    }
}

/// Compact in-memory view of one saved inventory. Do not retain millions of unrelated entries.
struct ProjectSample: Codable {
    struct Size: Codable {
        let root: ProjectRoot
        let bytes: Int64
        var parts: [String: Int64] = [:]
    }
    let at: Int
    let volume: String?
    let complete: Bool
    var sizes: [String: Size] = [:]
    private var denied = Set<String>()
    private var affected = Set<String>()

    init(_ scan: Scan) {
        at = scan.at
        volume = scan.root
        complete = !scan.incomplete && scan.deniedCount == scan.denied.count
        for item in scan.denied {
            if let root = ProjectRoot(item.path) {
                affected.insert(root.path)
            } else {
                denied.insert(item.path)
            }
        }
        // Classify only the outermost recognised folder. A .git/builds or node_modules/.next
        // belongs entirely to its parent. Folder names never grant deletion eligibility.
        var parts: [String: [String: Int64]] = [:]
        for entry in scan.entries where entry.kind == "dir" {
            guard let root = ProjectRoot(entry.path) else { continue }
            if root.path == entry.path {
                sizes[root.path] = Size(root: root, bytes: entry.bytes)
                continue
            }
            let relative = entry.path.dropFirst(root.path.count + 1).split(separator: "/")
            folders: for (index, word) in relative.enumerated() {
                let key: String
                switch word {
                case ".git": key = "Git"
                case ".godot" where index + 1 < relative.count && relative[index+1] == "imported":
                    if index + 2 == relative.count { parts[root.path, default: [:]][dm("Godot-Importe"), default: 0] += entry.bytes }
                    break folders
                case "node_modules", ".venv", "Pods", ".gradle": key = dm("Pakete und Umgebungen")
                case "builds", ".build", "build", ".next", "dist", ".turbo", "DerivedData": key = "Builds"
                case "review", "test-results", "playwright-report", "blob-report", "artifacts", ".artifacts", "coverage": key = dm("Prüfausgaben")
                default: continue
                }
                if index + 1 == relative.count { parts[root.path, default: [:]][key, default: 0] += entry.bytes }
                break
            }
        }
        for path in Array(sizes.keys) {
            var classified = parts[path] ?? [:]
            let rest = sizes[path]!.bytes - classified.values.reduce(0, +)
            if rest > 0 { classified[dm("Weitere Dateien")] = rest }
            sizes[path]?.parts = classified
        }
    }

    func readable(_ path: String) -> Bool {
        guard complete, !denied.contains("/"), !affected.contains(path) else { return false }
        var parent = path
        while parent.count > 1 {
            parent = (parent as NSString).deletingLastPathComponent
            if denied.contains(parent) { return false }
        }
        return true
    }
}

/// A table of project footprints. The base is the first comparable scan inside the requested
/// interval. A missing root can be below the 16 MiB retention threshold, never proof of deletion.
struct ProjectReport: Codable {
    struct Location: Codable {
        let path: String
        let worktree: String?
        let bytes: Int64?
        let delta: Int64?
        let approximate: Bool
        let incomplete: Bool
        let parts: [String: Int64]
    }
    struct Part: Codable {
        let name: String
        let bytes: Int64
        let delta: Int64?
    }
    struct Point: Codable {
        let at: Int
        let bytes: Int64?
    }
    struct Jump: Codable {
        let from: Int
        let to: Int
        let gain: Int64
    }
    struct Row: Codable {
        let project: String
        let bytes: Int64
        let delta: Int64?
        let approximate: Bool
        let excluded: Int
        let parts: [Part]
        let locations: [Location]
        let points: [Point]
        let peak: Point?
        let jump: Jump?
        // The lower bound accounts for roots that were small enough to go unrecorded.
        let growthFloor: Int64?
    }

    let hours: Int
    let from: Int?
    let to: Int
    let complete: Bool
    let scans: Int
    var rows: [Row]
    var evidenceAt: Int?
    var options: [CleanupPlan.Option]?
    var protected: [Member]?

    init?(samples: [ProjectSample], hours: Int) {
        guard let last = samples.last else { return nil }
        let start = last.at - hours * 3600
        let window = samples.filter { $0.at >= start && $0.volume == last.volume }
        let base = last.complete ? window.first { $0.complete && $0.at < last.at } : nil
        self.hours = hours
        from = base?.at
        to = last.at
        complete = last.complete
        scans = window.count
        var roots = last.sizes
        if let base {
            for sample in window where sample.at >= base.at && sample.complete {
                roots.merge(sample.sizes) { current, _ in current }
            }
        }
        let groups = Dictionary(grouping: roots.values, by: { $0.root.name })
        var result: [Row] = []
        for (project, records) in groups {
            var locations: [Location] = []
            var counts: [String: Int64] = [:]
            var changes: [String: Int64] = [:]
            var uncertain: Int64 = 0
            for record in records {
                let path = record.root.path
                let before = base?.sizes[path], current = last.sizes[path]
                let incomplete = !last.readable(path) || base?.readable(path) == false
                let compare = base != nil && !incomplete
                let change = compare ? (current?.bytes ?? 0) - (before?.bytes ?? 0) : nil
                let approximate = compare && ((current == nil) != (before == nil))
                if compare && before == nil && current != nil { uncertain += 16 * mib }
                let parts = current?.parts ?? [:]
                for (key, bytes) in parts {
                    counts[key, default: 0] += bytes
                    if compare { changes[key, default: 0] += bytes }
                }
                if compare, let before {
                    for (key, bytes) in before.parts { changes[key, default: 0] -= bytes }
                }
                locations.append(Location(path: path, worktree: record.root.worktree, bytes: current?.bytes,
                                          delta: change, approximate: approximate, incomplete: incomplete, parts: parts))
            }
            locations.sort {
                if $0.delta != $1.delta { return ($0.delta ?? Int64.min) > ($1.delta ?? Int64.min) }
                if $0.bytes != $1.bytes { return ($0.bytes ?? -1) > ($1.bytes ?? -1) }
                return $0.path < $1.path
            }
            let comparable = locations.filter { $0.delta != nil }
            let net = comparable.isEmpty ? nil : comparable.compactMap(\.delta).reduce(Int64(0), +)
            let parts = Set(counts.keys).union(changes.keys).map {
                Part(name: $0, bytes: counts[$0] ?? 0, delta: changes[$0])
            }.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
            var points: [Point] = []
            // Use one stable set for the line. Include worktrees present only in the middle.
            // Omit readings with access gaps instead of drawing a dip at zero.
            if let base, !comparable.isEmpty {
                let paths = comparable.map(\.path)
                for sample in window where sample.at >= base.at {
                    let bytes = paths.allSatisfy(sample.readable)
                        ? paths.reduce(Int64(0)) { $0 + (sample.sizes[$1]?.bytes ?? 0) } : nil
                    points.append(Point(at: sample.at, bytes: bytes))
                }
            }
            let peak = points.filter { $0.bytes != nil }.max { ($0.bytes ?? 0) < ($1.bytes ?? 0) }
            var jump: Jump?
            for (a, b) in zip(points, points.dropFirst()) {
                guard let start = a.bytes, let end = b.bytes, end - start >= 256 * mib,
                      end - start > (jump?.gain ?? 0) else { continue }
                jump = Jump(from: a.at, to: b.at, gain: end - start)
            }
            result.append(Row(project: project, bytes: locations.compactMap(\.bytes).reduce(0, +), delta: net,
                              approximate: locations.contains(where: \.approximate), excluded: locations.filter(\.incomplete).count,
                              parts: parts, locations: locations, points: points, peak: peak, jump: jump,
                              growthFloor: net.map { $0 - uncertain }))
        }
        rows = result.sorted {
            if $0.delta != $1.delta { return ($0.delta ?? Int64.min) > ($1.delta ?? Int64.min) }
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.project < $1.project
        }
    }

    static func read(_ archive: Archive, hours: Int, endpointsOnly: Bool = false) -> ProjectReport? {
        let dates = archive.scans()
        guard let end = dates.last, let scan = archive.scan(end) else { return nil }
        var samples: [ProjectSample] = []
        for date in dates.dropLast() where date >= end - hours * 3600 {
            guard let prior = archive.scan(date), prior.root == scan.root else { continue }
            let sample = ProjectSample(prior)
            if endpointsOnly && !sample.complete { continue }
            samples.append(sample)
            if endpointsOnly { break }
        }
        samples.append(ProjectSample(scan))
        return ProjectReport(samples: samples, hours: hours)
    }
}

struct ProjectWatch: Codable {
    struct Item: Codable {
        let project: String
        let delta: Int64
        let approximate: Bool
        let excluded: Int
        let alert: Bool
    }
    let from: Int?
    let to: Int
    let limit: Int64
    let leaders: [Item]

    init(_ day: ProjectReport, limit: Int64) {
        from = day.from
        to = day.to
        self.limit = limit
        leaders = day.rows.compactMap { row -> Item? in
            guard let delta = row.delta, delta >= 16 * mib else { return nil }
            return Item(project: row.project, delta: delta, approximate: row.approximate, excluded: row.excluded,
                        alert: limit > 0 && (row.growthFloor ?? 0) >= limit)
        }
    }
}

func printProjects(_ report: ProjectReport, project: String?, cleanup: CleanupPlan?) {
    print(dm("DiskMoth · Projektordner am \(clock(report.to, day: true)) · \(report.scans) Vollscans"))
    if let from = report.from {
        print(dm("Belegte Blöcke von \(clock(from, day: true)) bis \(clock(report.to, day: true)). ≈ steht für fehlende Einzelwerte."))
    } else {
        print(dm("Für den Vergleich fehlen zwei vollständige Messungen im Zeitraum."))
    }
    if cleanup == nil { print(dm("Für diesen Scan fehlen aktuelle Belege für die Löschprüfung.")) }
    for row in report.rows where project == nil || row.project == project {
        print(dm("\n\(row.project) · \(format(row.bytes)) erfasst · \(row.approximate ? "≈ " : "")\(format(row.delta, signed: true)) · \(row.excluded) Ordner ohne vollständige Messung"))
        if let jump = row.jump {
            print(dm("  Größter Sprung · \(format(jump.gain, signed: true)) von \(clock(jump.from, day: true)) bis \(clock(jump.to, day: true))"))
        }
        for part in row.parts {
            print("  \(part.name) · \(format(part.bytes)) · \(format(part.delta, signed: true))")
        }
        let options = cleanup?.options.filter { ProjectRoot($0.path)?.name == row.project && $0.suggested } ?? []
        if !options.isEmpty {
            print(dm("  Vorschlag zur Prüfung · \(options.count) Ordner · \(format(options.compactMap(\.privateBytes).reduce(0,+))) privat"))
        }
        if project != nil {
            for place in row.locations {
                print("  \(place.path) · \(format(place.bytes)) · \(place.approximate ? "≈ " : "")\(format(place.delta, signed: true))\(place.incomplete ? dm(" · Messlücke") : "")")
            }
        }
    }
}
