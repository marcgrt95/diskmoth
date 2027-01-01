import Foundation
import CryptoKit
import SQLite3

struct AgentError: Error {
    let code: String
    let message: String
    let status: Int32
    let next: String?
    let nextCheckAt: Int?
    let jobID: String?
    init(_ code: String, _ message: String, _ status: Int32 = 3, _ next: String? = nil,
         nextCheckAt: Int? = nil, jobID: String? = nil) {
        self.nextCheckAt = nextCheckAt
        self.jobID = jobID
        self.code = code
        self.message = message
        self.status = status
        self.next = next
    }
    static let store = AgentError("store_unavailable", dm("DiskMoth kann die lokalen Schutzregeln oder die gespeicherten Aufträge nicht lesen."), 5)
    static let conflict = AgentError("snapshot_changed", dm("Der Stand hat sich geändert."), 4, "status")
    static let invalid = AgentError("invalid_arguments", dm("Die Eingaben sind ungültig oder überschreiten die erlaubten Grenzen. Prüfe die Angaben in capabilities."), 2)
    static let timeout = AgentError("timeout", dm("Die Prüfung hat das Zeitlimit erreicht."), 4)
}

func randomID(_ prefix: String) -> String {
    var rng = SystemRandomNumberGenerator()
    return prefix + (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &rng)) }.joined()
}

// One UTF-8 buffer instead of formatting a separate NSString per byte.
// This is the existing lower-case representation, including leading zeroes.
private let hexDigits = Array("0123456789abcdef".utf8)
func digestHex(_ value: some ContiguousBytes) -> String {
    value.withUnsafeBytes { bytes in
        String(unsafeUninitializedCapacity: bytes.count * 2) { buffer in
            var i = 0
            for byte in bytes {
                buffer[i] = hexDigits[Int(byte >> 4)]
                buffer[i+1] = hexDigits[Int(byte & 15)]
                i += 2
            }
            return i
        }
    }
}

func digest(_ fields: [String]) -> String {
    var hash = SHA256()
    for field in fields {
        hash.update(data: Data("\(field.utf8.count):".utf8))
        hash.update(data: Data(field.utf8))
    }
    return digestHex(hash.finalize())
}

func encoded<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

func decoded<T: Decodable>(_ type: T.Type, _ value: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(value.utf8))
}

/// One connection per operation. Never share a transaction across dispatch queues.
final class AgentStore {
    let directory: URL
    private var db: OpaquePointer?
    private(set) var archiveID = ""
    private(set) var secret = ""
    static let schema = 6
    static let planFormat = "3"
    static let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "test"
    static let product = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "test"
    func ownerTag(_ pid: Int32) -> String {
        "\(archiveID)/\(Self.product)/\(Self.build)/\(Self.planFormat)/\(pid)"
    }
    static let absent = AgentError("notInitialized", dm("Die App hat den lokalen Auftragsspeicher noch nicht angelegt."))
    private static let unavailable = AgentError.store

    private static func exists(_ path: String, directory: Bool = false) throws -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw unavailable
        }
        guard info.st_uid == getuid(), info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              info.st_mode & 0o777 == (directory ? 0o700 : 0o600),
              directory || info.st_nlink == 1 else { throw unavailable }
        return true
    }

    /// The sentinel lives outside agent/. Losing that directory cannot reset preferences.
    init(_ folder: URL, write: Bool = false) throws {
        directory = folder.appendingPathComponent("agent", isDirectory: true)
        let marker = folder.appendingPathComponent("agent.initialized")
        let path = directory.appendingPathComponent("state.sqlite").path
        guard try Self.exists(folder.path, directory: true) else { throw Self.absent }
        // Foundation can shorten /private/tmp to /tmp. realpath preserves the physical spelling.
        guard let resolved = realpath(folder.path,nil) else { throw Self.unavailable }
        defer { Darwin.free(resolved) }
        guard validAgentPath(folder.path), readablePath(String(cString:resolved)) == readablePath(folder.path) else { throw Self.unavailable }
        var lock: Int32 = -1
        defer { if lock >= 0 { close(lock) } }
        if write {
            if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw Self.unavailable }
            guard try Self.exists(directory.path, directory: true) else { throw Self.unavailable }
            lock = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard lock >= 0 else { throw Self.unavailable }
            let until = ProcessInfo.processInfo.systemUptime + 2
            while flock(lock, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime < until else { throw AgentError.timeout }
                usleep(10_000)
            }
        }
        let marked = try Self.exists(marker.path)
        guard try Self.exists(directory.path, directory: true) else { throw marked ? Self.unavailable : Self.absent }
        for suffix in ["-wal", "-shm", "-journal"] { _ = try Self.exists(path + suffix) }
        let present = try Self.exists(path)
        guard !marked || present else { throw Self.unavailable }
        if !present {
            guard write else { throw Self.absent }
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw Self.unavailable }
            close(fd)
        }
        let flags = (write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else { throw Self.unavailable }
        sqlite3_busy_timeout(db, 2000)
        // Set only on a brand new file, before schema reads. Never VACUUM a live archive.
        if !present { try run("PRAGMA page_size=1024") }
        try run("PRAGMA foreign_keys=ON")
        try run("PRAGMA trusted_schema=OFF")
        let version = try scalar("PRAGMA user_version")
        if !marked && write && version == "0" {
            guard try scalar("SELECT count(*) FROM sqlite_master") == "0" else { throw Self.unavailable }
            try run("PRAGMA journal_mode=WAL")
            try transaction {
                for statement in Self.statements { try run(statement) }
                try run("INSERT INTO meta VALUES(1,?,?,0,0)", [randomID("a_"), randomID("") + randomID("")])
                try run("PRAGMA user_version=1")
            }
        }
        if write, let prior = try scalar("PRAGMA user_version"), ["1","2","3","4","5"].contains(prior) {
            // Do not change the schema under an older app.
            let owner = directory.appendingPathComponent("owner").path
            var oldOwner: Int32 = -1
            defer { if oldOwner >= 0 { close(oldOwner) } }
            if try Self.exists(owner) {
                oldOwner = open(owner, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard oldOwner >= 0, flock(oldOwner,LOCK_EX | LOCK_NB) == 0 else {
                    throw AgentError("version_mismatch",dm("Zum Aktualisieren zuerst die ältere App beenden."),4)
                }
            }
            if marked {
                guard try String(contentsOf: marker, encoding: .utf8) == scalar("SELECT archiveID FROM meta WHERE id=1") else { throw Self.unavailable }
            }
            if !marked {
                for table in ["preferences","snapshots","jobs","plans","sessions","runs","artifacts"] {
                    if try scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",[table]) != nil,
                       try scalar("SELECT 1 FROM "+table+" LIMIT 1") != nil { throw Self.unavailable }
                }
                guard try scalar("SELECT resultRevision+policyRevision FROM meta") == "0" else { throw Self.unavailable }
            }
            if ["1","2"].contains(prior) {
                try transaction {
                    guard try scalar("PRAGMA user_version") == prior else { throw AgentError.conflict }
                    if prior == "1" { for statement in Self.sessionSchema { try run(statement) } }
                    for statement in Self.analysisSchema { try run(statement) }
                    guard try rows("PRAGMA foreign_key_check").isEmpty else { throw Self.unavailable }
                }
            }
            if ["1","2","3"].contains(prior) { try transaction {
                guard try scalar("PRAGMA user_version") == "3" else { throw AgentError.conflict }
                for statement in Self.traceSchema { try run(statement) }
                try run("UPDATE plans SET state='stale',revision=revision+1 WHERE state IN ('prepared','queued')")
                try run("UPDATE plans SET state='interrupted',revision=revision+1 WHERE state IN ('checking','awaitingConfirmation','executing','settling')")
                guard try rows("PRAGMA foreign_key_check").isEmpty else { throw Self.unavailable }
                try run("PRAGMA user_version=4")
            } }
            if prior != "5" { try transaction {
                guard try scalar("PRAGMA user_version") == "4" else { throw AgentError.conflict }
                for statement in Self.decisionSchema { try run(statement) }
                try run("UPDATE plans SET state='stale',revision=revision+1 WHERE state IN ('prepared','queued')")
                try run("UPDATE plans SET state='interrupted',revision=revision+1 WHERE state IN ('checking','awaitingConfirmation','executing','settling')")
                try restoreUncertainClaims()
                guard try rows("PRAGMA foreign_key_check").isEmpty else { throw Self.unavailable }
                try run("PRAGMA user_version=5")
            } }
            try transaction {
                guard try scalar("PRAGMA user_version") == "5" else { throw AgentError.conflict }
                for statement in Self.preventionSchema { try run(statement) }
                try run("UPDATE plans SET state='stale',revision=revision+1 WHERE state IN ('prepared','queued')")
                try run("UPDATE plans SET state='interrupted',revision=revision+1 WHERE state IN ('checking','awaitingConfirmation','executing','settling')")
                try restoreUncertainClaims()
                guard try rows("PRAGMA foreign_key_check").isEmpty else { throw Self.unavailable }
                try run("PRAGMA user_version=6")
            }
        }
        if (Int(version ?? "") ?? 0) > Self.schema {
            throw AgentError("version_mismatch",dm("Der Verlauf braucht eine neuere Version von DiskMoth."),5)
        }
        guard try scalar("PRAGMA user_version") == String(Self.schema),
              let row = try rows("SELECT archiveID,secret FROM meta WHERE id=1").first else { throw Self.unavailable }
        archiveID = row[0]
        secret = row[1]
        if marked {
            guard try String(contentsOf: marker, encoding: .utf8) == archiveID else { throw Self.unavailable }
        } else {
            // Resume only a pristine, never-used database after interrupted initialization.
            guard write, try scalar("SELECT policyRevision+resultRevision+(SELECT count(*) FROM preferences)+(SELECT count(*) FROM snapshots)+(SELECT count(*) FROM jobs)+(SELECT count(*) FROM plans)+(SELECT count(*) FROM sessions) FROM meta") == "0" else { throw Self.unavailable }
            let temporary = marker.path + "." + randomID("")
            let fd = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw Self.unavailable }
            defer { close(fd); unlink(temporary) }
            guard Darwin.write(fd, archiveID, archiveID.utf8.count) == archiveID.utf8.count, fsync(fd) == 0,
                  renamex_np(temporary,marker.path,UInt32(RENAME_EXCL)) == 0 else { throw Self.unavailable }
        }
        if write {
            try run("PRAGMA synchronous=FULL")
            try run("PRAGMA wal_autocheckpoint=256")
            try run("PRAGMA journal_size_limit=1048576")
            guard let size = Int64(try scalar("PRAGMA page_size") ?? ""),
                  let pages = Int64(try scalar("PRAGMA page_count") ?? "") else { throw Self.unavailable }
            let target = try Self.pageLimit(pageSize:size, pages:pages, free:capacity(at:directory.path)?.free)
            guard let actual = Int64(try scalar("PRAGMA max_page_count=\(target)") ?? "") else { throw Self.unavailable }
            if actual != target {
                guard actual > target, let latest = Int64(try scalar("PRAGMA page_count") ?? ""),
                      latest >= actual else { throw Self.unavailable }
            }
        }
    }

    /// The freelist already belongs to the main file. Never shrink a populated store.
    static func pageLimit(pageSize: Int64, pages: Int64, free: Int64?) throws -> Int64 {
        guard (512...65536).contains(pageSize), pageSize.nonzeroBitCount == 1, pages >= 0,
              pages <= Int64.max / pageSize else { throw AgentError.store }
        let base = 64 * 1048576 / pageSize
        let cap = base * 4
        // Even below the normal reserve, a receipt or a cleanup journal may
        // need another page. Preserve at least 256 MiB of filesystem headroom.
        let space = max(0,free ?? 0)
        let emergency = min(4194304,max(0,space - 268435456))
        let growth = max(emergency,space - 2147483648) / pageSize
        return max(pages,base,min(cap,min(pages,cap) + min(growth,cap)))
    }

    deinit { sqlite3_close_v2(db) }

    private static let statements = [
        "CREATE TABLE meta(id INTEGER PRIMARY KEY CHECK(id=1),archiveID TEXT NOT NULL,secret TEXT NOT NULL,policyRevision INTEGER,resultRevision INTEGER)",
        "CREATE TABLE preferences(id TEXT PRIMARY KEY, scope TEXT NOT NULL, selector TEXT NOT NULL, effect TEXT NOT NULL, until INTEGER, revision INTEGER, UNIQUE(scope,selector))",
        "CREATE TABLE jobs(id TEXT PRIMARY KEY,type TEXT CHECK(type='refresh'),archiveID TEXT,ownerDigest TEXT,payload TEXT,state TEXT,createdAt INTEGER,deadline INTEGER,revision INTEGER,result TEXT)",
        "CREATE TABLE snapshots(id TEXT UNIQUE,revision INTEGER PRIMARY KEY AUTOINCREMENT,archiveID TEXT,scanAt INTEGER,probeAt INTEGER,evidenceAt INTEGER,rulesVersion INTEGER,policyRevision INTEGER,recordedAt INTEGER,digest TEXT,baseline INTEGER)",
        "CREATE TABLE snapshot_items(snapshotID TEXT REFERENCES snapshots(id) ON DELETE CASCADE,objectID TEXT,kind TEXT,state TEXT,bytes INTEGER,quality TEXT,PRIMARY KEY(snapshotID,objectID))",
        "CREATE TABLE plans(id TEXT PRIMARY KEY,requestID TEXT UNIQUE,requestDigest TEXT,snapshotID TEXT,createdAt INTEGER,expiresAt INTEGER,state TEXT,revision INTEGER,policyRevision INTEGER,rulesVersion INTEGER,actionID TEXT UNIQUE,result TEXT)",
        "CREATE TABLE plan_items(planID TEXT REFERENCES plans(id) ON DELETE CASCADE,candidateID TEXT,path TEXT,device INTEGER,inode TEXT,modifiedSeconds INTEGER,modifiedNanos INTEGER,manifestDigest TEXT,estimatedPrivateBytes INTEGER,reasonCodes TEXT,PRIMARY KEY(planID,candidateID))",
        "CREATE INDEX pending ON plans(state,createdAt)",
        "CREATE UNIQUE INDEX one_execution ON plans((1)) WHERE state IN ('checking','awaitingConfirmation','executing','settling')"
    ]

    private func failure() -> AgentError {
        switch sqlite3_errcode(db) {
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_CONSTRAINT: return AgentError("busy", dm("Ein anderer Vorgang hat Vorrang."), 4)
        case SQLITE_FULL: return AgentError("store_full", dm("Kein Platz für weitere Aufträge."), 4)
        default: return AgentError.store
        }
    }

    func rows(_ sql: String, _ args: [String?] = []) throws -> [[String]] {
        try withStatement(sql) { execute in try execute(args) }
    }

    func withStatement<T>(_ sql: String, _ body: (_ execute: ([String?]) throws -> [[String]]) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        return try body { args in
            guard sqlite3_reset(statement) == SQLITE_OK, sqlite3_clear_bindings(statement) == SQLITE_OK else { throw failure() }
            guard sqlite3_bind_parameter_count(statement) == Int32(args.count) else { throw AgentError.store }
            for (i, arg) in args.enumerated() {
                let index = Int32(i + 1)
                let rc = arg.map { sqlite3_bind_text(statement, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                    ?? sqlite3_bind_null(statement, index)
                guard rc == SQLITE_OK else { throw failure() }
            }
            var result: [[String]] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    result.append((0..<sqlite3_column_count(statement)).map {
                        sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? ""
                    })
                default: throw failure()
                }
            }
        }
    }

    @discardableResult func run(_ sql: String, _ args: [String?] = []) throws -> Int {
        _ = try rows(sql, args)
        return Int(sqlite3_changes(db))
    }

    func scalar(_ sql: String, _ args: [String?] = []) throws -> String? { try rows(sql, args).first?.first }
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            _ = try? run("ROLLBACK")
            throw error
        }
    }

    func maintain(now: Int) throws {
        try transaction {
            try run("DELETE FROM search_checks WHERE checkedAt<? AND rowid NOT IN (SELECT max(rowid) FROM search_checks GROUP BY areaID)",[String(now-30*86400)])
            try run("DELETE FROM resolutions WHERE expiresAt<? AND state NOT IN ('executing','measuring')",[String(now-30*86400)])
            try run("DELETE FROM action_events WHERE at<? AND (planID IS NULL OR planID NOT IN (SELECT planID FROM plan_claims))",[String(now-90*86400)])
            try run("DELETE FROM action_readings WHERE observedAt<?",[String(now-90*86400)])
            try prunePrevention(now)
            try pruneTraces(now)
            try pruneAnalysis(now: now)
            try pruneSessions(now: now)
            try run("DELETE FROM jobs WHERE deadline<?", [String(now - 86400)])
            try run("DELETE FROM preferences WHERE effect='defer' AND until<=?",[String(now)])
            try run("DELETE FROM plans WHERE createdAt<? AND id NOT IN (SELECT planID FROM plan_claims) AND state NOT IN ('checking','awaitingConfirmation','executing','settling')", [String(now - 30 * 86400)])
            if let base = try scalar("SELECT max(revision) FROM snapshots WHERE baseline=1 AND recordedAt<?", [String(now - 7 * 86400)]) {
                try run("DELETE FROM snapshots WHERE revision<?", [base])
            }
        }
        _ = try? run("PRAGMA wal_checkpoint(PASSIVE)")
    }

    func signal() throws {
        let path = directory.appendingPathComponent("signal").path
        _ = try Self.exists(path)
        let fd = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AgentError.store }
        defer { close(fd) }
        guard ftruncate(fd, 0) == 0, Darwin.write(fd, "1", 1) == 1 else { throw AgentError.store }
    }

    func claimApp() throws -> Int32 {
        let file = directory.appendingPathComponent("owner").path
        _ = try Self.exists(file)
        let fd = open(file, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AgentError.store }
        let tag = ownerTag(getpid())
        guard Archive.takeOwnerLock(fd), ftruncate(fd,0) == 0,
              Darwin.write(fd,tag,tag.utf8.count) == tag.utf8.count else {
            close(fd)
            throw AgentError("app_busy",dm("DiskMoth läuft bereits für diesen Verlauf."),4)
        }
        return fd
    }
}

extension AgentStore {
    /// The buffer is borrowed only until the next sqlite3_step.
    func visitCoverage(_ sql: String,_ args: [String],
                       _ visit: (String,Int64,UnsafeRawBufferPointer,Bool,Bool) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(stmt) }
        for (i,value) in args.enumerated() {
            guard sqlite3_bind_text(stmt,Int32(i+1),value,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self)) == SQLITE_OK else { throw failure() }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return
            case SQLITE_ROW:
                let id = sqlite3_column_text(stmt,0).map { String(cString:$0) } ?? ""
                guard let bytes = sqlite3_column_blob(stmt,2) else { throw AgentError.store }
                visit(id,sqlite3_column_int64(stmt,1),UnsafeRawBufferPointer(start:bytes,count:Int(sqlite3_column_bytes(stmt,2))),sqlite3_column_int(stmt,3) != 0,sqlite3_column_int(stmt,4) != 0)
            default: throw failure()
            }
        }
    }
}
