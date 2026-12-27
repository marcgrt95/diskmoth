import Foundation

private struct SnapshotItem: Equatable {
    let kind: String
    let state: String
    let bytes: Int64?
    let quality: String
}

private extension AgentStore {
    func items(at revision: Int) throws -> [String:SnapshotItem] {
        let sql = """
            SELECT objectID,kind,state,bytes,quality FROM snapshot_items i JOIN snapshots s ON i.snapshotID=s.id
            WHERE revision BETWEEN (SELECT max(revision) FROM snapshots WHERE baseline=1 AND revision<=?) AND ?
            ORDER BY revision
            """
        var result: [String:SnapshotItem] = [:]
        for row in try rows(sql, [String(revision),String(revision)]) {
            result[row[0]] = row[2] == "-" ? nil : SnapshotItem(kind:row[1],state:row[2],bytes:Int64(row[3]),quality:row[4])
        }
        return result
    }
}

private struct DeltaEvent {
    let path: String
    let event: String
    let amount: Int64?
    let quality: String
    let source: String
    var object: JSONObject {
        ["path":nullable(privateAgentPath(path) || event == "coverageChanged" ? nil : path),
         "event":event,"bytes":nullable(amount),"quality":quality,"source":source]
    }
}

extension StorageView {
    /// Only the monitor publishes. A full base every 32 revisions bounds replay.
    func publishRevision(to store: AgentStore) throws {
        guard !protection.unreadable, database?.archiveID == store.archiveID else { throw AgentError.store }
        let last = try store.rows("SELECT revision,digest FROM snapshots ORDER BY revision DESC LIMIT 1").first
        if last?[1] == stateDigest { return }
        let revision = Int(last?.first ?? "") ?? 0
        let full = revision % 32 == 0
        let old = full ? [:] : try store.items(at: revision)
        var current: [String:SnapshotItem] = [:]
        for item in candidates() {
            current["c" + item.path] = SnapshotItem(kind:item.kind,state:item.option.recentDeletes > 0 ? "returned" : "candidate",
                                                    bytes:item.option.bytes,quality:"measured")
        }
        if let evidence = advice ?? archive.rawAdvice().flatMap({ $0.scanAt == scan?.at ? $0 : nil }) {
            for group in evidence.measures + evidence.protected where group.action == "delete" {
                for item in group.members where item.verdict == "geschützt" ||
                    protection.decision(item.path,kind:group.kind,eligible:true).verdict == "protected" {
                    current["c" + item.path] = SnapshotItem(kind:group.kind,state:"protected",bytes:nil,quality:"unknown")
                }
            }
        }
        for probe in recent {
            for root in probe.roots {
                for key in current.keys.filter({ $0.hasPrefix("p") && overlaps(String($0.dropFirst()),root.path) }) {
                    current.removeValue(forKey: key)
                }
                current["p" + root.path] = SnapshotItem(kind:"probe",state:String(probe.at),
                    bytes:root.complete ? root.bytes : nil,quality:root.complete ? "measured" : "unknown")
            }
        }
        let delta = Set(old.keys).union(current.keys).filter { old[$0] != current[$0] }
        let id = randomID("r_")
        try store.transaction {
            guard try store.revision() == protection.policyRevision,
                  try store.scalar("SELECT revision FROM snapshots ORDER BY revision DESC LIMIT 1") == last?.first else {
                throw AgentError.conflict
            }
            try store.run("INSERT INTO snapshots VALUES(?,NULL,?,?,?,?,?,?,?,?,?)", [
                id,store.archiveID,scan.map { String($0.at) },recent.last.map { String($0.at) },advice.map { String($0.at) },
                String(Advice.version),String(protection.policyRevision),String(now),stateDigest,full ? "1" : "0"])
            for key in delta {
                let item = current[key]
                try store.run("INSERT INTO snapshot_items VALUES(?,?,?,?,?,?)",
                              [id,key,item?.kind,item?.state ?? "-",item?.bytes.map(String.init),item?.quality])
            }
        }
    }

    private func revision() throws -> Int? {
        guard let database, let last = try database.rows("SELECT revision,digest FROM snapshots ORDER BY revision DESC LIMIT 1").first,
              last[1] == stateDigest else { return nil }
        return Int(last[0])
    }

    func currentCursor() throws -> String? {
        guard let db = database, let rev = try revision() else { return nil }
        return token.seal("c_", [db.archiveID,String(rev),String(now),free.map(String.init) ?? ""])
    }

    func changes(_ args: AgentRequest) throws -> AgentResponse {
        let invalid = AgentError("cursor_invalid",dm("Dieser Vergleichsstand passt nicht zum Archiv."),3,"status")
        let expired = AgentError("cursor_expired",dm("Der Vergleichsstand ist abgelaufen."),3,"status")
        guard let db = database, let previous = args.since, let fields = token.open("c_", previous),
              fields.count == 4, fields[0] == db.archiveID, let start = Int(fields[1]), let at = Int(fields[2]), at <= now else { throw invalid }
        guard now - at <= 7 * 86400,
              let row = try db.rows("SELECT scanAt,probeAt FROM snapshots WHERE revision=?", [String(start)]).first else { throw expired }
        guard let end = try revision(), let cursor = try currentCursor() else {
            throw AgentError("snapshot_pending",dm("Die App veröffentlicht gerade einen neuen Stand."),4,"status")
        }
        let old = try db.items(at: start), new = try db.items(at: end)
        let from = Int(row[1]) ?? Int(row[0])
        var events: [DeltaEvent] = []
        var warnings: [String] = []
        if start != end {
            if let scan, let before = Int(row[0]).flatMap(archive.scan), before.root == scan.root {
                let comparison = compare(after: scan, before: before)
                let gaps = before.denied + scan.denied
                let partial = before.incomplete || scan.incomplete || before.deniedCount != before.denied.count || scan.deniedCount != scan.denied.count
                for item in comparison.coverage {
                    events.append(DeltaEvent(path:item.path,event:"coverageChanged",amount:nil,quality:"unknown",source:item.change))
                }
                let roots = Set(old.keys).union(new.keys).filter { $0.hasPrefix("p") }.map { String($0.dropFirst()) }
                let outer = roots.filter { path in !roots.contains { $0 != path && isUnder(path,$0) } }
                for change in comparison.changes {
                    if outer.contains(where: { isUnder(change.path,$0) }) { continue }
                    let safe = !partial && !gaps.contains { overlaps(change.path,$0.path) }
                    let depth = change.path.split(separator:"/").count - (scan.root ?? "/").split(separator:"/").count
                    let absence = safe && change.kind == "dir" && (1...2).contains(depth)
                    let event: String
                    if !safe { event = "unknown" }
                    else if change.gone { event = absence ? "removed" : "unknown" }
                    else if change.approx { event = absence ? "created" : "firstObserved" }
                    else { event = change.amount > 0 ? "grew" : "shrank" }
                    events.append(DeltaEvent(path:change.path,event:event,amount:event == "unknown" ? nil : change.amount,
                        quality:event == "unknown" ? "unknown" : change.approx && !absence ? "estimated" : "measured",source:"scan"))
                }
                // Compare absolute root values at both endpoints. Never sum successive probes.
                for path in outer {
                    func value(_ items: [String:SnapshotItem], _ scan: Scan) -> Int64? {
                        if let probe = items["p" + path] { return probe.bytes }
                        if items.keys.contains(where: { $0.hasPrefix("p") && isUnder(String($0.dropFirst()),path) }) { return nil }
                        return scan.entries.first { $0.path == path }?.bytes
                    }
                    guard !partial, !gaps.contains(where: { overlaps(path,$0.path) }),
                          let a = value(old,before), let b = value(new,scan) else {
                        if old["p"+path] != new["p"+path] {
                            events.append(DeltaEvent(path:path,event:"unknown",amount:nil,quality:"unknown",source:"probe"))
                        }
                        continue
                    }
                    if b != a { events.append(DeltaEvent(path:path,event:b > a ? "grew" : "shrank",amount:b-a,quality:"measured",source:"probe")) }
                }
            } else { warnings.append("path_baseline_missing") }
            for (key,item) in new where key.hasPrefix("c") && old[key]?.state != item.state {
                let event = item.state == "protected" ? "nowProtected" : item.state == "returned" ? "returned" : "nowCandidate"
                events.append(DeltaEvent(path:String(key.dropFirst()),event:event,amount:nil,quality:"unknown",source:"evidence"))
            }
        }
        events.sort {
            let a = ($0.amount ?? 0).magnitude, b = ($1.amount ?? 0).magnitude
            return a == b ? ($0.path,$0.event) < ($1.path,$1.event) : a > b
        }
        var result = try page(events,request:args,binding:"changes\(start)/\(end)",token:token) { $0.object }
        result["from"] = at
        result["to"] = now
        result["previousCursor"] = previous
        result["cursor"] = cursor
        result["freeDelta"] = nullable(Int64(fields[3]).flatMap { initial in free.map { $0 - initial } })
        result["pathFrom"] = nullable(from)
        result["incidentIDs"] = try db.incidentIDs(at,now)
        result["pathTo"] = nullable(latestPathAt)
        result["scanFrom"] = nullable(Int(row[0]))
        result["scanTo"] = nullable(scan?.at)
        result["pendingFreeLoss"] = nullable(pending)
        result["totals"] = Dictionary(grouping:events,by:\.event).mapValues(\.count)
        result["quality"] = ["freeDelta":"APFS/measured@from..to","pendingFreeLoss":"APFS/unknown cause/pathTo..to"]
        return AgentResponse(result,warnings:warnings)
    }
}
