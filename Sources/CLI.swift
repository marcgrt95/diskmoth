import Foundation

/// Short diagnosis for the terminal and for coding agents. Built from the same parts as the window.
struct Report: Codable {
    var at: Int
    var free: Int64?
    var total: Int64?
    var target: Int64?
    var cleanupMode: String
    var missing: Int64?
    var hours: Double
    var from: Int
    var to: Int
    /// Change of free space in the window. Negative means space was lost.
    var change: Int64?
    var diagnosis: Diagnosis
    var incidents: [Incident]
    var incidentDetails: [Diagnosis]
    var lastIncident: Incident?
    var measures: [Measure]
    var adviceAt: Int?
    var adviceNotes: [String]
    var freshness: Freshness
    var recovery: Recovery
}

private func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(2)
}

private func emit<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    FileHandle.standardOutput.write((try? encoder.encode(value)) ?? Data())
    print("")
}

private func parseTime(_ text: String, now: Int) -> Int? {
    if let seconds = Int(text) { return (1_000_000_001...253_402_300_799).contains(seconds) ? seconds : nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    // Automation can continue to send the same dates after a language change.
    let shortDates = text.contains("/") ? ["MM/dd HH:mm"] : ["dd.MM. HH:mm"]
    for pattern in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm"] + shortDates {
        formatter.dateFormat = pattern
        formatter.defaultDate = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(now)))
        if let date = formatter.date(from: text) { return epoch(date) }
    }
    formatter.dateFormat = "HH:mm"
    formatter.defaultDate = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(now)))
    guard let date = formatter.date(from: text) else { return nil }
    let at = epoch(date)
    return at > now + 60 ? at - 86_400 : at
}

private func trimmed(_ diagnosis: Diagnosis, changes: Int = 12, processes: Int = 8) -> Diagnosis {
    var copy = diagnosis
    copy.changes = Array(copy.changes.prefix(changes))
    copy.shrunk = Array(copy.shrunk.prefix(5))
    copy.processes = Array(copy.processes.prefix(processes))
    copy.coverage = Array(copy.coverage.prefix(8))
    return copy
}

func buildReport(archive: Archive, from: Int, to: Int, now: Int, fresh: Bool) -> Report {
    let pulses = archive.pulses()
    let probes = archive.probes()
    let space = capacity(at: scanRoot)
    let incidents = findIncidents(pulses, now: now)
    let inside = incidents.filter { $0.to >= from && $0.from <= to }
    var main = diagnose(from: from, to: to, archive: archive, pulses: pulses, probes: probes)
    var details = inside.suffix(3).map {
        trimmed(diagnose(from: $0.from, to: $0.to, archive: archive, pulses: pulses, probes: probes), changes: 5, processes: 4)
    }
    let view = StorageView(archive,now:now,free:space?.free,fresh:fresh,refreshIfStale:true)
    let advice = view.advice, settings = view.settings
    applyPathInsights(&main, advice: advice, archive:archive)
    for index in details.indices { applyPathInsights(&details[index], advice: advice, archive:archive) }
    let estimate = view.recovery(folders:view.cleanup?.suggestedBytes,package:view.merge(),stacks:StackReport.summary(archive).evidence)
    let planned = advice.map { item in item.plan.compactMap { id in item.measures.first { $0.id == id } } } ?? []
    return Report(at: now, free: view.free, total: space?.total, target: settings.reserve, cleanupMode:settings.cleanupMode,
                  missing: settings.missing(free:space?.free), hours: Double(to - from) / 3_600,
                  from: from, to: to, change: main.lost.map { -$0 }, diagnosis: trimmed(main),
                  incidents: inside, incidentDetails: details,
                  lastIncident: incidents.last { $0.to < from },
                  measures: Array(planned.prefix(3)).map { item in
                      var copy = item
                      copy.members = Array(copy.members.prefix(6))
                      return copy
                  }, adviceAt: advice?.at, adviceNotes: advice?.notes ?? [],
                  freshness: freshness(archive: archive, pulses: pulses, now: now), recovery: estimate)
}

private func describe(_ estimate: Estimate, bytes: Int64) -> String {
    if estimate.open {
        return dm("Freigabe offen") + (estimate.high.map { dm(", höchstens \(format($0))") } ?? "")
    }
    if let low = estimate.low, let high = estimate.high, high - low > max(high / 20, 64 * mib) {
        return dm("Freigabe \(format(low)) bis \(format(high))")
    }
    return dm("Freigabe etwa \(format(estimate.low ?? estimate.high ?? bytes))")
}

private func lines(for diagnosis: Diagnosis, indent: String = "  ", limit: Int = 8) -> [String] {
    var out: [String] = []
    if let from = diagnosis.scanFrom, let to = diagnosis.scanTo {
        out.append(dm("\(indent)Gewachsene Pfade (Vollscans \(clock(from)) → \(clock(to)), Nettozuwachs belegter Blöcke \(format(diagnosis.growth, signed: true))):"))
    } else if !diagnosis.changes.isEmpty {
        out.append(dm("\(indent)Gewachsene Pfade (nur Nachmessungen):"))
    }
    for change in diagnosis.changes.prefix(limit) {
        var line = "\(indent)  \(change.approx ? "≈" : "")\(format(change.amount, signed: true))  \(change.path)"
        if change.source == "probe" { line += dm("  (Nachmessung \(clock(change.seenAt ?? diagnosis.to))\(change.gone ? dm(", inzwischen gelöscht") : ""))") }
        if let logical = change.logical { line += dm("  (Sparse-Datei, \(format(logical)) adressiert)") }
        if let link = change.links?.first { line += dm("  ← \(link.process), Zuordnung \(DiskLanguage.lookup(link.confidence))") }
        out.append(line)
        if let insight = change.insight {
            out.append("\(indent)    \(insight.typeName) · \(insight.verdict). \(insight.reason) \(insight.step)")
        }
    }
    if diagnosis.changes.isEmpty && diagnosis.scanFrom != nil { out.append(dm("\(indent)  Kein Pfad wuchs um 16 MiB oder mehr.")) }
    for volume in diagnosis.volumes where volume.role != "Data" {
        out.append(dm("\(indent)Volume \(volume.name) (\(volume.role == "VM" ? "Swap" : volume.role)): \(format(volume.amount, signed: true))"))
    }
    if !diagnosis.processes.isEmpty {
        out.append(dm("\(indent)Prozess-I/O (geschriebene Bytes, mit Überschreibungen, \(format(Int64(clamping: diagnosis.written))) gesamt):"))
        for share in diagnosis.processes.prefix(limit > 5 ? 6 : 3) {
            let name = share.app.isEmpty || share.app == share.process ? share.process : share.app + " · " + share.process
            out.append("\(indent)  \(format(Int64(clamping: share.written)))  \(name)  [\(DiskLanguage.lookup(share.confidence))] \(share.basis)")
        }
    }
    if let open = diagnosis.open {
        out.append(dm("\(indent)Offen: \(format(open, signed: true)) · Belastbarkeit: \(DiskLanguage.lookup(diagnosis.quality))"))
    } else {
        out.append(dm("\(indent)Belastbarkeit: \(DiskLanguage.lookup(diagnosis.quality))"))
    }
    for item in diagnosis.coverage.prefix(4) {
        out.append(dm("\(indent)Zugriff: \(item.path) \(item.change == "lesbar" ? dm("erstmals lesbar") : DiskLanguage.lookup(item.change))\(item.bytes.map { ", \(format($0))" } ?? "") – kein Zuwachs"))
    }
    for note in diagnosis.notes { out.append(dm("\(indent)Hinweis: \(note)")) }
    return out
}

func capacityLine(free: Int64?, total: Int64? = nil, target: Int64?, missing: Int64?) -> String {
    guard let free else { return dm("Freier Platz unbekannt") }
    let text = total.map { dm("\(format(free)) von \(format($0)) frei") } ?? dm("\(format(free)) frei")
    guard let target, let missing else { return text }
    return text + dm(" · Ziel \(format(target)) · ") + (missing > 0 ? dm("es fehlen \(format(missing))") : dm("Ziel erreicht"))
}

private func printReport(_ report: Report) {
    var out: [String] = []
    out.append("DiskMoth · \(clock(report.at, day: true))")
    out.append(capacityLine(free:report.free,total:report.total,target:report.target,missing:report.missing))
    if let line = report.recovery.line { out.append(line) }
    out.append("")
    let recent = report.at - report.to < 120
    let span = report.hours == report.hours.rounded() ? String(Int(report.hours))
        : String(format: "%.1f", locale: DiskLanguage.locale, report.hours)
    let length = report.hours < 1 ? dm("\(Int((report.hours * 60).rounded())) Minuten") : dm("\(span) Stunden")
    out.append((recent ? dm("Letzte \(length) (\(clock(report.from)) bis \(clock(report.to)))")
                       : dm("Zeitraum \(clock(report.from, day: true)) bis \(clock(report.to))"))
               + dm(": freier Platz \(format(report.change, signed: true))"))
    if report.incidents.isEmpty {
        out.append(dm("  Kein Einbruch ab 1 GB in diesem Zeitraum."))
        if let last = report.lastIncident {
            out.append(dm("  Letzter Einbruch davor: \(clock(last.from, day: true)) bis \(clock(last.to)), −\(format(last.drop)). Details: diagnose --von \(last.from) --bis \(last.to)"))
        }
    }
    out += lines(for: report.diagnosis)
    for (incident, detail) in zip(report.incidents.suffix(3), report.incidentDetails) {
        out.append("")
        out.append(dm("Einbruch \(clock(incident.from)) bis \(clock(incident.to)): −\(format(incident.drop))")
                   + (incident.gap ? dm(" (während einer Messlücke)") : "") + (incident.ongoing ? dm(" (läuft noch)") : ""))
        out += lines(for: detail, limit: 5)
    }
    out.append("")
    if report.measures.isEmpty {
        out.append(dm("Maßnahmen: keine Empfehlung über 200 MB. Die App berechnet sie nach dem nächsten Vollscan."))
    } else {
        out.append(dm("Die drei größten Hebel") + (report.adviceAt.map { dm(" (Belege von \(clock($0)))") } ?? "") + ":")
        for (index, item) in report.measures.enumerated() {
            out.append(dm("  \(index + 1). \(item.title): \(format(item.bytes)) belegt, \(describe(item.estimate, bytes: item.bytes)) [\(DiskLanguage.lookup(item.verdict))]"))
            out.append(dm("     Schritt: \(item.step)"))
            for member in item.members.prefix(3) {
                out.append("     \(format(member.bytes))  \(member.path)" + (member.verdict == "geschützt" ? dm("  (geschützt: \(member.reasons.first ?? ""))") : ""))
            }
            if item.members.count > 3 { out.append(dm("     … weitere Pfade in der App oder mit: empfehlungen")) }
        }
    }
    for note in report.adviceNotes { out.append(dm("  Hinweis: \(note)")) }
    out.append("")
    let fresh = report.freshness
    var parts: [String] = []
    parts.append(fresh.pulseAge.map { dm("letzter Messpunkt vor \($0) s") + (fresh.measuring ? dm(" (App misst)") : dm(" (App misst nicht)")) } ?? dm("keine Messpunkte"))
    if let at = fresh.scanAt, let age = fresh.scanAge {
        let status = fresh.scanComplete ? (fresh.skipped.isEmpty ? dm("vollständig") : dm("mit Auslassungen abgeschlossen")) : dm("unvollständig")
        parts.append(dm("Vollscan \(clock(at)), vor \(age / 60) min, \(fresh.scanSeconds ?? 0) s, \(status)"))
    } else {
        parts.append(dm("kein Vollscan"))
    }
    parts.append(dm("\(fresh.denied) Pfade nicht lesbar"))
    if !fresh.blocked.isEmpty { parts.append(dm("blockiert: \(fresh.blocked.joined(separator: ", "))")) }
    if let access = fresh.fullDiskAccess { parts.append(access ? dm("Festplattenvollzugriff aktiv") : dm("Festplattenvollzugriff fehlt")) }
    if fresh.gapSeconds > 0 { parts.append(dm("\(fresh.gapSeconds / 60) min Messlücke in den letzten 2 Stunden")) }
    if let from = fresh.historyFrom { parts.append(dm("Verlauf seit \(clock(from, day: true)), \(fresh.scans) Scans, \(format(fresh.archiveBytes))")) }
    out.append(dm("Messung: ") + parts.joined(separator: " · "))
    for item in fresh.skipped {
        out.append(dm("  Bewusst ausgelassen \(item.path) · \(item.reason)"))
    }
    for item in fresh.accessChanged.prefix(3) {
        out.append(dm("  Zugriff seit dem vorletzten Scan geändert: \(item.path) \(item.change)\(item.bytes.map { " (\(format($0)))" } ?? "")"))
    }
    print(out.joined(separator: "\n"))
}

private struct MarkResult: Codable {
    var name: String
    var from: Int
    var to: Int
    var freeBefore: Int64
    var freeAfter: Int64
    var freeChange: Int64
    var roots: [Root]
    var processes: [ProcessShare]
    var measuring: Bool

    struct Root: Codable {
        var path: String
        var before: Int64
        var after: Int64
        var change: Int64
        var partial: Bool
        var changes: [Change]
    }
}

private func asScan(_ root: MarkRoot, at: Int) -> Scan {
    Scan(from: at, at: at, day: 0, visible: root.bytes, newBytes: 0, files: 0, directories: 0, deniedCount: 0,
         vanished: 0, denied: [], entries: root.entries, groups: [], root: root.path)
}

private func compareMark(_ mark: Mark, archive: Archive) -> MarkResult {
    let now = epoch()
    let after = measure(paths: mark.roots.map(\.path))
    let free = capacity(at: scanRoot)?.free ?? mark.free
    let roots = zip(mark.roots, after).map { before, current -> MarkResult.Root in
        let changes = compare(after: asScan(current, at: now), before: asScan(before, at: mark.at), under: before.path).changes
        return MarkResult.Root(path: before.path, before: before.bytes, after: current.bytes,
                               change: current.bytes - before.bytes, partial: before.partial || current.partial,
                               changes: Array(changes.filter { $0.path != before.path }.prefix(10)))
    }
    let pulses = archive.pulses()
    let seen = diagnose(from: mark.at, to: now, archive: archive, pulses: pulses, probes: [])
    return MarkResult(name: mark.name, from: mark.at, to: now, freeBefore: mark.free, freeAfter: free,
                      freeChange: free - mark.free, roots: roots, processes: Array(seen.processes.prefix(6)),
                      measuring: archive.owner() != nil)
}

private func printMark(_ result: MarkResult) {
    var out = [dm("Marke „\(result.name)“ von \(clock(result.from, day: true)), vor \(max(0, result.to - result.from) / 60) min \((result.to - result.from) % 60) s")]
    out.append(dm("Freier Platz: \(format(result.freeChange, signed: true)) (\(format(result.freeBefore)) → \(format(result.freeAfter)))"))
    for root in result.roots {
        out.append(dm("\(root.path): \(format(root.change, signed: true)) belegte Blöcke (\(format(root.before)) → \(format(root.after)))")
                   + (root.partial ? dm(" – unvollständig gemessen, Untergrenze") : ""))
        for change in root.changes {
            out.append("  \(change.approx ? "≈" : "")\(format(change.amount, signed: true))  \(change.path)"
                       + (change.logical.map { dm("  (Sparse-Datei, \(format($0)) adressiert)") } ?? ""))
        }
    }
    if result.roots.isEmpty { out.append(dm("Keine Pfade markiert. Mit „marke NAME PFAD“ misst DiskMoth auch die Ordner.")) }
    if result.measuring {
        if !result.processes.isEmpty { out.append(dm("Prozess-I/O seit der Marke (geschriebene Bytes, mit Überschreibungen):")) }
        for share in result.processes {
            out.append("  \(format(Int64(clamping: share.written)))  \(share.app.isEmpty || share.app == share.process ? share.process : share.app + " · " + share.process)")
        }
    } else {
        out.append(dm("Die App misst gerade nicht. Prozess-I/O fehlt für diesen Zeitraum."))
    }
    print(out.joined(separator: "\n"))
}

private let usage = DiskLanguage.german ? """
DiskMoth – Diagnose im Terminal

  diagnose [--json] [--stunden N] [--von ZEIT --bis ZEIT] [--frisch]
      Freier Platz, Abstand zu einem optionalen Ziel und Veränderung im Zeitraum (1 Sekunde bis 8760 Stunden, standardmäßig 2 Stunden),
      gewachsene Pfade, Prozesse mit Belastbarkeit der Zuordnung, die drei größten Hebel,
      Alter und Vollständigkeit der Messungen. Liest nur. ZEIT: HH:MM, 2026-11-22T09:30 oder Unixzeit.
  agent capabilities|status|policy|refresh --json
  agent health [--at UNIX | --days 1…30] --json
  agent mission [--from UNIX --to UNIX] [--project NAME] [--id SPUR] --json
  agent inbox [--project NAME] [--session ID] --json
  agent cleanup [--target-gb GB] [--fresh] [--limit 1…10] --json
  agent quality [--fresh] [--limit 1…10] --json
  agent learning [--project NAME] [--kind TYP] [--limit N] [--page TOKEN] --json
  agent providers [--kind ANBIETER | --id ID [--refresh --request-id AUFTRAG]] --json
  agent clones [--project NAME | --id PAKET] [--limit N] [--page TOKEN] --json
      Gleiche Dateien, die sich ohne Löschen Blöcke teilen können. Bestätigung nur im Dialog der App.
  agent stacks [--id STAPEL|PAKET] [--limit N] [--page TOKEN] --json
      Ordner, in denen sich Pakete ansammeln. Mit --id die einzelnen Pakete und Beweise.
  agent simulators --json
      Simulatoren mit eigenem Platz und Apps. Zurücksetzen geht nur im Dialog der App.
  agent stack dialog --id PAKET|STAPEL --json
      Legt ein geprüftes Paket in der App vor, bei Zwischenständen von Codex den Stapel. Nur ein Klick dort öffnet den Dialog.
  agent reuse capture --session S --architecture ARCH --toolchain VERSION --revision N --request-id ID --json
  agent reuse acquire --session S --artifact A --generation G --revision N --request-id ID --json
  agent reuse release --session S --lease L --revision N --request-id ID --json
  agent preflight [--project NAME --task TYP --variant NAME | --session S] --json
  agent changes --since CURSOR [--limit N] [--page TOKEN] --json
  agent leftovers [--days N] [--state all|review|recent|protected|selection|mixed] [--project NAME]
                  [--kind TYP] [--worktree NAME] [--path PFAD [--compare] [--inspect-config]]
                  [--focus new|changed|unknown|shared|failed|similar|superseded|temporary|missing-inputs|versions|unmatched|sampled|concurrent]
                  [--limit N] [--page TOKEN] --json
  agent candidates [--project NAME] [--kind TYP] [--worktree NAME] [--limit N] [--page TOKEN] --json
  agent explain --path PFAD | agent check --path PFAD [--path PFAD …] --json
  agent prepare --snapshot ID --request-id ID (--candidate ID … | --project NAME --kind TYP [--worktree NAME]) --json
  agent job|plan|dialog|result --id ID --json
  agent session start --client codex|claude --root PFAD --task TYP --request-id ID [--variant NAME] --json
      Besitznachweis an private Pipe auf fd 3. Für heartbeat, finish und register als erste Zeile über stdin senden.
  agent session heartbeat --id S | session finish --id S --outcome succeeded|failed|cancelled
  agent register --session S (--path PFAD --kind TYP --purpose ZWECK --retain FRIST | --batch)
      Bei --batch folgt auf den Besitznachweis eine JSON-Liste mit bis zu 100 Einträgen.
  agent investigate --from UNIX --to UNIX [--fresh --project NAME] --json
  agent duplicates --project NAME [--refresh [--budget-mib 1…8192] [--resume TOKEN]] --json
  agent cancel --id JOB --json
  agent outcomes --project NAME --kind TYP --json
  agent forecast --project NAME --task TYP --variant NAME --json
  agent prevent --project NAME [--inspect-config] --json
  agent sessions [--project NAME] | runs [--project NAME] [--since 24h] | run --id R | summary --session S
  messen [--wait 1…300] --client codex|claude --task TYP [--variant NAME] [--pfad PFAD …] [--json] -- BEFEHL …
  mcp                 Lokaler MCP-Server über stdin und stdout
  assistent [--json] [--frisch] [--top]
      --top zeigt je Liste bis zu fünf Einträge. Die Größe der Projektdateien zeigt den belegten Platz. Wie viel davon frei wird, ist offen. Du kannst eigene Dateien auch ohne Löschdialog jetzt nach den Projektregeln prüfen.
      --frisch prüft die Belege zum letzten Vollscan erneut.
      Aktueller freier Platz, zuletzt gemessener Zuwachs und Kandidaten zur Löschprüfung. Liest nur.
  projekte [--stunden 6|24|168] [--projekt NAME] [--json] [--frisch]
      Zeigt Projektgrößen, Zuwachs und Worktrees bis zum letzten Scan. Standard sind 24 Stunden.
      --frisch prüft die Belege erneut. Der Befehl liest nur.
  loeschpruefung [--json] PFAD [PFAD …]
      Prüft die exakten Ordner gemeinsam für den Löschdialog. Liest nur und löscht keine Dateien.
  empfehlungen [--json]
      Alle Maßnahmen mit Pfad, Größe, Grund, nächstem Schritt und Folgen.
  marke NAME [PFAD …]
      Merkt freien Platz und die Größe der Pfade, zum Beispiel vor einem Build.
  vergleich NAME [--json]
      Zeigt die Differenz seit der Marke: freier Platz, Pfade, Prozess-I/O.
  messen [--wait 1…300] [--pfad PFAD] -- BEFEHL …
      Führt den Befehl aus und zeigt danach die Differenz. Ohne --pfad gilt der aktuelle Ordner.
  erfassen
      Führt einen Vollscan aus und legt ihn im Verlauf ab. Nur wenn die App nicht läuft.
""" : """
DiskMoth — terminal diagnostics

  diagnose [--json] [--stunden N] [--von TIME --bis TIME] [--frisch]
  agent capabilities|status|policy|refresh --json
  agent health [--at UNIX | --days 1…30] --json
  agent mission [--from UNIX --to UNIX] [--project NAME] [--id TRACE] --json
  agent inbox [--project NAME] [--session ID] --json
  agent cleanup [--target-gb GB] [--fresh] [--limit 1…10] --json
  agent quality [--fresh] [--limit 1…10] --json
  agent learning [--project NAME] [--kind TYPE] [--limit N] [--page TOKEN] --json
  agent providers [--kind PROVIDER | --id ID [--refresh --request-id REQUEST]] --json
  agent clones [--project NAME | --id PACKAGE] [--limit N] [--page TOKEN] --json
  agent stacks [--id STACK|PACKAGE] [--limit N] [--page TOKEN] --json
  agent simulators --json
  agent stack dialog --id PACKAGE|STACK --json
  agent reuse capture --session S --architecture ARCH --toolchain VERSION --revision N --request-id ID --json
  agent reuse acquire --session S --artifact A --generation G --revision N --request-id ID --json
  agent reuse release --session S --lease L --revision N --request-id ID --json
  agent preflight [--project NAME --task TYPE --variant NAME | --session S] --json
  agent changes --since CURSOR [--limit N] [--page TOKEN] --json
  agent leftovers [--days N] [--state all|review|recent|protected|selection|mixed] [--project NAME]
  agent candidates [--project NAME] [--kind TYPE] [--worktree NAME] [--limit N] [--page TOKEN] --json
  agent explain --path PATH | agent check --path PATH [--path PATH …] --json
  agent prepare --snapshot ID --request-id ID (--candidate ID … | --project NAME --kind TYPE [--worktree NAME]) --json
  agent job|plan|dialog|result --id ID --json
  agent session start --client codex|claude --root PATH --task TYPE --request-id ID [--variant NAME] --json
  agent session heartbeat --id S | session finish --id S --outcome succeeded|failed|cancelled
  agent register --session S (--path PATH --kind TYPE --purpose PURPOSE --retain RETENTION | --batch)
  agent investigate --from UNIX --to UNIX [--fresh --project NAME] --json
  agent duplicates --project NAME [--refresh [--budget-mib 1…8192] [--resume TOKEN]] --json
  agent cancel --id JOB --json
  agent outcomes --project NAME --kind TYPE --json
  agent forecast --project NAME --task TYPE --variant NAME --json
  agent prevent --project NAME [--inspect-config] --json
  agent sessions [--project NAME] | runs [--project NAME] [--since 24h] | run --id R | summary --session S
  messen [--wait 1…300] --client codex|claude --task TYPE [--variant NAME] [--pfad PATH …] [--json] -- COMMAND …
  mcp                 Local MCP server over stdin and stdout
  assistent [--json] [--frisch] [--top]
      --top shows up to five entries per list. Project file sizes show the space occupied. How much you can free up is uncertain. You can check your own files now under the project rules, even without a deletion dialog.
  projekte [--stunden 6|24|168] [--projekt NAME] [--json] [--frisch]
  loeschpruefung [--json] PATH [PATH …]
  empfehlungen [--json]
  marke NAME [PATH …]
  vergleich NAME [--json]
  messen [--wait 1…300] [--pfad PATH] -- COMMAND …
  erfassen

Commands and options are stable in both languages.
  diagnose         Free space, growth, writes, estimates and scan coverage.
                   TIME accepts HH:MM, 2026-11-22T09:30 or Unix seconds.
  assistent        Brief read-only assessment. --frisch rechecks evidence.
  projekte         Projects and worktrees. --stunden accepts 6, 24 or 168.
  loeschpruefung   Check absolute paths together. Never deletes files.
  empfehlungen     Suggestions, consequences and next steps.
  marke / vergleich   Save a baseline or compare it with the current state.
  messen           Run a command and report changes. Defaults to this folder.
  erfassen         Save a full scan while the app is closed.
  agent            Local automation. Destructive actions require confirmation in the app.
                   Session start writes proof to fd 3. Supply it on the first
                   stdin line for heartbeat, finish or register. A batch then
                   takes a JSON array with up to 100 entries.
"""

func runCommandLine(_ args: [String]) -> Bool {
    guard args.count >= 2 else { return false }
    let command = args[1]
    let arguments = Array(args.dropFirst(2))
    if command == "agent" { agentCLI(arguments) }
    if command == "mcp" {
        guard arguments.isEmpty else { fail(dm("Verwendung: mcp")) }
        MCPServer().serve()
        return true
    }
    // AppKit launch arguments are distinct from terminal commands.
    if command == "--background" || command == "--skript" || command.hasPrefix("-psn_") {
        var launch = Array(args.dropFirst())[...]
        while let flag = launch.popFirst() {
            if flag == "--background" || flag.range(of: #"^-psn_[0-9]+_[0-9]+$"#, options: .regularExpression) != nil { continue }
            if flag == "--skript", Archive.testLocation != nil,
               let script = launch.popFirst(), !script.isEmpty { continue }
            fail(dm("Unbekanntes oder unvollständiges Startargument „\(flag)“."))
        }
        return false
    }

    var options: Set<String> = []
    switch command {
    case "diagnose", "--status": options = ["--json", "--frisch", "--stunden", "--von", "--bis"]
    case "messen": options = ["--json", "--wait", "--pfad", "--client", "--task", "--variant"]
    case "assistent": options = ["--json", "--frisch", "--top"]
    case "projekte": options = ["--json", "--frisch", "--stunden", "--projekt"]
    case "loeschpruefung": options = ["--json","--compare"]
    case "empfehlungen", "marke", "vergleich": options = ["--json"]
    case "erfassen", "--scan", "--system", "hilfe", "--help", "-h", "help": break
    default: fail(dm("Unbekannter Befehl „\(command)“. Mit „hilfe“ siehst du die Befehle."))
    }

    let split = command == "messen" ? arguments.firstIndex(of: "--") : nil
    let child = split.map { Array(arguments.dropFirst($0 + 1)) } ?? []
    var input = arguments.prefix(split ?? arguments.count)
    var rest: [String] = []
    var values: [String: [String]] = [:]
    while let argument = input.popFirst() {
        guard !argument.isEmpty else { fail(dm("Leeres Argument für „\(command)“. Siehe „hilfe“.")) }
        guard argument.hasPrefix("-") else { rest.append(argument); continue }
        guard options.contains(argument) else { fail(dm("Unbekannte Option „\(argument)“ für „\(command)“.")) }
        guard argument == "--pfad" || values[argument] == nil else { fail(dm("Option „\(argument)“ ist doppelt angegeben.")) }
        if ["--json", "--frisch", "--compare", "--top"].contains(argument) {
            values[argument] = []
        } else {
            guard let value = input.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                fail(dm("Für „\(argument)“ fehlt ein Wert."))
            }
            values[argument, default: []].append(value)
        }
    }
    let json = values["--json"] != nil
    switch command {
    case "loeschpruefung":
        guard !rest.isEmpty, rest.allSatisfy({ $0.hasPrefix("/") }) else { fail(dm("Absolute Pfade erforderlich.")) }
    case "vergleich":
        guard rest.count == 1 else { fail(dm("„\(command)“ erwartet genau ein Argument. Siehe „hilfe“.")) }
    case "marke":
        guard !rest.isEmpty else { fail(dm("Name fehlt. Verwende „marke NAME [PFAD …]“.")) }
    case "--scan":
        guard rest.count <= 1 else { fail(dm("„--scan“ erwartet höchstens einen Pfad.")) }
    default:
        guard rest.isEmpty else { fail(dm("Unerwartetes Argument „\(rest[0])“ für „\(command)“.")) }
    }
    func open(create: Bool = false) -> Archive {
        guard let archive = try? Archive(create: create), create || FileManager.default.fileExists(atPath: archive.folder.path) else {
            fail(dm("Kein Messverlauf unter \(Archive.location().path). Starte DiskMoth einmal, damit sie misst."))
        }
        return archive
    }

    switch command {
    case "diagnose", "--status":
        let now = epoch()
        let fresh = values["--frisch"] != nil
        guard let hours = Double(values["--stunden"]?.first ?? "2"), hours.isFinite,
              hours * 3_600 >= 1, hours <= 8_760 else {
            fail(dm("„--stunden“ erwartet eine Zahl zwischen 1 Sekunde (1/3600 Stunde) und 8760 Stunden."))
        }
        var from = now - Int(hours * 3_600)
        var to = now
        if let text = values["--von"]?.first {
            guard let at = parseTime(text, now: now) else { fail(dm("Zeit nicht lesbar: \(text)")) }
            from = at
        }
        if let text = values["--bis"]?.first {
            guard let at = parseTime(text, now: now) else { fail(dm("Zeit nicht lesbar: \(text)")) }
            to = at
        }
        guard to > from else { fail(dm("Der Zeitraum ist leer: --von muss vor --bis liegen.")) }
        let report = buildReport(archive: open(), from: from, to: to, now: now, fresh: fresh)
        if json || command == "--status" { emit(report) } else { printReport(report) }
    case "projekte":
        guard let hours = Int(values["--stunden"]?.first ?? "24"), [6, 24, 168].contains(hours) else {
            fail(dm("Für „projekte --stunden“ sind 6, 24 oder 168 möglich."))
        }
        let archive = open()
        let name = values["--projekt"]?.first
        guard var report = ProjectReport.read(archive, hours: hours) else { fail(dm("Noch kein lesbarer Vollscan im Verlauf.")) }
        if let name {
            report.rows.removeAll { $0.project != name }
            if report.rows.isEmpty { fail(dm("Projekt „\(name)“ im Zeitraum nicht gefunden.")) }
        }
        let names = Set(report.rows.map(\.project))
        let now = epoch()
        let settings = archive.settings()
        let free = capacity(at: scanRoot)?.free
        let evidence: Advice?
        if values["--frisch"] != nil, let scan = archive.scan(report.to), let free {
            evidence = Adviser().advise(scan: scan, target: settings.target, free: free)
        } else {
            evidence = archive.advice(free:free,includeProposal:false).flatMap { $0.current(for: report.to, at: now) ? $0 : nil }
        }
        var plan: CleanupPlan?
        if let evidence {
            plan = evidence.proposal(in:archive,settings:settings,free:free,actions:archive.actions(),now:now).1
            report.options = plan?.options.filter { names.contains(ProjectRoot($0.path)?.name ?? "") }
            report.protected = (evidence.measures + evidence.protected).flatMap(\.members).filter {
                $0.verdict == "geschützt" && names.contains(ProjectRoot($0.path)?.name ?? "")
            }
            report.evidenceAt = evidence.at
        }
        if json { emit(report) } else { printProjects(report, project: name, cleanup: plan) }
    case "assistent":
        guard rest.isEmpty else { fail(dm("Verwendung: assistent [--json]")) }
        if values["--top"] != nil {
            let view = StorageView(open(),now:epoch(),free:capacity(at:scanRoot)?.free,
                                   fresh:values["--frisch"] != nil)
            let top = view.residues().map { ProjectPriorities(report:$0,policy:view.protection,db:view.database,scan:view.scan) }
            let options = Array((view.cleanup?.options ?? []).filter(\.suggested)
                .sorted { ($0.privateBytes ?? 0) > ($1.privateBytes ?? 0) }.prefix(5))
            if json { emit(QuickReview(free:view.free,scope:AgentScope.note,dialog:options.map(QuickReview.Item.init),priorities:top)) }
            else {
                print(AgentScope.note)
                for option in options { print("\(option.path) · \(option.label)") }
                if let top {
                    print(top.title)
                    print(top.note)
                    for option in top.items { print("\(format(option.allocatedBytes)) · \(option.path) · \(option.next)") }
                }
            }
            return true
        }
        let report = agentReport(archive: open(), fresh: values["--frisch"] != nil)
        if json { emit(report) } else { printAgentReport(report) }
    case "loeschpruefung":
        let archive = open()
        let view = StorageView(archive,now:epoch(),free:capacity(at:scanRoot)?.free)
        guard view.scan != nil else { fail(dm("Noch kein Vollscan im Verlauf.")) }
        let compare = values["--compare"] != nil
        guard !compare || (rest.count == 1 && json && validAgentPath(rest[0])) else { fail(AgentError.invalid.message) }
        let checks = view.dialogChecks(rest,adviser:Adviser(),compare:compare)
        if json {
            if checks.count == 1 { emit(checks[0]) } else { emit(checks) }
            break
        }
        for check in checks {
            if check.ownerReview != nil {
                print(check.path)
                if let hint = check.dialogHint { print("  " + hint) }
                continue
            }
            print(check.eligibleForDialog ? dm("Für den Löschdialog geeignet") : (["no_rule","not_indexed","file_only"].contains(check.dialogStatus ?? "") ? dm("Kein passender Löschdialog") : dm("Pfad stehen lassen und prüfen")))
            print(check.path)
            if let hint = check.dialogHint, check.dialogStatus != "protected" { print("  " + hint) }
            else { for reason in check.reasons { print("  " + reason) } }
            if check.eligibleForDialog { print(dm("Wähle den exakten Pfad in DiskMoth und bestätige ihn dort.")) }
        }
    case "empfehlungen":
        let archive = open()
        guard let scan = archive.latest() else { fail(dm("Noch kein Vollscan im Verlauf.")) }
        guard let free = capacity(at: scanRoot)?.free else { fail(dm("Freier Platz ließ sich nicht lesen.")) }
        let advice = Adviser().advise(scan: scan, target: archive.settings().target, free: free)
        if json { emit(advice); break }
        print(capacityLine(free:free,target:advice.target,missing:advice.missing) + dm(" · Messung am \(clock(scan.at, day: true))"))
        for item in advice.measures + advice.protected {
            print("\n\(item.title) [\(DiskLanguage.lookup(item.verdict))]")
            print(dm("  Belegt: \(format(item.bytes))") + (item.protectedBytes > 0 ? dm(" (dazu \(format(item.protectedBytes)) geschützt)") : "") + " · \(describe(item.estimate, bytes: item.bytes))")
            print(dm("  Grund: \(item.reason)"))
            for line in item.evidence { print(dm("  Beleg: \(line)")) }
            print(dm("  Schritt: \(item.step)"))
            for (index, line) in item.how.enumerated() { print("    \(index + 1). \(line)") }
            print(dm("  Folgen: \(item.consequences)"))
            print(dm("  Grundlage der Schätzung: \(item.estimate.basis)"))
            for member in item.members.prefix(12) {
                print("  \(format(member.bytes))  \(member.path)  [\(DiskLanguage.lookup(member.verdict))]" + (member.label.map { " \($0)" } ?? ""))
                for reason in member.reasons { print("      \(reason)") }
                if let command = member.command { print(dm("      Befehl: \(command)")) }
            }
            if item.members.count > 12 { print(dm("  … und \(item.members.count - 12) weitere Pfade")) }
        }
        for note in advice.notes { print(dm("\nHinweis: \(note)")) }
    case "marke":
        guard let name = rest.first else { fail(dm("Name fehlt: marke NAME [PFAD …]")) }
        let archive = open(create: true)
        let paths = rest.dropFirst().map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        guard let free = capacity(at: scanRoot)?.free else { fail(dm("Freier Platz ließ sich nicht lesen.")) }
        let mark = Mark(name: name, at: epoch(), free: free, roots: measure(paths: paths))
        do { try archive.save(mark) } catch { fail(dm("Marke nicht gespeichert: \(error.localizedDescription)")) }
        if json { emit(mark.roots.map { ["path": $0.path, "bytes": String($0.bytes)] }) }
        else {
            print(dm("Marke „\(name)“ gesetzt: \(format(free)) frei."))
            for root in mark.roots { print("  \(format(root.bytes))  \(root.path)") }
            print(dm("Danach: vergleich \(name)"))
        }
    case "vergleich":
        guard let name = rest.first else { fail(dm("Name fehlt: vergleich NAME")) }
        let archive = open()
        guard let mark = archive.mark(name) else { fail(dm("Keine Marke „\(name)“. Setze sie mit: marke \(name) [PFAD …]")) }
        let result = compareMark(mark, archive: archive)
        if json { emit(result) } else { printMark(result) }
    case "messen":
        var paths = (values["--pfad"] ?? []).map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        guard !child.isEmpty else { fail(dm("Befehl fehlt: messen [--pfad PFAD] -- BEFEHL …")) }
        if paths.isEmpty { paths = [FileManager.default.currentDirectoryPath] }
        if let raw = values["--wait"]?.first {
            guard let seconds = Int(raw), (1...300).contains(seconds) else { fail(dm("Bitte gib für --wait eine ganze Zahl zwischen 1 und 300 Sekunden an.")) }
            let result = HealthReport.delay(seconds:seconds,folder:Archive.location())
            if result != .ready {
                let info = result == .timeout ? dm("Die Wartezeit ist abgelaufen. Der Auftrag startet jetzt.") : dm("DiskMoth hat keine aktuelle Messung. Der Auftrag startet ohne Lastprüfung.")
                try? FileHandle.standardError.write(contentsOf:Data((info + "\n").utf8))
            }
        }
        if values["--client"] != nil || values["--task"] != nil || values["--variant"] != nil {
            // standardizedFileURL shortens existing /private/tmp paths to /tmp,
            // which would no longer match the physical test boundary.
            paths = (values["--pfad"] ?? ["."]).map { raw in
                let full = raw.hasPrefix("/") ? raw : FileManager.default.currentDirectoryPath + "/" + raw
                return "/" + full.split(separator:"/").filter { $0 != "." }.joined(separator:"/")
            }
            guard let client = values["--client"]?.first, let task = values["--task"]?.first,
                  let root = ProjectRoot(readablePath(paths[0]))?.path,
                  !(values["--pfad"] ?? []).contains(where: { $0.split(separator:"/").contains("..") }) else {
                fail(dm("Für die Messung --client und --task sowie einen Projektpfad angeben."))
            }
            let request = AgentRequest(requestID:randomID("m_"),client:client,root:root,task:task,variant:values["--variant"]?.first)
            do { exit(try StorageService(archive:open(create:true)).instrument(child,args:request,paths:paths,json:json)) }
            catch { fail((error as? AgentError)?.message ?? dm("Die Messung ließ sich nicht starten.")) }
        }
        let archive = open(create: true)
        guard let free = capacity(at: scanRoot)?.free else { fail(dm("Freier Platz ließ sich nicht lesen.")) }
        let mark = Mark(name: "messen", at: epoch(), free: free, roots: measure(paths: paths))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = child
        if json { process.standardOutput = FileHandle.standardError }
        do { try process.run() } catch { fail(dm("Befehl ließ sich nicht starten: \(error.localizedDescription)")) }
        process.waitUntilExit()
        let result = compareMark(mark, archive: archive)
        if json { emit(result) } else { printMark(result) }
        exit(process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus)
    case "erfassen":
        let archive = open(create: true)
        if let pid = archive.owner() { fail(dm("Die App misst bereits in diesen Verlauf (PID \(pid)). Nutze dort „Jetzt messen“.")) }
        do {
            let options = scanOptions(archive: archive)
            var scan = try inventory(options)
            Inspection.complete(&scan,archive:archive)
            if scanRoot == dataRoot { scan.system = readSystem() }
            var stamp: String?
            if try !archive.save(scan,didStore:{ stamp = $0 }) {
                fputs(dm("Messung gespeichert. Projektbestand konnte nicht gespeichert werden.\n"),stderr)
            }
            rememberBlocked(scan, archive: archive, retry: options.retry)
            var pulses = archive.pulses()
            if let free = scan.free { pulses.append(Pulse(at: scan.at, free: free, elapsed: nil, writers: [])) }
            try archive.save(pulses)
            do { try archive.save(Adviser().evaluate(scan:scan,target:archive.settings().target,free:scan.free ?? 0)) }
            catch { fputs(dm("Scan gespeichert. Belege konnten nicht gespeichert werden. Erneut prüfen.\n"),stderr) }
            // Same comparison as in the app, so a first answer from the terminal is complete.
            if let db = try? AgentStore(archive.folder,write:true) {
                let twins = try? TwinIndexer(db:db,archive:archive,scan:scan,deadline:Date().addingTimeInterval(900),cancelled:{ false }).build(scanAt:scan.at)
                if let twins { try archive.save(twins) }
                else { fputs(dm("Der Vergleich gleicher Dateien ist offen. Der nächste Vollscan holt ihn nach.\n"),stderr) }
            }
            if let stamp, let index = StackIndex.build(scan,archive:archive,previous:archive.stacks(),expectedStamp:stamp), StackEvidence.current(index,in:archive) {
                try archive.save(index)
                let until = Date().addingTimeInterval(300), silent = StackRules.read(archive).silent
                var sizes = [String:OwnSize]()
                for stack in index.stacks where !silent.contains(stack.id) && Date() < until {
                    sizes[stack.id] = try? OwnSize.read(stack,cancelled:{ Date() > until })
                }
                try archive.save(sizes)
                let checks = index.stacks.filter { !silent.contains($0.id) }.flatMap { stack -> [StackCheck] in
                    let list = Date() < until ? try? StackDesk.judge(stack,archive:archive,cancelled:{ Date() > until }):nil
                    return (list ?? [:]).sorted { $0.key < $1.key }.map(\.value)
                }
                if StackEvidence.current(index,in:archive), archive.stacks()?.generation == index.generation {
                    try archive.save(StackChecks(scanAt:scan.at,items:checks,generation:index.generation))
                }
            }
            SimDesk(archive) { _ in }.complete()
            print(dm("Vollscan \(clock(scan.at, day: true)): \(format(scan.visible)) belegt in \(scan.files) Dateien, \(scan.at - scan.from) s, \(scan.accessDeniedCount) Pfade nicht lesbar\(scan.incomplete ? dm(", unvollständig") : "")."))
            for item in scan.skipped {
                print(dm("  Bewusst ausgelassen \(item.path) · \(item.reason)"))
            }
        } catch {
            fail(dm("Scan abgebrochen: \(error.localizedDescription)"))
        }
    case "--scan":
        do {
            var options = ScanOptions(root: rest.first ?? dataRoot)
            if let stall = Double(ProcessInfo.processInfo.environment["DISKMOTH_GEDULD"] ?? "") { options.stall = stall }
            var result = try inventory(options)
            if result.entries.contains(where: { $0.path == "/Users" }) { result.system = readSystem() }
            FileHandle.standardOutput.write(try JSONEncoder().encode(result))
        } catch {
            fail("\(error.localizedDescription)")
        }
    case "--system":
        FileHandle.standardOutput.write((try? JSONEncoder().encode(readSystem())) ?? Data())
    case "hilfe", "--help", "-h", "help":
        print(usage)
    default: fail(dm("Unbekannter Befehl „\(command)“."))
    }
    return true
}
