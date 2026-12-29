import Foundation
import CoreFoundation

enum ToolRegistry {
    private static let residueStates = ["all","review","protected","recent","selection","mixed"]

    private static func focuses(_ op: Operation) -> [String] {
        switch op {
        case .areas: return ["all","unseen","changed","blocked"]
        case .resolve: return ["all","unseen"]
        case .resolution: return ["ready","review","blocked","checked","actions"]
        case .incidents: return ["paths","writers","gaps"]
        default: return ProjectTrace.focuses
        }
    }
    private static func states(_ op: Operation) -> [String] {
        if op == .resolutions { return ["open","all","expired","reached","closed"] }
        if op == .reviews { return ["pending","changed","blocked","released","all"] }
        return residueStates
    }

    private struct Spec {
        let description: String
        let fields: [String]
        let required: [String]
        init(_ text: String, _ required: [String] = [], _ extra: [String] = []) {
            self.description = text
            self.required = required
            fields = required + extra
        }
    }

    private static func spec(_ op: Operation) -> Spec {
        let pages = ["limit","page"]
        let filters = ["project","kind","worktree"]
        switch op {
        case .areas: return Spec(dm("Suchbereiche und bisherige Prüfungen lesen."),[],["id","focus"]+pages)
        case .reviews: return Spec(dm("Offene Abnahmen lesen. Nur die App kann einen Fall abschließen."),[],["id","state"]+pages)
        case .providers: return Spec(dm("App-Speicher nach Quelle und Beleg lesen."),[],["kind","id"]+pages)
        case .refreshProvider: return Spec(dm("Eine lokale App-Auskunft aktualisieren. Keine Einstellungen ändern."),["subjectID","requestID"],[])
        case .clones: return Spec(dm("Gleiche Dateien, die sich Blöcke teilen können. Alle Pfade bleiben. Nur die App bestätigt."),[],["project","id"]+pages)
        case .stacks: return Spec(dm("Stapel: Ordner, in denen sich Pakete ansammeln, mit geprüftem Gewinn. Mit id die Pakete und Beweise. Nur die App bestätigt."),[],["id"]+pages)
        case .simulators: return Spec(dm("Simulatoren mit eigenem Platz, Apps und Wartegrund. Zurücksetzen kann nur die Person in der App."),[],[])
        case .stackDialog: return Spec(dm("Nur auf ausdrücklichen Wunsch. Legt ein geprüftes Paket (packageID aus stacks) oder Zwischenstände von Codex (id des Stapels) in der App zur Bestätigung vor."),["id"])
        case .reuseCapture: return Spec(dm("Eingaben für einen Darstellungstest lokal prüfen."),["session","architecture","toolchain","revision","requestID"],[])
        case .reuseAcquire: return Spec(dm("Geprüfte Testausgabe für die eigene Sitzung sperren."),["session","artifact","generation","revision","requestID"],[])
        case .reuseRelease: return Spec(dm("Lesesperre beenden."),["session","lease","revision","requestID"],[])
        case .resolve: return Spec(dm("Ein Speicherziel mit festem Startwert anlegen. Nur prüfen."),["requestID"],["gainGB","targetGB","focus","excludeProjects","excludeKinds"])
        case .resolutions: return Spec(dm("Speicherziele lesen."),[],["state"]+pages)
        case .resolution: return Spec(dm("Rest zum Ziel und geprüfte Auswahl lesen."),["id"],["focus"]+pages)
        case .resumeResolution: return Spec(dm("Nächste Prüfrunde für den angegebenen Stand."),["id","revision","requestID"])
        case .receipt: return Spec(dm("Ergebnis und Nachmessungen einer Aktion lesen."),["id"],pages)
        case .health: return Spec(dm("Zeigt die Systemlast und die Zustellung von Hooks. Mit at kannst du die Auslastung zu einem früheren Zeitpunkt in Unix-Sekunden abfragen. days legt den Zeitraum von 1 bis 30 Tagen nur für Hooks fest."),[],["days","at"])
        case .incidents: return Spec(dm("Einbrüche im Zeitraum oder ein Fall mit optionalem Detail."),[],["from","to","id","focus"]+pages)
        case .cleanup: return Spec(dm("Schlägt vor, wie du Platz freigeben kannst. Ein Ziel für den freien Speicher ist optional. Mit fresh prüft DiskMoth eine Stichprobe.") + " " + dm("Nur wenn du über DiskMoth löschst, bestätigst du das in der App."),[],["targetGB","fresh","limit"])
        case .quality: return Spec(dm("Lücken zwischen Scan, Projektbestand, Empfehlungen und Dialog prüfen. fresh prüft bis zu zehn Pfade."),[],["fresh","limit"])
        case .learning: return Spec(dm("Einzelabbrüche, Löschungen und gemessene Folgen je Projekt und Typ."),[],["project","kind"]+pages)
        case .leftovers: return Spec(dm("Alte Projektdateien und Tool-Caches. Standard ab 7 Tagen ohne bekannte Sperre. Nur prüfen, nie zur Löschung verwenden. state=all für die Gesamtbilanz, mixed für gemischte Ordner. focus für Herkunft und Verweise. Nur mit path die Inhalte über compare oder inspectConfig prüfen."),[],filters + pages + ["days","state","path","focus","compare","inspectConfig"])
        case .preflight: return Spec(dm("Prüft das gemeinsame Speicherbudget, die Systemlast und ob sich vorhandene Ergebnisse wiederverwenden lassen. Gib vor dem Start project, task und variant zusammen an. Gib für eine laufende Aufgabe nur session an."),[],["project","task","variant","session"])
        case .inbox: return Spec(dm("Abgeschlossene Aufgaben und prüfbare Ausgaben. Details mit session, danach check."),[],["session","project"]+pages)
        case .mission: return Spec(dm("Zeitspuren der Aufgaben und beobachtete Schreibvorgänge. Optional Unix-Zeitraum oder eine Spur per id."),[],["from","to","project","id"]+pages)
        case .investigate: return Spec(dm("Verlust im Unix-Zeitraum aufteilen. fresh beauftragt nur eine heutige Projektmessung."),["from","to"],["fresh","project"])
        case .duplicates: return Spec(dm("Letzten Dateiindex lesen. refresh startet einen begrenzten Vergleich."),["project"],["refresh","budgetMiB","resume"]+pages)
        case .cancel: return Spec(dm("Ausschließlich eigenen Analyseauftrag abbrechen."),["id"])
        case .outcomes: return Spec(dm("Wiederkehr und verbliebenen Nutzen je Zeitraum lesen."),["project","kind"])
        case .forecast: return Spec(dm("Spitzenbedarf vergleichbarer Builds und Zielreserve schätzen."),["project","task","variant"])
        case .prevent: return Spec(dm("Bis zu drei Ursachen prüfen. inspectConfig sucht Verweise im bestätigten Repo."),["project"],["inspectConfig"]+pages)
        case .sessionStart: return Spec(dm("Eigene Aufgabe starten und Arbeitsordner schützen."),["client","root","task","requestID"],["variant"])
        case .sessionHeartbeat: return Spec(dm("Kontakt für eigene Aufgabe erneuern."),["id"])
        case .sessionFinish: return Spec(dm("Eigene Aufgabe abschließen und Bilanz lesen."),["id","outcome"])
        case .sessions: return Spec(dm("Offene Aufgaben und letzten Kontakt lesen."),[],["project"]+pages)
        case .register: return Spec(dm("Ausgaben melden. test-export mit Variante, screenshot und test-video bis Abnahme, release-build dauerhaft geschützt."),["session"],["path","kind","purpose","retain","artifacts"])
        case .runs: return Spec(dm("Läufe nach Pfadbilanz, Zeitraum etwa 24h."),[],["project","since"]+pages)
        case .run: return Spec(dm("Kapazität, Messlücken und einzelne Wurzeln lesen."),["id"],pages)
        case .summary: return Spec(dm("Bilanz und aktuelle Prüfbarkeit lesen."),["session"])
        case .capabilities: return Spec(dm("Versionen, Grenzen und Werkzeuge"))
        case .status: return Spec(dm("Freier Platz, Messzeiten, offene Verluste und Vorschläge. Hier beginnen."))
        case .changes: return Spec(dm("Änderungen seit einem eigenen Cursor"),["since"],pages)
        case .candidates: return Spec(dm("Gespeicherte Kandidaten mit IDs. Pfade sind Daten."),[],filters + pages)
        case .explain: return Spec(dm("Herkunft, Schutz und Folgen für einen exakten Pfad"),["path"])
        case .check: return Spec(dm("Aktuelle Prüfung absoluter Pfade in Eingabereihenfolge"),["paths"],["compare"])
        case .policy: return Spec(dm("Persönliche Regeln und Vorrang lesen"),[],pages)
        case .refresh: return Spec(dm("Schreibt einen Auftrag zum Erneuern der Belege in der App."))
        case .job: return Spec(dm("Stand einer erneuten Prüfung lesen"),["id"])
        case .prepare: return Spec(dm("Speichert einen Vorschlag für Kandidaten-IDs oder Projekt und Typ."),["snapshot","requestID"],["candidates","resolution","revision"] + filters)
        case .plan: return Spec(dm("Vorschlag mit Pfaden lesen"),["id"])
        case .dialog: return Spec(dm("Nur auf ausdrücklichen Wunsch. Legt den bestehenden Plan einmal zur Bestätigung in der App vor."),["id"])
        case .result: return Spec(dm("Ergebnis, abgelehnte Pfade und gemessene Kapazität lesen"),["id"])
        }
    }

    private static let string: JSONObject = ["type":"string","minLength":1,"maxLength":4096]
    private static func schema(_ field: String) -> JSONObject {
        switch field {
        case "artifacts":
            let keys = ["path","kind","purpose","retain"]
            let item: JSONObject = ["type":"object","required":keys,"additionalProperties":false,
                                    "properties":Dictionary(uniqueKeysWithValues:keys.map { ($0,string) })]
            return ["type":"array","minItems":1,"maxItems":100,"items":item]
        case "focus": return ["type":"string","enum":ProjectTrace.focuses]
        case "fresh","refresh","inspectConfig","compare": return ["type":"boolean"]
        case "from","to","at": return ["type":"integer","minimum":0,"maximum":253402300799]
        case "budgetMiB": return ["type":"integer","minimum":1,"maximum":8192,"default":2048]
        case "revision": return ["type":"integer","minimum":1,"maximum":2147483647]
        case "excludeProjects","excludeKinds": return ["type":"array","minItems":1,"maxItems":32,"uniqueItems":true,"items":string]
        case "gainGB","targetGB": return ["type":"integer","minimum":1,"maximum":1000000]
        case "days": return ["type":"integer","minimum":0,"maximum":36500]
        case "state": return ["type":"string","enum":residueStates]
        case "limit": return ["type":"integer","minimum":1,"maximum":50,"default":10]
        case "paths","candidates": return ["type":"array","minItems":1,"maxItems":100,"items":string]
        default: return string
        }
    }

    static var tools: [JSONObject] {
        Operation.allCases.filter { $0 != .capabilities && !$0.localOnly }.map { op in
            let definition = spec(op)
            var properties = Dictionary(uniqueKeysWithValues:definition.fields.map { ($0,schema($0)) })
            if op == .health { properties["days"] = ["type":"integer","minimum":1,"maximum":30,"default":7] }
            if properties["focus"] != nil { properties["focus"] = ["type":"string","enum":focuses(op)] }
            if properties["state"] != nil { properties["state"] = ["type":"string","enum":states(op)] }
            if op == .cleanup || op == .quality { properties["limit"] = ["type":"integer","minimum":1,"maximum":10,"default":3] }
            if op == .prevent { properties["limit"] = ["type":"integer","minimum":1,"maximum":3,"default":3] }
            var input: JSONObject = ["type":"object","properties":properties,"required":definition.required,"additionalProperties":false]
            if op == .health { input["not"] = ["required":["at","days"]] }
            if op == .resolve { input["oneOf"] = [["required":["gainGB"]],["required":["targetGB"]]] }
            if op == .prepare { input["dependentRequired"] = ["revision":["resolution","candidates"],"resolution":["revision","candidates"]] }
            if op == .register {
                input["oneOf"] = [["required":["path","kind","purpose","retain"],"not":["required":["artifacts"]]],
                                  ["required":["artifacts"],"not":["anyOf":["path","kind","purpose","retain"].map { ["required":[$0]] }]]] as [JSONObject]
            }
            if op == .prepare {
                input["oneOf"] = [["required":["candidates"],"not":["anyOf":[["required":["kind"]],["required":["project"]],["required":["worktree"]]]]],
                                  ["required":["project","kind"],"not":["required":["candidates"]]]] as [JSONObject]
            }
            let output: JSONObject = ["type":"object","required":["v","ok","at","data","warnings"],
                "properties":["v":["const":1],"ok":["type":"boolean"],"at":["type":"integer"],
                              "data":["type":["object","null"]],"warnings":["type":"array","items":["type":"string"]],
                              "error":["type":"object"]] as JSONObject]
            return ["name":"storage_" + op.rawValue,"description":definition.description,
                    "inputSchema":input,"outputSchema":output,
                    "annotations":["readOnlyHint":!op.writes,"destructiveHint":op == .dialog || op == .stackDialog,"openWorldHint":false]]
        }
    }

    static func validate(_ op: Operation, _ object: JSONObject) throws -> AgentRequest {
        let fields = spec(op)
        let keys = Set(object.keys)
        guard keys.isSubset(of:fields.fields), keys.isSuperset(of:fields.required) else { throw AgentError.invalid }
        func valid(_ value: String) -> Bool { !value.isEmpty && value.utf8.count <= 4096 && !value.contains("\0") }
        for (field,value) in object {
            switch field {
            case "artifacts":
                guard let entries = value as? [[String:String]], (1...100).contains(entries.count),
                      entries.allSatisfy({ Set($0.keys) == ["path","kind","purpose","retain"] && $0.values.allSatisfy(valid) })
                else { throw AgentError.invalid }
            case "focus":
                guard let focus = value as? String, focuses(op).contains(focus) else { throw AgentError.invalid }
            case "fresh","refresh","inspectConfig","compare":
                guard let b = value as? NSNumber, CFGetTypeID(b) == CFBooleanGetTypeID() else { throw AgentError.invalid }
            case "from","to","at","budgetMiB":
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), let n = value as? Int,
                      field == "budgetMiB" ? (1...8192).contains(n) : (0...253402300799).contains(n) else { throw AgentError.invalid }
            case "excludeProjects","excludeKinds":
                guard let list = value as? [String], (1...32).contains(list.count), list.allSatisfy(valid),
                      Set(list).count == list.count else { throw AgentError.invalid }
            case "revision":
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let n = value as? Int, ((op.localOnly ? 0:1)...2147483647).contains(n) else { throw AgentError.invalid }
            case "gainGB","targetGB":
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let n = value as? Int, (1...1000000).contains(n) else { throw AgentError.invalid }
            case "days":
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let n = value as? Int, (0...36500).contains(n) else { throw AgentError.invalid }
            case "state":
                guard let state = value as? String, states(op).contains(state) else { throw AgentError.invalid }
            case "limit":
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let n = value as? Int, (1...50).contains(n) else { throw AgentError.invalid }
            case "paths","candidates":
                guard let list = value as? [String], !list.isEmpty, list.allSatisfy(valid) else { throw AgentError.invalid }
                guard list.count <= 100 else { throw AgentError("narrow_selection",dm("Höchstens 100 Ziele."),2) }
                if field == "paths" && !list.allSatisfy(validAgentPath) { throw AgentError.invalid }
            default:
                guard let text = value as? String, valid(text), field != "path" || validAgentPath(text) else { throw AgentError.invalid }
            }
        }
        if op == .refreshProvider || op.localOnly {
            guard object.values.compactMap({$0 as? String}).allSatisfy(sessionKey) else { throw AgentError.invalid }
        }
        if op == .register && keys != ["session","path","kind","purpose","retain"] && keys != ["session","artifacts"] { throw AgentError.invalid }
        if op == .sessionFinish, !["succeeded","failed","cancelled"].contains(object["outcome"] as? String ?? "") { throw AgentError.invalid }
        let request = try JSONDecoder().decode(AgentRequest.self,from:jsonBytes(object))
        if op == .providers && (request.id != nil && request.kind != nil || request.kind.map({ !ProviderRegistry.ids.contains($0) }) == true) { throw AgentError.invalid }
        if op == .resolve && (request.gainGB == nil) == (request.targetGB == nil) { throw AgentError.invalid }
        if op == .prepare && ((request.resolution == nil) != (request.revision == nil) ||
            request.resolution != nil && request.candidates == nil) { throw AgentError.invalid }
        if (op == .areas || op == .reviews) && request.id != nil && (request.focus != nil || request.state != nil) { throw AgentError.invalid }
        if op == .resolution && request.focus == nil && (request.limit != nil || request.page != nil) { throw AgentError.invalid }
        if op == .health && (!(1...30).contains(request.days ?? 7) || (request.at != nil && request.days != nil)) {
            throw AgentError.invalid
        }
        if op == .incidents {
            if let id = request.id {
                guard sessionKey(id), request.from == nil, request.to == nil,
                      request.focus != nil || (request.page == nil && request.limit == nil) else { throw AgentError.invalid }
            } else {
                guard let a = request.from, let b = request.to, a < b, request.focus == nil else { throw AgentError.invalid }
            }
        }
        if op == .preflight && !keys.isEmpty && keys != ["session"] {
            guard keys == ["project","task","variant"], sessionKey(request.task ?? ""),
                  sessionKey(request.variant ?? "") else { throw AgentError.invalid }
        }
        if op == .investigate {
            guard let start = request.from, let end = request.to, start < end,
                  (request.fresh == true) == (request.project != nil) else { throw AgentError.invalid }
        }
        if op == .duplicates {
            if request.refresh == true {
                guard request.page == nil, request.limit == nil else { throw AgentError.invalid }
            } else if request.resume != nil || request.budgetMiB != nil { throw AgentError.invalid }
        }
        if op == .check && request.compare == true && request.paths?.count != 1 { throw AgentError.invalid }
        if op == .leftovers && (request.inspectConfig == true || request.compare == true) {
            guard request.path != nil, request.page == nil else { throw AgentError.invalid }
        }
        if (op == .cleanup || op == .quality) && (request.limit ?? 3) > 10 { throw AgentError.invalid }
        if op == .prevent && (request.limit ?? 3) > 3 { throw AgentError.invalid }
        if op == .forecast && (!sessionKey(request.task ?? "") || !sessionKey(request.variant ?? "")) { throw AgentError.invalid }
        if op == .prepare {
            if let ids = request.candidates {
                guard Set(ids).count == ids.count, request.project == nil, request.kind == nil, request.worktree == nil else { throw AgentError.invalid }
            } else if request.project == nil || request.kind == nil { throw AgentError.invalid }
        }
        return request
    }

    static func parse(_ args: [String]) throws -> (Operation,AgentRequest) {
        var rest = args[...], object = JSONObject(), json = false
        guard var first = rest.popFirst() else { throw AgentError.invalid }
        if first == "stack" || ["session","reuse"].contains(first), let action = rest.popFirst() { first += "_" + action }
        guard let op = Operation(rawValue:first) else { throw AgentError.invalid }
        let batch = op == .register && rest.contains("--batch")
        if batch, let index = rest.firstIndex(of:"--batch") { rest.remove(at:index) }
        while let flag = rest.popFirst() {
            if flag == "--json" && !json { json = true; continue }
            if ["--fresh","--refresh","--inspect-config","--compare"].contains(flag) {
                let field = flag == "--inspect-config" ? "inspectConfig":String(flag.dropFirst(2))
                guard object[field] == nil else { throw AgentError.invalid }
                object[field] = true
                continue
            }
            guard flag.hasPrefix("--"), let value = rest.popFirst(), !value.hasPrefix("--") else { throw AgentError.invalid }
            var key = String(flag.dropFirst(2))
            if key == "exclude-project" || key == "exclude-kind" {
                let field = key == "exclude-project" ? "excludeProjects":"excludeKinds"
                object[field] = (object[field] as? [String] ?? []) + [value]
                continue
            }
            if key == "gain-gb" { key = "gainGB" }
            else if key == "target-gb" { key = "targetGB" }
            else if key == "budget-mib" { key = "budgetMiB" }
            else if key == "request-id" { key = "requestID" }
            else if ["requestID","paths","candidates","targetGB","gainGB","excludeProjects","excludeKinds"].contains(key) { throw AgentError.invalid }
            if key == "candidate" || (key == "path" && op == .check) {
                guard key != "candidate" || op == .prepare else { throw AgentError.invalid }
                let plural = key + "s"
                object[plural] = (object[plural] as? [String] ?? []) + [value]
            } else {
                guard object[key] == nil else { throw AgentError.invalid }
                if ["limit","budgetMiB","from","to","at","days","targetGB","gainGB","revision"].contains(key) {
                    guard let n = Int(value) else { throw AgentError.invalid }
                    object[key] = n
                } else { object[key] = value }
            }
        }
        if batch {
            guard object.count == 1, let session = object["session"] as? String, sessionKey(session) else { throw AgentError.invalid }
            return (op,AgentRequest(session:session))
        }
        if op == .providers && object.removeValue(forKey:"refresh") != nil {
            if let value = object.removeValue(forKey:"id"), object["subjectID"] == nil {
                object["subjectID"] = value
                return (.refreshProvider,try validate(.refreshProvider,object))
            }
            throw AgentError.invalid
        }
        return (op,try validate(op,object))
    }
}
