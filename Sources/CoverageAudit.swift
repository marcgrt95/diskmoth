import Foundation

/// Reconcile the independent scan, disjoint inventory, advice and dialog inputs.
/// Findings can block an estimate but are never a source of deletion authority.
struct CoverageAudit: Codable {
    struct Finding: Codable {
        let code: String
        let priority: Int
        let message: String
        var count = 0
        var largestBytes: Int64 = 0
        var example: String?
    }
    struct Record: Codable {
        let scanAt: Int
        let counts: [String:Int]
    }
    let scanAt: Int?
    let evidenceAt: Int?
    var indexedBytes: Int64?
    var indexedFiles: Int?
    struct Exclusion: Codable {
        var groups = 0, files = 0, largeCount = 0
        var bytes: Int64 = 0, largeBytes: Int64 = 0
        mutating func record(_ row: ResidueReport.Row) {
            groups += 1
            files += row.files
            bytes += row.allocatedBytes
            if row.allocatedBytes >= gb { largeCount += 1; largeBytes += row.allocatedBytes }
        }
    }
    var excluded = [String:Exclusion]()
    var managedProviders: [String]?
    var sessionStorage: [String:SessionStorage]?
    var gitProgress: GitInspection?
    var videos: ResidueIndex.Videos?
    var eligibleFiles: Int?
    var eligibleBytes: Int64?
    var attributedFiles: Int?
    var unassignedBytes: Int64?
    var selectedBytes: Int64?
    var recentBytes: Int64?
    var omittedFiles: Int?
    var coverageGaps: Int?
    var skipped = 0
    var candidates = 0
    var checked = 0
    var passed = 0
    var findings = [Finding]()
    var previousScanAt: Int?
    var newCodes = [String]()
    var state = "unknown"
    var record: Record? {
        guard let scanAt, evidenceAt != nil, indexedBytes != nil else { return nil }
        return Record(scanAt:scanAt,counts:Dictionary(uniqueKeysWithValues:findings.map { ($0.code,$0.count) }))
    }

    static func canonical(_ path: String) -> String {
        readablePath(path).precomposedStringWithCanonicalMapping.lowercased()
    }
    // Both sets are needed. A project may have a protective root and many
    // disjoint groups underneath. Prefix matching alone would double count it.
    struct Paths {
        var roots = Set<String>(), parents = Set<String>()
        mutating func insert(_ path: String) {
            var name = canonical(path)
            roots.insert(name)
            while name.count > 1 {
                name = (name as NSString).deletingLastPathComponent
                if !parents.insert(name).inserted { break }
            }
        }
        func covers(_ path: String) -> Bool {
            var name = canonical(path)
            while name.count > 1 {
                if roots.contains(name) { return true }
                name = (name as NSString).deletingLastPathComponent
            }
            return false
        }
        func intersects(_ path: String) -> Bool { parents.contains(canonical(path)) || covers(path) }
    }

    init(scan: Scan?, report: ResidueReport?, advice: Advice?, options: [CleanupPlan.Option],
         candidates: [AgentCandidate], previous: [Record] = [], checks: [CleanupCheck] = []) {
        scanAt = scan?.at
        evidenceAt = advice?.at
        self.candidates = candidates.count
        var issues = [String:Finding]()
        func add(_ code: String, _ priority: Int, _ message: String, _ path: String? = nil,
                 _ bytes: Int64 = 0, count: Int = 1) {
            guard count > 0 else { return }
            var issue = issues[code] ?? Finding(code:code,priority:priority,message:message)
            issue.count += count
            if let path, validAgentPath(path), !privateAgentPath(path),
               scan?.denied.contains(where:{ isUnder(path,$0.path) }) != true,
               bytes > issue.largestBytes || issue.example == nil || (issue.largestBytes == bytes && path < (issue.example ?? "")) {
                issue.example = path
            }
            issue.largestBytes = max(issue.largestBytes,bytes)
            issues[code] = issue
        }
        defer {
            findings = issues.values.sorted {
                if $0.priority != $1.priority { return $0.priority < $1.priority }
                if $0.largestBytes != $1.largestBytes { return $0.largestBytes > $1.largestBytes }
                return $0.code < $1.code
            }
            if let scanAt, let last = previous.last(where:{ $0.scanAt < scanAt }) {
                previousScanAt = last.scanAt
                newCodes = findings.filter { last.counts[$0.code] == nil }.map(\.code)
            }
            state = scan == nil ? "unavailable" : findings.isEmpty ? "consistent" :
                findings.first?.priority == 1 ? "conflict" : "partial"
        }
        guard let scan else { add("scan_missing",2,dm("Es fehlt ein Vollscan.")); return }
        skipped = scan.skipped.count
        coverageGaps = scan.accessDeniedCount + scan.blocked.count
        if scan.incomplete { add("partial_scan",2,dm("Der Vollscan wurde abgebrochen.")) }
        if scan.exportsLimited == true { add("exports_limited",2,dm("Die Liste der Exporte ist begrenzt.")) }
        add("access",2,dm("DiskMoth konnte den Pfad beim Scan nicht erreichen."),count:coverageGaps ?? 0)
        add("vanished",3,dm("Der Eintrag ist während des Scans verschwunden."),count:scan.vanished)
        if advice == nil { add("evidence_missing",2,dm("Aktuelle Empfehlungen fehlen.")) }
        var proposed = Paths(), known = Paths()
        var direct = Set<String>()
        if let advice {
            for group in advice.measures + advice.protected {
                for member in group.members {
                    known.insert(member.path)
                    guard group.action == "delete", member.verdict == "neu erzeugbar" else { continue }
                    let name = Self.canonical(member.path)
                    if !direct.insert(name).inserted {
                        add("duplicate_advice",1,dm("Der Pfad taucht in mehreren Empfehlungen auf."),member.path,member.bytes)
                    }
                }
            }
        }
        let eligible = Set(candidates.map(\.path))
        for row in options {
            if proposed.intersects(row.path) {
                add("overlap",1,dm("Die ausgewählten Ordner überschneiden sich."),row.path,row.bytes)
            }
            proposed.insert(row.path)
            if !eligible.contains(row.path) {
                add("missing_candidate",1,dm("Im Dialog fehlt der passende Eintrag."),row.path,row.bytes)
            }
            if row.privateBytes == nil { add("unknown_gain",3,dm("Wie viel Platz der Ordner allein belegt, ist offen."),row.path,row.bytes) }
        }
        let byPath = Dictionary(candidates.map { ($0.path,$0) },uniquingKeysWith:{ first,_ in first })
        for item in candidates where item.member.manifest?.isEmpty != false || item.member.stamp == nil || privateAgentPath(item.path) {
            add("missing_proof",1,dm("Der Ordner ist geschützt oder für die Auswahl fehlt ein Beleg."),item.path,item.option.bytes)
        }
        for check in checks {
            checked += 1
            if let item = byPath[check.path], Self.agrees(item,check) { passed += 1 }
            else { add("live_mismatch",1,dm("Die Einzelprüfung kommt jetzt zu einem anderen Ergebnis."),check.path,check.bytes ?? 0) }
        }
        managedProviders = ProviderRegistry.all.filter { provider in scan.entries.contains { provider.match($0.path) != nil } }.map(\.id)
        guard let report, report.id == scan.residueID, report.summary.scanAt == scan.at else {
            add("index_missing",2,dm("Die Übersicht der Projektdateien fehlt oder gehört zu einer anderen Messung."))
            return
        }
        let summary = report.summary
        indexedBytes = summary.indexedBytes
        if summary.supplements == ResidueIndex.supplementVersion { videos = .init() }
        omittedFiles = summary.omittedFiles
        add("omitted",2,dm("Die Datei liegt außerhalb der Erfassungsgrenze."),nil,summary.omittedBytes,count:summary.omittedFiles)
        sessionStorage = report.sessionStorage
        gitProgress = summary.gitProgress
        if summary.otherLimits { add("inspection_limited",2,dm("DiskMoth konnte die Herkunft oder die Verknüpfungen nur teilweise prüfen.")) }
        if let git = gitProgress {
            add("git_pending",3,dm("Die Git-Prüfung läuft in der App weiter."),count:git.pending)
            add("git_unavailable",2,dm("Der Git-Stand ist unklar. Bis zur nächsten Messung bleiben die Dateien geschützt."),count:git.unavailable)
        }
        if summary.evidenceAt == nil { add("activity_missing",2,dm("DiskMoth hat noch nicht geprüft, ob die Projektdateien in Gebrauch sind.")) }
        var inventory = Paths(), keys = Set<[String]>()
        var files = 0, linked = 0, unknown: Int64 = 0, selected: Int64 = 0, recent: Int64 = 0
        for row in report.rows {
            inventory.insert(row.path)
            let key = [row.project,row.worktree ?? "",row.kind,row.path]
            if !keys.insert(key).inserted { add("duplicate_group",1,dm("DiskMoth hat die Projektgruppe doppelt erfasst."),row.path,row.allocatedBytes) }
            files += row.files
            if let counts = row.videos { videos?.add(counts) }
            if ProjectTrace.excludedKinds.contains(row.kind) {
                excluded[row.kind,default:Exclusion()].record(row)
                continue
            }
            if let trace = row.trace, trace.origin?.relation == "exact", !trace.matches("unknown") {
                linked += row.files
            } else { unknown += row.allocatedBytes }
            if row.state == "selection" { selected += row.allocatedBytes }
            if row.state == "recent" { recent += row.allocatedBytes }
            if row.state == "review", !known.intersects(row.path) {
                add("no_rule_match",3,dm("Für diese ältere Gruppe gibt es keine passende Empfehlung."),row.path,row.allocatedBytes)
            }
            if row.allocatedBytes >= gb && (row.trace == nil || row.trace?.interrupted == true) {
                add("large_uninspected",2,dm("Die Gruppe belegt mindestens 1 GB. Die Detailprüfung steht noch aus."),row.path,row.allocatedBytes)
            }
        }
        indexedFiles = files
        eligibleFiles = files - excluded.values.reduce(0) { $0 + $1.files }
        eligibleBytes = summary.indexedBytes - excluded.values.reduce(0) { $0 + $1.bytes }
        attributedFiles = linked
        unassignedBytes = unknown
        selectedBytes = selected
        recentBytes = recent
        let total = checkedSum([summary.reviewBytes,summary.protectedBytes,selected,recent])
        if total != summary.indexedBytes || summary.indexedBytes > scan.visible || files > scan.files {
            add("inventory_mismatch",1,dm("Die Größen in der Projektübersicht und im Scan stimmen nicht überein."))
        }
        var missing = Paths()
        let large = scan.entries.filter { $0.kind == "dir" && $0.bytes >= gb && !privateAgentPath($0.path) }
        for entry in large.sorted(by:{ $0.path < $1.path }) {
            guard ProjectRoot(entry.path) != nil || ResidueCollector.knownTool(entry.path) != nil,
                  !inventory.intersects(entry.path), !missing.covers(entry.path) else { continue }
            missing.insert(entry.path)
            add("large_unindexed",2,dm("Ein großer Projektordner fehlt in der Übersicht."),entry.path,entry.bytes)
        }
    }

    static func agrees(_ item: AgentCandidate, _ check: CleanupCheck) -> Bool {
        check.path == item.path && check.eligibleForDialog && check.kind == item.kind &&
        check.manifest != nil && check.manifest == item.member.manifest &&
        item.member.stamp != nil && DirectoryStamp.read(item.path) == item.member.stamp
    }
}
