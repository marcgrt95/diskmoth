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
    for pattern in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "dd.MM. HH:mm"] {
        formatter.dateFormat = pattern
        formatter.defaultDate = Date(timeIntervalSince1970: TimeInterval(now))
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
        return "Freigabe offen" + (estimate.high.map { ", höchstens \(format($0))" } ?? "")
    }
    if let low = estimate.low, let high = estimate.high, high - low > max(high / 20, 64 * mib) {
        return "Freigabe \(format(low)) bis \(format(high))"
    }
    return "Freigabe etwa \(format(estimate.low ?? estimate.high ?? bytes))"
}

private func lines(for diagnosis: Diagnosis, indent: String = "  ", limit: Int = 8) -> [String] {
    var out: [String] = []
    if let from = diagnosis.scanFrom, let to = diagnosis.scanTo {
        out.append("\(indent)Gewachsene Pfade (Vollscans \(clock(from)) → \(clock(to)), Nettozuwachs belegter Blöcke \(format(diagnosis.growth, signed: true))):")
    } else if !diagnosis.changes.isEmpty {
        out.append("\(indent)Gewachsene Pfade (nur Nachmessungen):")
    }
    for change in diagnosis.changes.prefix(limit) {
        var line = "\(indent)  \(change.approx ? "≈" : "")\(format(change.amount, signed: true))  \(change.path)"
        if change.source == "probe" { line += "  (Nachmessung \(clock(change.seenAt ?? diagnosis.to))\(change.gone ? ", inzwischen gelöscht" : ""))" }
        if let logical = change.logical { line += "  (Sparse-Datei, \(format(logical)) adressiert)" }
        if let link = change.links?.first { line += "  ← \(link.process), Zuordnung \(link.confidence)" }
        out.append(line)
        if let insight = change.insight {
            out.append("\(indent)    \(insight.typeName) · \(insight.verdict). \(insight.reason) \(insight.step)")
        }
    }
    if diagnosis.changes.isEmpty && diagnosis.scanFrom != nil { out.append("\(indent)  Kein Pfad wuchs um 16 MiB oder mehr.") }
    for volume in diagnosis.volumes where volume.role != "Data" {
        out.append("\(indent)Volume \(volume.name) (\(volume.role == "VM" ? "Swap" : volume.role)): \(format(volume.amount, signed: true))")
    }
    if !diagnosis.processes.isEmpty {
        out.append("\(indent)Prozess-I/O (geschriebene Bytes, mit Überschreibungen, \(format(Int64(clamping: diagnosis.written))) gesamt):")
        for share in diagnosis.processes.prefix(limit > 5 ? 6 : 3) {
            let name = share.app.isEmpty || share.app == share.process ? share.process : share.app + " · " + share.process
            out.append("\(indent)  \(format(Int64(clamping: share.written)))  \(name)  [\(share.confidence)] \(share.basis)")
        }
    }
    if let open = diagnosis.open {
        out.append("\(indent)Offen: \(format(open, signed: true)) · Belastbarkeit: \(diagnosis.quality)")
    } else {
        out.append("\(indent)Belastbarkeit: \(diagnosis.quality)")
    }
    for item in diagnosis.coverage.prefix(4) {
        out.append("\(indent)Zugriff: \(item.path) \(item.change == "lesbar" ? "erstmals lesbar" : item.change)\(item.bytes.map { ", \(format($0))" } ?? "") – kein Zuwachs")
    }
    for note in diagnosis.notes { out.append("\(indent)Hinweis: \(note)") }
    return out
}

func capacityLine(free: Int64?, total: Int64? = nil, target: Int64?, missing: Int64?) -> String {
    guard let free else { return "Freier Platz unbekannt" }
    let text = total.map { "\(format(free)) von \(format($0)) frei" } ?? "\(format(free)) frei"
    guard let target, let missing else { return text }
    return text + " · Ziel \(format(target)) · " + (missing > 0 ? "es fehlen \(format(missing))" : "Ziel erreicht")
}

private func printReport(_ report: Report) {
    var out: [String] = []
    out.append("DiskMoth · \(clock(report.at, day: true))")
    out.append(capacityLine(free:report.free,total:report.total,target:report.target,missing:report.missing))
    if let line = report.recovery.line { out.append(line) }
    out.append("")
    let recent = report.at - report.to < 120
    let span = report.hours == report.hours.rounded() ? String(Int(report.hours))
        : String(format: "%.1f", locale: Locale(identifier: "de_DE"), report.hours)
    let length = report.hours < 1 ? "\(Int((report.hours * 60).rounded())) Minuten" : "\(span) Stunden"
    out.append((recent ? "Letzte \(length) (\(clock(report.from)) bis \(clock(report.to)))"
                       : "Zeitraum \(clock(report.from, day: true)) bis \(clock(report.to))")
               + ": freier Platz \(format(report.change, signed: true))")
    if report.incidents.isEmpty {
        out.append("  Kein Einbruch ab 1 GB in diesem Zeitraum.")
        if let last = report.lastIncident {
            out.append("  Letzter Einbruch davor: \(clock(last.from, day: true)) bis \(clock(last.to)), −\(format(last.drop)). Details: diagnose --von \(last.from) --bis \(last.to)")
        }
    }
    out += lines(for: report.diagnosis)
    for (incident, detail) in zip(report.incidents.suffix(3), report.incidentDetails) {
        out.append("")
        out.append("Einbruch \(clock(incident.from)) bis \(clock(incident.to)): −\(format(incident.drop))"
                   + (incident.gap ? " (während einer Messlücke)" : "") + (incident.ongoing ? " (läuft noch)" : ""))
        out += lines(for: detail, limit: 5)
    }
    out.append("")
    if report.measures.isEmpty {
        out.append("Maßnahmen: keine Empfehlung über 200 MB. Die App berechnet sie nach dem nächsten Vollscan.")
    } else {
        out.append("Die drei größten Hebel" + (report.adviceAt.map { " (Belege von \(clock($0)))" } ?? "") + ":")
        for (index, item) in report.measures.enumerated() {
            out.append("  \(index + 1). \(item.title): \(format(item.bytes)) belegt, \(describe(item.estimate, bytes: item.bytes)) [\(item.verdict)]")
            out.append("     Schritt: \(item.step)")
            for member in item.members.prefix(3) {
                out.append("     \(format(member.bytes))  \(member.path)" + (member.verdict == "geschützt" ? "  (geschützt: \(member.reasons.first ?? ""))" : ""))
            }
            if item.members.count > 3 { out.append("     … weitere Pfade in der App oder mit: empfehlungen") }
        }
    }
    for note in report.adviceNotes { out.append("  Hinweis: \(note)") }
    out.append("")
    let fresh = report.freshness
    var parts: [String] = []
    parts.append(fresh.pulseAge.map { "letzter Messpunkt vor \($0) s" + (fresh.measuring ? " (App misst)" : " (App misst nicht)") } ?? "keine Messpunkte")
    if let at = fresh.scanAt, let age = fresh.scanAge {
        let status = fresh.scanComplete ? (fresh.skipped.isEmpty ? "vollständig" : "mit Auslassungen abgeschlossen") : "unvollständig"
        parts.append("Vollscan \(clock(at)), vor \(age / 60) min, \(fresh.scanSeconds ?? 0) s, \(status)")
    } else {
        parts.append("kein Vollscan")
    }
    parts.append("\(fresh.denied) Pfade nicht lesbar")
    if !fresh.blocked.isEmpty { parts.append("blockiert: \(fresh.blocked.joined(separator: ", "))") }
    if let access = fresh.fullDiskAccess { parts.append(access ? "Festplattenvollzugriff aktiv" : "Festplattenvollzugriff fehlt") }
    if fresh.gapSeconds > 0 { parts.append("\(fresh.gapSeconds / 60) min Messlücke in den letzten 2 Stunden") }
    if let from = fresh.historyFrom { parts.append("Verlauf seit \(clock(from, day: true)), \(fresh.scans) Scans, \(format(fresh.archiveBytes))") }
    out.append("Messung: " + parts.joined(separator: " · "))
    for item in fresh.skipped {
        out.append("  Bewusst ausgelassen \(item.path) · \(item.reason)")
    }
    for item in fresh.accessChanged.prefix(3) {
        out.append("  Zugriff seit dem vorletzten Scan geändert: \(item.path) \(item.change)\(item.bytes.map { " (\(format($0)))" } ?? "")")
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
    var out = ["Marke „\(result.name)“ von \(clock(result.from, day: true)), vor \(max(0, result.to - result.from) / 60) min \((result.to - result.from) % 60) s"]
    out.append("Freier Platz: \(format(result.freeChange, signed: true)) (\(format(result.freeBefore)) → \(format(result.freeAfter)))")
    for root in result.roots {
        out.append("\(root.path): \(format(root.change, signed: true)) belegte Blöcke (\(format(root.before)) → \(format(root.after)))"
                   + (root.partial ? " – unvollständig gemessen, Untergrenze" : ""))
        for change in root.changes {
            out.append("  \(change.approx ? "≈" : "")\(format(change.amount, signed: true))  \(change.path)"
                       + (change.logical.map { "  (Sparse-Datei, \(format($0)) adressiert)" } ?? ""))
        }
    }
    if result.roots.isEmpty { out.append("Keine Pfade markiert. Mit „marke NAME PFAD“ misst DiskMoth auch die Ordner.") }
    if result.measuring {
        if !result.processes.isEmpty { out.append("Prozess-I/O seit der Marke (geschriebene Bytes, mit Überschreibungen):") }
        for share in result.processes {
            out.append("  \(format(Int64(clamping: share.written)))  \(share.app.isEmpty || share.app == share.process ? share.process : share.app + " · " + share.process)")
        }
    } else {
        out.append("Die App misst gerade nicht. Prozess-I/O fehlt für diesen Zeitraum.")
    }
    print(out.joined(separator: "\n"))
}

private let usage = """
DiskMoth – Diagnose im Terminal

  diagnose [--json] [--stunden N] [--von ZEIT --bis ZEIT] [--frisch]
      Freier Platz, Abstand zu einem optionalen Ziel und Veränderung im Zeitraum (1 Sekunde bis 8760 Stunden, standardmäßig 2 Stunden),
      gewachsene Pfade, Prozesse mit Belastbarkeit der Zuordnung, die drei größten Hebel,
      Alter und Vollständigkeit der Messungen. Liest nur. ZEIT: HH:MM, 2026-11-22T09:30 oder Unixzeit.
  agent capabilities|status|policy|refresh --json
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
  messen --client codex|claude --task TYP [--variant NAME] [--pfad PFAD …] [--json] -- BEFEHL …
  mcp                 Lokaler MCP-Server über stdin und stdout
  assistent [--json] [--frisch]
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
  messen [--pfad PFAD] -- BEFEHL …
      Führt den Befehl aus und zeigt danach die Differenz. Ohne --pfad gilt der aktuelle Ordner.
  erfassen
      Führt einen Vollscan aus und legt ihn im Verlauf ab. Nur wenn die App nicht läuft.
"""

func runCommandLine(_ args: [String]) -> Bool {
    guard args.count >= 2 else { return false }
    let command = args[1]
    let arguments = Array(args.dropFirst(2))
    if command == "agent" { agentCLI(arguments) }
    if command == "mcp" {
        guard arguments.isEmpty else { fail("Verwendung: mcp") }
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
            fail("Unbekanntes oder unvollständiges Startargument „\(flag)“.")
        }
        return false
    }

    var options: Set<String> = []
    switch command {
    case "diagnose", "--status": options = ["--json", "--frisch", "--stunden", "--von", "--bis"]
    case "messen": options = ["--json", "--pfad", "--client", "--task", "--variant"]
    case "assistent": options = ["--json", "--frisch"]
    case "projekte": options = ["--json", "--frisch", "--stunden", "--projekt"]
    case "loeschpruefung", "empfehlungen", "marke", "vergleich": options = ["--json"]
    case "erfassen", "--scan", "--system", "hilfe", "--help", "-h", "help": break
    default: fail("Unbekannter Befehl „\(command)“. Mit „hilfe“ siehst du die Befehle.")
    }

    let split = command == "messen" ? arguments.firstIndex(of: "--") : nil
    let child = split.map { Array(arguments.dropFirst($0 + 1)) } ?? []
    var input = arguments.prefix(split ?? arguments.count)
    var rest: [String] = []
    var values: [String: [String]] = [:]
    while let argument = input.popFirst() {
        guard !argument.isEmpty else { fail("Leeres Argument für „\(command)“. Siehe „hilfe“.") }
        guard argument.hasPrefix("-") else { rest.append(argument); continue }
        guard options.contains(argument) else { fail("Unbekannte Option „\(argument)“ für „\(command)“.") }
        guard argument == "--pfad" || values[argument] == nil else { fail("Option „\(argument)“ ist doppelt angegeben.") }
        if ["--json", "--frisch"].contains(argument) {
            values[argument] = []
        } else {
            guard let value = input.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                fail("Für „\(argument)“ fehlt ein Wert.")
            }
            values[argument, default: []].append(value)
        }
    }
    let json = values["--json"] != nil
    switch command {
    case "loeschpruefung":
        guard !rest.isEmpty, rest.allSatisfy({ $0.hasPrefix("/") }) else { fail("Absolute Pfade erforderlich.") }
    case "vergleich":
        guard rest.count == 1 else { fail("„\(command)“ erwartet genau ein Argument. Siehe „hilfe“.") }
    case "marke":
        guard !rest.isEmpty else { fail("Name fehlt. Verwende „marke NAME [PFAD …]“.") }
    case "--scan":
        guard rest.count <= 1 else { fail("„--scan“ erwartet höchstens einen Pfad.") }
    default:
        guard rest.isEmpty else { fail("Unerwartetes Argument „\(rest[0])“ für „\(command)“.") }
    }
    func open(create: Bool = false) -> Archive {
        guard let archive = try? Archive(create: create), create || FileManager.default.fileExists(atPath: archive.folder.path) else {
            fail("Kein Messverlauf unter \(Archive.location().path). Starte DiskMoth einmal, damit sie misst.")
        }
        return archive
    }

    switch command {
    case "diagnose", "--status":
        let now = epoch()
        let fresh = values["--frisch"] != nil
        guard let hours = Double(values["--stunden"]?.first ?? "2"), hours.isFinite,
              hours * 3_600 >= 1, hours <= 8_760 else {
            fail("„--stunden“ erwartet eine Zahl zwischen 1 Sekunde (1/3600 Stunde) und 8760 Stunden.")
        }
        var from = now - Int(hours * 3_600)
        var to = now
        if let text = values["--von"]?.first {
            guard let at = parseTime(text, now: now) else { fail("Zeit nicht lesbar: \(text)") }
            from = at
        }
        if let text = values["--bis"]?.first {
            guard let at = parseTime(text, now: now) else { fail("Zeit nicht lesbar: \(text)") }
            to = at
        }
        guard to > from else { fail("Der Zeitraum ist leer: --von muss vor --bis liegen.") }
        let report = buildReport(archive: open(), from: from, to: to, now: now, fresh: fresh)
        if json || command == "--status" { emit(report) } else { printReport(report) }
    case "projekte":
        guard let hours = Int(values["--stunden"]?.first ?? "24"), [6, 24, 168].contains(hours) else {
            fail("Für „projekte --stunden“ sind 6, 24 oder 168 möglich.")
        }
        let archive = open()
        let name = values["--projekt"]?.first
        guard var report = ProjectReport.read(archive, hours: hours) else { fail("Noch kein lesbarer Vollscan im Verlauf.") }
        if let name {
            report.rows.removeAll { $0.project != name }
            if report.rows.isEmpty { fail("Projekt „\(name)“ im Zeitraum nicht gefunden.") }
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
        guard rest.isEmpty else { fail("Verwendung: assistent [--json]") }
        let report = agentReport(archive: open(), fresh: values["--frisch"] != nil)
        if json { emit(report) } else { printAgentReport(report) }
    case "loeschpruefung":
        let archive = open()
        let view = StorageView(archive,now:epoch(),free:capacity(at:scanRoot)?.free)
        guard view.scan != nil else { fail("Noch kein Vollscan im Verlauf.") }
        let checks = view.dialogChecks(rest,adviser:Adviser())
        if json {
            if checks.count == 1 { emit(checks[0]) } else { emit(checks) }
            break
        }
        for check in checks {
            print(check.eligibleForDialog ? "Für den Löschdialog geeignet" : "Pfad stehen lassen und prüfen")
            print(check.path)
            for reason in check.reasons { print("  " + reason) }
            if check.eligibleForDialog { print("Wähle den exakten Pfad in DiskMoth und bestätige ihn dort.") }
        }
    case "empfehlungen":
        let archive = open()
        guard let scan = archive.latest() else { fail("Noch kein Vollscan im Verlauf.") }
        guard let free = capacity(at: scanRoot)?.free else { fail("Freier Platz ließ sich nicht lesen.") }
        let advice = Adviser().advise(scan: scan, target: archive.settings().target, free: free)
        if json { emit(advice); break }
        print(capacityLine(free:free,target:advice.target,missing:advice.missing) + " · Messung am \(clock(scan.at, day: true))")
        for item in advice.measures + advice.protected {
            print("\n\(item.title) [\(item.verdict)]")
            print("  Belegt: \(format(item.bytes))" + (item.protectedBytes > 0 ? " (dazu \(format(item.protectedBytes)) geschützt)" : "") + " · \(describe(item.estimate, bytes: item.bytes))")
            print("  Grund: \(item.reason)")
            for line in item.evidence { print("  Beleg: \(line)") }
            print("  Schritt: \(item.step)")
            for (index, line) in item.how.enumerated() { print("    \(index + 1). \(line)") }
            print("  Folgen: \(item.consequences)")
            print("  Grundlage der Schätzung: \(item.estimate.basis)")
            for member in item.members.prefix(12) {
                print("  \(format(member.bytes))  \(member.path)  [\(member.verdict)]" + (member.label.map { " \($0)" } ?? ""))
                for reason in member.reasons { print("      \(reason)") }
                if let command = member.command { print("      Befehl: \(command)") }
            }
            if item.members.count > 12 { print("  … und \(item.members.count - 12) weitere Pfade") }
        }
        for note in advice.notes { print("\nHinweis: \(note)") }
    case "marke":
        guard let name = rest.first else { fail("Name fehlt: marke NAME [PFAD …]") }
        let archive = open(create: true)
        let paths = rest.dropFirst().map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        guard let free = capacity(at: scanRoot)?.free else { fail("Freier Platz ließ sich nicht lesen.") }
        let mark = Mark(name: name, at: epoch(), free: free, roots: measure(paths: paths))
        do { try archive.save(mark) } catch { fail("Marke nicht gespeichert: \(error.localizedDescription)") }
        if json { emit(mark.roots.map { ["path": $0.path, "bytes": String($0.bytes)] }) }
        else {
            print("Marke „\(name)“ gesetzt: \(format(free)) frei.")
            for root in mark.roots { print("  \(format(root.bytes))  \(root.path)") }
            print("Danach: vergleich \(name)")
        }
    case "vergleich":
        guard let name = rest.first else { fail("Name fehlt: vergleich NAME") }
        let archive = open()
        guard let mark = archive.mark(name) else { fail("Keine Marke „\(name)“. Setze sie mit: marke \(name) [PFAD …]") }
        let result = compareMark(mark, archive: archive)
        if json { emit(result) } else { printMark(result) }
    case "messen":
        var paths = (values["--pfad"] ?? []).map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        guard !child.isEmpty else { fail("Befehl fehlt: messen [--pfad PFAD] -- BEFEHL …") }
        if paths.isEmpty { paths = [FileManager.default.currentDirectoryPath] }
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
                fail("Für die Messung --client und --task sowie einen Projektpfad angeben.")
            }
            let request = AgentRequest(requestID:randomID("m_"),client:client,root:root,task:task,variant:values["--variant"]?.first)
            do { exit(try StorageService(archive:open(create:true)).instrument(child,args:request,paths:paths,json:json)) }
            catch { fail((error as? AgentError)?.message ?? "Die Messung ließ sich nicht starten.") }
        }
        let archive = open(create: true)
        guard let free = capacity(at: scanRoot)?.free else { fail("Freier Platz ließ sich nicht lesen.") }
        let mark = Mark(name: "messen", at: epoch(), free: free, roots: measure(paths: paths))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = child
        if json { process.standardOutput = FileHandle.standardError }
        do { try process.run() } catch { fail("Befehl ließ sich nicht starten: \(error.localizedDescription)") }
        process.waitUntilExit()
        let result = compareMark(mark, archive: archive)
        if json { emit(result) } else { printMark(result) }
        exit(process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus)
    case "erfassen":
        let archive = open(create: true)
        if let pid = archive.owner() { fail("Die App misst bereits in diesen Verlauf (PID \(pid)). Nutze dort „Jetzt messen“.") }
        do {
            let options = scanOptions(archive: archive)
            var scan = try inventory(options)
            Inspection.complete(&scan,archive:archive)
            if scanRoot == dataRoot { scan.system = readSystem() }
            if try !archive.save(scan) {
                fputs("Messung gespeichert. Projektbestand konnte nicht gespeichert werden.\n",stderr)
            }
            rememberBlocked(scan, archive: archive, retry: options.retry)
            var pulses = archive.pulses()
            if let free = scan.free { pulses.append(Pulse(at: scan.at, free: free, elapsed: nil, writers: [])) }
            try archive.save(pulses)
            do { try archive.save(Adviser().evaluate(scan:scan,target:archive.settings().target,free:scan.free ?? 0)) }
            catch { fputs("Scan gespeichert. Belege konnten nicht gespeichert werden. Erneut prüfen.\n",stderr) }
            // Same comparison as in the app, so a first answer from the terminal is complete.
            if let db = try? AgentStore(archive.folder,write:true) {
                let twins = try? TwinIndexer(db:db,archive:archive,scan:scan,deadline:Date().addingTimeInterval(900),cancelled:{ false }).build(scanAt:scan.at)
                if let twins { try archive.save(twins) }
                else { fputs("Der Vergleich gleicher Dateien ist offen. Der nächste Vollscan holt ihn nach.\n",stderr) }
            }
            if let index = StackIndex.build(scan,archive:archive,previous:archive.stacks()) {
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
                try archive.save(StackChecks(scanAt:scan.at,items:checks))
            }
            SimDesk(archive) { _ in }.complete()
            print("Vollscan \(clock(scan.at, day: true)): \(format(scan.visible)) belegt in \(scan.files) Dateien, \(scan.at - scan.from) s, \(scan.accessDeniedCount) Pfade nicht lesbar\(scan.incomplete ? ", unvollständig" : "").")
            for item in scan.skipped {
                print("  Bewusst ausgelassen \(item.path) · \(item.reason)")
            }
        } catch {
            fail("Scan abgebrochen: \(error.localizedDescription)")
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
    default: fail("Unbekannter Befehl „\(command)“.")
    }
    return true
}
