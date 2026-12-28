import Foundation

/// A delivery receipt proves transport, not that two halves belonged together.
struct HookCoverage {
    let completeTurns, brokenTurns, openTurns, neutralTurns: Int
    var consistent: Bool { completeTurns > 0 && brokenTurns == 0 }

    // One row per tool before the step join. Session and run IDs are unique.
    // The final count uses the (runID,toolKey) index to catch hidden orphan steps.
    static let query = """
        WITH events AS (
          SELECT sessionID,turnKey,rootKey,toolKey,phase,seq,occurredAt,state,code
          FROM hook_events WHERE client=?1 AND occurredAt BETWEEN ?2 AND ?3
        ), tools AS (
          SELECT sessionID,turnKey,rootKey,toolKey,
            min(CASE WHEN phase='begin' THEN seq END) AS firstSeq,
            max(CASE WHEN phase='end' THEN seq END) AS lastSeq,
            sum(phase='begin') AS begins,sum(phase='end') AS ends,
            sum(phase='step_begin') AS pres,sum(phase='step_end') AS posts,
            min(CASE WHEN phase='step_begin' THEN seq END) AS preSeq,
            max(CASE WHEN phase='step_end' THEN seq END) AS postSeq,
            min(CASE WHEN phase='step_begin' THEN occurredAt END) AS preAt,
            max(CASE WHEN phase='step_end' THEN occurredAt END) AS postAt,
            max(state IS NOT 'acknowledged' OR coalesce(code,'')<>'' OR seq IS NULL OR phase IS NULL
                OR ((phase IN ('step_begin','step_end')) != (coalesce(toolKey,'')<>''))) AS bad
          FROM events GROUP BY sessionID,turnKey,rootKey,toolKey
        ), turns AS (
          SELECT t.sessionID,t.turnKey,t.rootKey,s.client,s.state,s.heartbeatAt,s.endedAt AS sessionEnd,
            r.id AS runID,r.endedAt AS runEnd,
            min(firstSeq) AS firstSeq,max(lastSeq) AS lastSeq,sum(begins) AS begins,sum(ends) AS ends,
            min(preSeq) AS firstPre,max(coalesce(postSeq,preSeq)) AS lastTool,
            sum(pres) AS expected,sum(pres-posts) AS unfinished,
            max(bad OR (pres+posts>0 AND
              (pres<>1 OR posts>1 OR k.stepID IS NULL OR k.startedAt IS NOT preAt
               OR k.endedAt IS NOT postAt OR (posts=1 AND (preSeq>=postSeq OR k.coverage='baseline_missing'))))) AS invalid,
            count(*) OVER (PARTITION BY t.sessionID) AS owners
          FROM tools t
          LEFT JOIN sessions s ON s.id=t.sessionID
          LEFT JOIN runs r ON r.sessionID=s.id
          LEFT JOIN run_steps k ON k.runID=r.id AND k.toolKey=t.toolKey AND k.basis='hook'
          GROUP BY t.sessionID,t.turnKey,t.rootKey
        ), perTurn AS MATERIALIZED (
          SELECT CASE
            WHEN invalid IS NOT 0 OR owners<>1 OR client IS NOT ?1 OR coalesce(sessionID,'')=''
              OR coalesce(turnKey,'')='' OR coalesce(rootKey,'')='' OR runID IS NULL
              OR (client<>'claude' AND begins>1)
              OR firstSeq>=firstPre OR lastTool>=lastSeq
              OR expected<>(SELECT count(*) FROM run_steps k WHERE k.runID=turns.runID AND k.basis='hook') THEN 0
            WHEN begins=0 THEN CASE WHEN ends=1 AND unfinished=0 AND sessionEnd IS NOT NULL
              AND runEnd IS NOT NULL AND state<>'active' AND 1=(
                SELECT count(*) FROM hook_events h INDEXED BY hook_turn
                WHERE h.turnKey=turns.turnKey AND h.client=?1 AND h.sessionID=turns.sessionID
                  AND h.rootKey=turns.rootKey AND h.phase='begin' AND h.occurredAt<?2
                  AND h.seq<coalesce(firstPre,lastSeq) AND h.state='acknowledged'
                  AND coalesce(h.code,'')='' AND coalesce(h.toolKey,'')=''
              ) THEN 3 ELSE 0 END
            WHEN ends=1 AND firstSeq<lastSeq AND sessionEnd IS NOT NULL AND runEnd IS NOT NULL AND state<>'active'
              AND unfinished=0 THEN CASE WHEN expected>0 THEN 1 ELSE 3 END
            WHEN ends=0 AND sessionEnd IS NULL AND runEnd IS NULL AND state='active' AND expected>0
              AND heartbeatAt BETWEEN CAST(?3 AS INTEGER)-299 AND CAST(?3 AS INTEGER) THEN 2
            ELSE 0 END AS status FROM turns
        )
        SELECT sum(status=1),sum(status=0),sum(status=2),sum(status=3) FROM perTurn
        """

    static func withoutSteps(_ db: AgentStore,client: String,since: Int,through: Int) throws -> Int {
        let count = try db.scalar("""
                SELECT count(*) FROM sessions s JOIN runs r ON r.sessionID=s.id
                WHERE s.client=? AND s.endedAt IS NULL AND s.state='active'
                  AND s.heartbeatAt BETWEEN ? AND ? AND NOT EXISTS
                  (SELECT 1 FROM run_steps t WHERE t.runID=r.id AND basis='hook')
                """,[client,String(max(since,through-299)),String(through)])
        return Int(count ?? "") ?? 0
    }

    static func read(_ db: AgentStore,client: String,since: Int,through: Int) throws -> HookCoverage {
        let row = try db.rows(query,[client,String(since),String(through)])[0]
        return Self(completeTurns:Int(row[0]) ?? 0,brokenTurns:Int(row[1]) ?? 0,
                    openTurns:Int(row[2]) ?? 0,neutralTurns:Int(row[3]) ?? 0)
    }
}

/// The queue is a second view of the same deliveries. Only unmatched IDs
/// extend the database count, regardless of how many copies were queued.
struct HookBacklog {
    let missing: [HookDelivery]
    let valid: Bool

    init(_ db: AgentStore,queue: [HookDelivery]?) throws {
        var unique = [String:HookDelivery](), readable = queue != nil
        for item in queue ?? [] {
            if let previous = unique[item.eventID] {
                if try encoded(previous) != encoded(item) { readable = false }
            } else { unique[item.eventID] = item }
        }
        let ids = Array(unique.keys)
        for start in stride(from:0,to:ids.count,by:400) {
            let batch = Array(ids[start..<min(start+400,ids.count)])
            let marks = Array(repeating:"?",count:batch.count).joined(separator:",")
            for row in try db.rows("SELECT eventID,payloadDigest FROM hook_events WHERE eventID IN (\(marks))",batch) {
                if try unique[row[0]]?.payloadDigest() != row[1] { readable = false }
                unique[row[0]] = nil
            }
        }
        missing = Array(unique.values)
        valid = readable
    }
}
