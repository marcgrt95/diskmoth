import Foundation

extension AgentStore {
    static let sessionSchema = [
        """
        CREATE TABLE sessions(
            id TEXT PRIMARY KEY, requestID TEXT UNIQUE, requestDigest TEXT, client TEXT, taskKind TEXT,
            projectID TEXT, project TEXT, worktreeID TEXT, gitHead TEXT, state TEXT NOT NULL,
            startedAt INTEGER, heartbeatAt INTEGER, endedAt INTEGER, ownerDigest TEXT NOT NULL, revision INTEGER,
            pid INTEGER, processStart TEXT, quietAt INTEGER, quietUptime REAL, recheckAt INTEGER, registeredAt REAL)
        """,
        """
        CREATE TABLE session_roots(
            sessionID TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE,
            canonicalPath TEXT NOT NULL, device INTEGER, inode TEXT, scope TEXT)
        """,
        """
        CREATE TABLE runs(
            id TEXT PRIMARY KEY, sessionID TEXT UNIQUE REFERENCES sessions ON DELETE CASCADE, projectID TEXT,
            worktreeID TEXT, taskKind TEXT, variant TEXT, startedAt INTEGER, endedAt INTEGER, outcome TEXT,
            freeStart INTEGER, freeMinimum INTEGER, freeEnd INTEGER, observedPeak INTEGER, sampleCount INTEGER,
            maxGap INTEGER, overlap INTEGER DEFAULT 0, quality TEXT, sampledAt INTEGER, ioBytes TEXT,
            netAllocated INTEGER, sharedBytes INTEGER, blockers TEXT, summary TEXT)
        """,
        """
        CREATE TABLE run_roots(
            runID TEXT REFERENCES runs ON DELETE CASCADE, rootID TEXT, path TEXT, before INTEGER, after INTEGER,
            beforeState TEXT, afterState TEXT, attributedBytes INTEGER, source TEXT, identity TEXT,
            PRIMARY KEY(runID,rootID))
        """,
        """
        CREATE TABLE artifacts(
            id TEXT PRIMARY KEY, rootID TEXT, relativePath TEXT, device INTEGER, inode TEXT, birthTime TEXT,
            generation TEXT, kind TEXT, purpose TEXT, retain TEXT, reviewState TEXT, firstSeen INTEGER,
            lastSeen INTEGER, replacedAt INTEGER, decidedAt INTEGER, manifest TEXT, modified INTEGER,
            canonicalPath TEXT NOT NULL)
        """,
        """
        CREATE TABLE artifact_sources(
            artifactID TEXT REFERENCES artifacts ON DELETE CASCADE, sessionID TEXT REFERENCES sessions ON DELETE CASCADE,
            gitHead TEXT, runID TEXT REFERENCES runs ON DELETE CASCADE, evidenceKind TEXT, recordedAt INTEGER,
            confidence TEXT, kind TEXT, purpose TEXT, retain TEXT, PRIMARY KEY(artifactID,sessionID,evidenceKind))
        """,
        "CREATE UNIQUE INDEX current_generation ON artifacts(canonicalPath) WHERE replacedAt IS NULL",
        "CREATE INDEX source_session ON artifact_sources(sessionID)",
        "CREATE INDEX active_sessions ON sessions(endedAt,heartbeatAt)",
        "CREATE INDEX worktree_sessions ON sessions(worktreeID,startedAt)",
        "ALTER TABLE plans ADD COLUMN blocked INTEGER NOT NULL DEFAULT 0"
    ]

    func pruneSessions(now: Int) throws {
        // Keep the generation and retention decision even when old run statistics expire.
        // Never retire the last protection with its provenance.
        try run("""
            UPDATE artifacts SET retain='keep' WHERE kind='test-export' AND replacedAt IS NULL AND id IN (
              SELECT x.artifactID FROM artifact_sources x JOIN sessions s ON s.id=x.sessionID
              WHERE s.endedAt<? AND s.recheckAt IS NULL)
            """,[String(now-90*86400)])
        try run("DELETE FROM sessions WHERE endedAt<? AND recheckAt IS NULL AND id NOT IN (SELECT sessionID FROM reuse_leases WHERE state!='released')", [String(now - 90 * 86400)])
        try run("""
            DELETE FROM artifacts WHERE lastSeen<? AND reviewState NOT IN ('pending','held') AND retain NOT IN ('keep','unknown')
            AND NOT EXISTS (SELECT 1 FROM artifact_sources WHERE artifactID=artifacts.id)
            """, [String(now - 90 * 86400)])
    }

    /// Called within the same transaction that installs a new lock. An executing plan
    /// reserves its exact paths until the app has finished its filesystem operations.
    func blockPlans(under root: String) throws {
        // Active work always wins. A merge rechecks all session locks before every batch.
        let sql = """
            SELECT p.id,p.state,i.path FROM plans p JOIN plan_items i ON i.planID=p.id
            WHERE state IN ('prepared','queued','checking','awaitingConfirmation','executing')
            """
        for row in try rows(sql) where overlaps(root, row[2]) {
            if row[1] == "executing" { throw AgentError("path_busy",dm("DiskMoth bearbeitet diesen Ordner gerade."),4) }
            try run("UPDATE plans SET blocked=1,state=CASE WHEN state IN ('prepared','queued') THEN 'stale' ELSE state END WHERE id=?", [row[0]])
        }
    }
}

func sessionKey(_ key: String) -> Bool {
    !key.isEmpty && key.utf8.count <= 64 && key.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0)
    }
}

struct Workspace {
    let root: ProjectRoot
    let projectID: String
    let worktreeID: String
    let stamp: DirectoryStamp
    let head, common: String
    let repoInode: ino_t
    let fingerprint: String?

    static func git(_ path: String, _ args: [String], deadline: Date? = nil) -> String? {
        let seconds = min(5,deadline?.timeIntervalSinceNow ?? 5)
        guard seconds > 0, let result = execute("/usr/bin/git", ["--no-optional-locks","--no-replace-objects","-c","core.hooksPath=/dev/null","-c","core.fsmonitor=false","-C",path] + args,
            timeout:seconds, environment:["GIT_TERMINAL_PROMPT":"0","GIT_NO_LAZY_FETCH":"1","GIT_ALLOW_PROTOCOL":"",
                "GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1"]),
            result.status == 0 else { return nil }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    init(_ path: String, archiveID: String, deadline: Date? = nil) throws {
        let invalid = AgentError("invalid_root",dm("Direkten Git-Arbeitsordner im Projektbereich angeben."),2)
        var volume = stat()
        guard validAgentPath(path), let project = ProjectRoot(path), project.path == path,
              !privateAgentPath(path), !overlaps(path, Archive.physical(Archive.location())),
              Archive.testLocation == nil || Archive.permitsTestConfirmation(paths:[path]),
              let directory = DirectoryStamp.read(path), stat(scanRoot,&volume) == 0, directory.device == volume.st_dev,
              Self.git(path,["rev-parse","--show-toplevel"],deadline:deadline).map(readablePath) == path,
              let common = Self.git(path,["rev-parse","--path-format=absolute","--git-common-dir"],deadline:deadline),
              let repo = DirectoryStamp.read(readablePath(common)), repo.device == directory.device,
              let commit = Self.git(path,["rev-parse","--verify","HEAD"],deadline:deadline), [40,64].contains(commit.count),
              commit.allSatisfy(\.isHexDigit) else { throw invalid }
        root = project
        stamp = directory
        self.common = readablePath(common)
        repoInode = repo.inode
        fingerprint = SessionIdentity.fingerprint(path,common:self.common)
        projectID = "repo_" + digest([archiveID,String(repo.device),String(repo.inode)])
        worktreeID = "wt_" + digest([projectID,String(directory.device),String(directory.inode)])
        head = commit
    }
}

struct SessionRecord {
    let id, client, task, projectID, project, worktreeID, head, state, root, runID: String
    let started, heartbeat, revision: Int
    let ended, quietAt: Int?
    let quietUptime: Double?
    let pid: Int32
    let processStart, inode: String
    let device: dev_t

    // Historical rows outlive a folder selection. New sessions still require Workspace.init,
    // a configured root, a matching Git checkout and a fresh directory identity.
    private static func validRecordedRoot(_ path: String, project: String) -> Bool {
        if let root = ProjectRoot(path), root.path == path { return true }
        let prefix = ProjectRoot.home + "/Worktrees/"
        if path.hasPrefix(prefix), !privateAgentPath(path) {
            let parts = path.dropFirst(prefix.count).split(separator:"/")
            return (3...8).contains(parts.count) && parts.first.map(String.init) == project && !parts.contains { $0.hasPrefix(".") }
        }
        return !privateAgentPath(path) && (path as NSString).lastPathComponent == project &&
            (ProjectFolders.validParent(path) || ProjectFolders.validParent((path as NSString).deletingLastPathComponent))
    }

    init(_ row: [String]) throws {
        guard let start = Int(row[7]), let beat = Int(row[8]), let version = Int(row[10]),
              let pid = Int32(row[11]), let dev = dev_t(row[16]), validAgentPath(row[15]),
              Self.validRecordedRoot(row[15], project:row[4]) else { throw AgentError.store }
        id = row[0]; client = row[1]; task = row[2]; projectID = row[3]; project = row[4]
        worktreeID = row[5]; head = row[6]; started = start; heartbeat = beat; ended = Int(row[9])
        revision = version; self.pid = pid; processStart = row[12]; quietAt = Int(row[13])
        quietUptime = Double(row[14]); root = row[15]; device = dev; inode = row[17]
        state = row[18]; runID = row[19]
    }

    func status(_ now: Int) -> String {
        if ended == nil && (now < heartbeat || now - heartbeat >= 300 || !sameRoot()) { return "uncertain" }
        return state
    }

    func report(_ now: Int) -> JSONObject {
        ["revision":revision,"sessionID":id,"runID":runID,"projectID":projectID,"project":project,"worktreeID":worktreeID,
         "worktree":nullable(ProjectRoot(root)?.worktree),"client":client,"task":task,"state":status(now),
         "startedAt":started,"heartbeatAt":heartbeat,"endedAt":nullable(ended)]
    }

    func sameRoot() -> Bool {
        guard let stamp = DirectoryStamp.read(root) else { return false }
        return device == stamp.device && inode == String(stamp.inode)
    }
}

extension AgentStore {
    static let sessionQuery = """
        SELECT s.id,s.client,s.taskKind,s.projectID,s.project,s.worktreeID,s.gitHead,s.startedAt,
            s.heartbeatAt,s.endedAt,s.revision,s.pid,s.processStart,s.quietAt,s.quietUptime,
            t.canonicalPath,t.device,t.inode,s.state,r.id
        FROM sessions s JOIN session_roots t ON t.sessionID=s.id JOIN runs r ON r.sessionID=s.id
        """

    func session(_ id: String, proof: String? = nil) throws -> SessionRecord {
        guard let row = try rows(Self.sessionQuery + " WHERE s.id=?", [id]).first else {
            throw AgentError("session_missing",dm("Aufgabe nicht gefunden."))
        }
        if let proof {
            guard !proof.isEmpty, try scalar("SELECT ownerDigest FROM sessions WHERE id=?", [id]) == digest([archiveID,proof]) else {
                throw AgentError("not_owner",dm("Nur der ursprüngliche Client kann diese Aufgabe ändern."),4)
            }
        }
        return try SessionRecord(row)
    }
}

/// An MCP connection owns its own random proofs. CLI proofs use stdin and fd 3.
final class SessionChannel {
    private let connectionKey: String?
    private var client: String?
    var transport: String {
        if connectionKey != nil { return client.map { $0+" · MCP" } ?? "MCP" }
        if ProcessInfo.processInfo.environment["CODEX_THREAD_ID"] != nil { return "Codex · CLI" }
        if ProcessInfo.processInfo.environment["CLAUDECODE"] == "1" { return "Claude · CLI" }
        return "CLI"
    }
    // A client name is a display hint only. It never grants any authority.
    func identify(_ name: String) {
        let lower = name.lowercased()
        if lower.contains("codex") { client = "Codex" }
        else if lower.contains("claude") { client = "Claude" }
    }
    func analysisOwner(_ db: AgentStore) -> String {
        // CLI jobs belong to the launching shell, including its process birth time.
        let pid = getppid()
        return digest([db.archiveID,connectionKey ?? "cli-\(getuid())-\(pid)-\(SessionGuard.processStart(pid) ?? "unknown")"])
    }
    init(mcp: Bool = false) { connectionKey = mcp ? randomID("") + randomID("") : nil }

    func proof(_ id: String, start: Bool = false) throws -> String {
        if let key = connectionKey {
            return digest([key,id])
        }
        if start {
            let secret = randomID("") + randomID("")
            var fd = stat()
            guard fstat(3,&fd) == 0, fd.st_mode & S_IFMT == S_IFIFO,
                  Darwin.write(3,secret + "\n",65) == 65 else {
                throw AgentError("owner_fd_required",dm("Für den Start eine private Pipe auf Dateideskriptor 3 öffnen."),2)
            }
            return secret
        }
        var buffer = [CChar](repeating:0,count:66)
        guard isatty(STDIN_FILENO) == 0, fgets(&buffer,66,stdin) != nil, buffer[64] == 10,
              let secret = String(validatingUTF8:buffer)?.trimmingCharacters(in:.newlines), secret.utf8.count == 64,
              secret.allSatisfy(\.isHexDigit) else { throw AgentError("not_owner",dm("Besitznachweis über stdin erforderlich."),4) }
        return secret
    }
}

extension StorageService {
    func sessionOperation(_ op: Operation, _ args: AgentRequest, channel: SessionChannel) throws -> AgentResponse {
        let db = try AgentStore(archive.folder,write:op.writes)
        switch op {
        case .sessionStart:
            let proof = try channel.proof(args.requestID!,start:true)
            let session = try startSession(args,db:db,proof:proof,paths:[args.root!])
            var data = session.report(clock())
            data["load"] = HealthReport(folder:archive.folder,now:clock()).plan
            data["preflight"] = (try? jsonValue(beforeBuild(session,db:db))) ?? NSNull()
            return AgentResponse(data)
        case .sessions, .runs, .run, .summary:
            return try sessionReport(op,args,db:db)
        default:
            let id = args.session ?? args.id ?? ""
            let key = try db.scalar("SELECT requestID FROM sessions WHERE id=?", [id]) ?? ""
            let proof = try channel.proof(key)
            let s = try db.session(id,proof:proof)
            switch op {
            case .reuseAcquire,.reuseRelease,.reuseCapture:
                return try reuseOperation(op,args,s,db)
            case .sessionHeartbeat:
                try heartbeat(s,db:db)
                var report = try db.session(id).report(clock())
                report["load"] = HealthReport(folder:archive.folder,now:clock()).plan
                if let warnings = try? BuildBudget.warnings(db,free:capacityReading(),run:s.runID), !warnings.isEmpty {
                    report["budgetWarnings"] = try jsonValue(warnings)
                }
                return AgentResponse(report)
            case .sessionFinish:
                return try finishSession(s,db:db,outcome:args.outcome!)
            case .register:
                var input = args
                if args.path == nil && args.artifacts == nil {
                    var bytes = [UInt8](repeating:0,count:1_048_577)
                    let count = fread(&bytes,1,1_048_577,stdin)
                    guard count <= 1_048_576, ferror(stdin) == 0,
                          let batch = try? JSONSerialization.jsonObject(with:Data(bytes.prefix(count))) else { throw AgentError.invalid }
                    input = try ToolRegistry.validate(.register,["session":id,"artifacts":batch])
                }
                return try registerArtifacts(s,db:db,args:input)
            default: throw AgentError.invalid
            }
        }
    }

    func startSession(_ args: AgentRequest, db: AgentStore, proof: String, paths: [String]) throws -> SessionRecord {
        guard let client = args.client, ["codex","claude"].contains(client), let task = args.task,
              let request = args.requestID, sessionKey(task), sessionKey(request), sessionKey(args.variant ?? "unknown"),
              let root = args.root, validAgentPath(root), !proof.isEmpty else { throw AgentError.invalid }
        let workspace = try Workspace(readablePath(root),archiveID:db.archiveID)
        let roots = try RunMeasurement.roots(paths,under:workspace.root.path)
        let fingerprint = digest([try encoded(args)] + roots)
        let id = randomID("S_"), run = randomID("R_")
        let pid = getpid()
        let at = clock()
        let registeredAt = Date().timeIntervalSince1970
        let start = SessionGuard.processStart(pid)
        let saved = try db.transaction { () -> SessionRecord in
            if let row = try db.rows("SELECT id,requestDigest FROM sessions WHERE requestID=?", [request]).first {
                guard row[1] == fingerprint else { throw AgentError.requestConflict }
                return try db.session(row[0],proof:proof)
            }
            let parent = (workspace.root.path as NSString).deletingLastPathComponent
            if workspace.root.worktree == nil && !ProjectRoot.builtInParents.contains(parent) {
                guard try ProjectFolders.contains(root:workspace.root.path,db:db) else { throw AgentError.conflict }
            }
            try db.blockPlans(under:workspace.root.path)
            try db.run("""
                INSERT INTO sessions(id,requestID,requestDigest,client,taskKind,projectID,project,worktreeID,gitHead,
                    state,startedAt,heartbeatAt,ownerDigest,revision,pid,processStart,registeredAt)
                VALUES(?,?,?,?,?,?,?,?,?,'active',?,?,?,0,?,?,?)
                """,[id,request,fingerprint,client,task,workspace.projectID,workspace.root.name,workspace.worktreeID,
                     workspace.head,String(at),String(at),digest([db.archiveID,proof]),String(pid),start,String(registeredAt)])
            try SessionIdentity.save(workspace,id:id,db:db)
            try db.run("INSERT INTO session_roots VALUES(?,?,?,?,'worktree')",
                       [id,workspace.root.path,String(workspace.stamp.device),String(workspace.stamp.inode)])
            try db.run("""
                INSERT INTO runs(id,sessionID,projectID,worktreeID,taskKind,variant,startedAt,quality,sampleCount,maxGap)
                VALUES(?,?,?,?,?,?,?,'unknown',0,0)
                """,[run,id,workspace.projectID,workspace.worktreeID,task,args.variant ?? "unknown",String(at)])
            let others = try db.rows("""
                SELECT r.id,t.rootID,t.path FROM runs r JOIN run_roots t ON r.id=t.runID WHERE r.endedAt IS NULL
                """)
            if !others.isEmpty { try db.run("UPDATE runs SET overlap=1 WHERE endedAt IS NULL") }
            for path in roots {
                let key = digest([workspace.worktreeID,path])
                let shared = others.filter { overlaps($0[2],path) }
                for row in shared {
                    try db.run("UPDATE run_roots SET source='shared' WHERE runID=? AND rootID=?", [row[0],row[1]])
                }
                try db.run("INSERT INTO run_roots(runID,rootID,path,beforeState,source) VALUES(?,?,?,'partial',?)",
                           [run,key,path,shared.isEmpty ? "observed" : "shared"])
            }
            return try db.session(id)
        }
        guard saved.ended == nil else {
            throw AgentError("session_ended",dm("Diese Aufgabe ist beendet. Neue Anfrage-ID verwenden."),4)
        }
        guard saved.id == id else { return saved }
        try? db.signal()
        // The lock must exist before measurement. If the caller disappears, end
        // only this new session, never an idempotent retry or a newer revision.
        var started = false
        defer {
            if !started {
                let cleanup = StorageService(archive:archive,clock:clock,capacityReading:capacityReading)
                _ = try? cleanup.finishSession(saved,db:db,outcome:"abandoned")
            }
        }
        let measured = measureRun(roots)
        let free = capacityReading()
        guard !cancelled(), beginCommit() else { throw AgentError.timeout }
        try db.transaction {
            guard saved.sameRoot(), try db.session(id).revision == saved.revision else { throw AgentError.conflict }
            for (path,value) in measured {
                try db.run("UPDATE run_roots SET before=?,beforeState=?,identity=? WHERE runID=? AND path=?",
                           [value.bytes.map(String.init),value.state,value.identity,run,path])
            }
            try db.run("""
              UPDATE run_roots SET source='shared' WHERE runID IN (SELECT id FROM runs WHERE endedAt IS NULL)
                AND identity IS NOT NULL AND identity IN (
                SELECT identity FROM run_roots JOIN runs ON runs.id=runID
                WHERE endedAt IS NULL AND identity IS NOT NULL GROUP BY identity HAVING count(DISTINCT runID)>1)
              """)
            try db.checkpoint(at:clock(),values:measured)
            let bytes = free.map(String.init)
            try db.run("UPDATE runs SET freeStart=?,freeMinimum=?,sampleCount=?,sampledAt=?,bootOffset=? WHERE id=?",
                       [bytes,bytes,free == nil ? "0":"1",String(clock()),String(Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime),run])
        }
        if let plan = try? beforeBuild(saved,db:db,includeReuse:false,startFree:free) {
            _ = try? db.notice(plan,at:saved.started,runID:saved.runID)
            try? BuildBudget(plan,at:saved.started,threshold:archive.settings().growthLimit).save(db,run:saved.runID)
        }
        started = true
        return saved
    }

    func heartbeat(_ s: SessionRecord, db: AgentStore) throws {
        let at = clock()
        try db.transaction {
        guard s.ended == nil, at >= s.heartbeat, s.sameRoot(),
              try db.run("""
                UPDATE sessions SET heartbeatAt=?,state='active',revision=revision+1,quietAt=NULL,quietUptime=NULL
                WHERE id=? AND revision=? AND endedAt IS NULL
                """,[String(at),s.id,String(s.revision)]) == 1 else { throw AgentError.conflict }
        try db.run("""
          UPDATE reuse_leases SET state=CASE WHEN expiresAt<=? OR lastContactAt>? THEN 'uncertain' ELSE 'active' END,
            lastContactAt=?,expiresAt=?,revision=revision+1 WHERE sessionID=? AND state='active'
          """,[String(at),String(at),String(at),String(at+180),s.id])
        }
    }
}
