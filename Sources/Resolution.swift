import Foundation

struct Resolution {
    let id, container, mode, state, snapshot, focus, reason: String
    let baseline, target: Int64
    let revision, expires, at: Int
    let check: Int?
    let job: String?
    let filters: AgentRequest
    static var volume: String? {
        try? URL(fileURLWithPath:scanRoot).resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString
    }
    static let missing = AgentError("measurement_missing",dm("Es fehlt eine aktuelle Messung des Speicherplatzes."),3)
    static let conflict = AgentError("revision_conflict",dm("Der Auftrag hat sich geändert. Prüfe den aktuellen Stand."),4)
    static let changed = AgentError("container_changed",dm("Die Messung gehört zu einem anderen Volume."),4)

    static func balance(target: Int64, free: Int64?, checked: Int64) -> (missing: Int64?, remaining: Int64?) {
        guard let free, free >= 0 else { return (nil,nil) }
        let missing = max(0,target-free)
        return (missing,max(0,missing-checked))
    }

    struct Option {
        var id, path: String
        var bytes: Int64
        var rank: Int
    }
    // Preserve the order established by CleanupPlan. Trim excess and use an exact
    // subset for short equal-priority runs. Use bounded exchanges for longer lists.
    static func select(_ options: [Option], need: Int64) -> [Option] {
        guard need > 0 else { return [] }
        var eligible = [Option]()
        for x in options where x.bytes > 0 && !eligible.contains(where:{ overlaps($0.path,x.path) }) {
            eligible.append(x)
            if eligible.count == 500 { break }
        }
        var chosen = [Option](), sum: Int64 = 0
        for rank in Set(eligible.map(\.rank)).sorted(by:>) where sum < need && chosen.count < 100 {
            let group = eligible.filter { $0.rank == rank }
            var part = [Option]()
            let rest = need-sum
            var total: Int64 = 0
            let limit = 100-chosen.count
            for x in group where part.count < limit && total < rest {
                guard let next = checkedSum([total,x.bytes]) else { continue }
                total = next
                part.append(x)
            }
            if total >= rest && group.count <= 14 {
                for mask in 1..<(1<<group.count) where mask.nonzeroBitCount <= part.count {
                    let pick = group.indices.filter { (mask & (1<<$0)) != 0 }.map { group[$0] }
                    guard let n = checkedSum(pick.map(\.bytes)), n >= rest else { continue }
                    if pick.count < part.count || n < total { part = pick; total = n }
                }
            } else if total >= rest {
                for i in part.indices.reversed() where total-part[i].bytes >= rest { total -= part.remove(at:i).bytes }
                for i in part.indices {
                    let others = total-part[i].bytes
                    if let x = group.first(where:{ $0.bytes >= rest-others && $0.bytes < part[i].bytes && !part.containsID($0.id) }) {
                        part[i] = x
                        total = others+x.bytes
                    }
                }
            }
            guard let next = checkedSum([sum,total]) else { break }
            chosen += part
            sum = next
        }
        return chosen
    }
}

private extension Array where Element == Resolution.Option {
    func containsID(_ id: String) -> Bool { contains { $0.id == id } }
}

extension AgentStore {
    func target(_ id: String) throws -> Resolution {
        guard let r = try rows("""
          SELECT containerID,mode,state,snapshot,focus,reason,baselineFree,targetFree,revision,expiresAt,measuredAt,nextCheckAt,exclusions,currentJob
          FROM resolutions WHERE id=?
          """,[id]).first, let base = Int64(r[6]), let target = Int64(r[7]), let revision = Int(r[8]),
              let expires = Int(r[9]), let at = Int(r[10]), base >= 0, target > 0 else {
            throw AgentError("resolution_missing",dm("Auftrag nicht gefunden."),3)
        }
        return Resolution(id:id,container:r[0],mode:r[1],state:r[2],snapshot:r[3],focus:r[4],reason:r[5],
                          baseline:base,target:target,revision:revision,expires:expires,at:at,check:Int(r[11]),job:r[13].isEmpty ? nil:r[13],
                          filters:try decoded(AgentRequest.self,r[12]))
    }

    @discardableResult func validTarget(_ id: String,revision: Int,now: Int) throws -> Resolution {
        let z = try target(id)
        guard z.revision == revision else { throw Resolution.conflict }
        guard z.container == Resolution.volume else { throw Resolution.changed }
        guard !["expired","closed","reached"].contains(z.state), z.expires > now else { throw Resolution.conflict }
        if let until = z.check, now < until { throw AgentError("not_before",dm("Nächste Prüfung ab \(until)."),4,nextCheckAt:until,jobID:z.job) }
        guard !["executing","measuring"].contains(z.state) else { throw Resolution.conflict }
        return z
    }

    func closeResolution(_ id: String, revision: Int, now: Int) throws {
        try transaction {
            guard try scalar("""
              SELECT 1 FROM resolution_plans r JOIN plans p ON p.id=r.planID WHERE resolutionID=?
              AND p.state IN ('checking','awaitingConfirmation','executing','settling')
              """,[id]) == nil else { throw Resolution.conflict }
            guard try run("UPDATE resolutions SET state='closed',revision=revision+1 WHERE id=? AND revision=?",
                          [id,String(revision)]) == 1 else { throw Resolution.conflict }
            try run("UPDATE plans SET state='cancelled',revision=revision+1 WHERE id IN (SELECT planID FROM resolution_plans WHERE resolutionID=?) AND state IN ('prepared','queued')",[id])
            try releaseClaims()
        }
    }

    func resolutionList(_ a: AgentRequest, now: Int) throws -> JSONObject {
        let rows = try rows("""
          SELECT id,revision,state,baselineFree,targetFree,mode,expiresAt FROM resolutions ORDER BY createdAt DESC,id
          """).map { r -> [String] in
            var result = r
            if (Int(r[6]) ?? 0) <= now && !["closed","reached","executing","measuring"].contains(r[2]) { result[2] = "expired" }
            return result
        }.filter { r in
            switch a.state ?? "open" {
            case "open": return !["expired","closed","reached"].contains(r[2])
            case "all": return true
            default: return r[2] == a.state
            }
        }
        var data = try page(rows,request:a,binding:digest([archiveID]+rows.flatMap { $0 }),token:LocalToken(secret)) { r in
            ["resolutionID":r[0],"revision":nullable(Int(r[1])),"state":r[2],"baselineFreeBytes":nullable(Int64(r[3])),
             "targetFreeBytes":nullable(Int64(r[4])),"mode":r[5]]
        }
        data["decision"] = Decision.make("resolutions",nil,rows.isEmpty ? "empty":"available","targets",
            rows.isEmpty ? dm("Kein offenes Speicherziel."):dm("Gespeicherte Speicherziele."),["count":rows.count],
            next:rows.first.flatMap { Decision.read(.resolution,["id":$0[0]]) })
        return data
    }

    /// The goal stays out of reach. Name the largest gain that measurements support and the
    /// event after which another look pays off. Allocated sizes are never offered as a gain.
    private func bestNext(_ package: MergePackage?,_ stacks: StackOffer?,pending: [[String]],manual: [JSONObject]) -> JSONObject? {
        var steps = [JSONObject]()
        for (code,held) in package?.waiting ?? [] where held.bytes > 0 {
            let names = held.projects.sorted(), trigger = MergeGate.trigger(code) ?? "inventory_change"
            let place = names.count == 1 ? names[0]:dm("\(names.count) Projekten")
            let when = ["session_end":dm("Sobald die Aufgaben beendet sind,"),"process_end":dm("Sobald kein Programm die Dateien nutzt,"),
                        "all_released":dm("Sobald Aufgaben und Programme fertig sind,"),"next_merge":dm("Im nächsten Durchlauf"),
                        "quiet_period":dm("Nach 15 Minuten ohne Änderung"),"user_review":dm("Nach der Abnahme")][trigger] ?? dm("Nach der nächsten Messung")
            steps.append(["step":"merge","bytes":held.bytes,"basis":"private_blocks","trigger":trigger,"projects":Array(names.prefix(3)),
                "until":nullable(held.until),"summary":dm("\(when) kannst du schätzungsweise \(format(held.bytes)) sparen, indem du gleiche Dateien in \(place) zusammenlegst. Alle Dateien bleiben erhalten.")])
        }
        if let later = stacks?.later {
            let place = later.projects.isEmpty ? dm("den Stapeln"):later.projects.count == 1 ? later.projects[0]:dm("\(later.projects.count) Projekten")
            steps.append(["step":"stack","bytes":later.bytes,"basis":"private_blocks","trigger":"session_end","projects":Array(later.projects.prefix(3)),
                "summary":dm("\(format(later.bytes)) belegen ältere Pakete in \(place). Du kannst sie jetzt vormerken. DiskMoth löscht sie, wenn die Aufgaben beendet sind.")])
        }
        if let first = manual.first, let bytes = first["privateBytes"] as? Int64 {
            steps.append(["step":"manual","bytes":bytes,"basis":"private_estimate","trigger":"user_choice","candidateId":first["candidateId"] ?? "",
                "summary":dm("Wenn du einen weiteren Ordner von Hand auswählst, kannst du schätzungsweise \(format(bytes)) sparen. Der Ordner kommt erfahrungsgemäß wieder oder bringt wenig Platz.")])
        }
        if let best = steps.max(by:{ ($0["bytes"] as? Int64 ?? 0) < ($1["bytes"] as? Int64 ?? 0) }) { return best }
        guard !pending.isEmpty else { return nil }
        // Only allocated blocks are known here, so the answer carries no gain.
        return ["step":"review","bytes":NSNull(),"basis":"allocated_only","trigger":"user_review","count":pending.count,
                "summary":pending.count == 1 ? dm("Eine Abnahme steht noch aus. Erst danach zeigt sich, wie viel Platz du zusätzlich sparen kannst."):
                    dm("\(pending.count) Abnahmen stehen noch aus. Erst danach zeigt sich, wie viel Platz du zusätzlich sparen kannst.")]
    }

    func resolutionReport(_ a: AgentRequest, view v: StorageView, local: Bool = false) throws -> JSONObject {
        let z = try target(a.id!)
        guard z.container == Resolution.volume else { throw Resolution.changed }
        let terminal = ["closed","expired","reached"].contains(z.state)
        let active = ["executing","measuring"].contains(z.state)
        let expired = !active && !terminal && z.expires <= v.now
        let stale = !terminal && !active && !expired && (v.snapshot != z.snapshot || v.evidence != "current")
        let rows = try rows("""
          SELECT areaID,candidateID,caseID,stage,reason,privateBytes,allocatedBytes,checkAt,selected,retainedBytes
          FROM resolution_items WHERE resolutionID=? ORDER BY selected DESC,priority DESC,privateBytes DESC,areaID
          """,[z.id])
        let candidates = Dictionary(uniqueKeysWithValues:v.candidates().map { ($0.id,$0) })
        let selectable = v.free.map { $0 < z.target } == true && !expired && !terminal && !stale && !active
        let ready = rows.filter { selectable && $0[3]=="ready" && $0[8]=="1" && candidates[$0[1]] != nil }
        let pending = rows.filter { !stale && $0[3]=="review" }
        guard let estimate = checkedSum(ready.compactMap { Int64($0[5]) }) else { throw AgentError.store }
        // Merging does not depend on the scan. Every version in the package was read live just now.
        let live = !expired && !terminal && !active && v.free.map { $0 < z.target } == true
        let left = Set(z.filters.excludeProjects ?? [])
        let stacks = live ? try StackOffer.read(v,db:self,excluding:left):nil
        let package = live ? try MergePackage.read(v,db:self)?.excluding(left,db:self).outside(stacks?.selection ?? RecoverySelection(options:v.cleanup?.options ?? [])):nil
        let merge = package?.bytes ?? 0, stacked = stacks?.bytes ?? 0
        guard let checked = checkedSum([estimate,merge,stacked]) else { throw AgentError.store }
        let (missing,remaining) = Resolution.balance(target:z.target,free:v.free,checked:checked)
        let covered = live && missing.map { $0 > 0 && checked >= $0 } == true
        // The stored answer may promise a package that is in use by now.
        let gone = live && z.state == "ready" && ready.isEmpty && merge == 0 && stacked == 0
        let state = expired ? "expired":active || terminal ? z.state:missing == 0 ? "reached":covered ? "ready":stale ? "waiting_scan":gone ? "paused":z.state
        let reason = expired ? "expired":v.free == nil ? "measurement_missing":state == "reached" ? "target_reached":
            covered ? (merge > 0 ? "merge_ready":stacked > 0 ? "stack_ready":"ready"):stale ? "snapshot_changed":gone ? "resume_available":z.reason
        let next = !ready.isEmpty ? "ready":!pending.isEmpty ? "review":""
        let checkAt = terminal || expired || state == "reached" ? nil:z.check
        var data: JSONObject = ["resolutionID":z.id,"revision":z.revision,"state":state,"mode":z.mode,"jobID":nullable(z.job),
            "baselineFreeBytes":z.baseline,"targetFreeBytes":z.target,"freeBytes":nullable(v.free),
            "netSinceStartBytes":nullable(v.free.map { $0-z.baseline }),"missingNowBytes":nullable(missing),
            "checkedEstimateBytes":estimate,"mergeEstimateBytes":merge,"stackEstimateBytes":stacked,"afterCheckedBytes":nullable(remaining),
            "readyCount":ready.count,"needsReviewCount":pending.count,"checkedCount":rows.count,
            "reviewAllocatedBytes":nullable(checkedSum(pending.compactMap { Int64($0[6]) })),
            "coverage":state=="examining" || state=="paused" || stale || v.scan?.incomplete != false || (v.scan?.deniedCount ?? 0)>0 || rows.contains(where:{ $0[3]=="blocked" }) ? "partial":"measured",
            "checkedAt":z.at,"freeMeasuredAt":nullable(v.free == nil ? nil:v.now),"latestPathAt":nullable(v.latestPathAt),"pathAgeSeconds":nullable(v.latestPathAt.map { max(0,v.now-$0) }),
            "snapshot":stale ? NSNull() as Any:z.snapshot,"reasonCode":reason,"nextCheckAt":nullable(checkAt),
            "basis":["free":"container","checked":"private_estimate","merge":"private_blocks","stack":"private_blocks","review":"allocated_only"]]
        if live { data["merge"] = MergeReport.fields(package) }
        if let stacks, stacks.checkedAt != nil { data["stacks"] = stacks.fields }
        if live, !stale {
            // Not part of the estimate. The caller sees why and can still choose it.
            let map = try SearchHistory.projectMap(self)
            let projects = Set(z.filters.excludeProjects ?? []), kinds = Set(z.filters.excludeKinds ?? [])
            let manual = v.candidates().filter { !$0.option.automaticSuggestion && ($0.option.privateBytes ?? 0) > 0 }
                .filter { !kinds.contains($0.kind) && !SearchHistory.excluded($0.path,projects,map,self) }
                .sorted { ($0.option.privateBytes ?? 0,$1.path) > ($1.option.privateBytes ?? 0,$0.path) }
            data["manualCount"] = manual.count
            data["manual"] = manual.prefix(3).map { c in
                ["candidateId":c.id,"label":c.option.label,"project":nullable(c.project?.name),"privateBytes":nullable(c.option.privateBytes),
                 "reason":c.option.recentDeletes > 0 ? "returned":c.option.lowReturn ? "low_return":"postponed"] as JSONObject
            }
        }
        let step = live && (remaining ?? 0) > 0 ? bestNext(package,stacks,pending:pending,manual:data["manual"] as? [JSONObject] ?? []):nil
        data["bestNext"] = nullable(step)
        let go = a.focus == nil && !next.isEmpty && !stale && !active && !terminal && !expired && state != "reached"
        func amount(_ bytes: Int64) -> String { format(bytes) }
        var text: [String]
        if state == "reached" { text = [dm("Das Ziel ist erreicht.")] }
        else {
            text = merge > 0 ? [dm("\(amount(merge)) ohne Löschen möglich. Der Nutzer bestätigt das Zusammenlegen in DiskMoth unter „Aufräumen“.")]:[]
            if let stacks, stacked > 0 {
                text.append(dm("\(amount(stacked)) aus \(stacks.parts.count == 1 ? dm("einem Stapel"):dm("\(stacks.parts.count) Stapeln")) lassen sich voraussichtlich freigeben. Für jedes Paket liegt ein Beleg vor. Der Nutzer bestätigt das Löschen in DiskMoth unter „Stapel“."))
            }
            if !ready.isEmpty { text.append(dm("\(amount(estimate)) aus geprüfter Auswahl. Vor dem Dialog erneut prüfen.")) }
            if stale && !covered { text.append(dm("Neue Messung erforderlich.")) }
            else if text.isEmpty { text.append(dm("Keine geprüfte Auswahl.")) }
            if let remaining, remaining > 0, live { text.append(dm("Danach fehlen \(amount(remaining)).")) }
            if let line = step?["summary"] as? String { text.append(line) }
        }
        data["decision"] = Decision.make(z.id,z.at,state,reason,text.joined(separator:" "),data,
            next:a.focus == nil && stacked > 0 && stacked >= merge && ready.isEmpty ? Decision.read(.stacks,[:]):
                a.focus == nil && merge > 0 && ready.isEmpty ? Decision.read(.clones,[:]):
                go ? Decision.read(.resolution,["id":z.id,"focus":next]):nil,check:checkAt ?? (step == nil ? nil:package?.retryAt))
        if let focus = a.focus {
            let binding = digest([archiveID,z.id,String(z.revision),v.snapshot,state]+ready.map { $0[1] })
            if focus == "actions" {
                let actions = try self.rows("SELECT r.actionID,p.state,p.id FROM resolution_plans r JOIN plans p ON p.id=r.planID WHERE r.resolutionID=? ORDER BY p.createdAt DESC,p.id",[z.id])
                let detail = try page(actions,request:a,binding:binding,token:LocalToken(secret)) {
                    ["actionID":$0[0],"state":$0[1],"planID":$0[2]]
                }
                data.merge(detail){ _,b in b }
            } else {
                let visible = focus == "ready" ? ready:focus == "review" ? pending:rows.filter { focus == "checked" || $0[3] == focus }
                var display = a
                if local && focus == "ready" { display.limit = 100 }
                let detail = try page(visible,request:display,binding:binding,token:LocalToken(secret)) { row in
                    var item: JSONObject = ["areaID":row[0],"stage":row[3],"reason":row[4],"checkAt":nullable(Int(row[7])),
                        "allocatedBytes":nullable(Int64(row[6])),"caseID":row[2],"retainedEstimateBytes":nullable(Int64(row[9]))]
                    if focus == "ready", let c = candidates[row[1]] {
                        item["path"] = c.path
                        item["label"] = c.option.label
                        item["project"] = nullable(c.project?.name)
                        item["kind"] = c.kind
                        item["candidateId"] = c.id
                        item["privateBytes"] = nullable(Int64(row[5]))
                        item["evidence"] = c.member.reasons
                        item["automaticSuggestion"] = c.option.automaticSuggestion
                    }
                    return item
                }
                data.merge(detail){ _,b in b }
            }
        }
        return data
    }
}

extension StorageService {
    func decisionRequest(_ operation: Operation, _ args: AgentRequest, local: Bool = false) throws -> AgentResponse {
        let db = try AgentStore(archive.folder,write:operation.writes)
        switch operation {
        case .providers,.refreshProvider: return try ProviderRegistry.report(db,args,service:self,refresh:operation == .refreshProvider)
        case .clones: return try MergeReport.read(db,args,service:self,local:local)
        case .areas: return try AgentResponse(SearchHistory(db).report(view(),db:db,request:args))
        case .reviews: return try AgentResponse(ReviewQueue.report(db,args,local:local))
        case .receipt: return try AgentResponse(db.receipt(args,now:clock(),local:local))
        case .resolutions: return try AgentResponse(db.resolutionList(args,now:clock()))
        case .resolution: return try AgentResponse(db.resolutionReport(args,view:view(),local:local))
        case .resolve,.resumeResolution: return try advance(operation,args,db:db)
        default: throw AgentError.invalid
        }
    }

    private func advance(_ op: Operation,_ args: AgentRequest,db: AgentStore) throws -> AgentResponse {
        guard let request = args.requestID, sessionKey(request) else { throw AgentError.invalid }
        var normal = args
        normal.excludeKinds = args.excludeKinds?.sorted()
        normal.excludeProjects = args.excludeProjects?.sorted()
        if op == .resolve { normal.focus = args.focus ?? "all" }
        let params = try encoded(normal)
        let fingerprint = digest([op.rawValue,params])
        func replay() throws -> AgentResponse? {
            guard let row = try db.rows("SELECT requestDigest,response FROM resolution_steps WHERE requestID=?",[request]).first else { return nil }
            guard row[0] == fingerprint else { throw AgentError.requestConflict }
            guard let data = try JSONSerialization.jsonObject(with:Data(row[1].utf8)) as? JSONObject else { throw AgentError.store }
            return AgentResponse(data)
        }
        if let old = try replay() { return old }
        let id = args.id ?? randomID("z_")
        // Hold only a per-request/target lock while probing. Never hold a SQLite writer
        // during filesystem checks. The revision is compared again in the final commit.
        let lock = db.directory.appendingPathComponent("round-"+digest([args.id ?? request])).path
        let fd = open(lock,O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd >= 0 else { throw AgentError.store }
        defer { close(fd) }
        guard flock(fd,LOCK_EX|LOCK_NB)==0 else { throw AgentError("not_before",dm("Ein Prüflauf ist aktiv. Frühestens in fünf Sekunden erneut lesen."),4,nextCheckAt:clock()+5,jobID:args.id.flatMap { try? db.target($0).job }) }
        if let old = try replay() { return old }
        let now = clock()
        let old = try args.revision.map { try db.validTarget(id,revision:$0,now:now) }
        guard try db.scalar("""
          SELECT 1 FROM resolution_plans r JOIN plans p ON p.id=r.planID WHERE resolutionID=?
          AND p.state IN ('prepared','queued','checking','awaitingConfirmation','executing','settling')
          AND (p.expiresAt>? OR p.state NOT IN ('prepared','queued'))
          """,[id,String(now)]) == nil else { throw AgentError("plan_open",dm("Zuerst den offenen Plan klären."),4) }
        guard let volume = Resolution.volume, let measured = capacity(at:scanRoot) else { throw Resolution.missing }
        let v = StorageView(archive,now:clock(),free:Archive.testLocation == nil ? measured.free:capacityReading())
        let cap = measured.total
        guard let free = v.free, free >= 0 else { throw Resolution.missing }
        guard !v.protection.unreadable else { throw AgentError.store }
        let options = old?.filters ?? normal
        guard let amount = options.targetGB ?? options.gainGB, (1...1_000_000).contains(amount) else { throw AgentError.invalid }
        let requested = Int64(amount)*gb
        let base = old?.baseline ?? free
        let mode = options.targetGB == nil ? "gain":"target"
        guard let target = checkedSum([requested,mode == "gain" ? base:0]), target <= cap else {
            throw AgentError("target_unreachable",dm("Das Ziel ist größer als das Volume."),2)
        }
        let history = try SearchHistory(db)
        let all = try SearchHistory.areas(v,db:db)
        let cases = try ReviewQueue.cases(db).filter { $0.state == "pending" }
        let pending = Dictionary(cases.filter { !privateAgentPath($0.path) }.map { ($0.path,$0.id) },uniquingKeysWith:{a,_ in a})
        var areas = all.filter { $0.kind != "private" }
        let paths = Set(areas.map(\.path))
        for item in cases where !paths.contains(item.path) && !privateAgentPath(item.path) && v.protection.reason(for:item.path) == nil {
            areas.append(SearchArea(areaID:SearchHistory.key(db,item.path,item.kind),path:item.path,kind:item.kind,
                fingerprint:item.binding,reason:"needs_review",bytes:item.bytes ?? 0,coverage:"partial"))
        }
        let projectMap = try SearchHistory.projectMap(db)
        for i in areas.indices where areas[i].projectID == nil {
            areas[i].projectID = SearchHistory.projectID(areas[i].path,projectMap,db)
        }
        let types = Set(areas.map(\.kind))
        let kinds = Set(options.excludeKinds ?? [])
        var bound = options, excluded = Set<String>()
        if old == nil {
            let aliases = try db.rows("SELECT DISTINCT project,projectID FROM sessions")
            for key in options.excludeProjects ?? [] {
                let roots = areas.filter { $0.project == key || $0.projectID == key }.compactMap(\.projectID)
                let ids = Set(roots+aliases.filter { $0[0] == key || $0[1] == key }.map { $0[1] })
                if ids.count > 1 { throw AgentError("ambiguous",dm("Projekt über die lokale ID angeben."),2) }
                guard let resolved = ids.first else { throw AgentError("unknown_exclusion",dm("Unbekanntes Projekt."),2) }
                excluded.insert(resolved)
            }
            // Persist identity and root aliases. A new session at a previously
            // anonymous root must not silently evade the exclusion.
            for a in areas where excluded.contains(a.projectID ?? "") {
                if let root = ProjectRoot(a.path) { excluded.insert("root_"+digest([db.archiveID,root.path])) }
            }
            bound.excludeProjects = excluded.sorted()
        } else { excluded = Set(options.excludeProjects ?? []) }
        guard old != nil || kinds.isSubset(of:types) else { throw AgentError("unknown_exclusion",dm("Unbekannter Typ."),2) }
        let binding = try encoded(bound)
        areas.removeAll { a in
            if kinds.contains(a.kind) || excluded.contains(a.projectID ?? "") { return true }
            guard !excluded.isEmpty, let root = ProjectRoot(a.path) else { return false }
            return excluded.contains("root_"+digest([db.archiveID,root.path]))
        }
        let stored = try db.rows("SELECT areaID,fingerprint,stage,snapshot FROM resolution_items WHERE resolutionID=?",[id])
        let done = Dictionary(stored.map { ($0[0],$0) },uniquingKeysWith:{a,_ in a})
        let allIDs = Dictionary(areas.map { ($0.areaID,$0) },uniquingKeysWith:{a,_ in a})
        let current = v.evidence == "current" && v.scan != nil
        let keep = Set(stored.compactMap { row -> String? in
            guard let a = allIDs[row[0]], row[1] == a.fingerprint,
                  row[2] != "ready" || (row[3] == v.snapshot && current),
                  !(history.previous[a.areaID].map { $0.result == "check_failed" && now >= $0.at+300 } ?? false) else { return nil }
            return row[0]
        })
        let candidates = v.candidates()
        let byPath = Dictionary(candidates.map { ($0.path,$0) },uniquingKeysWith:{a,_ in a})
        let ranks = Dictionary(candidates.enumerated().map { ($1.id,$0) },uniquingKeysWith:min)
        let work = areas.filter { a in
            guard !keep.contains(a.areaID) else { return false }
            if done[a.areaID] != nil { return true }
            let seen = history.previous[a.areaID]?.fingerprint == a.fingerprint
            if options.focus == "unseen" { return history.unseen(a) }
            return !seen || a.candidateID != nil || pending[a.path] != nil
        }
        let fresh = work.filter { !$0.blocked && (history.previous[$0.areaID]?.at ?? 0) <= now-86400 }
        let order = work.sorted {
            let x = ranks[$0.candidateID ?? ""] ?? Int.max, y = ranks[$1.candidateID ?? ""] ?? Int.max
            if x != y { return x < y }
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            let left = history.previous[$0.areaID]?.at ?? 0, right = history.previous[$1.areaID]?.at ?? 0
            return left == right ? $0.areaID < $1.areaID:left < right
        }
        let first = Array(fresh.prefix(2)), reserved = Set(first.map(\.areaID))
        let attached = (try? db.connected(archive)) == true
        let cycle = old?.state == "examining" ? old?.job:nil
        let progress = try db.rows("SELECT coalesce(sum(examined),0),min(cursor) FROM resolution_steps WHERE resolutionID=? AND jobID=?",[id,cycle]).first
        let examined = Int(progress?[0] ?? "") ?? 0, began = Int(progress?[1] ?? "") ?? now
        // Nothing gets lost by merging, so it comes first. Deletions only cover what is left.
        let stacks = free >= target ? nil:try StackOffer.read(v,db:db,excluding:excluded), stacked = stacks?.bytes ?? 0
        let merge = free >= target ? 0:try MergePackage.read(v,db:db)?.excluding(excluded,db:db).outside(stacks?.selection ?? RecoverySelection(options:v.cleanup?.options ?? [])).bytes ?? 0
        guard let gain = checkedSum([merge,stacked]) else { throw AgentError.store }
        let need = max(0,max(0,target-free)-gain)
        // Only a deletion candidate costs a filesystem check. Every other area already has its
        // answer in the scan, so all of them fit into one round.
        func probes(_ a: SearchArea) -> Bool { byPath[a.path]?.option.automaticSuggestion == true }
        let limit = min(10,max(0,500-examined))
        let queue = first+order.filter { !reserved.contains($0.areaID) }
        let batch = !current || need == 0 || now-began >= 300 ? []:Array(queue.filter(probes).prefix(limit))+queue.filter { !probes($0) }
        let probed = batch.filter(probes).count
        let checks = batch.compactMap { byPath[$0.path] }.filter { $0.option.automaticSuggestion }
        let verified = checks.isEmpty ? []:adviser.checkCleanup(checks.map(\.path),scan:v.scan!,free:free)
        let passed = Set(zip(checks,verified).filter { CoverageAudit.agrees($0.0,$0.1) }.map { $0.0.id })
        guard !cancelled(), clock()-now <= 30, beginCommit() else { throw AgentError.timeout }
        let end = clock(), version = (old?.revision ?? 0)+1
        let result = try db.transaction { () -> AgentResponse in
            if let answer = try replay() { return answer }
            if let old { try db.validTarget(id,revision:old.revision,now:end) }
            guard try db.revision() == v.protection.policyRevision, archive.scans().last == v.scan?.at else { throw AgentError.conflict }
            if old == nil {
                try db.run("""
                    INSERT INTO resolutions(id,requestID,requestDigest,containerID,createdAt,baselineFree,mode,requestedBytes,
                    targetFree,filterDigest,exclusions,focus,state,expiresAt,revision)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,'examining',?,0)
                    """,[id,request,fingerprint,volume,String(now),String(base),mode,String(requested),String(target),
                         digest([binding]),binding,options.focus,String(end+604800)])
            }
            for row in stored where !keep.contains(row[0]) {
                try db.run("DELETE FROM resolution_items WHERE resolutionID=? AND areaID=?",[id,row[0]])
            }
            for a in batch {
                let c = byPath[a.path]
                let ready = c.map { passed.contains($0.id) } ?? false
                let stage = ready ? "ready":pending[a.path] != nil || a.reason=="needs_review" ? "review":"blocked"
                let why = ready ? (c?.option.retainedEstimate == nil ? "history_missing":"verified"):a.reason == "candidate" ? "check_failed":a.reason
                let own = ready ? c?.option.privateBytes:nil
                try db.recordArea(a,scan:v.scan?.at ?? 0,at:end,policy:v.protection.policyRevision,
                                  outcome:ready ? "ready":why,own:own,source:id)
                try db.run("""
                  INSERT OR REPLACE INTO resolution_items VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,0)
                  """,[id,a.areaID,a.fingerprint,a.areaID,v.snapshot,pending[a.path],c?.id,stage,why,String(end),
                       own.map(String.init),c?.option.retainedEstimate.map(String.init),c?.option.rebuildSeconds.map(String.init),
                       a.trigger,a.fingerprint,String(a.bytes),String(c?.option.priority ?? 0)])
            }
            try db.run("UPDATE resolution_items SET selected=0 WHERE resolutionID=?",[id])
            let allowed = Set(try db.rows("SELECT candidateID FROM resolution_items WHERE resolutionID=? AND stage='ready' AND snapshot=?",[id,v.snapshot]).map { $0[0] })
            let ranked = candidates.filter { allowed.contains($0.id) }.sorted { a,b in
                let x = a.option, y = b.option
                if x.priority != y.priority { return x.priority > y.priority }
                if (x.retainedEstimate ?? x.privateBytes) != (y.retainedEstimate ?? y.privateBytes) {
                    return (x.retainedEstimate ?? x.privateBytes ?? 0) > (y.retainedEstimate ?? y.privateBytes ?? 0)
                }
                if x.rebuildSeconds != y.rebuildSeconds { return (x.rebuildSeconds ?? .max) < (y.rebuildSeconds ?? .max) }
                return a.id < b.id
            }
            let selected = Resolution.select(ranked.map {
                .init(id:$0.id,path:$0.path,bytes:$0.option.privateBytes ?? 0,rank:$0.option.priority)
            },need:need)
            for pick in selected {
                try db.run("UPDATE resolution_items SET selected=1 WHERE resolutionID=? AND candidateID=?",[id,pick.id])
            }
            let ready = checkedSum(selected.map(\.bytes)) ?? 0
            let review = try db.scalar("SELECT 1 FROM resolution_items WHERE resolutionID=? AND stage='review' LIMIT 1",[id]) != nil
            let canContinue = attached && examined+probed < 500 && end-began < 300 && !batch.isEmpty
            let state = free >= target ? "reached":need == 0 ? "ready":!current ? "waiting_scan":ready >= need ? "ready":
                work.count > batch.count ? (canContinue ? "examining":"paused"):review ? "needs_review":ready > 0 || merge > 0 || stacked > 0 ? "ready":"exhausted"
            let reason = state == "paused" ? "resume_available":state == "exhausted" ? "no_new_areas":
                state == "waiting_scan" ? "snapshot_changed":state == "needs_review" ? "approval_required":state
            let check = state == "examining" ? String(end+1):state == "waiting_scan" && old?.state != "waiting_scan" ? String(end+30):nil
            var job = state == "examining" ? (cycle ?? randomID("round_")):nil
            if state == "waiting_scan", let scan = v.scan, attached, old?.state != "waiting_scan" { job = try db.refresh(scanAt:scan.at,now:end) }
            let tracking = job ?? cycle
            guard try db.run("""
                UPDATE resolutions SET state=?,snapshot=?,revision=?,lastFree=?,measuredAt=?,expiresAt=?,nextCheckAt=?,reason=?,currentJob=?
                WHERE id=? AND revision=?
                """,[state,v.snapshot,String(version),String(free),String(v.now),String(end+604800),check,reason,job,id,String(version-1)]) == 1
            else { throw Resolution.conflict }
            if (!selected.isEmpty || review) && state != "examining" && state != "waiting_scan" {
                try db.run("""
                    INSERT INTO search_exposure(areaID,subjectKey,generation,firstShownAt,lastShownAt,shownCount)
                    SELECT areaID,subjectKey,generation,?,?,1 FROM resolution_items WHERE resolutionID=? AND (selected=1 OR stage='review')
                    ON CONFLICT(areaID,subjectKey,generation) DO UPDATE SET
                    shownCount=shownCount+1,lastShownAt=excluded.lastShownAt
                    """,[String(end),String(end),id])
            }
            let report = try db.resolutionReport(AgentRequest(id:id),view:v)
            try db.run("""
              INSERT INTO resolution_steps(resolutionID,seq,jobID,cursor,filterDigest,examined,added,blocked,skipped,state,code,requestID,requestDigest,response)
              VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
              """,[id,String(version),tracking,String(began),digest([try encoded(options)]),String(probed),String(passed.count),String(batch.count-passed.count),
                   String(areas.count-work.count),state,reason,request,fingerprint,String(decoding:try jsonBytes(report),as:UTF8.self)])
            return AgentResponse(report)
        }
        try? db.signal()
        return result
    }
}
