import Foundation

/// A measured path, a registration and a session that happened to be running
/// are three different statements. Keep their strength visible to the caller.
private struct RunEvidence {
    struct Record {
        let path, root, run, client, task, variant, outcome, head, projectID, worktreeID: String
        let evidence, generation, manifest, purpose, review, kind, command, inode, device: String
        let started: Int
        let ended: Int?
        let shared: Bool

        init(_ row: [String]) {
            path = row[0]; root = row[1]; run = row[2]; client = row[3]; task = row[4]; variant = row[5]
            outcome = row[6]; head = row[7]; projectID = row[8]; worktreeID = row[9]
            started = Int(row[10]) ?? 0; ended = Int(row[11]); evidence = row[12]
            generation = row[13]; manifest = row[14]; purpose = row[15]; review = row[16]
            kind = row[17]; command = row[18]; inode = row[19]; device = row[20]; shared = row[21] == "1"
        }

        var family: [String] { [projectID,worktreeID,task,variant,kind,purpose] }
    }
    private var byPath = [String:[Record]]()
    private var newest = [[String]:Record]()
    private var registrations = [String:String]()
    private var identities = [[String]:Bool]()
    private(set) var limited = false

    init(_ db: AgentStore, at: Int) throws {
        let tools = try db.scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='measured_tools'") != nil
        let command = tools ? "coalesce((SELECT label FROM measured_tools WHERE runID=r.id),'')" : "''"
        let base = """
            sr.canonicalPath,r.id,s.client,s.taskKind,r.variant,coalesce(r.outcome,s.state),s.gitHead,
            s.projectID,s.worktreeID,s.startedAt,s.endedAt
            """
        let join = """
            JOIN sessions s ON s.id=r.sessionID JOIN session_roots sr ON sr.sessionID=s.id
            """
        let registrations = try db.rows("""
            SELECT a.canonicalPath,\(base),
              CASE max(CASE x.evidenceKind WHEN 'verified' THEN 3 WHEN 'declared' THEN 2 ELSE 1 END)
                WHEN 3 THEN 'verified' WHEN 2 THEN 'declared' ELSE 'observed' END,
              a.generation,a.manifest,a.purpose,a.reviewState,a.kind,\(command),sr.inode,sr.device,
              count(DISTINCT x.kind)>1 OR count(DISTINCT x.retain)>1
            FROM artifacts a JOIN artifact_sources x ON x.artifactID=a.id JOIN runs r ON r.id=x.runID
            \(join) WHERE a.replacedAt IS NULL AND x.recordedAt<=? AND s.startedAt<=?
            GROUP BY a.id,r.id ORDER BY max(x.recordedAt) DESC,r.id LIMIT 4097
            """,[String(at),String(at)])
        let measurements = try db.rows("""
            SELECT t.path,\(base),CASE WHEN t.beforeState='absent' AND t.afterState='present' THEN 'appeared'
                ELSE 'measured' END,'','','','','',\(command),sr.inode,sr.device,t.source='shared'
            FROM run_roots t JOIN runs r ON r.id=t.runID \(join)
            WHERE s.startedAt<=? ORDER BY s.startedAt DESC,r.id LIMIT 4097
            """,[String(at)])
        limited = registrations.count > 4096 || measurements.count > 4096
        for row in Array(registrations.prefix(4096)) + Array(measurements.prefix(4096)) {
            let item = Record(row)
            guard (item.ended ?? at) <= at, item.started > 0, ProjectGraph.allowed(item.path), isUnder(item.path,item.root),
                  ProjectRoot(item.root)?.path == item.root, sessionKey(item.client), sessionKey(item.task),
                  sessionKey(item.variant) else { continue }
            byPath[item.path,default:[]].append(item)
            if item.outcome == "succeeded", !item.generation.isEmpty, !item.shared,
               let end = item.ended, end <= at, end > (newest[item.family]?.ended ?? 0) { newest[item.family] = item }
        }
    }

    private mutating func match(_ r: Record, until: Date) -> String {
        if let known = registrations[r.generation] { return known }
        let status: String
        if Date() >= until { status = "not_checked"; limited = true }
        else if ArtifactStamp.read(r.path)?.generation != r.generation { status = "replaced_or_changed" }
        else if r.manifest.isEmpty { status = "root_only" }
        else {
            do {
                let current = try TreeManifest.read(r.path,kind:"review-run",deadline:until)
                status = current == r.manifest ? "manifest_matches" : "replaced_or_changed"
            } catch { status = "not_checked"; limited = true }
        }
        registrations[r.generation] = status
        return status
    }

    mutating func find(_ part: ResidueIndex.Part, until: Date) -> (ProjectTrace.Origin,String)? {
        let root = part.key.location.root
        guard !byPath.isEmpty else { return nil }
        var path = part.key.path
        while isUnder(path,root) {
            defer { path = (path as NSString).deletingLastPathComponent }
            guard let records = byPath[path] else { continue }
            let candidates = records.filter { item in
                guard item.root == root else { return false }
                let identity = [root,item.device,item.inode]
                if identities[identity] == nil {
                    let stamp = DirectoryStamp.read(root)
                    identities[identity] = stamp.map { String($0.device) == item.device && String($0.inode) == item.inode } ?? false
                }
                guard identities[identity] == true else { return false }
                if path != root || !item.generation.isEmpty { return true }
                return part.newest >= item.started && part.newest <= (item.ended ?? Int.max)
            }
            guard let r = candidates.first else { continue }
            let context = path == root && r.generation.isEmpty
            var origin = ProjectTrace.Origin(runID:r.run,client:r.client,task:r.task,variant:r.variant,
                outcome:r.outcome,relation:context ? "time_only" : path == part.key.path ? "exact" : "ancestor",
                evidence:context ? "overlap" : r.evidence,endedAt:r.ended)
            let conflicts = Set(candidates.filter { $0.generation == r.generation }.map(\.run)).count
            if conflicts > 1 || r.shared { origin.conflicts = max(1,conflicts-1) }
            if !r.command.isEmpty, RecordedTool.label(r.command.split(separator:" ").map(String.init)) == r.command {
                origin.command = r.command
            }
            if !r.generation.isEmpty {
                origin.registration = match(r,until:until)
                origin.review = r.review
                if sessionKey(r.purpose) { origin.purpose = r.purpose }
                if let newer = newest[r.family], newer.run != r.run, newer.path != r.path,
                   let end = r.ended, newer.started > end, match(newer,until:until) == "manifest_matches" {
                    origin.newerRun = newer.run
                }
            }
            return (origin,r.head)
        }
        return nil
    }
}

/// Read-only index queries, restricted to configured workspaces. Never run
/// hooks, filters, project scripts, a remote fetch or Git in discovered copies.
private struct InventoryGit {
    let root: String
    let until: Date

    func query(_ args: [String]) -> (status:Int32,output:Data)? {
        let time = until.timeIntervalSinceNow
        guard time > 0 else { return nil }
        return execute("/usr/bin/git",["--no-optional-locks","-c","core.fsmonitor=false","-c","core.untrackedCache=false",
            "-c","core.hooksPath=/dev/null","-c","safe.directory=",
            "-C",root]+args,timeout:min(time,1.5),outputLimit:4*1024*1024,environment:["GIT_TERMINAL_PROMPT":"0","GIT_NO_LAZY_FETCH":"1",
                "GIT_ALLOW_PROTOCOL":"","GIT_NO_REPLACE_OBJECTS":"1","GIT_CONFIG_NOSYSTEM":"1"])
    }

    func validWorkspace() -> Bool {
        guard ProjectRoot(root) != nil, let directory = DirectoryStamp.read(root),
              DirectoryStamp.read(root+"/.git") != nil || GodotOutput.regular(root+"/.git"),
              let top = query(["rev-parse","--show-toplevel","--absolute-git-dir"]), top.status == 0 else { return false }
        let paths = String(decoding:top.output,as:UTF8.self).split(separator:"\n").map { readablePath(String($0)) }
        guard paths.count == 2, paths[0] == root, validAgentPath(paths[1]),
              let metadata = DirectoryStamp.read(paths[1]), metadata.device == directory.device else { return false }
        if paths[1] == root+"/.git" { return true }
        // The primary checkout can live outside the scan. Verify the reverse
        // registration with Git instead of trusting a copied .git pointer.
        let parent = (paths[1] as NSString).deletingLastPathComponent
        var info = stat()
        guard parent.hasSuffix("/.git/worktrees"), lstat(paths[1],&info) == 0,
              info.st_uid == getuid(), info.st_ino == metadata.inode,
              let registry = query(["worktree","list","--porcelain","-z"]), registry.status == 0 else { return false }
        let fields = String(decoding:registry.output,as:UTF8.self).split(separator:"\0",omittingEmptySubsequences:false)
        for i in fields.indices where i == 0 || fields[i-1].isEmpty {
            guard fields[i].hasPrefix("worktree ") else { continue }
            if readablePath(String(fields[i].dropFirst(9))) == root { return true }
        }
        return false
    }

    func paths(_ paths: [String]) -> [String:String] {
        var states = [String:String]()
        for start in stride(from:0,to:paths.count,by:32) {
            let batch = paths[start..<min(start+32,paths.count)].map { String($0.dropFirst(root.count+1)) }
            guard let tracked = query(["--literal-pathspecs","ls-files","--cached","-z","--"]+batch), tracked.status == 0 else { break }
            let files = String(decoding:tracked.output,as:UTF8.self).split(separator:"\0")
            var rest = [String]()
            for relative in batch {
                if files.contains(where:{ $0 == relative || $0.hasPrefix(relative+"/") }) {
                    states[root+"/"+relative] = "tracked"
                } else { rest.append("./"+relative) }
            }
            if rest.isEmpty { continue }
            guard let result = query(["-c","core.quotePath=false","check-ignore","--"]+rest), [0,1].contains(result.status) else { continue }
            let ignored = Set(String(decoding:result.output,as:UTF8.self).split(separator:"\n").map(String.init))
            if result.status == 0 && (ignored.isEmpty || !ignored.isSubset(of:Set(rest+rest.map { String($0.dropFirst(2)) }))) { continue }
            for relative in rest {
                let name = String(relative.dropFirst(2))
                states[root+"/"+name] = ignored.contains(relative) || ignored.contains(name) ? "ignored" : "untracked"
            }
        }
        return states
    }

    func reachability(_ head: String) -> String? {
        guard [40,64].contains(head.count), head.allSatisfy(\.isHexDigit) else { return nil }
        var negative = false
        for ref in ["refs/remotes/origin/main","refs/heads/main"] {
            if let result = query(["merge-base","--is-ancestor",head,ref]), [0,1].contains(result.status) {
                if result.status == 0 { return "reachable" }
                negative = true
            }
        }
        return negative ? "not_reachable" : nil
    }
}

/// Persist only work on existing index entries. Later facts are descriptive:
/// the original scan's path exclusions and all deletion evidence stay frozen.
struct GitInspection: Codable {
    struct Pending: Codable {
        let identity: String
        let head: String?
        var attempts = 0
    }

    var revision = 0
    var pending = 0
    var checked = 0
    var unavailable = 0
    var updatedAt: Int?

    static func identity(_ root: String) -> String? {
        guard ProjectRoot(root) != nil, validAgentPath(root), !privateAgentPath(root),
              let stamp = DirectoryStamp.read(root) else { return nil }
        var entry = stat()
        guard lstat(root+"/.git",&entry) == 0, entry.st_uid == getuid(), entry.st_dev == stamp.device, local_data(&entry) != 0 else { return nil }
        let kind = entry.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG else { return nil }
        var parts = [String(stamp.device),String(stamp.inode),String(entry.st_dev),String(entry.st_ino),
                     String(entry.st_birthtimespec.tv_sec),String(entry.st_birthtimespec.tv_nsec)]
        if kind == S_IFREG {
            parts += [String(entry.st_ctimespec.tv_sec),String(entry.st_ctimespec.tv_nsec)]
        }
        return digest(parts)
    }

    static func progress(_ index: ResidueIndex) -> Self {
        var result = Self(revision:index.gitRevision ?? 0,updatedAt:index.gitUpdatedAt)
        for part in index.parts {
            guard let git = part.trace?.git else { continue }
            if git != "unknown" { result.checked += 1 }
            else if part.pendingGit != nil { result.pending += 1 }
            else { result.unavailable += 1 }
        }
        return result
    }

    /// Try fresh groups first. Split failing batches so an inaccessible path
    /// cannot hold back every sibling. No attempt charged to unstarted groups.
    @discardableResult
    static func advance(_ index: inout ResidueIndex, until: Date) -> Bool {
        guard Date() < until else { return false }
        let work = index.parts.indices.filter { index.parts[$0].pendingGit != nil }
        let byAttempt = Dictionary(grouping:work) { index.parts[$0].pendingGit!.attempts }
        var changed = false
        outer: for attempt in byAttempt.keys.sorted() {
            let groups = Dictionary(grouping:byAttempt[attempt]!) { index.parts[$0].key.location.root }
            for root in groups.keys.sorted(by:{ groups[$0]!.first! < groups[$1]!.first! }) {
                guard Date() < until else { break outer }
                let identity = Self.identity(root)
                let rows = groups[root]!.filter { i in
                    let part = index.parts[i], path = part.key.path
                    guard identity != nil, identity == part.pendingGit?.identity, part.trace?.git == "unknown",
                          part.trace?.interrupted != true, part.key.location.temporary != true,
                          !ProjectTrace.excludedKinds.contains(part.key.kind), path.hasPrefix(root+"/"),
                          validAgentPath(path), !privateAgentPath(path) else {
                        index.parts[i].pendingGit = nil
                        changed = true
                        return false
                    }
                    return true
                }
                let git = InventoryGit(root:root,until:until)
                guard !rows.isEmpty else { continue }
                guard until.timeIntervalSinceNow > 0.1 else { break outer }
                guard git.validWorkspace() else {
                    if until.timeIntervalSinceNow <= 0 { break outer }
                    for i in rows {
                        if attempt < 2 { index.parts[i].pendingGit?.attempts += 1 }
                        else { index.parts[i].pendingGit = nil }
                    }
                    changed = true
                    continue
                }
                var commits = [String:String]()
                let size = attempt == 0 ? 32 : attempt == 1 ? 8 : 1
                for start in stride(from:0,to:rows.count,by:size) {
                    guard until.timeIntervalSinceNow > 0.1 else { break outer }
                    let batch = rows[start..<min(start+size,rows.count)]
                    let paths = Set(batch.map { index.parts[$0].key.path }).sorted()
                    guard Self.identity(root) == identity else { break }
                    let states = git.paths(paths)
                    let stable = Self.identity(root) == identity
                    changed = true
                    for i in batch {
                        let part = index.parts[i]
                        index.parts[i].pendingGit = nil
                        guard stable else { continue }
                        guard let state = states[part.key.path] else {
                            if attempt < 2 || until.timeIntervalSinceNow <= 0 {
                                index.parts[i].pendingGit = part.pendingGit
                                index.parts[i].pendingGit?.attempts = min(2,attempt+1)
                            }
                            continue
                        }
                        index.parts[i].trace?.git = state
                        index.parts[i].trace?.gitAt = epoch()
                        if let head = part.pendingGit?.head {
                            if commits[head] == nil { commits[head] = git.reachability(head) ?? "unknown" }
                            index.parts[i].trace?.origin?.main = commits[head]
                        }
                    }
                }
            }
        }
        if changed {
            index.gitRevision = (index.gitRevision ?? 0) + 1
            index.gitUpdatedAt = epoch()
        }
        return changed
    }
}

enum Inspection {
    /// Called only on full capture, never on a status query or the UI queue.
    static func complete(_ scan: inout Scan, archive: Archive) {
        guard var index = scan.residue else { return }
        let previous = archive.latest()
        let older = previous.flatMap { archive.residue(for:$0) }
        let prior = Dictionary((older?.parts ?? []).map { ($0.key,$0) },uniquingKeysWith:{ a,_ in a })
        var registry: RunEvidence?
        do { registry = try RunEvidence(AgentStore(archive.folder),at:scan.at) }
        catch let e as AgentError where e.code == "notInitialized" {}
        catch { index.limited = true }
        let until = Date().addingTimeInterval(10)
        let registrationsUntil = Date().addingTimeInterval(2)
        var heads = [Int:String]()
        var identities = [String:String]()
        var noGit = Set<String>()
        var exports = [Int64:Int]()
        for part in index.parts where InspectionDetails.comparable(part) { if let size = part.exportSize { exports[size,default:0] += 1 } }
        let gaps = (previous?.denied ?? []) + scan.denied
        let missing = Set(gaps.map(\.path))
        var affected = Set<String>()
        for gap in missing {
            var path = gap
            while path.count > 1 && affected.insert(path).inserted { path = (path as NSString).deletingLastPathComponent }
        }
        let comparable = older?.inspectionVersion == 1 && previous?.incomplete == false && !scan.incomplete &&
            previous?.root == scan.root && (previous?.at ?? Int.max) <= scan.at &&
            previous?.deniedCount == previous?.denied.count && scan.deniedCount == scan.denied.count
        for i in index.parts.indices {
            let part = index.parts[i], key = part.key
            guard var trace = part.trace else { continue }
            var name = key.path[...], gap = affected.contains(key.path)
            while !gap, let slash = name.lastIndex(of:"/") {
                if missing.contains(String(name)) { gap = true }
                name = name[..<slash]
            }
            if comparable && !gap && trace.interrupted != true && prior[key]?.trace?.interrupted != true, let last = older {
                trace.previousAt = last.at
                if let before = prior[key], let old = before.trace, let fingerprint = part.signature, before.signature != nil {
                    trace.firstSeen = old.firstSeen
                    trace.observations = old.observations + 1
                    trace.deltaBytes = part.bytes - before.bytes
                    if before.signature == fingerprint && before.files == part.files && before.bytes == part.bytes {
                        trace.unchangedSince = old.unchangedSince
                        trace.comparison = "unchanged"
                    } else { trace.comparison = "changed" }
                } else if last.omittedFiles == 0 && index.omittedFiles == 0 && previous?.vanished == 0 && scan.vanished == 0 {
                    trace.comparison = "first_observation"
                } else { trace.comparison = "gap" }
            } else if older != nil { trace.comparison = "gap" }
            if let (source,head) = registry?.find(part,until:registrationsUntil) {
                trace.origin = source
                if let end = source.endedAt { trace.changedAfterRun = part.newest > end || source.registration == "replaced_or_changed" }
                if source.relation != "time_only" { heads[i] = head }
            }
            if InspectionDetails.comparable(part), let size = part.exportSize, let n = exports[size], n > 1 { trace.similarExports = n-1 }
            index.parts[i].trace = trace
            let root = key.location.root
            if key.path != root, key.location.temporary != true, ProjectRoot(root) != nil {
                if noGit.contains(root) { continue }
                if identities[root] == nil {
                    var st = stat()
                    if lstat(root+"/.git",&st) != 0 && errno == ENOENT { noGit.insert(root); continue }
                    identities[root] = GitInspection.identity(root) ?? ""
                }
                index.parts[i].trace?.git = "unknown"
                guard !gap, trace.interrupted != true, let identity = identities[root], !identity.isEmpty else { continue }
                index.parts[i].pendingGit = .init(identity:identity,head:heads[i])
            }
        }
        if registry?.limited == true { index.limited = true }
        GitInspection.advance(&index,until:until)
        index.inspectionVersion = 1
        scan.referencedPaths = Array(Set(index.parts.compactMap { part -> String? in
            guard let t = part.trace, part.key.kind != "other", part.key.kind != "copy" else { return nil }
            return t.references != nil || t.git == "tracked" || t.git == "unknown" ? part.key.path : nil
        })).sorted()
        scan.residue = index
    }
}

/// Both ancestor directions, on paths normalized like Protection.overlaps.
struct PathExclusions {
    private let roots: Set<String>
    private var parents = Set<String>()

    private static func normalized(_ path: String) -> String {
        readablePath(path).lowercased().precomposedStringWithCanonicalMapping
    }

    init(_ paths: [String]) {
        roots = Set(paths.map(Self.normalized))
        for path in roots {
            var name = path[...]
            while let slash = name.lastIndex(of:"/"), parents.insert(String(name)).inserted {
                name = name[..<slash]
            }
        }
    }

    func matches(_ path: String) -> Bool {
        guard !roots.isEmpty else { return false }
        let name = Self.normalized(path)
        if parents.contains(name) { return true }
        var part = name[...]
        while let slash = part.lastIndex(of:"/") {
            if roots.contains(String(part)) { return true }
            part = part[..<slash]
        }
        return roots.contains("/")
    }
}
