import Foundation

struct TraceObject: Codable {
    let path, object, generation: String
    let bytes: Int64
    let declared: Bool
    var stampOnly: Bool?
    static func validBatch(_ rows: [TraceObject], _ root: String) -> Bool {
        var check = SamplePathCheck()
        return rows.allSatisfy { o in
            o.bytes >= 0 && o.bytes <= 1<<55 && sessionKey(o.object) && sessionKey(o.generation)
                && check.allows(root + "/" + o.path)
        }
    }

    func valid(_ root: String) -> Bool {
        let absolute = root + "/" + path
        return bytes >= 0 && bytes <= 1<<55 && sessionKey(object) && sessionKey(generation)
            && validAgentPath(absolute) && !privateAgentPath(absolute) && !path.hasPrefix("/")
            && !path.split(separator:"/").contains("..") && !path.contains("/.git/")
    }
}

extension AgentStore {
    // Missing starts and partial samples cannot rule out a second writer.
    // Include old databases trimmed by maintenance without a schema migration.
    func sampledWindow(from: String, to: String) throws -> Bool {
        try scalar("""
            SELECT 1 FROM run_steps s WHERE s.endedAt>=CAST(? AS INTEGER)
              AND coalesce(s.startedAt,s.endedAt)<=CAST(? AS INTEGER)
              AND s.basis='hook' AND EXISTS (
                SELECT 1 FROM output_traces t WHERE t.stepID=s.stepID
                  AND t.change='firstObserved' AND t.evidence='observed' LIMIT 1 OFFSET 31)
            LIMIT 1
            """,[from,to]) != nil
    }

    func recordStep(_ e: HookDelivery, objects: [TraceObject], packet: Data? = nil, run id: String, late: Bool) throws {
        guard let tool = e.toolKey else { throw AgentError.invalid }
        let step = digest([id,tool]), at = String(e.occurredAt)
        let opening = e.phase == "step_begin"
        let old = try rows("SELECT startedAt,endedAt,coverage,task FROM run_steps WHERE stepID=?",[step]).first
        if old?[1].isEmpty == false || opening && old != nil { return }
        var unknown = late || e.partial || (old == nil && !opening) || old?[2] == "baseline_missing"
        if let old, (old[3] == "read") != (e.task == "read") { unknown = true }
        let initial = unknown ? "baseline_missing":"missing_end"
        try run("""
            INSERT OR IGNORE INTO run_steps(stepID,runID,toolKey,task,variant,platform,configuration,basis,startedAt,coverage,updatedAt)
            VALUES(?,?,?,?,?,?,?,'hook',?,?,?)
            """,[step,id,tool,e.task,e.variant,e.variant.hasPrefix("macos") ? "macos":nil,
                  e.variant.split(separator:"-").last.map(String.init),opening ? at:nil,initial,at])
        // A wide, authenticated sample already contains all identities, sizes and
        // paths. Keep one immutable packet instead of inserting and deleting
        // thousands of indexed rows. Both operations share the receipt transaction.
        // Inline events used to dirty thousands of SQLite index pages twice.
        // Persist only one authenticated baseline, including an absent focused target.
        if opening && ((packet != nil && objects.count >= 2000) || e.focus != nil || ((e.receiver == 54 || e.receiver == 56) && !objects.isEmpty) || (e.receiver == 53 && objects.count >= 32)) {
            let body = try packet.map { String(decoding:$0,as:UTF8.self) } ?? encoded(objects)
            guard body.utf8.count <= 1048576 else { throw AgentError.invalid }
            // Packed paths are already checked for uniqueness by HookObjects.
            try run("""
                CREATE TABLE IF NOT EXISTS hook_baselines(
                  stepID TEXT PRIMARY KEY REFERENCES run_steps(stepID) ON DELETE CASCADE,
                  checksum TEXT NOT NULL, packet TEXT NOT NULL)
                """)
            // A previous binary (or a missing packet) must not treat a
            // pre-existing file as newly created. Only verified packets lift this.
            try run("UPDATE run_steps SET coverage='baseline_missing' WHERE stepID=?",[step])
            // Bind the missing-baseline flag to the receipt. Older readers
            // reject this checksum and conservatively retain missing coverage.
            let parts = [step,e.root,body] + (e.focus.map { ["focus",$0] } ?? [])
            let checksum = digest(unknown ? ["partial"] + parts : parts)
            try run("INSERT INTO hook_baselines VALUES(?,?,?)",[step,checksum,body])
            return
        }
        let prior: [[String]]
        if opening {
            prior = []
        } else if try scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='hook_baselines'") != nil,
                  let row = try rows("SELECT checksum,packet FROM hook_baselines WHERE stepID=?",[step]).first {
            let parts = [step,e.root,row[1]] + (e.focus.map { ["focus",$0] } ?? [])
            let partial = row[1].utf8.count <= 1048576 && digest(["partial"] + parts) == row[0]
            if row[1].utf8.count <= 1048576, partial || digest(parts) == row[0],
               let saved = try? JSONDecoder().decode(HookObjects.self,from:Data(row[1].utf8)),
               saved.reference == nil, saved.wrappedValue.count <= 16384,
               TraceObject.validBatch(saved.wrappedValue,e.root) {
                prior = saved.wrappedValue.map { o in
                    [digest([archiveID,e.root + "/" + o.path]),o.object,o.generation,
                     o.stampOnly == true ? "" : String(o.bytes),o.path]
                }
                guard Set(prior.map { $0[0] }).count == prior.count else { throw AgentError.store }
                unknown = partial || late || e.partial || old == nil || ((old?[3] == "read") != (e.task == "read"))
            } else {
                unknown = true
                prior = []
            }
            try run("DELETE FROM hook_baselines WHERE stepID=?",[step])
        } else {
            if e.focus != nil { unknown = true }
            prior = try rows("SELECT pathKey,objectID,generation,beforeBytes,relativePath FROM output_traces WHERE stepID=?",[step])
        }
        var byPath = Dictionary(uniqueKeysWithValues:prior.map { ($0[0],$0) })
        let beforeIDs = Set(prior.map { $0[1] })
        let start = old?.first ?? at
        if !opening { try run("DELETE FROM output_traces WHERE stepID=?",[step]) }
        var exact = false, conflict = false, changed = false
        let paths = objects.map { digest([archiveID,e.root + "/" + $0.path]) }
        guard Set(paths).count == paths.count else { throw AgentError.invalid }
        let rootKey = digest([archiveID,e.root])
        let peersSQL = """
                SELECT t.stepID FROM output_traces t JOIN run_steps s ON s.stepID=t.stepID
                WHERE t.pathKey=? AND t.stepID<>? AND s.startedAt<=? AND coalesce(s.endedAt,CAST(? AS INTEGER))>=CAST(? AS INTEGER)
                  AND t.change<>'baseline'
                """
        let insertSQL = """
                INSERT INTO output_traces(stepID,pathKey,objectID,generation,rootKey,relativePath,beforeBytes,afterBytes,
                  relation,evidence,writerKey,firstAt,lastAt,conflict,change,updatedAt) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """
        // Check every path for known peers. Keep incomplete coverage if
        // a prior bounded sample may have dropped the matching path.
        let comparable = !opening && (!objects.isEmpty || !prior.isEmpty)
        let uncertainPeer = comparable ? try sampledWindow(from:start,to:at) : false
        var examples = 0
        func record(_ insert: ([String?]) throws -> [[String]],
                    _ findPeers: ([String?]) throws -> [[String]]) throws {
            func trace(_ path: String, _ key: String, _ object: String, _ generation: String, _ before: String?,
                       _ after: String?, _ change: String, _ declared: Bool) throws {
                let peers: [[String]] = try findPeers([key,step,at,at,start])
                let shared = !opening && !peers.isEmpty
                let relation = shared ? "conflicting":(unknown || uncertainPeer) ? "unknown":declared ? "exact":"time_only"
                if shared {
                    for peer in peers {
                        try run("UPDATE output_traces SET conflict='writers',relation='conflicting',revision=revision+1 WHERE stepID=? AND pathKey=?",[peer[0],key])
                        try run("UPDATE run_steps SET coverage='shared',revision=revision+1 WHERE stepID=?",[peer[0]])
                    }
                }
                conflict = conflict || shared
                exact = exact || relation == "exact"
                changed = true
                if !opening && change == "firstObserved" && !declared {
                    guard examples < 32 else { return }
                    examples += 1
                }
                _ = try insert([step,key,object,generation,rootKey,path,before,after,relation,
                          declared ? "declared":"observed",tool,start,at,shared ? "writers":nil,change,at])
            }
            for (index,o) in objects.enumerated() {
                let key = paths[index], previous = byPath.removeValue(forKey:key)
                if !opening && previous?[2] == o.generation && previous?[1] == o.object { continue }
                let change = opening ? "baseline":unknown ? "firstObserved":previous != nil ? "overwritten":
                              beforeIDs.contains(o.object) ? "moved":"created"
                let stampOnly = o.stampOnly == true
                let before = stampOnly ? nil:opening ? String(o.bytes):unknown ? nil:previous?[3] ?? "0"
                try trace(o.path,key,o.object,o.generation,before,opening || stampOnly ? nil:String(o.bytes),
                          !opening && stampOnly ? "directory_stamp":change,o.declared && !stampOnly)
            }
            if opening { return }
            // A link may now occupy a previously sampled path. Never infer a
            // removal from that absence. Other observed files remain comparable.
            if !unknown && (e.excludedLinks ?? 0) == 0 {
                for (_,r) in byPath where !r[3].isEmpty { try trace(r[4],r[0],r[1],r[2],r[3],"0","removed",false) }
            }
        }
        try withStatement(insertSQL) { insert in
            if opening { try record(insert) { _ in [] } }
            else { try withStatement(peersSQL) { try record(insert,$0) } }
        }
        if opening { return }
        let uncertainAbsence = (e.excludedLinks ?? 0) > 0 && byPath.values.contains { !$0[3].isEmpty }
        let coverage = conflict ? "shared":unknown ? "baseline_missing":uncertainPeer ? "partial":uncertainAbsence ? "partial":exact ? "exact":
            !changed && e.task == "read" ? "no_output":"unknown"
        try run("UPDATE run_steps SET endedAt=?,outcome=?,coverage=?,updatedAt=?,revision=revision+1 WHERE stepID=?",
                [at,e.outcome,coverage,at,step])
    }

    func outputCoverage(since: String = "0", through: String = String(Int.max), run id: String? = nil) throws -> JSONObject {
        let filter = id == nil ? "coalesce(endedAt,startedAt) BETWEEN CAST(? AS INTEGER) AND CAST(? AS INTEGER)":"runID=?"
        let rows = try rows("SELECT coverage,endedAt IS NULL,count(*) FROM run_steps WHERE basis='hook' AND "+filter+" GROUP BY 1,2",id.map { [$0] } ?? [since,through])
        var counts = ["expectedOutputs":0,"exact":0,"shared":0,"noOutput":0,"unknown":0,"missingEnd":0]
        for r in rows {
            let n = Int(r[2]) ?? 0
            if r[1] == "1" { counts["missingEnd",default:0] += n }
            else if r[0] == "no_output" { counts["noOutput",default:0] += n }
            else {
                counts["expectedOutputs",default:0] += n
                counts[["exact","shared"].contains(r[0]) ? r[0]:"unknown",default:0] += n
            }
        }
        return counts
    }

    func addEvidence(_ data: inout JSONObject, id: String, compact: Bool) throws {
        let rows = try rows("""
          SELECT s.stepID,s.task,s.variant,s.startedAt,s.endedAt,s.coverage,t.relation,t.evidence,
                 t.beforeBytes,t.afterBytes,t.change,t.pathKey,t.relativePath,s.outcome
          FROM run_steps s LEFT JOIN output_traces t ON s.stepID=t.stepID AND t.change<>'baseline'
          WHERE s.runID=? ORDER BY s.basis='hook' DESC,s.startedAt DESC,t.conflict DESC,t.relation,t.pathKey LIMIT 10
          """,[id])
        let items: [JSONObject] = rows.map { r in
            let delta = Int64(r[8]).flatMap { before in Int64(r[9]).map { $0-before } }
            var item: JSONObject = ["stepID":r[0],"task":r[1],"variant":r[2],"from":nullable(Int(r[3])),
                "to":nullable(Int(r[4])),"coverage":r[5],"relation":r[6].isEmpty ? "unknown":r[6],
                "evidence":r[7],"deltaAllocatedBytes":nullable(delta),"change":r[10],"pathKey":r[11],"outcome":r[13]]
            if !compact { item["relativePath"] = r[12] }
            return item
        }
        let coverage = try outputCoverage(run:id)
        data["steps"] = compact ? Array(items.prefix(1)):items
        data["outputCoverage"] = coverage
        data["missingEvidence"] = items.isEmpty ? ["step_missing"]:Array(Set(rows.map { $0[5] }.filter { !["no_output","exact"].contains($0) })).sorted()
        let window = try overlapReport(id)
        data["measurement"] = window
        let first = items.first
        var fields = window
        for key in ["stepID","relation","deltaAllocatedBytes"] { fields[key] = first?[key] ?? NSNull() }
        let code = first?["coverage"] as? String ?? "step_missing"
        let text = code == "shared" ? dm("Mehrere Schritte kommen als Schreiber infrage."):
            code == "exact" ? dm("Die Ausgabe passt zum angegebenen Ziel."):dm("Die Messung allein belegt keinen Verursacher.")
        let observed = first?["to"] as? Int ?? data["to"] as? Int ?? window["windowTo"] as? Int
        let parallel = (window["peers"] as? Int ?? 0) > 0
        let reason = parallel && first == nil ? "overlapping_runs":code
        data["decision"] = Decision.make(id,observed,parallel ? "shared":code == "exact" ? "observed":"partial",
            reason,parallel ? dm("Die Kapazitätsspitze gilt für die gesamte Gruppe."):text,fields,
            next:compact && observed != nil ? Decision.read(.run,["id":id]):nil)
    }
}

extension AgentStore {
    /// Explicit registrations retain their own purpose and generation. They can support
    /// attribution but never relax the artifact's pre-existing retention policy.
    func registrationTrace(_ session: SessionRecord, id: String, path: String, stamp: ArtifactStamp,
                           at: Int, bytes: Int64?, evidence: String, variant: String) throws {
        let step = digest([session.runID,"registration",id])
        let key = digest([archiveID,path])
        let time = String(at)
        let sameGeneration = try rows("""
          SELECT DISTINCT stepID FROM output_traces t JOIN run_steps s USING(stepID)
          WHERE artifactID=? AND s.runID<>? AND t.generation=?
          """,[id,session.runID,stamp.generation])
        let coverage = !sameGeneration.isEmpty ? "shared":evidence == "observed" ? "unknown":"exact"
        try run("""
          INSERT OR IGNORE INTO run_steps(stepID,runID,toolKey,task,variant,basis,startedAt,endedAt,outcome,coverage,updatedAt)
          VALUES(?,?,?,?,?,'registration',?,?,'unknown',?,?)
          """,[step,session.runID,step,session.task,variant,String(session.started),time,coverage,time])
        try run("""
          INSERT OR IGNORE INTO output_traces(stepID,pathKey,objectID,generation,rootKey,relativePath,beforeBytes,afterBytes,
            relation,evidence,firstAt,lastAt,artifactID,change,updatedAt) VALUES(?,?,?,?,?,?,NULL,?,?,?,?,?,?,?,?)
          """,[step,key,digest([String(stamp.device),stamp.inode,stamp.born]),stamp.generation,session.worktreeID,
               String(path.dropFirst(session.root.count+1)),bytes.map(String.init),coverage == "exact" ? "exact":"unknown",
               evidence,String(session.started),time,id,"registered",time])
        if !sameGeneration.isEmpty {
            try run("UPDATE output_traces SET conflict='writers',relation='conflicting',revision=revision+1 WHERE artifactID=?",[id])
            try run("UPDATE run_steps SET coverage='shared',revision=revision+1 WHERE stepID IN (SELECT stepID FROM output_traces WHERE artifactID=?)",[id])
        }
    }
}
