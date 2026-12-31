import Foundation

enum Decision {
    static func read(_ operation: Operation, _ args: JSONObject) -> JSONObject? {
        guard !operation.writes, args["fresh"] == nil, args["refresh"] == nil,
              (try? ToolRegistry.validate(operation,args)) != nil else { return nil }
        return ["effect":"read","operation":operation.rawValue,"args":args]
    }

    static func make(_ id: String, _ at: Int?, _ state: String, _ reason: String, _ text: String,
                     _ fields: JSONObject, next: JSONObject? = nil, check: Int? = nil) -> JSONObject {
        let common: JSONObject = ["schema":1,"subjectID":id,"observedAt":nullable(at),"state":state,
            "reasonCode":reason,"summary":text,"next":nullable(next),"nextCheckAt":nullable(check)]
        return common.merging(fields) { current,_ in current }
    }
}

extension AgentStore {
    static let traceSchema = [
        """
        CREATE TABLE IF NOT EXISTS contact_checks(
          sessionID TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE,
          blocker TEXT NOT NULL,lastCheckedAt INTEGER,nextCheckAt INTEGER,revision INTEGER DEFAULT 1)
        """,
        """
        CREATE TABLE IF NOT EXISTS hook_events(
          eventID TEXT PRIMARY KEY, client TEXT NOT NULL CHECK(client IN ('claude','codex')),clientVersion TEXT,
          turnKey TEXT NOT NULL,toolKey TEXT,phase TEXT CHECK(phase IN ('begin','step_begin','step_end','end')),
          seq INTEGER,occurredAt INTEGER,receivedAt INTEGER,rootKey TEXT,payloadDigest TEXT NOT NULL,
          sessionID TEXT REFERENCES sessions ON DELETE SET NULL,
          state TEXT CHECK(state IN ('received','attached','recorded','acknowledged','retry_wait','ambiguous','failed')),
          attempts INTEGER,code TEXT,nextRetryAt INTEGER,revision INTEGER DEFAULT 1,updatedAt INTEGER)
        """,
        "CREATE INDEX IF NOT EXISTS hook_pending ON hook_events(state,nextRetryAt)",
        "CREATE INDEX IF NOT EXISTS hook_turn ON hook_events(turnKey,seq)",
        "CREATE INDEX IF NOT EXISTS hook_time ON hook_events(client,occurredAt)",
        """
        CREATE TABLE IF NOT EXISTS run_steps(
          stepID TEXT PRIMARY KEY,runID TEXT REFERENCES runs ON DELETE CASCADE,toolKey TEXT,task TEXT,variant TEXT,
          platform TEXT,configuration TEXT,toolVersion TEXT,basis TEXT,startedAt INTEGER,endedAt INTEGER,outcome TEXT,
          coverage TEXT CHECK(coverage IN ('missing_end','baseline_missing','partial','exact','shared','no_output','unknown')),
          revision INTEGER DEFAULT 1,updatedAt INTEGER,UNIQUE(runID,toolKey))
        """,
        """
        CREATE TABLE IF NOT EXISTS output_traces(
          stepID TEXT REFERENCES run_steps ON DELETE CASCADE,pathKey TEXT,objectID TEXT,generation TEXT,rootKey TEXT,
          relativePath TEXT,beforeBytes INTEGER,afterBytes INTEGER,
          relation TEXT CHECK(relation IN ('exact','descendant','time_only','conflicting','unknown')),
          evidence TEXT CHECK(evidence IN ('declared','verified','writable_open','observed')),
          writerKey TEXT,firstAt INTEGER,lastAt INTEGER,conflict TEXT,artifactID TEXT,change TEXT,
          revision INTEGER DEFAULT 1,updatedAt INTEGER,PRIMARY KEY(stepID,pathKey,generation))
        """,
        "CREATE INDEX IF NOT EXISTS trace_time ON output_traces(lastAt)",
        "CREATE INDEX IF NOT EXISTS trace_path ON output_traces(pathKey,lastAt)",
        """
        CREATE TABLE IF NOT EXISTS run_windows(
          runID TEXT REFERENCES runs ON DELETE CASCADE,rootID TEXT,fromSeq INTEGER,toSeq INTEGER,
          fromAt INTEGER,toAt INTEGER,sharing TEXT CHECK(sharing IN ('exclusive','shared','uncertain')),
          peerCount INTEGER,sampleCount INTEGER,maxGap INTEGER,startBytes INTEGER,minimumBytes INTEGER,
          maximumBytes INTEGER,endBytes INTEGER,coverage TEXT,reason TEXT,bootID TEXT,identity TEXT,
          revision INTEGER DEFAULT 1,updatedAt INTEGER,PRIMARY KEY(runID,rootID,fromSeq))
        """,
        """
        CREATE TABLE IF NOT EXISTS run_quality(
          runID TEXT PRIMARY KEY REFERENCES runs ON DELETE CASCADE,rootQuality TEXT,containerQuality TEXT,
          attributionQuality TEXT,phaseKey TEXT,isolatedSeconds INTEGER,sharedSeconds INTEGER,uncertainSeconds INTEGER,
          blockers TEXT,revision INTEGER DEFAULT 1,updatedAt INTEGER,cohortKey TEXT,cohortID TEXT,cohortPeak INTEGER,localPeak INTEGER)
        """,
        "CREATE INDEX IF NOT EXISTS phase_quality ON run_quality(phaseKey,containerQuality)",
        """
        CREATE TABLE IF NOT EXISTS loss_episodes(
          id TEXT PRIMARY KEY,containerID TEXT,bootID TEXT,fromAt INTEGER,lowAt INTEGER,toAt INTEGER,
          freeStart INTEGER,freeMinimum INTEGER,freeEnd INTEGER,trigger TEXT,scanFrom INTEGER,scanTo INTEGER,
          state TEXT CHECK(state IN ('observing','awaiting_scan','partial','closed')),coverage TEXT,reason TEXT,
          nextCheckAt INTEGER,revision INTEGER DEFAULT 1,updatedAt INTEGER,round INTEGER DEFAULT 0)
        """,
        "CREATE INDEX IF NOT EXISTS loss_time ON loss_episodes(containerID,fromAt)",
        """
        CREATE TABLE IF NOT EXISTS loss_points(
          episodeID TEXT REFERENCES loss_episodes ON DELETE CASCADE, at INTEGER,free INTEGER,PRIMARY KEY(episodeID,at))
        """,
        """
        CREATE TABLE IF NOT EXISTS loss_intervals(
          episodeID TEXT REFERENCES loss_episodes ON DELETE CASCADE,seq INTEGER,startAt INTEGER,endAt INTEGER,
          basis TEXT,freeLoss INTEGER,visibleDelta INTEGER,otherDelta INTEGER,residual INTEGER,quality TEXT,
          coverageCode TEXT,freeStart INTEGER,freeEnd INTEGER,PRIMARY KEY(episodeID,seq))
        """,
        """
        CREATE TABLE IF NOT EXISTS loss_roots(
          episodeID TEXT,seq INTEGER,pathKey TEXT,objectID TEXT,generation TEXT,before INTEGER,peak INTEGER,
          after INTEGER,relation TEXT,source TEXT,confidence TEXT,writerKey TEXT,stepID TEXT,reason TEXT,
          path TEXT,PRIMARY KEY(episodeID,seq,pathKey),
          FOREIGN KEY(episodeID,seq) REFERENCES loss_intervals ON DELETE CASCADE)
        """
    ]

    func pruneTraces(_ now: Int) throws {
        let pages = Int(try scalar("PRAGMA page_count") ?? "") ?? 0
        let size = Int(try scalar("PRAGMA page_size") ?? "") ?? 0
        let unused = Int(try scalar("PRAGMA freelist_count") ?? "") ?? 0
        let pressure = (pages-unused) * size >= 52 * 1024 * 1024
        let details = String(now - (pressure ? 1:7) * 86400)
        // Apply the same sample limit to legacy terminal steps without a
        // start. These cannot participate in peer matching (NULL startedAt).
        // Keep registered, disputed, declared and pending-review evidence.
        if pressure {
            try run("""
              DELETE FROM output_traces WHERE rowid IN (
                SELECT rid FROM (
                  SELECT t.rowid AS rid, row_number() OVER
                    (PARTITION BY t.stepID ORDER BY t.pathKey,t.generation) AS n
                  FROM output_traces t JOIN run_steps s ON s.stepID=t.stepID
                  WHERE s.basis='hook' AND s.startedAt IS NULL AND s.endedAt IS NOT NULL
                    AND t.change='firstObserved' AND t.beforeBytes IS NULL
                    AND t.artifactID IS NULL AND t.relation='unknown' AND t.evidence='observed'
                    AND t.conflict IS NULL AND s.runID NOT IN (
                      SELECT src.runID FROM artifact_sources src JOIN artifacts a ON a.id=src.artifactID
                      WHERE a.reviewState='pending' AND src.runID IS NOT NULL)
                ) WHERE n>32)
              """)
        }
        // Unmatched begin packets also exist as indexed rows, especially for
        // partial input. Wait beyond the 24-hour delivery window. Keep actual
        // changes, registered artifacts and runs awaiting review.
        let cutoff = String(now - (pressure ? 86400 : 7 * 86400))
        try run("""
          DELETE FROM output_traces
          WHERE change='baseline' AND artifactID IS NULL AND lastAt<?
            AND stepID IN (
              SELECT s.stepID FROM run_steps s JOIN runs r ON r.id=s.runID
              WHERE s.basis='hook' AND r.endedAt<? AND s.updatedAt<?
                AND r.id NOT IN (SELECT src.runID FROM artifact_sources src
                  JOIN artifacts a ON a.id=src.artifactID
                  WHERE a.reviewState='pending' AND src.runID IS NOT NULL))
          """,[cutoff,cutoff,cutoff])
        if try scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='hook_baselines'") != nil {
            try run("DELETE FROM hook_baselines WHERE stepID IN (SELECT s.stepID FROM run_steps s JOIN runs r ON s.runID=r.id WHERE (r.endedAt IS NOT NULL AND s.updatedAt<?) OR s.updatedAt<?)",[details,String(now-7*86400)])
        }
        try run("DELETE FROM loss_points WHERE at<?",[details])
        try run("DELETE FROM loss_roots WHERE episodeID IN (SELECT id FROM loss_episodes WHERE toAt<? AND state IN ('closed','partial'))",[details])
        try run("DELETE FROM loss_episodes WHERE toAt<? AND state IN ('closed','partial')",[String(now-30*86400)])
        try run("DELETE FROM hook_events WHERE receivedAt<? AND state IN ('acknowledged','failed','ambiguous')",[String(now-30*86400)])
        try run("""
          UPDATE output_traces SET relativePath=NULL,objectID=NULL WHERE lastAt<? AND artifactID IS NULL
          AND relativePath IS NOT NULL AND stepID IN
          (SELECT s.stepID FROM run_steps s JOIN runs r ON r.id=s.runID WHERE r.endedAt IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM artifact_sources src JOIN artifacts a ON a.id=src.artifactID
                           WHERE src.runID=r.id AND a.reviewState='pending'))
          """,[details])
    }
}
