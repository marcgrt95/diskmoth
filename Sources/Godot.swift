import Foundation

enum GodotOutput: String, CaseIterable {
    case builds = "builds"
    case imports = "game/.godot/imported"
    case review = "review"

    var title: String {
        switch self {
        case .builds: return dm("Godot-Testbuilds")
        case .imports: return dm("Godot-Importcache")
        case .review: return dm("Godot-Prüfausgaben")
        }
    }

    static func locate(_ path: String) -> (root: String, output: GodotOutput)? {
        for output in allCases where path.hasSuffix("/" + output.rawValue) {
            let root = String(path.dropLast(output.rawValue.count + 1))
            guard let project = ProjectRoot(root), project.worktree != nil, project.path == root,
                  !root.contains(".fcpbundle/"),
                  FileManager.default.fileExists(atPath: root + "/game/project.godot"),
                  FileManager.default.fileExists(atPath: root + "/.git") else { return nil }
            return (root, output)
        }
        return nil
    }

    static func regular(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    // Only the files of a plain macOS Godot export are accepted. Extra material
    // (including media, source files and nested bundles) blocks the entire folder.
    static func exportFiles(_ app: String) -> Set<String>? {
        let plist = app + "/Contents/Info.plist"
        guard DirectoryStamp.read(app) != nil, DirectoryStamp.read(app + "/Contents") != nil,
              DirectoryStamp.read(app + "/Contents/Resources") != nil, DirectoryStamp.read(app + "/Contents/MacOS") != nil,
              regular(plist), let data = FileManager.default.contents(atPath: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let exe = dict["CFBundleExecutable"] as? String, !exe.isEmpty, exe != ".", exe != "..", !exe.contains("/"),
              dict["CFBundlePackageType"] as? String == "APPL" else { return nil }
        let binary = "Contents/MacOS/" + exe
        let pack = "Contents/Resources/" + exe + ".pck"
        guard regular(app + "/" + binary), access(app + "/" + binary,X_OK) == 0, regular(app + "/" + pack),
              let handle = FileHandle(forReadingAtPath: app + "/" + pack) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.read(upToCount: 4)) == Data("GDPC".utf8) else { return nil }
        return [binary, pack, "Contents/Info.plist", "Contents/PkgInfo", "Contents/Resources/icon.icns",
                "Contents/Resources/Godot-Lizenzen.txt", "Contents/Resources/PrivacyInfo.xcprivacy",
                "Contents/_CodeSignature/CodeResources"]
    }

    func inspect(_ path: String, cutoff: Int) -> String? {
        let files = FileManager.default
        guard DirectoryStamp.read(path) != nil,
              let names = try? files.contentsOfDirectory(atPath: path), !names.isEmpty else {
            return dm("Der Ordner fehlt, ist leer oder lässt sich nicht direkt prüfen.")
        }
        if self == .imports {
            let pattern = try! NSRegularExpression(pattern: #"^.+-[0-9a-f]{32}\.(md5|ctex|scn|mp3str|sample|oggvorbisstr|fontdata|res|mesh|translation)$"#)
            let all = Set(names)
            for name in names {
                var info = stat()
                guard pattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil,
                      all.contains((name as NSString).deletingPathExtension + ".md5"),
                      lstat(path + "/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                    return dm("Unbekannte Datei im Importcache: ") + name
                }
                if info.st_mtimespec.tv_sec > cutoff { return dm("Godot hat gerade Dateien importiert.") }
            }
            return nil
        }
        for name in names {
            let app = path + "/" + name
            if let error = Self.inspectExport(app,cutoff:cutoff) { return error }
        }
        return nil
    }

    static func inspectExport(_ app: String, cutoff: Int) -> String? {
        let files = FileManager.default
        guard app.hasSuffix(".app"), let allowed = exportFiles(app) else {
            return dm("Kein eindeutiger Godot-Export: ") + (app as NSString).lastPathComponent
        }
        var failed = false
        guard let walk = files.enumerator(at: URL(fileURLWithPath: app), includingPropertiesForKeys: nil,
                                          errorHandler: { _, _ in failed = true; return false }) else {
            return dm("Der Export lässt sich nicht vollständig lesen.")
        }
        for case let file as URL in walk {
            let relative = String(file.path.dropFirst(app.count + 1))
            var info = stat()
            guard lstat(file.path, &info) == 0 else { return dm("Datei während der Prüfung verändert.") }
            if info.st_mtimespec.tv_sec > cutoff { return dm("Der Export wurde gerade geändert.") }
            if info.st_mode & S_IFMT == S_IFDIR {
                if ["Contents", "Contents/Resources", "Contents/MacOS", "Contents/Frameworks", "Contents/_CodeSignature"].contains(relative) { continue }
            } else if info.st_mode & S_IFMT == S_IFREG && allowed.contains(relative) { continue }
            return dm("Zusätzliche Datei oder Verknüpfung im Export: ") + relative
        }
        if failed { return dm("Der Export lässt sich nicht vollständig lesen.") }
        return nil
    }

    static func reviewDetails(_ path: String) -> [String] {
        var groups: [String: Int64] = [:]
        var failed = false
        guard let walk = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil,
                                                        errorHandler: { _, _ in failed = true; return true }) else {
            return [dm("Die Prüfausgaben lassen sich nicht lesen.")]
        }
        for case let url as URL in walk {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { failed = true; continue }
            guard info.st_mode & S_IFMT == S_IFREG else { continue }
            let group: String
            switch url.pathExtension.lowercased() {
            case "mp4", "mov", "m4v", "avi", "mkv", "webm", "mxf", "ogv": group = "Videos"
            case "log": group = "Logs"
            case "png", "jpg", "jpeg", "webp", "heic": group = dm("Bilder")
            default: group = dm("Weitere Belege")
            }
            groups[group, default: 0] += Int64(info.st_blocks) * 512
        }
        var result = groups.keys.sorted().map { $0 + " · " + format(groups[$0] ?? 0) }
        if failed { result.append(dm("Einzelne Belege waren nicht lesbar.")) }
        return result
    }
}
