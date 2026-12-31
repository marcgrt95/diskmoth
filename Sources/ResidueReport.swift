import Foundation

/// Read-only inventory, never a set of deletion candidates or a reclaim estimate.
struct ResidueReport: Codable {
    struct Row: Codable {
        let path: String
        let project: String
        let worktree: String?
        let kind: String
        let allocatedBytes: Int64
        let files: Int
        let newest: Int?
        let ageDays: Int?
        let state: String
        let reason: String
        let oldBytes30: Int64
        var trace: ProjectTrace?
        var videos: ResidueIndex.Videos?
        var requiresPolicyCheck: Bool?
    }

    struct Summary: Codable {
        let scanAt: Int
        let evidenceAt: Int?
        let indexedBytes: Int64
        let reviewCount: Int
        let reviewBytes: Int64
        let older30Bytes: Int64
        let protectedBytes: Int64
        let omittedBytes: Int64
        let omittedFiles: Int
        let coverageGaps: Int
        let inventoryGaps: Int
        var traced: Int = 0
        var sampled: Int = 0
        var concurrent: Int = 0
        var changed: Int = 0
        var shared: Int = 0
        var unknown: Int = 0
        var supplements: Int?
        var gitProgress: GitInspection?
        var otherLimits = false
        var inspectionLimited = false
        let incomplete: Bool
    }

    var labels: [String:[String]]? = nil
    var messages: [String:String]? = nil
    let id: String
    let summary: Summary
    let sessionStorage: [String:SessionStorage]?
    let rows: [Row]
    let skippedLinks: Int
    let sharedNames: Int

    static let kinds: [String:[String]] = [
        "environment":[dm("Python-Umgebung"),dm("Prüfe die Python-Version, die zugehörige Lockdatei und die lokalen Pakete.")],
        "copy":[dm("Temporäre Projektkopie"),dm("Prüfe, woher die Kopie stammt und ob du alle Änderungen gesichert hast.")],
        "partial":[dm("Unvollständige Übertragung"),dm("Prüfe im ursprünglichen Programm, ob der Download noch läuft oder sich fortsetzen lässt.")],
        "model":[dm("Lokales KI-Modell"),dm("Prüfe, welche Projekte das Modell nutzen, ob du es offline brauchst und ob du es erneut laden kannst.")],
        "godot":[dm("Godot-Importe und Editorcache"),dm("Prüfe die Quelldateien und die Projektdatei. Godot kann die importierten Dateien neu erzeugen.")],
        "xcode":[dm("Xcode- und Swift-Zwischenstände"),dm("Prüfe das Projekt und laufende Builds. Kannst du die Dateien in Xcode neu erstellen?")],
        "web":[dm("Web-Builds und Caches"),dm("Prüfe, ob ein Build die Dateien erneut erzeugen kann oder ein Server sie noch nutzt.")],
        "packages":[dm("Installierte Pakete und Umgebungen"),dm("Prüfe die Lockdatei, die lokalen Pakete und ob die Installation noch funktioniert.")],
        "python":[dm("Python- und Testcaches"),dm("Vergleiche den Bytecode und die zwischengespeicherten Testdaten mit den vorhandenen Quelldateien.")],
        "compiled":[dm("Build-Ordner"),dm("Prüfe das Build-Skript, den Git-Status und lokal hinzugefügte Dateien.")],
        "binary":[dm("Kompilierte Dateien"),dm("Vergleiche die Dateien mit dem Build. Hier können auch eingebundene Bibliotheken liegen.")],
        "bundle":[dm("Apps, Symbole und Testresultate"),dm("Prüfe, ob die Abnahme noch aussteht und ob du die Dateien oder Debug-Symbole aufbewahren musst.")],
        "archive":[dm("Pakete und Exporte"),dm("Prüfe, ob du eine weitere Kopie des Exports hast. DiskMoth hat den Inhalt des Archivs nicht geprüft.")],
        "tests":[dm("Testberichte und Screenshots"),dm("Prüfe, ob hier Referenzbilder liegen oder noch eine Abnahme aussteht.")],
        "review":[dm("Prüfläufe und Artefakte"),dm("Prüfe die Abnahme, deine Änderungen und welche Belege dir danach noch bleiben.")],
        "scratch":[dm("Temporäre Arbeitsdaten"),dm("Prüfe, ob hier eigene Dateien oder Versuche liegen, die du noch brauchst.")],
        "logs":[dm("Protokolle und Profile"),dm("Prüfe, ob die Fehlersuche oder die Abnahme noch läuft.")],
        "tool-cache":[dm("Werkzeug-Caches"),dm("Prüfe die Dateien im Paketmanager. Andere Projekte brauchen möglicherweise dieselben Daten.")],
        "git":[dm("Git-Historie"),dm("Verwalte diese Daten nur mit Git. Entferne keine einzelnen Objekte.")],
        "other":[dm("Weitere Projektdateien"),dm("Behalte die Quelldateien und alles, was du nicht zuordnen kannst.")],
        "managed":[dm("Verwaltete Daten und Sicherungen"),dm("Prüfe die Daten nur im zugehörigen Programm.")],
        "protected":[dm("Geschützte Inhalte"),dm("Behalte persönliche und sensible Inhalte.")]
    ]

    static let reasons = [
        "reference":dm("Ein anderer Arbeitsordner verweist auf diese Daten."),
        "git_pending":dm("DiskMoth prüft den Git-Stand im Hintergrund weiter. Bis dahin bleiben die Dateien geschützt."),
        "git_unknown":dm("DiskMoth konnte den Git-Index nicht vollständig prüfen. Kläre den Git-Stand und miss erneut."),
        "versioned":dm("Git verwaltet Dateien in diesem Ordner."),
        "copy":dm("Änderungen an dieser temporären Projektkopie gibt es möglicherweise nur hier."),
        "activity":dm("Bei der Prüfung war das Projekt in Gebrauch oder kurz zuvor geändert worden."),
        "incomplete":dm("Der Scan konnte den Bereich nicht vollständig erfassen."),
        "policy":dm("Eine Schutzregel greift oder eine Abnahme steht noch aus."),
        "linked":dm("Mindestens eine Datei besitzt mehrere Hardlinks."),
        "reserved":dm("Geschützter Bestand."),
        "selected":dm("Die Auswahl enthält diese Daten bereits. Prüfe sie vor dem Löschen erneut."),
        "unverified":dm("DiskMoth hat noch nicht erneut geprüft, ob die Dateien in Gebrauch sind."),
        "unknown_age":dm("Zeitstempel fehlen oder liegen in der Zukunft."),
        "new":dm("Seit dem Erstellen oder der letzten Änderung sind weniger als sieben Tage vergangen."),
        "inspect":dm("Alter und Dateityp geben nur Hinweise. Prüfe Nutzung, Git-Stand und Inhalt einzeln."),
        "changed":dm("Seit dem Scan wurde hier aufgeräumt. Miss erneut.")
    ]

    init?(scan: Scan, index: ResidueIndex?, advice: Advice?, protection: Protection, options: [CleanupPlan.Option], actions: [ActionRecord]) {
        guard let index, index.id == scan.residueID, index.at == scan.at else { return nil }
        let evidence = advice.flatMap { $0.scanAt == scan.at && $0.residueID == index.id && $0.busyRoots != nil ? $0 : nil }
        let busy = Set(evidence?.busyRoots ?? [])
        let selected = Set(options.map(\.path))
        let guardedPaths = Set(((advice?.measures ?? []) + (advice?.protected ?? [])).filter {
            $0.action == "delete"
        }.flatMap { $0.members.filter { $0.verdict == "geschützt" }.map(\.path) })
        // Match protected descendants and ancestors, without a quadratic scan.
        func canonical(_ path: String) -> String { readablePath(path).lowercased().precomposedStringWithCanonicalMapping }
        let guardedRoots = Set(guardedPaths.map(canonical))
        var guardedParents = Set<String>()
        for item in guardedRoots {
            var ancestor = item
            while ancestor.count > 1 && guardedParents.insert(ancestor).inserted {
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
        }
        let since = actions.filter { $0.at >= scan.at && $0.kind == "delete" }.flatMap(\.paths)
        let gaps = Set(scan.denied.map(\.path))
        let incomplete = scan.incomplete || scan.deniedCount > scan.denied.count
        let roots = Set(index.parts.map { $0.key.location.root })
        var inventoryGaps = 0
        var affected = Set<String>()
        for gap in gaps {
            var path = gap
            var relevant = ProjectRoot(gap) != nil || ResidueCollector.knownTool(gap) != nil
            while path.count > 1 {
                if roots.contains(path) { relevant = true }
                affected.insert(path)
                path = (path as NSString).deletingLastPathComponent
            }
            if relevant { inventoryGaps += 1 }
        }
        var storage = [String:SessionStorage]()
        var result = [Row]()
        var total: Int64 = 0, review: Int64 = 0, old: Int64 = 0, guarded: Int64 = 0, count = 0
        var omitted = index.omittedBytes, omittedFiles = index.omittedFiles
        for part in index.parts {
            let key = part.key, path = key.path
            guard validAgentPath(path), !privateAgentPath(path), isUnder(path,key.location.root),
                  validAgentPath(key.location.root), Self.kinds[key.kind] != nil, part.bytes > 0 else {
                omitted += max(0,part.bytes); omittedFiles += part.files
                continue
            }
            func hasAncestor(_ path: String, in roots: Set<String>) -> Bool {
                guard !roots.isEmpty else { return false }
                var prefix = path[...]
                while let slash = prefix.lastIndex(of:"/") {
                    if roots.contains(String(prefix)) { return true }
                    prefix = prefix[..<slash]
                }
                return roots.contains("/")
            }
            let blocked: Bool
            if guardedRoots.isEmpty { blocked = false }
            else {
                let name = canonical(path)
                blocked = guardedParents.contains(name) || hasAncestor(name,in:guardedRoots)
            }
            let denied = affected.contains(path) || hasAncestor(path,in:gaps)
            let listed = hasAncestor(path,in:selected)
            let age = !part.unknownTime && part.newest > 0 && part.newest <= scan.at ? (scan.at - part.newest)/86400 : nil
            var trace = index.inspectionVersion == 1 ? part.trace : nil
            let reason: String
            if ["git","managed","other","protected"].contains(key.kind) { reason = "reserved" }
            else if denied || incomplete || trace?.interrupted == true { reason = "incomplete" }
            else if trace?.references != nil { reason = "reference" }
            else if trace?.git == "unknown" { reason = part.pendingGit == nil ? "git_unknown" : "git_pending" }
            else if trace?.git == "tracked" { reason = "versioned" }
            else if trace?.temporary == true { reason = "copy" }
            else if protection.decision(path,kind:key.kind,eligible:true).verdict == "protected" { reason = "policy" }
            else if part.linked { reason = "linked" }
            else if evidence == nil { reason = "unverified" }
            else if busy.contains(key.location.root) { reason = "activity" }
            else if since.contains(where:{ overlaps(path,$0) }) { reason = "changed" }
            else if blocked { reason = "policy" }
            else if age == nil { reason = "unknown_age" }
            else if listed { reason = "selected" }
            else if (age ?? 0) < 7 { reason = "new" }
            else { reason = "inspect" }
            let state: String
            switch reason {
            case "inspect": state = "review"; review += part.bytes; count += 1
            case "new": state = "recent"
            case "selected": state = "selection"
            default: state = "protected"; guarded += part.bytes
            }
            if key.kind == "managed", let logs = part.sessionStorage,
               let tool = SessionStorage.roots[key.location.worktree ?? ""] {
                storage[tool,default:SessionStorage()].merge(logs)
            }
            total += part.bytes
            if state == "review" || state == "recent" { old += part.oldBytes30 }
            trace?.classify(kind:key.kind)
            if reason == "git_pending" {
                trace?.finding = reason
                trace?.next = Self.reasons[reason]
            }
            result.append(Row(path:path,project:key.location.project,worktree:key.location.worktree,kind:key.kind,
                allocatedBytes:part.bytes,files:part.files,newest:age == nil ? nil : part.newest,ageDays:age,
                state:state,reason:reason,oldBytes30:part.oldBytes30,trace:trace,videos:part.videos,
                requiresPolicyCheck:reason == "policy" && !part.linked && !listed && age != nil &&
                    !busy.contains(key.location.root) && !since.contains(where:{ overlaps(path,$0) }) ? true:nil))
        }
        let details = result.compactMap(\.trace)
        sessionStorage = index.supplements == ResidueIndex.supplementVersion ? storage : nil
        let progress = GitInspection.progress(index)
        let otherLimits = index.limited == true || index.inspectionVersion != 1
        summary = Summary(scanAt:scan.at,evidenceAt:evidence?.at,indexedBytes:total,reviewCount:count,reviewBytes:review,
                          older30Bytes:old,protectedBytes:guarded,omittedBytes:omitted,omittedFiles:omittedFiles,
                          coverageGaps:scan.deniedCount,inventoryGaps:inventoryGaps,
                          traced:details.filter { $0.origin != nil && !$0.matches("unknown") }.count,
                          sampled:details.filter { $0.matches("sampled") }.count,
                          concurrent:details.filter { $0.matches("concurrent") }.count,
                          changed:details.filter { $0.matches("changed") }.count,
                          shared:details.filter { $0.matches("shared") }.count,
                          unknown:details.filter { $0.matches("unknown") }.count,
                          supplements:index.supplements,
                          gitProgress:progress,otherLimits:otherLimits,
                          inspectionLimited:otherLimits || progress.pending > 0 || progress.unavailable > 0,
                          incomplete:incomplete || omittedFiles > 0 || scan.deniedCount > 0 || scan.vanished > 0)
        id = index.id
        rows = result
        skippedLinks = index.skippedLinks
        sharedNames = index.sharedNames
    }

    func filtered(_ args: AgentRequest) -> [Row] {
        let days = args.days ?? (args.focus == nil && args.state == nil && args.path == nil ? 7 : 0)
        let matches = rows.filter { row in
            if let focus = args.focus, row.trace?.matches(focus) != true { return false }
            if let path = args.path, row.path != path { return false }
            if let project = args.project, row.project != project { return false }
            if let kind = args.kind, row.kind != kind { return false }
            if let worktree = args.worktree, row.worktree != worktree { return false }
            if let state = args.state {
                if state == "mixed" {
                    guard row.state == "review" || row.state == "recent",
                          row.oldBytes30 > 0, row.oldBytes30 < row.allocatedBytes else { return false }
                } else if state != "all" && row.state != state { return false }
            } else if args.focus == nil && args.path == nil && row.state != "review" && row.state != "recent" { return false }
            return days == 0 || (row.ageDays ?? -1) >= days
        }
        if args.state == "mixed" { return matches.sorted { $0.oldBytes30 > $1.oldBytes30 } }
        return matches
    }

    static func detail(_ row: Row, full: Bool = true) throws -> JSONObject {
        var projected = row
        if !full { projected.trace = nil }
        var item = try jsonValue(projected) as? JSONObject ?? [:]
        if let trace = row.trace {
            item["finding"] = trace.finding
            item["comparison"] = trace.comparison
            item["source"] = trace.origin?.evidence ?? "unknown"
            if let last = trace.writeSamples?.first {
                item["lastWritableOpen"] = ["app":last.app,"at":last.at] as JSONObject
            }
            if let delta = trace.deltaBytes, delta != 0 { item["deltaBytes"] = delta }
        }
        item["label"] = kinds[row.kind]?.first
        item["next"] = row.state == "protected" ? reasons[row.reason] : row.trace?.next ?? kinds[row.kind]?.last
        return item
    }
}

extension StorageView {
    func residues(using index: ResidueIndex? = nil) -> ResidueReport? {
        guard let scan else { return nil }
        return ResidueReport(scan:scan,index:index ?? archive.residue(for:scan),advice:advice,
                             protection:protection,options:cleanup?.options ?? [],actions:actions)
    }


    // Only on explicit lookup of an inventoried path. Neither Git nor a file
    // timestamp proves disposability. Don't expose process arguments or Git output.
    private func liveEvidence(_ path: String, index: ResidueIndex) -> JSONObject {
        guard let scan, index.id == scan.residueID,
              let location = index.parts.first(where:{ $0.key.path == path })?.key.location,
              validAgentPath(path), !privateAgentPath(path), isUnder(path,location.root) else { return ["state":"unavailable"] }
        let root = location.root
        guard DirectoryStamp.read(root) != nil,
              let resolved = realpath(path,nil) else { return ["state":"missing_or_unreadable"] }
        defer { Darwin.free(resolved) }
        var st = stat()
        guard readablePath(String(cString:resolved)) == path, lstat(path,&st) == 0,
              [S_IFDIR,S_IFREG].contains(st.st_mode & S_IFMT) else { return ["state":"changed"] }
        let activity = Activity.capture(under:[root])
        let users = activity.users(of:root)
        var info: JSONObject = ["at":activity.at,"state":"present",
            "type":st.st_mode & S_IFMT == S_IFDIR ? "directory":"file",
            "activity":!users.isEmpty ? "busy" : (activity.openFilesRead && activity.processListRead ? "no_open_handle" : "unknown"),
            "pathChangedAfterScan":max(st.st_mtimespec.tv_sec,st.st_ctimespec.tv_sec) > scan.at,
            "git":"unknown","grantsDeletion":false]
        // A lexical match in an arbitrary detected checkout is not authority to run Git there.
        guard let project = ProjectRoot(path), isUnder(root,project.path), path != root,
              GodotOutput.regular(root + "/.git") || DirectoryStamp.read(root + "/.git") != nil else { return info }
        func git(_ args: [String]) -> (status:Int32,output:Data)? {
            execute("/usr/bin/git",["--no-optional-locks","-c","core.fsmonitor=false","-C",root]+args,
                    timeout:3,environment:["GIT_TERMINAL_PROMPT":"0","GIT_NO_LAZY_FETCH":"1"])
        }
        let relative = String(path.dropFirst(root.count + 1))
        guard let top = git(["rev-parse","--show-toplevel"]), top.status == 0,
              String(decoding:top.output,as:UTF8.self).trimmingCharacters(in:.newlines) == root,
              let files = git(["--literal-pathspecs","ls-files","-z","--",relative]), files.status == 0 else { return info }
        if !files.output.isEmpty { info["git"] = "contains_tracked_files" }
        else if let result = git(["check-ignore","-q","--","./" + relative]), [0,1].contains(result.status) {
            info["git"] = result.status == 0 ? "ignored" : "untracked"
        }
        return info
    }

    func leftovers(_ args: AgentRequest) throws -> AgentResponse {
        guard let scan, let index = archive.residue(for:scan), let report = residues(using:index) else { throw AgentError("inventory_missing",dm("Projektbestand fehlt. In DiskMoth neu messen."),3) }
        let filtered = report.filtered(args)
        func size(_ row: ResidueReport.Row) -> Int64 { args.state == "mixed" ? row.oldBytes30 : row.allocatedBytes }
        let key = digest(["leftovers",report.id,stateDigest,String(index.gitRevision ?? 0),String(report.summary.evidenceAt ?? 0),
                          digest(filtered.map { $0.path + "/" + $0.kind + "/" + $0.state + "/" + $0.reason })])
        var response = try page(filtered,request:args,binding:key,token:token) { try ResidueReport.detail($0,full:args.path != nil) }
        if let path = args.path, !filtered.isEmpty {
            response["live"] = liveEvidence(path,index:index)
            if args.inspectConfig == true { response["configReferences"] = try InspectionDetails.references(path,db:database) }
            if args.compare == true { response["comparison"] = try InspectionDetails.compare(path,index:index) }
        }
        if args.page == nil && args.path == nil {
            struct Group: Hashable { let project, kind: String }
            let groups = Dictionary(grouping:filtered) { Group(project:$0.project,kind:$0.kind) }
            let totals = groups.map { group, rows in
                (group:group,count:rows.count,bytes:rows.reduce(Int64(0)) { $0 + size($1) })
            }.sorted {
                if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
                if $0.group.project != $1.group.project { return $0.group.project < $1.group.project }
                return $0.group.kind < $1.group.kind
            }
            response["topGroups"] = totals.prefix(5).map { item -> JSONObject in
                ["project":item.group.project,"kind":item.group.kind,"count":item.count,"allocatedBytes":item.bytes]
            }
        }
        response["summary"] = try jsonValue(report.summary)
        response["matchingBytes"] = filtered.reduce(Int64(0)) { $0 + size($1) }
        response["skippedLinks"] = report.skippedLinks
        response["sharedNames"] = report.sharedNames
        response["quality"] = dm("Belegte Blöcke je Gruppe, ohne separat ausgewiesene Untergruppen. Keine Löschfreigabe. Speichergewinn unbekannt.")
        if args.state == "mixed" {
            response["quality"] = dm("Summen zählen nur Dateien ab 30 Tagen in gemischten Gruppen. allocatedBytes pro Einzelgruppe umfasst auch neuere Dateien. Keine Löschfreigabe.")
        }
        var warnings = [String]()
        if report.summary.inspectionLimited { warnings.append("inspection_limited") }
        if report.summary.incomplete { warnings.append("partial_inventory") }
        if report.summary.evidenceAt == nil { warnings.append("activity_unverified") }
        return AgentResponse(response,warnings:warnings)
    }
}

// A read-only route into project checks. No plan IDs or reclaim estimate.
// The last inventory can be useful even when there is no session history.
struct ProjectPriorities: Codable {
    struct Option: Codable {
        let project, path, kind, basis, next: String
        let allocatedBytes: Int64
        let ageDays: Int?
        let activity: String
    }
    let scanAt: Int
    let items: [Option]
    let grantsDeletion: Bool
    let note: String
    let title: String

    init(report: ResidueReport, policy: Protection, db: AgentStore?, scan: Scan?) {
        scanAt = report.summary.scanAt
        grantsDeletion = false
        note = AgentScope.sizeNote
        title = AgentScope.heading
        var results = [Option]()
        let declarations = (try? db?.projectHandoffs(through:report.summary.scanAt)) ?? []
        let declared = Dictionary(declarations.map { ($0[0],$0) },uniquingKeysWith:{ _,_ in [] })
        let kinds: Set<String> = ["godot","xcode","web","python","compiled","bundle","scratch","tool-cache","packages","review","tests"]
        let ranked = report.rows.filter {
            kinds.contains($0.kind) && $0.allocatedBytes > 0 &&
            (["inspect","new","unverified"].contains($0.reason) || $0.requiresPolicyCheck == true) && $0.videos == nil &&
            $0.trace?.matches("failed") != true && $0.trace?.changedAfterRun != true && $0.trace?.references == nil &&
            $0.trace?.matches("concurrent") != true && $0.trace?.matches("shared") != true
        }.sorted {
            if $0.allocatedBytes != $1.allocatedBytes { return $0.allocatedBytes > $1.allocatedBytes }
            return ($0.path,$0.kind) < ($1.path,$1.kind)
        }
        for row in ranked.prefix(80) {
            let path = row.path
            guard !privateAgentPath(path), validAgentPath(path),
                  !results.contains(where:{ overlaps($0.path,path) }),
                  row.trace?.lacksManifest != true || declared[path] != nil,
                  let stamp = ArtifactStamp.read(path), stamp.modified <= report.summary.scanAt,
                  let project = ProjectRoot(path), project.path != path,
                  !StackMarks.marked(path,upTo:project.path) else { continue }
            let decision = policy.decision(path,kind:row.kind,eligible:true)
            let scoped = row.requiresPolicyCheck == true
            if scoped {
                guard let scan, policy.ownerCanReview(path,codes:decision.reasonCodes,scan:scan) else { continue }
            } else if decision.verdict != "candidate" { continue }
            var kept = false
            RuleIndex.walk(path) { name in
                guard isUnder(name,project.path) else { return }
                var info = stat()
                if lstat(name+"/.keep",&info) == 0 || (errno != ENOENT && errno != ENOTDIR) { kept = true }
            }
            guard !kept else { continue }
            let record = declared[path] ?? []
            let linked = record.count == 5 && record[1] == stamp.generation
            let known = linked && record[2] == "reproducible-v1"
            guard known || !["review","tests"].contains(row.kind) || row.state == "review" else { continue }
            guard let guidance = ResidueReport.kinds[row.kind]?.last else { continue }
            let hint = known ? AgentScope.handoff : linked ? AgentScope.cache : guidance
            let next = scoped ? AgentScope.session + " " + hint : hint
            results.append(Option(project:row.project,path:path,kind:row.kind,
                basis:known ? "completed_declaration":linked ? "completed_cache":"inventory",next:next,
                allocatedBytes:row.allocatedBytes,ageDays:row.ageDays,
                activity:scoped ? "owner_check":row.reason == "unverified" ? "unknown":"recheck"))
            if results.count == 5 { break }
        }
        items = results
    }
}
