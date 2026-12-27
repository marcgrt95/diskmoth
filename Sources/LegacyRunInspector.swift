import Foundation
import ImageIO

/// Legacy evidence is opt-in by format. Never infer that a folder was produced by a
/// successful session. A complete test protocol and a tracked producer must agree.
enum LegacyRunInspector {
    static let rule = 1
    static let containers: Set<String> = ["review","reports","artifacts","test-results","builds","test-exports"]
    struct Part {
        let path, role, reason: String
        let bytes: Int64
    }
    struct Evidence {
        let stamp: ArtifactStamp
        let hash, head, purpose: String
        let parts: [Part]
        let bytes: Int64
    }

    static func root(_ path: String) -> ProjectRoot? {
        guard let project = ProjectRoot(path), validAgentPath(path), !privateAgentPath(path),
              isUnder(path,project.path), !overlaps(path,Archive.physical(Archive.location())) else { return nil }
        let parts = path.dropFirst(project.path.count+1).split(separator:"/").map(String.init)
        guard parts.count >= 2, parts.count <= 12, let i = parts.firstIndex(where:containers.contains),
              parts.count > i+1, !containers.contains(parts.last!),
              !parts.contains(where:{ $0.hasPrefix(".") || $0.lowercased().range(of:"backup|archive|sicherung|release|original|final|master",options:.regularExpression) != nil })
        else { return nil }
        return project
    }

    static func small(_ path: String, limit: Int) -> Data? {
        let fd = open_local_file(path)
        guard fd >= 0 else { return nil }
        let f = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        var s = stat()
        guard fstat(fd,&s) == 0, s.st_uid == getuid(), local_data(&s) != 0, s.st_nlink == 1,
              s.st_mode & S_IFMT == S_IFREG, s.st_size > 0, s.st_size <= limit,
              let data = try? f.read(upToCount:limit+1), data.count == s.st_size else { return nil }
        return data
    }

    // Accept only the flat, fully enumerated TAP subset we can verify locally.
    // Generic console output mixed with test markers is not a reproducible run.
    static func matches(_ text: String, producer: String, head: String, images: Set<String>) -> Bool {
        let lines = text.split(separator:"\n",omittingEmptySubsequences:false).map(String.init)
        guard lines.first == "TAP version 13", lines.last == "", lines.count >= 6,
              lines[1] == "# source: "+producer, lines[2] == "# commit: "+head else { return false }
        let plan = lines[lines.count-2]
        var count = 0, referenced = Set<String>()
        for line in lines.dropFirst(3).dropLast(2) {
            if line.hasPrefix("# screenshot: ") {
                let name = String(line.dropFirst(14))
                guard images.contains(name), referenced.insert(name).inserted else { return false }
            } else {
                count += 1
                guard line == "ok "+String(count) || line.hasPrefix("ok "+String(count)+" - ") else { return false }
            }
        }
        return count > 0 && plan == "1.."+String(count) && referenced == images
    }

    static func verify(_ path: String, db: AgentStore, until: Date) throws -> Evidence {
        let fail = AgentError("missing_test_evidence",dm("Testzweck, Quelle oder Inhalt ist nicht vollständig belegt."))
        guard Date() < until, let project = root(path), let stamp = ArtifactStamp.read(path), stamp.directory else { throw fail }
        let repo = project.path
        let ws = try Workspace(repo,archiveID:db.archiveID,deadline:until)
        func git(_ args: [String]) -> String? { Workspace.git(repo,args,deadline:until) }
        let relative = String(path.dropFirst(repo.count+1))
        guard git(["status","--porcelain","--untracked-files=normal","--",":(literal)"+relative]) == "",
              git(["ls-files","--",":(literal)"+relative]) == "",
              git(["check-ignore","--",relative]) == relative,
              let tracked = git(["ls-files","-z"]), !tracked.isEmpty,
              !tracked.contains("\u{fffd}") else { throw fail }
        guard tracked.hasSuffix("\0") else { throw fail }
        let names = tracked.split(separator:"\0").map(String.init)
        let sources = names.filter { ["swift","py","sh","gd","js","ts","mjs","rb"].contains(($0 as NSString).pathExtension) }
        guard !sources.isEmpty, sources.count <= 20, names.count <= 5000 else { throw fail }
        // Bound the tracked inputs before searching for references in configuration,
        // reports and sources. A read failure is not proof of absence.
        var budget = 2*mib
        for name in names {
            let file = repo+"/"+name
            var info = stat()
            guard Date() < until, validAgentPath(file), !privateAgentPath(file),
                  lstat(file,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  local_data(&info) != 0, info.st_size >= 0, info.st_size <= budget else { throw fail }
            budget -= info.st_size
        }
        guard let referenced = execute("/usr/bin/git",["--no-optional-locks","--no-replace-objects",
            "-c","core.hooksPath=/dev/null","-c","core.fsmonitor=false","-C",repo,
            "grep","-F","-q","--no-textconv","-e",relative,"--"],timeout:max(0.01,min(2,until.timeIntervalSinceNow)),
            environment:["GIT_TERMINAL_PROMPT":"0","GIT_NO_LAZY_FETCH":"1","GIT_ALLOW_PROTOCOL":"",
                         "GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1"]),
              referenced.status == 1 else { throw fail }
        var left = Int(2*mib), producers = [String]()
        for name in sources {
            let file = repo+"/"+name
            guard Date() < until, validAgentPath(file), !privateAgentPath(file),
                  let data = small(file,limit:left), let text = String(data:data,encoding:.utf8) else { throw fail }
            left -= data.count
            if text.contains(relative) || text.contains(path) { throw fail }
            if name.lowercased().contains("test") && (text.contains("TAP version 13") || text.contains("--tap")) {
                producers.append(name)
            }
        }
        guard producers.count == 1 else { throw fail }
        var records = [TreeManifest.Record]()
        let hash = try TreeManifest.read(path,kind:"legacy-test",deadline:until) { records.append($0) }
        guard records.count > 1, records.count <= 1001 else { throw fail }
        var parts = [Part](), images = Set<String>(), protocolText: String?, totalSize: Int64 = 0
        for file in records {
            guard Date() < until else { throw AgentError.timeout }
            guard file.depth > 0 else { continue }
            let name = file.name, full = path+"/"+name
            totalSize += max(0,file.info.st_size)
            guard file.depth == 1, !name.hasPrefix("."), file.info.st_mode & S_IFMT == S_IFREG,
                  totalSize <= 20*mib, let bytes = small(full,limit:Int(16*mib)) else { throw fail }
            if name == "test.log" || name == "results.tap" {
                guard protocolText == nil, bytes.count <= 512*1024,
                      let text = String(data:bytes,encoding:.utf8), text.hasPrefix("TAP version 13\n"),
                      text.contains("\nok "), text.range(of:#"(?m)^1\.\.[1-9]\d*\s*$"#,options:.regularExpression) != nil,
                      !text.contains("not ok "), !text.contains("Bail out!") else { throw fail }
                protocolText = text
            } else {
                guard name.range(of:#"^test-[a-zA-Z0-9_-]+\.png$"#,options:.regularExpression) != nil,
                      let source = CGImageSourceCreateWithData(bytes as CFData,nil),
                      CGImageSourceGetType(source) as String? == "public.png",
                      CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete else { throw fail }
                images.insert(name)
            }
            parts.append(Part(path:full,role:"review_evidence",reason:"tap_v1",bytes:file.info.st_blocks*512))
        }
        guard let log = protocolText else { throw fail }
        let fields = log.split(separator:"\n")
        guard fields.count >= 3, fields[2].hasPrefix("# commit: ") else { throw fail }
        let commit = String(fields[2].dropFirst(10))
        let producer = producers[0]
        guard commit.count == ws.head.count, commit.allSatisfy(\.isHexDigit),
              matches(log,producer:producer,head:commit,images:images),
              git(["merge-base","--is-ancestor",commit,ws.head]) != nil,
              git(["cat-file","-e",commit+":"+producer]) != nil,
              git(["diff","--quiet","--no-ext-diff","--no-textconv",commit,"--",":(literal)"+producer]) != nil,
              git(["status","--porcelain","--",":(literal)"+producer]) == "",
              let bytes = checkedSum(records.map { $0.info.st_blocks*512 }),
              ArtifactStamp.read(path)?.generation == stamp.generation,
              try TreeManifest.read(path,kind:"legacy-test",deadline:until) == hash else { throw fail }
        return Evidence(stamp:stamp,hash:hash,head:commit,purpose:producer,parts:parts,bytes:bytes)
    }

    static func discover(_ scan: Scan, db: AgentStore, now: Int) throws {
        let until = Date().addingTimeInterval(3)
        var roots = Set(scan.entries.filter { $0.kind=="dir" }.map(\.path))
        roots.formUnion(scan.residue?.parts.map(\.key.path) ?? [])
        var paths = Set<String>()
        for path in roots.sorted() {
            guard Date() < until, paths.count < 1500 else { break }
            guard path.split(separator:"/").contains(where:{ containers.contains(String($0)) }),
                  !privateAgentPath(path), !path.contains(".app/"), !path.hasSuffix(".app") else { continue }
            if root(path) != nil { paths.insert(path) }
            guard ProjectRoot(path) != nil, containers.contains((path as NSString).lastPathComponent),
                  DirectoryStamp.read(path) != nil, Date() < until,
                  let list = try? FileManager.default.contentsOfDirectory(atPath:path) else { continue }
            for name in list.sorted().prefix(500) where paths.count < 1500 && Date() < until {
                let run = path+"/"+name
                guard !run.hasSuffix(".app"), root(run) != nil, DirectoryStamp.read(run) != nil else { continue }
                paths.insert(run)
                // A report beside an independent test subtree must never grant the
                // parent a deletion rule. Verify each eligible child on its own.
                guard let children = try? FileManager.default.contentsOfDirectory(atPath:run) else { continue }
                for n in children.sorted().prefix(100) where paths.count < 1500 && Date() < until {
                    let child = run+"/"+n
                    if !child.hasSuffix(".app"), root(child) != nil, DirectoryStamp.read(child) != nil { paths.insert(child) }
                }
            }
        }
        let previous = try db.rows("SELECT path,coalesce(CAST(nextEvidence AS INTEGER),lastCheckedAt) FROM review_cases WHERE origin='legacy' ORDER BY lastCheckedAt")
        let dates = Dictionary(previous.map { ($0[0],Int($0[1]) ?? 0) },uniquingKeysWith:max)
        let registered = try db.rows("SELECT canonicalPath FROM artifacts WHERE replacedAt IS NULL").map { $0[0] }
        var checked = 0
        for path in paths.sorted(by:{ (dates[$0] ?? 0,$0) < (dates[$1] ?? 0,$1) }) {
            guard Date() < until && checked < 10 else { break }
            guard (dates[path] ?? 0) <= now, !registered.contains(where:{overlaps(path,$0)}), let stamp = ArtifactStamp.read(path), stamp.directory,
                  let project = root(path) else { continue }
            checked += 1
            let evidence = try? verify(path,db:db,until:until)
            let key = digest([db.archiveID,path]), hash = evidence?.hash ?? ""
            // A transient Git error, unreadable file or timeout cannot revoke an
            // existing review. Revalidation at selection time still fails closed.
            if evidence == nil, let prior = try db.rows("""
                SELECT caseID,manifestDigest FROM review_cases WHERE pathKey=? AND state IN ('pending','released')
                """,[key]).first {
                let current = try? TreeManifest.read(path,kind:"legacy-test",deadline:until)
                if current == nil || current == prior[1] {
                    try db.run("UPDATE review_cases SET nextEvidence=? WHERE caseID=?",[String(now+300),prior[0]])
                    continue
                }
            }
            guard Date() < until else { break }
            let generation = digest([stamp.generation,hash,evidence?.head ?? ""])
            let id = "l_"+digest([key,generation,String(rule)])
            var parts = evidence?.parts ?? []
            if evidence == nil, let list = try? FileManager.default.contentsOfDirectory(atPath:path) {
                for name in list.sorted().prefix(100) {
                    let child = path+"/"+name
                    let ext = (name as NSString).pathExtension.lowercased()
                    let role = protectedMaterial(child) || ["pdf","md","zip","tar","gz"].contains(ext) ? "deliverable":
                               ["node_modules",".gradle",".build"].contains(name) ? "managed":"unknown"
                    var info = stat()
                    let n = lstat(child,&info) == 0 && info.st_mode & S_IFMT == S_IFREG ? info.st_blocks*512:0
                    parts.append(Part(path:child,role:role,reason:role == "deliverable" ? "keep":"missing_test_evidence",bytes:n))
                }
            }
            let why = evidence != nil ? "needs_review":parts.contains(where:{ $0.role == "deliverable" }) ? "contains_original":"missing_test_evidence"
            try db.transaction {
                try db.run("UPDATE review_cases SET state='changed',reason='generation_changed' WHERE pathKey=? AND caseID<>? AND state NOT IN ('changed','removed')",[key,id])
                try db.run("""
                  INSERT INTO review_cases(caseID,rootKey,pathKey,generation,origin,manifestDigest,ruleVersion,state,reason,
                    allocatedBytes,lastCheckedAt,path,purpose) VALUES(?,?,?,?,'legacy',?,?,?,?,?,?,?,?)
                  ON CONFLICT(caseID) DO UPDATE SET nextEvidence=excluded.lastCheckedAt,
                    state=CASE WHEN review_cases.state='changed' THEN excluded.state ELSE review_cases.state END
                  """,[id,digest([db.archiveID,project.path]),key,generation,hash,String(rule),
                       evidence == nil ? "blocked":"pending",why,evidence.map { String($0.bytes) },String(now),path,evidence?.purpose ?? dm("Prüfausgabe")])
                let parent = (path as NSString).deletingLastPathComponent
                try db.run("""
                  UPDATE review_cases SET parentCaseID=(SELECT p.caseID FROM review_cases p WHERE p.path=?
                    AND p.state NOT IN ('changed','removed') ORDER BY p.lastCheckedAt DESC LIMIT 1) WHERE caseID=?
                  """,[parent,id])
                try db.run("DELETE FROM review_parts WHERE caseID=?",[id])
                for part in parts {
                    try db.run("INSERT INTO review_parts(caseID,relativeKey,role,bytes,reason) VALUES(?,?,?,?,?)",
                               [id,digest([key,part.path]),part.role,String(part.bytes),part.reason])
                }
            }
        }
    }
}
