import Foundation

extension AgentStore {
    static let decisionSchema = [
        """
        CREATE TABLE IF NOT EXISTS search_areas(
          areaID TEXT PRIMARY KEY,projectID TEXT,worktreeID TEXT,rootKey TEXT NOT NULL,kind TEXT NOT NULL,provider TEXT,
          latestScan INTEGER,allocatedBytes INTEGER,knownFiles INTEGER,coverage TEXT,lastCompleteAt INTEGER,
          currentFingerprint TEXT,retryAt INTEGER,active INTEGER,details TEXT,UNIQUE(rootKey,kind))
        """,
        """
        CREATE TABLE IF NOT EXISTS search_checks(
          areaID TEXT REFERENCES search_areas ON DELETE CASCADE,subjectKey TEXT,generation TEXT,fingerprint TEXT,
          ruleVersion INTEGER,policyRevision INTEGER,checkedAt INTEGER,outcome TEXT,reason TEXT,missingEvidence TEXT,
          allocatedBytes INTEGER,privateBytes INTEGER,examinedBy TEXT,nextTrigger TEXT,expiresAt INTEGER,
          PRIMARY KEY(areaID,subjectKey,fingerprint,checkedAt))
        """,
        "CREATE INDEX IF NOT EXISTS check_date ON search_checks(areaID,subjectKey,checkedAt)",
        """
        CREATE TABLE IF NOT EXISTS search_exposure(
          areaID TEXT REFERENCES search_areas ON DELETE CASCADE,subjectKey TEXT,generation TEXT,firstShownAt INTEGER,
          lastShownAt INTEGER,shownCount INTEGER,explicitDecision TEXT,untilAt INTEGER,PRIMARY KEY(areaID,subjectKey,generation))
        """,
        """
        CREATE TABLE IF NOT EXISTS review_cases(
          caseID TEXT PRIMARY KEY,rootKey TEXT,pathKey TEXT,generation TEXT,origin TEXT,projectID TEXT,worktreeID TEXT,
          artifactID TEXT,parentCaseID TEXT,manifestDigest TEXT,ruleVersion INTEGER,
          state TEXT CHECK(state IN ('pending','changed','blocked','released','removed')),reason TEXT,
          allocatedBytes INTEGER,privateBytes INTEGER,lastCheckedAt INTEGER,nextEvidence TEXT,path TEXT,purpose TEXT,
          UNIQUE(pathKey,generation,ruleVersion))
        """,
        """
        CREATE INDEX IF NOT EXISTS artifact_reviews_by_path ON artifacts(canonicalPath,lastSeen)
        """,
        """
        CREATE INDEX IF NOT EXISTS review_dates ON review_cases(pathKey,lastCheckedAt)
        """,
        """
        CREATE TABLE IF NOT EXISTS review_parts(
          caseID TEXT REFERENCES review_cases ON DELETE CASCADE,relativeKey TEXT,objectID TEXT,generation TEXT,
          role TEXT,ruleID TEXT,status TEXT,evidenceDigest TEXT,bytes INTEGER,privateBytes INTEGER,reason TEXT,
          PRIMARY KEY(caseID,relativeKey))
        """,
        """
        CREATE TABLE IF NOT EXISTS review_decisions(
          caseID TEXT REFERENCES review_cases ON DELETE CASCADE,generation TEXT,manifestDigest TEXT,ruleVersion INTEGER,
          action TEXT,decidedAt INTEGER,source TEXT,PRIMARY KEY(caseID,generation,manifestDigest,ruleVersion))
        """,
        """
        CREATE TABLE IF NOT EXISTS resolutions(
          id TEXT PRIMARY KEY,requestID TEXT UNIQUE,requestDigest TEXT,containerID TEXT,createdAt INTEGER,baselineFree INTEGER,
          mode TEXT,requestedBytes INTEGER,targetFree INTEGER,filterDigest TEXT,exclusions TEXT,focus TEXT,
          state TEXT CHECK(state IN ('queued','examining','waiting_scan','paused','needs_review','ready','exhausted',
          'executing','measuring','reached','expired','closed')),lastFree INTEGER,measuredAt INTEGER,currentJob TEXT,
          nextCheckAt INTEGER,expiresAt INTEGER,revision INTEGER NOT NULL,snapshot TEXT,reason TEXT)
        """,
        """
        CREATE TABLE IF NOT EXISTS resolution_items(
          resolutionID TEXT REFERENCES resolutions ON DELETE CASCADE,subjectKey TEXT,generation TEXT,areaID TEXT,snapshot TEXT,
          caseID TEXT,candidateID TEXT,stage TEXT,reason TEXT,checkAt INTEGER,privateBytes INTEGER,retainedBytes INTEGER,
          costSeconds INTEGER,nextTrigger TEXT,fingerprint TEXT,allocatedBytes INTEGER,priority INTEGER,selected INTEGER,
          PRIMARY KEY(resolutionID,subjectKey,generation))
        """,
        "CREATE INDEX IF NOT EXISTS target_page ON resolution_items(resolutionID,stage,privateBytes)",
        """
        CREATE TABLE IF NOT EXISTS resolution_plans(
          resolutionID TEXT REFERENCES resolutions ON DELETE CASCADE,planID TEXT UNIQUE,actionID TEXT UNIQUE,snapshot TEXT,
          selectionDigest TEXT,revisionAtPrepare INTEGER,PRIMARY KEY(resolutionID,planID))
        """,
        """
        CREATE TABLE IF NOT EXISTS plan_claims(
          archiveID TEXT,objectID TEXT,generation TEXT,pathKey TEXT,planID TEXT,expiresAt INTEGER,path TEXT,
          PRIMARY KEY(archiveID,objectID))
        """,
        "CREATE INDEX IF NOT EXISTS by_plan ON plan_claims(planID)",
        """
        CREATE TABLE IF NOT EXISTS resolution_steps(
          resolutionID TEXT REFERENCES resolutions ON DELETE CASCADE,seq INTEGER,jobID TEXT,cursor TEXT,filterDigest TEXT,
          examined INTEGER,added INTEGER,blocked INTEGER,skipped INTEGER,state TEXT,code TEXT,
          requestID TEXT UNIQUE,requestDigest TEXT,response TEXT,PRIMARY KEY(resolutionID,seq))
        """,
        """
        CREATE TABLE IF NOT EXISTS action_events(
          actionID TEXT,seq INTEGER,planID TEXT,resolutionID TEXT,candidateID TEXT,pathKey TEXT,generation TEXT,
          kind TEXT,state TEXT,at INTEGER,reason TEXT,evidenceDigest TEXT,episodeID TEXT,
          PRIMARY KEY(actionID,seq),UNIQUE(actionID,candidateID,state))
        """,
        "CREATE INDEX IF NOT EXISTS path_events ON action_events(pathKey,at)",
        """
        CREATE TABLE IF NOT EXISTS action_readings(
          actionID TEXT,phase TEXT,scheduledAt INTEGER,observedAt INTEGER,containerID TEXT,freeBytes INTEGER,
          quality TEXT,reason TEXT,PRIMARY KEY(actionID,phase))
        """
    ]

    // Keep an uncertain journal across upgrades. Even an expired plan is not evidence that a
    // syscall did not start. Do not decode old request payloads as new instructions.
    func restoreUncertainClaims() throws {
        for row in try rows("""
          SELECT i.planID,i.path,i.device,i.inode,i.manifestDigest,p.result FROM plan_items i JOIN plans p ON p.id=i.planID
          WHERE p.state IN ('interrupted','partial')
          """) {
            // Older versions journalled a path in unknown before their first syscall.
            // If that journal cannot be decoded, keep the conservative lock.
            if let old = try? decoded(PreparedPlan.self,row[5]), !old.unknown.contains(row[1]) { continue }
            let identity = try scalar("SELECT archiveID FROM meta WHERE id=1") ?? ""
            try run("INSERT OR IGNORE INTO plan_claims VALUES(?,?,?,?,?,NULL,?)",
                    [identity,digest([row[2],row[3]]),row[4],digest([identity,row[1]]),row[0],row[1]])
        }
    }

    func bindSelection(_ plan: PreparedPlan) throws {
        try guardClaims(plan.items.map(\.path))
        let now = plan.createdAt
        try run("""
          DELETE FROM plan_claims WHERE expiresAt<=? AND planID IN
          (SELECT id FROM plans WHERE state IN ('prepared','queued','expired','cancelled','stale'))
          """,[String(now)])
        let taken = try rows("SELECT path,objectID FROM plan_claims")
        var held = [(String,String)]()
        for item in plan.items {
            let key = digest([String(item.stamp.device),String(item.stamp.inode)])
            let folded = item.path.precomposedStringWithCanonicalMapping.lowercased()
            guard !taken.contains(where:{ $0[1] == key || overlaps(folded,$0[0].precomposedStringWithCanonicalMapping.lowercased()) }),
                  !held.contains(where:{ $0.1 == key || overlaps(folded,$0.0) }) else {
                throw AgentError("candidate_reserved",dm("Ein anderer Plan belegt diese Auswahl."),4)
            }
            held.append((folded,key))
            try run("INSERT INTO plan_claims VALUES(?,?,?,?,?,?,?)",
                    [archiveID,key,item.manifestDigest,digest([archiveID,item.path]),plan.id,String(plan.expiresAt),item.path])
        }
        if let id = plan.resolutionID, let version = plan.resolutionRevision {
            try validTarget(id,revision:version,now:now)
            let ready = try rows("""
              SELECT candidateID FROM resolution_items WHERE resolutionID=? AND snapshot=? AND stage='ready' AND selected=1
              """,[id,plan.snapshotID]).map { $0[0] }
            guard !plan.items.isEmpty, Set(plan.items.map(\.candidateID)).isSubset(of:Set(ready)),
                  try scalar("""
                    SELECT 1 FROM resolution_plans r JOIN plans p ON p.id=r.planID WHERE resolutionID=?
                    AND p.state IN ('prepared','queued','checking','awaitingConfirmation','executing','settling') AND
                    (p.expiresAt>? OR p.state NOT IN ('prepared','queued'))
                    """,[id,String(now)]) == nil else { throw AgentError.conflict }
            try run("INSERT INTO resolution_plans VALUES(?,?,?,?,?,?)",
                    [id,plan.id,plan.actionID,plan.snapshotID,digest(plan.items.map(\.candidateID).sorted()),String(version)])
        }
    }
}
