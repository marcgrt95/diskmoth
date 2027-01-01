import Foundation

/// A second, disjoint breakdown of the same regular files. It never feeds CleanupPlan.
/// Every block goes to the most specific known scope, or to the protected remainder.
struct ResidueIndex: Codable {
    static let supplementVersion = 1
    var supplements: Int?

    struct Videos: Codable {
        var possibleTests = 0, otherVideos = 0
        var possibleTestBytes: Int64 = 0, otherVideoBytes: Int64 = 0

        mutating func add(_ v: Videos) {
            possibleTests += v.possibleTests
            possibleTestBytes += v.possibleTestBytes
            otherVideos += v.otherVideos
            otherVideoBytes += v.otherVideoBytes
        }

        // A path convention is a hint, never proof of origin. Keep only counters.
        static func possibleTest(directory: String, root: String, name: String) -> Bool {
            guard directory.hasPrefix(root+"/") else { return false }
            let parts = directory.dropFirst(root.count+1).lowercased().split(separator:"/")
            guard parts.count >= 2, ["review","test-results","playwright-report"].contains(parts[0]) else { return false }
            let reserved = ["original","quelle","source","raw","release","master","fcpbundle","fcplibrary","imovielibrary","backup"]
            let path = (parts.joined(separator:"/")+"/"+name.lowercased())
            return !reserved.contains { path.contains($0) }
        }
    }

    struct Location: Codable, Hashable {
        let project: String
        let root: String
        var worktree: String?
        var temporary: Bool?
    }
    struct Key: Hashable, Codable {
        let location: Location
        let path: String
        let kind: String
    }
    struct Part: Codable {
        let key: Key
        var bytes: Int64 = 0
        var files = 0
        var newest = 0
        var oldBytes30: Int64 = 0
        var linked = false
        var unknownTime = false
        var signature: UInt64?
        @SparseEvidence var trace: ProjectTrace? = nil
        var exportSize: Int64?
        @SparseEvidence var sessionStorage: SessionStorage? = nil
        var videos: Videos?
        @SparseEvidence var pendingGit: GitInspection.Pending? = nil
    }

    let id: String
    let at: Int
    var parts: [Part]
    let omittedBytes: Int64
    let omittedFiles: Int
    let skippedLinks: Int
    let sharedNames: Int
    var limited: Bool?
    var inspectionVersion: Int?
    var samplesIncluded: Bool?
    var gitRevision: Int?
    var gitUpdatedAt: Int?
}

final class ResidueCollector {
    typealias Key = ResidueIndex.Key
    typealias Location = ResidueIndex.Location
    typealias Part = ResidueIndex.Part
    struct Scope {
        let location: Location
        let key: Key
        let sealed: Bool
        let hidden: Bool
    }

    let graph = ProjectGraph()
    private let temporary: [String]
    private let home: String
    private let extras: [String]
    private let tools: [String:String]
    private var parts = [Key:Part]()
    private var omittedBytes: Int64 = 0
    private var omittedFiles = 0
    private var skippedLinks = 0
    private var sharedNames = 0
    private let limit: Int
    private let measuredAt: Int
    private let cutoff: Int

    init(home: String, now: Int, limit: Int = 8192) {
        measuredAt = now
        cutoff = now - 30 * 86400
        self.home = home
        temporary = scanRoot == dataRoot
            ? ["/private/tmp/",Archive.physical(FileManager.default.temporaryDirectory)+"/",home+"/Downloads/"]
            : [home+"/tmp/",home+"/Downloads/"]
        self.limit = limit
        extras = ["Developer","Projects","Code","src","Documents","Worktrees",".claude/worktrees"].map { home + "/" + $0 + "/" }
        tools = Self.toolLocations(home:home)
    }

    private static let localTools = toolLocations(home:scanRoot == dataRoot ? NSHomeDirectory() : readablePath(scanRoot))

    static func knownTool(_ path: String) -> String? {
        var prefix = path[...]
        while let slash = prefix.lastIndex(of:"/") {
            if let kind = localTools[String(prefix)] { return kind }
            prefix = prefix[..<slash]
        }
        return nil
    }

    private static func toolLocations(home: String) -> [String:String] {
        var known = [String:String]()
        for (kind, names) in [
            ("tool-cache",[".cargo/registry/cache",".cargo/registry/src",".cargo/git/checkouts",".m2/repository",
                ".gradle/caches",".gradle/wrapper/dists",".pub-cache",".npm/_cacache",".cache/pip",".cache/uv",
                ".cache/go-build","go/pkg/mod","Library/Caches/go-build","Library/Caches/pip","Library/Caches/pypoetry",
                "Library/Caches/ms-playwright","Library/Caches/Cypress","Library/Caches/Homebrew",
                "Library/pnpm/store","Library/Caches/pnpm","Library/Caches/Yarn","Library/Caches/CocoaPods",
                "Library/Caches/org.swift.swiftpm",".bun/install/cache",".local/share/pnpm/store"]),
            ("xcode",["Library/Developer/Xcode/DerivedData"]),
            ("model",[".cache/huggingface/hub",".cache/torch/hub",".cache/whisper"]),
            ("managed",[".codex/visualizations","Library/Developer/Xcode/Archives","Library/Developer/Xcode/iOS DeviceSupport",
                ".rustup/toolchains",".nvm/versions",".codex/sessions",".codex/archived_sessions",".claude/projects"])
        ] { for name in names { known[home + "/" + name] = kind } }
        return known
    }

    enum Capture { case none, known, ifGit, probe }

    func capture(_ path: String) -> Capture {
        if let base = temporary.first(where:{ path.hasPrefix($0) }) {
            // Metadata only. A copy must have a separate, explicit project marker.
            return path.dropFirst(base.count).split(separator:"/").count <= 4 ? .probe : .none
        }
        guard path.hasPrefix(home + "/") else { return .none }
        if tools[path] != nil || ProjectRoot(path)?.path == path { return .known }
        return extras.contains(where:{ path.hasPrefix($0) }) ? .ifGit : .none
    }

    // Worktrees with a slash in their branch name can have a deeper physical root.
    private func identify(_ path: String, repo: Bool, projectMarker: Bool = false) -> Location? {
        if temporary.contains(where:{ path.hasPrefix($0) }) {
            guard (repo || projectMarker), ProjectGraph.allowed(path) else { return nil }
            return Location(project:(path as NSString).lastPathComponent,root:path,temporary:true)
        }
        if let kind = tools[path] {
            let name = String(path.dropFirst(home.count + 1))
            return Location(project:kind == "managed" ? dm("Verwaltet") : dm("Werkzeuge"), root:path, worktree:name)
        }
        if let p = ProjectRoot(path), p.path == path {
            return Location(project:p.name,root:path,worktree:p.worktree)
        }
        guard repo, extras.contains(where:{ path.hasPrefix($0) }), validAgentPath(path), !privateAgentPath(path) else { return nil }
        if path.hasPrefix(home + "/Worktrees/"), let p = ProjectRoot(path) {
            return Location(project:p.name, root:path, worktree:String(path.dropFirst((home + "/Worktrees/" + p.name + "/").count)))
        }
        return Location(project:(path as NSString).lastPathComponent,root:path)
    }

    private static let dirs: [String:String] = {
        var result = [String:String]()
        for (kind,names) in [
            ("packages",["node_modules",".pnpm",".venv","venv",".tox",".nox",".yarn-cache","bower_components","pods","vendor"]),
            ("web",[".next",".nuxt",".angular",".svelte-kit",".vite",".turbo",".parcel-cache",".webpack",".astro",".docusaurus",".yarn-unplugged",".cache",".output",".vercel"]),
            ("compiled",[".build","build","builds","dist","target","out","cmakefiles",".gradle",".cxx",".dart_tool",".zig-cache","zig-out","intermediates","obj"]),
            ("xcode",["deriveddata","ios-derived","xcbuilddata","index.noindex","modulecache.noindex","module-cache","sourcepackages","products.noindex"]),
            ("python",["__pycache__",".mypy_cache",".ruff_cache",".pytest_cache",".hypothesis",".ipynb_checkpoints"]),
            ("tests",["coverage",".nyc_output","test-results","test-reports","playwright-report","blob-report","allure-results","screenshots","snapshots","__snapshots__"]),
            ("review",["review","reviews","artifacts",".artifacts","reports","prüfungen","pruefungen","qa"]),
            ("logs",["logs",".logs","log"]),
            ("scratch",["tmp","temp",".tmp",".temp","scratch","probe","probes","sandbox","staging"]),
            ("managed",[".svn",".hg",".history",".local-history",".idea",".vscode","backups","backup","archives","originals"])
        ] { for name in names { result[name] = kind } }
        return result
    }()

    private static let privateNames: Set<String> = ["secrets",".secrets","credentials",".credentials",".npmrc",".netrc",".pypirc","keychains","private keys","signing",".ssh",".gnupg",".aws"]
    private static let privateExtensions: Set<String> = ["p12","pfx","cer","mobileprovision","keystore","jks","key","pem"]

    static func sensitive(_ lower: String, ext: String? = nil) -> Bool {
        return lower.hasPrefix(".env") || lower.hasPrefix("id_rsa") || lower.hasPrefix("id_ed25519") ||
            privateNames.contains(lower) ||
            privateExtensions.contains(ext ?? lower.lastIndex(of:".").map { String(lower[lower.index(after:$0)...]) } ?? "")
    }

    func directory(_ path: String, parent: Scope?, repo: Bool, links: Int, projectMarker: Bool = false, environment: Bool = false) -> Scope? {
        if let parent, parent.hidden || parent.key.kind == "git" {
            skippedLinks += links
            return parent
        }
        let location: Location
        if let parent {
            location = repo && parent.key.kind == "other" && path.hasPrefix(home + "/Worktrees/")
                ? identify(path,repo:true) ?? parent.location : parent.location
        } else {
            guard let found = identify(path,repo:repo,projectMarker:projectMarker),
                  validAgentPath(path), !privateAgentPath(path),
                  !path.dropFirst(home.count).split(separator:"/").contains(where:{ Self.sensitive(String($0).lowercased()) })
            else { return nil }
            location = found
        }
        skippedLinks += links
        func scope(_ kind: String, _ target: String, sealed: Bool = false, hidden: Bool = false) -> Scope {
            Scope(location:location,key:Key(location:location,path:target,kind:kind),sealed:sealed,hidden:hidden)
        }
        let root = location.root
        if path == root {

            return scope(tools[root] ?? (location.temporary == true ? "copy" : "other"),root,sealed:tools[root] != nil)
        }
        guard let parent else { return nil }
        let name = (path as NSString).lastPathComponent.lowercased()
        if name == ".git" { return scope("git",root,sealed:true) }
        if Self.sensitive(name) || !validAgentPath(path) || privateAgentPath(path) {
            return scope("protected",root,sealed:true,hidden:true)
        }
        if tools[root] != nil {
            if parent.key.kind == "managed" { return parent }
            if (path as NSString).deletingLastPathComponent == root { return scope(parent.key.kind,path,sealed:true) }
            return parent
        }
        if parent.sealed { return parent }
        if environment { return scope("environment",path,sealed:true) }
        if name.hasSuffix(".download") { return scope("partial",path,sealed:true) }
        if name == "imported", path.lowercased().hasSuffix("/.godot/imported") { return scope("godot",path,sealed:true) }
        if name == ".godot" { return scope("godot",path) }
        if name.hasSuffix(".xcarchive") || name.hasSuffix(".backup") { return scope("managed",path,sealed:true) }
        if name.hasSuffix(".app") || name.hasSuffix(".dsym") || name.hasSuffix(".xcresult") {
            return scope("bundle",path,sealed:true)
        }
        if let kind = Self.dirs[name] {
            return scope(kind,path,sealed:["packages","python","managed","web","tests"].contains(kind))
        }
        if ["review","artifacts",".artifacts","builds","reports","reviews"].contains(((path as NSString).deletingLastPathComponent as NSString).lastPathComponent.lowercased()) {
            return scope(parent.key.kind,path)
        }
        if parent.key.kind == "other" && parent.key.path == root { return scope("other",path) }
        return parent
    }

    private static let loose: [String:String] = [
        "pck":"archive","zip":"archive","tar":"archive","tgz":"archive","gz":"archive","7z":"archive",
        "ipa":"archive","apk":"archive","aab":"archive","dmg":"archive","jar":"archive","war":"archive","whl":"archive",
        "a":"binary","o":"binary","so":"binary","dylib":"binary","rlib":"binary","class":"binary","obj":"binary",
        "pcm":"binary","swiftmodule":"binary","pch":"binary","wasm":"binary","pyc":"python","pyo":"python",
        "log":"logs","trace":"logs","profraw":"logs","profdata":"logs","xcactivitylog":"logs","hprof":"logs",
        "part":"partial","partial":"partial","crdownload":"partial","download":"partial","incomplete":"partial",
        "tmp":"scratch","bak":"managed","old":"managed","orig":"managed","tsbuildinfo":"web"
    ]

    static func fingerprint(_ path: String, inode: ino_t, ctime: Int, nanos: Int, logical: Int64, changed: Int, bytes: Int64) -> UInt64 {
        // FNV-1a is a change hint, never a content hash or deletion proof.
        var value: UInt64 = 14695981039346656037
        for byte in path.utf8 { value = (value ^ UInt64(byte)) &* 1099511628211 }
        func mix(_ field: UInt64) {
            var n = field
            for _ in 0..<8 { value = (value ^ (n & 255)) &* 1099511628211; n >>= 8 }
        }
        mix(UInt64(inode)); mix(UInt64(truncatingIfNeeded:ctime)); mix(UInt64(truncatingIfNeeded:nanos))
        mix(UInt64(bitPattern:logical)); mix(UInt64(truncatingIfNeeded:changed)); mix(UInt64(bitPattern:bytes))
        return value
    }

    func add(_ scope: Scope, directory: String, name: String?, bytes: Int64, changed: Int, links: nlink_t, duplicate: Bool, inode: ino_t = 0, ctime: Int = 0, nanos: Int = 0, logical: Int64 = 0, birth: Int = 0) {
        let eligible = !scope.hidden && !["git","managed"].contains(scope.key.kind)
        if eligible, let name {
            if !scope.sealed || name == "pyvenv.cfg" {
                if ProjectGraph.markerNames.contains(name) { graph.marker(name,directory:directory) }
            }
        }
        if duplicate { sharedNames += 1; return }
        guard bytes > 0 else { return }
        guard let name else { omittedFiles += 1; omittedBytes += bytes; return }
        let root = scope.location.root
        var key = scope.key
        if !scope.hidden && key.kind != "git" && key.kind != "managed" {
            // A sensitive leaf is charged only to an anonymous project total.
            let lower = name.lowercased()
            let ext = lower.lastIndex(of:".").map { String(lower[lower.index(after:$0)...]) } ?? ""
            if Self.sensitive(lower,ext:ext) || (personalExtensions.contains(ext) && !(ext == "safetensors" && key.kind == "model")) || lower == ".git" {
                key = Key(location:scope.location,path:root,kind:"protected")
            } else if !scope.sealed, let kind = Self.loose[ext] {
                let single = bytes >= mib || ["archive","logs","partial"].contains(kind) && bytes >= 256*1024
                let path = single ? directory + "/" + name : directory
                if validAgentPath(path), !privateAgentPath(path) {
                    key = Key(location:scope.location,path:path,kind:kind)
                }
            }
        }
        if parts.count >= 4 * limit && parts[key] == nil { omittedBytes += bytes; omittedFiles += 1; return }
        if eligible && key.kind != "protected" && links == 1 {
            graph.observe(key,directory:directory,name:name,birth:birth)
        }
        // Mutate the dictionary entry in place, with one hash lookup on the hot path.
        func update(_ part: inout Part) {
            if eligible && key.kind != "protected" {
                // Commutative metadata fingerprint. Directory enumeration has no stable order.
                let mark = Self.fingerprint(directory+"/"+name,inode:inode,ctime:ctime,nanos:nanos,
                                            logical:logical,changed:changed,bytes:bytes)
                part.signature = (part.signature ?? 0) ^ mark
                if key.kind == "archive", key.path != directory && logical > 0 { part.exportSize = logical }
            }
            if key.kind == "managed", !scope.hidden, tools[root] == "managed", key.path == root,
               let tool = SessionStorage.roots[scope.location.worktree ?? ""] {
                if part.sessionStorage == nil { part.sessionStorage = .init() }
                part.sessionStorage?.record(tool:tool,name:name,allocated:bytes,logical:logical,changed:changed,
                                            now:measuredAt,singleLink:links == 1)
            }
            if (key.kind == "protected" || key.kind == "managed"), tools[root] == nil, !scope.hidden,
               let dot = name.lastIndex(of:"."), videoExtensions.contains(name[name.index(after:dot)...].lowercased()) {
                var videos = part.videos ?? .init()
                if key.kind == "protected", links == 1, ResidueIndex.Videos.possibleTest(directory:directory,root:root,name:name) {
                    videos.possibleTests += 1
                    videos.possibleTestBytes += bytes
                } else {
                    videos.otherVideos += 1
                    videos.otherVideoBytes += bytes
                }
                part.videos = videos
            }
            part.bytes += bytes
            part.files += 1
            part.linked = part.linked || links > 1
            part.unknownTime = part.unknownTime || changed <= 0
            part.newest = max(changed,part.newest)
            if changed > 0 && changed <= cutoff { part.oldBytes30 += bytes }
        }
        update(&parts[key,default:Part(key:key)])
    }

    func finish(at: Int) -> ResidueIndex {
        // Finish consumes the collection. Free its hash table before sorting
        // and decorating the retained inventory.
        var sorted = Array(parts.values)
        parts.removeAll(keepingCapacity:false)
        sorted.sort {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            if $0.key.path != $1.key.path { return $0.key.path < $1.key.path }
            return $0.key.kind < $1.key.kind
        }
        for item in sorted.dropFirst(limit) { omittedBytes += item.bytes; omittedFiles += item.files }
        if sorted.count > limit { sorted = Array(sorted.prefix(limit)) }
        graph.decorate(&sorted,at:at)
        return ResidueIndex(supplements:ResidueIndex.supplementVersion,id:UUID().uuidString,at:at,parts:sorted,omittedBytes:omittedBytes,
                            omittedFiles:omittedFiles,skippedLinks:skippedLinks,sharedNames:sharedNames,limited:graph.truncated,samplesIncluded:true)
    }
}
/// Large evidence records are sparse. Indirection keeps nil slots to one
/// pointer, including during dictionary growth. Immutable boxes preserve
/// value semantics when a later inspection updates its own copy.
@propertyWrapper
struct SparseEvidence<Value: Codable>: Codable {
    private final class Box {
        let value: Value
        init(_ value: Value) { self.value = value }
    }
    private var box: Box?
    var wrappedValue: Value? {
        get { box?.value }
        set { box = newValue.map(Box.init) }
    }
    init(wrappedValue: Value?) { box = wrappedValue.map(Box.init) }
    init(from decoder: Decoder) throws {
        self.init(wrappedValue:try decoder.singleValueContainer().decode(Value?.self))
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

// Keep the existing flat archive contract, including absent optional keys.
extension KeyedDecodingContainer {
    func decode<T>(_ type: SparseEvidence<T>.Type,forKey key: Key) throws -> SparseEvidence<T> {
        SparseEvidence(wrappedValue:try decodeIfPresent(T.self,forKey:key))
    }
}
extension KeyedEncodingContainer {
    mutating func encode<T>(_ value: SparseEvidence<T>,forKey key: Key) throws {
        try encodeIfPresent(value.wrappedValue,forKey:key)
    }
}
