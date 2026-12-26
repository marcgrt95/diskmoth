import Foundation

/// st_dev is assigned at mount time. This evidence is only for the orphan
/// observer. It never authenticates a client or transfers an artifact decision.
enum SessionIdentity {
    static func bootTime() -> Int? {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime",&time,&size,nil,0) == 0, time.tv_sec > 0 else { return nil }
        return time.tv_sec
    }

    static func fingerprint(_ root: String, common: String) -> String? {
        var dir = stat(), repo = stat()
        guard lstat(root,&dir) == 0, lstat(common,&repo) == 0,
              dir.st_dev == repo.st_dev, dir.st_uid == getuid(), repo.st_uid == getuid(),
              let uuid = try? URL(fileURLWithPath:root).resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString,
              !uuid.isEmpty else { return nil }
        func identity(_ s: stat) -> [String] {
            [String(s.st_ino),String(s.st_birthtimespec.tv_sec),String(s.st_birthtimespec.tv_nsec)]
        }
        return digest([uuid,root,common] + identity(dir) + identity(repo))
    }

    static func available(_ db: AgentStore) throws -> Bool {
        try db.scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='session_identity'") != nil
    }

    static func save(_ workspace: Workspace, id: String, db: AgentStore) throws {
        try db.run("""
            CREATE TABLE IF NOT EXISTS session_identity(
              sessionID TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
              fingerprint TEXT, finishedHead TEXT)
            """)
        try db.run("INSERT INTO session_identity(sessionID,fingerprint) VALUES(?,?)",[id,workspace.fingerprint])
    }

    static func idleRoot(_ s: SessionRecord, db: AgentStore) throws -> Bool {
        // Another active or cooling task overrides any historical evidence.
        try db.rows("""
            SELECT canonicalPath FROM session_roots t JOIN sessions s ON s.id=t.sessionID
            WHERE s.id<>? AND (s.endedAt IS NULL OR s.recheckAt IS NOT NULL)
            """,[s.id]).allSatisfy { !overlaps(s.root,$0[0]) }
    }

    // Two orphaned turns on one worktree must not keep each other alive.
    // Each still has its own lock, quiet window and final transaction.
    static func canObserve(_ s: SessionRecord, db: AgentStore, now: Int) throws -> Bool {
        guard try peersQuiet(s,db:db,now:now) else { return false }
        return try matches(s,db:db)
    }

    static func peersQuiet(_ s: SessionRecord, db: AgentStore, now: Int) throws -> Bool {
        let peers = try db.rows("""
            SELECT canonicalPath,s.heartbeatAt,s.pid,s.processStart,s.endedAt
            FROM session_roots t JOIN sessions s ON s.id=t.sessionID
            WHERE s.id<>? AND (s.endedAt IS NULL OR s.recheckAt IS NOT NULL)
            """,[s.id])
        for row in peers where overlaps(s.root,row[0]) {
            guard row[4].isEmpty, let heartbeat = Int(row[1]), heartbeat <= now-300,
                  let pid = Int32(row[2]), pid > 0, !row[3].isEmpty,
                  SessionGuard.gone(pid,start:row[3]) else { return false }
        }
        return true
    }

    static func matches(_ s: SessionRecord, db: AgentStore, boot: Int? = bootTime(),
                        deadline: Date? = nil) throws -> Bool {
        guard let w = try? Workspace(s.root,archiveID:db.archiveID,deadline:deadline) else { return false }
        return try matches(s,workspace:w,db:db,boot:boot)
    }

    // Only local metadata and SQL here. Never wait for Git while holding BEGIN IMMEDIATE.
    static func matches(_ s: SessionRecord, workspace w: Workspace, db: AgentStore,
                        boot: Int? = bootTime()) throws -> Bool {
        guard w.root.path == s.root, String(w.stamp.inode) == s.inode,
              DirectoryStamp.read(s.root) == w.stamp,
              let commonStamp = DirectoryStamp.read(w.common),
              commonStamp.device == w.stamp.device, commonStamp.inode == w.repoInode,
              fingerprint(s.root,common:w.common) == w.fingerprint else { return false }
        let repo = "repo_" + digest([db.archiveID,String(s.device),String(w.repoInode)])
        guard repo == s.projectID,
              "wt_" + digest([repo,String(s.device),s.inode]) == s.worktreeID else { return false }
        if w.stamp.device != s.device {
            guard let boot, s.heartbeat < boot else { return false }
        }
        if try available(db), let row = try db.rows("SELECT fingerprint FROM session_identity WHERE sessionID=?",[s.id]).first {
            if !row[0].isEmpty { return w.fingerprint == row[0] }
            return w.stamp.device == s.device
        }
        // Pre-upgrade sessions have no volume UUID. Both original inode-based
        // IDs must match and neither directory may have been born later.
        var root = stat(), common = stat()
        return lstat(s.root,&root) == 0 && lstat(w.common,&common) == 0
            && root.st_birthtimespec.tv_sec <= s.started && common.st_birthtimespec.tv_sec <= s.started
            && root.st_uid == getuid() && common.st_uid == getuid()
    }
}
