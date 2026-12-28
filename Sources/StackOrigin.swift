import Foundation

/// During whose tasks a stack grows. An observation about times and folders, never a proof for a removal.
struct StackOrigin: Codable, Equatable {
    /// codex, claude or another known client.
    let client: String
    let tasks: Int
    /// New packages of the last 30 days: how many arrived while such a task worked here, and of how many.
    let count, of: Int
    let bytes: Int64
    var perTask: Int64 { tasks > 0 ? bytes/Int64(tasks):0 }

    static let days = 30

    static func read(_ stack: Stack,db: AgentStore,now: Int = epoch()) throws -> StackOrigin? {
        let since = now-days*86_400, fresh = stack.members.filter { $0.born >= since }
        guard fresh.count >= 3 else { return nil }
        struct Task { let id, client, root: String; let from, to: Int }
        let tasks = try db.rows("""
            SELECT s.id,s.client,t.canonicalPath,s.startedAt,coalesce(s.endedAt,?) FROM sessions s JOIN session_roots t ON t.sessionID=s.id
            WHERE coalesce(s.endedAt,CAST(? AS INTEGER))>=CAST(? AS INTEGER) AND s.client IS NOT NULL
            """,[String(now),String(now),String(since)]).compactMap { r -> Task? in
                guard let from = Int(r[3]), let to = Int(r[4]) else { return nil }
                return Task(id:r[0],client:r[1],root:r[2],from:from,to:to)
            }
        guard !tasks.isEmpty else { return nil }
        var sums = [String:(ids: Set<String>,count: Int,bytes: Int64)]()
        for m in fresh {
            // Two clients at once in one folder say nothing about who made it.
            let here = tasks.filter { m.born >= $0.from && m.born <= $0.to && isUnder(m.path,$0.root) }
            guard let client = here.first?.client, here.allSatisfy({ $0.client == client }) else { continue }
            var sum = sums[client] ?? ([],0,0)
            sum.ids.formUnion(here.map(\.id)); sum.count += 1; sum.bytes += m.bytes
            sums[client] = sum
        }
        // Only a clear majority is worth a sentence.
        guard let (client,sum) = sums.max(by:{ ($0.value.count,$1.key) < ($1.value.count,$0.key) }), sum.count*2 > fresh.count, sum.count >= 3 else { return nil }
        return StackOrigin(client:client,tasks:sum.ids.count,count:sum.count,of:fresh.count,bytes:sum.bytes)
    }
}

/// What a finished task leaves behind in stacks of its project. Reads the last check, measures nothing.
enum StackAftermath {
    static func read(_ root: String,archive: Archive) -> JSONObject? {
        guard let index = archive.stacks() else { return nil }
        let rules = StackRules.read(archive)
        guard !rules.unreadable else { return nil }
        let near = index.stacks.filter { s in
            !rules.silent.contains(s.id) && (s.sign == .product ? s.members.contains { isUnder($0.path,root) }:isUnder(s.place,root))
        }
        let checks = StackEvidence.accepted(archive,index:index), skips = StackSkip.all(archive)
        let proof = StackEvidence(policy:Protection.read(from:archive.folder),rules:rules,skips:skips,now:epoch())
        var valid = [String:StackCheck]()
        for stack in near { valid[stack.id] = proof.validated(checks[stack.id]?[rules.amount(stack.id)],for:stack) }
        let selected = Set(RecoverySelection.stacks(Array(valid.values)).map(\.stackID))
        let rows = near.compactMap { s -> (Int64,JSONObject)? in
            guard let c = valid[s.id], c.packageID == nil || selected.contains(s.id),
                  let amount = checkedSum([c.gain,c.laterGain]), amount > 0 else { return nil }
            var row: JSONObject = ["stackID":s.id,"title":String(s.title.prefix(48)),"count":s.count,"occupiedBytes":s.bytes,
                                   "readyBytes":c.gain,"readyCount":c.units.count,"waitingBytes":c.laterGain,"waitingCount":c.waits.count,"keepNewest":c.keep]
            row["packageID"] = nullable(c.packageID)
            return (amount,row)
        }.sorted { $0.0 > $1.0 }
        guard !rows.isEmpty, let sum = checkedSum(rows.map(\.0)) else { return nil }
        return ["bytes":sum,"items":rows.prefix(3).map(\.1),"checkedAt":index.scanAt,"confirm":"app",
                "summary":dm("In diesem Projekt sind \(format(sum)) aus älteren Paketen belegt. Lege das Paket nur auf ausdrücklichen Wunsch vor. Der Nutzer entscheidet in DiskMoth, ob er es löscht.")]
    }
}
