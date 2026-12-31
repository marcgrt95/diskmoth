import Foundation

enum AgentScope {
    static let heading = dm("Projektdateien prüfen – die größten zuerst")
    static let sizeNote = dm("Die Größen zeigen, wie viel Platz die Dateien belegen. Wie viel davon frei wird, ist offen. Schütze Originale, Belege und laufende Arbeiten.")
    static let cache = dm("DiskMoth hat den Cache automatisch zur Prüfung übernommen. Damit ist keine Löschung erlaubt. Unabhängig vom Löschdialog kannst du den Cache jetzt nach den Projektregeln prüfen.")
    static let handoff = dm("Die Sitzung hat diese Ausgabe während des Laufs ausdrücklich als reproduzierbar gemeldet. Die Meldung wird nach erfolgreichem Abschluss sichtbar. Prüfe vor dem Löschen Herkunft, Verweise und aktuelle Nutzung. Das kannst du auch ohne Löschdialog tun.")
    static let note = dm("DiskMoth entscheidet nur über Aktionen in der App. In der zuständigen Projektsitzung kannst du eigene, ungenutzte und reproduzierbare Ausgaben nach den Projektregeln selbst prüfen. Laufende Arbeiten, fremde Daten, Belege und Originale bleiben geschützt.")
    static let session = dm("Nur für den App-Dialog gelten diese Sperrgründe – aktive Projektsitzung, unklarer Kontakt oder 15 Minuten Ruhezeit.")
    static let review = dm("In der zuständigen Projektsitzung kannst du eigene Testausgaben jetzt ohne Wartezeit und ohne DiskMoth-Dialog prüfen und nach den Projektregeln entfernen. Prüfe zuerst Herkunft, Verweise, Schutzmarker und Nutzung. Entferne nur, was du reproduzieren kannst und nachweislich niemand mehr nutzt. Behalte Originale, laufende Arbeiten und Belege.")
}

struct QuickReview: Encodable {
    let free: Int64?
    let scope: String
    struct Item: Encodable {
        let path, label: String
        let privateBytes: Int64?
        init(_ value: CleanupPlan.Option) {
            path = value.path
            label = value.label
            privateBytes = value.privateBytes
        }
    }
    let dialog: [Item]
    let priorities: ProjectPriorities?
}

struct AgentReport: Encodable {
    let actionScope = AgentScope.note
    struct Candidate: Encodable {
        let path: String
        let bytes: Int64
        let evidenceAt: Int
        let scanAt: Int
        let recentGrowth: Int64
        let requiresCheck = true
    }

    struct Review: Encodable {
        let title: String
        let step: String
        let bytes: Int64
    }

    struct Coverage: Encodable {
        let denied: Int
        let blocked: Int
        let skipped: Int
        let examples: [Denial]
    }

    struct ProbeBalance: Encodable {
        let from: Int
        let to: Int
        let freeLoss: Int64
        let measuredGrowth: Int64
        let openFreeLoss: Int64
        let comparedRoots: Int
    }

    let at: Int
    let free: Int64?
    let target: Int64?
    let cleanupMode: String
    let missing: Int64?
    let pulseAt: Int?
    let latestPathAt: Int?
    let scanFrom: Int?
    let scanTo: Int?
    let scanComplete: Bool
    let coverage: Coverage?
    let incidentIDs: [String]?
    let merge: MergeBrief
    let stacks: StackBrief
    let recovery: Recovery
    let probeBalance: ProbeBalance?
    let pendingFreeLoss: Int64?
    let projects: [ProjectDelta]
    let projectWatch: ProjectWatch?
    let trend: SpaceTrend?
    let changes: [Change]
    let protection: Protection
    let cleanup: CleanupPlan?
    let candidates: [Candidate]
    let review: [Review]
    let priorities: ProjectPriorities?
    let leftovers: ResidueReport.Summary?
    let manualFindings: [Advice.Finding]
    let exportInventoryLimited: Bool
}

/// Compare the last known size of each probed tree to the same full scan. This avoids
/// counting repeated probes and overlapping roots twice. A missing baseline stays unknown
/// except for the first two levels, where inventory records even empty directories.
func probeBalance(scan: Scan, probes: [Probe]) -> AgentReport.ProbeBalance? {
    guard let free = scan.free, let last = probes.last else { return nil }
    var baseline = Dictionary(scan.entries.map { ($0.path, $0.bytes) },
                              uniquingKeysWith: { first, _ in first })
    if let root = scan.root { baseline[root] = scan.visible }
    var measured: [String: Int64] = [:]
    for probe in probes {
        for root in probe.roots {
            // A newer reading replaces overlapping older evidence. A partial reading cannot
            // make a previously measured parent current or certify that its blocks still exist.
            measured = measured.filter { !isUnder($0.key, root.path) && !isUnder(root.path, $0.key) }
            guard root.complete, scan.deniedCount == scan.denied.count,
                  !scan.denied.contains(where: { isUnder($0.path, root.path) || isUnder(root.path, $0.path) }) else { continue }
            let boundary = scan.root ?? "/"
            let depth = root.path.split(separator: "/").count - boundary.split(separator: "/").count
            let recordedAtAnySize = !scan.incomplete
                && isUnder(root.path, boundary) && (1...2).contains(depth)
            guard let old = baseline[root.path] ?? (recordedAtAnySize ? 0 : nil) else { continue }
            measured[root.path] = root.bytes - old
        }
    }
    let loss = free - last.free
    guard let growth = checkedSum(measured.values) else { return nil }
    return AgentReport.ProbeBalance(from: scan.at, to: last.at, freeLoss: loss, measuredGrowth: growth,
                                    openFreeLoss: loss - growth, comparedRoots: measured.count)
}

func agentReport(archive: Archive, now: Int = epoch(), fresh: Bool = false,
                 free: Int64? = capacity(at: scanRoot)?.free) -> AgentReport {
    let view = StorageView(archive, now: now, free: free, fresh: fresh)
    let scans = view.dates
    let latest = view.scan
    let pulses = archive.pulses()
    let probes = archive.probes()
    let previous = scans.dropLast().last ?? latest?.at ?? now - 1_800
    var details = diagnose(from: min(previous, now - 1), to: now, archive: archive, pulses: pulses, probes: probes)
    let currentFree = view.free
    let settings = view.settings
    let watch = ProjectReport.read(archive, hours: 24, endpointsOnly: true).map { ProjectWatch($0, limit: settings.growthLimit) }
    let advice = view.advice
    applyPathInsights(&details, advice: advice, archive:archive)
    let changes = Array(details.changes.sorted {
        ($0.seenAt ?? details.scanTo ?? 0, $0.amount) > ($1.seenAt ?? details.scanTo ?? 0, $1.amount)
    }.prefix(8))
    let cleanup = view.cleanup
    var candidates: [AgentReport.Candidate] = []
    if let advice, let cleanup {
        for member in cleanup.options where member.suggested || (settings.reserve != nil && member.automaticSuggestion) {
            let growth = details.changes.filter { !$0.gone && isUnder($0.path, member.path) }
                .reduce(Int64(0)) { $0 + $1.amount }
            candidates.append(AgentReport.Candidate(path: member.path, bytes: member.bytes, evidenceAt: advice.at,
                                                    scanAt: advice.scanAt, recentGrowth: growth))
        }
    }
    candidates.sort { ($0.recentGrowth, $0.bytes) > ($1.recentGrowth, $1.bytes) }
    let history = view.database.flatMap { try? SearchHistory($0) }
    let review = (advice?.measures ?? []).filter { SearchHistory.include($0,history:history,db:view.database) && !$0.outsideGoal && ["app", "command", "restart"].contains($0.action) }
        .prefix(3).map { AgentReport.Review(title: $0.title, step: $0.step, bytes: $0.bytes) }
    let recent = view.recent
    let lastProbe = recent.last
    let coverage = latest.map { scan in
        let samples = [scan.denied.first { !$0.isSkipped && $0.kind == nil }, scan.blocked.first, scan.skipped.first]
        return AgentReport.Coverage(denied: scan.accessDeniedCount, blocked: scan.blocked.count,
                                    skipped: scan.skipped.count, examples: samples.compactMap { $0 })
    }
    let measuredFree = lastProbe?.free ?? latest?.free
    let pending = currentFree.flatMap { current in measuredFree.map { max(0, $0 - current) } }
    let package = view.merge(), stacks = StackReport.summary(archive)
    let recovery = view.recovery(folders:cleanup?.suggestedBytes,package:package,stacks:stacks.evidence)
    let inventory = view.residues()
    return AgentReport(at: now, free: currentFree, target: settings.reserve, cleanupMode:settings.cleanupMode,
                       missing: view.missing,
                       pulseAt: pulses.last?.at, latestPathAt: lastProbe?.at ?? latest?.at,
                       scanFrom: details.scanFrom, scanTo: details.scanTo, scanComplete: latest.map { !$0.incomplete } ?? false,
                       coverage: coverage, incidentIDs: try? view.database?.incidentIDs(previous,now), merge: MergeBrief(package),
                       stacks: stacks.brief, recovery: recovery, probeBalance: latest.flatMap { probeBalance(scan: $0, probes: recent) },
                       pendingFreeLoss: pending, projects: details.projects, projectWatch: watch,
                       trend: SpaceTrend(pulses, now: now),
                       changes: changes, protection: Protection.read(from: archive.folder), cleanup: cleanup, candidates: Array(candidates.prefix(5)), review: review, priorities:inventory.map { ProjectPriorities(report:$0,policy:view.protection,db:view.database,scan:view.scan) }, leftovers:inventory?.summary, manualFindings: advice?.manualFindings ?? [], exportInventoryLimited:latest?.exportsLimited == true)
}

func printAgentReport(_ report: AgentReport) {
    print(report.actionScope)
    if let top = report.priorities, !top.items.isEmpty {
        print(top.title)
        print(top.note)
        for option in top.items { print("\(format(option.allocatedBytes)) · \(option.path) · \(option.next)") }
    }
    print("DiskMoth · \(clock(report.at, day: true))")
    print(capacityLine(free:report.free,target:report.target,missing:report.missing))
    if let line = report.recovery.line { print(line) }
    let merge = report.merge
    if merge.bytes > 0 && report.recovery.merge == merge.bytes {
        print(dm("Ohne Löschen frei · \(format(merge.bytes)) aus \(merge.count == 1 ? dm("einer gleichen Datei"):dm("\(merge.count) gleichen Dateien")). Bestätigung in DiskMoth unter Aufräumen."))
    }
    let stacks = report.stacks
    if stacks.gainBytes > 0, report.recovery.stacks == stacks.gainBytes, let top = stacks.top {
        print(dm("Stapel · \(format(stacks.gainBytes)) kannst du löschen, am meisten hier: \(top). Bestätigung in DiskMoth unter Stapel."))
    } else if let growing = stacks.growing, let growth = stacks.growthOwnBytes {
        print(dm("Stapel · \(growing) bekam in sieben Tagen \(stacks.growthOwnIsUpperBound == true ? dm("bis zu "):"")\(format(growth)) eigenen Platz dazu. Belege mit agent stacks --json."))
    }
    if merge.waitingBytes > 0 {
        let when = ["session_end":dm("nach Ende der laufenden Aufgaben"),"process_end":dm("sobald kein Programm sie nutzt"),
                    "quiet_period":dm("nach 15 Minuten Ruhe"),"user_review":dm("nach der Abnahme")][merge.trigger ?? ""] ?? dm("nach der nächsten Messung")
        print("\(merge.bytes > 0 ? dm("Weitere "):dm("Ohne Löschen möglich · "))\(format(merge.waitingBytes)) \(when).")
    }
    if let trend = report.trend, let projected = trend.projectedLoss15m {
        print(dm("Anhaltender Rückgang von \(clock(trend.from)) bis \(clock(trend.to)). Bei gleichem Tempo in 15 Minuten etwa \(format(projected)) zusätzlicher Bedarf."))
    }
    if let at = report.pulseAt {
        print(dm("Letzter gespeicherter Messpunkt vor \(max(0, report.at - at)) s."))
    } else {
        print(dm("Noch keine Messpunkte im Verlauf."))
    }
    if let from = report.scanFrom, let to = report.scanTo {
        print(dm("Verglichene Vollscans \(clock(from, day: true)) → \(clock(to, day: true))."))
    }
    if let at = report.latestPathAt {
        print(dm("Letzte Pfadmessung \(clock(at, day: true))."))
        if !report.scanComplete { print(dm("Der letzte Vollscan war unvollständig.")) }
    }
    if let coverage = report.coverage {
        print(dm("Letzter Vollscan · \(coverage.denied) Pfade nicht lesbar · \(coverage.blocked) blockiert · \(coverage.skipped) bewusst ausgelassen."))
        for example in coverage.examples { print("  \(example.path) · \(example.reason)") }
    }
    if let balance = report.probeBalance {
        print(dm("Vollscan \(clock(balance.from, day: true)) bis Nachmessung \(clock(balance.to, day: true)) · freier Platz \(format(-balance.freeLoss, signed: true))."))
        print(dm("  Vergleichbare Ordner: \(balance.comparedRoots), gemessene Änderung \(format(balance.measuredGrowth, signed: true)). Rechnerisch offener Verlust: \(format(balance.openFreeLoss))."))
        print(dm("  Nachmessungen erfassen nur einzelne Ordner. Für andere Pfade fehlt der Vergleich."))
    }
    if let loss = report.pendingFreeLoss, loss >= 16 * mib {
        print(dm("Seit der letzten Pfadmessung sind \(format(loss)) weniger frei. Die Ursache für diesen Abschnitt ist offen."))
    }
    if !report.projects.isEmpty, let from = report.scanFrom, let to = report.scanTo {
        print(dm("\nProjekte · belegte Blöcke von \(clock(from, day: true)) bis \(clock(to, day: true))"))
        for project in report.projects.prefix(8) {
            print(dm("  \(project.project) · \(project.approximate ? "≈ " : "")\(format(project.amount, signed: true)) · \(project.locations.count) geänderte Ordner"))
        }
    }
    if let watch = report.projectWatch, let from = watch.from {
        for item in watch.leaders.filter(\.alert) {
            print(dm("Über der Warnschwelle von \(format(watch.limit)) · \(item.project) \(item.approximate ? "≈ " : "")\(format(item.delta, signed: true)) von \(clock(from, day: true)) bis \(clock(watch.to, day: true)) · \(item.excluded) Ordner ohne Vergleich"))
        }
    }
    print(dm("\nZuletzt gemessener Zuwachs"))
    if report.changes.isEmpty { print(dm("  Kein gemessener Zuwachs in den verglichenen Pfaden.")) }
    for change in report.changes {
        let evidence = change.seenAt.map { dm(" · Nachmessung \(clock($0, day: true))") } ?? ""
        let gone = change.gone ? dm(" · inzwischen verschwunden") : ""
        let source = change.links?.first.map { dm(" · \($0.process), Zuordnung \($0.confidence)") } ?? ""
        print("  \(change.approx ? "≈" : "")\(format(change.amount, signed: true)) · \(change.path)\(evidence)\(gone)\(source)")
        if let insight = change.insight {
            print("    \(insight.typeName) · \(insight.verdict). \(insight.reason) \(insight.step)")
        }
    }
    if let deep = report.leftovers {
        print(dm("Projektbestand · \(deep.reviewCount) ältere Gruppen · \(format(deep.reviewBytes)) belegt. Nur prüfen mit agent leftovers --json."))
    }
    if report.exportInventoryLimited { print(dm("Der Scan führt nur einen Teil der großen Exporte einzeln auf.")) }
    for finding in report.manualFindings {
        print(dm("Nur prüfen · \(finding.kind) · \(finding.count) Pfade · \(format(finding.allocatedBytes)) belegt · \(finding.protectedCount) geschützt. Kein zugesagter Gewinn."))
    }
    if let plan = report.cleanup {
        print(dm("\n\(plan.options.count) wählbare Ordner laut Prüfung vom \(clock(plan.evidenceAt, day: true)) · \(format(plan.allocatedBytes)) belegt · \(format(plan.privateBytes)) privat gemessen."))
        if plan.suggestedBytes > 0 {
            print(report.target == nil ? dm("Vorschlag · \(format(plan.suggestedBytes)) allein belegt")
                : dm("Vorschlag · \(format(plan.suggestedBytes)) privat · Rest zum Ziel \(format(plan.remaining))"))
        }
        for group in plan.bundles {
            print(dm("  \(group.title) · \(group.suggestedCount) von \(group.count) vorgeschlagen · \(format(group.suggestedBytes)) privat im Vorschlag · \(group.unknownCount) offen · \(group.recurringCount) wieder da") + (group.lowReturnCount > 0 ? dm(" · \(group.lowReturnCount) mit geringem Gewinn") : ""))
        }
    }
    if report.protection.unreadable { print(report.protection.blockedMessage) }
    if !report.protection.paths.isEmpty { print(dm("Dauerhaft geschützte Pfade: \(report.protection.paths.count)")) }
    if report.cleanup == nil { print(dm("Für den neuesten Scan fehlen Belege. Mit „assistent --frisch“ neu prüfen.")) }
    print(dm("\nBis zu fünf Kandidaten nach zuletzt gemessenem Zuwachs"))
    if report.candidates.isEmpty { print(dm("  Im Verlauf liegt derzeit kein passender Kandidat.")) }
    for candidate in report.candidates {
        let growth = candidate.recentGrowth > 0 ? dm(" · \(format(candidate.recentGrowth, signed: true)) zuletzt gemessen") : ""
        print(dm("  \(format(candidate.bytes)) belegt · \(candidate.path)\(growth) · Belege von \(clock(candidate.evidenceAt, day: true))"))
    }
    if !report.candidates.isEmpty {
        print(dm("  Prüfe den exakten Pfad mit „loeschpruefung PFAD“. Das Löschen läuft über den Bestätigungsdialog der App."))
    }
    if !report.review.isEmpty { print(dm("\nIm zuständigen Werkzeug prüfen")) }
    for item in report.review { print(dm("  \(format(item.bytes)) belegt · \(item.title) · \(item.step)")) }
}
