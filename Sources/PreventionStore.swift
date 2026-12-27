import Foundation

extension AgentStore {
    static let preventionSchema = [
        """
        CREATE TABLE IF NOT EXISTS provider_readings(
          id TEXT PRIMARY KEY,providerID TEXT NOT NULL,subjectKey TEXT NOT NULL,generation TEXT NOT NULL,
          appVersion TEXT,ruleVersion INTEGER NOT NULL,capturedAt INTEGER NOT NULL,expiresAt INTEGER NOT NULL,
          basis TEXT CHECK(basis IN ('filesystem','app_ui','local_cli','user_report')),
          state TEXT CHECK(state IN ('available','unavailable','unsupported_version','needs_app','needs_permission','in_use','unknown')),
          allocatedBytes INTEGER,appReportedBytes INTEGER,reclaimableBytes INTEGER,settingValue INTEGER,
          fingerprint TEXT NOT NULL,evidence TEXT NOT NULL,reason TEXT,requestID TEXT UNIQUE)
        """,
        "CREATE INDEX IF NOT EXISTS provider_recent ON provider_readings(providerID,subjectKey,capturedAt)",
        """
        CREATE TABLE IF NOT EXISTS provider_steps(
          stepID TEXT PRIMARY KEY,providerID TEXT,subjectKey TEXT,actionID TEXT,resolutionID TEXT,
          operation TEXT,expectedValue INTEGER,beforeID TEXT NOT NULL REFERENCES provider_readings,
          afterID TEXT REFERENCES provider_readings,state TEXT CHECK(state IN ('waiting','applied','unchanged','partial','unverified','failed')),
          checkedAt INTEGER,reason TEXT,revision INTEGER DEFAULT 1,updatedAt INTEGER)
        """,
        """
        CREATE TABLE IF NOT EXISTS build_inputs(
          stepID TEXT PRIMARY KEY,projectID TEXT,worktreeID TEXT,task TEXT,variant TEXT,platform TEXT,
          architecture TEXT,toolchain TEXT,configDigest TEXT,sourceDigest TEXT,dependencyDigest TEXT,
          inputDigest TEXT,complete INTEGER CHECK(complete IN (0,1)),missingReason TEXT,capturedAt INTEGER)
        """,
        "CREATE INDEX IF NOT EXISTS input_family ON build_inputs(projectID,task,variant,inputDigest)",
        """
        CREATE TABLE IF NOT EXISTS reusable_outputs(
          stepID TEXT REFERENCES build_inputs ON DELETE CASCADE,artifactID TEXT,generation TEXT,
          manifestDigest TEXT,contentDigest TEXT,verifiedAt INTEGER,lastUsedAt INTEGER,
          status TEXT CHECK(status IN ('verified','stale')),invalidatedAt INTEGER,
          PRIMARY KEY(stepID,artifactID,generation))
        """,
        """
        CREATE TABLE IF NOT EXISTS retention_policies(projectID TEXT,purpose TEXT,amount INTEGER CHECK(amount IN (0,1,2,3,5)),
          policyRevision INTEGER,PRIMARY KEY(projectID,purpose))
        """,
        """
        CREATE TABLE IF NOT EXISTS reuse_leases(
          sessionID TEXT,artifactID TEXT,generation TEXT,leaseID TEXT PRIMARY KEY,path TEXT NOT NULL,
          acquiredAt INTEGER,lastContactAt INTEGER,expiresAt INTEGER,state TEXT CHECK(state IN ('active','uncertain','released')),
          revision INTEGER DEFAULT 1,quietAt INTEGER,quietUptime REAL)
        """,
        "CREATE UNIQUE INDEX IF NOT EXISTS active_reader ON reuse_leases(sessionID,artifactID,generation) WHERE state!='released'",
        "CREATE TABLE IF NOT EXISTS verified_matches(stepID TEXT PRIMARY KEY REFERENCES build_inputs ON DELETE CASCADE,artifactID TEXT,generation TEXT,verifiedAt INTEGER,policy INTEGER,rootGeneration TEXT)",
        "CREATE INDEX IF NOT EXISTS lease_status ON reuse_leases(artifactID,generation,state)",
        "CREATE TABLE IF NOT EXISTS reuse_requests(id TEXT PRIMARY KEY,fingerprint TEXT,response TEXT,at INTEGER)",
        """
        CREATE TABLE IF NOT EXISTS prevention_notices(
          fingerprint TEXT PRIMARY KEY,ruleID TEXT,projectID TEXT,observedAt INTEGER,lastDeliveredAt INTEGER,task TEXT,variant TEXT,runID TEXT,
          expiresAt INTEGER,state TEXT,savedEstimate INTEGER,observedResult INTEGER)
        """,
        """
        CREATE TABLE IF NOT EXISTS clone_plans(
          id TEXT PRIMARY KEY,snapshot TEXT,ruleVersion INTEGER,policyRevision INTEGER,actionID TEXT UNIQUE,
          expiresAt INTEGER,state TEXT CHECK(state IN ('active','completed','needs_recovery','failed')),
          confirmedAt INTEGER,freeBefore INTEGER,freeAfter INTEGER,revision INTEGER DEFAULT 1,updatedAt INTEGER)
        """,
        """
        CREATE TABLE IF NOT EXISTS clone_items(
          planID TEXT REFERENCES clone_plans ON DELETE CASCADE,seq INTEGER,sourceKey TEXT,targetKey TEXT,
          sourceID TEXT,targetID TEXT,sourceGeneration TEXT,targetGeneration TEXT,contentDigest TEXT,
          metadataDigest TEXT,oldPrivateBytes INTEGER,parentID TEXT,temporaryName TEXT,cloneID TEXT,
          state TEXT CHECK(state IN ('intent','staged','swap_intent','swapped','verified','retire_intent','completed','failed')),
          reason TEXT,privateAfter INTEGER,privateLater INTEGER,privateUsed INTEGER,usedFree INTEGER,afterVersion TEXT,projectID TEXT,oldFolder TEXT,newFolder TEXT,PRIMARY KEY(planID,seq))
        """,
        "CREATE UNIQUE INDEX IF NOT EXISTS one_swap ON clone_items(targetKey) WHERE state NOT IN ('completed','failed')"
    ]

    func prunePrevention(_ now: Int) throws {
        let limit = String(now-30*86400)
        let pages = Int(try scalar("PRAGMA page_count") ?? "") ?? 0
        let available = Int(try scalar("PRAGMA freelist_count") ?? "") ?? 0
        let size = Int(try scalar("PRAGMA page_size") ?? "") ?? 4096
        if (pages-available)*size >= 52*1024*1024 {
            try run("""
              DELETE FROM provider_readings WHERE requestID IS NULL AND capturedAt<? AND id NOT IN
              (SELECT beforeID FROM provider_steps UNION SELECT afterID FROM provider_steps WHERE afterID IS NOT NULL)
              AND rowid NOT IN (SELECT max(rowid) FROM provider_readings GROUP BY providerID)
              """,[String(now-86400)])
        }
        try run("UPDATE reuse_leases SET state='uncertain' WHERE state='active' AND expiresAt<=?",[String(now)])
        try run("DELETE FROM reuse_leases WHERE state='released' AND lastContactAt<?",[limit])
        try run("DELETE FROM reuse_requests WHERE at<?",[limit])
        try run("DELETE FROM provider_steps WHERE state!='waiting' AND updatedAt<?",[limit])
        try run("DELETE FROM provider_readings WHERE capturedAt<? AND id NOT IN (SELECT beforeID FROM provider_steps UNION SELECT afterID FROM provider_steps WHERE afterID IS NOT NULL)",[limit])
        try run("DELETE FROM verified_matches WHERE verifiedAt<?",[String(now-21600)])
        try run("DELETE FROM build_inputs WHERE capturedAt<? AND stepID NOT IN (SELECT id FROM runs WHERE endedAt IS NULL)",[String(now-90*86400)])
        try run("DELETE FROM prevention_notices WHERE expiresAt<?",[limit])
        try run("DELETE FROM clone_plans WHERE state IN ('completed','failed') AND updatedAt<?",[limit])
    }

    func guardClaims(_ paths: [String], includeLeases: Bool = true, own: String = "") throws {
        for r in try rows("""
          SELECT i.sourceKey,i.targetKey,p.state,p.ruleVersion FROM clone_items i JOIN clone_plans p ON p.id=i.planID
          WHERE p.state IN ('active','needs_recovery') AND i.state NOT IN ('completed','failed') AND p.id<>?
          """,[own]) {
            if paths.contains(where:{ overlaps($0,r[0]) || overlaps($0,r[1]) }) {
                throw AgentError(r[2]=="active" ? "candidate_reserved":"needs_recovery",r[3]=="3" ? dm("DiskMoth entfernt hier gerade ein bestätigtes Paket."):dm("DiskMoth legt hier gerade gleiche Dateien zusammen."),4)
            }
        }
        if includeLeases {
            for r in try rows("SELECT path FROM reuse_leases WHERE state!='released'") where paths.contains(where:{ overlaps($0,r[0]) }) {
                throw AgentError("reuse_locked",dm("Eine Testausgabe wird noch verwendet."),4)
            }
        }
    }
}
