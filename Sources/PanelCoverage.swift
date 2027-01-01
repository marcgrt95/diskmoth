import Foundation
import CryptoKit

/// Owned by one Monitor queue. Only the display uses these totals. A session
/// (including ambiguous turns) must never be split between SQL aggregations.
final class PanelCoverage {
    struct Entry {
        let fingerprint: SHA256.Digest
        let rows: [[String]]
        let details: [[String]]
    }
    private var entries = [String:[Int:Entry]]()
    private(set) var evaluated = 0
    private(set) var details = [[String]]()

    private final class Batch {
        var hash = SHA256()
        var ids = [Int64]()
        var starts = Set<String>()
        var later = Set<String>()
        var laterStarts = Set<String>()
        var sessions = Set<String>()
    }

    func read(_ db: AgentStore,client: String,since: Int,through: Int,update: Int?,
              sql: String) throws -> [[String]] {
        details.removeAll(keepingCapacity:true)
        let batches = (0..<128).map { _ in Batch() }
        func group(_ id: String) -> Batch { batches[id.hashValue & 127] }
        let first = min(since,update ?? since)
        // Stream the dependencies under the caller's savepoint. Never collect
        // raw payloads or sort the week's events in memory. Include the two
        // boundary memberships, not the clock or a file modification date.
        try db.visitCoverage("""
            SELECT sessionID,rowid,json_array(sessionID,turnKey,rootKey,toolKey,phase,seq,occurredAt,state,code,
                clientVersion,attempts,updatedAt,occurredAt>=?4,occurredAt>=?5),
                (phase='begin' AND seq=1),occurredAt>=?6
            FROM hook_events INDEXED BY hook_time WHERE client=?1 AND occurredAt BETWEEN ?2 AND ?3
            """,[client,String(first),String(through),String(since),String(update ?? since),String(max(since,update ?? since))]) {
                id,row,data,start,later in
                let batch = group(id)
                batch.ids.append(row)
                batch.sessions.insert(id)
                if start { batch.starts.insert(id) }
                if later {
                    batch.later.insert(id)
                    if start { batch.laterStarts.insert(id) }
                }
                batch.hash.update(bufferPointer:data)
            }
        // Extra steps without receipts, closed runs and heartbeat expiry also
        // affect the verdict. A missing owner must remain distinguishable.
        try db.visitCoverage("""
            SELECT s.id,0,json_array(s.id,s.client,s.state,s.endedAt,
              s.state='active' AND s.heartbeatAt BETWEEN ?1 AND ?2,r.id,r.endedAt,k.stepID,k.basis,k.toolKey,k.startedAt,k.endedAt,k.coverage),0,0
            FROM sessions s LEFT JOIN runs r ON r.sessionID=s.id LEFT JOIN run_steps k ON k.runID=r.id
            """,[String(through-299),String(through)]) { id,_,data,_,_ in
                let batch = group(id)
                if batch.sessions.contains(id) { batch.hash.update(bufferPointer:data) }
            }
        var result = [[String]](), next = [Int:Entry]()
        let key = client + (update == nil ? "-single":"-both")
        let parameter = update == nil ? "?4":"?5"
        let query = sql.replacingOccurrences(of:"FROM hook_events WHERE client=?1",with:
            "FROM hook_events NOT INDEXED WHERE rowid IN (SELECT value FROM json_each(\(parameter))) AND client=?1")
        guard query != sql else { throw AgentError.store }
        for (index,batch) in batches.enumerated() where !batch.ids.isEmpty {
            let hash = batch.hash.finalize()
            // Truncated turns can depend on older arrivals outside both
            // windows. Always resolve those against the current snapshot.
            let reusable = batch.sessions == batch.starts && batch.later == batch.laterStarts && !batch.sessions.contains("")
            let entry: Entry
            if reusable,let old = entries[key]?[index],old.fingerprint == hash {
                entry = old
            } else {
                var args = [client,String(since),String(through)]
                if let update { args.append(String(update)) }
                args.append(try encoded(batch.ids))
                let summary = try db.rows("""
                    SELECT state,phase,code,count(*),clientVersion,sum(attempts),min(occurredAt),max(updatedAt)
                    FROM hook_events NOT INDEXED WHERE rowid IN (SELECT value FROM json_each(?))
                    GROUP BY state,phase,code,clientVersion,occurredAt<CAST(? AS INTEGER)
                    """,[args.last!,String(max(since,update ?? since))])
                entry = Entry(fingerprint:hash,rows:try db.rows(query,args),details:summary)
                evaluated += 1
            }
            details.append(contentsOf:entry.details)
            if reusable { next[index] = entry }
            if result.isEmpty { result = entry.rows; continue }
            for (i,r) in entry.rows.enumerated() {
                if r[5].isEmpty && r[9].isEmpty { continue }
                if result[i][9].isEmpty { result[i] = r; continue }
                for j in [0,1,2,3,4,7,9,10,11,12] {
                    result[i][j] = String((Int(result[i][j]) ?? 0) + (Int(r[j]) ?? 0))
                }
                result[i][5] = min(result[i][5],r[5])
                result[i][6] = max(result[i][6],r[6])
                for j in [8,13] { result[i][j] = String(max(Int(result[i][j]) ?? 0,Int(r[j]) ?? 0)) }
            }
        }
        entries[key] = next
        if result.isEmpty {
            var args = [client,String(since),String(through)]
            if let update { args.append(String(update)) }
            return try db.rows(sql,args)
        }
        return result
    }
}
