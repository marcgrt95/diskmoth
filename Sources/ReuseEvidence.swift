import Foundation
import CryptoKit

/// Opt-in local Godot display exports. No project script is executed. All files (including
/// ignored assets) except repository metadata and isolated test results contribute.
enum ReuseEvidence {
    static func tree(_ root: String, inputs: Bool, deadline: Date) throws -> String {
        var remaining = inputs ? 512*mib:2048*mib, count = 0
        var rows = [String](), stamps = [(String,String)]()
        let invalid = AgentError("incomplete_inputs",dm("Eingaben oder Ausgabe nicht vollständig belegt."),4)
        func visit(_ path: String,_ relative: String,_ depth: Int) throws {
            guard depth<40, count<8192, Date()<deadline, let stamp = ArtifactStamp.read(path),
                  !privateAgentPath(path), !protectedMaterial(path) else { throw invalid }
            var st = stat()
            guard lstat(path,&st)==0, local_data(&st) != 0 else { throw invalid }
            count += 1
            if !relative.isEmpty { stamps.append((path,stamp.generation)) }
            if stamp.directory {
                let names = try FileManager.default.contentsOfDirectory(atPath:path).sorted()
                guard names.count <= 8192, Set(names.map{$0.lowercased()}).count == names.count else { throw invalid }
                if inputs && depth==0 {
                    guard names.contains("project.godot"), names.contains("export_presets.cfg") else { throw invalid }
                }
                for name in names {
                    if name==".DS_Store" { continue }
                    if inputs && depth==0 && [".git",".godot","review"].contains(name) { continue }
                    guard ![".git",".gitmodules",".env",".ssh",".secrets","node_modules","addons"].contains(name),
                          !inputs || !["sh","py","rb","js","gdextension","dylib","command"].contains((name as NSString).pathExtension.lowercased())
                    else { throw invalid }
                    try visit(path+"/"+name,relative+"/"+name,depth+1)
                }
                return
            }
            guard st.st_size >= 0, st.st_size <= remaining else { throw invalid }
            remaining -= st.st_size
            let fd = open_local_file(path)
            guard fd >= 0 else { throw invalid }
            defer { close(fd) }
            var now = stat()
            guard fstat(fd,&now)==0, now.st_ino==st.st_ino, now.st_dev==st.st_dev, local_data(&now) != 0 else { throw invalid }
            var hash = SHA256(), offset: Int64 = 0
            var data = Data(count:Int(mib))
            while offset < st.st_size {
                let size = Int(min(mib,st.st_size-offset))
                guard Date()<deadline, data.withUnsafeMutableBytes({ pread(fd,$0.baseAddress,size,offset) }) == size else { throw invalid }
                hash.update(data:data.prefix(size)); offset += Int64(size)
            }
            rows.append(digest([relative,String(st.st_mode),Data(hash.finalize()).base64EncodedString()]))
        }
        try visit(root,"",0)
        for (path,generation) in stamps {
            guard Date()<deadline, ArtifactStamp.read(path)?.generation == generation else { throw invalid }
        }
        guard !rows.isEmpty else { throw invalid }
        return digest(rows)
    }

    static func localTool(_ tool: String,deadline: Date) throws -> String {
        // Tests never read a real developer installation.
        if Archive.testLocation != nil { return tool }
        let url = URL(fileURLWithPath:"/Applications/Godot.app")
        let parts = tool.split(separator:"-")
        guard parts.count==3,parts[2].count>=12,
              let bundle = Bundle(url:url), bundle.bundleIdentifier=="org.godotengine.godot",
              let version = bundle.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String,
              version==String(parts[1]) || version.hasPrefix(String(parts[1])+".stable"),
              let path=bundle.executablePath,path.hasPrefix(url.path+"/Contents/MacOS/") else { throw AgentError.conflict }
        let fd = open_local_file(path)
        guard fd>=0 else { throw AgentError.conflict }
        defer { close(fd) }
        var a = stat(), b = stat()
        guard fstat(fd,&a)==0, a.st_size>0,a.st_size<=512*mib,local_data(&a) != 0 else { throw AgentError.conflict }
        var hash=SHA256(),data=Data(count:Int(mib)),offset:Int64=0
        while offset<a.st_size {
            let n = Int(min(a.st_size-offset,mib))
            guard Date()<deadline,data.withUnsafeMutableBytes({pread(fd,$0.baseAddress,n,offset)})==n else { throw AgentError.conflict }
            hash.update(data:data.prefix(n));offset+=Int64(n)
        }
        let full = hash.finalize().map { String(format:"%02x",$0) }.joined()
        guard full.hasPrefix(parts[2]),fstat(fd,&b)==0,FileObject.version(a)==FileObject.version(b) else { throw AgentError.conflict }
        return full
    }

    static func inputs(_ s: SessionRecord,_ db: AgentStore,variant: String,arch: String,tool: String) throws -> String {
        let until = Date().addingTimeInterval(5)
        guard s.task == "display", ["debug","test"].contains(variant), ["arm64","x86_64","universal"].contains(arch),
              tool.range(of:#"^godot-4\.[0-9]+(\.[0-9]+)?-[a-zA-Z0-9]{6,32}$"#,options:.regularExpression) != nil,
              s.sameRoot(), let workspace = try? Workspace(s.root,archiveID:db.archiveID,deadline:until), workspace.head == s.head,
              workspace.worktreeID == s.worktreeID, workspace.projectID == s.projectID,
              Workspace.git(s.root,["ls-files","--","review"],deadline:until) == "",
              Workspace.git(s.root,["ls-files","--unmerged"],deadline:until) == "" else { throw AgentError.conflict }
        let binary = try localTool(tool,deadline:until)
        let source = try tree(s.root,inputs:true,deadline:until)
        return digest(["display-v1",s.projectID,s.head,s.task,variant,"macOS",arch,tool,binary,source])
    }

    static func check(_ db: AgentStore,_ s: SessionRecord) -> Bool {
        guard let r = try? db.rows("SELECT variant,architecture,toolchain,inputDigest FROM build_inputs WHERE stepID=? AND complete=1",[s.runID]).first,
              let value = try? inputs(s,db,variant:r[0],arch:r[1],tool:r[2]) else { return false }
        return r[3] == value
    }

    static func verifyNext(_ db: AgentStore,now: Int) throws {
        guard let id = try db.scalar("""
            SELECT s.id FROM sessions s JOIN runs r ON r.sessionID=s.id JOIN build_inputs b ON b.stepID=r.id
            WHERE s.state='succeeded' AND s.endedAt IS NOT NULL AND b.complete=1 AND b.missingReason IS NULL
            ORDER BY s.endedAt LIMIT 1
            """) else { return }
        let s = try db.session(id)
        try finished(db,s,now:now)
        try db.run("UPDATE build_inputs SET missingReason=CASE WHEN EXISTS (SELECT 1 FROM reusable_outputs WHERE stepID=?) THEN 'indexed' ELSE 'unverified_output' END WHERE stepID=? AND complete=1",[s.runID,s.runID])
    }

    static func finished(_ db: AgentStore,_ s: SessionRecord,now: Int) throws {
        guard try db.scalar("SELECT 1 FROM build_inputs WHERE stepID=?",[s.runID]) != nil else { return }
        guard check(db,s) else {
            try db.run("UPDATE build_inputs SET complete=0,missingReason='inputs_changed' WHERE stepID=?",[s.runID])
            return
        }
        let until = Date().addingTimeInterval(8)
        let rows = try db.rows("""
          SELECT a.id,a.generation,a.canonicalPath,a.manifest FROM artifacts a JOIN artifact_sources x ON x.artifactID=a.id
          WHERE x.runID=? AND x.evidenceKind='verified' AND a.kind='test-export' AND a.purpose='display-v1'
          AND a.retain='until-review' AND a.replacedAt IS NULL LIMIT 2
          """,[s.runID])
        for r in rows {
            guard let hash = try? tree(r[2],inputs:false,deadline:until), ArtifactStamp.read(r[2])?.generation==r[1],
                  (try? ArtifactInspector.manifest(r[2],deadline:until,kind:"test-export")) == r[3] else { continue }
            try db.run("INSERT OR IGNORE INTO reusable_outputs(stepID,artifactID,generation,manifestDigest,contentDigest,verifiedAt,status) VALUES(?,?,?,?,?,?,'verified')",
                       [s.runID,r[0],r[1],r[3],hash,String(now)])
        }
    }

    struct Match {
        let id,generation,path,run: String
        let policy: Int
    }
    // A cached comparison is a dated observation. Only acquire may authorize use.
    static func cached(_ db: AgentStore,_ s: SessionRecord,now: Int) throws -> Match? {
        guard s.ended==nil,s.status(now)=="active",let row = try db.rows("""
          SELECT a.id,a.generation,a.canonicalPath,o.stepID,m.policy,m.rootGeneration,m.verifiedAt
          FROM verified_matches m JOIN artifacts a ON a.id=m.artifactID AND a.generation=m.generation
          JOIN reusable_outputs o ON o.artifactID=m.artifactID AND o.generation=m.generation
          WHERE m.stepID=? AND a.reviewState='released' AND a.replacedAt IS NULL AND o.status='verified'
            AND m.verifiedAt<=? AND (m.verifiedAt>=? OR EXISTS(SELECT 1 FROM reuse_leases l WHERE l.sessionID=?
              AND l.artifactID=a.id AND l.generation=a.generation AND l.state='active' AND l.expiresAt>?))
          """,[s.runID,String(now),String(now-180),s.id,String(now)]).first,
          let rev=Int(row[4]),try db.revision()==rev,ArtifactStamp.read(s.root)?.generation==row[5],
          ArtifactStamp.read(row[2])?.generation==row[1],try available(db,row[2],except:s.id) else { return nil }
        return Match(id:row[0],generation:row[1],path:row[2],run:row[3],policy:rev)
    }

    static func match(_ db: AgentStore,_ s: SessionRecord,now: Int,archive: Archive) throws -> Match? {
        guard s.status(now)=="active", s.ended==nil, check(db,s) else { return nil }
        let rows = try db.rows("""
          SELECT o.artifactID,o.generation,a.canonicalPath,o.stepID,o.contentDigest,o.manifestDigest
          FROM build_inputs i JOIN build_inputs j ON i.inputDigest=j.inputDigest
          JOIN reusable_outputs o ON j.stepID=o.stepID JOIN artifacts a ON a.id=o.artifactID
          JOIN runs r ON r.id=o.stepID JOIN sessions old ON r.sessionID=old.id
          WHERE i.stepID=? AND j.complete=1 AND i.complete=1 AND old.state='succeeded' AND old.recheckAt IS NULL
          AND a.replacedAt IS NULL AND a.reviewState='released' AND a.decidedAt IS NOT NULL AND a.generation=o.generation
          AND o.status='verified' AND a.manifest=o.manifestDigest AND a.kind='test-export' AND a.purpose='display-v1'
          AND (SELECT count(DISTINCT x.sessionID) FROM artifact_sources x WHERE x.artifactID=a.id)=1 ORDER BY o.verifiedAt DESC LIMIT 2
          """,[s.runID])
        guard !rows.isEmpty else { return nil }
        var policy = Protection.read(from:archive.folder,now:now)
        policy.locks = policy.locks?.filter { $0.code != "recent_build" && $0.code != "reuse_locked" && !($0.id==s.id && $0.code=="session_active") }
        let deadline = Date().addingTimeInterval(6)
        for r in rows {
            guard policy.decision(r[2],kind:"test-export",eligible:true).verdict=="candidate",
                  ArtifactStamp.read(r[2])?.generation==r[1],try available(db,r[2],except:s.id),
                  try ArtifactInspector.manifest(r[2],deadline:deadline,kind:"test-export")==r[5],
                  try tree(r[2],inputs:false,deadline:deadline)==r[4] else { continue }
            let users = Activity.capture(under:[r[2]],deadline:deadline)
            guard users.openFilesRead, users.processListRead, users.users(of:r[2]).isEmpty else { continue }
            return Match(id:r[0],generation:r[1],path:r[2],run:r[3],policy:policy.policyRevision)
        }
        return nil
    }
    static func available(_ db: AgentStore,_ path: String,except: String) throws -> Bool {
        try db.guardClaims([path],includeLeases:false)
        if try db.scalar("SELECT 1 FROM reuse_leases WHERE path=? AND state='uncertain'",[path]) != nil { return false }
        let paths = try db.rows("SELECT path FROM plan_claims UNION SELECT canonicalPath FROM session_roots t JOIN sessions s ON s.id=t.sessionID WHERE s.endedAt IS NULL AND s.id<>?",[except])
        return !paths.contains { overlaps(path,$0[0]) }
    }
}

extension StorageService {
    func reuseOperation(_ op: Operation,_ a: AgentRequest,_ s: SessionRecord,_ db: AgentStore) throws -> AgentResponse {
        let now = clock()
        guard let request = a.requestID, let revision = a.revision else { throw AgentError.invalid }
        let key = digest([s.id,request]), fingerprint = digest([op.rawValue,try encoded(a)])
        func replay() throws -> AgentResponse? {
            guard let row = try db.rows("SELECT fingerprint,response FROM reuse_requests WHERE id=?",[key]).first else { return nil }
            guard row[0]==fingerprint, let data = try JSONSerialization.jsonObject(with:Data(row[1].utf8)) as? JSONObject else { throw AgentError.conflict }
            return AgentResponse(data)
        }
        if let result = try replay() { return result }
        guard revision == s.revision, s.ended==nil, op == .reuseRelease || (s.status(now)=="active" && s.sameRoot()) else { throw AgentError.conflict }
        let match = op == .reuseAcquire ? try ReuseEvidence.match(db,s,now:now,archive:archive):nil
        var input: String?
        let variant = try db.scalar("SELECT variant FROM runs WHERE id=?",[s.runID]) ?? "unknown"
        if op == .reuseCapture, let arch = a.architecture, let tool = a.toolchain {
            input = try? ReuseEvidence.inputs(s,db,variant:variant,arch:arch,tool:tool)
        }
        guard op != .reuseAcquire || (clock()-now<30 && s.status(clock())=="active") else { throw AgentError.conflict }
        guard beginCommit() else { throw AgentError.timeout }
        let reply = try db.transaction {
            if let result = try replay() { return result }
            guard try db.run("UPDATE sessions SET revision=revision+1 WHERE id=? AND revision=? AND endedAt IS NULL",[s.id,String(revision)])==1 else { throw AgentError.conflict }
            var data: JSONObject = ["revision":revision+1,"sessionID":s.id]
            if op == .reuseCapture {
                guard try db.scalar("SELECT 1 FROM artifact_sources WHERE sessionID=?",[s.id])==nil,
                      try db.scalar("SELECT 1 FROM build_inputs WHERE stepID=?",[s.runID])==nil else { throw AgentError.conflict }
                try db.run("INSERT INTO build_inputs VALUES(?,?,?,?,?,'macOS',?,?,?,?,?,?,?, ?,?)",
                    [s.runID,s.projectID,s.worktreeID,s.task,variant,input == nil ? nil:a.architecture,input == nil ? nil:a.toolchain,digest([variant]),input,nil,input,
                     input==nil ? "0":"1",input==nil ? "incomplete_inputs":nil,String(now)])
                data["state"] = input==nil ? "incomplete_inputs":"captured"
            } else if op == .reuseAcquire {
                guard let m = match, m.id==a.artifact,m.generation==a.generation,
                      try db.revision()==m.policy,ArtifactStamp.read(m.path)?.generation==m.generation,try ReuseEvidence.available(db,m.path,except:s.id),
                      try db.scalar("SELECT 1 FROM reuse_leases WHERE sessionID=? AND artifactID=? AND generation=? AND state!='released'",[s.id,m.id,m.generation])==nil else { throw AgentError.conflict }
                let lease = randomID("lease_")
                try db.run("INSERT INTO reuse_leases(sessionID,artifactID,generation,leaseID,path,acquiredAt,lastContactAt,expiresAt,state,revision) VALUES(?,?,?,?,?,?,?,?,'active',1)",[s.id,m.id,m.generation,lease,m.path,String(now),String(now),String(now+180)])
                try db.run("UPDATE reusable_outputs SET lastUsedAt=? WHERE artifactID=? AND generation=?",[String(now),m.id,m.generation])
                data["leaseID"] = lease; data["expiresAt"] = now+180; data["state"] = "active"
                data["path"] = m.path
            } else {
                guard let lease = a.lease, try db.run("UPDATE reuse_leases SET state='released',revision=revision+1,lastContactAt=? WHERE leaseID=? AND sessionID=? AND state IN ('active','uncertain')",[String(now),lease,s.id])==1 else { throw AgentError.conflict }
                data["state"] = "released"
            }
            try db.run("INSERT INTO reuse_requests VALUES(?,?,?,?)",[key,fingerprint,String(decoding:try jsonBytes(data),as:UTF8.self),String(now)])
            return AgentResponse(data)
        }
        if op == .reuseCapture,input != nil,
           let artifact = try? ReuseEvidence.match(db,s,now:clock(),archive:archive),
           let root = ArtifactStamp.read(s.root) {
            try db.run("INSERT OR REPLACE INTO verified_matches VALUES(?,?,?,?,?,?)",[s.runID,artifact.id,artifact.generation,String(clock()),String(artifact.policy),root.generation])
            if let plan = try? beforeBuild(s,db:db,includeReuse:false,startFree:capacityReading()) {
                _ = try? db.notice(plan,at:clock(),artifact:artifact.id,runID:s.runID)
            }
        }
        try? db.signal()
        return reply
    }
}
