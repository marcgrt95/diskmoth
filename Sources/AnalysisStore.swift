import Foundation

extension AgentStore {
    // The old table allowed refresh only. Replace the constraint atomically and
    // preserve queued refreshes as well as their receipts.
    static let analysisSchema = [
        "ALTER TABLE jobs RENAME TO old_jobs",
        """
        CREATE TABLE jobs(id TEXT PRIMARY KEY,type TEXT CHECK(type IN ('refresh','investigate','duplicates')),
          archiveID TEXT,ownerDigest TEXT,payload TEXT,state TEXT,createdAt INTEGER,deadline INTEGER,revision INTEGER,result TEXT)
        """,
        "INSERT INTO jobs SELECT * FROM old_jobs",
        "DROP TABLE old_jobs",
        "CREATE UNIQUE INDEX one_analysis ON jobs((1)) WHERE state IN ('queued','running') AND type<>'refresh'",
        "ALTER TABLE runs ADD COLUMN bootOffset REAL",
        "ALTER TABLE artifacts ADD COLUMN registeredBytes INTEGER",
        """
        CREATE TABLE file_hashes(device INTEGER,inode TEXT,birthTime TEXT,size INTEGER,mtimeNS TEXT,ctimeNS TEXT,
          algorithm TEXT,digest TEXT,indexedAt INTEGER,PRIMARY KEY(device,inode,birthTime,size,mtimeNS,ctimeNS,algorithm))
        """,
        "CREATE INDEX hash_age ON file_hashes(indexedAt)",
        "CREATE TABLE duplicate_reports(projectID TEXT PRIMARY KEY,indexedAt INTEGER,report TEXT)",
        """
        CREATE TABLE packages(projectID TEXT,runID TEXT REFERENCES runs(id) ON DELETE CASCADE,
          relativePath TEXT,generation TEXT,digest TEXT,logicalBytes INTEGER,indexedAt INTEGER,
          PRIMARY KEY(runID,relativePath))
        """,
        """
        CREATE TABLE outcomes(actionID TEXT,candidateID TEXT,generation TEXT,projectID TEXT,kind TEXT,
          removedAt INTEGER,baselinePrivate INTEGER,baselineAllocated INTEGER,pathKey TEXT,project TEXT,
          path TEXT,worktreeID TEXT,PRIMARY KEY(actionID,candidateID))
        """,
        "CREATE INDEX outcome_age ON outcomes(removedAt)",
        """
        CREATE TABLE observations(actionID TEXT,candidateID TEXT,horizon INTEGER,observedAt INTEGER,
          replacementBytes INTEGER,replacementPrivate INTEGER,state TEXT,quality TEXT,rebuildSeconds INTEGER,
          PRIMARY KEY(actionID,candidateID,horizon),
          FOREIGN KEY(actionID,candidateID) REFERENCES outcomes ON DELETE CASCADE)
        """,
        "UPDATE plans SET state='stale',revision=revision+1 WHERE state IN ('prepared','queued')",
        "PRAGMA user_version=3"
    ]

    func pruneAnalysis(now: Int) throws {
        let cutoff = String(now - 90 * 86400)
        try run("DELETE FROM outcomes WHERE removedAt<?",[cutoff])
        try run("DELETE FROM packages WHERE indexedAt<?",[cutoff])
        try run("DELETE FROM duplicate_reports WHERE indexedAt<?",[cutoff])
        try run("DELETE FROM file_hashes WHERE indexedAt<?",[cutoff])
        try run("DELETE FROM file_hashes WHERE rowid IN (SELECT rowid FROM file_hashes ORDER BY indexedAt DESC LIMIT -1 OFFSET 40000)")
        let pages = Int(try scalar("PRAGMA page_count") ?? "") ?? 0
        let available = Int(try scalar("PRAGMA freelist_count") ?? "") ?? 0
        let size = Int(try scalar("PRAGMA page_size") ?? "") ?? 4096
        if (pages - available) * size > 52 * 1024 * 1024 {
            try run("DELETE FROM file_hashes")
            try run("DELETE FROM duplicate_reports")
        }
    }

    /// A display name is never enough to combine unrelated repositories.
    func projectID(_ name: String) throws -> String? {
        let ids = try rows("""
            SELECT projectID FROM sessions WHERE projectID=? OR project=?
            UNION SELECT projectID FROM outcomes WHERE projectID=? OR project=?
            """,[name,name,name,name]).map { $0[0] }
        guard ids.count <= 1 else { throw AgentError("ambiguous",dm("Eindeutige projectID aus runs verwenden."),4,"runs") }
        return ids.first
    }
}

func checkedSum<S: Sequence>(_ values: S) -> Int64? where S.Element == Int64 {
    var total: Int64 = 0
    for value in values {
        let (next, overflow) = total.addingReportingOverflow(value)
        if overflow { return nil }
        total = next
    }
    return total
}

func medianBytes(_ values: [Int64]) -> Int64? {
    guard !values.isEmpty else { return nil }
    let ordered = values.sorted(), mid = values.count / 2
    if !values.count.isMultiple(of:2) { return ordered[mid] }
    let a = ordered[mid-1], b = ordered[mid]
    return a / 2 + b / 2 + (a % 2 + b % 2) / 2
}
