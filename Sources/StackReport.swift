import Foundation

/// Stacks for agents. The first answer names what can go, what it waits for and the ID that puts the
/// package in front of the person. Nothing here deletes, and nothing here can pick units without a proof.
struct StackBrief: Codable {
    var state = "index_missing"
    var count = 0, readyCount = 0
    var gainBytes: Int64 = 0
    /// Free once running tasks end, the free amount included.
    var laterBytes: Int64 = 0
    var top: String?
    var checkedAt: Int?
    var growing: String?
    /// Occupied blocks, as before 4.1. The message and the choice of the stack follow its own space.
    var growthBytes: Int64?
    var growthOwnBytes: Int64?
    var growthOwnIsUpperBound: Bool?
}

enum StackReport {
    static let limit = 3600

    private struct Source {
        let stacks: [(stack: Stack,check: StackCheck?,silent: Bool)]
        let sizes: [String:OwnSize]
        let skips: [String:StackSkip]
        let rules: StackRules
        let scanAt: Int
        let current: Bool
        let generation: String?
        /// At least this much lies where nobody can look for stacks.
        let unseen: Int64?
    }

    private static func source(_ archive: Archive) -> Source? {
        guard let index = archive.stacks() else { return nil }
        let rules = StackRules.read(archive), saved = archive.stackChecks(), sizes = archive.ownSizes().matching(index.stacks), skips = StackSkip.all(archive)
        let latest = archive.scans().last, stamp = StackEvidence.scanStamp(archive,at:index.scanAt)
        let valid = StackEvidence.matches(index,latest:latest,stamp:stamp) && saved?.generation == index.generation && saved?.scanAt == index.scanAt
        let accepted = StackEvidence.accepted(saved,index:index,latest:latest,stamp:stamp,now:epoch())
        let proof = StackEvidence(policy:Protection.read(from:archive.folder),rules:rules,skips:skips,now:epoch())
        var checks = [String:StackCheck]()
        for stack in index.stacks {
            checks[stack.id] = proof.validated(accepted[stack.id]?[rules.amount(stack.id)],for:stack)
        }
        let selected = RecoverySelection.stacks(Array(checks.values))
        let waiting = checks.values.filter { $0.packageID == nil }
        if checkedSum(selected.map(\.gain)+selected.map(\.laterGain)+waiting.map(\.laterGain)) == nil { checks.removeAll() }
        let list = index.stacks.map { stack in (stack:stack,check:rules.unreadable ? nil:checks[stack.id],silent:rules.silent.contains(stack.id)) }.sorted {
            let a = $0.silent ? -1:$0.check?.gain ?? 0, b = $1.silent ? -1:$1.check?.gain ?? 0
            let x = sizes[$0.stack.id]?.bytes ?? $0.stack.weight, y = sizes[$1.stack.id]?.bytes ?? $1.stack.weight
            return a != b ? a > b:x != y ? x > y:$0.stack.id < $1.stack.id
        }
        return Source(stacks:list,sizes:sizes,skips:skips,rules:rules,scanAt:index.scanAt,current:valid,generation:index.generation,unseen:index.unseen)
    }

    static func brief(_ archive: Archive) -> StackBrief {
        summary(archive).brief
    }

    static func summary(_ archive: Archive) -> (brief: StackBrief, evidence: Recovery.Evidence?) {
        guard let s = source(archive) else { return (StackBrief(),nil) }
        return summary(s)
    }

    private static func brief(_ s: Source) -> StackBrief { summary(s).brief }

    private static func summary(_ s: Source) -> (brief: StackBrief,evidence: Recovery.Evidence?) {
        let live = s.stacks.filter { !$0.silent }
        let offered = live.compactMap(\.check)
        let ready = RecoverySelection.stacks(offered)
        let waiting = offered.filter { $0.packageID == nil }
        guard let gain = checkedSum(ready.map(\.gain)),
              let later = checkedSum([gain]+ready.map(\.laterGain)+waiting.map(\.laterGain)) else {
            return (StackBrief(state:"unchecked"),nil)
        }
        let grown = live.compactMap { item in s.sizes[item.stack.id].map { (stack:item.stack,bytes:$0.fresh,upper:$0.freshUpper) } }
            .filter { $0.bytes >= StackRules.alarm }.max { $0.bytes < $1.bytes }
        let brief = StackBrief(state:state(s),count:live.count,readyCount:ready.count,gainBytes:gain,
                          laterBytes:later,top:live.first(where:{ $0.stack.id == ready.first?.stackID }).map { name($0.stack.title) },
                          checkedAt:ready.map(\.at).min(),
                          growing:grown.map { name($0.stack.title) },growthBytes:grown.map { $0.stack.weekAgo.map { [stack = $0.stack] in stack.bytes-$0 } ?? $0.bytes },
                          growthOwnBytes:grown.map(\.bytes),growthOwnIsUpperBound:grown.map(\.upper))
        let measured = !s.rules.unreadable && (live.count == offered.count || !ready.isEmpty)
        return (brief, s.current && measured ? .piles(offered,scanAt:s.scanAt,complete:live.count == offered.count) : nil)
    }

    private static func state(_ s: Source) -> String {
        let live = s.stacks.filter { !$0.silent }
        return s.rules.unreadable ? "rules_unreadable":live.isEmpty ? "empty":live.contains { $0.check?.packageID != nil } ? "ready"
            :live.contains { $0.check == nil && s.skips[$0.stack.id] == nil } ? "unchecked":"waiting"
    }

    private static func name(_ text: String) -> String { String(text.prefix(48)) }
    /// Agents never see where private material lies.
    private static func visible(_ path: String?) -> Any {
        guard let path, !privateAgentPath(path) else { return NSNull() }
        return path
    }
    private static func held(_ list: [StackCheck.Held],_ count: Int) -> [JSONObject] {
        list.prefix(count).map { ["reason":$0.reason,"trigger":nullable(MergeGate.trigger($0.reason)),"count":$0.count,"bytes":$0.bytes,
                                  "until":nullable($0.until),"projects":$0.projects.prefix(3).map(name)] }
    }
    private static func row(_ s: Stack,_ c: StackCheck?,_ silent: Bool,_ keep: Int,_ size: OwnSize?,_ skipped: Bool) -> JSONObject {
        var row: JSONObject = ["id":s.id,"title":name(s.title),"place":s.place.utf8.count <= 160 ? visible(s.place):NSNull(),"sign":s.sign.rawValue,"count":s.count,"occupiedBytes":s.bytes,
            "ownBytes":nullable(size?.bytes),"ownIsUpperBound":size?.upper ?? false,"ownIsLowerBound":size?.partial ?? false,"ownMaybeMoreBytes":size?.more == true ? size!.loose:0,"ownNew7dBytes":nullable(size?.fresh),
            "growth7dBytes":nullable(s.weekAgo.map { s.bytes-$0 }),"keepNewest":keep]
        if silent { row["state"] = "kept_by_user"; return row }
        if skipped { row["state"] = "skipped_after_crash"; return row }
        guard let c else { row["state"] = "unchecked"; return row }
        row["state"] = c.packageID != nil ? "ready":c.waits.isEmpty ? "no_proof":"waiting"
        if s.sign == .simulator { row["state"] = "managed_by_xcode"; return row }
        if s.sign == .checkpoint {
            // Not a proven package. An agent may point at it with the id of the stack, the person decides.
            row["state"] = "own_decision"
            if let steps = c.steps, steps.reason.isEmpty { row["removableBytes"] = steps.bytes; row["onlyThere"] = steps.uniqueCount }
            else { row["reason"] = nullable(c.steps?.reason) }
            return row
        }
        row["packageID"] = nullable(c.packageID)
        row["gainBytes"] = c.gain
        row["units"] = c.units.count
        row["proofs"] = Dictionary(uniqueKeysWithValues:c.proofs.map { ($0.proof,$0.count) })
        row["waiting"] = held(c.held.filter { StackGate.passing.contains($0.reason) },2)
        if !c.waits.isEmpty { row["gainAfterTasksBytes"] = nullable(checkedSum([c.gain,c.laterGain])) }
        row["uniqueFiles"] = c.uniqueCount
        return row
    }

    private static func binding(_ s: Source,_ db: AgentStore) -> String {
        var fields = [db.archiveID,String(s.scanAt),s.generation ?? "",String(s.current),String(s.rules.unreadable)]
        for id in s.rules.keep.keys.sorted() { fields += ["keep",id,String(s.rules.amount(id))] }
        for id in s.rules.silent.sorted() { fields += ["silent",id] }
        for id in s.skips.keys.sorted() { fields += ["skip",id,String(s.skips[id]!.at)] }
        for row in s.stacks { fields += [row.stack.id,row.check?.packageID ?? ""] }
        return digest(fields)
    }

    static func read(_ db: AgentStore,_ args: AgentRequest,archive: Archive) throws -> AgentResponse {
        guard let s = source(archive) else {
            return AgentResponse(["total":0,"items":[],"nextPage":NSNull(),
                "decision":Decision.make("stacks",nil,"index_missing","index_missing",dm("Die Suche nach Stapeln läuft mit dem nächsten Vollscan."),["trigger":"next_scan"])])
        }
        let binding = binding(s,db)
        let b = brief(s)
        let warnings = s.current ? []:["checks_outdated"]
        if let id = args.id {
            guard let found = s.stacks.first(where:{ $0.stack.id == id || $0.check?.packageID == id }) else {
                throw AgentError("stale",dm("Der Stapel hat sich geändert. Übersicht neu lesen."),4)
            }
            let c = found.check
            var body = try page(c?.units ?? [],request:args,binding:binding,token:LocalToken(db.secret)) { u in
                ["path":visible(u.path),"proof":u.proof.rawValue,"witness":visible(u.witness),"bytes":u.bytes,"changedAt":u.changed]
            }
            var row = row(found.stack,c,found.silent,s.rules.amount(found.stack.id),s.sizes[found.stack.id],s.skips[found.stack.id] != nil)
            row["possibleBytes"] = nullable(c?.possible)
            row["held"] = held(c?.held ?? [],8)
            if let o = c?.origin { row["origin"] = ["client":o.client,"tasks":o.tasks,"arrivals":o.count,"of":o.of,"bytes":o.bytes,"days":StackOrigin.days] }
            row["kept"] = (c?.kept.prefix(5) ?? []).map(visible)
            row["keptCount"] = c?.kept.count ?? 0
            body["stack"] = row
            return AgentResponse(body,warnings:warnings)
        }
        // The overview fits one short answer, whatever the names look like.
        var count = min(args.limit ?? 5,10)
        while true {
            var body = try overview(s,start:args.page,limit:count,binding:binding,token:LocalToken(db.secret))
            let text: String
            switch b.state {
            case "ready": text = dm("Mit storage_stack_dialog und packageID legst du das Paket zur Prüfung vor. Nur der Nutzer kann es in DiskMoth bestätigen.")
            case "waiting": text = b.laterBytes > 0 ? dm("\(format(b.laterBytes)) werden frei, sobald die Aufgaben unter waiting fertig sind. Der Nutzer kann das Löschen in DiskMoth schon jetzt vormerken."):dm("Gerade ist nichts frei. Unter waiting steht, was zuerst fertig werden muss.")
            case "unchecked": text = dm("Stapel gefunden. DiskMoth prüft die Beweise im Hintergrund.")
            case "rules_unreadable": text = dm("Die Regeln für Stapel sind nicht lesbar. Bis dahin gibt es kein Paket.")
            default: text = dm("Keine Stapel gefunden.")
            }
            body["decision"] = Decision.make("stacks",b.checkedAt,b.state,b.state == "ready" ? "confirmation_required":b.state,text,
                ["gainBytes":b.gainBytes,"gainAfterTasksBytes":b.laterBytes,"readyCount":b.readyCount,"stackCount":b.count,"confirm":"app",
                 "unseenBytes":nullable(s.unseen)])
            if try jsonBytes(body).count <= limit || count == 1 { return AgentResponse(body,warnings:warnings) }
            count -= 1
        }
    }

    private static func overview(_ s: Source,start page: String?,limit: Int,binding: String,token: LocalToken) throws -> JSONObject {
        var start = 0
        if let page {
            guard let fields = token.open("pg_",page), fields.count == 2, fields[0] == binding, let n = Int(fields[1]),
                  s.stacks.indices.contains(n) else { throw AgentError.conflict }
            start = n
        }
        let end = min(start+limit,s.stacks.count)
        return ["total":s.stacks.count,"items":s.stacks[start..<end].map { row($0.stack,$0.check,$0.silent,s.rules.amount($0.stack.id),s.sizes[$0.stack.id],s.skips[$0.stack.id] != nil) },
                "nextPage":nullable(end < s.stacks.count ? token.seal("pg_",[binding,String(end)]):nil)]
    }

    /// Puts a checked package in front of the person. The app opens its dialog only after a click there.
    static func ask(_ db: AgentStore,_ args: AgentRequest,archive: Archive,source client: String,now: Int,commit: () -> Bool) throws -> AgentResponse {
        guard let id = args.id, let s = source(archive),
              let found = s.stacks.first(where:{ !$0.silent && ($0.check?.packageID == id || $0.stack.id == id && $0.stack.sign == .checkpoint) }),
              !s.rules.unreadable, s.skips[found.stack.id] == nil else {
            throw AgentError("stale",dm("Dieses Paket gibt es nicht mehr. Übersicht neu lesen."),4,"stacks")
        }
        guard try db.connected(archive) else { throw AgentError.noApp }
        if let open = StackWish.read(archive,now:now), open.packageID != id { throw AgentError("busy",dm("In DiskMoth wartet bereits ein anderer Vorschlag auf Bestätigung."),4) }
        guard let fresh = source(archive), binding(fresh,db) == binding(s,db),
              fresh.stacks.contains(where:{ $0.stack.id == found.stack.id && !$0.silent &&
                  ($0.check?.packageID == id || $0.stack.id == id && $0.stack.sign == .checkpoint) }) else {
            throw AgentError("stale",dm("Dieses Paket gibt es nicht mehr. Übersicht neu lesen."),4,"stacks")
        }
        guard commit() else { throw AgentError.timeout }
        try StackWish(stackID:found.stack.id,packageID:id,source:["MCP","CLI"].contains(client) ? dm("Ein Agent"):String(client.components(separatedBy:" · ")[0].prefix(40)),at:now).save(archive)
        try db.signal()
        return AgentResponse(["packageID":id,"stackID":found.stack.id,"state":"offered","expiresAt":now+StackWish.life,
                              "summary":dm("Der Vorschlag steht in DiskMoth. Der Nutzer öffnet dort selbst den Dialog und entscheidet.")])
    }
}
