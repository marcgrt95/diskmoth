import Foundation

struct ArtifactInput: Codable {
    let path, kind, purpose, retain: String

    static let kinds = ["test-export","import-cache","package-cache","test-log","screenshot",
                        "test-audio","test-video","release-build","review-evidence","final-asset","source","unknown"]
    static let retention = ["temporary","until-finish","until-review","unknown","keep"]

    var effective: String {
        if ["source","final-asset","release-build","test-video"].contains(kind) || protectedMaterial(path) { return "keep" }
        if kind == "screenshot" && ["temporary","until-finish"].contains(retain) { return "until-review" }
        if kind == "unknown" && retain != "keep" { return "unknown" }
        return retain
    }
}

struct ArtifactStamp {
    let device: dev_t
    let inode, born, generation: String
    let modified: Int
    let created: Double
    let directory: Bool

    static func read(_ path: String) -> ArtifactStamp? {
        var info = stat(), volume = stat()
        guard validAgentPath(path), isUnder(path,readablePath(scanRoot)),
              lstat(path,&info) == 0, info.st_uid == getuid(),
              stat(scanRoot,&volume) == 0, info.st_dev == volume.st_dev,
              info.st_mode & S_IFMT == S_IFDIR || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1),
              let resolved = realpath(path,nil) else { return nil }
        defer { Darwin.free(resolved) }
        guard readablePath(String(cString:resolved)) == path else { return nil }
        let birth = "\(info.st_birthtimespec.tv_sec).\(info.st_birthtimespec.tv_nsec)"
        let generation = digest([String(info.st_dev),String(info.st_ino),birth,String(info.st_mode),String(info.st_size),
            String(info.st_ctimespec.tv_sec),String(info.st_ctimespec.tv_nsec),
            String(info.st_mtimespec.tv_sec),String(info.st_mtimespec.tv_nsec)])
        return ArtifactStamp(device:info.st_dev,inode:String(info.st_ino),born:birth,generation:generation,
                             modified:info.st_mtimespec.tv_sec,created:Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9,
                             directory:info.st_mode & S_IFMT == S_IFDIR)
    }
}

struct ReviewItem: Codable {
    let id, generation, path, purpose, kind: String
    let at: Int
    let replaced: Bool
}

extension AgentStore {
    func pendingReviews() throws -> [ReviewItem] {
        try rows("""
            SELECT id,generation,canonicalPath,purpose,kind,lastSeen,replacedAt FROM artifacts
            WHERE reviewState='pending' ORDER BY lastSeen,id LIMIT 100
            """).map { row in
            ReviewItem(id:row[0],generation:row[1],path:row[2],purpose:row[3],kind:row[4],at:Int(row[5]) ?? 0,
                       replaced:!row[6].isEmpty || ArtifactStamp.read(row[2])?.generation != row[1])
        }
    }

    /// The app alone calls this. Completing one generation cannot authorize another.
    func completeReview(id: String, generation: String, now: Int) throws {
        guard let row = try rows("SELECT canonicalPath,manifest,replacedAt FROM artifacts WHERE id=? AND generation=? AND reviewState='pending'",
                                 [id,generation]).first else { throw AgentError.conflict }
        let current = ArtifactStamp.read(row[0])?.generation == generation && row[2].isEmpty
        let valid = current && (row[1].isEmpty || (try? ArtifactInspector.manifest(row[0])) == row[1])
        try transaction {
            guard try run("""
                UPDATE artifacts SET reviewState=?,decidedAt=?,replacedAt=CASE WHEN ?='1' THEN replacedAt ELSE coalesce(replacedAt,?) END
                WHERE id=? AND generation=? AND reviewState='pending'
                """,[valid ? "released":"obsolete",String(now),valid ? "1":"0",String(now),id,generation]) == 1 else {
                throw AgentError.conflict
            }
            try blockPlans(under:row[0])
            try run("UPDATE meta SET policyRevision=policyRevision+1")
        }
    }
}

extension StorageService {
    func registerArtifacts(_ session: SessionRecord, db: AgentStore, args: AgentRequest,
                           observedOnly: Bool = false) throws -> AgentResponse {
        let inputs: [ArtifactInput]
        if let batch = args.artifacts { inputs = batch }
        else if let path = args.path, let kind = args.kind, let purpose = args.purpose, let retain = args.retain {
            inputs = [ArtifactInput(path:path,kind:kind,purpose:purpose,retain:retain)]
        } else { throw AgentError.invalid }
        guard session.ended == nil, session.sameRoot(), (1...100).contains(inputs.count),
              Set(inputs.map { readablePath($0.path) }).count == inputs.count else { throw AgentError.invalid }
        let deadline = Date().addingTimeInterval(30)
        let at = clock()
        guard let started = try db.scalar("SELECT registeredAt FROM sessions WHERE id=?", [session.id]).flatMap(Double.init)
        else { throw AgentError.store }
        // Validate the entire batch before opening the short write transaction.
        let checked = try inputs.map { input -> (String,ArtifactStamp,String?,Bool,Int64?,String) in
            let path = readablePath(input.path)
            guard !cancelled(), Date() < deadline else { throw AgentError.timeout }
            guard path != session.root, isUnder(path,session.root), ArtifactInput.kinds.contains(input.kind),
                  ArtifactInput.retention.contains(input.retain), sessionKey(input.purpose),
                  let stamp = ArtifactStamp.read(path), stamp.device == session.device else { throw AgentError.invalid }
            if input.purpose == "reproducible-v1" {
                guard !observedOnly, input.retain == "until-finish",
                      ["test-export","package-cache","import-cache"].contains(input.kind) else { throw AgentError.invalid }
            }
            if input.purpose == "synthetic-tiff-v1" {
                guard !observedOnly, input.kind == "review-evidence", input.retain == "until-finish",
                      ProjectReview.synthetic(path,since:started) else { throw AgentError.invalid }
            }
            let manifest = stamp.directory && !privateAgentPath(path)
                ? try? ArtifactInspector.manifest(path,deadline:deadline) : nil
            let verified = manifest != nil && stamp.created >= started &&
                (try? ArtifactInspector.manifest(path,deadline:deadline,kind:input.kind,since:started)) == manifest
            var total: Int64 = 0
            var complete = verified
            if verified {
                let current = try? TreeManifest.read(path,kind:"review-run",deadline:deadline) { item in
                    let blocks = item.info.st_blocks
                    if blocks < 0 || blocks > (Int64.max-total)/512 { complete = false }
                    else { total += blocks*512 }
                }
                complete = complete && current == manifest
            }
            // A broad review label cannot bypass screenshot or build retention.
            // Only inspect direct names in an already validated review directory.
            var retention = input.effective
            if manifest != nil, ["test-export","review-evidence"].contains(input.kind) {
                let names = try FileManager.default.contentsOfDirectory(atPath:path)
                if names.contains(where:{ $0.hasSuffix(".app") && (input.kind != "test-export" || BuildShelf.permanent($0)) }) {
                    retention = "keep"
                } else if names.contains(where:{ $0.hasSuffix(".png") }), ["temporary","until-finish"].contains(retention) {
                    retention = "until-review"
                }
            }
            return (path,stamp,manifest,verified,complete ? total:nil,retention)
        }
        let variant = try db.scalar("SELECT variant FROM runs WHERE id=?",[session.runID]) ?? "unknown"
        let ids = try db.transaction { () -> [String] in
            guard try db.session(session.id).revision == session.revision, session.sameRoot() else { throw AgentError.conflict }
            return try zip(inputs,checked).map { input, record in
                let (path,stamp,manifest,verified,bytes,retention) = record
                guard ArtifactStamp.read(path)?.generation == stamp.generation else { throw AgentError.conflict }
                let previous = try db.rows("""
                    SELECT id,generation,retain,reviewState,kind,manifest FROM artifacts
                    WHERE canonicalPath=? AND replacedAt IS NULL
                    """,[path]).first
                let same = previous?[1] == stamp.generation && (previous?[5] ?? "") == (manifest ?? "")
                let id = same ? previous![0] : randomID("A_")
                let old = same ? previous![2] : "temporary"
                let priority = ArtifactInput.retention
                guard let oldIndex = priority.firstIndex(of:old), let index = priority.firstIndex(of:retention) else {
                    throw AgentError.store
                }
                let release = input.kind == "test-export" && BuildShelf.permanent(variant,session.task,input.purpose,(path as NSString).lastPathComponent)
                let retain = release ? "keep" : priority[max(oldIndex,index)]
                let pending = input.retain == "until-review" || retention == "until-review" || input.kind == "test-video" || (same && previous?[3] == "pending")
                let state = pending ? "pending" : retain == "temporary" ? "released" :
                    (same && previous?[3] == "released" && index < oldIndex ? "released":"held")
                if !same {
                    try db.run("UPDATE artifacts SET replacedAt=? WHERE canonicalPath=? AND replacedAt IS NULL",[String(at),path])
                    try db.run("""
                        INSERT INTO artifacts(id,rootID,relativePath,device,inode,birthTime,generation,kind,purpose,retain,
                            reviewState,firstSeen,lastSeen,manifest,modified,canonicalPath)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                        """,[id,session.worktreeID,String(path.dropFirst(session.root.count+1)),String(stamp.device),
                             stamp.inode,stamp.born,stamp.generation,input.kind,input.purpose,retain,state,String(at),String(at),
                             manifest,String(stamp.modified),path])
                } else {
                    try db.run("""
                        UPDATE artifacts SET retain=?,reviewState=?,lastSeen=?,decidedAt=CASE WHEN ?='pending' THEN NULL ELSE decidedAt END
                        WHERE id=?
                        """,[retain,state,String(at),state,id])
                }
                let evidence = observedOnly || stamp.created < started ? "observed":"declared"
                try db.run("""
                    INSERT INTO artifact_sources VALUES(?,?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(artifactID,sessionID,evidenceKind) DO UPDATE SET recordedAt=excluded.recordedAt
                    """,[id,session.id,session.head,session.runID,evidence,String(at),"low",input.kind,input.purpose,input.retain])
                if verified && !observedOnly {
                    if let bytes { try db.run("UPDATE artifacts SET registeredBytes=coalesce(registeredBytes,?) WHERE id=?",[String(bytes),id]) }
                    try db.run("INSERT OR IGNORE INTO artifact_sources VALUES(?,?,?,?,?,?,?,?,?,?)",
                               [id,session.id,session.head,session.runID,"verified",String(at),"technical",input.kind,input.purpose,input.retain])
                }
                try db.registrationTrace(session,id:id,path:path,stamp:stamp,at:at,bytes:bytes,
                    evidence:verified && !observedOnly ? "verified":evidence,variant:variant)
                return id
            }
        }
        try? db.signal()
        return AgentResponse(["sessionID":session.id,"count":ids.count,"artifactIDs":ids])
    }

    func provenance(_ path: String, db: AgentStore, now: Int) throws -> JSONObject? {
        guard let a = try db.rows("""
            SELECT id,generation,kind,purpose,retain,reviewState,firstSeen,lastSeen,modified,manifest,replacedAt
            FROM artifacts WHERE canonicalPath=? ORDER BY replacedAt IS NULL DESC,lastSeen DESC LIMIT 1
            """,[path]).first else { return nil }
        let stamp = ArtifactStamp.read(path)
        let matches = stamp?.generation == a[1] && a[10].isEmpty &&
            (a[9].isEmpty || (try? ArtifactInspector.manifest(path)) == a[9])
        let sources = try db.rows("""
            SELECT s.id,s.client,x.runID,x.evidenceKind,x.recordedAt,x.confidence,x.kind,x.purpose,x.retain
            FROM artifact_sources x JOIN sessions s ON x.sessionID=s.id WHERE x.artifactID=?
            ORDER BY x.recordedAt DESC,s.id,x.evidenceKind
            """,[a[0]])
        let items: [JSONObject] = sources.prefix(10).map {
            ["sessionID":$0[0],"client":$0[1],"runID":$0[2],"evidence":$0[3],"recordedAt":nullable(Int($0[4])),
             "confidence":$0[5],"kind":$0[6],"purpose":$0[7],"retain":$0[8]]
        }
        let contradictory = Set(sources.map { [$0[6],$0[8]] }).count > 1
        return ["artifactID":a[0],"current":matches,"kind":a[2],"purpose":a[3],"retain":a[4],"reviewState":a[5],
                "ageSeconds":nullable(Int(a[6]).map { max(0,now-$0) }),"lastModified":nullable(stamp?.modified),
                "lastSeen":nullable(Int(a[7])),"sources":items,"moreSources":max(0,sources.count-items.count),
                "shared":Set(sources.map { $0[0] }).count > 1,"conflict":contradictory || !matches,
                "next":matches ? (a[5] == "pending" ? "review_in_app":"check") : "register_new_generation"]
    }
}
