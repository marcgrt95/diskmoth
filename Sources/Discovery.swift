import Foundation

/// Discovery is broader than permission. These records never authorize a removal.
enum Discovery {
    static let jestName = "jest_" + String(getuid(),radix:36)
    static let reviewKinds = ["git-copy", "browser-version", "test-output", "export-file"]
    static func kind(_ entry: Entry) -> String? {
        let path = entry.path, name = (path as NSString).lastPathComponent
        let home = scanRoot == dataRoot ? NSHomeDirectory() : readablePath(scanRoot)
        if entry.kind == "dir", (path as NSString).deletingLastPathComponent == home + "/Library/Caches/ms-playwright",
           name.range(of: #"^(chromium(_headless_shell)?|webkit|firefox|ffmpeg)-[0-9]+$"#, options:.regularExpression) != nil {
            return "browser-version"
        }
        let temp = (scanRoot == dataRoot ? "/private/tmp" : home + "/tmp") + "/"
        if path.hasPrefix(temp), entry.kind == "dir" {
            if path == temp + jestName {
                var st = stat()
                if lstat(path,&st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid() { return "jest-cache" }
            }
            if name.hasSuffix(".app"),
               !path.contains(".app/"), GodotOutput.exportFiles(path) != nil { return "test-output" }
        }
        guard let root = ProjectRoot(path), root.path != path else { return nil }
        let parts = path.dropFirst(root.path.count + 1).split(separator:"/")
        guard let first = parts.first, !parts.contains(".git"), !parts.contains("node_modules"),
              !parts.dropLast().contains(where:{ $0.hasSuffix(".app") }) else { return nil }
        if entry.kind == "dir" {
            if parts.count == 1, root.worktree != nil, ["game","assets"].contains(first),
               GodotOutput.regular(root.path + "/.git") { return "git-copy" }
            if first == ".build", (2...3).contains(parts.count), name == "module-cache" { return "build" }
        }
        guard first == "review" || first == "builds" else { return nil }
        if entry.kind == "file", ["zip","pck"].contains((name as NSString).pathExtension.lowercased()) { return "export-file" }
        if entry.kind == "dir", name.hasSuffix(".app") { return "test-output" }
        return nil
    }

    static func jestFile(_ relative: String) -> Bool {
        let pattern = #"^((haste-map-[a-f0-9]{32}|perf-cache)-[a-f0-9]{32}-[a-f0-9]{32}|jest-transform-cache-[a-f0-9]{32}-[a-f0-9]{32}/[a-f0-9]{2}/[A-Za-z0-9_]+_[a-f0-9]{32}(\.map)?)$"#
        return relative.range(of: pattern, options:.regularExpression) != nil
    }
}

extension StorageView {
    // A positive recheck is useful only for the exact selection the UI offers.
    func dialogChecks(_ paths: [String], adviser: Adviser) -> [CleanupCheck] {
        guard let scan else { return [] }
        let selectable = Dictionary(candidates().map { ($0.path,$0) }, uniquingKeysWith: { first,_ in first })
        return adviser.checkCleanup(paths,scan:scan,free:free ?? 0).map { check in
            guard check.eligibleForDialog else { return check }
            if let candidate = selectable[check.path], CoverageAudit.agrees(candidate,check) { return check }
            var result = check
            result.eligibleForDialog = false
            result.reasons = [evidence == "current"
                ? dm("Der Pfad oder sein Inhalt stimmt mit keiner aktuellen Dialogauswahl überein. Erneut messen.")
                : dm("Aktuelle Belege für den Dialog fehlen. In DiskMoth erneut messen.")]
            result.policy = PolicyDecision(verdict:"protected",reasonCodes:["refresh_required"])
            return result
        }
    }
}

extension Advice {
    struct Finding: Codable {
        let kind: String
        let count: Int
        let allocatedBytes: Int64
        let protectedCount: Int
        let protectedBytes: Int64
    }

    // No sum across overlapping scopes, no estimate of reclaimable space.
    var manualFindings: [Finding] {
        (measures + protected).filter { Discovery.reviewKinds.contains($0.kind) }.map { group in
            let rows = group.members.filter { $0.verdict == "sichten" }
            return Finding(kind:group.kind,count:rows.count,allocatedBytes:rows.reduce(0) { $0 + $1.bytes },
                           protectedCount:group.members.count - rows.count,protectedBytes:group.protectedBytes)
        }.sorted { $0.allocatedBytes > $1.allocatedBytes }
    }
}
