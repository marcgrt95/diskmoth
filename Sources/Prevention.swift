import Foundation

struct Prevention {
    struct Finding {
        let pattern, task, variant, basis, change, verification: String
        let paths, runs: [String]
        let bytes: Int64?
        var avoidable: Int64?
        var from: Int?
        var to: Int?
        var confidence = "medium"
        func id(_ project: String) -> String {
            "f_" + digest([project,pattern,task,variant]+paths.sorted()+runs.sorted())
        }
        func report(_ project: String, locations: [Location], inspected: Bool) -> JSONObject {
            let refs = locations.filter { paths.contains($0.path) }.prefix(10)
            let scope = task.isEmpty ? dm("im selben Projekt") : dm("mit derselben Aufgabe und Variante")
            let reference = dm("Öffne in DiskMoth den Befund ") + id(project) + dm(" über prevent für ") + project + ". "
            let check = reference + change + dm(" Vergleiche vorher und nachher ") + scope + ". " + verification
            return ["findingID":id(project),"pattern":pattern,"projectID":project,
                    "task":nullable(task.isEmpty ? nil:task),"variant":nullable(variant.isEmpty ? nil:variant),
                    "runIDs":Array(runs.sorted().prefix(10)),"runCount":runs.count,
                    "evidence":basis,"confidence":confidence,"observedBytes":nullable(bytes),
                    "from":nullable(from),"to":nullable(to),"quality":bytes == nil ? "unknown":"measured",
                    "estimatedAvoidablePrivateBytes":nullable(avoidable),"affectedPaths":Array(paths.sorted().prefix(10)),
                    "sourceLocations":refs.map { ["file":$0.file,"line":$0.line] as JSONObject },
                    "cause":refs.isEmpty ? (inspected ? "no_reference":"not_inspected"):"reference_only",
                    "suggestedChange":change,"verification":verification,"prompt":check]
        }
    }

    struct Location { let file: String; let line: Int; let path: String }
    struct Series: Hashable { let task, variant, path: String }

    static func growth(_ rows: [[String]]) -> [Finding] {
        let groups = Dictionary(grouping:rows) { Series(task:$0[0],variant:$0[1],path:($0[2] as NSString).deletingLastPathComponent) }
        return groups.compactMap { key, group in
            let runs = Set(group.map { $0[3] })
            guard runs.count >= 3, let sum = checkedSum(group.compactMap { Int64($0[4]) }), sum >= gb else { return nil }
            return Finding(pattern:"review_growth",task:key.task,variant:key.variant,
                basis:dm("DiskMoth hat die Ausgaben von mindestens drei abgeschlossenen Läufen technisch geprüft. Welche Dateien noch da sind, ist offen."),
                change:dm("Lege die Ergebnisse jedes Prüflaufs getrennt ab und vereinbare eine Frist für die Abnahme."),
                verification:dm("Miss die neu erzeugten Blöcke je Prüflauf und prüfe, ob die Belege vollständig bleiben."),
                paths:Array(Set(group.map { $0[2] })),runs:Array(runs),bytes:sum,
                from:group.compactMap { Int($0[5]) }.min(),to:group.compactMap { Int($0[6]) }.max())
        }
    }

    static func exports(_ rows: [[String]]) -> [Finding] {
        let groups = Dictionary(grouping:rows) { [$0[0],$0[1],$0[2],$0[3]] }
        return groups.compactMap { key, group in
            let runs = Set(group.map { $0[4] })
            guard runs.count >= 3, Set(group.map { $0[5] }).count >= 3 else { return nil }
            return Finding(pattern:"repeated_export",task:key[0],variant:key[1],
                basis:dm("Die vollständigen Dateilisten der Pakete stimmen samt Inhalt überein. Die Größe gilt pro Paket."),
                change:dm("Vergleiche vor der erneuten Nutzung die Eingaben, die Programmversion und die Einstellungen."),
                verification:dm("Vergleiche die SHA-256-Manifeste mit einem neuen Export und miss die privaten Blöcke."),
                paths:[key[2]],runs:Array(runs),bytes:Int64(group[0][6]),from:group.compactMap { Int($0[7]) }.min(),
                to:group.compactMap { Int($0[8]) }.max(),confidence:"high")
        }
    }

    static func peaks(_ runs: [BuildRun], paths: [String:[String]]) -> [Finding] {
        let groups = Dictionary(grouping:runs.filter { $0.exclusion == nil }) { [$0.task,$0.variant] }
        return groups.compactMap { key, group in
            let list = Array(group.prefix(30))
            guard list.count >= 5, let delta = medianBytes(list.map { $0.peak-max(0,$0.growth) }),
                  delta >= 2*gb else { return nil }
            let ids = list.map(\.id)
            return Finding(pattern:"temporary_peak",task:key[0],variant:key[1],
                basis:dm("Wie weit lag der Spitzenbedarf im Container über dem Platz, den die Ordner danach zusätzlich belegt haben? Der Wert zeigt den Median dieser Unterschiede. Die Ursache ist offen."),
                change:dm("Prüfe, ob mehrere Exporte gleichzeitig laufen oder vorübergehend Kopien entstehen."),
                verification:dm("Miss die Spitze alle fünf Sekunden und vergleiche den verbleibenden Zuwachs."),
                paths:Array(Set(ids.flatMap { paths[$0] ?? [] })),runs:ids,bytes:delta,
                from:list.map(\.start).min(),to:list.map(\.end).max(),confidence:"low")
        }
    }

    static func copies(_ index: DuplicateIndex.Report) -> [Finding] {
        let packages = index.groups.filter { $0.scope == "package" }.flatMap { $0.copies.map(\.path) }
        return index.groups.compactMap { group in
            let copies = group.copies.filter { item in
                (item.privateBytes ?? 0) >= 16*mib && (group.scope == "package" || !packages.contains { isUnder(item.path,$0) })
            }
            guard Set(copies.map(\.object)).count >= 2 else { return nil }
            let paths = copies.compactMap { item in ProjectRoot(item.path).map { String(item.path.dropFirst($0.path.count+1)) } }
            return Finding(pattern:"asset_copies",task:"",variant:"",
                basis:dm("Mindestens zwei Dateien mit verschiedenen Inodes haben denselben Inhalt. Jede belegt mindestens 16 MiB für sich. Die Größe gilt pro Kopie. Die Schätzung zählt nur die kleinste Kopie, falls du sie entbehren kannst."),
                change:dm("Prüfe in den Build-Einstellungen, wann und wohin die Dateien kopiert werden."),
                verification:dm("Vergleiche Inodes und private Blöcke nach einem erneuten Lauf derselben Variante."),
                paths:Array(Set(paths)),runs:[],bytes:group.bytes,avoidable:copies.compactMap(\.privateBytes).min(),
                from:index.indexedAt,to:index.indexedAt)
        }
    }

    static func caches(_ samples: [RetentionAnalysis.Sample]) -> [Finding] {
        let valid = samples.filter { $0.valid && $0.horizon == 86400 && ($0.kind.contains("cache") ||
            $0.kind.hasSuffix("imported") || $0.path.hasSuffix("/node_modules")) }
        let grouped = Dictionary(grouping:valid) { s -> String in
            let relative = ProjectRoot(s.path).map { String(s.path.dropFirst($0.path.count+1)) } ?? (s.path as NSString).lastPathComponent
            return s.kind + "|" + relative
        }
        return grouped.compactMap { key, group in
            let returns = group.filter { $0.state == "returned" && ($0.firstReturn ?? $0.observed ?? .max)-$0.removed <= 86400 }
            guard group.count >= 5, returns.count >= 4 else { return nil }
            return Finding(pattern:"cache_returns",task:"",variant:"",
                basis:dm("Bei \(returns.count) von \(group.count) Messungen war der Cache innerhalb eines Tages wieder da. Die Größe ist der Median."),
                change:dm("Prüfe, was den Cache neu anlegt, bevor du ihn wieder löschst."),
                verification:dm("Miss Wiederkehr und private Blöcke nach einem Tag mit derselben Aufgabe und Variante."),
                paths:[String(key.split(separator:"|",maxSplits:1).last ?? "")],runs:[],bytes:medianBytes(returns.compactMap(\.replacement)),
                from:group.map(\.removed).min(),to:group.compactMap(\.observed).max())
        }
    }

    static func find(_ db: AgentStore, project: String, now: Int) throws -> [Finding] {
        let cutoff = String(now-90*86400)
        let packages = try db.rows("""
            SELECT r.taskKind,r.variant,p.relativePath,p.digest,r.id,p.generation,p.logicalBytes,r.startedAt,r.endedAt
            FROM packages p JOIN runs r ON r.id=p.runID WHERE p.projectID=? AND r.startedAt>=?
              AND r.outcome='succeeded' AND r.overlap=0 AND r.projectID=p.projectID
            """,[project,cutoff])
        let reviews = try db.rows("""
            SELECT r.taskKind,r.variant,a.relativePath,r.id,a.registeredBytes,r.startedAt,r.endedAt
            FROM artifacts a JOIN artifact_sources s ON s.artifactID=a.id JOIN runs r ON r.id=s.runID
            WHERE r.projectID=? AND r.startedAt>=? AND r.outcome='succeeded' AND r.overlap=0
              AND a.kind IN ('review-evidence','test-log','screenshot') AND s.evidenceKind='verified'
              AND a.registeredBytes>0 AND NOT EXISTS (SELECT 1 FROM artifact_sources other
              WHERE other.artifactID=a.id AND other.runID!=s.runID)
            """,[project,cutoff])
        let roots = try db.rows("""
            SELECT t.runID,t.path FROM run_roots t JOIN runs r ON t.runID=r.id WHERE r.projectID=? AND r.startedAt>=?
            """,[project,cutoff])
        var paths = [String:[String]]()
        for row in roots {
            if let root = ProjectRoot(row[1]), !privateAgentPath(row[1]), row[1] != root.path {
                paths[row[0],default:[]].append(String(row[1].dropFirst(root.path.count+1)))
            }
        }
        var result = exports(packages) + growth(reviews)
        result += try peaks(BuildRun.read(db,project:project,now:now),paths:paths)
        result += try caches(RetentionAnalysis.read(db,now:now,project:project))
        if let index = try db.duplicateReport(project,now:now) { result += copies(index) }
        var seen = Set<String>()
        return result.sorted {
            if $0.bytes != $1.bytes { return ($0.bytes ?? -1) > ($1.bytes ?? -1) }
            return $0.id(project) < $1.id(project)
        }.filter { seen.insert($0.id(project)).inserted }
    }

    /// The allowlist is fixed. No shell expansion, build command or source line is returned.
    static func inspect(_ db: AgentStore, project: String, paths: [String]) throws -> [Location] {
        let candidates = try db.rows(AgentStore.sessionQuery+" WHERE s.projectID=? ORDER BY s.startedAt DESC LIMIT 50",[project])
        guard let session = try candidates.map(SessionRecord.init).first(where:{ $0.sameRoot() }),
              let workspace = try? Workspace(session.root,archiveID:db.archiveID),
              workspace.projectID == project, workspace.worktreeID == session.worktreeID else {
            throw AgentError("repo_unconfirmed",dm("Kein bestätigter Arbeitsordner für diese Projekt-ID."))
        }
        let root = session.root
        let names = ["Makefile","CMakeLists.txt","build.sh","export.sh","package.json","build.gradle","build.gradle.kts",
                     "Package.swift","project.godot","export_presets.cfg","game/export_presets.cfg","game/project.godot",
                     "scripts/build.sh","scripts/export.sh","vite.config.ts","webpack.config.js","pyproject.toml",
                     "build.xml","Cargo.toml","Justfile"]
        guard let tracked = Workspace.git(root,["ls-files","-z","--cached","--"]+names) else { return [] }
        var left = 2*1024*1024
        var hits = [Location]()
        let terms = Set(paths.filter { !$0.isEmpty && !privateAgentPath("/"+$0) }).sorted()
        for name in Set(tracked.split(separator:"\0").map(String.init)).sorted().prefix(20) where names.contains(name) {
            let path = root+"/"+name
            guard let stamp = ArtifactStamp.read(path), !stamp.directory, stamp.device == workspace.stamp.device else { continue }
            var st = stat()
            guard lstat(path,&st) == 0, local_data(&st) != 0, st.st_size > 0, st.st_size <= left else { continue }
            let fd = open_local_file(path)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var check = stat()
            guard fstat(fd,&check) == 0, check.st_dev == st.st_dev, check.st_ino == st.st_ino, local_data(&check) != 0 else { continue }
            let length = Int(st.st_size)
            left -= length
            var data = Data(count:length)
            guard data.withUnsafeMutableBytes({ pread(fd,$0.baseAddress,length,0) }) == length,
                  ArtifactStamp.read(path)?.generation == stamp.generation,
                  let text = String(data:data,encoding:.utf8), !text.contains("\0") else { continue }
            for (i,line) in text.split(separator:"\n",omittingEmptySubsequences:false).enumerated() {
                for term in terms where line.contains(term) {
                    hits.append(Location(file:name,line:i+1,path:term))
                    if hits.count >= 30 { return hits }
                }
            }
        }
        return hits
    }
}
