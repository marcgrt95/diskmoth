import Foundation
import CryptoKit

extension ProjectTrace {
    static let focuses = ["new","changed","unknown","shared","failed","similar","superseded","temporary","missing-inputs","versions","unmatched","sampled","concurrent"]

    func matches(_ focus: String) -> Bool {
        switch focus {
        case "new": return comparison == "first_observation"
        case "changed": return comparison == "changed" || changedAfterRun == true
        case "shared": return references != nil || sharedBlocks == true || origin?.conflicts != nil
        case "failed": return ["failed","cancelled","abandoned"].contains(origin?.outcome ?? "") && origin?.relation != "time_only"
        case "unknown": return origin == nil || origin?.relation == "time_only" || origin?.conflicts != nil ||
            origin?.registration == "replaced_or_changed" || origin?.registration == "not_checked" || changedAfterRun == true
        case "similar": return similarExports != nil
        case "superseded": return origin?.newerRun != nil
        case "temporary": return temporary == true
        case "sampled": return writeSamples?.isEmpty == false
        case "concurrent": return origin?.relation == "time_only"
        case "versions": return newerVersion != nil
        case "unmatched": return noProjectMatch == true
        case "missing-inputs": return lacksManifest == true
        default: return false
        }
    }

    mutating func classify(kind: String) {
        let flags = Self.focuses.filter(matches)
        if !flags.isEmpty { signals = flags }
        let recommendation: (String,String)
        if let references, !references.isEmpty {
            recommendation = ("shared",dm("Ein anderes Projekt verweist darauf. Prüfe zuerst die betroffenen Projekte und die Verknüpfungen."))
        } else if sharedBlocks == true {
            recommendation = ("hardlink",dm("Mehrere Namen verweisen auf dieselben Daten. Solange einer davon bleibt, belegen die Daten weiter Platz."))
        } else if git == "unknown" {
            recommendation = ("git_unknown",dm("DiskMoth konnte den Git-Index nicht vollständig prüfen. Kläre den Git-Stand und miss erneut."))
        } else if git == "tracked" {
            recommendation = ("tracked",dm("Git verwaltet hier Dateien. Prüfe die Änderungen und die Originale im Repository."))
        } else if origin?.registration == "replaced_or_changed" || changedAfterRun == true {
            recommendation = ("modified",dm("Seit der Meldung haben sich die Dateien geändert. Prüfe die aktuelle Fassung einzeln."))
        } else if origin?.conflicts != nil {
            recommendation = ("ambiguous",dm("Es gibt mehrere Meldungen oder die Läufe überschneiden sich. Prüfe einzeln, welche Ausgabe zu welchem Lauf gehört."))
        } else if origin?.review == "pending" {
            recommendation = ("pending",dm("Die Abnahme dieser Ausgabe steht noch aus."))
        } else if matches("failed") {
            recommendation = ("interrupted",dm("Der Lauf endete ohne Erfolg. Prüfe, ob du die Zwischenstände für die Fehlersuche brauchst."))
        } else if matches("superseded") {
            recommendation = ("newer",dm("Es gibt eine neuere Ausgabe derselben Aufgabe. Prüfe, ob beide Versionen vollständig und abgenommen sind."))
        } else if temporary == true {
            recommendation = ("copy",dm("Das Projekt liegt außerhalb des üblichen Arbeitsordners. Sichere zuerst das Original, den Git-Stand und deine lokalen Änderungen."))
        } else if let newerVersion {
            recommendation = ("older_version",dm("Auch Version ")+newerVersion+dm(" ist vorhanden. Prüfe in den Projekten und im Paketmanager, welche Version du brauchst."))
        } else if noProjectMatch == true {
            recommendation = ("unmatched",dm("DiskMoth hat kein gleichnamiges Projekt gefunden. Prüfe in Xcode, welches Projekt den Ordner nutzt. Es könnte inzwischen anders heißen."))
        } else if lacksManifest == true {
            recommendation = ("missing_inputs",dm("DiskMoth hat hier keine passende Paketliste oder Lockdatei gefunden. Prüfe die lokalen Pakete."))
        } else if similarExports != nil {
            recommendation = ("similar",dm("Die Archive sind gleich groß. Ob sie identisch sind, zeigt erst ein Vergleich des gesamten Inhalts."))
        } else if kind == "partial" {
            recommendation = ("download",dm("Die Übertragung ist möglicherweise unvollständig. Prüfe im ursprünglichen Programm, ob du sie fortsetzen kannst."))
        } else if kind == "model" {
            recommendation = ("model",dm("Prüfe, welche Projektdateien auf das Modell verweisen. Die Downloadquelle und die Offline-Nutzung sind unklar."))
        } else if origin?.registration == "manifest_matches" {
            recommendation = ("registered",dm("Dateiliste und Metadaten stimmen mit der Meldung überein. Die Abnahme und die übliche Prüfung vor dem Löschen sind weiterhin nötig."))
        } else if matches("sampled") && matches("unknown") {
            recommendation = ("sampled",dm("Die Datei war zum Schreiben geöffnet. Welcher Auftrag sie erzeugt und wie viele Bytes er geschrieben hat, bleibt offen."))
        } else if matches("unknown") {
            recommendation = ("unknown",dm("Es ist unklar, woher diese Dateien stammen. ") + (ResidueReport.kinds[kind]?.last ?? dm("Herkunft prüfen.")))
        } else {
            recommendation = ("observed",dm("Der Lauf hat diesen Pfad erfasst. Prüfe zuerst den Inhalt und ob du ihn wiederherstellen kannst."))
        }
        finding = recommendation.0
        next = recommendation.1
    }
}

/// Extra content reads are opt-in, limited to a reported object. Never output
/// configuration values, command lines or hashes. Never follow symlinks.
enum InspectionDetails {
    private static let configNames = ["package.json","pnpm-workspace.yaml","pyproject.toml","requirements.txt",
        "Pipfile","Cargo.toml","Package.swift","project.godot","game/project.godot","export_presets.cfg",
        "Dockerfile","compose.yml","compose.yaml","docker-compose.yml","docker-compose.yaml",
        "Makefile","CMakeLists.txt","build.gradle","build.gradle.kts","build.sh"]

    private static func relative(_ target: String, from root: String) -> String {
        let left = root.split(separator:"/"), right = target.split(separator:"/")
        let n = zip(left,right).prefix(while:{ $0 == $1 }).count
        let up = Array(repeating:"..",count:left.count-n)
        return (up + right.dropFirst(n).map(String.init)).joined(separator:"/")
    }

    static func references(_ path: String, db: AgentStore?) throws -> JSONObject {
        guard ProjectGraph.allowed(path), let db else { throw AgentError("repo_unconfirmed",dm("Keine bestätigten Arbeitsordner.")) }
        let deadline = Date().addingTimeInterval(6)
        var terms = Set([path])
        let home = scanRoot == dataRoot ? NSHomeDirectory() : readablePath(scanRoot)
        if path.hasPrefix(home+"/") { terms.insert("~"+path.dropFirst(home.count)) }
        let leaf = (path as NSString).lastPathComponent
        if leaf.hasPrefix("models--") {
            let model = leaf.dropFirst(8).replacingOccurrences(of:"--",with:"/")
            if !model.isEmpty { terms.insert(model) }
        }
        let sessions = try db.rows(AgentStore.sessionQuery+" ORDER BY s.startedAt DESC,s.id LIMIT 501")
        var limited = sessions.count > 500, left = 2*1024*1024
        var hits = [JSONObject](), checked = 0, roots = Set<String>(), files = 0, skipped = 0
        rootLoop: for row in sessions.prefix(500) {
            guard Date() < deadline, checked < 32, left > 0 else { limited = true; break }
            let session = try SessionRecord(row)
            guard !roots.contains(session.root) else { continue }
            guard session.sameRoot(), let workspace = try? Workspace(session.root,archiveID:db.archiveID),
                  workspace.projectID == session.projectID, workspace.worktreeID == session.worktreeID else {
                skipped += 1
                continue
            }
            let root = session.root
            roots.insert(root)
            guard let list = Workspace.git(root,["--literal-pathspecs","ls-files","-z","--cached","--"]+configNames) else {
                skipped += 1; continue
            }
            checked += 1
            var needles = terms
            let rel = relative(path,from:root)
            if rel.contains("/") { needles.insert(rel) }
            else if !rel.isEmpty { needles.insert("./"+rel) }
            for name in Set(list.split(separator:"\0").map(String.init)).sorted() where configNames.contains(name) {
                guard Date() < deadline, left > 0, hits.count < 20 else { limited = true; break rootLoop }
                let file = root+"/"+name
                guard let stamp = ArtifactStamp.read(file), !stamp.directory, stamp.device == workspace.stamp.device,
                      let data = localFile(file,limit:Int64(left),deadline:deadline),
                      ArtifactStamp.read(file)?.generation == stamp.generation else { skipped += 1; continue }
                left -= data.count
                guard let text = String(data:data,encoding:.utf8), !text.contains("\0") else { skipped += 1; continue }
                files += 1
                for (line,value) in text.split(separator:"\n",omittingEmptySubsequences:false).enumerated() {
                    if needles.contains(where:{ value.contains($0) }) {
                        hits.append(["project":session.project,"worktree":nullable(workspace.root.worktree),
                                     "file":name,"line":line+1])
                        break
                    }
                }
            }
        }
        return ["projectsChecked":checked,"filesChecked":files,"hits":hits,"skipped":skipped,
                "limited":limited || skipped > 0 || checked == 0,"quality":dm("Nur Textverweise in bestätigten Projekten. Fehlende Treffer beweisen keine Nichtnutzung.")]
    }

    private static func localFile(_ path: String, limit: Int64, deadline: Date) -> Data? {
        var before = stat(), after = stat()
        guard Date() < deadline, lstat(path,&before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_nlink == 1, before.st_uid == getuid(), before.st_size >= 0, before.st_size <= limit,
              local_data(&before) != 0 else { return nil }
        let fd = open_local_file(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let file = DuplicateIndex.File(path:path,info:before)
        guard fstat(fd,&after) == 0, local_data(&after) != 0,
              DuplicateIndex.File(path:path,info:after).key == file.key else { return nil }
        var result = Data(count:Int(before.st_size))
        let count = result.count
        if count > 0 && result.withUnsafeMutableBytes({ pread(fd,$0.baseAddress,count,0) }) != count { return nil }
        return Date() <= deadline && file.current ? result : nil
    }

    static func comparable(_ part: ResidueIndex.Part) -> Bool {
        let name = part.key.path
        guard part.key.kind == "archive", part.exportSize != nil, part.files == 1, !part.linked,
              part.signature != nil, part.trace != nil, let root = ProjectRoot(name),
              root.path == part.key.location.root, ProjectGraph.allowed(name),
              ["zip","pck","ipa","apk","aab","tgz","tar"].contains((name as NSString).pathExtension.lowercased()) else { return false }
        return ["review","builds","artifacts","reports","dist","out"].contains(
            String(name.dropFirst(root.path.count+1).split(separator:"/").first ?? ""))
    }

    static func compare(_ path: String, index: ResidueIndex) throws -> JSONObject {
        guard let source = index.parts.first(where:{ $0.key.path == path && comparable($0) }),
              let bytes = source.exportSize, bytes > 0 else { throw AgentError.invalid }
        let peers = index.parts.filter { $0.key.path != path && $0.exportSize == bytes && comparable($0) }
        var left = Int64(2048)*mib, checked = 0, skipped = 0
        var identical = [DuplicateIndex.File]()
        let until = Date().addingTimeInterval(8)
        func hash(_ item: ResidueIndex.Part) -> (SHA256.Digest,DuplicateIndex.File)? {
            let name = item.key.path
            var st = stat(), opened = stat()
            guard bytes <= left, Date() < until, lstat(name,&st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_nlink == 1, st.st_uid == getuid(), st.st_size == bytes, local_data(&st) != 0,
                  item.signature == ResidueCollector.fingerprint(name,inode:st.st_ino,ctime:st.st_ctimespec.tv_sec,
                    nanos:st.st_ctimespec.tv_nsec,logical:bytes,changed:max(st.st_mtimespec.tv_sec,st.st_birthtimespec.tv_sec),
                    bytes:Int64(st.st_blocks)*512) else { return nil }
            let file = DuplicateIndex.File(path:name,info:st)
            let fd = open_local_file(name)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard fstat(fd,&opened) == 0, local_data(&opened) != 0,
                  DuplicateIndex.File(path:name,info:opened).key == file.key else { return nil }
            var hash = SHA256(), data = Data(count:Int(min(bytes,mib))), offset: Int64 = 0
            while offset < bytes {
                guard Date() < until else { return nil }
                let length = Int(min(bytes-offset,mib))
                let read = data.withUnsafeMutableBytes { pread(fd,$0.baseAddress,length,offset) }
                guard read > 0 else { return nil }
                offset += Int64(read)
                left -= Int64(read)
                data.withUnsafeBytes { hash.update(bufferPointer:UnsafeRawBufferPointer(rebasing:$0[..<read])) }
            }
            guard file.current && Date() <= until else { return nil }
            return (hash.finalize(),file)
        }
        guard let (hashValue,version) = hash(source) else {
            return ["state":"unavailable","checked":0,"limited":true,"next":dm("Größe, Zugriff und Version prüfen. Bei Änderungen neu messen.")]
        }
        for item in peers.prefix(32) {
            guard let (value,file) = hash(item) else { skipped += 1; continue }
            checked += 1
            if value == hashValue { identical.append(file) }
        }
        guard version.current && identical.allSatisfy({ $0.current }) else { throw AgentError.conflict }
        return ["state":"compared","checked":checked,"identical":identical.prefix(5).map(\.path),"count":identical.count,
                "limited":skipped > 0 || peers.count > 32,
                "quality":dm("Vollständiger SHA-256-Vergleich dieser Dateien. Geteilte Blöcke und Löschbarkeit bleiben offen.")]
    }
}
