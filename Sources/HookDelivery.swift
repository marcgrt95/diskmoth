import Foundation

/// Private transport. Observation receipts have no path to a plan, confirmation or deletion.
struct HookDelivery: Codable {
    let eventID, client, turnKey, phase, root, task, variant, outcome, hookVersion: String
    let toolKey: String?
    let seq, occurredAt: Int
    let partial, ambiguous: Bool
    @HookObjects var objects: [TraceObject]
    var excludedLinks: Int?
    var receiver: Int?
    var gap: String?
    var focus: String?

    private var revision: String {
        guard let receiver, receiver == 48 || receiver == 51 || receiver == 52 || receiver == 53 || receiver == 54 || receiver == 56 else { return hookVersion }
        let reason = partial && ["input","identity","index","transport"].contains(gap ?? "") ? "." + gap! : ""
        return "3.0.r\(receiver)" + ((excludedLinks ?? 0) > 0 ? ".links" : "") + reason
    }

    func observations(_ db: AgentStore) throws -> ([TraceObject],Data?) {
        guard let ref = _objects.reference else { return (objects,nil) }
        guard receiver == 51 || receiver == 52 || receiver == 53 || receiver == 54 || receiver == 56 else { throw AgentError.invalid }
        let (rows,data) = try ref.load(db)
        guard TraceObject.validBatch(rows,root) else { throw AgentError.invalid }
        return (rows,data.first == 123 ? data:nil)
    }

    var requestID: String { "h_" + String(turnKey.prefix(62)) }

    static func receive() throws {
        var buffer = [UInt8](repeating:0,count:65537)
        let n = fread(&buffer,1,buffer.count,stdin)
        guard n <= 65536, ferror(stdin) == 0 else { throw AgentError.invalid }
        struct Message: Decodable {
            let event: HookDelivery
            let action: String
            let proof: String?
            let retryAt: Int?
            let grouped: Bool?
        }
        guard let message = try? JSONDecoder().decode(Message.self,from:Data(buffer.prefix(n))) else { throw AgentError.invalid }
        let archive = try Archive(create:true)
        let db = try AgentStore(archive.folder,write:true)
        let result = try message.event.record(db,action:message.action,proof:message.proof,now:epoch(),retry:message.retryAt,grouped:message.grouped == true)
        let event = message.event
        if message.action == "attach",result=="recorded",event.phase=="step_begin",
           !event.partial,!event.ambiguous,["swift","xcodebuild","godot-export","gradle"].contains(event.task),
           let id = try? db.scalar("SELECT sessionID FROM hook_events WHERE eventID=?",[event.eventID]),
           let s = try? db.session(id),s.ended==nil,let free = capacity(at:scanRoot)?.free,
           let plan = try? Reserve.read(db,now:epoch(),free:free,target:archive.settings().target,
               planned:(s.projectID,s.project,event.task,event.variant),excluding:id,lookup:false) {
            _ = try? db.notice(plan,at:epoch(),runID:s.runID)
        }
        print(result)
    }

    func payloadDigest() throws -> String {
        let content = try _objects.reference.map { "sample:" + $0.sha256 } ?? encoded(objects.sorted { $0.path < $1.path })
        var fields = [client,turnKey,phase,toolKey ?? "",root,task,variant,outcome,content,String(partial)]
        if receiver != nil || excludedLinks != nil { fields += [revision,String(excludedLinks ?? 0)] }
        if let focus { fields += ["focus",focus] }
        return digest(fields)
    }

    func record(_ db: AgentStore, action: String, proof: String?, now: Int, retry: Int? = nil, grouped: Bool = false) throws -> String {
        guard focus.map({ (receiver == 54 || receiver == 56) && sessionKey($0) && phase.hasPrefix("step") }) ?? true,
              ["codex","claude"].contains(client), ["begin","step_begin","step_end","end"].contains(phase),
              [eventID,turnKey,toolKey ?? "a"].allSatisfy(sessionKey), !phase.hasPrefix("step") || toolKey != nil,
              ["read","coding","unknown","swift","xcodebuild","godot-export","gradle","playwright","test"].contains(task),
              ["unknown","debug","release","macos-debug","macos-release"].contains(variant),
              ["open","failed","cancelled","succeeded","unknown"].contains(outcome),
              hookVersion == "3.0", validAgentPath(root), seq >= 0, occurredAt >= 0, occurredAt <= now+300,
              (0...16384).contains(excludedLinks ?? 0), objects.count <= 2000, objects.allSatisfy({ $0.valid(root) }) else { throw AgentError.invalid }
        // Validate before a missing begin can start a session. Read again on
        // attach, before taking the write lock. Ack needs only the fingerprint.
        let (observed,packet) = action == "receive" || action == "attach" ? try observations(db) : ([],nil)
        let fingerprint = try payloadDigest()
        // The on-disk worker queue holds the original envelope until the
        // separate ACK. Only coalesce first deliveries with a proven live owner.
        // On any failure, including a rollback by SQLite, use the durable
        // two-stage receipt path below. Keep build notices on the attach path.
        if grouped, action == "receive", phase.hasPrefix("step"), !ambiguous,
           now-occurredAt < 86_399, let proof,
           !(phase == "step_begin" && ["swift","xcodebuild","godot-export","gradle"].contains(task)) {
            do {
                let stored = try db.transaction { () -> Bool in
                    guard try db.scalar("SELECT 1 FROM hook_events WHERE eventID=?",[eventID]) == nil,
                          let owner = try db.scalar("SELECT id FROM sessions WHERE requestID=?",[requestID]) else { return false }
                    let session = try db.session(owner,proof:proof)
                    guard session.ended == nil, session.root == root, session.client == client else { return false }
                    try db.run("""
                        INSERT INTO hook_events(eventID,client,clientVersion,turnKey,toolKey,phase,seq,occurredAt,receivedAt,rootKey,
                          payloadDigest,state,attempts,updatedAt,sessionID,code,revision)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,'recorded',0,?,?,?,3)
                        """,[eventID,client,revision,turnKey,toolKey,phase,String(seq),String(occurredAt),String(now),
                             digest([db.archiveID,root]),fingerprint,String(now),owner,partial ? "baseline_missing":nil])
                    try db.recordStep(self,objects:observed,packet:packet,run:session.runID,late:false)
                    return true
                }
                if stored { return "recorded" }
            } catch { /* Retry through the original receipt protocol. */ }
        }
        // Preserve the receipt across a failed step, even if SQLITE_FULL rolls
        // back the entire second transaction. Recheck ownership under its lock.
        func process(_ action: String) throws -> String {
            try db.transaction {
                let previous = try db.rows("SELECT state,payloadDigest,code,sessionID FROM hook_events WHERE eventID=?",[eventID]).first
                if let old = previous {
                    if old[1] != fingerprint {
                        try db.run("""
                          INSERT OR IGNORE INTO hook_events(eventID,client,clientVersion,turnKey,toolKey,phase,seq,occurredAt,receivedAt,rootKey,
                            payloadDigest,state,code,attempts,updatedAt) VALUES(?,?,?,?,?,?,?,?,?,?,?,'ambiguous','event_conflict',0,?)
                          """,[digest([eventID,fingerprint]),client,revision,turnKey,toolKey,phase,String(seq),String(occurredAt),
                               String(now),digest([db.archiveID,root]),fingerprint,String(now)])
                        return "event_conflict"
                    }
                    if ["acknowledged","ambiguous","failed"].contains(old[0]) { return old[0] }
                } else {
                    guard action == "receive" || action == "expired" else { throw AgentError.invalid }
                    try db.run("""
                        INSERT INTO hook_events(eventID,client,clientVersion,turnKey,toolKey,phase,seq,occurredAt,receivedAt,rootKey,
                          payloadDigest,state,attempts,updatedAt) VALUES(?,?,?,?,?,?,?,?,?,?,?,'received',0,?)
                        """,[eventID,client,revision,turnKey,toolKey,phase,String(seq),String(occurredAt),String(now),
                             digest([db.archiveID,root]),fingerprint,String(now)])
                }
                func mark(_ state: String, _ code: String? = nil, session: String? = nil) throws -> String {
                    try db.run("""
                        UPDATE hook_events SET state=?,code=?,sessionID=coalesce(?,sessionID),nextRetryAt=?,
                        revision=revision+1,updatedAt=?,attempts=attempts+? WHERE eventID=?
                        """,[state,code,session,retry.map(String.init),String(now),state == "retry_wait" ? "1":"0",eventID])
                    return state
                }
                // A receipt that was durably applied is not a new late step.
                if let old = previous, old[0] == "recorded", action == "receive" || action == "expired" {
                    let closed = try db.scalar("""
                        SELECT endedAt IS NOT NULL FROM sessions WHERE id=? AND requestID=? AND client=?
                        """,[old[3],requestID,client])
                    guard let closed else { throw AgentError.conflict }
                    if closed == "1" || (action == "expired" && phase != "end") {
                        return try mark("acknowledged",old[2].isEmpty ? nil:old[2])
                    }
                }
                if action == "retry_wait", previous?.first == "recorded" {
                    try db.run("UPDATE hook_events SET attempts=attempts+1,nextRetryAt=?,revision=revision+1,updatedAt=? WHERE eventID=?",
                               [retry.map(String.init),String(now),eventID])
                    return "recorded"
                }
                if action == "expired" || action == "retry_wait" {
                    try ProjectFolders.bridgeTree(root,start:false,db:db)
                    return try mark(action == "expired" ? "failed":"retry_wait", action)
                }
                if ambiguous { return try mark("ambiguous","missing_identity") }
                let owner = try db.scalar("SELECT id FROM sessions WHERE requestID=?",[requestID])
                if action == "receive" {
                    if let owner {
                        let s = try db.session(owner)
                        if s.ended != nil {
                            if phase == "end" { return try mark("acknowledged",session:owner) }
                            if phase.hasPrefix("step"), s.root == root {
                                try db.recordStep(self,objects:observed,packet:packet,run:s.runID,late:true)
                            }
                            return try mark("ambiguous","late",session:owner)
                        }
                        guard let proof, (try? db.session(owner,proof:proof)) != nil else {
                            return try mark("failed","owner_lost",session:owner)
                        }
                        // A removed checkout cannot provide a closing measurement. Retire only
                        // the authenticated receipt. Keep the session and all its holds intact.
                        if phase == "end", root == s.root, client == s.client {
                            var info = stat()
                            if lstat(root,&info) != 0 && errno == ENOENT {
                                return try mark("ambiguous","root_missing",session:owner)
                            }
                        }
                        if previous?.first == "recorded" { return "recorded" }
                    } else if phase == "end" { return try mark("ambiguous","missing_begin") }
                    if !grouped, owner == nil { try ProjectFolders.bridgeTree(root,start:true,db:db) }
                    return owner == nil ? "start":"received"
                }
                guard let owner, let proof else { throw AgentError.invalid }
                let s = try db.session(owner,proof:proof)
                guard s.root == root, s.client == client else { throw AgentError.invalid }
                func recordOwned(_ s: SessionRecord) throws -> String {
                    if previous?.first == "recorded" { return "recorded" }
                    guard previous?.first == "received" || previous?.first == "retry_wait" else { throw AgentError.conflict }
                    guard s.ended == nil else { return try mark("ambiguous","late",session:owner) }
                    _ = try mark("attached",session:owner)
                    if phase.hasPrefix("step") { try db.recordStep(self,objects:observed,packet:packet,run:s.runID,late:false) }
                    return try mark("recorded",partial ? "baseline_missing":nil)
                }
                if action == "attach" {
                    if !grouped && (phase == "begin" || previous?[3].isEmpty == true) {
                        try ProjectFolders.bridgeTree(root,start:false,db:db)
                    }
                    return try recordOwned(s)
                }
                guard action == "ack", previous?.first == "recorded", phase != "end" || s.ended != nil else { throw AgentError.conflict }
                return try mark("acknowledged",previous?[2].isEmpty == false ? previous?[2]:nil)
            }
        }
        let state = try process(action)
        guard action == "receive", state == "received", phase.hasPrefix("step"), now-occurredAt < 86399,
              !(phase == "step_begin" && ["swift","xcodebuild","godot-export","gradle"].contains(task))
        else { return state }
        return try process("attach")
    }

    static func queue(_ db: AgentStore, duringRecovery: Bool = false) throws -> [HookDelivery] {
        let dir = db.directory.deletingLastPathComponent().appendingPathComponent("hooks-v3")
        var info = stat()
        if lstat(dir.path,&info) != 0 && errno == ENOENT { return [] }
        guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700 else { throw AgentError.store }
        let files = try FileManager.default.contentsOfDirectory(atPath:dir.path)
        guard (duringRecovery || !files.contains("overflow")), files.filter({ $0.hasSuffix(".json") }).count <= 4096 else { throw AgentError.store }
        var events = [HookDelivery]()
        for name in files where name.hasSuffix(".json") {
            let fd = open(dir.appendingPathComponent(name).path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
            if fd < 0 && errno == ENOENT { continue } // worker committed between list and open
            guard fd >= 0 else { throw AgentError.store }
            defer { close(fd) }
            guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_size <= 65000 else { throw AgentError.store }
            let bytes = try FileHandle(fileDescriptor:fd,closeOnDealloc:false).read(upToCount:65001) ?? Data()
            events.append(try JSONDecoder().decode(HookDelivery.self,from:bytes))
        }
        return events
    }

    struct Fault: Decodable {
        let client, code: String
        let count, at: Int
    }

    // The local queue and the database together represent the transport log.
    // If its private identity is missing, old receipts cannot establish a rate.
    static func hasLog(_ db: AgentStore) -> Bool {
        let marker = db.directory.deletingLastPathComponent().appendingPathComponent("hooks-v3/salt")
        let fd = open(marker.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd,&st) == 0, st.st_uid == getuid(), st.st_nlink == 1, st.st_mode & S_IFMT == S_IFREG,
              st.st_mode & 0o777 == 0o600, st.st_size == 34,
              let data = try? FileHandle(fileDescriptor:fd,closeOnDealloc:false).read(upToCount:35),
              let salt = try? JSONDecoder().decode(String.self,from:data) else { return false }
        return salt.utf8.count == 32 && salt.allSatisfy(\.isHexDigit)
    }

    static func faults(_ db: AgentStore, since: Int) -> [Fault] {
        (try? readFaults(db,since:since)) ?? []
    }

    static func readFaults(_ db: AgentStore,since: Int) throws -> [Fault] {
        let url = db.directory.deletingLastPathComponent().appendingPathComponent("hooks-v3/faults")
        guard Archive.physical(url) == url.path else { throw AgentError.store }
        let fd = open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return [] }
        guard fd >= 0 else { throw AgentError.store }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd,&st) == 0, st.st_uid == getuid(), st.st_nlink == 1, st.st_mode & S_IFMT == S_IFREG,
              st.st_mode & 0o777 == 0o600, st.st_size <= 65536,
              let data = try FileHandle(fileDescriptor:fd,closeOnDealloc:false).read(upToCount:65537),
              data.count == st.st_size else { throw AgentError.store }
        let entries = try JSONDecoder().decode([String:Fault].self,from:data)
        var buckets = Set<String>()
        for f in entries.values {
            guard f.at >= 0, (1...1_000_000_000).contains(f.count), ["codex","claude","unknown"].contains(f.client),
                  ["invalid_event","oversize","expired","version_mismatch","input_invalid","queue_full","queue_busy","queue_io"].contains(f.code),
                  buckets.insert(f.bucket).inserted else { throw AgentError.store }
        }
        return entries.values.filter { $0.at >= since }
    }

    // The pinned worker owns its JSON until delivery or expiry. Never reap
    // between publishing a sample and publishing its envelope.
    static func reapSamples(_ folder: URL) {
        let dir = folder.appendingPathComponent("hooks-v3")
        guard Archive.physical(dir) == dir.path else { return }
        let fd = open(dir.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var st = stat()
        guard flock(fd,LOCK_EX|LOCK_NB) == 0, fstat(fd,&st) == 0,
              st.st_uid == getuid(), st.st_mode & 0o777 == 0o700,
              let names = try? FileManager.default.contentsOfDirectory(atPath:dir.path) else { return }
        for name in names where name.hasSuffix(".sample") && name.utf8.count == 62 {
            guard name.range(of:"^[0-9]{22}-[0-9a-f]{32}\\.sample$",options:.regularExpression) != nil,
                  fstatat(fd,String(name.dropLast(7))+".json",&st,AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT,
                  fstatat(fd,name,&st,AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_uid == getuid(), st.st_nlink == 1, st.st_mode & 0o777 == 0o600 else { continue }
            _ = unlinkat(fd,name,0)
        }
    }

    static func gapTime(_ folder: URL) -> Int? {
        var info = stat()
        let marker = folder.appendingPathComponent("hooks-v3/overflow")
        guard lstat(marker.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else { return nil }
        return info.st_mtimespec.tv_sec
    }

    // Only the monitor can close a gap. Keep a newer gap if it appeared during the scan.
    static func reconcile(_ db: AgentStore, scannedFrom: Int) {
        let dir = db.directory.deletingLastPathComponent().appendingPathComponent("hooks-v3")
        let fd = open(dir.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard flock(fd,LOCK_EX|LOCK_NB) == 0, fstat(fd,&info) == 0, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o700,
              fstatat(fd,"overflow",&info,AT_SYMLINK_NOFOLLOW) == 0,info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(),info.st_nlink == 1, info.st_mtimespec.tv_sec < scannedFrom,
              let events = try? queue(db,duringRecovery:true),
              events.allSatisfy({ $0.occurredAt >= scannedFrom && $0.occurredAt <= epoch()+300 }) else { return }
        // New work after the inventory started cannot keep an older gap alive.
        // Leave every event, its project guard and the fault history intact.
        var latest = stat()
        guard fstatat(fd,"overflow",&latest,AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == latest.st_dev, info.st_ino == latest.st_ino else { return }
        _ = unlinkat(fd,"overflow",0)
    }

    // Read only the routing fields. A damaged observation is not a damaged keep list.
    // The health report still decodes the complete payload and reports transport faults.
    static func queueLocks(_ db: AgentStore, onGap: () -> Void = {}) throws -> [SessionLock] {
        struct Route: Decodable {
            let root: String
            let eventID, phase, task: String?
            let ambiguous: Bool?
        }
        let dir = db.directory.deletingLastPathComponent().appendingPathComponent("hooks-v3")
        let fd = open(dir.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW)
        guard fd >= 0 else { if errno != ENOENT { onGap() }; return [] }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd,&st) == 0, st.st_uid == getuid(), st.st_mode & 0o777 == 0o700,
              let names = try? FileManager.default.contentsOfDirectory(atPath:dir.path) else { onGap(); return [] }
        let files = names.filter { $0.hasSuffix(".json") }
        if files.count > 4096 || names.contains("overflow") { onGap() }
        var locks = [SessionLock]()
        for name in files {
            let file = openat(fd,name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
            guard file >= 0 else { onGap(); continue }
            defer { close(file) }
            guard fstat(file,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
                  st.st_uid == getuid(), st.st_mode & 0o777 == 0o600, st.st_size <= 65000,
                  let bytes = try? FileHandle(fileDescriptor:file,closeOnDealloc:false).read(upToCount:65001),
                  bytes.count == st.st_size, let row = try? JSONDecoder().decode(Route.self,from:bytes),
                  validAgentPath(row.root) else { onGap(); continue }
            if row.eventID == nil || row.phase == nil || row.task == nil || row.ambiguous != false { onGap() }
            if row.phase == "end" || row.task == "read" { continue }
            locks.append(SessionLock(path:row.root,code:"session_uncertain",id:row.eventID ?? name))
        }
        return locks
    }
}

extension AgentStore {
    func health(days: Int, now: Int, cache: PanelCoverage? = nil) throws -> JSONObject {
        let first = now-days*86400, window = HookWindow.read(self)
        // Report current deliveries even while an earlier build's gap awaits
        // reconciliation. It still invalidates the historical delivery rate.
        let gap = HookDelivery.gapTime(directory.deletingLastPathComponent())
        let historical = gap.flatMap { at in window.map { at < $0.since } } ?? false
        let queue = try? HookDelivery.queue(self,duringRecovery:historical)
        let faults = try? HookDelivery.readFaults(self,since:min(first,window.map { $0.since/86400*86400 } ?? first))
        let hasLog = HookDelivery.hasLog(self)
        try run("SAVEPOINT hook_health")
        do {
            let result = try reportHealth(days:days,now:now,window:window,queue:queue,allFaults:faults,hasLog:hasLog,priorGap:historical,cache:cache)
            try run("RELEASE hook_health")
            return result
        } catch {
            _ = try? run("ROLLBACK TO hook_health")
            _ = try? run("RELEASE hook_health")
            throw error
        }
    }

    private func reportHealth(days: Int,now: Int,window: HookWindow?,queue: [HookDelivery]?,
                              allFaults: [HookDelivery.Fault]?,hasLog: Bool,priorGap: Bool,cache: PanelCoverage?) throws -> JSONObject {
        let first = now-days*86400, since = String(first)
        let faults = (allFaults ?? []).filter { $0.at >= first }
        let backlogView = try HookBacklog(self,queue:queue)
        let usable = !priorGap && backlogView.valid && allFaults != nil && faults.isEmpty && hasLog
        var summaries = [String:[[String]]]()
        var knownPairs = [String:HookCoverage]()
        var clients = [JSONObject](), total = 0, ack = 0, backlog = 0, observed: Int?
        for client in ["codex","claude"] {
            let update = window?.since ?? first
            let different = try scalar("""
                SELECT 1 FROM hook_events WHERE client=? AND occurredAt>=? AND occurredAt<? LIMIT 1
                """,[client,String(min(first,update)),String(max(first,update))]) != nil
            let periods = try HookCoverage.periods(self,client:client,since:first,through:now,
                                                   update:different ? update:nil,cache:cache)
            let pairs = periods.history
            knownPairs[client] = periods.current
            var details = [[String]]()
            if pairs.receipts == nil || periods.current.receipts == nil {
                details = try cache?.details ?? rows("""
                    SELECT state,phase,code,count(*),clientVersion,sum(attempts),min(occurredAt),max(updatedAt)
                    FROM hook_events WHERE client=? AND occurredAt BETWEEN ? AND ?
                    GROUP BY state,phase,code,clientVersion,occurredAt<CAST(? AS INTEGER)
                    """,[client,String(min(first,update)),String(now),String(max(first,update))])
            }
            func summary(_ scope: HookCoverage,_ begin: Int) -> [[String]] {
                guard let receipts = scope.receipts else { return details.filter { (Int($0[6]) ?? now) >= begin } }
                let phases = ["begin","step_begin","step_end","end"]
                return phases.indices.compactMap { i in
                    let count = receipts.counts[i]
                    return count == 0 ? nil:["acknowledged",phases[i],"",String(count),receipts.version,"0","",String(receipts.last)]
                }
            }
            let rows = summary(pairs,first)
            summaries[client] = summary(periods.current,update)
            var failures = [String:Int](), counts = [String:Int](), last: Int?, oldest: Int?, retries = pairs.receipts?.retries ?? 0
            for fault in faults where fault.client == client { failures[fault.code,default:0] += fault.count }
            let extra = backlogView.missing.filter { $0.client == client && (first...now).contains($0.occurredAt) }
            var pending = extra.count
            oldest = extra.map(\.occurredAt).min()
            var phases = Set<String>()
            for r in rows {
                let n = Int(r[3]) ?? 0, at = Int(r[7]) ?? 0
                counts[r[0],default:0] += n
                let time = Int(r[6]) ?? now
                if !["acknowledged","ambiguous","failed"].contains(r[0]) {
                    pending += n; oldest = min(oldest ?? time,time)
                }
                if !r[2].isEmpty { failures[r[2],default:0] += n }
                retries += Int(r[5]) ?? 0
                if r[0] == "acknowledged" { phases.insert(r[1]); last = max(last ?? 0,at) }
                observed = max(observed ?? 0,at)
            }
            let received = counts.values.reduce(0,+), done = counts["acknowledged"] ?? 0
            let version: String?
            if let receipts = pairs.receipts {
                version = received == 0 ? nil:receipts.version
            } else {
                let toolFilter = phases.isDisjoint(with:["step_begin","step_end"]) ? "":"AND phase IN ('step_begin','step_end')"
                version = try scalar("""
                    SELECT clientVersion FROM hook_events INDEXED BY hook_time
                    WHERE client=? AND occurredAt BETWEEN ? AND ? AND state='acknowledged' \(toolFilter)
                    ORDER BY occurredAt DESC,receivedAt DESC,rowid DESC LIMIT 1
                    """,[client,since,String(now)])
            }
            let gaps = ["begin","step_begin","step_end","end"].filter { !phases.contains($0) }
            // Sessions and steps arrive on separate routes. Only the pair tells missing steps from a
            // quiet client, a failing one, and tasks older than the first step. The cause stays a hint.
            let known = try self.rows("""
                SELECT count(*),sum(CASE WHEN endedAt IS NULL AND startedAt<coalesce(
                    (SELECT min(occurredAt) FROM hook_events WHERE client=?),0)
                    THEN NOT EXISTS(SELECT 1 FROM runs r JOIN run_steps t ON t.runID=r.id
                                    WHERE r.sessionID=s.id AND t.basis='hook') ELSE 0 END)
                FROM sessions s WHERE client=? AND startedAt BETWEEN ? AND ?
                """,[client,client,since,String(now)]).first
            let tasks = Int(known?[0] ?? "") ?? 0, older = Int(known?[1] ?? "") ?? 0
            let failed = faults.contains { $0.client == client } || (counts["failed"] ?? 0) > 0
            let quiet = try HookCoverage.withoutSteps(self,client:client,since:first,through:now)
            let clear = pairs.consistent && gaps.isEmpty && pending == 0 && quiet == 0 && backlogView.valid &&
                allFaults != nil && !faults.contains { $0.client == "unknown" } && hasLog
            let cause = failed ? "failing":received == 0 ? (tasks > 0 ? "steps_missing":pending > 0 ? "partial":"silent"):
                older > 0 ? "older_tasks":clear ? "ok":"partial"
            let step = ["failing":dm("Fehlercode prüfen. Die Meldungen kommen nur teilweise an."),
                "steps_missing":dm("Aufgaben kommen an, Schritte nicht. Oft sind die Hooks älter als die App oder ausgeschaltet. Stand mit install.py preview prüfen. Neue Hooks gelten für neue Aufgaben."),
                "silent":dm("Keine Aufgabe und kein Schritt im Zeitraum. Der Client war nicht aktiv oder hat keine Hooks."),
                "older_tasks":dm("Offene Aufgaben begannen vor der ersten Schrittmeldung. Neue Aufgaben melden ihre Schritte."),
                "partial":dm("Einzelne Phasen fehlen im Zeitraum.")][cause]
            let record: JSONObject = ["client":client,"diagnosis":cause,"advice":nullable(step),"tasks":tasks,"olderTasks":older,"received":received,"started":pairs.sessions,
                "acknowledged":done,"retries":retries,"failuresByCode":failures,"unknownOwner":failures["owner_lost"] ?? 0,
                "ambiguous":counts["ambiguous"] ?? 0,"lastSuccessAt":nullable(last),"pending":pending,
                "oldestPendingAt":nullable(oldest),"hookVersion":nullable(version),"missingSignals":gaps,
                "state":cause == "ok" ? "ok":"degraded"]
            clients.append(record)
            total += received + extra.count
            ack += done
            backlog += pending
        }
        let coverage = try outputCoverage(since:since,through:String(now))
        let good = usable && clients.allSatisfy { $0["state"] as? String == "ok" } && backlog == 0
        let causes = clients.compactMap { $0["diagnosis"] as? String }
        let reason = !backlogView.valid ? "queue_unreadable":causes.contains("steps_missing") ? "steps_missing":total == 0 || !usable ? "no_log":good ? "complete":"missing_signals"
        var fields = coverage
        fields["queued"] = !usable || total == 0 ? NSNull() as Any : total
        fields["priorGap"] = priorGap
        fields["transportErrors"] = faults.reduce(0) { $0+$1.count }
        fields["pending"] = !backlogView.valid ? NSNull() as Any:backlog
        fields["acknowledged"] = ack
        let current = try window?.report(self,now:now,backlog:backlogView,faults:allFaults,hasLog:hasLog,known:knownPairs,summaries:summaries) ?? ["state":"unknown"]
        return ["sinceUpdate":current,"days":days,"clients":clients,"outputCoverage":coverage,"decision":Decision.make("hooks",observed,
            good ? "ok":"degraded",reason,good ? dm("Beide Clients melden ihre Schritte."):causes.contains("steps_missing") ?
                dm("Aufgaben kommen an, ihre Schritte nicht. Oft sind die Hooks älter als die App."):dm("Die Erfassung hat Lücken."),fields)]
    }
}
