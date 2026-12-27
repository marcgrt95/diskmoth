import Foundation

// One evaluation for app and CLI. Four kinds of numbers stay apart throughout:
//   free space      what the APFS container reports (statvfs), the only measure of real release
//   allocated       file blocks summed per path in one scan
//   net growth      difference of allocated blocks between two scans
//   process I/O     bytes a process wrote, including overwrites and other volumes

struct Link: Codable {
    var process: String
    var confidence: String
    var basis: String
    var written: UInt64
}

struct Change: Codable {
    var path: String
    /// Net growth of this path without its listed subfolders, so every byte counts once.
    var amount: Int64
    var bytes: Int64
    var before: Int64
    var kind: String
    var group: String
    /// True when one side was below the recording threshold or missing.
    var approx: Bool
    var gone: Bool
    /// "scan": two full scans. "probe": targeted re-measurement after file system events.
    var source: String
    var seenAt: Int?
    var logical: Int64?
    var links: [Link]?
    var insight: PathInsight?
}

struct CoverageChange: Codable {
    var path: String
    /// "lesbar": readable for the first time. "gesperrt": no longer readable. "blockiert": stalled the scan.
    var change: String
    var bytes: Int64?
    var reason: String?
}

struct Comparison {
    var changes: [Change] = []
    var coverage: [CoverageChange] = []
    var net: Int64 = 0
}

struct Incident: Codable {
    var id: String
    var from: Int
    var to: Int
    var before: Int64
    var low: Int64
    var drop: Int64
    /// Bytes per minute.
    var rate: Int64
    /// The drop happened while nothing was measured (sleep or app not running).
    var gap: Bool
    var ongoing: Bool
}

struct SeriesPoint: Codable {
    var at: Int
    var free: Int64
    var low: Int64
}

struct TimelineMark: Codable {
    var at: Int
    /// "scan", "partial" (incomplete scan), "access" (coverage changed), "probe", "action"
    var kind: String
    var note: String
}

struct History: Codable {
    var from: Int
    var to: Int
    var points: [SeriesPoint]
    var gaps: [[Int]]
    var gapDetails: [MeasurementGap]? = nil
    var marks: [TimelineMark]
    var incidents: [Incident]
}

struct VolumeDelta: Codable {
    var name: String
    var role: String
    var amount: Int64
}

struct ProcessShare: Codable {
    var process: String
    var app: String
    var written: UInt64
    var samples: Int
    var first: Int
    var last: Int
    var paths: [String]
    var cwd: [String]
    var confidence: String
    var basis: String
    var target: String?
}

struct Diagnosis: Codable {
    var from: Int
    var to: Int
    var freeBefore: Int64?
    var freeAfter: Int64?
    var lost: Int64?
    var scanFrom: Int?
    var scanTo: Int?
    var scanLost: Int64?
    var growth: Int64?
    var volumes: [VolumeDelta] = []
    var volumeGrowth: Int64?
    var open: Int64?
    var changes: [Change] = []
    var projects: [ProjectDelta] = []
    var shrunk: [Change] = []
    var processes: [ProcessShare] = []
    var written: UInt64 = 0
    var coverage: [CoverageChange] = []
    var notes: [String] = []
    /// "belastbar", "eingeschränkt" or "offen"
    var quality = "offen"
    var gapSeconds = 0
    var measurementGaps: [MeasurementGap]?
    var probes = 0
}

/// A short projection only for sustained, recent declines. One export or a sleep gap is not a trend.
struct SpaceTrend: Codable {
    let from: Int
    let to: Int
    let perMinute: Int64
    let projectedLoss15m: Int64?

    init?(_ pulses: [Pulse], now: Int) {
        guard let last = pulses.last, (0...90).contains(now - last.at) else { return nil }
        var recent = [last]
        for pulse in pulses.dropLast().reversed() {
            guard let next = recent.last, (1...45).contains(next.at - pulse.at),
                  last.at - pulse.at <= 325 else { break }
            recent.append(pulse)
            if last.at - pulse.at >= 300 { break }
        }
        guard let first = recent.last, last.at - first.at >= 60 else { return nil }
        from = first.at
        to = last.at
        perMinute = (last.free - first.free) * 60 / Int64(last.at - first.at)
        guard last.at - first.at >= 285, perMinute <= -200 * mib else {
            projectedLoss15m = nil
            return
        }
        // Median of five minute intervals limits the effect of one very large write.
        let span = last.at - first.at
        let readings = (0...5).compactMap { i in recent.first { $0.at <= last.at - i * span / 5 } }
        let rates = zip(readings, readings.dropFirst()).compactMap { end, start -> Int64? in
            guard end.at > start.at else { return nil }
            return (start.free - end.free) * 60 / Int64(end.at - start.at)
        }
        if rates.count == 5, rates.filter({ $0 >= 100 * mib }).count >= 4,
           let current = rates.first, current >= 100 * mib {
            projectedLoss15m = rates.sorted()[2] * 15
        } else {
            projectedLoss15m = nil
        }
    }
}

struct Freshness: Codable {
    var pulseAt: Int?
    var pulseAge: Int?
    var measuring: Bool
    var scanAt: Int?
    var scanAge: Int?
    var scanSeconds: Int?
    var scanComplete: Bool
    var denied: Int
    var blocked: [String]
    var skipped: [Denial]
    var fullDiskAccess: Bool?
    var accessChanged: [CoverageChange]
    var scans: Int
    var historyFrom: Int?
    var archiveBytes: Int64
    var gapSeconds: Int
    var events: Bool?
}

func format(_ bytes: Int64?, signed: Bool = false) -> String {
    guard let bytes else { return "–" }
    let size = Double(abs(bytes))
    let (value, unit) = size >= 1e9 ? (size / 1e9, "GB") : size >= 1e6 ? (size / 1e6, "MB") : (size / 1e3, "kB")
    let number = String(format: value >= 100 ? "%.0f" : "%.1f", locale: DiskLanguage.locale, value)
    return (bytes < 0 ? "−" : signed && bytes > 0 ? "+" : "") + number + " " + unit
}

func clock(_ at: Int, day: Bool = false) -> String {
    let formatter = DateFormatter()
    formatter.locale = DiskLanguage.locale
    formatter.dateFormat = day ? (DiskLanguage.german ? "dd.MM. HH:mm" : "MM/dd HH:mm") : "HH:mm"
    return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(at)))
}

private func parent(of path: String, in known: (String) -> Bool) -> String? {
    var end = path.lastIndex(of: "/")
    while let index = end, index > path.startIndex {
        let candidate = String(path[..<index])
        if known(candidate) { return candidate }
        end = candidate.lastIndex(of: "/")
    }
    return nil
}

private func topmost(_ paths: Set<String>) -> [String] {
    paths.filter { path in parent(of: path, in: paths.contains) == nil }.sorted()
}

/// What became readable or unreadable between two scans. Such paths are no growth.
func coverageChanges(after: Scan, before: Scan, under root: String? = nil) -> [CoverageChange] {
    let inside: (String) -> Bool = { root == nil || isUnder($0, root!) }
    let was = Set(before.denied.map(\.path))
    let denials = Dictionary(after.denied.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
    let now = Set(denials.keys)
    let entries = Dictionary(after.entries.map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a })
    let old = Dictionary(before.entries.map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a })

    // A change of reason (for example from stalled to skipped) leaves the same path unread.
    let restored = topmost(was.subtracting(now)).filter { inside($0) && parent(of: $0, in: now.contains) == nil }
    let lost = topmost(now.subtracting(was)).filter { inside($0) && parent(of: $0, in: was.contains) == nil }
    var result = restored.map { CoverageChange(path: $0, change: "lesbar", bytes: entries[$0], reason: nil) }
    result += lost.compactMap { path in
        guard let denial = denials[path] else { return nil }
        let change = denial.isSkipped ? "ausgelassen" : denial.kind == nil ? "gesperrt" : "blockiert"
        return CoverageChange(path: path, change: change, bytes: old[path], reason: denial.reason)
    }
    return result.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
}

/// Net growth per path between two measurements. Each path carries only its own share:
/// listed subfolders and large files are subtracted, so sums never count a byte twice.
/// Paths whose readability changed are held at zero.
func compare(after: Scan, before: Scan, under root: String? = nil, source: String = "scan") -> Comparison {
    struct Node {
        var now: Int64?
        var old: Int64?
        var entry: Entry
        var children: Int64 = 0
    }
    var result = Comparison()
    result.coverage = coverageChanges(after: after, before: before, under: root)
    let moved = Set(result.coverage.map(\.path))
    let inside: (String) -> Bool = { root == nil || isUnder($0, root!) }

    var nodes: [String: Node] = [:]
    for entry in before.entries where entry.kind == "dir" && inside(entry.path) {
        nodes[entry.path] = Node(now: nil, old: entry.bytes, entry: entry)
    }
    for entry in after.entries where entry.kind == "dir" && inside(entry.path) {
        nodes[entry.path, default: Node(now: nil, old: nil, entry: entry)].now = entry.bytes
        nodes[entry.path]?.entry = entry
    }
    // Large files are nodes too. A file missing from the earlier list was smaller or absent,
    // which the comparison cannot tell apart, so it is marked approximate.
    let earlier = Dictionary(before.entries.filter { $0.kind == "file" }.map { ($0.path, $0.bytes) },
                             uniquingKeysWith: { a, _ in a })
    for entry in after.entries where entry.kind == "file" && inside(entry.path) {
        nodes[entry.path] = Node(now: entry.bytes, old: earlier[entry.path], entry: entry)
    }

    func excluded(_ path: String) -> Bool {
        !moved.isEmpty && (moved.contains(path) || parent(of: path, in: moved.contains) != nil)
    }
    func delta(_ node: Node) -> Int64 { (node.now ?? 0) - (node.old ?? 0) }
    // A new folder is reported once, as a whole: new paths below a new folder fold into it.
    // The same holds for folders that disappeared.
    let folded = nodes.filter { path, node in
        guard let above = parent(of: path, in: { nodes[$0] != nil }), let upper = nodes[above] else { return false }
        return (node.old == nil && upper.old == nil) || (node.now == nil && upper.now == nil)
    }.map(\.key)
    for path in folded { nodes[path] = nil }
    // Every node hands its whole change to the nearest listed folder above it. A path whose
    // readability changed does the same and is then left out, so its bytes appear nowhere.
    for (path, node) in nodes {
        if let above = parent(of: path, in: { nodes[$0] != nil }) {
            nodes[above]?.children += delta(node)
        }
    }
    for (path, node) in nodes where !excluded(path) {
        let amount = delta(node) - node.children
        if abs(amount) < 16 * mib { continue }
        result.changes.append(Change(path: path, amount: amount, bytes: node.now ?? 0, before: node.old ?? 0,
                                     kind: node.entry.kind, group: node.entry.group,
                                     approx: node.now == nil || node.old == nil, gone: node.now == nil,
                                     source: source, seenAt: nil, logical: node.entry.logical, links: nil))
    }
    result.changes.sort { abs($0.amount) > abs($1.amount) }

    if let root {
        result.net = nodes[root].map(delta) ?? 0
    } else {
        let corrected = result.coverage.reduce(Int64(0)) { sum, item in
            guard let node = nodes[item.path] else { return sum }
            return sum + (node.now ?? 0) - (node.old ?? 0)
        }
        result.net = after.visible - before.visible - corrected
    }
    return result
}

/// Finds drops of at least `minimum` in the free-space curve.
func findIncidents(_ pulses: [Pulse], minimum: Int64 = gb, now: Int = epoch()) -> [Incident] {
    guard pulses.count > 1 else { return [] }
    var found: [Incident] = []
    var anchor = 0
    var low = 0

    func close(ongoing: Bool = false) {
        let top = pulses[anchor].free
        let bottom = pulses[low].free
        let drop = top - bottom
        guard drop >= minimum, low > anchor else { return }
        let margin = max(drop / 20, 32 * mib)
        var start = anchor
        for index in anchor...low where pulses[index].free >= top - margin { start = index }
        var end = low
        for index in stride(from: low, through: start, by: -1) where pulses[index].free <= bottom + margin { end = index }
        let minutes = max(1, (pulses[end].at - pulses[start].at + 30) / 60)
        found.append(Incident(id: "\(pulses[start].at)-\(pulses[end].at)", from: pulses[start].at, to: pulses[end].at,
                              before: top, low: bottom, drop: drop, rate: drop / Int64(minutes),
                              gap: false, ongoing: ongoing))
    }

    for index in 1..<pulses.count {
        let pulse = pulses[index]
        let previous = pulses[index - 1]
        if pulse.at - previous.at > 180 {
            close()
            if previous.free - pulse.free >= minimum {
                let drop = previous.free - pulse.free
                found.append(Incident(id: "\(previous.at)-\(pulse.at)", from: previous.at, to: pulse.at,
                                      before: previous.free, low: pulse.free, drop: drop,
                                      rate: drop / Int64(max(1, (pulse.at - previous.at) / 60)),
                                      gap: true, ongoing: false))
            }
            anchor = index
            low = index
            continue
        }
        if pulse.free > pulses[anchor].free {
            close()
            anchor = index
            low = index
            continue
        }
        if pulse.free < pulses[low].free { low = index }
        let drop = pulses[anchor].free - pulses[low].free
        let rest = pulse.at - pulses[low].at
        let recovered = pulse.free - pulses[low].free
        if drop >= minimum && (rest >= 300 || recovered >= max(drop * 3 / 10, 300 * mib)) {
            close()
            anchor = index
            low = index
        } else if drop < minimum && rest >= 300 {
            // A small decline that stalls is dropped, so slow drift does not add up to an incident.
            anchor = index
            low = index
        }
    }
    close(ongoing: now - pulses[low].at < 60)

    // Two drops that follow each other without a real recovery are one incident.
    var merged: [Incident] = []
    for item in found.sorted(by: { $0.from < $1.from }) {
        if var last = merged.last, !last.gap, !item.gap, item.from - last.to <= 600,
           item.before <= last.low + last.drop * 3 / 10 {
            last.to = item.to
            last.low = min(last.low, item.low)
            last.drop = last.before - last.low
            last.ongoing = item.ongoing
            last.rate = last.drop / Int64(max(1, (last.to - last.from + 30) / 60))
            last.id = "\(last.from)-\(last.to)"
            merged[merged.count - 1] = last
        } else {
            merged.append(item)
        }
    }
    return merged
}

func series(_ pulses: [Pulse], from: Int, to: Int, buckets: Int = 480) -> (points: [SeriesPoint], gaps: [[Int]], details: [MeasurementGap]) {
    let span = max(1, to - from)
    let width = max(1, span / buckets)
    var points: [SeriesPoint] = []
    var details: [MeasurementGap] = []
    var previous: Pulse?
    var keepLast = false
    for pulse in pulses where pulse.at >= from && pulse.at <= to {
        let gap = previous.flatMap { MeasurementGap($0, pulse) }
        if let gap { details.append(gap) }
        previous = pulse
        // Both actual endpoints must survive even in a seven-day bucket.
        let merge = gap == nil && !keepLast
        keepLast = gap != nil
        if merge, let last = points.last, (last.at - from) / width == (pulse.at - from) / width {
            points[points.count - 1] = SeriesPoint(at: pulse.at, free: pulse.free, low: min(last.low, pulse.free))
        } else {
            points.append(SeriesPoint(at: pulse.at, free: pulse.free, low: pulse.free))
        }
    }
    return (points, details.map { [$0.from, $0.to] }, details)
}

func free(at time: Int, in pulses: [Pulse]) -> Int64? {
    var low = 0
    var high = pulses.count
    while low < high {
        let middle = (low + high) / 2
        if pulses[middle].at <= time { low = middle + 1 } else { high = middle }
    }
    guard low > 0, time - pulses[low - 1].at <= 180 else { return nil }
    return pulses[low - 1].free
}

/// Explains one period: how much free space went, which paths grew, who wrote, what stays open.
func diagnose(from: Int, to: Int, archive: Archive, pulses: [Pulse], probes: [Probe], storedOnly: Bool = false) -> Diagnosis {
    var result = Diagnosis(from: from, to: to)
    result.freeBefore = free(at: from, in: pulses)
    result.freeAfter = free(at: to, in: pulses)
    if let before = result.freeBefore, let after = result.freeAfter { result.lost = before - after }
    var previous: Pulse?
    var gaps: [MeasurementGap] = []
    for pulse in pulses {
        if let previous, previous.at < to, pulse.at > from, let gap = MeasurementGap(previous, pulse) {
            result.gapSeconds += max(0, min(pulse.at, to) - max(previous.at, from))
            gaps.append(gap)
        }
        if pulse.at >= to { break }
        previous = pulse
    }
    // Count the whole overlap, but keep CLI and agent reports compact.
    if !gaps.isEmpty { result.measurementGaps = Array(gaps.suffix(12)) }

    // Full scans that bracket the period.
    let dates = archive.scans().filter { !storedOnly || $0 <= to }
    let earlier = dates.last { $0 <= from } ?? dates.first
    var later: Int?
    for at in dates where at >= to {
        if let scan = archive.scan(at), at == to || scan.from >= to - 30 || at == dates.last {
            later = at
            break
        }
    }
    var bracketed = true
    if later == nil, let last = dates.last, let earlier, last > earlier {
        later = last
        bracketed = false
        result.notes.append(dm("Der letzte Vollscan endete um \(clock(last)) und damit vor dem Ende des Zeitraums. Mit einem neuen Scan schließt du die Lücke."))
    }
    if let first = dates.first, first > from {
        result.notes.append(dm("Der erste Vollscan liegt für \(clock(first, day: true)) vor. Hier beginnt der Vergleich der Pfade."))
    }

    var comparison = Comparison()
    var completeScans = false
    var compared = false
    if let earlier, let later, later > earlier, let old = archive.scan(earlier), let new = archive.scan(later) {
        compared = true
        completeScans = !old.incomplete && !new.incomplete && old.skipped.isEmpty && new.skipped.isEmpty && old.accessDeniedCount == 0 && new.accessDeniedCount == 0
        comparison = compare(after: new, before: old)
        result.projects = ProjectDelta.compare(old, new)
        result.scanFrom = old.at
        result.scanTo = new.at
        result.growth = comparison.net
        result.coverage = comparison.coverage
        if let was = old.free, let now = new.free { result.scanLost = was - now }
        LossAnalysis.reconcile(&result,old:old,new:new,comparison:comparison)
        if new.incomplete || old.incomplete {
            result.notes.append(dm("Mindestens ein Vollscan ist unvollständig: \((new.blocked + old.blocked).map(\.path).prefix(3).joined(separator: ", "))."))
        }
        if !comparison.coverage.isEmpty {
            let opened = comparison.coverage.filter { $0.change == "lesbar" }
            let closed = comparison.coverage.filter { $0.change != "lesbar" }
            if !opened.isEmpty {
                result.notes.append(dm("Erstmals lesbare Pfade · \(opened.count) (\(format(opened.compactMap(\.bytes).reduce(0, +)))). DiskMoth zählt diesen Platz nicht als Zuwachs."))
            }
            if !closed.isEmpty {
                result.notes.append(dm("Nicht mehr lesbare Pfade · \(closed.count) (zuletzt \(format(closed.compactMap(\.bytes).reduce(0, +)))). DiskMoth zählt diesen Platz nicht als frei."))
            }
        }
        if new.at - old.at > (to - from) + 1_800 {
            result.notes.append(dm("Zwischen den Vollscans liegen \((new.at - old.at) / 60) Min. Der Vergleich der Pfade reicht über den markierten Zeitraum hinaus."))
        }
    } else {
        result.notes.append(dm("Für diesen Zeitraum gibt es weniger als zwei Vollscans. Die Angaben zu den Pfaden stammen nur aus Nachmessungen."))
    }

    // Targeted re-measurements inside the period add timing and short-lived folders.
    let inWindow = probes.filter { $0.at >= from - 30 && $0.at <= to + 180 }
    result.probes = inWindow.count
    var firstSeen: [String: Int] = [:]
    var probed: [String: Change] = [:]
    for probe in inWindow {
        for change in probe.changes where change.amount != 0 {
            if firstSeen[change.path] == nil { firstSeen[change.path] = probe.at }
            if var known = probed[change.path] {
                guard !known.approx, !change.approx, known.bytes == change.before,
                      let sum = checkedSum([known.amount,change.amount]) else {
                    probed[change.path] = change
                    continue
                }
                known.amount = sum
                known.gone = change.gone
                known.bytes = change.bytes
                probed[change.path] = known
            } else {
                var copy = change
                copy.seenAt = probe.at
                probed[change.path] = copy
            }
        }
    }
    var changes = comparison.changes
    for index in changes.indices { changes[index].seenAt = firstSeen[changes[index].path] }
    let scanned = Set(changes.map(\.path))
    for (path, change) in probed where change.amount >= 64 * mib
        && !scanned.contains(where: { isUnder(path, $0) || isUnder($0, path) }) {
        var copy = change
        if compared && !storedOnly {
            copy.gone = !FileManager.default.fileExists(atPath: path)
        }
        changes.append(copy)
    }
    result.changes = Array(changes.filter { $0.amount > 0 }.sorted { $0.amount > $1.amount }.prefix(40))
    result.shrunk = Array(changes.filter { $0.amount < 0 }.sorted { $0.amount < $1.amount }.prefix(20))

    // Who wrote during the period.
    var shares: [String: ProcessShare] = [:]
    for pulse in pulses where pulse.at >= from - (storedOnly ? 0:15) && pulse.at <= to + (storedOnly ? 0:15) {
        for writer in pulse.writers {
            let key = writer.app + "/" + writer.process
            var share = shares[key] ?? ProcessShare(process: writer.process, app: writer.app, written: 0, samples: 0,
                                                    first: pulse.at, last: pulse.at, paths: [], cwd: [],
                                                    confidence: "niedrig", basis: "", target: nil)
            share.written = min(share.written, UInt64.max - writer.written) + writer.written
            share.samples += 1
            share.last = pulse.at
            for path in writer.paths ?? [] where !share.paths.contains(path) && share.paths.count < 8 { share.paths.append(path) }
            if let cwd = writer.cwd, !share.cwd.contains(cwd), share.cwd.count < 4 { share.cwd.append(cwd) }
            shares[key] = share
            result.written = min(result.written, UInt64.max - writer.written) + writer.written
        }
    }
    let home = NSHomeDirectory()
    let grown = result.changes.sorted { $0.path.count > $1.path.count }
    var links: [String: [Link]] = [:]
    var ranked = shares.values.sorted { $0.written > $1.written }.prefix(14).map { share -> ProcessShare in
        var share = share
        let label = share.app.isEmpty || share.app == share.process ? share.process : share.app + " · " + share.process
        if let hit = grown.first(where: { change in share.paths.contains { isUnder($0, change.path) } }) {
            let file = share.paths.first { isUnder($0, hit.path) } ?? hit.path
            // High only when both sides fit: the process wrote a real share of the growth,
            // and the growth is a real share of what the process wrote.
            let wrote = Int64(clamping: share.written)
            let strong = wrote >= hit.amount / 10 * 3 && hit.amount >= wrote / 10
            share.confidence = strong ? "hoch" : "mittel"
            share.basis = dm("Bei der Stichprobe mit lsof hatte der Prozess \(file) zum Schreiben geöffnet")
                + (strong ? dm(". Schreibmenge und Zuwachs passen zusammen.")
                          : dm(". Schreibmenge (\(format(wrote))) und Zuwachs (\(format(hit.amount))) passen aber nicht zusammen."))
            share.target = hit.path
        } else if let hit = grown.first(where: { change in
            share.cwd.contains { $0 != home && $0.count > 1 && (isUnder($0, change.path) || isUnder(change.path, $0)) }
        }) {
            share.confidence = "mittel"
            share.basis = dm("Arbeitsverzeichnis \(share.cwd.first { isUnder($0, hit.path) || isUnder(hit.path, $0) } ?? "") gehört zum gewachsenen Pfad. DiskMoth hat dort keine offenen Dateien gefunden.")
            share.target = hit.path
        } else {
            share.basis = dm("Der Prozess hat im selben Zeitraum geschrieben. DiskMoth kann ihm keinen der gewachsenen Pfade zuordnen.")
        }
        if let target = share.target {
            links[target, default: []].append(Link(process: label, confidence: share.confidence,
                                                   basis: share.basis, written: share.written))
        }
        return share
    }
    ranked.sort { ($0.target == nil ? 0 : 1, $0.written) > ($1.target == nil ? 0 : 1, $1.written) }
    result.processes = ranked
    for index in result.changes.indices { result.changes[index].links = links[result.changes[index].path] }

    // Limits of the measurement, stated where they apply.
    if let open = result.open, let lost = result.scanLost {
        if open < -500 * mib {
            result.notes.append(dm("Die Pfade wuchsen um \(format(-open)) mehr, als freier Platz verloren ging. Das spricht für APFS-Klone oder Hardlinks. Beim Vergleich der Scans zählen dieselben Blöcke in jedem Pfad, belegen aber nur einmal Platz."))
        } else if open > max(500 * mib, abs(lost) / 7) {
            result.notes.append(dm("DiskMoth kann \(format(open)) keinem lesbaren Pfad zuordnen. Das kann an gesperrten Pfaden, Snapshots oder gelöschten Dateien liegen, die noch geöffnet sind. Auch viele Dateien unter der Erfassungsgrenze von 16 MiB kommen infrage."))
        }
    }
    if result.written > 0, let growth = result.growth, growth > 0, Int64(clamping: result.written) / 3 > growth {
        result.notes.append(dm("Die Programme haben \(format(Int64(clamping: result.written))) geschrieben. Die Pfade sind um \(format(growth)) gewachsen. Zur Schreibmenge zählt auch, was Programme etwa in Datenbanken oder in Abbildern virtueller Maschinen überschreiben."))
    }
    if result.gapSeconds > 0 {
        result.notes.append(dm("Im markierten Zeitraum fehlen insgesamt \(result.gapSeconds) Sekunden lang Messwerte und Prozessdaten."))
    }
    // A historical row may refer to a path that has since been reused.
    // Present only recent evidence from the current full scan as a cleanup lead.
    if storedOnly { return result }
    let now = epoch()
    let advice = archive.advice(includeProposal:false).flatMap { item in
        item.current(for: dates.last, at: now) ? item : nil
    }
    applyPathInsights(&result, advice: advice, archive:archive)
    let tight = compared && (result.scanTo ?? 0) - (result.scanFrom ?? 0) <= (to - from) + 1_800
    let explained = result.open.map { abs($0) <= max(500 * mib, abs(result.scanLost ?? 0) / 7) } ?? false
    result.quality = !compared ? "offen"
        : tight && bracketed && explained && completeScans && result.lost != nil && result.coverage.isEmpty && result.gapSeconds == 0 ? "belastbar" : "eingeschränkt"
    return result
}

// Only the running monitor tests its own effective access. Neither stat/access nor
// an empty list of denied paths tells us whether an actual open would succeed.
enum DiskAccessProbe {
    static func measure() -> Bool? {
        let env = ProcessInfo.processInfo.environment
        guard scanRoot == dataRoot, env["DISKMOTH_HOME"] == nil, env["DISKMOTH_WURZEL"] == nil else { return nil }
        return probe("/Library/Application Support/com.apple.TCC/TCC.db", owner: 0)
    }

    static func probe(_ path: String, owner: uid_t) -> Bool? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return failure(errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == owner, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return true // No contents read.
    }

    static func failure(_ code: Int32) -> Bool? { code == EPERM ? false : nil }
}

func freshness(archive: Archive, pulses: [Pulse], now: Int = epoch(), events: Bool? = nil) -> Freshness {
    let dates = archive.scans()
    let latest = dates.last.flatMap(archive.scan)
    let previous = dates.dropLast().last.flatMap(archive.scan)
    var gap = 0
    var last: Pulse?
    for pulse in pulses {
        if let last, pulse.at > now - 7_200, pulse.at - last.at > MeasurementGap.threshold {
            gap += max(0, min(pulse.at, now) - max(last.at, now - 7_200))
        }
        last = pulse
    }
    if let first = pulses.first(where: { $0.at >= now - 7_200 }), first.at - (now - 7_200) > 180,
       pulses.first.map({ $0.at < now - 7_200 }) != true {
        gap += first.at - (now - 7_200)
    }
    if let end = pulses.last, now - end.at > 180 { gap += now - max(end.at, now - 7_200) }
    let changed = latest.flatMap { new in previous.map { coverageChanges(after: new, before: $0) } } ?? []
    let monitor = archive.owner()
    return Freshness(pulseAt: pulses.last?.at, pulseAge: pulses.last.map { now - $0.at },
                     measuring: monitor != nil,
                     scanAt: latest?.at, scanAge: latest.map { now - $0.at },
                     scanSeconds: latest.map { $0.at - $0.from }, scanComplete: latest.map { !$0.incomplete } ?? false,
                     denied: latest?.accessDeniedCount ?? 0, blocked: latest?.blocked.map(\.path) ?? [],
                     skipped: latest?.skipped ?? [],
                     fullDiskAccess: monitor.flatMap { archive.diskAccess(for: $0) },
                     accessChanged: Array(changed.prefix(12)), scans: dates.count, historyFrom: pulses.first?.at,
                     archiveBytes: archive.size(), gapSeconds: gap, events: events)
}
