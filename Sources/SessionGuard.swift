import Foundation

struct SessionLock: Codable {
    let path: String
    let code: String
    let id: String

    var movedDevice: dev_t?
    var movedInode: String?

    func covers(_ target: String) -> Bool {
        if code == "mixed_parent" { return path == target || isUnder(path,target) }
        if overlaps(path,target) { return true }
        guard let movedDevice, let movedInode, let root = ProjectRoot(target),
              let stamp = DirectoryStamp.read(root.path) else { return false }
        return stamp.device == movedDevice && String(stamp.inode) == movedInode
    }

    var reason: String {
        switch code {
        case "session_active": return dm("Eine Aufgabe arbeitet in diesem Ordner.")
        case "session_uncertain": return dm("Es ist unklar, ob DiskMoth die Sitzung noch erreicht. Der Löschdialog bleibt geschlossen. Eigene Ausgaben kannst du jetzt nach den Projektregeln prüfen.")
        case "mixed_parent": return dm("Der Ordner enthält geschützte oder geänderte Ergebnisse.")
        case "pending_review": return dm("Die Abnahme dieser Ausgabe steht in der App noch aus.")
        case "reuse_locked": return dm("Eine Lesesperre schützt den Testbuild.")
        case "needs_recovery": return dm("DiskMoth schließt hier gerade einen bestätigten Auftrag ab.")
        case "recent_build": return dm("Geschützter Testbuild dieser Variante.")
        case "build_unverified": return dm("Build, Variante oder erfolgreicher Abschluss nicht eindeutig belegt.")
        case "release_build": return dm("Release oder Original bleibt geschützt.")
        case "cooldown": return dm("DiskMoth wartet nach Sitzungsende 15 Minuten, bevor es den Löschdialog anbietet. Eigene Ausgaben kannst du schon jetzt nach den Projektregeln prüfen.")
        default: return dm("Die Aufbewahrungsregel schützt diese Ausgabe.")
        }
    }
}

struct SessionGuard {
    static func processStart(_ pid: Int32) -> String? {
        var usage = rusage_info_v2()
        guard read_process_usage(pid,&usage) == 0 else { return nil }
        return String(usage.ri_proc_start_abstime)
    }

    static func locks(_ db: AgentStore, now: Int, forecastOnly: Bool = false, onGap: () -> Void = {}) throws -> [SessionLock] {
        // A worker commits the session before unlinking the envelope. Read in that order.
        let pending = try HookDelivery.queueLocks(db,onGap:onGap)
        let sql = """
            SELECT s.id,t.canonicalPath,s.heartbeatAt,s.state,s.endedAt,s.recheckAt,t.device,t.inode
            FROM sessions s LEFT JOIN session_roots t ON t.sessionID=s.id
            WHERE s.endedAt IS NULL OR s.recheckAt IS NOT NULL ORDER BY s.id
            """
        var result = try db.rows(sql).map { row -> SessionLock in
            guard let beat = Int(row[2]), let device = dev_t(row[6]), ino_t(row[7]) != nil, validAgentPath(row[1]) else { throw AgentError.store }
            let stamp = DirectoryStamp.read(row[1])
            let moved = stamp.map { $0.device != device || String($0.inode) != row[7] } ?? true
            let uncertain = now < beat || now - beat >= 300 || moved || row[3] == "uncertain"
            return SessionLock(path:row[1],code:row[4].isEmpty ? (uncertain ? "session_uncertain":"session_active") : "cooldown",id:row[0],
                               movedDevice:moved ? device:nil,movedInode:moved ? row[7]:nil)
        }
        result += pending
        let held = try db.rows("""
            SELECT id,canonicalPath,reviewState FROM artifacts
            WHERE reviewState='pending' OR retain IN ('keep','unknown')
               OR (retain='until-finish' AND (reviewState='held' OR EXISTS (
                  SELECT 1 FROM artifact_sources a JOIN sessions s ON a.sessionID=s.id
                  WHERE a.artifactID=artifacts.id AND (s.endedAt IS NULL OR s.state='abandoned'))))
            ORDER BY id
            """)
        for row in held {
            guard validAgentPath(row[1]) else { throw AgentError.store }
            result.append(SessionLock(path:row[1],code:row[2] == "pending" ? "pending_review":"retained",id:row[0]))
        }
        for r in try db.rows("SELECT path,caseID FROM review_cases WHERE state='pending'") {
            guard validAgentPath(r[0]) else { throw AgentError.store }
            result.append(SessionLock(path:r[0],code:"pending_review",id:r[1]))
        }
        // An unknown or mixed parent is never a deletion unit. Independent
        // children are checked separately, and do not inherit sibling approvals.
        for r in try db.rows("""
            SELECT path,caseID FROM review_cases c WHERE state IN ('blocked','changed')
            AND NOT EXISTS (SELECT 1 FROM review_cases ok WHERE ok.pathKey=c.pathKey AND ok.state='released')
            AND (state='changed' OR EXISTS (SELECT 1 FROM review_parts p WHERE p.caseID=c.caseID AND p.role='deliverable'))
            """) {
            guard validAgentPath(r[0]) else { throw AgentError.store }
            result.append(SessionLock(path:r[0],code:"mixed_parent",id:r[1]))
        }
        for r in try db.rows("SELECT leaseID,path FROM reuse_leases WHERE state!='released'") {
            result.append(SessionLock(path:r[1],code:"reuse_locked",id:r[0]))
        }
        for r in try db.rows("""
            SELECT i.planID,i.sourceKey,i.targetKey FROM clone_items i JOIN clone_plans p ON p.id=i.planID
            WHERE p.state IN ('active','needs_recovery') AND i.state NOT IN ('completed','failed')
            """) {
            for path in [r[1],r[2]] { result.append(SessionLock(path:path,code:"needs_recovery",id:r[0])) }
        }
        if forecastOnly {
            // The forecast is read-only. Exclude every export from its potential
            // cleanup set rather than walk packages to decide rotation.
            result += try db.rows("SELECT id,canonicalPath FROM artifacts WHERE kind='test-export' AND replacedAt IS NULL").map {
                SessionLock(path:$0[1],code:"recent_build",id:$0[0])
            }
        } else {
            result += try BuildShelf(db).locks
        }
        return result
    }

    // A missing PID alone never frees a root. Require two complete observations in
    // awake time. A wall clock jump, sleep or a failed check restarts the pair.
    static func gone(_ pid: Int32, start: String) -> Bool {
        guard pid > 0, !start.isEmpty else { return false }
        if kill(pid,0) != 0 { return errno == ESRCH }
        guard let current = processStart(pid) else { return false }
        return current != start
    }

    static func quiet(_ s: SessionRecord, now: Int, activity: Activity, quietFor: Int?,
                      period: Int, db: AgentStore, processGone: ((Int32) -> Bool)? = nil) -> Bool {
        blocker(s,now:now,activity:activity,quietFor:quietFor,period:period,db:db,processGone:processGone) == nil
    }

    static func blocker(_ s: SessionRecord, now: Int, activity: Activity, quietFor: Int?,
                        period: Int, db: AgentStore, processGone: ((Int32) -> Bool)? = nil) -> String? {
        guard now >= s.heartbeat + max(300,period) else { return "contact_timeout" }
        guard !s.processStart.isEmpty else { return "process_unknown" }
        guard processGone?(s.pid) ?? Self.gone(s.pid,start:s.processStart) else { return "process_open" }
        guard activity.openFilesRead && activity.processListRead else { return "activity_unknown" }
        guard activity.users(of:s.root).isEmpty else { return "files_open" }
        guard (try? SessionIdentity.peersQuiet(s,db:db,now:now)) == true else { return "peer_active" }
        guard (try? SessionIdentity.matches(s,db:db)) == true else { return "worktree_changed" }
        guard let quietFor, quietFor >= period else { return "quiet_period" }
        guard Workspace.git(s.root,["status","--porcelain","--untracked-files=normal"]) == "" else { return "git_dirty" }
        guard Workspace.git(s.root,["merge-base","--is-ancestor",s.head,"HEAD"]) != nil else { return "git_history" }
        return nil
    }

    static func observe(_ s: SessionRecord, service: StorageService, db: AgentStore,
                        quiet: Bool, uptime: Double) throws {
        let now = service.clock()
        guard s.ended == nil, s.status(now) == "uncertain" else { return }
        if quiet, let first = s.quietAt, let awake = s.quietUptime,
           abs(Double(now-first) - (uptime-awake)) < 3, uptime >= awake {
            guard uptime - awake >= 60, now - first >= 60 else { return }
            _ = try service.finishSession(s,db:db,outcome:"abandoned",observedOrphan:true)
            return
        }
        try db.run("""
            UPDATE sessions SET state='uncertain',quietAt=?,quietUptime=?,revision=revision+1
            WHERE id=? AND revision=? AND endedAt IS NULL
            """,[quiet ? String(now):nil,quiet ? String(uptime):nil,s.id,String(s.revision)])
    }
}

struct SessionOverview: Codable {
    var id: String?
    let client, project, task, state: String
    let worktree: String?
    let heartbeat: Int
    var tracking: TaskActivity? = nil
}

extension AgentStore {
    func overview(now: Int) throws -> [SessionOverview] {
        let counts = try toolCounts()
        return try rows(Self.sessionQuery + " WHERE s.endedAt IS NULL ORDER BY s.heartbeatAt DESC,s.id LIMIT 100").map {
            let item = try SessionRecord($0)
            let status = item.status(now)
            return SessionOverview(id:item.id,client:item.client,project:item.project,task:item.task,state:status,
                                   worktree:ProjectRoot(item.root)?.worktree,heartbeat:item.heartbeat,
                                   tracking:TaskActivity(state:status,quiet:item.quietAt,now:now,counts:counts[item.id]))
        }
    }
}

extension SessionGuard {
    /// An expired heartbeat cannot release a reader. Wait for the owner's normal
    /// session recheck, then require two quiet observations of the actual output.
    static func reconcileLeases(_ db: AgentStore,now: Int,uptime: Double) throws {
        try db.run("UPDATE reuse_leases SET state='uncertain',revision=revision+1 WHERE state='active' AND (expiresAt<=? OR lastContactAt>?)",[String(now),String(now)])
        let pending = try db.rows("""
          SELECT l.leaseID,l.path,l.generation,l.quietAt,l.quietUptime,l.revision,s.id
          FROM reuse_leases l JOIN sessions s ON s.id=l.sessionID
          WHERE l.state='uncertain' AND s.endedAt IS NOT NULL AND s.recheckAt IS NULL LIMIT 32
          """)
        guard !pending.isEmpty else { return }
        let activity = Activity.capture(under:pending.map{$0[1]})
        for row in pending {
            let quiet = activity.processListRead && activity.openFilesRead && activity.users(of:row[1]).isEmpty &&
                ArtifactStamp.read(row[1])?.generation==row[2]
            let duration = now-(Int(row[3]) ?? now)
            let stable = quiet && duration>=60 && abs((uptime-(Double(row[4]) ?? uptime))-Double(duration))<3
            if quiet && duration>0 && duration<60 { continue }
            try db.run("UPDATE reuse_leases SET state=?,quietAt=?,quietUptime=?,revision=revision+1 WHERE leaseID=? AND revision=? AND state='uncertain'",
                [stable ? "released":"uncertain",quiet ? String(now):nil,quiet ? String(uptime):nil,row[0],row[5]])
        }
    }
}
