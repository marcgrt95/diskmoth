import Foundation

struct ProviderReading: Codable {
    let providerID, subjectID: String
    let at: Int
    var state = "unknown", basis = "filesystem", reason = "missing_evidence"
    var inventoryAt: Int?
    var version: String?
    var allocatedBytes, appReportedBytes, reclaimableBytes, precisionBytes, settingValue: Int64?
    var components = [String:Int64]()
    var evidence = [String]()
    var generation = ""
    var actionID: String?
    var steps = [String:String]()
    var expected: Int64?
    var fingerprint: String {
        digest([providerID,generation,version ?? "",state,basis,reason,String(allocatedBytes ?? -1),
                String(appReportedBytes ?? -1),String(reclaimableBytes ?? -1),String(settingValue ?? -1)] + evidence)
    }
}

protocol StorageProvider {
    var id: String { get }
    var ruleVersion: Int { get }
    func match(_ path: String) -> String?
    func inspect(_ entries: [Entry], at: Int, subject: String, activity: Activity?) -> ProviderReading
    func guidance(_ reading: ProviderReading) -> String
    func verify(_ operation: String, expected: Int64, before: ProviderReading, after: ProviderReading) -> String
}

/// Static rules only. A matching inventory row establishes the owner, never permission to remove it.
struct LocalProvider: StorageProvider {
    let id, title, detail, step: String
    let roots: [(String,String)]
    var ruleVersion: Int { 1 }
    func match(_ path: String) -> String? {
        let p = path+"/"
        if id=="lightroom" && !p.contains(".lrlibrary/") { return nil }
        if id=="lightroom-classic" && (p.contains(".lrcat/") || p.contains("/Adobe/Lightroom/")) { return dm("Lightroom Classic · Katalog") }
        if id=="chrome" && (p.contains("/Google/Chrome/") || p.contains("/Caches/Chromium/")) {
            let profile = p.split(separator:"/").first { $0=="Default" || $0.range(of:#"^Profile [0-9]{1,4}$"#,options:.regularExpression) != nil }
            let prefix = profile.map { String($0)+" · " } ?? ""
            if p.contains("/GPUCache/") { return prefix+"GPU-Cache" }
            if p.contains("/Cache/") { return prefix+"HTTP-Cache" }
        }

        return roots.first { p.contains($0.0+"/") }?.1
    }
    func guidance(_ reading: ProviderReading) -> String {
        switch reading.reason {
        case "nothing_recoverable": return dm("Der lokale Dienst meldet keinen freigebbaren Platz.")
        case "unchanged": return dm("DiskMoth hat die Cachegröße und die gespeicherte Obergrenze getrennt geprüft. Das Limit ist unverändert.")
        case "active": return dm("Die Daten sind noch in Gebrauch. Prüfe sie erneut, wenn der Vorgang abgeschlossen ist.")
        case "expired": return dm("Die letzte Auskunft ist abgelaufen. Prüfe die Daten erneut.")
        case "unsupported_version": return dm("Für diese Version fehlt eine geprüfte Schnittstelle. ")+step
        default: return step
        }
    }

    func verify(_ operation: String, expected: Int64, before: ProviderReading, after: ProviderReading) -> String {
        guard before.subjectID == after.subjectID, before.version == after.version, after.at >= before.at,
              let old = operation == "cache" ? before.appReportedBytes:before.settingValue,
              let new = operation == "cache" ? after.appReportedBytes:after.settingValue else { return "unverified" }
        if new == old { return "unchanged" }
        return new == expected ? "applied":new < old ? "partial":"failed"
    }

    func inspect(_ entries: [Entry], at: Int, subject: String, activity: Activity?) -> ProviderReading {
        var r = ProviderReading(providerID:id,subjectID:subject,at:at)
        var paths = [String](), stamps = [String]()
        let matching = entries.filter { match($0.path) != nil }.sorted { $0.path < $1.path }
        guard !matching.isEmpty else { r.state = "unavailable"; return r }
        guard matching.count <= 1000 else { r.reason = "partial"; return r }
        var values = [Int64](), seen = [String:String]()
        for item in matching {
            guard item.bytes >= 0, let kind = match(item.path) else { continue }
            var ancestor = item.path as NSString, covered=false, same=false
            while ancestor.length>1 {
                ancestor = ancestor.deletingLastPathComponent as NSString
                if let group=seen[ancestor as String] { covered=true; if group==kind { same=true;break } }
            }
            seen[item.path]=kind
            if !covered {
                paths.append(item.path)
                values.append(item.bytes)
                stamps.append(digest([item.path,String(item.bytes)]))
            }
            if !same {
                r.components[kind] = checkedSum([r.components[kind] ?? 0,item.bytes])
            }
        }
        r.allocatedBytes = checkedSum(values)
        r.generation = digest(stamps)
        r.state = "available"
        r.reason = "managed"
        if id == "lightroom" { r.state = "needs_app" }
        if activity == nil && id == "docker" { r.state = "needs_app"; r.reason = "provider_unavailable" }
        if let activity {
            guard activity.openFilesRead, activity.processListRead else { r.state = "needs_permission"; return r }
            if paths.contains(where:{ !activity.users(of:$0).isEmpty }) ||
                (id == "packages" && activity.isRunning(["pnpm","gradle","GradleDaemon","uv","npm","swift-build"])) {
                r.state = "in_use"; r.reason = "active"
            }
        }
        return r
    }
}

enum ProviderRegistry {
    static let all: [LocalProvider] = [
        .init(id:"lightroom",title:"Lightroom",detail:dm("Foto-Cache"),step:dm("Prüfe in Lightroom unter „Einstellungen“ den lokalen Speicher. Behalte Originale und Offline-Kopien."),
              roots:[("/Originals",dm("Originale")),("/Smart Previews.lrdata",dm("Smart-Vorschauen")),("/Mobile Downloads.lrdata",dm("Offline-Kopien")),("/Lightroom Library.lrlibrary",dm("Lokale Bibliothek"))]),
        .init(id:"models",title:dm("Lokale KI"),detail:dm("Modelle und Zwischenspeicher"),step:dm("Prüfe die Versionen und die gemeinsam genutzten Blöcke. Modellgewichte und unvollständige Downloads bleiben geschützt."),
              roots:[("/.cache/huggingface/hub","Hugging Face"),("/.omlx/models",dm("oMLX · Gewichte")),("/.omlx/cache","oMLX · Cache"),("/.ollama/models","Ollama")]),
        .init(id:"clients",title:dm("Codex und Claude"),detail:dm("Sitzungen"),step:dm("Verläufe, Anhänge und Anmeldungen bleiben geschützt. Prüfe die Testausgaben unter „Abnahmen“."),
              roots:SessionStorage.roots.sorted { $0.key < $1.key }.map { ("/"+$0.key,$0.value + ($0.key.contains("archived") ? dm(" · Archiv"):dm(" · Verlauf"))) }),
        .init(id:"chrome",title:dm("Chrome und Chromium"),detail:dm("Browserprofile"),step:dm("Wähle im jeweiligen Profil unter „Browserdaten löschen“ nur den Cache aus. Behalte Cookies und Downloads."),
              roots:[("/Library/Caches/Google/Chrome","HTTP-Cache"),("/Library/Caches/Chromium","Chromium"),("/Google/Chrome/OptGuideOnDeviceModel",dm("Lokales Modell")),("/Google/GoogleUpdater","Updater"),("/Google/Chrome",dm("Profildaten"))]),
        .init(id:"builds",title:dm("Xcode und Godot"),detail:dm("Testausgaben"),step:dm("Prüfe das Projekt und die laufende Aufgabe. Beim nächsten Start brauchen Import und Kompilierung Zeit. Archive und Signaturen bleiben geschützt."),
              roots:[("/.godot/imported","Godot · Import"),("/Xcode/DerivedData/ModuleCache.noindex",dm("Modulcache")),("/Xcode/DerivedData","DerivedData"),("/Xcode/Archives","Archive")]),
        .init(id:"packages",title:dm("Paketmanager"),detail:dm("uv, pnpm, npm, Gradle und SwiftPM"),step:dm("Prüfe die Daten im Paketmanager. Wie viel Platz gemeinsam genutzte Blöcke bringen, bleibt offen. Fehlende Pakete musst du neu laden."),
              roots:[("/.cache/uv","uv"),("/Library/Caches/uv","uv"),("/Library/pnpm/store","pnpm"),("/.pnpm-store","pnpm"),("/Library/Caches/pnpm","pnpm"),("/.npm/_cacache","npm"),("/.gradle/caches","Gradle"),("/Library/Caches/org.swift.swiftpm","SwiftPM")]),
        .init(id:"docker",title:"Docker",detail:dm("Lokaler Dienst"),step:dm("Prüfe Images und Build-Cache im lokalen Docker-Dienst. Container, Volumes und Docker.raw bleiben erhalten."),
              roots:[("/com.docker.docker/Data/vms/0/data/Docker.raw","Docker.raw")])
    ]
    static var ids: [String] { all.map(\.id) }
    static let classic = LocalProvider(id:"lightroom-classic",title:"Lightroom Classic",detail:dm("Katalog"),
        step:dm("Prüfe den Katalog und die Vorschauen nur in Lightroom Classic. Entferne im Finder keine Dateien."),roots:[])
    static func photoLibrary(_ path: String) -> Bool {
        (path+"/").contains(".lrlibrary/") || classic.match(path) != nil
    }
    static func owner(_ path: String) -> LocalProvider? {
        if classic.match(path) != nil { return classic }
        return all.first { $0.match(path) != nil }
    }
    static func subject(_ p: LocalProvider,_ db: AgentStore) -> String { "app_"+digest([db.archiveID,p.id]).prefix(24) }
}
