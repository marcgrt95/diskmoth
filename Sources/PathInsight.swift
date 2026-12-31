import Foundation

/// Describes the measured path. A recommendation is never permission to delete.
struct PathInsight: Codable {
    let typeName: String
    var verdict: String
    var reason: String
    var step: String
    var purpose: String?
    var reviewState: String?
    var reportedBy: String?
    var evidenceAt: Int?
    var measureID: String?
}

struct PathDescriptions {
    private struct Evidence {
        let measure: Measure
        let member: Member
    }
    private var members: [String: Evidence] = [:]
    private let evidenceAt: Int?

    private let store: AgentStore?
    private let policy: Protection?

    init(advice: Advice?, store: AgentStore? = nil, policy: Protection? = nil) {
        self.store = store
        self.policy = policy
        evidenceAt = advice?.at
        guard let advice else { return }
        for measure in advice.measures + advice.protected {
            for member in measure.members {
                members[member.path] = Evidence(measure: measure, member: member)
            }
        }
    }

    func explain(_ change: Change) -> PathInsight {
        var insight = describe(change)
        let path = readablePath(change.path)
        guard !change.gone else { return insight }
        if let reason = policy?.reason(for:path) {
            insight.verdict = dm("Behalten")
            insight.reason = reason
            let decision = policy?.decision(path,kind:"unknown",eligible:true)
            let sessionOnly = decision?.reasonCodes.allSatisfy(SessionLock.context.contains) == true &&
                policy?.unresolvedKindRule(path) == false &&
                policy?.locks?.contains { $0.covers(path) && !SessionLock.context.contains($0.code) } != true
            insight.step = sessionOnly ? AgentScope.session + " " + AgentScope.review : dm("Dieser Pfad ist geschützt. Hier nichts löschen.")
        }
        guard let store, !privateAgentPath(path), let row = try? store.rows("""
            SELECT a.generation,a.purpose,a.reviewState,group_concat(DISTINCT s.client)
            FROM artifacts a LEFT JOIN artifact_sources src ON src.artifactID=a.id
            LEFT JOIN sessions s ON src.sessionID=s.id
            WHERE a.canonicalPath=? AND a.replacedAt IS NULL GROUP BY a.id
            """,[path]).first, ArtifactStamp.read(path)?.generation == row[0] else { return insight }
        insight.purpose = row[1]
        insight.reviewState = row[2]
        insight.reportedBy = row[3].isEmpty ? nil : row[3]
        return insight
    }

    private func describe(_ change: Change) -> PathInsight {
        let path = readablePath(change.path)
        let base = Self.identify(path, change: change)
        if change.gone {
            return PathInsight(typeName: base.typeName, verdict: dm("Kein Löschschritt"),
                               reason: dm("Der spätere Scan zeigt diesen Pfad nicht mehr einzeln an."),
                               step: dm("Prüfe bei Bedarf den Inhalt des übergeordneten Ordners."))
        }
        // Only the exact measured member can be a cleanup candidate. A folder's
        // evidence can explain a child, but cannot authorize removing that child.
        var parent = path
        while !parent.isEmpty && parent != "/" {
            if let evidence = members[parent] {
                let member = evidence.member
                let measure = evidence.measure
                let exact = path == parent
                // Member labels may name an event, device or branch. Keep the actual data type.
                let type = exact && [dm("Ordner"), dm("Datei")].contains(base.typeName) ? measure.title : base.typeName
                let reason = member.reasons.first ?? measure.reason
                if measure.kind == "fcp" {
                    return PathInsight(typeName: type, verdict: base.verdict,
                                       reason: base.reason + dm(" Die Mediathek ist im möglichen Gewinn nicht enthalten."),
                                       step: base.step, evidenceAt: evidenceAt, measureID: measure.id)
                }
                if Discovery.reviewKinds.contains(measure.kind), exact {
                    return PathInsight(typeName:measure.title,verdict:member.verdict == "geschützt" ? dm("Behalten") : dm("Prüfen"),
                                       reason:reason,step:measure.step,evidenceAt:evidenceAt,measureID:measure.id)
                }
                if measure.outsideGoal {
                    return PathInsight(typeName: type, verdict: dm("Behalten"), reason: dm("Dieser Bereich ist im möglichen Gewinn nicht enthalten."),
                                       step: dm("Verwalte diese Daten nur in der zugehörigen App."), evidenceAt: evidenceAt, measureID: measure.id)
                }
                if member.verdict == "geschützt" {
                    return PathInsight(typeName: type, verdict: dm("Behalten"), reason: reason,
                                       step: dm("Prüfe vor dem Löschen unter „Aufräumen“ noch einmal die Belege."), evidenceAt: evidenceAt, measureID: measure.id)
                }
                if exact {
                    let verdict: String
                    switch (member.verdict, measure.action) {
                    case ("neu erzeugbar", "delete"): verdict = dm("Löschung prüfen")
                    case ("neu erzeugbar", "app"), ("neu erzeugbar", "command"): verdict = dm("Im zuständigen Werkzeug verwalten")
                    case ("neu erzeugbar", "restart"): verdict = dm("Neustart prüfen")
                    default: verdict = dm("Sichten")
                    }
                    let step = member.verdict == "sichten" && measure.action == "delete"
                        ? dm("Im Finder und in den Projektunterlagen kannst du prüfen, ob hier eigene Dateien liegen und ob du den Inhalt wiederherstellen kannst.")
                        : measure.step
                    return PathInsight(typeName: type, verdict: verdict, reason: reason,
                                       step: step, evidenceAt: evidenceAt, measureID: measure.id)
                }
                if base.verdict == dm("Prüfen") && (measure.action == "app" || measure.action == "command") {
                    return PathInsight(typeName: member.label ?? measure.title, verdict: dm("Im zugehörigen Werkzeug prüfen"),
                                       reason: dm("Dieser Pfad gehört zu ") + parent + ".", step: measure.step, evidenceAt: evidenceAt, measureID: measure.id)
                }
                break
            }
            parent = (parent as NSString).deletingLastPathComponent
        }
        if let app = ProviderRegistry.owner(path), [dm("Ordner"),dm("Datei"),dm("Anwendungscache")].contains(base.typeName) {
            return PathInsight(typeName:app.title+" · "+(app.match(path) ?? app.detail),verdict:dm("In der App prüfen"),reason:dm("Diese Daten verwaltet ")+app.title+".",step:app.step)
        }
        return base
    }

    private static func identify(_ path: String, change: Change) -> PathInsight {
        let parts = path.split(separator: "/").map(String.init)
        let ext = (path as NSString).pathExtension.lowercased()
        func info(_ name: String, _ verdict: String, _ reason: String, _ step: String) -> PathInsight {
            PathInsight(typeName: name, verdict: verdict, reason: reason, step: step)
        }
        if let library = parts.firstIndex(where: { $0.hasSuffix(".fcpbundle") }) {
            let inside = parts.dropFirst(library + 1)
            if inside.dropFirst().first == "Render Files" {
                return info(dm("Final-Cut-Renderdateien"), dm("In Final Cut verwalten"), dm("Das Ereignis speichert hier berechnete Bilder für die Wiedergabe."), dm("Wähle in Final Cut die Mediathek aus und lösche unter „Ablage“ nur die Renderdateien."))
            }
            if inside.dropFirst().first == "Transcoded Media" {
                let subfolder = inside.dropFirst(2).first
                let media: FinalCutMedia = subfolder == "Proxy Media" ? .proxy : subfolder == "High Quality Media" ? .optimized : .transcoded
                return info("Final Cut · " + media.title, dm("Sichten"), dm("Dieser Bereich enthält umcodierte Medien für den Schnitt."), dm("Prüfe vor dem Entfernen in Final Cut, ob du alle zugehörigen Originale öffnen kannst."))
            }
            return info(dm("Final-Cut-Mediathek"), dm("Behalten"), dm("Dieser Pfad gehört zur Mediathek mit Projekten und Medien."), dm("Prüfe die Inhalte und Verweise in Final Cut."))
        }
        if ["/opt/homebrew", "/usr/local"].contains(where: { isUnder(path, $0 + "/lib/node_modules/@anthropic-ai/claude-code") }) {
            return info(dm("Claude-Code-Installation"), dm("Behalten"), dm("Die Dateien gehören zum global installierten Claude-Code-Paket."), dm("Verwende zum Deinstallieren den Paketmanager."))
        }
        if let hub = parts.indices.first(where: { parts[$0] == "hub" && $0 >= 2 && parts[$0-2...$0-1].elementsEqual([".cache", "huggingface"]) }) {
            let folder = parts.dropFirst(hub + 1).first ?? ""
            let model = folder.hasPrefix("models--") ? String(folder.dropFirst(8)).replacingOccurrences(of: "--", with: "/") : ""
            return info(model.isEmpty ? dm("Hugging-Face-Modellcache") : dm("Modell ") + model, dm("Modell einzeln prüfen"),
                        dm("Mehrere Projekte oder Versionen können dieselben Modelldateien im Cache nutzen."),
                        dm("Prüfe in der Cacheverwaltung das Modell und den möglichen Platzgewinn. Wenn du das Modell später brauchst, musst du es erneut laden."))
        }
        if parts.contains(".venv") || (parts.contains("venv") && (parts.contains(".cache") || parts.contains("Worktrees") || parts.contains("Code-Projekte"))) {
            return info(dm("Python-Umgebung"), dm("Verwendung prüfen"), dm("Der Pfad deutet auf lokal installierte Python-Pakete hin."),
                        dm("Prüfe das Projekt und die laufenden Aufgaben. Räume erst auf, wenn du die Umgebung mit allen nötigen Paketen neu einrichten kannst."))
        }
        let projectAudio = path.contains("/game/mission_audio/") || path.hasSuffix("/game/mission_audio") || parts.contains("eu01-audio-originals")
        if projectAudio && change.kind == "dir" {
            return info(dm("Projekt-Audio"), dm("Behalten"), dm("Dieser Ordner gehört zu den Spieltönen oder gesicherten Sprachfassungen."),
                        dm("Bei kleinen Clips zeigt der Scan nur, wie stark der ganze Ordner gewachsen ist. Prüfe, wo du die Clips im Projekt nutzt."))
        }
        if ["mp3","wav","aif","aiff","m4a","flac","ogg","mov","mp4","avi","m4v","webm","ogv","mkv","mxf","r3d","braw","jpg","jpeg","png","heic","dng","psd"].contains(ext), change.kind == "file" {
            let audio = ["mp3","wav","aif","aiff","m4a","flac","ogg"].contains(ext)
            let project = projectAudio
            return info(project && audio ? dm("Projekt-Audio") : dm("Mediendatei (.") + ext + ")", dm("Behalten"),
                        project ? dm("Der Pfad gehört zu den Spieltönen oder gesicherten Sprachfassungen.") : dm("Die Datei kann ein Original, ein Export oder Material für den Schnitt sein."),
                        dm("Prüfe vor dem Archivieren, wo du die Datei im Projekt nutzt und ob du eine Sicherung hast."))
        }
        if isUnder(path, "/Library/Updates") || isUnder(path, "/System/Volumes/Data/.adobeTemp") || isUnder(path, "/.adobeTemp") {
            return info(dm("Update- oder Installationsdateien"), dm("Dem Updater überlassen"), dm("Der Pfad gehört zum Arbeitsbereich des Installationsprogramms."), dm("Verwalte Updates über die Softwareaktualisierung oder die zugehörige App."))
        }
        if parts.contains("node_modules") {
            return info(dm("Node-Paketabhängigkeiten"), dm("Verwendung prüfen"), dm("An diesem Pfad liegen installierte Pakete, die ein Programm oder Build laden kann."), dm("Prüfe in den Belegen das Projekt, das Paketmanifest, die Lockdatei und die laufenden Prozesse."))
        }
        if path.contains("/Application Support/MobileSync/Backup/") {
            return info(dm("Lokales Gerätebackup"), dm("Im Finder prüfen"), dm("MobileSync speichert hier Sicherungen von iPhone oder iPad."),
                        dm("Prüfe in der Backupverwaltung das Gerät, das Datum und die weiteren Sicherungen."))
        }
        if parts.contains("com.docker.docker") || parts.contains("com.orbstack.OrbStack") {
            return info(dm("Container- oder VM-Daten"), dm("In der zuständigen App verwalten"),
                        dm("Das Verzeichnis kann Images, lokale Datenbanken und Volumes enthalten."), dm("Prüfe Images und Volumes einzeln in Docker oder OrbStack."))
        }
        if path.contains("/.codex/worktrees/") || path.contains("/Worktrees/") {
            if let index = parts.firstIndex(of: "worktrees"), index > 0, parts[index - 1] == ".codex",
               (index + 2...index + 3).contains(parts.count), change.kind == "dir" {
                return info(dm("Codex-Worktree · ") + parts[index + 1], dm("Behalten"),
                            dm("Dieser Arbeitsordner kann Quellcode, Testbuilds und Prüfausgaben enthalten."),
                            dm("Sieh dir unter „Aufräumen“ nur die einzeln geprüften Unterordner an."))
            }
            if path.contains("/game/.godot/imported/") || path.hasSuffix("/game/.godot/imported") {
                return info(dm("Godot-Importcache"), dm("Prüfen"), dm("Godot wandelt Projektdateien für das Spiel um."), dm("Prüfe unter „Aufräumen“, ob der Worktree noch in Gebrauch ist."))
            }
            if parts.contains("review") {
                return info(ext == "log" ? dm("Prüfprotokoll") : dm("Prüfausgaben"), dm("Behalten"), dm("Hier können Belege für eine Abnahme liegen."), dm("Prüfe die Dateien einzeln im Finder."))
            }
            if parts.contains("builds") {
                return info("Testbuilds", dm("Prüfen"), dm("Der Worktree enthält lokale Build-Ausgaben."), dm("Prüfe unter „Aufräumen“ den Git-Stand und ob der Worktree noch in Gebrauch ist."))
            }
        }
        if let agent = parts.first(where: { $0 == ".codex" || $0 == ".claude" }) {
            let name = agent == ".codex" ? "Codex" : "Claude Code"
            return info(name + dm("-Daten"), dm("Sichten"), dm("Unter ") + agent + dm(" liegen je nach Unterordner Chats, Einstellungen oder Arbeitsdateien."),
                        dm("Prüfe die betroffene Sitzung und den genauen Unterordner."))
        }
        if path.contains("/Developer/Xcode/DerivedData/") || [dm("Builds und Tests"), dm("Prüfartefakte")].contains(change.group) {
            return info(dm("Build- oder Testausgabe"), dm("Wiederherstellung prüfen"),
                        dm("Hier liegen Ergebnisse von Builds oder Tests. Manche davon gibt es möglicherweise nur hier."),
                        dm("Prüfe, ob noch ein Build läuft, ob du selbst etwas geändert hast und wie du den Build wiederholen kannst."))
        }
        if parts.contains(".cache") || path.contains("/Library/Caches/") {
            return info(dm("Anwendungscache"), dm("In der zuständigen App prüfen"), dm("Der Pfad liegt im Cachebereich einer Anwendung."),
                        dm("Prüfe, welche App den Cache nutzt, ob noch etwas läuft und ob du Daten erneut laden müsstest."))
        }
        if parts.contains(".git") || parts.contains(where: { $0.hasSuffix(".app") || $0.hasSuffix(".photoslibrary") }) {
            return info(dm("Verwalteter Programmbestand"), dm("Behalten"), dm("Der Pfad gehört zu einem Paket, einer Mediathek oder einem Git-Repository."), dm("Nimm Änderungen nur in der zugehörigen App vor."))
        }
        if isUnder(path, "/System") || isUnder(path, "/Library") || isUnder(path, "/private/var/vm") {
            return info(dm("System- oder Programmdaten"), dm("Behalten"), dm("Der Pfad liegt im gemeinsam verwalteten Systembereich."), dm("Wenn du Platz brauchst, prüfe diese Daten in macOS oder in der zugehörigen App."))
        }
        return info(change.group != Category.other ? change.group : (change.kind == "dir" ? dm("Ordner") : dm("Datei")), dm("Prüfen"),
                    dm("Für diesen Pfad fehlt ein Beleg, dass sich sein Inhalt wiederherstellen lässt."), dm("Prüfe den Inhalt im Finder und sieh nach, wofür du ihn brauchst."))
    }
}

func applyPathInsights(_ result: inout Diagnosis, advice: Advice?, archive: Archive? = nil) {
    let descriptions = PathDescriptions(advice:advice,store:archive.flatMap { try? AgentStore($0.folder) },
                                        policy:archive.map { Protection.read(from:$0.folder) })
    for index in result.changes.indices {
        result.changes[index].insight = descriptions.explain(result.changes[index])
    }
    for index in result.shrunk.indices {
        result.shrunk[index].insight = descriptions.explain(result.shrunk[index])
    }
}
