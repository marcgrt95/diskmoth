import Foundation

struct SearchArea: Codable {
    let areaID, path, kind, fingerprint, reason: String
    let bytes: Int64
    var files = 0
    var coverage = "measured"
    var candidateID: String?
    var projectID: String?
    var project: String? { ProjectRoot(path)?.name }
    var blocked: Bool { ["kept","protected","deferred","in_use","session_uncertain","access_denied","provider_unavailable"].contains(reason) }
    var trigger: String {
        switch reason {
        case "needs_review": return "user_review"
        case "in_use","session_uncertain": return "session_end"
        case "kept","deferred": return "policy_change"
        case "access_denied","provider_unavailable": return "access_change"
        default: return "inventory_change"
        }
    }
}

struct SearchHistory {
    struct Check {
        let fingerprint, result, trigger: String
        let at: Int
    }
    var previous = [String:Check]()
    var shown = Set<String>()
    init(_ db: AgentStore, proposalsOnly: Bool = false) throws {
        if !proposalsOnly {
            shown = Set(try db.rows("SELECT areaID,generation FROM search_exposure WHERE shownCount>0").map { $0[0]+$0[1] })
        }
        let filter = proposalsOnly ? "AND outcome IN ('removed','nothing_recoverable','kept','deferred','check_failed')" : ""
        for r in try db.rows("""
            SELECT areaID,fingerprint,outcome,nextTrigger,checkedAt FROM search_checks
            WHERE rowid IN (SELECT max(rowid) FROM search_checks GROUP BY areaID) \(filter)
            """) {
            previous[r[0]] = Check(fingerprint:r[1],result:r[2],trigger:r[3],at:Int(r[4]) ?? 0)
        }
    }

    func unseen(_ a: SearchArea) -> Bool {
        !a.blocked && previous[a.areaID]?.fingerprint != a.fingerprint
    }

    static func docker(_ report: String?) -> (state: String, fingerprint: String?) {
        guard let report, !report.isEmpty else { return ("provider_unavailable",nil) }
        let rows = report.components(separatedBy:" · ").sorted()
        let amounts = rows.compactMap { row -> String? in
            let parts = row.components(separatedBy:dm(", davon freigebbar "))
            guard parts.count == 2, !parts[0].isEmpty,
                  let value = parts.last, value.range(of:#"^\d+(?:\.\d+)?\s*[kMGTPE]?B(?:\s+\(\d+%\))?$"#,options:.regularExpression) != nil
            else { return nil }
            return value
        }
        guard amounts.count == rows.count else { return ("provider_unavailable",nil) }
        let none = amounts.allSatisfy { $0.range(of:#"^0(?:\.0+)?\s*[kMGTPE]?B"#,options:.regularExpression) != nil }
        return (none ? "nothing_recoverable":"needs_review",digest(rows))
    }

    func suggest(_ c: AgentCandidate, db: AgentStore, now: Int) -> Bool {
        suggest(c.member,kind:c.kind,db:db,now:now)
    }

    func suggest(_ member: Member, kind: String, db: AgentStore, now: Int) -> Bool {
        guard let last = previous[Self.key(db,member.path,kind)],
              last.fingerprint == Self.signature(member,kind:kind,reason:"candidate") else { return true }
        if ["removed","nothing_recoverable","kept","deferred"].contains(last.result) { return false }
        return last.result != "check_failed" || now >= last.at+300
    }

    static func include(_ measure: Measure, history: SearchHistory?, db: AgentStore?) -> Bool {
        guard let db, let history else { return true }
        return measure.members.isEmpty || measure.members.contains { member in
            let id = key(db,member.path,measure.kind)
            let reason = member.providerState ?? "needs_review"
            guard !["provider_unavailable","nothing_recoverable"].contains(reason),
                  !privateAgentPath(member.path), member.verdict != "geschützt" else { return false }
            let fingerprint = signature(member,kind:measure.kind,reason:reason)
            return !history.shown.contains(id+fingerprint)
        }
    }
    static func key(_ db: AgentStore,_ path: String,_ kind: String) -> String {
        "a_"+digest([db.archiveID,readablePath(path).precomposedStringWithCanonicalMapping,kind])
    }
    static func signature(_ member: Member,kind: String,reason: String) -> String {
        let source = member.providerFingerprint ?? member.manifest ??
            member.stamp.flatMap { try? encoded($0) } ?? String(member.bytes/mib)
        return digest([String(Advice.version),kind,source,member.verdict,reason] + (member.policy?.reasonCodes.sorted() ?? []))
    }

    static func projectMap(_ db: AgentStore) throws -> [String:String] {
        let rows = try db.rows("""
          SELECT t.canonicalPath,s.projectID FROM sessions s JOIN session_roots t ON t.sessionID=s.id
          ORDER BY s.startedAt DESC,s.id
          """)
        return Dictionary(rows.map { ($0[0],$0[1]) },uniquingKeysWith:{a,_ in a})
    }

    static func projectID(_ path: String, _ map: [String:String], _ db: AgentStore) -> String? {
        guard let root = ProjectRoot(path) else { return nil }
        return map[root.path] ?? "root_"+digest([db.archiveID,root.path])
    }

    /// A goal stores project IDs and root aliases. Every list that belongs to it asks here.
    static func excluded(_ path: String,_ projects: Set<String>,_ map: [String:String],_ db: AgentStore) -> Bool {
        guard !projects.isEmpty, let root = ProjectRoot(path) else { return false }
        return projects.contains("root_"+digest([db.archiveID,root.path])) || map[root.path].map(projects.contains) == true
    }

    static func areas(_ view: StorageView, db: AgentStore) throws -> [SearchArea] {
        guard let scan = view.scan else { return [] }
        let candidates = Dictionary(view.candidates().map { ($0.path,$0) },uniquingKeysWith:{a,_ in a})
        var found = [String:SearchArea]()
        let advice = view.advice
        for group in (advice?.measures ?? []) + (advice?.protected ?? []) {
            for member in group.members {
                let c = candidates[member.path]
                let kind = c?.kind ?? group.kind
                let locked = member.policy?.reasonCodes.first { ["keep","pending_review","retained","deferred","session_active","session_uncertain"].contains($0) }
                let reason: String
                if let c { reason = c.option.automaticSuggestion ? "candidate":"manual" }
                else if let codes = member.policy?.reasonCodes,
                        view.protection.ownerCanReview(member.path,codes:codes,scan:scan) { reason = "needs_review" }
                else if locked == "pending_review" { reason = "needs_review" }
                else if let locked { reason = ["keep","retained"].contains(locked) ? "kept":locked == "session_active" ? "in_use":locked }
                else if member.verdict == "geschützt" || privateAgentPath(member.path) { reason = "protected" }
                else if group.kind.lowercased().contains("docker") {
                    reason = member.providerState ?? "provider_unavailable"
                } else { reason = "needs_review" }
                let id = key(db,member.path,kind)
                if found[id] != nil { continue }
                found[id] = SearchArea(areaID:id,path:member.path,kind:kind,fingerprint:signature(c?.member ?? member,kind:kind,reason:reason),
                    reason:reason,bytes:member.bytes,coverage:reason == "provider_unavailable" ? "unknown":"measured",candidateID:c?.id)
            }
        }
        let indexed = Set(found.values.map(\.path))
        let residue = scan.residue ?? view.archive.residue(for:scan)
        for part in residue?.parts ?? [] where !indexed.contains(part.key.path) {
            let path = part.key.path
            let kind = part.key.kind
            let id = key(db,path,kind)
            let protected = privateAgentPath(path) || view.protection.reason(for:path) != nil
            let reason = protected ? "protected":"no_rule"
            let mark = digest([String(Advice.version),String(part.signature ?? 0),String(part.newest),String(part.bytes),
                               String(part.files),String(part.linked),reason])
            found[id] = SearchArea(areaID:id,path:path,kind:kind,fingerprint:mark,reason:reason,
                bytes:part.bytes,files:part.files,coverage:part.unknownTime || part.linked ? "partial":"measured")
        }
        // Subtract only the nearest indexed child. Subtracting grandchildren a second time
        // would hide large unclassified parts of an otherwise known directory.
        var sizes = [String:Int64](), child = [String:Int64]()
        for a in found.values { sizes[a.path] = max(sizes[a.path] ?? 0,a.bytes) }
        for item in scan.entries where item.kind == "dir" && item.bytes >= 100*mib {
            sizes[item.path] = item.bytes
        }
        for (path,bytes) in sizes {
            var owner = (path as NSString).deletingLastPathComponent
            while owner.count > 1 {
                if sizes[owner] != nil {
                    child[owner] = checkedSum([child[owner] ?? 0,bytes]) ?? Int64.max
                    break
                }
                owner = (owner as NSString).deletingLastPathComponent
            }
        }
        let known = Set(found.values.map(\.path))
        for (path,n) in sizes where !known.contains(path) && n > (child[path] ?? 0) {
            let bytes = n - (child[path] ?? 0)
            guard bytes >= 100*mib else { continue }
            let kind = ProjectRoot(path) != nil ? "project":path.contains("/Downloads/") || path.hasSuffix("/Downloads") ? "download":
                ["/.gradle/","/.npm/","/.cache/","/Developer/","/Homebrew/"].contains(where:path.contains) ? "tool":
                path.contains("/tmp/") ? "temporary":path.contains("/Library/") || path.hasSuffix(".app") ? "app":"unknown"
            let id = key(db,path,kind)
            let reason = privateAgentPath(path) || view.protection.reason(for:path) != nil ? "protected":"no_rule"
            found[id] = SearchArea(areaID:id,path:path,kind:kind,fingerprint:digest([kind,String(bytes),reason,String(Advice.version)]),
                reason:reason,bytes:bytes,coverage:scan.incomplete || scan.deniedCount > 0 ? "partial":"measured")
        }
        for denial in scan.denied {
            let id = key(db,denial.path,"access")
            found[id] = SearchArea(areaID:id,path:denial.path,kind:"access",fingerprint:digest([id,denial.reason]),
                reason:denial.isSkipped ? "protected":"access_denied",bytes:0,coverage:"unknown")
        }
        // Private roots never get durable, individually addressable IDs. Even the
        // aggregate deliberately carries no byte count, path or change signal.
        let hidden = found.values.filter { $0.reason == "protected" || $0.reason == "kept" || privateAgentPath($0.path) }
        if !hidden.isEmpty {
            for a in hidden { found.removeValue(forKey:a.areaID) }
            let id = key(db,"/","private")
            found[id] = SearchArea(areaID:id,path:"/",kind:"private",fingerprint:id,
                reason:"protected",bytes:0,coverage:"unknown")
        }
        // An access denial can itself identify a protected location. Report a
        // single gap without the number, identity or size of the hidden paths.
        let gaps = found.values.filter { $0.reason == "access_denied" }
        if !gaps.isEmpty {
            for a in gaps { found.removeValue(forKey:a.areaID) }
            let id = key(db,"/","access")
            found[id] = SearchArea(areaID:id,path:"/",kind:"access",fingerprint:id,
                reason:"access_denied",bytes:0,coverage:"unknown")
        }
        let keys = try projectMap(db)
        return found.values.map { entry -> SearchArea in
            var a = entry
            a.projectID = projectID(entry.path,keys,db)
            return a
        }.sorted { $0.bytes == $1.bytes ? $0.areaID < $1.areaID:$0.bytes > $1.bytes }
    }

    func report(_ v: StorageView, db: AgentStore, request a: AgentRequest) throws -> JSONObject {
        let areas = try Self.areas(v,db:db)
        let token = LocalToken(db.secret)
        if let id = a.id {
            let log = try db.rows("SELECT checkedAt,outcome,reason,nextTrigger,allocatedBytes FROM search_checks WHERE areaID=? ORDER BY checkedAt DESC,rowid DESC",[id])
            guard !log.isEmpty || areas.contains(where:{ $0.areaID == id }) else { throw AgentError.invalid }
            var detail = try page(log,request:a,binding:digest(log.flatMap { $0 }+[db.archiveID]),token:token) { r in
                ["checkedAt":nullable(Int(r[0])),"outcome":r[1],"reason":r[2],"nextTrigger":r[3],"allocatedBytes":nullable(Int64(r[4]))]
            }
            detail["decision"] = Decision.make(id,Int(log.first?.first ?? ""),"history",log.first?[1] ?? "unseen",dm("Bisherige Prüfungen dieses Bereichs."),["areaID":id,"changedSinceCheck":areas.first(where:{ $0.areaID == id })?.fingerprint != previous[id]?.fingerprint])
            return detail
        }
        let rows = areas.filter { row in
            let last = previous[row.areaID]
            switch a.focus ?? "all" {
            case "unseen": return row.reason != "nothing_recoverable" && unseen(row)
            case "changed": return row.reason != "nothing_recoverable" && row.kind != "private" && last != nil && last?.fingerprint != row.fingerprint
            case "blocked": return row.blocked
            default: return true
            }
        }
        let binding = digest([v.snapshot]+rows.map { $0.areaID+String(previous[$0.areaID]?.at ?? 0)+$0.fingerprint })
        var report = try page(rows,request:a,binding:binding,token:token) { row in
            let last = previous[row.areaID], changed = last != nil && last?.fingerprint != row.fingerprint
            return ["areaID":row.areaID,"kind":row.kind,"project":nullable(row.blocked ? nil:row.project),
                    "projectID":nullable(row.blocked ? nil:row.projectID),"coverage":row.coverage,"lastCheckedAt":nullable(last?.at),"changedSinceCheck":changed,
                    "allocatedBytes":row.coverage == "unknown" ? NSNull() as Any:row.bytes,"nextTrigger":row.trigger,
                    "reason":changed || last == nil ? row.reason:last!.result,"reasonCode":changed || last == nil ? row.reason:last!.result]
        }
        let first = rows.first
        report["decision"] = Decision.make("areas",v.scan?.at,rows.isEmpty ? "exhausted":"available",
            first?.reason ?? "no_new_areas",rows.isEmpty ? dm("Keine neuen Bereiche."):dm("Bereiche nach belegtem Platz."),
            ["areaID":nullable(first?.areaID),"changedSinceCheck":first.map { previous[$0.areaID] != nil && previous[$0.areaID]?.fingerprint != $0.fingerprint } ?? false,
             "blocked":areas.filter(\.blocked).count])
        return report
    }
}

extension AgentStore {
    func recordArea(_ a: SearchArea, scan: Int, at: Int, policy: Int, outcome: String, own: Int64?, source: String) throws {
        guard a.kind != "private", !privateAgentPath(a.path) else { return }
        let time = String(at), fingerprint = a.fingerprint
        try run("""
          INSERT INTO search_areas(areaID,rootKey,kind,latestScan,allocatedBytes,knownFiles,coverage,currentFingerprint,active,projectID,retryAt,lastCompleteAt)
          VALUES(?,?,?,?,?,?,?,?,1,?,?,?) ON CONFLICT(areaID) DO UPDATE SET latestScan=excluded.latestScan,
          allocatedBytes=excluded.allocatedBytes,knownFiles=excluded.knownFiles,coverage=excluded.coverage,
          currentFingerprint=excluded.currentFingerprint,projectID=excluded.projectID,retryAt=excluded.retryAt,
          lastCompleteAt=coalesce(excluded.lastCompleteAt,search_areas.lastCompleteAt)
          """,[a.areaID,digest([archiveID,a.path]),a.kind,String(scan),String(a.bytes),String(a.files),a.coverage,fingerprint,
               a.projectID,a.reason=="provider_unavailable" || a.kind=="docker" ? String(at+86400):nil,a.coverage=="measured" ? time:nil])
        try run("""
          INSERT OR REPLACE INTO search_checks(areaID,subjectKey,generation,fingerprint,ruleVersion,policyRevision,checkedAt,
          outcome,reason,allocatedBytes,privateBytes,examinedBy,nextTrigger) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
          """,[a.areaID,a.areaID,fingerprint,fingerprint,String(Advice.version),String(policy),time,outcome,a.reason,
               String(a.bytes),own.map(String.init),source,a.trigger])
    }
}
