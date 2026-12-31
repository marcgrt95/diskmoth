import Foundation

struct Estimate: Codable {
    /// Lower bound of the release: blocks APFS reports as private to these files.
    var low: Int64?
    /// Upper bound: allocated blocks as measured by the scan.
    var high: Int64?
    /// True when the release cannot be estimated reliably beforehand.
    var open: Bool
    var basis: String
}

struct Member: Codable {
    var path: String
    var bytes: Int64
    /// "neu erzeugbar", "sichten" or "geschützt"
    var verdict: String
    var reasons: [String]
    var label: String?
    var privateBytes: Int64?
    var stamp: DirectoryStamp?
    var logical: Int64?
    var command: String?
    var policy: PolicyDecision?
    var manifest: String?
    var providerState: String?
    var providerFingerprint: String?
}

struct Measure: Codable {
    var id: String
    var kind: String
    var title: String
    var verdict: String
    /// Allocated blocks of the members that are not protected. Nested folders count once.
    var bytes: Int64
    var protectedBytes: Int64
    var estimate: Estimate
    var reason: String
    var evidence: [String]
    var step: String
    var how: [String]
    var consequences: String
    /// "delete": DiskMoth may remove the listed paths after confirmation.
    /// "app": done in the app that owns the data. "command": a command to run. "restart", "none".
    var action: String
    var command: String?
    var members: [Member]
    var expected: Int64
    var excludedFromGoal: Bool?
}

struct Advice: Codable {
    var at: Int
    var scanAt: Int
    var target: Int64?
    var free: Int64
    var missing: Int64?
    var measures: [Measure]
    var protected: [Measure]
    /// Ordered measure IDs. Without a reserve they follow the measured folder proposal.
    var plan: [String]
    var planLow: Int64
    var planHigh: Int64
    var notes: [String]
    var rulesVersion: Int?
    var policyRevision: Int?
    var residueID: String?
    var busyRoots: [String]?

    func proposal(in archive: Archive, settings: Settings, free: Int64?, actions: [ActionRecord], now: Int) -> (Advice, CleanupPlan) {
        // A failed check postpones this exact version in every client. Keep it
        // manually selectable, but never let it fill a gap in the suggestion.
        var withheld = Set<String>()
        if let db = try? AgentStore(archive.folder), let history = try? SearchHistory(db,proposalsOnly:true),
           !history.previous.isEmpty {
            for group in measures where group.action == "delete" {
                for member in group.members where !history.suggest(member,kind:group.kind,db:db,now:now) {
                    withheld.insert(member.path)
                }
            }
        }
        let selection = CleanupPlan(advice: self, actions: actions, settings: settings, free: free, now: now,
                                    ranks: RetentionAnalysis.ranks(archive.folder, advice: self, now: now),withheld:withheld)
        var result = self
        result.missing = settings.missing(free: free)
        if settings.reserve == nil || !withheld.isEmpty {
            var seen = Set<String>()
            result.plan = selection.options.filter { $0.suggested && seen.insert($0.measureID).inserted }.map(\.measureID)
            result.planLow = selection.suggestedBytes
            result.planHigh = selection.suggestedBytes
        }
        return (result, selection)
    }
}

private struct GitState {
    var top: String
    var branch: String
    var dirty: Int
    var pushed: Bool
    var merged: Bool
    var common: String
    var remote: String
}

/// Builds recommendations from the latest scan plus evidence gathered now. A folder name
/// alone never makes a delete recommendation: each rule asks for a marker in the folder,
/// the state of the owning tool, and whether anything is using the path.
final class Adviser {
    var policyClock: () -> Int = { epoch() }
    private var gitCache: [String: GitState?] = [:]
    private let files = FileManager.default
    private let home = NSHomeDirectory()
    var quietPeriod = Int(ProcessInfo.processInfo.environment["DISKMOTH_RUHE"] ?? "") ?? 900
    /// Seconds since the last file system event below a path, when the app is watching.
    var quiet: (String) -> Int? = { _ in nil }
    // A one-shot CLI scan has no watcher. A failed app watcher, however, must
    // not silently masquerade as an uneventful observation period.
    var eventsAvailable: (() -> Bool)?

    // MARK: Evidence

    private func git(_ path: String, _ args: [String]) -> (status: Int32, text: String)? {
        guard let result = execute("/usr/bin/git", ["-c","core.fsmonitor=false","-C", path] + args, timeout: 6,
                                   environment: ["GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH":"1"]) else { return nil }
        return (result.status, String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func gitState(_ path: String) -> GitState? {
        if let cached = gitCache[path] { return cached }
        var state: GitState?
        if files.fileExists(atPath: path + "/.git"),
           let top = git(path, ["rev-parse", "--show-toplevel"]), top.status == 0 {
            let branch = git(path, ["rev-parse", "--abbrev-ref", "HEAD"])?.text ?? ""
            guard let statusResult = git(path, ["status", "--porcelain", "--untracked-files=normal"]), statusResult.status == 0 else { return nil }
            let status = statusResult.text
            let remotes = git(path, ["branch", "-r", "--contains", "HEAD"])?.text ?? ""
            var merged = false
            for main in ["origin/HEAD", "origin/main", "origin/master"] where !merged {
                merged = git(path, ["merge-base", "--is-ancestor", "HEAD", main])?.status == 0
            }
            var common = git(path, ["rev-parse", "--path-format=absolute", "--git-common-dir"])?.text ?? ""
            if common.hasSuffix("/.git") { common = String(common.dropLast(5)) }
            state = GitState(top: top.text, branch: branch,
                             dirty: status.isEmpty ? 0 : status.split(separator: "\n").count,
                             pushed: !remotes.isEmpty, merged: merged, common: common,
                             remote: origin(path))
        }
        gitCache[path] = state
        return state
    }

    /// Remote of a repository. A clone of a local clone is followed one step to the real origin.
    private func origin(_ path: String) -> String {
        let remote = git(path, ["config", "--get", "remote.origin.url"])?.text ?? ""
        guard remote.hasPrefix("/") else { return remote }
        let next = git(remote, ["config", "--get", "remote.origin.url"])?.text ?? ""
        return next.isEmpty || next.hasPrefix("/") ? "" : next
    }

    private func ignoredByGit(_ path: String) -> Bool {
        let folder = (path as NSString).deletingLastPathComponent
        return git(folder, ["check-ignore", "-q", path])?.status == 0
    }

    /// Seconds since the path or one of its direct children changed.
    private func age(_ path: String, now: Int) -> Int? {
        var newest = (try? files.attributesOfItem(atPath: path)[.modificationDate] as? Date).map(epoch) ?? 0
        for name in ((try? files.contentsOfDirectory(atPath: path)) ?? []).prefix(200) {
            if let date = try? files.attributesOfItem(atPath: path + "/" + name)[.modificationDate] as? Date {
                newest = max(newest, epoch(date))
            }
        }
        let byFiles = newest > 0 ? now - newest : nil
        guard let events = quiet(path) else { return byFiles }
        return min(events, byFiles ?? events)
    }

    /// Sum of APFS private sizes below a path: what deleting it frees right away.
    private func privateBytes(_ path: String, deadline: Date) -> Int64? {
        guard Date() < deadline else { return nil }
        var total: Int64 = 0
        var pending = [path]
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        if info.st_mode & S_IFMT == S_IFREG {
            let size = private_size(path)
            guard size >= 0 else { return nil }
            return size
        }
        let limit = min(deadline, Date().addingTimeInterval(3))
        var counter = 0
        while let folder = pending.popLast() {
            guard let names = try? files.contentsOfDirectory(atPath: folder) else { return nil }
            for name in names {
                let item = folder + "/" + name
                guard lstat(item, &info) == 0 else { return nil }
                let mode = info.st_mode & S_IFMT
                if mode == S_IFDIR {
                    pending.append(item)
                } else if mode == S_IFREG {
                    if info.st_nlink > 1 { continue }
                    let size = private_size(item)
                    if size < 0 { return nil }
                    total += size
                }
                counter += 1
                if counter % 2_000 == 0 && Date() > limit {
                    return nil
                }
            }
        }
        return total
    }

    // MARK: Building blocks

    // Measure actionable paths first, largest first within that group. A slow
    // simulator tree must not consume the budget for every project on the Mac.
    private func estimateSizes(_ measures: inout [Measure], budget: TimeInterval) {
        let deadline = Date().addingTimeInterval(budget)
        var jobs: [(group: Int, row: Int, direct: Bool, bytes: Int64)] = []
        let pending = measures.indices.filter { measures[$0].estimate.basis.isEmpty }
        for index in pending {
            let group = measures[index]
            if Discovery.reviewKinds.contains(group.kind) { continue }
            for (row, member) in group.members.enumerated() where member.verdict != "geschützt" {
                let direct = group.action == "delete" && member.verdict == "neu erzeugbar"
                jobs.append((index, row, direct, member.bytes))
            }
        }
        jobs.sort { $0.direct != $1.direct ? $0.direct : $0.bytes > $1.bytes }
        for job in jobs {
            if Date() >= deadline { break }
            let path = measures[job.group].members[job.row].path
            if let bytes = privateBytes(path, deadline: deadline) {
                measures[job.group].members[job.row].privateBytes = min(job.bytes, bytes)
            }
        }
        for index in pending {
            measures[index].estimate = estimate(measures[index].members)
        }
    }

    private func estimate(_ members: [Member]) -> Estimate {
        let visible = members.filter { $0.verdict != "geschützt" }
        let high = visible.reduce(Int64(0)) { $0 + $1.bytes }
        let low = visible.reduce(Int64(0)) { $0 + ($1.privateBytes ?? 0) }
        let measured = visible.allSatisfy { $0.privateBytes != nil }
        if high == 0 { return Estimate(low: 0, high: 0, open: false, basis: dm("Alle Pfade sind derzeit geschützt.")) }
        if !measured {
            return Estimate(low: nil, high: high, open: true,
                            basis: dm("Der Scan zeigt die belegten Blöcke. Ob Klone oder Snapshots dieselben Blöcke nutzen, ist ungeprüft."))
        }
        if low * 10 < high * 7 {
            return Estimate(low: low, high: high, open: true,
                            basis: dm("Nur \(format(low)) von \(format(high)) gehören allein diesen Dateien. Klone oder Snapshots nutzen den Rest mit. Wie viel Platz du sparst, ist offen."))
        }
        return Estimate(low: low, high: high, open: false,
                        basis: dm("Laut APFS nutzen nur diese Dateien die Blöcke. Beim Löschen gibt APFS sie direkt frei."))
    }

    private func judge(_ path: String, _ activity: Activity, now: Int, base: String = "neu erzeugbar") -> (String, [String]) {
        let users = activity.users(of: path)
        if !users.isEmpty {
            return ("geschützt", [dm("In Benutzung: ") + users.prefix(2).joined(separator: "; ")
                                  + (users.count > 2 ? dm(" und \(users.count - 2) weitere") : "") + "."])
        }
        guard let seconds = age(path, now: now) else {
            return ("sichten", [dm("Das Änderungsdatum des Ordners ist nicht verfügbar.")])
        }
        if seconds < quietPeriod {
            return ("geschützt", [dm("Letzte Änderung vor \(max(1, seconds / 60)) Min. DiskMoth wartet, bis sich \(quietPeriod / 60) Min. lang nichts mehr ändert.")])
        }
        if base == "neu erzeugbar" && (!activity.processListRead || !activity.openFilesRead) {
            return ("sichten", [dm("DiskMoth konnte nicht alle laufenden Prozesse prüfen. Prüfe den Pfad in DiskMoth erneut.")])
        }
        return (base, [])
    }

    private func finish(_ measure: inout Measure) {
        let open = measure.members.filter { $0.verdict != "geschützt" }
        if measure.members.isEmpty {
            // Measures without paths (swap) keep the size and verdict their rule set.
            let basis = measure.estimate.open ? (measure.estimate.high ?? 0) / 2 : measure.estimate.high ?? 0
            measure.expected = basis
            return
        }
        measure.bytes = open.reduce(0) { $0 + $1.bytes }
        measure.protectedBytes = measure.members.filter { $0.verdict == "geschützt" }.reduce(0) { $0 + $1.bytes }
        if open.isEmpty && !measure.members.isEmpty {
            measure.verdict = "geschützt"
        } else if measure.verdict == "neu erzeugbar" && !open.contains(where: { $0.verdict == "neu erzeugbar" }) {
            measure.verdict = "sichten"
        }
        measure.members.sort { ($0.verdict == "geschützt" ? 0 : 1, $0.bytes) > ($1.verdict == "geschützt" ? 0 : 1, $1.bytes) }
        if Discovery.reviewKinds.contains(measure.kind) {
            measure.expected = 0
            measure.estimate = Estimate(low:nil, high:nil, open:true, basis:dm("Nur belegte Blöcke. Kein Löschvorschlag."))
            return
        }
        let basis = measure.estimate.low ?? (measure.estimate.open ? (measure.estimate.high ?? 0) / 2 : measure.estimate.high ?? 0)
        let weight: Int64 = measure.verdict == "neu erzeugbar" ? 10 : measure.verdict == "sichten" ? 6 : 0
        measure.expected = basis * weight / 10
    }

    private func measure(_ kind: String, _ id: String, _ title: String, verdict: String, action: String,
                         reason: String, step: String, how: [String], consequences: String,
                         members: [Member]) -> Measure {
        Measure(id: id, kind: kind, title: title, verdict: verdict, bytes: 0, protectedBytes: 0,
                estimate: Estimate(low: nil, high: nil, open: true, basis: ""), reason: reason, evidence: [],
                step: step, how: how, consequences: consequences, action: action, command: nil,
                members: members, expected: 0)
    }

    /// Squash merges have a different commit ID. An identical complete tree on
    /// the first-parent history proves that the project state was published.
    private func godotBlock(_ root: String, activity: Activity, godot: Bool = true) -> String? {
        let users = activity.users(of: root)
        if let user = users.first { return dm("Worktree in Benutzung: ") + user }
        guard activity.processListRead, activity.openFilesRead else { return dm("DiskMoth konnte nicht alle laufenden Prozesse prüfen.") }
        guard (quiet(root) ?? quietPeriod) >= quietPeriod else { return dm("Im Worktree gab es kürzlich Änderungen.") }
        guard let top = git(root, ["rev-parse", "--show-toplevel"]), top.status == 0, top.text == root,
              GodotOutput.regular(root + "/.git"),
              let state = git(root, ["status", "--porcelain", "--untracked-files=normal"]), state.status == 0 else {
            return dm("Der Git-Worktree lässt sich nicht zuverlässig prüfen.")
        }
        guard state.text.isEmpty else { return dm("Im Worktree gibt es lokale Änderungen.") }
        guard !godot || git(root, ["ls-files", "--error-unmatch", "game/project.godot"])?.status == 0 else {
            return dm("Die Godot-Projektdatei ist nicht in Git gesichert.")
        }
        let main = "refs/remotes/origin/main"
        if git(root, ["merge-base", "--is-ancestor", "HEAD", main])?.status == 0 { return nil }
        guard let tree = git(root, ["rev-parse", "HEAD^{tree}"]), tree.status == 0,
              let history = git(root, ["log", "--first-parent", "-256", "--format=%T", main]),
              history.status == 0, history.text.split(separator: "\n").contains(Substring(tree.text)) else {
            return dm("Der lokale Git-Stand ist in origin/main nicht belegt.")
        }
        return nil
    }

    // MARK: Rules

    func advise(scan: Scan, target: Int64, free: Int64, budget: TimeInterval = 10, only: Set<String>? = nil) -> Advice {
        let raw = evaluate(scan: scan, target: target, free: free, budget: budget, only: only)
        let current = applying(Protection.read(now:policyClock()), to: raw)
        guard only == nil, target == 0, let archive = try? Archive(create:false) else { return current }
        return current.proposal(in:archive,settings:Settings(),free:free,actions:archive.actions(),now:epoch()).0
    }

    func evaluate(scan: Scan, target: Int64, free: Int64, budget: TimeInterval = 10, only: Set<String>? = nil) -> Advice {
        let now = epoch()
        gitCache.removeAll()
        let policy = Protection.read(now:policyClock())
        let deadline = Date().addingTimeInterval(max(30,budget))
        let reviewRuns = (try? AgentStore(Archive.location())).flatMap {
            try? ArtifactInspector.runs($0,only:only,deadline:deadline)
        } ?? [:]
        var dirs = scan.entries.filter { $0.kind == "dir" }
        // A small builds folder may be missing from the inventory. Only probe a
        // physical project seen in this scan, or its explicitly requested child.
        let known = Set(dirs.map(\.path))
        var workspaces = Set(dirs.compactMap { ProjectRoot($0.path)?.path })
        if let only { workspaces = Set(only.compactMap { ProjectRoot($0)?.path }) }
        for workspace in workspaces {
            let path = workspace + "/builds"
            guard !known.contains(path), GodotOutput.locate(path) != nil,
                  let value = RunMeasurement.measure([path],budget:min(2,deadline.timeIntervalSinceNow))[path],
                  let bytes = value.bytes, value.state == "present" else { continue }
            dirs.append(Entry(path:path,bytes:bytes,newBytes:0,group:dm("Builds und Tests"),kind:"dir"))
        }
        let root = scan.root

        // Candidates by path pattern. The owning rule gathers evidence afterwards.
        struct Draft { let kind: String; let entry: Entry }
        var drafts: [Draft] = []
        let tempParents = ["/private/tmp"] + (root.map { [$0 + "/tmp"] } ?? [])
        let caches: [(suffix: String, tool: String, command: String, processes: [String])] = [
            ("/.npm", "npm", "npm cache clean --force", ["npm"]),
            ("/Library/Caches/pnpm", "pnpm", "pnpm store prune", ["pnpm"]),
            ("/Library/pnpm/store", "pnpm", "pnpm store prune", ["pnpm"]),
            ("/.pnpm-store", "pnpm", "pnpm store prune", ["pnpm"]),
            ("/.cache/uv", "uv", "uv cache clean", ["uv"]),
            ("/Library/Caches/pypoetry", "Poetry", "poetry cache clear --all .", ["poetry"]),
            ("/Library/Caches/pip", "pip", "pip cache purge", ["pip", "pip3"]),
            ("/Library/Caches/CocoaPods", "CocoaPods", "pod cache clean --all", ["pod"]),
            ("/.gradle/caches", "Gradle", dm("./gradlew --stop, danach den Ordner löschen"), ["gradle", "GradleDaemon"]),
            ("/Library/Caches/ms-playwright", dm("Playwright-Browser"), "npx playwright uninstall --all", ["playwright", "Google Chrome for Testing"]),
            ("/Library/Caches/deno", "Deno", "deno clean", ["deno"]),
            ("/Library/Caches/Homebrew", "Homebrew", "brew cleanup -s", ["brew"]),
            ("/Library/Caches/Yarn", "Yarn", "yarn cache clean", ["yarn"]),
            ("/.bun/install/cache", "Bun", "bun pm cache rm", ["bun"]),
        ]
        let models = ["/.omlx/models", "/.cache/huggingface", "/.ollama/models", "/.android/avd",
                      "/Library/Android/sdk/system-images"]
        let dirByPath = Dictionary(dirs.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let godotScopes = Set(dirs.compactMap { GodotOutput.locate($0.path) == nil ? nil : $0.path })
        let contexts = Set((only ?? []).map { ($0 as NSString).deletingLastPathComponent })
        // Find exact scopes before considering their containers. Keep Git and review
        // evidence separate from actionable children and never descend into packages.
        var nestedPaths = godotScopes.union(reviewRuns.keys)
        for entry in scan.entries where entry.bytes > 0 {
            let path = entry.path
            guard let kind = Discovery.kind(entry), !privateAgentPath(path), validAgentPath(path),
                  !reviewRuns.keys.contains(where:{ isUnder(path,$0) }) else { continue }
            let parent = (path as NSString).deletingLastPathComponent
            if kind == "test-output", GodotOutput.locate(parent)?.output == .builds { continue }
            if only == nil || only!.contains(path) { drafts.append(Draft(kind:kind,entry:entry)) }
            nestedPaths.insert(path)
        }
        let discovered = Set(drafts.map { $0.entry.path })
        for entry in dirs where only == nil || only!.contains(entry.path) || (contexts.contains(entry.path) && GodotOutput.locate(entry.path) != nil) {
            let path = entry.path
            let name = (path as NSString).lastPathComponent
            let parent = (path as NSString).deletingLastPathComponent
            if path.contains(".fcpbundle/"), let source = FinalCutMedia.locate(path) {
                if source.media == .transcoded && ["High Quality Media", "Proxy Media"].contains(where: {
                    dirByPath[path + "/" + $0] != nil
                }) { continue }
                if entry.bytes > 0 { drafts.append(Draft(kind: "fcp", entry: entry)) }
                continue
            }
            // A nested folder name must never turn managed content into a cleanup target.
            if path.lowercased().contains(".fcpbundle/") || path.contains("/MobileSync/Backup/") && !parent.hasSuffix("/MobileSync/Backup")
                || path.contains("/CoreSimulator/Devices/") && !parent.hasSuffix("/CoreSimulator/Devices") { continue }
            if let found = GodotOutput.locate(path) {
                drafts.append(Draft(kind: "godot-" + found.output.rawValue, entry: entry))
                continue
            }
            if let workspace = ProjectRoot(path), workspace.worktree != nil,
               isUnder(path,workspace.path + "/review") || isUnder(path,workspace.path + "/builds") { continue }
            if reviewRuns.keys.contains(where:{ isUnder($0,path) }) { continue }
            if let workspace = ProjectRoot(path), workspace.path != path,
               ["node_modules", ".venv", ".next"].contains(name), !privateAgentPath(path),
               !parent.split(separator:"/").contains(where: { ["node_modules",".venv",".next",".git","review","builds"].contains($0) || $0.hasSuffix(".app") }) {
                drafts.append(Draft(kind:"build",entry:entry))
                continue
            }
            if discovered.contains(path) { continue }
            guard entry.bytes >= 64 * mib || path.hasSuffix("/Library/Caches/ms-playwright") else { continue }
            if parent.hasSuffix("/Library/Application Support/MobileSync/Backup") {
                drafts.append(Draft(kind: "backup", entry: entry))
            } else if tempParents.contains(parent) || (parent.hasSuffix("/T") && parent.hasPrefix("/private/var/folders/")) {
                drafts.append(Draft(kind: "tmp", entry: entry))
            } else if parent.hasSuffix("/Library/Developer/Xcode/DerivedData") {
                drafts.append(Draft(kind: "derived", entry: entry))
            } else if parent.hasSuffix("/Library/Developer/CoreSimulator/Devices") {
                drafts.append(Draft(kind: "simulator", entry: entry))
            } else if caches.contains(where: { path.hasSuffix($0.suffix) }) {
                drafts.append(Draft(kind: "cache", entry: entry))
            } else if models.contains(where: { path.hasSuffix($0) }) {
                drafts.append(Draft(kind: "models", entry: entry))
            } else if let workspace = ProjectRoot(path), workspace.worktree != nil, workspace.path == path, GodotOutput.regular(path + "/.git") {
                drafts.append(Draft(kind: "worktree", entry: entry))
            } else if [dm("Builds und Tests"), dm("Abhängigkeiten"), dm("Prüfartefakte")].contains(entry.group),
                      let project = ProjectRoot(path), project.worktree == nil, project.path != path, entry.bytes >= 200 * mib,
                      ["node_modules", ".venv", ".next", ".build", ".turbo", "test-results", "playwright-report",
                       "blob-report", "artifacts", ".artifacts", "builds"].contains(name) {
                drafts.append(Draft(kind: "build", entry: entry))
            } else if name == ".Trash" && parent == home {
                drafts.append(Draft(kind: "trash", entry: entry))
            } else if name == "vm_bundles" && parent.hasSuffix("/Application Support/Claude") {
                drafts.append(Draft(kind: "vm", entry: entry))
            } else if name == "com.google.Chrome.code_sign_clone" {
                drafts.append(Draft(kind: "chrome", entry: entry))
            }
        }
        // Preserve the outer scope as context only. Never offer its removal or
        // add the children's blocks twice, including when checking just the parent.
        for entry in dirs where ["node_modules",".next",".venv"].contains((entry.path as NSString).lastPathComponent) {
            if ProjectRoot(entry.path) != nil { nestedPaths.insert(entry.path) }
        }
        let sizes = Dictionary(scan.entries.map { ($0.path,$0.bytes) }, uniquingKeysWith: { first,_ in first })
        let scopes = Set(drafts.filter { ["worktree","cache","tmp","build"].contains($0.kind) }.map { $0.entry.path })
        var contained = [String:Int64]()
        for child in nestedPaths {
            var parent = (child as NSString).deletingLastPathComponent
            while parent.count > 1 {
                if nestedPaths.contains(parent) { break }
                // Small Godot builds may come from the targeted measurement above.
                if scopes.contains(parent), let size = dirByPath[child]?.bytes ?? sizes[child] {
                    contained[parent,default:0] += size
                }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        let contextRows = drafts.compactMap { draft -> Member? in
            let path = draft.entry.path
            guard let part = contained[path] else { return nil }
            let rest = max(0,draft.entry.bytes - part)
            return Member(path:path,bytes:rest,verdict:"geschützt",
                reasons:[dm("Nur der Rest außerhalb der einzeln erfassten Unterordner. Gesamtgröße ") + format(draft.entry.bytes) + dm(". Den übergeordneten Ordner behalten.")])
        }
        drafts.removeAll { contained[$0.entry.path] != nil }
        // Diagnostic rows may describe material within a protected folder.
        drafts.sort { $0.entry.path.count < $1.entry.path.count }
        var chosen: [Draft] = []
        for draft in drafts {
            if ProviderRegistry.photoLibrary(draft.entry.path) { continue }
            let covered = chosen.contains { outer in
                if Discovery.reviewKinds.contains(outer.kind) { return false }
                if Discovery.reviewKinds.contains(draft.kind), ["godot-review","godot-builds"].contains(outer.kind) { return false }
                return isUnder(draft.entry.path,outer.entry.path)
            }
            if covered { continue }
            chosen.append(draft)
        }
        let docker = only == nil
            ? scan.entries.first { $0.kind == "file" && ProviderRegistry.owner($0.path)?.id=="docker" }
            : nil
        let roots = only == nil ? Set(scan.residue?.parts.map { $0.key.location.root } ?? []) : []
        var watch = Set(chosen.map { ProjectRoot($0.entry.path)?.path ?? $0.entry.path })
        watch.formUnion(reviewRuns.keys.compactMap { ProjectRoot($0)?.path })
        if let docker { watch.insert(docker.path) }
        let activity = Activity.capture(under:Array(watch.union(roots)))
        func of(_ kind: String) -> [Entry] { chosen.filter { $0.kind == kind }.map(\.entry).sorted { $0.bytes > $1.bytes } }
        var measures: [Measure] = []
        if !contextRows.isEmpty {
            measures.append(measure("container","container",dm("Übergeordnete Ordner"),verdict:"geschützt",action:"none",
                reason:dm("Die Unterordner werden getrennt geprüft."),step:dm("Nur einzelne Unterordner prüfen."),
                how:[],consequences:dm("Der restliche Inhalt bleibt erhalten."),members:contextRows))
        }

        // Device backups: one decision per device.
        for entry in of("backup") {
            let info = (try? Data(contentsOf: URL(fileURLWithPath: entry.path + "/Info.plist")))
                .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            let device = (info?["Device Name"] ?? info?["Display Name"]) as? String
            let product = (info?["Product Name"] ?? info?["Product Type"]) as? String
            let date = info?["Last Backup Date"] as? Date
            let label = [device, product].compactMap { $0 }.joined(separator: ", ")
            var verdict = "sichten"
            var reasons: [String] = []
            if activity.isRunning(["AppleMobileBackup", "MobileBackup"]) || !activity.users(of: entry.path).isEmpty {
                verdict = "geschützt"
                reasons.append(dm("Ein Backup läuft gerade oder der Ordner ist geöffnet."))
            }
            let members = [Member(path: entry.path, bytes: entry.bytes, verdict: verdict, reasons: reasons,
                                  label: label.isEmpty ? nil : label)]
            var item = measure("backup", "backup:" + entry.path,
                               dm("Lokales Backup") + (device.map { dm(" von „\($0)“") } ?? dm(" (Gerät unbekannt)")),
                               verdict: verdict, action: "app",
                               reason: dm("Dieses lokale Backup stammt aus dem Finder. Nur mit dem Gerät kannst du es neu erstellen."),
                               step: dm("Lösche das Backup im Finder unter „Backups verwalten“ nur, wenn du das Gerät in iCloud gesichert hast oder nicht mehr brauchst."),
                               how: [dm("Verbinde das Gerät per Kabel und wähle es in der Seitenleiste des Finders aus."),
                                     dm("Klicke unter „Allgemein“ auf „Backups verwalten …“."),
                                     dm("Markiere das Backup") + (device.map { " „\($0)“" } ?? "") + (date.map { dm(" vom ") + clock(epoch($0), day: true) } ?? "") + dm(" und wähle „Backup löschen“."),
                                     dm("Ohne Gerät: Systemeinstellungen → Allgemein → Speicher → iOS-Dateien")],
                               consequences: dm("Der gesicherte Stand") + (date.map { dm(" vom ") + clock(epoch($0), day: true) } ?? "") + dm(" geht verloren. Ohne iCloud-Backup oder neues lokales Backup kannst du dieses Gerät nicht wiederherstellen."),
                               members: members)
            if let date {
                let days = (now - epoch(date)) / 86_400
                item.evidence.append(dm("Letztes Backup: \(clock(epoch(date), day: true))") + (days > 0 ? dm(", vor \(days) Tagen.") : dm(", heute.")))
            } else {
                item.evidence.append(dm("DiskMoth kann die Datei Info.plist im Backup nicht lesen. Gerät und Datum findest du im Finder."))
            }
            if let product { item.evidence.append(dm("Gerät: \(product).")) }
            if (info?["Product Version"] as? String) != nil { item.evidence.append(dm("iOS-Version im Backup: \(info?["Product Version"] as? String ?? "").")) }
            item.estimate = estimate(members)
            item.estimate.basis = dm("Belegte Dateiblöcke laut Scan. Backups teilen in der Regel keine Blöcke mit anderen Dateien.")
            item.members = members
            measures.append(item)
        }

        // Docker: one sparse image file. What is freed depends on what is removed inside.
        if let docker {
            let running = activity.isRunning(["com.docker.backend", "Docker Desktop"])
            let inUse = !activity.users(of: docker.path).isEmpty || running
            var item = measure("docker", "docker", dm("Docker-Image-Datei verkleinern"), verdict: "sichten", action: "app",
                               reason: dm("Docker.raw enthält alle Images, Container, Volumes und den Build-Cache. Wenn du die Datei löschst, geht alles verloren."),
                               step: ProviderRegistry.owner(docker.path)?.step ?? dm("Im lokalen Docker Desktop prüfen."),
                               how: [dm("Dateien → App-Speicher → Docker öffnen"),
                                     dm("Nur beim laufenden lokalen Dienst die Auskunft aktualisieren"),
                                     dm("Images und Build-Cache getrennt prüfen. Container, Volumes und geteilte Layer behalten.")],
                               consequences: dm("Entfernte Images musst du neu laden oder bauen. Volumes enthalten oft Datenbanken. Löschst du das Volume, gehen sie verloren."),
                               members: [Member(path: docker.path, bytes: docker.bytes, verdict: "sichten",
                                                reasons: inUse ? [dm("Docker läuft und nutzt die Datei.")] : [],
                                                label: "Docker.raw", logical: docker.logical)])
            if let logical = docker.logical {
                item.evidence.append(dm("Sparse-Datei: \(format(logical)) adressiert, \(format(docker.bytes)) belegt. Nur der belegte Teil kostet Platz."))
            }
            let reclaimable = running ? ProviderRegistry.dockerReport():nil
            let provider = SearchHistory.docker(reclaimable)
            item.members[0].providerState = provider.state
            item.members[0].providerFingerprint = provider.fingerprint
            item.evidence.append(reclaimable.map { dm("Docker meldet: \($0).") }
                                 ?? dm("Docker läuft nicht. Erst wenn Docker läuft, zeigt dir docker system df, wie viel Platz du sparen kannst."))
            item.estimate = Estimate(low: nil, high: docker.bytes, open: true,
                                     basis: dm("Wie viel Platz du sparst, hängt davon ab, was du in Docker löschst. Höchstens der belegte Teil der Datei kann frei werden."))
            measures.append(item)
        }

        struct LibraryMedia: Hashable {
            let library: URL
            let media: FinalCutMedia
        }
        var libraryMedia: [LibraryMedia: [Member]] = [:]
        for entry in of("fcp") {
            guard let source = FinalCutMedia.locate(entry.path) else { continue }
            let key = LibraryMedia(library: source.library, media: source.media)
            let hasLibrary = files.fileExists(atPath: source.library.appendingPathComponent("CurrentVersion.flexolibrary").path)
            let render = source.media == .render && hasLibrary
            let reason: String
            if !hasLibrary {
                reason = dm("DiskMoth konnte die Mediathekdatei am gemessenen Pfad nicht bestätigen. Öffne die Mediathek in Final Cut.")
            } else if render {
                reason = dm("Der Scan hat den Renderordner im Ereignis gemessen.")
            } else if source.media == .transcoded {
                reason = dm("Der Scan weist Proxy-Medien und optimierte Medien hier nicht einzeln aus.")
            } else {
                reason = dm("Ob alle zugehörigen Originalclips erreichbar sind, lässt sich nur in der Mediathek prüfen.")
            }
            libraryMedia[key, default: []].append(Member(path: entry.path, bytes: entry.bytes,
                verdict: render ? "neu erzeugbar" : "sichten", reasons: [reason], label: source.event.lastPathComponent))
        }
        for (key, members) in libraryMedia {
            let media = key.media
            let library = key.library.deletingPathExtension().lastPathComponent
            let render = media == .render
            let canRender = render && members.allSatisfy { $0.verdict == "neu erzeugbar" }
            let open = dm("Öffne „") + library + dm("“ in Final Cut Pro. Falls Final Cut eine Aktualisierung verlangt, prüfe sie zuerst.")
            var how = [open]
            if render {
                how.append(dm("Wähle die Mediathek und unter Ablage den Befehl für generierte Mediathekdateien."))
                how.append(dm("Wähle ausschließlich „Renderdateien löschen“ und „Alle“. Bestätige die Auswahl."))
            } else {
                how.append(dm("Prüfe für die betroffenen Clips, ob alle Ursprungsdateien erreichbar sind. Verbinde fehlende Originalmedien erneut."))
                if media != .transcoded {
                    how.append(dm("Wenn du diese Arbeitskopien entbehren kannst, öffne unter Ablage den Dialog für generierte Ereignisdateien und wähle nur „") + media.title + dm(" löschen“."))
                }
            }
            var item = measure("fcp", "fcp:" + media.rawValue + ":" + key.library.path,
                               media.title + (render ? dm(" löschen") : dm(" prüfen")) + " · " + library,
                               verdict: canRender ? "neu erzeugbar" : "sichten", action: "app",
                               reason: render ? dm("Final Cut berechnet Renderdateien für die Wiedergabe der Timeline.")
                                              : dm("Final Cut kann Arbeitskopien aus erreichbaren Originalmedien erneut erzeugen."),
                               step: render ? dm("Wähle in Final Cut nur die Renderdateien dieser Mediathek aus.")
                                            : dm("Prüfe vor dem Aufräumen die Originalclips in Final Cut."),
                               how: how,
                               consequences: render ? dm("Die Timeline muss bei Bedarf neu rendern.")
                                                    : dm("Ohne erreichbare Originale kann eine entfernte Arbeitskopie beim Schnitt fehlen."),
                               members: members)
            item.evidence = [key.library.path]
            if !canRender {
                item.estimate = Estimate(low: nil, high: members.reduce(0) { $0 + $1.bytes }, open: true,
                                         basis: dm("Der Scan zeigt die belegten Blöcke. Der mögliche Gewinn hängt von der Prüfung in Final Cut ab."))
            }
            measures.append(item)
        }

        // Temporary test folders, grouped by name family.
        var families: [String: [Entry]] = [:]
        for entry in of("tmp") {
            let name = (entry.path as NSString).lastPathComponent
            let cut = name.firstIndex { "-._".contains($0) }
            families[cut.map { String(name[..<$0]) } ?? name, default: []].append(entry)
        }
        var loose: [Entry] = []
        var groups: [(key: String, entries: [Entry])] = []
        for (key, entries) in families {
            if entries.count >= 2 && entries.reduce(0, { $0 + $1.bytes }) >= 300 * mib { groups.append((key, entries)) }
            else { loose += entries }
        }
        if !loose.isEmpty { groups.append(("", loose.filter { $0.bytes >= 200 * mib })) }
        for group in groups where !group.entries.isEmpty {
            var remotes = Set<String>()
            let members = group.entries.sorted { $0.bytes > $1.bytes }.map { entry -> Member in
                var (verdict, reasons) = judge(entry.path, activity, now: now)
                let repo = [entry.path, entry.path + "/repo"].first { files.fileExists(atPath: $0 + "/.git") }
                if let repo, let state = gitState(repo) {
                    let name = ((state.remote as NSString).lastPathComponent as NSString).deletingPathExtension
                    if !name.isEmpty { remotes.insert(name) }
                    if state.dirty > 0 && verdict != "geschützt" {
                        verdict = "sichten"
                        reasons.append(dm("Lokal geänderte Dateien im Git-Repository · \(state.dirty)"))
                    } else if !state.pushed && verdict != "geschützt" {
                        verdict = "sichten"
                        reasons.append(dm("Einige Commits auf „\(state.branch)“ fehlen auf allen Remote-Branches."))
                    } else if verdict != "geschützt" {
                        reasons.append(dm("Die Git-Kopie hat keine lokalen Änderungen. Der Stand ist auch im Remote-Repository gespeichert."))
                    }
                }
                let inside = dirs.filter { isUnder($0.path, entry.path) && $0.path != entry.path }
                let generated = ["node_modules", "npm-cache", "playwright-browsers", ".next", "_cacache", ".turbo", "test-results", "DerivedData", "build"]
                var top: [Entry] = []
                for folder in inside.sorted(by: { $0.path.count < $1.path.count })
                where generated.contains((folder.path as NSString).lastPathComponent) && !top.contains(where: { isUnder(folder.path, $0.path) }) {
                    top.append(folder)
                }
                let share = top.reduce(0) { $0 + $1.bytes }
                if entry.bytes > 0 && share * 10 >= entry.bytes * 3 {
                    let names = Array(Set(top.map { ($0.path as NSString).lastPathComponent })).sorted().prefix(3).joined(separator: ", ")
                    reasons.append(dm("\(share * 100 / entry.bytes) % sind installierte Pakete und Build-Ausgaben (\(names))."))
                }
                if verdict == "neu erzeugbar" {
                    let known = Set(["node_modules", "npm-cache", "playwright-browsers", ".next", "_cacache", ".turbo",
                                     "test-results", "playwright-report", "blob-report", "DerivedData"])
                    let contents = try? files.contentsOfDirectory(atPath: entry.path).filter { $0 != ".DS_Store" }
                    if let contents, !contents.isEmpty, contents.allSatisfy({ name in
                        known.contains(name) && DirectoryStamp.read(entry.path + "/" + name) != nil
                    }) {
                        reasons.append(dm("Der Ordner enthält nur bekannte Paket- und Build-Ordner."))
                    } else {
                        verdict = "sichten"
                        reasons.append(dm("Der Ordner kann eigene Dateien oder einen Git-Stand enthalten."))
                    }
                }
                return Member(path: entry.path, bytes: entry.bytes, verdict: verdict, reasons: reasons)
            }
            let origin = remotes.sorted().joined(separator: ", ")
            let title = group.key.isEmpty ? dm("Weitere temporäre Ordner")
                : dm("Temporäre Prüfordner „\(group.key)…“") + (origin.isEmpty ? "" : dm(" von \(origin)"))
            var item = measure("tmp", "tmp:" + group.key, title, verdict: "neu erzeugbar", action: "delete",
                               reason: dm("Hier liegen Arbeitsordner von Tests und Prüfungen. Nach Abschluss des jeweiligen Laufs brauchst du sie dafür nicht mehr."),
                               step: dm("Hier kannst du ungenutzte Prüfordner löschen. Sonst räumt macOS /private/tmp erst beim Neustart oder nach drei Tagen ohne Zugriff auf."),
                               how: [dm("Wähle die Ordner aus und bestätige die Pfade im Löschdialog."),
                                     dm("Direkt vor dem Löschen prüft DiskMoth erneut, ob ein Programm die Ordner nutzt.")],
                               consequences: dm("Die Testbuilds, Pakete und Berichte dieser Läufe gehen verloren. Ein neuer Lauf legt sie wieder an. Aktive und kürzlich geänderte Ordner bleiben erhalten."),
                               members: members)
            let active = members.filter { $0.verdict == "geschützt" }.count
            item.evidence.append(dm("\(members.count) Ordner, davon \(active) aktiv oder kürzlich geändert und deshalb geschützt."))
            if !origin.isEmpty { item.evidence.append(dm("Die enthaltenen Git-Klone zeigen auf \(origin).")) }
            measures.append(item)
        }

        // Xcode DerivedData.
        let derived = of("derived")
        if !derived.isEmpty {
            let building = activity.isRunning(["xcodebuild", "SWBBuildService"])
            let members = derived.map { entry -> Member in
                var (verdict, reasons) = judge(entry.path, activity, now: now)
                if building {
                    verdict = "geschützt"
                    reasons.append(dm("Ein Xcode-Build läuft gerade."))
                } else if let plist = NSDictionary(contentsOfFile: entry.path + "/info.plist"),
                          let workspace = plist["WorkspacePath"] as? String, !workspace.isEmpty {
                    reasons.append(dm("Build-Daten für \((workspace as NSString).lastPathComponent)."))
                } else if verdict != "geschützt" {
                    verdict = "sichten"
                    reasons.append(dm("Xcode konnte dem Ordner kein Projekt zuordnen."))
                }
                return Member(path: entry.path, bytes: entry.bytes, verdict: verdict, reasons: reasons)
            }
            var item = measure("derived", "derived", dm("Xcode DerivedData leeren"), verdict: "neu erzeugbar", action: "delete",
                               reason: dm("Xcode legt hier Zwischenergebnisse, Indizes und Modul-Caches ab. Beim nächsten Build entstehen sie neu."),
                               step: dm("Lösche ungenutzte DerivedData-Ordner nur, wenn kein Build läuft."),
                               how: [dm("In Xcode: Settings → Locations → Pfeil neben „Derived Data“ öffnet den Ordner"),
                                     dm("Oder im Projekt: Product → Clean Build Folder"),
                                     dm("Wähle hier die Ordner aus und bestätige die Pfade im Löschdialog.")],
                               consequences: dm("Der nächste Build und die Indizierung dauern länger."),
                               members: members)
            item.evidence.append(building ? dm("Ein Xcode-Build läuft. Genutzte Ordner sind geschützt.") : dm("Derzeit läuft kein xcodebuild."))
            measures.append(item)
        }

        // Simulators.
        let simulators = of("simulator").filter { $0.bytes >= 300 * mib }
        if !simulators.isEmpty {
            let members = simulators.map { entry -> Member in
                let plist = NSDictionary(contentsOfFile: entry.path + "/device.plist")
                let name = plist?["name"] as? String
                let runtime = (plist?["runtime"] as? String)?.components(separatedBy: ".").last?.replacingOccurrences(of: "-", with: " ")
                let booted = (plist?["state"] as? Int) == 3 || !activity.users(of: entry.path).isEmpty
                let udid = (entry.path as NSString).lastPathComponent
                return Member(path: entry.path, bytes: entry.bytes, verdict: booted ? "geschützt" : "sichten",
                              reasons: booted ? [dm("Der Simulator läuft oder hält Dateien geöffnet.")]
                                              : [dm("Enthält installierte Apps und Testdaten dieses Simulators.")],
                              label: [name, runtime].compactMap { $0 }.joined(separator: ", "),
                              command: "xcrun simctl delete \(udid)")
            }
            var item = measure("simulator", "simulator", dm("Nicht mehr gebrauchte Simulatoren löschen"), verdict: "sichten", action: "command",
                               reason: dm("Jeder Simulator hat ein eigenes Dateisystem mit Apps und Daten."),
                               step: dm("Lösche Simulatoren, die du nicht mehr brauchst, in Xcode oder mit simctl."),
                               how: [dm("Unter „Simulatoren“ kannst du das Gerät zurücksetzen. Das Gerät bleibt erhalten, die Apps und Daten werden gelöscht."),
                                     dm("Xcode → Window → Devices and Simulators → Simulators → Rechtsklick → Delete"),
                                     dm("Im Terminal: xcrun simctl delete unavailable entfernt Simulatoren ohne passende Runtime"),
                                     dm("Einzelnen Simulator löschen: xcrun simctl delete UDID (steht beim Pfad)"),
                                     dm("Runtimes selbst: Xcode → Settings → Components")],
                               consequences: dm("Du verlierst die Apps und Testdaten des Simulators. In Xcode kannst du den Simulator neu anlegen."),
                               members: members)
            item.command = "xcrun simctl delete unavailable"
            measures.append(item)
        }

        // Package caches.
        let cached = of("cache")
        if !cached.isEmpty {
            let members = cached.map { entry -> Member in
                let rule = caches.first { entry.path.hasSuffix($0.suffix) }!
                var (verdict, reasons) = judge(entry.path, activity, now: now)
                if verdict != "geschützt", activity.isRunning(rule.processes) {
                    verdict = "geschützt"
                    reasons = [dm("\(rule.tool) läuft gerade.")]
                }
                return Member(path: entry.path, bytes: entry.bytes, verdict: verdict, reasons: reasons,
                              label: rule.tool, command: rule.command)
            }
            let item = measure("cache", "cache", dm("Paket-Caches leeren"), verdict: "neu erzeugbar", action: "delete",
                               reason: dm("Hier liegen heruntergeladene Pakete und Browser. Der Paketmanager lädt sie bei Bedarf erneut."),
                               step: dm("Leere den Cache mit dem passenden Befehl oder lösche hier ungenutzte Cache-Ordner."),
                               how: [dm("Den Befehl für das jeweilige Programm findest du beim Pfad."),
                                     dm("Wähle hier die Ordner aus und bestätige die Pfade im Löschdialog.")],
                               consequences: dm("Bei der nächsten Installation lädt der Paketmanager die Pakete neu. Das dauert länger und braucht eine Internetverbindung."),
                               members: members)
            measures.append(item)
        }

        // Worktrees: never deleted here, removed through Git.
        var checkedRoots = Set<String>()
        var blocks = [String: String]()
        for output in GodotOutput.allCases {
            let kind = "godot-" + output.rawValue
            var members = [Member]()
            for entry in of(kind) {
                guard let root = GodotOutput.locate(entry.path)?.root else { continue }
                if checkedRoots.insert(root).inserted {
                    blocks[root] = godotBlock(root, activity: activity)
                }
                let folder = root as NSString
                let name = root.contains("/.codex/worktrees/") ? (folder.deletingLastPathComponent as NSString).lastPathComponent : folder.lastPathComponent
                var member = Member(path: entry.path, bytes: entry.bytes, verdict: "geschützt", reasons: [], label: name + " · " + output.title)
                if output == .review {
                    member.reasons = [dm("Abnahmebelege einzeln prüfen.")] + GodotOutput.reviewDetails(entry.path)
                    if let block = blocks[root] { member.reasons.insert(block, at: 0) }
                } else if let block = blocks[root] {
                    member.reasons = [block]
                } else if scan.denied.contains(where: { isUnder($0.path, entry.path) || isUnder(entry.path, $0.path) }) {
                    member.reasons = [dm("Der Scan konnte diesen Ordner nicht vollständig lesen.")]
                } else if output != .builds, let reason = judge(entry.path, activity, now: now).1.first {
                    member.reasons = [reason]
                } else if !ignoredByGit(entry.path) {
                    member.reasons = [dm("Git ignoriert diesen Ordner nicht.")]
                } else if let tracked = git(root, ["ls-files", "--", output.rawValue]), tracked.status == 0, tracked.text.isEmpty {
                    let problem = output.inspect(entry.path, cutoff: now - quietPeriod)
                    let split = output == .builds && (problem != nil || contexts.contains(entry.path) ||
                        policy.decision(entry.path,kind:kind,eligible:true).reasonCodes.contains(where:{ ["keep","pending_review","retained","deferred"].contains($0) }))
                    if split {
                        member.reasons = [problem ?? dm("Nur einzeln geprüfte Exporte kommen infrage.")]
                        if DirectoryStamp.read(entry.path) != nil,
                           let names = try? files.contentsOfDirectory(atPath:entry.path), Set(names).count == names.count {
                            for child in names.sorted() where child.hasSuffix(".app") {
                                let path = entry.path + "/" + child
                                guard only?.contains(path) ?? true, Date() < deadline,
                                      judge(path,activity,now:now).0 == "neu erzeugbar",
                                      GodotOutput.inspectExport(path,cutoff:now-quietPeriod) == nil,
                                      let package = ArtifactInspector.member(path,kind:kind,label:name,
                                        reason:dm("DiskMoth hat den Godot-Export einzeln geprüft. Der Worktree hat keine lokalen Änderungen. Der Stand ist in origin/main enthalten."),
                                        cutoff:now-quietPeriod,deadline:deadline) else { continue }
                                members.append(package)
                            }
                        }
                    } else if let problem {
                        member.reasons = [problem]
                    } else if let reason = judge(entry.path,activity,now:now).1.first {
                        member.reasons = [reason]
                    } else {
                        member.verdict = "neu erzeugbar"
                        member.reasons = [dm("Der Worktree hat keine lokalen Änderungen. Der Stand ist in origin/main enthalten. ") +
                            (output == .imports ? dm("Godot importiert die Projektdateien erneut.") : dm("Hier liegen nur Godot-Exporte. Prüfe vorher, ob du sie für die Abnahme brauchst."))]
                    }
                } else {
                    member.reasons = [dm("Versionierte Dateien oder unvollständige Git-Prüfung.")]
                }
                members.append(member)
            }
            guard !members.isEmpty else { continue }
            let review = output == .review
            let item = measure(kind, kind, output.title, verdict: review ? "geschützt" : "neu erzeugbar",
                               action: review ? "none" : "delete",
                               reason: review ? dm("Prüfläufe können einmalige Bilder, Videos und Protokolle enthalten.") : dm("Godot erzeugt diese Dateien aus dem Projekt."),
                               step: review ? dm("Belege im Finder einzeln ansehen.") : dm("Sieh dir die Belege einzeln im Finder an. Wähle nur Ordner aus, die du nicht mehr brauchst, und bestätige die Pfade."),
                               how: [], consequences: review ? dm("Die Belege bleiben im Projekt.") : (output == .imports ? dm("Der nächste Import dauert länger.") : dm("Für einen erneuten Test musst du die App neu exportieren.")),
                               members: members)
            measures.append(item)
        }

        let legacy = (try? AgentStore(Archive.location())).flatMap { try? ReviewQueue.released($0,only:only,deadline:deadline) } ?? [:]
        var accepted = [Member]()
        for (path,manifest) in legacy.sorted(by:{ $0.key < $1.key }) {
            guard let project = ProjectRoot(path), activity.processListRead, activity.openFilesRead,
                  activity.users(of:project.path).isEmpty,
                  !(scan.referencedPaths ?? []).contains(where:{ overlaps(path,$0) }),
                  judge(path,activity,now:now).0 == "neu erzeugbar",
                  let item = ArtifactInspector.member(path,kind:"legacy-test",label:project.name,
                      reason:dm("Testprotokoll, Quelle, Git-Stand und lokale Abnahme stimmen überein."),
                      cutoff:now-quietPeriod,deadline:deadline,matching:manifest) else { continue }
            accepted.append(item)
        }
        if !accepted.isEmpty {
            measures.append(measure("legacy-test","legacy-test",dm("Frühere Testläufe"),verdict:"neu erzeugbar",action:"delete",
                reason:dm("Die Dateien dieses einzelnen Testlaufs sind unverändert."),step:dm("Prüfe deine Auswahl und die Pfade."),how:[],
                consequences:dm("Für neue Testbelege musst du den Test erneut ausführen."),members:accepted))
        }

        var verified = [Member]()
        for (path,manifest) in reviewRuns.sorted(by:{ $0.key < $1.key }) {
            guard Date() < deadline, let project = ProjectRoot(path),
                  godotBlock(project.path,activity:activity,godot:false) == nil,
                  judge(path,activity,now:now).0 == "neu erzeugbar", ignoredByGit(path),
                  Workspace.git(project.path,["ls-files","--",path]) == "",
                  (try? ArtifactInspector.manifest(path,deadline:deadline)) == manifest,
                  let item = ArtifactInspector.member(path,kind:"review-run",label:project.name,
                      reason:dm("Abgeschlossener Testlauf mit geprüftem Inhalt und gesichertem Git-Stand."),
                      cutoff:now-quietPeriod,deadline:deadline,matching:manifest) else { continue }
            verified.append(item)
        }
        if !verified.isEmpty {
            measures.append(measure("review-run","review-run",dm("Prüfläufe"),verdict:"neu erzeugbar",action:"delete",
                reason:dm("Die erfasste Ausgabe ist unverändert. Die Aufbewahrungsfrist ist abgelaufen."),
                step:dm("Wähle nur Prüfläufe aus, die du nicht mehr brauchst."),how:[],
                consequences:dm("Für einen neuen Beleg musst du den Test erneut ausführen."),members:verified))
        }

        for (kind,title,reason,step) in [
            ("git-copy",dm("Git-Arbeitskopien prüfen"),dm("Arbeitsdateien können lokale und ignorierte Inhalte enthalten."),dm("Merge, Änderungen und ignorierte Dateien prüfen. Nur gesicherte Dateien mit Git Sparse-Checkout ausblenden.")),
            ("browser-version",dm("Playwright-Versionen prüfen"),dm("Browser für automatisierte Tests. Ein anderes Projekt kann dieselbe Version benötigen."),dm("Installation und Nutzung mit Playwright prüfen. Keine pauschale Deinstallation.")),
            ("test-output",dm("Testexporte prüfen"),dm("App in einem Ausgabeordner. Die Freigabe zur Abnahme ist offen."),dm("Export und Abschluss des Prüflaufs bestätigen. Andere Belege behalten.")),
            ("export-file",dm("Exportdateien prüfen"),dm("Eine ZIP- oder PCK-Datei kann das einzige Ergebnis enthalten."),dm("Inhalt und Sicherung prüfen. Kein automatisches Löschen von Einzeldateien."))
        ] {
            let members = of(kind).map { e -> Member in
                let path = e.path
                var (verdict,reasons) = judge(path,activity,now:now,base:"sichten")
                if let lock = policy.reason(for:path) { verdict = "geschützt"; reasons.append(lock) }
                else if policy.decision(path,kind:kind,eligible:true).verdict == "protected" {
                    verdict = "geschützt"; reasons.append(dm("Durch eine Schutzregel gesperrt."))
                }
                if !activity.openFilesRead || !activity.processListRead || scan.denied.contains(where:{overlaps(path,$0.path)}) {
                    verdict = "geschützt"; reasons.append(dm("Prüfung unvollständig."))
                }
                if let root = ProjectRoot(path), !activity.users(of:root.path).isEmpty {
                    verdict = "geschützt"; reasons.append(dm("Projekt in Benutzung."))
                }
                if kind == "git-copy", let root = ProjectRoot(path) {
                    if checkedRoots.insert(root.path).inserted {
                        blocks[root.path] = godotBlock(root.path,activity:activity,godot:false)
                    }
                    if let block = blocks[root.path] { verdict = "geschützt"; reasons.append(block) }
                    if let result = git(root.path,["ls-files","--", (path as NSString).lastPathComponent]),
                       result.status == 0, !result.text.isEmpty {
                        reasons.append(dm("Git verwaltet hier Dateien. Die Größe umfasst auch lokale Daten. Mit git sparse-checkout disable kannst du nur Kopien wiederherstellen, die Git verwaltet."))
                    } else { verdict = "geschützt"; reasons.append(dm("Es ist unklar, ob Git hier Dateien verwaltet.")) }
                }
                if kind == "browser-version", !GodotOutput.regular(path + "/INSTALLATION_COMPLETE") {
                    verdict = "geschützt"; reasons.append(dm("Installationsbeleg fehlt."))
                }
                if kind == "test-output", let problem = GodotOutput.inspectExport(path,cutoff:now-quietPeriod) {
                    verdict = "geschützt"; reasons.append(problem)
                }
                return Member(path:path,bytes:e.bytes,verdict:verdict,reasons:reasons + [reason])
            }
            if !members.isEmpty {
                measures.append(measure(kind,kind,title,verdict:"sichten",action:"none",reason:reason,step:step,
                    how:[],consequences:dm("Belegte Blöcke zählen nicht zum Löschziel."),members:members))
            }
        }
        for e in of("jest-cache") {
            var (verdict,reasons) = judge(e.path,activity,now:now)
            if activity.isRunning(["jest","jest-worker"]) { verdict = "geschützt"; reasons.append(dm("Jest läuft.")) }
            let reason = dm("Jest erzeugt den Testcache beim nächsten Lauf neu.")
            measures.append(measure("jest-cache","jest-cache",dm("Jest-Testcache"),verdict:verdict,action:"delete",
                reason:reason,step:dm("Tests beenden und Inhalt prüfen."),how:[],consequences:dm("Der nächste Testlauf dauert länger."),
                members:[Member(path:e.path,bytes:e.bytes,verdict:verdict,reasons:reasons + [reason])]))
        }

        let trees = of("worktree")
        if !trees.isEmpty {
            let members = trees.map { entry -> Member in
                var (verdict, reasons) = judge(entry.path, activity, now: now, base: "sichten")
                var command: String?
                if let state = gitState(entry.path) {
                    let ignored = git(entry.path, ["ls-files","--others","--ignored","--exclude-standard","--directory"])
                    if ignored?.status != 0 || ignored?.text != "" || !activity.processListRead || !activity.openFilesRead ||
                       policy.decision(entry.path,kind:"worktree",eligible:true).verdict == "protected" || state.top != entry.path || state.branch == "HEAD" {
                        verdict = "geschützt"
                        reasons.append(dm("Lokale oder ignorierte Inhalte, Schutzregel oder unvollständige Prüfung. Arbeitskopie behalten."))
                    }
                    if state.dirty > 0 {
                        verdict = "geschützt"
                        reasons.append(dm("Lokal geänderte oder neue Dateien · \(state.dirty) auf „\(state.branch)“."))
                    } else if !state.pushed {
                        verdict = "geschützt"
                        reasons.append(dm("Commits auf „\(state.branch)“ liegen auf keinem Remote-Branch."))
                    } else if verdict != "geschützt" && state.merged {
                        verdict = "neu erzeugbar"
                        let quoted = entry.path.replacingOccurrences(of:"'",with:"'\\''")
                        if !state.common.isEmpty && state.common != entry.path && validAgentPath(state.common) && validAgentPath(entry.path) {
                            command = "git -C '" + state.common.replacingOccurrences(of:"'",with:"'\\''") + "' worktree remove '" + quoted + "'"
                        }
                        reasons.append(dm("Keine lokalen Änderungen. Der Stand liegt im Remote-Repository und ist bereits im Hauptbranch enthalten."))
                    } else if verdict != "geschützt" {
                        reasons.append(dm("Keine lokalen Änderungen. Der Stand liegt im Remote-Repository. „\(state.branch)“ ist noch nicht im Hauptbranch enthalten."))
                    }
                } else if verdict != "geschützt" {
                    reasons.append(dm("Der Git-Stand ließ sich nicht lesen."))
                }
                return Member(path: entry.path, bytes: entry.bytes, verdict: verdict, reasons: reasons, command: command)
            }
            var item = measure("worktree", "worktree", dm("Fertige Git-Worktrees entfernen"), verdict: "sichten", action: "command",
                               reason: dm("Jeder Arbeitsordner gehört zu einem Branch und enthält auch installierte Pakete. Nach dem Merge können dort noch lokale Belege liegen."),
                               step: dm("Entferne Worktrees nach dem Merge mit git worktree remove. Aktive und ungesicherte Worktrees bleiben geschützt."),
                               how: [dm("Warte die Abnahme ab. Entferne den Worktree nur mit Git und nur, wenn er keine lokalen oder ignorierten Dateien enthält.")],
                               consequences: dm("Du entfernst den Arbeitsordner samt node_modules. Branch und Commits bleiben im Repository."),
                               members: members)
            let safe = members.filter { $0.verdict == "geschützt" }.count
            item.evidence.append(dm("Worktrees insgesamt · \(members.count). Davon geschützt · \(safe) (laufender Prozess, lokale Änderungen oder ungepushte Commits)."))
            measures.append(item)
        }

        // Build output and dependencies inside projects.
        let builds = of("build")
        if !builds.isEmpty {
            let runners = ["node", "next-server", "bun", "deno", "vite", "python", "Python", "xcodebuild", "swift-build", "java", "gradle"]
            let members = builds.map { entry -> Member in
                let name = (entry.path as NSString).lastPathComponent
                let project = (entry.path as NSString).deletingLastPathComponent
                var (verdict, reasons) = judge(entry.path, activity, now: now)
                let serving = activity.processes.filter { process in
                    runners.contains(process.name) && process.cwd.map { isUnder($0, project) } == true
                }
                if verdict != "geschützt", let first = serving.first {
                    verdict = "geschützt"
                    reasons = [dm("\(first.name) (PID \(first.pid)) läuft im Projekt \((project as NSString).lastPathComponent).")]
                }
                let root = ProjectRoot(entry.path)
                if let root, !activity.users(of:root.path).isEmpty || (age(root.path,now:now) ?? 0) < quietPeriod {
                    verdict = "geschützt"; reasons.append(dm("Projekt aktiv oder kürzlich geändert."))
                }
                let locks = name == ".venv" ? ["poetry.lock","uv.lock","Pipfile.lock"] :
                    ["package-lock.json","pnpm-lock.yaml","yarn.lock","bun.lock","bun.lockb"]
                let pinned = locks.contains { GodotOutput.regular(project + "/" + $0) }
                let marker: Bool
                switch name {
                case "module-cache":
                    marker = root.map { GodotOutput.regular($0.path + "/Package.swift") || GodotOutput.regular($0.path + "/build.sh") } ?? false
                case "node_modules": marker = files.fileExists(atPath: project + "/package.json")
                case ".venv": marker = files.fileExists(atPath: entry.path + "/pyvenv.cfg")
                case ".build": marker = files.fileExists(atPath: project + "/Package.swift") || files.fileExists(atPath: project + "/build.sh")
                case ".next": marker = files.fileExists(atPath: project + "/package.json")
                case "playwright-report": marker = files.fileExists(atPath: entry.path + "/index.html")
                default: marker = false
                }
                let ignored = ignoredByGit(entry.path)
                if verdict == "neu erzeugbar" {
                    if ["artifacts", ".artifacts", "builds"].contains(name) {
                        verdict = "sichten"
                        reasons.append(ignored ? dm("Von Git ignoriert, enthält aber Reports und Testbuilds, die du vielleicht noch brauchst.")
                                               : dm("Nicht von Git ignoriert. Der Ordner kann versionierte Dateien enthalten."))
                    } else if (name == "module-cache" || (["node_modules", ".venv", ".next"].contains(name) && pinned)) && marker && ignored,
                              let tracked = git(project, ["ls-files", "--", name]), tracked.status == 0, tracked.text.isEmpty {
                        reasons.append(dm("Von Git ignoriert und vom Projekt neu erzeugbar."))
                    } else if marker && ["node_modules",".venv",".next"].contains(name) && !pinned {
                        verdict = "sichten"
                        reasons.append(dm("Die Lockdatei fehlt. Es ist unklar, welche Versionen installiert sind."))
                    } else {
                        verdict = "sichten"
                        reasons.append(dm("Für diesen Ordner fehlen eindeutige Belege oder er kann eigene Dateien enthalten."))
                    }
                }
                return Member(path: entry.path, bytes: entry.bytes, verdict: verdict, reasons: reasons,
                              label: (project as NSString).lastPathComponent + " · " + name)
            }
            let item = measure("build", "build", dm("Build-Ausgaben und Pakete in Projekten"), verdict: "neu erzeugbar", action: "delete",
                               reason: dm("Installierte Abhängigkeiten, Build-Caches und Testausgaben in deinen Projekten."),
                               step: dm("Lösche nur Ordner aus Projekten, die gerade ruhen. Projekte mit laufendem Entwicklungsserver oder Build bleiben geschützt."),
                               how: [dm("Wähle die Ordner aus und bestätige die Pfade im Löschdialog."),
                                     dm("Installiere die Pakete danach im Projekt neu, etwa mit pnpm install oder npm ci.")],
                               consequences: dm("Bevor du am Projekt weiterarbeitest, musst du die Pakete neu installieren oder das Projekt neu bauen."),
                               members: members)
            measures.append(item)
        }

        if let trash = of("trash").first, trash.bytes >= 200 * mib {
            let members = [Member(path: trash.path, bytes: trash.bytes, verdict: "sichten", reasons: [])]
            let item = measure("trash", "trash", dm("Papierkorb entleeren"), verdict: "sichten", action: "app",
                               reason: dm("Gelöschte Dateien belegen Platz, bis der Papierkorb entleert ist."),
                               step: dm("Prüfe den Inhalt im Finder und leere den Papierkorb."),
                               how: [dm("Papierkorb im Dock öffnen und den Inhalt durchsehen"), dm("Finder → Papierkorb entleeren …")],
                               consequences: dm("Die Dateien sind danach endgültig gelöscht."), members: members)
            measures.append(item)
        }

        for entry in of("models") {
            if entry.path.hasSuffix("/.cache/huggingface") {
                let hub = entry.path + "/hub"
                let models = HuggingFaceModel.listed(in: hub)
                let rows = (models ?? []).compactMap { model -> (HuggingFaceModel, Entry)? in
                    guard let directory = dirByPath[hub + "/" + model.folder] else { return nil }
                    return (model, directory)
                }
                let basis = dm("Mehrere Modellversionen können dieselben Blöcke nutzen. Wie viel Platz auf dem Volume frei wird, zeigt erst die Nachmessung.")
                if !rows.isEmpty, rows.count == models?.count {
                    for (model, directory) in rows {
                        let users = activity.users(of: directory.path)
                        let verdict = users.isEmpty ? "sichten" : "geschützt"
                        let member = Member(path: directory.path, bytes: directory.bytes, verdict: verdict,
                                            reasons: users, label: model.name, command: model.preview(in: hub))
                        var item = measure("hf-model", "hf:" + directory.path, dm("Modell prüfen · ") + model.name,
                                           verdict: verdict, action: "command",
                                           reason: dm("Hugging Face führt dieses Modell im lokalen Cache."),
                                           step: dm("Prüfe die Vorschau für dieses Modell im Terminal."),
                                           how: [dm("Führe den angezeigten Befehl mit --dry-run aus."),
                                                 dm("Wenn du das Modell entbehren kannst, prüfe die Auswahl in der Cacheverwaltung.")],
                                           consequences: dm("Für einen späteren Einsatz muss das Modell wieder verfügbar sein. Fertige Audiodateien im Projekt liegen außerhalb des Modellcaches."),
                                           members: [member])
                        item.evidence = [dm("hf cache ls meldet ") + model.size + dm(" für ") + model.name + "."]
                        item.estimate = Estimate(low: nil, high: nil, open: true, basis: basis)
                        measures.append(item)
                    }
                } else {
                    let list = "hf cache ls --cache-dir " + HuggingFaceModel.quotedCache(hub)
                    let member = Member(path: entry.path, bytes: entry.bytes, verdict: "sichten",
                                        reasons: [dm("Der Scan misst hier den gesamten Cache.")], command: list)
                    var item = measure("hf-cache", "models:" + entry.path, dm("Hugging-Face-Cache prüfen"),
                                       verdict: "sichten", action: "command", reason: dm("Der Cache kann mehrere Modelle und weitere Downloads enthalten."),
                                       step: dm("Prüfe das Modell einzeln in der Cacheverwaltung."),
                                       how: [dm("Liste die Einträge mit dem angezeigten Befehl auf."),
                                             dm("Prüfe vor dem Entfernen die Vorschau für das gewünschte Modell.")],
                                       consequences: dm("Für die nächste Nutzung brauchst du das Modell erneut."), members: [member])
                    item.evidence = models?.map { $0.name + " · " + $0.size + dm(" laut hf. Vorschau mit ") + $0.preview(in: hub) } ?? []
                    if item.evidence.isEmpty {
                        let prefix = hub + "/models--"
                        let folders = dirByPath.keys.filter {
                            $0.hasPrefix(prefix) && !$0.dropFirst(prefix.count).contains("/")
                        }.sorted()
                        item.evidence = [dm("Für einzelne Modelle liegt kein verwertbarer Bericht von hf vor.")]
                        for folder in folders.prefix(12) {
                            let name = String(folder.dropFirst(prefix.count)).replacingOccurrences(of: "--", with: "/")
                            item.evidence.append(dm("Modellordner im Scan: ") + name + dm(". Die einzeln freigebbare Größe ist offen."))
                        }
                    }
                    item.estimate = Estimate(low: nil, high: nil, open: true, basis: basis)
                    measures.append(item)
                }
                continue
            }
            let android = entry.path.contains("/.android/") || entry.path.contains("/Android/")
            let members = [Member(path: entry.path, bytes: entry.bytes, verdict: "sichten", reasons: [])]
            let item = measure("models", "models:" + entry.path,
                               android ? dm("Android-Emulatoren und Systemabbilder prüfen")
                                       : dm("Lokale KI-Modelle prüfen (\(entry.path.replacingOccurrences(of: home, with: "~")))"),
                               verdict: "sichten", action: "app",
                               reason: android ? dm("Virtuelle Geräte und Systemabbilder des Android-Emulators.")
                                               : dm("Hier liegen die heruntergeladenen Modelldaten. Du kannst sie erneut laden. Das dauert allerdings lange."),
                               step: android ? dm("Entferne in Android Studio nur Geräte und Abbilder, die du nicht mehr brauchst.")
                                             : dm("Modelle entfernen, die du nicht mehr nutzt."),
                               how: android ? [dm("Android Studio → Device Manager: virtuelles Gerät → Delete"),
                                               dm("Android Studio → Settings → SDK Manager → SDK Platforms: Abbilder abwählen")]
                                            : [dm("Im jeweiligen Werkzeug löschen, damit dessen Index stimmt"),
                                               dm("Oder den Ordner des einzelnen Modells im Finder entfernen")],
                               consequences: android ? dm("Du verlierst die Daten des Emulators und musst die Abbilder neu laden.")
                                                     : dm("Das Modell muss vor der nächsten Nutzung neu geladen werden."),
                               members: members)
            measures.append(item)
        }

        if let clone = of("chrome").first {
            let members = [Member(path: clone.path, bytes: clone.bytes, verdict: "sichten",
                                  reasons: activity.isRunning(["Google Chrome"]) ? [dm("Chrome läuft und nutzt eine dieser Kopien.")] : [])]
            let item = measure("chrome", "chrome", dm("Chrome-Kopien im temporären Bereich"), verdict: "sichten", action: "none",
                               reason: dm("Chrome legt beim Start eine Kopie seiner App als APFS-Klon an. Der Ordner sieht groß aus, teilt seine Blöcke aber mit der App."),
                               step: dm("Nichts tun. Nach dem Beenden von Chrome und einem Neustart verschwinden alte Kopien."),
                               how: [dm("Chrome beenden"), dm("Mac neu starten, falls alte Kopien liegen bleiben")],
                               consequences: dm("Keine."), members: members)
            measures.append(item)
        }

        if let vm = of("vm").first {
            let running = activity.isRunning(["Claude.app", "Claude"])
            let members = [Member(path: vm.path, bytes: vm.bytes, verdict: running ? "geschützt" : "sichten",
                                  reasons: running ? [dm("Claude läuft und nutzt das VM-Image.")] : [dm("Claude lädt das Image bei Bedarf neu.")])]
            var item = measure("vm", "vm", dm("VM-Image von Claude"), verdict: running ? "geschützt" : "sichten", action: "none",
                               reason: dm("Systemabbild der lokalen Arbeitsumgebung von Claude."),
                               step: dm("Behalte das Systemabbild, solange du die Umgebung nutzt."),
                               how: [dm("Claude verwaltet das Image selbst und lädt es bei Bedarf neu")],
                               consequences: dm("Nach dem Löschen lädt Claude rund 1 GB neu und entpackt das Image wieder."), members: members)
            item.estimate = Estimate(low: nil, high: vm.bytes, open: true, basis: dm("Wie viel Platz du sparst, ist offen. Claude legt das Systemabbild bei Bedarf neu an."))
            measures.append(item)
        }

        // Swap lives on its own APFS volume and shares the container's free space.
        var notes: [String] = []
        if scan.exportsLimited == true { notes.append(dm("Mehr als 4.096 große Exportdateien. Die Liste unter „Pfade einzeln prüfen“ kann unvollständig sein.")) }
        if let swap = scan.system?.volumes?.first(where: { $0.role == "VM" }), swap.bytes >= 4 * gb {
            var item = measure("swap", "swap", dm("Swap durch Neustart freigeben"), verdict: "neu erzeugbar", action: "restart",
                               reason: dm("macOS lagert Teile des Arbeitsspeichers auf das VM-Volume aus. Dieses teilt sich den freien Platz mit dem Datenvolume."),
                               step: dm("Beende Apps, die viel Arbeitsspeicher brauchen, und starte den Mac neu."),
                               how: [dm("Aktivitätsanzeige → Speicher: größte Verbraucher beenden"), dm("Apple-Menü → Neustart")],
                               consequences: dm("Offene Apps und Sitzungen starten neu. Unter Last wächst der Swap wieder."), members: [])
            item.bytes = swap.bytes
            item.estimate = Estimate(low: nil, high: max(0, swap.bytes - gb), open: true,
                                     basis: dm("Wie viel Platz du sparst, ist offen. Nach dem Neustart legt macOS wieder Swap an, meist etwa 1 GB."))
            item.evidence.append(dm("VM-Volume \(swap.id) belegt \(format(swap.bytes))."))
            measures.append(item)
        }
        let snapshots = scan.system?.snapshots ?? []
        if !snapshots.isEmpty {
            let fixed = snapshots.filter { $0.purgeable == false || $0.name.hasPrefix("com.apple.os.update") }.count
            notes.append(dm("Lokale Snapshots mit älteren Datenblöcken · \(snapshots.count)") + (fixed > 0 ? dm(". Davon für macOS-Updates reserviert und nicht von Hand löschbar · \(fixed)") : "") + dm(". Solange ein Snapshot Daten einer gelöschten Datei enthält, bleibt ihr Platz belegt."))
        }
        if let deleted = scan.system?.deleted, deleted.reduce(0, { $0 + $1.bytes }) >= gb {
            notes.append(dm("Gelöschte, noch geöffnete Dateien belegen \(format(deleted.reduce(0) { $0 + $1.bytes })). Der Platz wird frei, wenn die Prozesse enden."))
        }

        let manifestEnd = Date().addingTimeInterval(max(30,budget))
        for index in measures.indices where measures[index].action == "delete" {
            for row in measures[index].members.indices where measures[index].members[row].verdict == "neu erzeugbar" {
                let path = measures[index].members[row].path
                let kind = measures[index].kind
                var recent = false
                let hash = try? TreeManifest.read(path,kind:kind,deadline:manifestEnd,remember:{ record in
                    if (kind == "build" || kind == "jest-cache") && record.info.st_mtimespec.tv_sec > now - self.quietPeriod { recent = true }
                })
                guard scan.deniedCount == scan.denied.count, !scan.denied.contains(where: { overlaps(path, $0.path) }),
                      let hash, !recent,
                      measures[index].members[row].manifest.map({ $0 == hash }) ?? true else {
                    measures[index].members[row].verdict = "geschützt"
                    measures[index].members[row].reasons = [recent ? dm("Die Datei wurde kürzlich geändert. DiskMoth bietet vorerst keinen Löschdialog an. Du kannst die Änderung jetzt im Projekt prüfen.") : Date() >= manifestEnd ? dm("Zeitlimit erreicht. Diesen Pfad einzeln prüfen und erneut messen.") : dm("Zusätzliche Dateien, Verknüpfungen oder eine Lücke in der Prüfung. Ordner behalten.")]
                    continue
                }
                measures[index].members[row].manifest = hash
                measures[index].members[row].stamp = DirectoryStamp.read(path)
            }
        }
        if let only {
            for index in measures.indices { measures[index].members.removeAll { !only.contains($0.path) } }
            measures.removeAll { $0.members.isEmpty }
        }
        // The same scan carries these exclusions into preparation and both
        // dialog checks, even when the optional detail index is unavailable.
        if let references = scan.referencedPaths, !references.isEmpty {
            let exclusions = PathExclusions(references)
            for i in measures.indices where measures[i].action == "delete" {
                for j in measures[i].members.indices {
                    let path = measures[i].members[j].path
                    guard exclusions.matches(path) else { continue }
                    measures[i].members[j].verdict = "geschützt"
                    measures[i].members[j].reasons = [dm("Verknüpfung, versionierte Inhalte oder offene Git-Prüfung. Vor dem Aufräumen den Projektbestand prüfen.")]
                    measures[i].members[j].privateBytes = nil
                    measures[i].members[j].command = nil
                }
            }
        }
        estimateSizes(&measures, budget: budget)
        var result = ranked(measures, now: now, scanAt: scan.at, target: target, free: free, notes: notes)
        result.policyRevision = policy.policyRevision
        if only == nil, activity.openFilesRead, activity.processListRead, eventsAvailable?() != false, let index = scan.residue {
            result.residueID = index.id
            result.busyRoots = roots.filter { root in
                if !activity.users(of:root).isEmpty { return true }
                // Watcher.quiet returns nil if there was no event under this root.
                return quiet(root).map { $0 < quietPeriod } ?? false
            }.sorted()
        }
        return result
    }

    /// Keep the recorded evidence immutable. Apply current preferences and identity checks
    /// on every read so a replacement at a familiar path cannot inherit the old proposal.
    func applying(_ protection: Protection, to raw: Advice, target: Int64? = nil, free: Int64? = nil) -> Advice {
        guard raw.rulesVersion == Advice.version else { return raw }
        var groups = raw.measures + raw.protected
        for index in groups.indices where groups[index].action == "delete" {
            var group = groups[index]
            for row in group.members.indices {
                let item = group.members[row]
                var decision = protection.decision(item.path, kind: group.kind, eligible: item.verdict == "neu erzeugbar")
                var reason = protection.reason(for: item.path)
                if reason == nil && decision.verdict == "protected" && item.verdict == "neu erzeugbar" {
                    reason = decision.retryAfter.map { dm("Später prüfen, ab ") + clock($0, day: true) } ?? dm("Durch eine Schutzregel gesperrt.")
                }
                if (raw.policyRevision ?? 0) != protection.policyRevision {
                    reason = dm("Schutz geändert. Belege neu prüfen.")
                }
                if reason == nil && item.verdict == "neu erzeugbar",
                   item.stamp == nil || DirectoryStamp.read(item.path) != item.stamp {
                    reason = dm("Ordner fehlt oder hat sich seit der Prüfung geändert. Erneut messen.")
                }
                if let reason {
                    if decision.verdict != "protected" { decision = PolicyDecision(verdict: "protected", reasonCodes: ["stale"]) }
                    group.members[row].verdict = "geschützt"
                    group.members[row].reasons = [reason]
                    group.members[row].command = nil
                    group.members[row].privateBytes = nil
                }
                group.members[row].policy = decision
            }
            group.estimate = estimate(group.members)
            groups[index] = group
        }
        var applied = ranked(groups, now: raw.at, scanAt: raw.scanAt, target: target ?? raw.target ?? 0,
                             free: free ?? raw.free, notes: raw.notes)
        applied.policyRevision = raw.policyRevision
        applied.residueID = raw.residueID
        applied.busyRoots = raw.busyRoots
        return applied
    }

    private func ranked(_ input: [Measure], now: Int, scanAt: Int, target: Int64, free: Int64, notes: [String]) -> Advice {
        var measures = input
        for index in measures.indices {
            measures[index].excludedFromGoal = measures[index].outsideGoal
            finish(&measures[index])
        }
        let live = measures.filter { $0.verdict != "geschützt" && (Discovery.reviewKinds.contains($0.kind) || $0.action == "delete" || $0.kind.hasPrefix("godot-") || $0.bytes >= 200 * mib || $0.kind == "swap" || $0.kind == "hf-model" || $0.kind == "hf-cache" || ($0.kind == "fcp" && $0.bytes >= 16 * mib)) }
            .sorted { $0.expected > $1.expected }
        let guarded = measures.filter { $0.verdict == "geschützt" }.sorted { $0.protectedBytes > $1.protectedBytes }
        let missing = max(0, target - free)
        var plan: [String] = []
        var low: Int64 = 0
        var high: Int64 = 0
        for item in live where missing > 0 && !item.outsideGoal && item.action != "none" && item.estimate.high != nil {
            if plan.count >= 3 && (low >= missing || plan.count >= 5) { break }
            plan.append(item.id)
            low += item.estimate.low ?? 0
            high += item.estimate.high ?? 0
        }
        return Advice(at: now, scanAt: scanAt, target: target > 0 ? target : nil, free: free,
                      missing: target > 0 ? missing : nil, measures: live,
                      protected: guarded, plan: plan, planLow: low, planHigh: high, notes: notes, rulesVersion: Advice.version)
    }
}

struct DirectoryStamp: Codable, Equatable {
    let device: dev_t
    let inode: ino_t
    let modified: Int
    let nanoseconds: Int

    static func read(_ path: String) -> DirectoryStamp? {
        guard path.hasPrefix("/"), path.split(separator: "/").count >= 3,
              let resolved = realpath(path, nil) else { return nil }
        defer { Darwin.free(resolved) }
        guard readablePath(String(cString: resolved)) == path else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return DirectoryStamp(device: info.st_dev, inode: info.st_ino,
                              modified: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }
}

struct CleanupCheck: Codable {
    let path: String
    let checkedAt: Int
    let scanAt: Int
    let bytes: Int64?
    var eligibleForDialog: Bool
    var reasons: [String]
    var kind: String?
    var manifest: String?
    var policy: PolicyDecision?
    // A description of the dialog, never authorization for a different action.
    var dialogStatus: String?
    var dialogHint: String?
    var projectReview: ProjectReview?
    var ownerReview: String?
    var ownerScope: String?
    var dialogOnlyReasons: [String]?
}

extension Adviser {
    /// Fresh evidence for exact paths. Only actions the app can perform qualify here.
    func checkCleanup(_ paths: [String], scan: Scan, free: Int64) -> [CleanupCheck] {
        let initial = paths.reduce(into: [String: DirectoryStamp]()) { stamps, path in
            stamps[path] = DirectoryStamp.read(path)
        }
        let wanted = Set(paths)
        let advice = advise(scan: scan, target: 0, free: free, budget: 0, only: wanted)
        let scanned = Set(scan.entries.lazy.map(\.path).filter(wanted.contains))
        let indexed = Dictionary((advice.measures + advice.protected).flatMap { measure in
            measure.members.map { ($0.path, (action: measure.action, member: $0, kind: measure.kind)) }
        }, uniquingKeysWith: { first, _ in first })
        return paths.map { path in
            let item = indexed[path]
            let changed = initial[path] == nil || DirectoryStamp.read(path) != initial[path]
            let canDelete = !changed && item?.action == "delete" && item?.member.verdict == "neu erzeugbar"
            let reasons: [String]
            if let item, Discovery.reviewKinds.contains(item.kind) {
                reasons = item.member.reasons
            } else if changed {
                reasons = [dm("Kein unveränderter, direkter Ordnerpfad. Prüfe den Pfad im Finder.")]
            } else if let item, item.action == "delete" {
                reasons = item.member.reasons.isEmpty
                    ? [canDelete ? dm("Für den Löschdialog geeignet. DiskMoth prüft den Pfad vor dem Löschen erneut.")
                                 : dm("Für diesen Ordner fehlen belastbare Belege.")]
                    : item.member.reasons
            } else if let item {
                reasons = item.member.reasons + [dm("Verwalte den Ordner im zuständigen Werkzeug.")]
            } else {
                if privateAgentPath(path) { reasons = [dm("Persönlicher oder verwalteter Bereich. Behalten.")] }
                else if scanned.contains(path) { reasons = [dm("Im Scan erfasst. Für diesen Pfad fehlt eine sichere Löschregel.")] }
                else { reasons = [dm("Kein Einzeleintrag im Scan. Erneut messen oder die Größe des Pfads prüfen.")] }
            }
            let status: String
            if canDelete { status = "dialog" }
            else if let item, Discovery.reviewKinds.contains(item.kind) { status = "manual_review" }
            else if changed {
                var st = stat()
                let file = initial[path] == nil && lstat(path,&st) == 0 && st.st_mode & S_IFMT == S_IFREG
                    && DirectoryStamp.read((path as NSString).deletingLastPathComponent) != nil
                status = file ? "file_only":"path_unverified"
            } else if item == nil { status = scanned.contains(path) ? "no_rule":"not_indexed" }
            else { status = "insufficient_evidence" }
            return CleanupCheck(path: path, checkedAt: epoch(), scanAt: scan.at, bytes: item?.member.bytes,
                                eligibleForDialog: canDelete, reasons: reasons, kind: item?.kind,
                                manifest: item?.member.manifest, policy: item?.member.policy, dialogStatus:status)
        }
    }
}

/// A confirmation covers the exact directory shown in the dialog.
func removeConfirmed(_ paths: [String], checks: [CleanupCheck],
                     stamps: [String: DirectoryStamp], now: () -> Int = { epoch() },
                     stillValid: () -> Bool = { true }, duringRemoval: (() -> Bool)? = nil) -> (removed: [String], refused: [String: String], unknown: [String]) {
    var removed: [String] = []
    var unknown: [String] = []
    var refused: [String: String] = [:]
    for path in paths {
        guard let check = checks.first(where: { $0.path == path }), check.eligibleForDialog else {
            refused[path] = checks.first { $0.path == path }?.reasons.first ?? dm("Für diesen Pfad fehlt die erneute Prüfung.")
            continue
        }
        let list = Protection.read(now:now())
        var records = [TreeManifest.Record]()
        guard let kind = check.kind, list.decision(path, kind: kind, eligible: true).verdict == "candidate",
              stillValid(), let hash = check.manifest,
              (try? TreeManifest.read(path, kind:kind, remember:{ records.append($0) })) == hash else {
            refused[path] = list.reason(for: path) ?? dm("Schutz oder Inhalt geändert.")
            continue
        }
        guard let original = stamps[path], DirectoryStamp.read(path) == original, stillValid() else {
            refused[path] = dm("Der Ordner hat sich seit der Bestätigung geändert.")
            continue
        }
        do {
            try TreeManifest.remove(path,records:records) { duringRemoval?() ?? stillValid() }
            removed.append(path)
        } catch {
            unknown.append(path)
        }
    }
    return (removed, refused, unknown)
}
