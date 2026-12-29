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

extension SessionLock {
    static let context: Set<String> = ["session_active","session_uncertain","cooldown"]
}

extension Protection {
    func ownerCanReview(_ path: String, codes: [String], scan: Scan) -> Bool {
        guard !codes.isEmpty, codes.allSatisfy(SessionLock.context.contains),
              !scan.denied.contains(where:{ overlaps(path,$0.path) }) else { return false }
        guard !unreadable, let project = ProjectRoot(path), path != project.path,
              !privateAgentPath(path), !protectedMaterial(path), !unresolvedKindRule(path),
              !paths.contains(where:{ overlaps(path,$0) }),
              !preferences.contains(where:{ $0.effect != "prefer" && $0.matches(path,"unknown") }),
              StackGate.outside(path) == nil, ArtifactStamp.read(path) != nil,
              !StackMarks.marked(path,upTo:project.path) else { return false }
        let parts = path.dropFirst(project.path.count+1).split(separator:"/")
        guard let first = parts.first, !parts.contains(".git"),
              ["review","builds","build",".build","dist","out","target","node_modules",".next","DerivedData"].contains(first)
                || parts.suffix(2).elementsEqual([".godot","imported"]) else { return false }
        for lock in locks ?? [] where lock.covers(path) {
            guard SessionLock.context.contains(lock.code), lock.movedDevice == nil,
                  lock.path == project.path else { return false }
        }
        var held = false
        RuleIndex.walk(path) { name in
            guard isUnder(name,project.path) else { return }
            var st = stat()
            if lstat(name+"/.keep",&st) == 0 || (errno != ENOENT && errno != ENOTDIR) { held = true }
        }
        return !held
    }

    // When the scan has no kind, a category rule cannot be ruled out.
    // Do not turn uncertainty into a keep decision for unrelated projects.
    func unresolvedKindRule(_ path: String) -> Bool {
        preferences.contains { rule in
            guard rule.effect == "keep" || rule.effect == "defer" else { return false }
            if rule.scope == "category" { return true }
            guard rule.scope == "project", let project = ProjectRoot(path) else { return false }
            return rule.selector.hasPrefix(project.name + "/")
        }
    }
}

extension StorageView {
    // A positive recheck is useful only for the exact selection the UI offers.
    func dialogChecks(_ paths: [String], adviser: Adviser, compare: Bool = false,
                      cancelled: @escaping () -> Bool = { false }) -> [CleanupCheck] {
        let until = Date().addingTimeInterval(30)
        return baselineChecks(paths,adviser:adviser).map { check in
            var result = check
            // Session liveness describes the app dialog, not the owner's authority.
            // Never hand this advisory result to execution or a plan as permission.
            if !check.eligibleForDialog, let codes = check.policy?.reasonCodes,
               let scan, protection.ownerCanReview(check.path,codes:codes,scan:scan) {
                result.ownerReview = "project_rules_now"
                result.ownerScope = "individual_outputs_only"
                result.dialogOnlyReasons = codes
                result.dialogHint = AgentScope.session + " " + AgentScope.review
                result.reasons = [AgentScope.review]
            }
            if compare && !check.eligibleForDialog && check.policy?.reasonCodes != ["private_or_unreadable"] {
                result.projectReview = ProjectReview.inspect(check.path,view:self,deadline:until,cancelled:cancelled)
            }
            return result
        }
    }

    private func baselineChecks(_ paths: [String], adviser: Adviser) -> [CleanupCheck] {
        guard let scan else { return [] }
        let selectable = Dictionary(candidates().map { ($0.path,$0) }, uniquingKeysWith: { first,_ in first })
        return adviser.checkCleanup(paths,scan:scan,free:free ?? 0).map { check in
            guard check.eligibleForDialog else {
                // A missing scan row has no member policy. Still check known
                // holds before explaining why the dialog cannot offer it.
                var result = check
                let current = protection.decision(check.path,kind:check.kind ?? "unknown",eligible:true)
                if privateAgentPath(check.path) || scan.denied.contains(where:{ isUnder(check.path,$0.path) }) {
                    result.policy = PolicyDecision(verdict:"protected",reasonCodes:["private_or_unreadable"])
                } else if current.verdict == "protected" {
                    result.policy = PolicyDecision(verdict:"protected",reasonCodes:current.reasonCodes,retryAfter:current.retryAfter)
                }
                if let p = result.policy, p.verdict == "protected", p.reasonCodes != ["insufficient_evidence"] {
                    result.dialogStatus = "protected"
                } else if check.kind == nil, protection.unresolvedKindRule(check.path) {
                    result.policy = PolicyDecision(verdict:"protected",reasonCodes:["policy_unresolved"])
                    result.dialogStatus = "policy_unresolved"
                }
                switch result.dialogStatus {
                case "policy_unresolved": result.dialogHint = dm("Belege reichen nicht aus.")
                case "protected": result.dialogHint = dm("Eine Schutzregel oder noch offene Arbeit hat Vorrang. Bitte unverändert lassen.")
                case "not_indexed": result.dialogHint = dm("Der Scan enthält keinen eigenen Eintrag für diesen Pfad. Für eigene Testausgaben muss die Projektsitzung den Build belegen und die aktuelle Nutzung prüfen.")
                case "no_rule": result.dialogHint = dm("Der Pfad ist erfasst, aber kein Löschdialog passt. Die Projektsitzung kann eigene Testausgaben anhand des Build-Belegs und der aktuellen Nutzung selbst beurteilen.")
                case "path_unverified": result.dialogHint = dm("Der Pfad fehlt, hat sich geändert oder ist ein Link. Bitte unverändert lassen.")
                case "file_only": result.dialogHint = dm("Der Ordnerdialog gilt nicht für Einzeldateien. Wie viel Speicherplatz frei würde, bleibt offen.")
                default: break
                }
                if let hint = result.dialogHint {
                    if result.dialogStatus == "file_only" || result.dialogStatus == "policy_unresolved" {
                        result.reasons = [hint]
                    } else if result.dialogStatus == "protected" {
                        if let lock = protection.matchingLock(check.path) { result.reasons = [lock.reason] }
                        else if check.kind == nil { result.reasons = [hint] }
                    }
                }
                return result
            }
            if let candidate = selectable[check.path], CoverageAudit.agrees(candidate,check) { return check }
            var result = check
            result.eligibleForDialog = false
            result.dialogStatus = "refresh_required"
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
