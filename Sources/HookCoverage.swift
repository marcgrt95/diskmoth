import Foundation

/// A delivery receipt proves transport, not that two halves belonged together.
struct HookCoverage {
    let completeTurns, brokenTurns, openTurns, neutralTurns: Int
    var consistent: Bool { completeTurns > 0 && brokenTurns == 0 }

    let sessions: Int
    /// Exact phase counts are sufficient only for a uniform, acknowledged
    /// history. Mixed versions, codes or states require the detailed report.
    struct Receipts {
        let version: String
        let counts: [Int]
        let retries: Int
        let last: Int
    }
    let receipts: Receipts?

    // A session with a single identity and tool needs only one grouping.
    // Split ambiguous identities and multiple tools before joining the steps.
    // The guard skips that second scan altogether when there is nothing to split.
    private static let columns = "sessionID,turnKey,rootKey,toolKey,phase,seq,occurredAt,state,code,clientVersion,attempts,updatedAt"
    private static func aggregate(from start: String) -> String {
        """
        WITH events AS NOT MATERIALIZED (
          SELECT * FROM source WHERE occurredAt>=\(start)
        ), grouped AS (
          SELECT sessionID,min(turnKey) AS turnKey,min(rootKey) AS rootKey,min(toolKey) AS toolKey,
            sessionID IS NULL OR min(turnKey)<>max(turnKey) OR count(rootKey)<>count(*)
              OR min(rootKey)<>max(rootKey) OR coalesce(min(toolKey)<>max(toolKey),0) AS multiple,
            min(seq) FILTER (WHERE phase='begin') AS firstSeq,
            max(seq) FILTER (WHERE phase='begin') AS lastBegin,
            max(seq) FILTER (WHERE phase='end') AS lastSeq,
            count(*) FILTER (WHERE phase='begin') AS begins,count(*) FILTER (WHERE phase='end') AS ends,
            count(*) FILTER (WHERE phase='step_begin') AS pres,count(*) FILTER (WHERE phase='step_end') AS posts,
            min(seq) FILTER (WHERE phase='step_begin') AS firstPre,
            max(seq) FILTER (WHERE phase IN ('step_begin','step_end')) AS lastTool,
            min(occurredAt) FILTER (WHERE phase='step_begin') AS preAt,
            max(occurredAt) FILTER (WHERE phase='step_end') AS postAt,
            min(coalesce(clientVersion,'')) AS low,max(coalesce(clientVersion,'')) AS high,
            sum(attempts) AS tries,max(updatedAt) AS stamp,
            count(*) FILTER (WHERE state IS NOT 'acknowledged' OR coalesce(code,'')<>'' OR seq IS NULL OR phase IS NULL
                OR rootKey IS NULL OR toolKey IS '' OR ((phase IN ('step_begin','step_end')) != (toolKey IS NOT NULL))) AS bad
          FROM events GROUP BY sessionID
        ), expanded AS (
          SELECT sessionID,turnKey,rootKey,toolKey,phase,seq,occurredAt,state,code FROM (SELECT 1 FROM grouped WHERE multiple LIMIT 1) CROSS JOIN events
          WHERE sessionID IS NULL OR sessionID IN (SELECT sessionID FROM grouped WHERE multiple)
          UNION ALL
          -- A turn starts at sequence 1. A gap alone is harmless. Only
          -- actual matching receipts before the window make a turn neutral.
          SELECT h.sessionID,h.turnKey,h.rootKey,h.toolKey,h.phase,h.seq,h.occurredAt,h.state,h.code
          FROM grouped g CROSS JOIN hook_events h INDEXED BY hook_turn
          WHERE (g.begins=0 OR g.firstSeq>1) AND h.turnKey=g.turnKey AND h.client=?1
            AND h.sessionID=g.sessionID AND h.occurredAt<=?3
            AND (NOT g.multiple OR h.occurredAt<\(start))
        ), tools AS (
          SELECT sessionID,turnKey,rootKey,toolKey,
            max(occurredAt<\(start)) AS prior,
            max(seq) FILTER (WHERE phase='begin') AS lastBegin,
            min(CASE WHEN phase='begin' THEN seq END) AS firstSeq,
            max(CASE WHEN phase='end' THEN seq END) AS lastSeq,
            sum(phase='begin') AS begins,sum(phase='end') AS ends,
            sum(phase='step_begin') AS pres,sum(phase='step_end') AS posts,
            min(CASE WHEN phase='step_begin' THEN seq END) AS preSeq,
            max(CASE WHEN phase='step_end' THEN seq END) AS postSeq,
            min(CASE WHEN phase='step_begin' THEN occurredAt END) AS preAt,
            max(CASE WHEN phase='step_end' THEN occurredAt END) AS postAt,
            max(state IS NOT 'acknowledged' OR coalesce(code,'')<>'' OR seq IS NULL OR phase IS NULL
                OR toolKey IS '' OR ((phase IN ('step_begin','step_end')) != (toolKey IS NOT NULL))) AS bad
          FROM expanded GROUP BY sessionID,turnKey,rootKey,toolKey
        ), turns AS (
          SELECT t.sessionID,t.turnKey,t.rootKey,s.client,s.state,s.heartbeatAt,s.endedAt AS sessionEnd,
            r.id AS runID,r.endedAt AS runEnd,
            firstSeq,lastSeq,lastBegin,0 AS prior,begins,ends,firstPre,lastTool,pres AS expected,pres-posts AS unfinished,
            bad OR (pres+posts>0 AND
              (pres<>1 OR posts>1 OR k.stepID IS NULL OR k.basis IS NOT 'hook' OR k.startedAt IS NOT preAt
               OR k.endedAt IS NOT postAt OR (posts=1 AND (firstPre>=lastTool OR k.coverage IS 'baseline_missing')))) AS invalid,
            1 AS owners
          FROM grouped t
          LEFT JOIN sessions s ON s.id=t.sessionID
          LEFT JOIN runs r ON r.sessionID=s.id
          LEFT JOIN run_steps k ON k.runID=r.id AND k.toolKey=t.toolKey
          WHERE NOT multiple AND begins>0 AND coalesce(firstSeq,0)<=1
          UNION ALL
          SELECT t.sessionID,t.turnKey,t.rootKey,s.client,s.state,s.heartbeatAt,s.endedAt AS sessionEnd,
            r.id AS runID,r.endedAt AS runEnd,
            min(firstSeq) AS firstSeq,max(lastSeq) AS lastSeq,max(lastBegin),max(prior),sum(begins) AS begins,sum(ends) AS ends,
            min(preSeq) AS firstPre,max(coalesce(postSeq,preSeq)) AS lastTool,
            sum(pres) AS expected,sum(pres-posts) AS unfinished,
            max(bad OR (pres+posts>0 AND
              (pres<>1 OR posts>1 OR k.stepID IS NULL OR k.basis IS NOT 'hook' OR k.startedAt IS NOT preAt
               OR k.endedAt IS NOT postAt OR (posts=1 AND (preSeq>=postSeq OR k.coverage IS 'baseline_missing'))))) AS invalid,
            count(*) OVER (PARTITION BY t.sessionID) AS owners
          FROM tools t
          LEFT JOIN sessions s ON s.id=t.sessionID
          LEFT JOIN runs r ON r.sessionID=s.id
          LEFT JOIN run_steps k ON k.runID=r.id AND k.toolKey=t.toolKey
          GROUP BY t.sessionID,t.turnKey,t.rootKey
        ), perTurn AS MATERIALIZED (
          SELECT CASE
            WHEN invalid IS NOT 0 OR owners<>1 OR client IS NOT ?1 OR coalesce(sessionID,'')=''
              OR coalesce(turnKey,'')='' OR coalesce(rootKey,'')='' OR runID IS NULL
              OR begins=0 OR (client<>'claude' AND begins>1)
              OR firstSeq>=firstPre OR lastTool>=lastSeq
              OR expected<>(SELECT count(*) FROM run_steps k WHERE k.runID=turns.runID AND k.basis='hook') THEN 0
            WHEN ends=1 AND lastBegin<lastSeq AND sessionEnd IS NOT NULL AND runEnd IS NOT NULL AND state<>'active'
              AND unfinished=0 THEN CASE WHEN expected>0 AND prior=0 THEN 1 ELSE 3 END
            WHEN ends=0 AND sessionEnd IS NULL AND runEnd IS NULL AND state='active' AND expected>0
              AND heartbeatAt BETWEEN CAST(?3 AS INTEGER)-299 AND CAST(?3 AS INTEGER) THEN 2
            ELSE 0 END AS status FROM turns
        )
        SELECT * FROM (SELECT sum(status=1),sum(status=0),sum(status=2),sum(status=3) FROM perTurn)
        CROSS JOIN (SELECT count(sessionID),min(low),max(high),sum(tries),max(stamp),
                    sum(begins),sum(pres),sum(posts),sum(ends),coalesce(max(bad),0) FROM grouped)
        """

    }

    static let query = """
        WITH source AS NOT MATERIALIZED (
          SELECT \(columns) FROM hook_events WHERE client=?1 AND occurredAt BETWEEN ?2 AND ?3
        ), history AS (\(aggregate(from:"?2")))
        SELECT * FROM history
        """

    // One raw read even when the update and the historical period differ.
    private static let comparison = """
        WITH source AS MATERIALIZED (
          SELECT \(columns) FROM hook_events WHERE client=?1
          AND occurredAt BETWEEN min(CAST(?2 AS INTEGER),CAST(?4 AS INTEGER)) AND ?3
        ), history AS (\(aggregate(from:"?2"))), current AS (\(aggregate(from:"?4")))
        SELECT * FROM history UNION ALL SELECT * FROM current
        """

    static func withoutSteps(_ db: AgentStore,client: String,since: Int,through: Int) throws -> Int {
        let count = try db.scalar("""
                SELECT count(*) FROM sessions s
                WHERE s.client=? AND s.endedAt IS NULL AND s.state='active'
                  AND s.heartbeatAt BETWEEN ? AND ? AND NOT EXISTS
                  (SELECT 1 FROM runs r JOIN run_steps t ON t.runID=r.id WHERE r.sessionID=s.id AND t.basis='hook')
                """,[client,String(max(since,through-299)),String(through)])
        return Int(count ?? "") ?? 0
    }

    static func read(_ db: AgentStore,client: String,since: Int,through: Int) throws -> HookCoverage {
        try periods(db,client:client,since:since,through:through,update:nil).history
    }

    static func periods(_ db: AgentStore,client: String,since: Int,through: Int,update: Int?,cache: PanelCoverage? = nil) throws
            -> (history:HookCoverage,current:HookCoverage) {
        var args = [client,String(since),String(through)]
        if let update { args.append(String(update)) }
        let sql = update == nil ? query:comparison
        let rows = try cache?.read(db,client:client,since:since,through:through,update:update,sql:sql) ?? db.rows(sql,args)
        func counts(_ row: [String]) -> Self {
            let receipts = row[5] == row[6] && row[13] == "0" ?
                Receipts(version:row[5],counts:row[9...12].map { Int($0) ?? 0 },retries:Int(row[7]) ?? 0,last:Int(row[8]) ?? 0):nil
            return Self(completeTurns:Int(row[0]) ?? 0,brokenTurns:Int(row[1]) ?? 0,
                        openTurns:Int(row[2]) ?? 0,neutralTurns:Int(row[3]) ?? 0,sessions:Int(row[4]) ?? 0,receipts:receipts)
        }
        let history = counts(rows[0])
        return (history,rows.count == 1 ? history:counts(rows[1]))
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
