import Foundation

/// Facts about one disjoint group, measured at scan time. None of these
/// observations is a manifest, an ownership proof or a deletion capability.
struct ProjectTrace: Codable {
    static let excludedKinds: Set<String> = ["git","managed","protected"]
    struct Origin: Codable {
        let runID, client, task, variant, outcome, relation: String
        let evidence: String
        let endedAt: Int?
        var command: String?
        var registration: String?
        var review: String?
        var purpose: String?
        var newerRun: String?
        var main: String?
        var conflicts: Int?
    }
    struct Reference: Hashable, Codable {
        let project, kind: String
        var worktree: String?
    }
    var firstSeen: Int
    var unchangedSince: Int
    var observations = 1
    var comparison = "baseline"
    var previousAt: Int?
    var deltaBytes: Int64?
    @SparseEvidence var origin: Origin? = nil
    struct WriteSample: Codable {
        let app: String
        let at: Int
    }
    var writeSamples: [WriteSample]?
    var inputs: [String]?
    var references: [Reference]?
    var interrupted: Bool?
    var sharedBlocks: Bool?
    var moreReferences: Int?
    var git: String?
    var gitAt: Int?
    var similarExports: Int?
    var changedAfterRun: Bool?
    var nested: Bool?
    var temporary: Bool?
    var lacksManifest: Bool?
    var newerVersion: String?
    var noProjectMatch: Bool?
    var signals: [String]?
    var finding: String?
    var next: String?
}

/// Map references only to indexed scopes. Never publish link text or open a link
/// target. The two endpoints may arrive in either order during a scan.
final class ProjectGraph {
    typealias Location = ResidueIndex.Location
    typealias Ref = ProjectTrace.Reference
    private var links = [String:Set<Ref>]()
    private var markers = [String:Set<String>]()
    private var missing = Set<String>()
    private var count = 0

    // Reuse existing lsof observations. A writable handle is neither proof of
    // authorship nor attribution of all bytes written by the process.
    private var byName = [String:[String:[String:Int]]]()
    private var samples = [ResidueIndex.Key:[String:Int]]()

    func prepare(_ pulses: [Pulse], at: Int) {
        var seen = 0
        for pulse in pulses.reversed() where pulse.at <= at && pulse.at >= at-86400 {
            guard let interval = pulse.elapsed, (1...90).contains(interval) else { continue }
            for writer in pulse.writers where ["Codex","Claude","Xcode"].contains(writer.app) {
                for path in writer.paths ?? [] {
                    guard ProjectRoot(path) != nil, Self.allowed(path) else { continue }
                    guard seen < 32768 else { truncated = true; return }
                    seen += 1
                    let name = (path as NSString).lastPathComponent
                    let parent = (path as NSString).deletingLastPathComponent
                    let previous = byName[name]?[parent]?[writer.app] ?? 0
                    byName[name,default:[:]][parent,default:[:]][writer.app] = max(pulse.at,previous)
                }
            }
        }
    }

    func observe(_ key: ResidueIndex.Key, directory: String, name: String, birth: Int) {
        guard birth > 0, let events = byName[name]?[directory] else { return }
        // Same-second replacements cannot be distinguished from the sampled file.
        for (app,at) in events where birth < at {
            let previous = samples[key]?[app] ?? 0
            samples[key,default:[:]][app] = max(previous,at)
        }
    }

    func vanished(_ path: String) {
        if missing.count < 4096 { missing.insert(path) }
        else { truncated = true }
    }

    private func canonical(_ path: String) -> String {
        path.lowercased().precomposedStringWithCanonicalMapping
    }
    private(set) var truncated = false

    static let markerNames: Set<String> = ["project.godot","export_presets.cfg","package.json","package-lock.json",
        "pnpm-lock.yaml","yarn.lock","requirements.txt","pyproject.toml","uv.lock","poetry.lock","pyvenv.cfg",
        "Pipfile","Pipfile.lock","composer.lock","Gemfile.lock","bun.lock","bun.lockb",
        "Cargo.lock","Cargo.toml","Package.swift","Package.resolved","go.mod","Podfile.lock","gradlew",
        "build.gradle","build.gradle.kts","build.sh","Dockerfile","compose.yml","docker-compose.yml"]

    static func allowed(_ path: String) -> Bool {
        validAgentPath(path) && !privateAgentPath(path) &&
            !path.split(separator:"/").contains { ResidueCollector.sensitive($0.lowercased()) }
    }

    func marker(_ name: String, directory: String) {
        guard markers.count < 8192 || markers[directory] != nil else { truncated = true; return }
        markers[directory,default:[]].insert(name)
    }

    private func refer(_ path: String, owner: Location, kind: String) {
        guard count < 65536 else { truncated = true; return }
        guard !isUnder(path,owner.root), Self.allowed(path) else { return }
        let ref = Ref(project:owner.project,kind:kind,worktree:owner.worktree)
        if links[canonical(path),default:[]].insert(ref).inserted { count += 1 }
    }

    func record(_ targets: [String], directory: String, scope: ResidueCollector.Scope, limited: Bool) {
        guard !scope.hidden, !["git","managed"].contains(scope.key.kind) else { return }
        if limited { truncated = true }
        for target in targets {
            let path = target.hasPrefix("/") ? target : directory + "/" + target
            var parts = [Substring]()
            for part in path.split(separator:"/") {
                if part == ".." { if !parts.isEmpty { parts.removeLast() } }
                else if part != "." { parts.append(part) }
            }
            let absolute = readablePath("/"+parts.joined(separator:"/"))
            let target = absolute.hasPrefix("/tmp/") ? "/private"+absolute : absolute
            refer(target,owner:scope.location,kind:"symlink")
        }
    }

    /// Compare numeric revisions within one local tool and distribution.
    /// Previews and unknown naming schemes do not participate.
    private func version(_ key: ResidueIndex.Key) -> (String,String)? {
        guard key.kind == "tool-cache", let store = key.location.worktree,
              (key.path as NSString).deletingLastPathComponent == key.location.root else { return nil }
        let name = (key.path as NSString).lastPathComponent
        var family = store, value = name
        switch store {
        case "Library/Caches/ms-playwright":
            guard let dash = name.lastIndex(of:"-") else { return nil }
            let tool = String(name[..<dash])
            guard ["chromium","chromium_headless_shell","webkit","firefox","ffmpeg"].contains(tool) else { return nil }
            family += "/"+tool
            value = String(name[name.index(after:dash)...])
        case ".gradle/wrapper/dists":
            guard name.hasPrefix("gradle-"), name.hasSuffix("-bin") || name.hasSuffix("-all") else { return nil }
            family += String(name.suffix(4))
            value = String(name.dropFirst(7).dropLast(4))
        case ".gradle/caches","Library/Caches/Cypress": break
        default: return nil
        }
        let fields = value.split(separator:".",omittingEmptySubsequences:false)
        guard (1...4).contains(fields.count),
              fields.allSatisfy({ !$0.isEmpty && $0.count <= 9 && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        return (family,value)
    }

    // Propagate inbound dependencies both up to containing groups and down to
    // children of referenced folders. Avoid comparing every link to every row.
    func decorate(_ parts: inout [ResidueIndex.Part], at: Int) {
        let keys = Set(parts.map { canonical($0.key.path) })
        let gaps = PathExclusions(Array(missing))
        let projects = Set(parts.compactMap { part -> String? in
            let loc = part.key.location
            guard loc.temporary != true, ResidueCollector.knownTool(loc.root) == nil else { return nil }
            return loc.project.lowercased()
        })
        var latest = [String:String]()
        for part in parts {
            guard let (family,value) = version(part.key) else { continue }
            if value.compare(latest[family] ?? "",options:.numeric) == .orderedDescending { latest[family] = value }
        }
        var inbound = [String:Set<Ref>]()
        for (target,refs) in links {
            var path = target[...]
            while let slash = path.lastIndex(of:"/") {
                let name = String(path)
                if keys.contains(name) { inbound[name,default:[]].formUnion(refs) }
                path = path[..<slash]
            }
        }
        for i in parts.indices {
            let key = parts[i].key
            if ProjectTrace.excludedKinds.contains(key.kind) { continue }
            var trace = ProjectTrace(firstSeen:at,unchangedSince:at)
            if let observations = samples[key] {
                trace.writeSamples = observations.map { ProjectTrace.WriteSample(app:$0.key,at:$0.value) }
                    .sorted { $0.at == $1.at ? $0.app < $1.app : $0.at > $1.at }
            }
            if parts[i].linked { trace.sharedBlocks = true }
            if gaps.matches(key.path) || missing.count == 4096 { trace.interrupted = true }
            var refs = inbound[canonical(key.path)] ?? []
            var path = key.path[...], inputs = Set<String>()
            while let slash = path.lastIndex(of:"/"), path.utf8.count >= key.location.root.utf8.count {
                let name = String(path)
                if let found = markers[name] { inputs.formUnion(found) }
                if let found = links[canonical(name)] { refs.formUnion(found) }
                path = path[..<slash]
            }
            if !inputs.isEmpty { trace.inputs = inputs.sorted() }
            if !refs.isEmpty {
                trace.references = Array(refs.sorted {
                    ($0.project,$0.worktree ?? "",$0.kind) < ($1.project,$1.worktree ?? "",$1.kind)
                }.prefix(5))
                if refs.count > 5 { trace.moreReferences = refs.count - 5 }
            }
            if let (family,value) = version(key), let higher = latest[family],
               value.compare(higher,options:.numeric) == .orderedAscending { trace.newerVersion = higher }
            if key.kind == "xcode", key.location.worktree == "Library/Developer/Xcode/DerivedData" {
                let name = (key.path as NSString).lastPathComponent
                if let dash = name.lastIndex(of:"-"), dash != name.startIndex {
                    let suffix = name[name.index(after:dash)...]
                    if suffix.count == 28, suffix.utf8.allSatisfy({ (97...122).contains($0) }),
                       !projects.contains(String(name[..<dash]).lowercased()) { trace.noProjectMatch = true }
                }
            }
            if key.location.temporary == true { trace.temporary = true }
            if key.path.dropFirst(key.location.root.count).split(separator:"/").count >= 4 { trace.nested = true }
            if key.kind == "environment" || key.kind == "packages" {
                let leaf = (key.path as NSString).lastPathComponent.lowercased()
                let packageFiles: Set<String>
                if key.kind == "environment" || [".venv","venv",".tox",".nox"].contains(leaf) {
                    packageFiles = ["requirements.txt","pyproject.toml","uv.lock","poetry.lock","Pipfile","Pipfile.lock"]
                } else if leaf == "pods" { packageFiles = ["Podfile.lock"] }
                else if leaf == "vendor" { packageFiles = ["go.mod","composer.lock","Gemfile.lock"] }
                else { packageFiles = ["package-lock.json","yarn.lock","pnpm-lock.yaml","bun.lock","bun.lockb"] }
                trace.lacksManifest = inputs.isDisjoint(with:packageFiles)
            }
            parts[i].trace = trace
        }
    }
}

/// Persist only canonical executable and action names. Never save argv, shell
/// source, user-provided executable paths, custom npm script names or environment.
enum RecordedTool {
    static func label(_ command: [String]) -> String? {
        guard let raw = command.first else { return nil }
        let tool = (raw as NSString).lastPathComponent
        guard ["npm","npx","pnpm","yarn","bun","node","python","python3","pytest","uv","pip","pip3",
               "cargo","rustc","go","swift","swiftc","xcodebuild","make","cmake","ninja","gradle","gradlew",
               "godot","Godot","docker","flutter","dart","deno","vite","playwright"].contains(tool) else { return nil }
        let actions = ["run","build","test","export","check","install","sync","compile","bundle","archive",
                       "clean","build-for-testing","--headless","--export-release","--export-debug","-m","pytest","playwright"]
        return ([tool] + command.dropFirst().prefix(2).prefix(while:{ actions.contains($0) })).joined(separator:" ")
    }

    static func save(_ command: [String], run: String, db: AgentStore) throws {
        guard let label = label(command) else { return }
        // Optional extension of schema 3. Older builds can keep their existing
        // sessions. Retention and deletion follow the parent run automatically.
        try db.transaction {
            try db.run("CREATE TABLE IF NOT EXISTS measured_tools(runID TEXT PRIMARY KEY REFERENCES runs(id) ON DELETE CASCADE,label TEXT NOT NULL)")
            try db.run("INSERT OR IGNORE INTO measured_tools(runID,label) VALUES(?,?)",[run,label])
        }
    }
}
