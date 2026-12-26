import Foundation

struct ReviewQueue {
    struct Case {
        let id,generation,path,purpose,kind,origin,state,manifest,reason: String
        let at: Int
        let bytes: Int64?
        var binding: String { digest([id,generation,manifest,state,String(LegacyRunInspector.rule)]) }
        var preview: CleanupInbox.Output {
            .init(id:id,path:path,generation:generation,kind:kind,purpose:purpose,state:state,candidateID:nil,
                  privateBytes:nil,bytes:bytes,preview:!manifest.isEmpty)
        }
    }

    static func cases(_ db: AgentStore, id: String? = nil) throws -> [Case] {
        let values = try db.rows("""
          SELECT * FROM (
            SELECT id,generation,canonicalPath,purpose,kind,'registered',
              CASE WHEN replacedAt IS NOT NULL OR reviewState='obsolete' THEN 'changed' ELSE reviewState END,manifest,
              CASE WHEN replacedAt IS NOT NULL THEN 'generation_changed' ELSE reviewState END,lastSeen,registeredBytes
              FROM artifacts a WHERE reviewState IN ('pending','released','obsolete')
              AND NOT EXISTS (SELECT 1 FROM artifacts newer WHERE newer.canonicalPath=a.canonicalPath
                AND (newer.lastSeen,newer.rowid)>(a.lastSeen,a.rowid))
            UNION ALL
            SELECT caseID,generation,path,purpose,'legacy-test',origin,state,manifestDigest,reason,lastCheckedAt,allocatedBytes
              FROM review_cases c WHERE state<>'removed'
              AND (c.state<>'changed' OR NOT EXISTS (SELECT 1 FROM review_cases newer WHERE newer.pathKey=c.pathKey
                    AND (newer.state<>'changed' OR (newer.lastCheckedAt,newer.rowid)>(c.lastCheckedAt,c.rowid))))
              AND NOT EXISTS
              (SELECT 1 FROM artifacts a WHERE a.canonicalPath=c.path AND a.replacedAt IS NULL)
          ) WHERE (? IS NULL OR id=?) ORDER BY 10,1
          """,[id,id])
        return values.map { Case(id:$0[0],generation:$0[1],path:$0[2],purpose:$0[3],kind:$0[4],origin:$0[5],
                                 state:$0[6],manifest:$0[7],reason:$0[8],at:Int($0[9]) ?? 0,bytes:Int64($0[10])) }
    }

    static func report(_ db: AgentStore, _ a: AgentRequest, local: Bool = false) throws -> JSONObject {
        let rows = try cases(db,id:a.id).filter { a.id != nil || a.state == "all" || $0.state == (a.state ?? "pending") }
        if a.id != nil && rows.isEmpty { throw AgentError.invalid }
        let revision = digest([db.archiveID]+rows.map { $0.binding+String($0.at) })
        var data = try page(rows,request:a,binding:revision,token:LocalToken(db.secret)) { c in
            var item: JSONObject = ["caseID":c.id,"origin":c.origin,"state":c.state,"kind":c.kind,"checkedAt":c.at,
                "allocatedBytes":nullable(c.bytes),"reason":c.reason,"automaticSuggestion":false,"binding":c.binding]
            if (local || a.id != nil) && !privateAgentPath(c.path) {
                item["purpose"] = String(c.purpose.prefix(100))
                item["project"] = nullable(ProjectRoot(c.path)?.name)
                item["preview"] = c.state == "pending" && !c.manifest.isEmpty && !privateAgentPath(c.path)
                item["canReview"] = c.state == "pending" && !privateAgentPath(c.path) && !protectedMaterial(c.path)
                if local && !privateAgentPath(c.path) { item["path"] = c.path }
                let parts = try db.rows("SELECT role,count(*),sum(bytes) FROM review_parts WHERE caseID=? GROUP BY role ORDER BY role",[c.id])
                item["parts"] = parts.map { ["role":$0[0],"count":Int($0[1]) ?? 0,"bytes":Int64($0[2]) ?? 0] as JSONObject }
                let counted = checkedSum(parts.compactMap { Int64($0[2]) })
                item["partial"] = c.bytes == nil || c.origin == "legacy" && counted != c.bytes
                item["unclassifiedBytes"] = nullable(c.origin=="legacy" ? c.bytes.flatMap { total in counted.map { max(0,total-$0) } }:nil)
                if let info = try db.rows("SELECT firstSeen,lastSeen FROM artifacts WHERE id=?",[c.id]).first {
                    item["firstSeen"] = nullable(Int(info[0]))
                    item["lastSeen"] = nullable(Int(info[1]))
                }
            }
            return item
        }
        let first = rows.first
        data["revision"] = revision
        data["decision"] = Decision.make(first?.id ?? "reviews",first?.at,first?.state ?? "empty",first?.reason ?? "no_reviews",
            first == nil ? dm("Keine offenen Fälle."):dm("Eine Abnahme entfernt keine Dateien."),
            ["caseID":nullable(first?.id),"automaticSuggestion":false])
        return data
    }

    static func complete(_ db: AgentStore,id: String,binding: String,now: Int) throws {
        guard let c = try cases(db,id:id).first, c.binding == binding, c.state == "pending", !privateAgentPath(c.path), !protectedMaterial(c.path)
        else { throw AgentError.conflict }
        if c.origin == "registered" {
            try db.completeReview(id:id,generation:c.generation,now:now)
            guard try cases(db,id:id).first?.state == "released" else { throw AgentError.conflict }
            return
        }
        let until = Date().addingTimeInterval(6)
        let proof = try? LegacyRunInspector.verify(c.path,db:db,until:until)
        if proof == nil {
            guard let fresh = try? TreeManifest.read(c.path,kind:"legacy-test",deadline:until), fresh != c.manifest else {
                throw AgentError("missing_test_evidence",dm("Der Test lässt sich gerade nicht erneut belegen."),4)
            }
        }
        let valid = proof.map { digest([$0.stamp.generation,$0.hash,$0.head]) == c.generation && $0.hash == c.manifest } ?? false
        try db.transaction {
            guard try db.run("""
              UPDATE review_cases SET state=?,reason=?,lastCheckedAt=? WHERE caseID=? AND generation=? AND
              state='pending' AND manifestDigest=? AND ruleVersion=?
              """,[valid ? "released":"changed",valid ? "approved":"generation_changed",String(now),id,c.generation,
                   c.manifest,String(LegacyRunInspector.rule)]) == 1 else { throw AgentError.conflict }
            if valid {
                try db.run("INSERT INTO review_decisions VALUES(?,?,?,?,?,?,?)",
                    [id,c.generation,c.manifest,String(LegacyRunInspector.rule),"released",String(now),"app"])
            }
            try db.blockPlans(under:c.path)
            try db.run("UPDATE meta SET policyRevision=policyRevision+1")
        }
        if !valid { throw AgentError.conflict }
    }

    static func released(_ db: AgentStore, only: Set<String>?, deadline: Date) throws -> [String:String] {
        let rows = try db.rows("""
          SELECT c.path,c.manifestDigest,c.generation FROM review_cases c JOIN review_decisions d
          USING(caseID,generation,manifestDigest,ruleVersion) WHERE c.state='released' AND d.action='released'
          AND c.ruleVersion=? AND c.origin='legacy' AND d.source='app'
          """,[String(LegacyRunInspector.rule)])
        let held = try db.rows("SELECT canonicalPath FROM artifacts WHERE replacedAt IS NULL")
        var valid = [String:String]()
        for r in rows where only?.contains(r[0]) ?? true {
            guard Date() < deadline else { break }
            guard !held.contains(where:{ overlaps($0[0],r[0]) }),
                  let evidence = try? LegacyRunInspector.verify(r[0],db:db,until:deadline),
                  evidence.hash == r[1], digest([evidence.stamp.generation,evidence.hash,evidence.head]) == r[2] else { continue }
            valid[r[0]] = r[1]
        }
        return valid
    }
}
