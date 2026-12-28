import Foundation
import SQLite3

/// Separate, bounded storage: no migration of the measurement log or job store.
/// One writer owns the monitor lock. CLI and MCP only open read-only connections.
final class HealthHistory {
    private var db: OpaquePointer?
    private var lastPrune: Int?
    static let lifetime = 86_400
    static let freshness = 45

    init(_ folder: URL, write: Bool = false, reserving: Bool = false) throws {
        let path = folder.appendingPathComponent("load-v1.sqlite").path
        if write {
            let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            guard fd >= 0 else { throw AgentError.store }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd,&info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
                  info.st_mode & S_IFMT == S_IFREG, fchmod(fd,0o600) == 0 else { throw AgentError.store }
        }
        let flags = write || reserving ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(path,&db,flags | SQLITE_OPEN_NOFOLLOW,nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw AgentError.store
        }
        sqlite3_busy_timeout(db, 100)
        if write {
            let setup = """
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=NORMAL;
                PRAGMA wal_autocheckpoint=128;
                PRAGMA secure_delete=ON;
                CREATE TABLE IF NOT EXISTS frames(
                    at INTEGER PRIMARY KEY, score INTEGER, cpu REAL, ram INTEGER, swap INTEGER, free INTEGER,
                    frame BLOB NOT NULL
                );
                CREATE TABLE IF NOT EXISTS admissions(slot INTEGER PRIMARY KEY CHECK(slot=1), sample INTEGER NOT NULL);
                """
            guard sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK else { throw AgentError.store }
        }
    }

    deinit { sqlite3_close(db) }

    private func statement(_ sql: String) throws -> OpaquePointer {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let prepared = query else { throw AgentError.store }
        return prepared
    }

    /// One voluntary admission per observation, even across separate CLI processes.
    /// No identity or command is kept. The next measurement expires the claim.
    func claim(_ at: Int) throws -> Bool {
        let q = try statement("""
            INSERT INTO admissions(slot,sample) SELECT 1,?1 WHERE ?1 = (SELECT max(at) FROM frames)
            ON CONFLICT(slot) DO UPDATE SET sample=excluded.sample WHERE admissions.sample <> excluded.sample
            """)
        defer { sqlite3_finalize(q) }
        sqlite3_bind_int64(q,1,Int64(at))
        guard sqlite3_step(q) == SQLITE_DONE else { throw AgentError.store }
        return sqlite3_changes(db) == 1
    }

    func reserved(_ at: Int) throws -> Bool {
        let q = try statement("SELECT 1 FROM admissions WHERE slot=1 AND sample=?")
        defer { sqlite3_finalize(q) }
        sqlite3_bind_int64(q,1,Int64(at))
        return sqlite3_step(q) == SQLITE_ROW
    }

    func record(_ frame: HealthFrame) throws {
        let query = try statement("INSERT OR REPLACE INTO frames(at,score,frame,cpu,ram,swap,free) VALUES(?,?,?,?,?,?,?)")
        defer { sqlite3_finalize(query) }
        let data = try (JSONEncoder().encode(frame) as NSData).compressed(using:.lzfse)
        sqlite3_bind_int64(query, 1, Int64(frame.at))
        sqlite3_bind_int(query, 2, Int32(frame.importance))
        if let cpu = frame.cpu { sqlite3_bind_double(query,4,cpu) }
        if let ram = frame.ram { sqlite3_bind_int64(query,5,ram) }
        if let swap = frame.swap { sqlite3_bind_int64(query,6,swap) }
        sqlite3_bind_int64(query,7,frame.free)
        guard sqlite3_bind_blob(query, 3, data.bytes, Int32(data.length), unsafeBitCast(-1, to:sqlite3_destructor_type.self)) == SQLITE_OK,
              sqlite3_step(query) == SQLITE_DONE else { throw AgentError.store }
        if lastPrune == nil || frame.at - (lastPrune ?? 0) >= 300 {
            let prune = try statement("DELETE FROM frames WHERE at < ? OR at > ?")
            defer { sqlite3_finalize(prune) }
            sqlite3_bind_int64(prune, 1, Int64(frame.at - Self.lifetime))
            sqlite3_bind_int64(prune, 2, Int64(frame.at))
            guard sqlite3_step(prune) == SQLITE_DONE else { throw AgentError.store }
            lastPrune = frame.at
        }
    }

    private func read(_ query: OpaquePointer) throws -> HealthFrame {
        let length = Int(sqlite3_column_bytes(query,0))
        guard length > 0, length <= 1_048_576, let bytes = sqlite3_column_blob(query,0) else { throw AgentError.store }
        // The chart can restore hundreds of frames on the same queue turn.
        return try autoreleasepool {
            let body = try NSData(bytes:bytes,length:length).decompressed(using:.lzfse)
            return try JSONDecoder().decode(HealthFrame.self,from:body as Data)
        }
    }

    func lookup(at requested: Int?, now: Int) throws -> HealthFrame? {
        let query = try statement("SELECT frame FROM frames WHERE at BETWEEN ? AND ? ORDER BY at DESC LIMIT 1")
        defer { sqlite3_finalize(query) }
        let end = requested ?? now
        guard end <= now else { return nil }
        let start = requested == nil ? now - Self.lifetime : max(now - Self.lifetime,end - Self.freshness)
        sqlite3_bind_int64(query,1,Int64(start))
        sqlite3_bind_int64(query,2,Int64(end))
        switch sqlite3_step(query) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW: return try read(query)
        default: throw AgentError.store
        }
    }

    /// Compute the same selection as the live chart before decoding the larger
    /// process lists. Every selected value still references its own observation.
    func chart(now: Int) throws -> [HealthFrame] {
        let meta = try statement("SELECT at,score,cpu,ram,swap,free FROM frames WHERE at BETWEEN ? AND ? ORDER BY at")
        defer { sqlite3_finalize(meta) }
        sqlite3_bind_int64(meta,1,Int64(now - Self.lifetime))
        sqlite3_bind_int64(meta,2,Int64(now))
        var readings = [ChartReading]()
        while true {
            let step = sqlite3_step(meta)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw AgentError.store }
            let values = (2...5).map { (index:Int32) -> Double? in
                sqlite3_column_type(meta,index) == SQLITE_NULL ? nil : sqlite3_column_double(meta,index)
            }
            readings.append(ChartReading(at:Int(sqlite3_column_int64(meta,0)),
                score:Int(sqlite3_column_int(meta,1)),values:values))
        }
        let selection = ChartReading.selected(readings,now:now)
        guard !selection.isEmpty else { return [] }
        let times = selection.map(String.init).joined(separator:",")
        let query = try statement("SELECT frame FROM frames WHERE at IN (\(times)) ORDER BY at")
        defer { sqlite3_finalize(query) }
        var result = [HealthFrame]()
        var missing = false
        while true {
            switch sqlite3_step(query) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                guard var frame = try? read(query) else { missing = true; continue }
                frame.gap = frame.gap || missing
                result.append(frame)
                missing = false
            default: throw AgentError.store
            }
        }
    }
}

private struct ChartReading {
    let at, score: Int
    let values: [Double?]

    /// Preserve both extrema for each curve plus the strongest diagnosis.
    /// Split at real gaps, keeping the previous and following endpoints.
    static func selected(_ points: [Self], now: Int) -> Set<Int> {
        var times = Set<Int>()
        var bucket: Int?
        var rows = [Self]()
        func flush() {
            if let peak = rows.max(by:{ $0.score < $1.score }) { times.insert(peak.at) }
            for index in 0..<4 {
                let present = rows.filter { $0.values[index] != nil }
                if let min = present.min(by:{ $0.values[index]! < $1.values[index]! }),
                   let max = present.max(by:{ $0.values[index]! < $1.values[index]! }) {
                    times.insert(min.at)
                    times.insert(max.at)
                }
            }
            rows.removeAll(keepingCapacity:true)
        }
        var previous: Int?
        for point in points where point.at >= now - HealthHistory.lifetime && point.at <= now {
            let interval = point.at > now - 3600 ? 60 : 900
            let key = point.at / interval
            if point.score >= 10000 {
                if let previous { times.insert(previous) }
                times.insert(point.at)
                flush()
            }
            previous = point.at
            if point.at > now - 900 {
                times.insert(point.at)
                continue
            }
            if key != bucket { flush(); bucket = key }
            rows.append(point)
        }
        flush()
        return times
    }
}

extension HealthFrame {
    var importance: Int {
        let severity = advice == "wait" ? 3 : advice == "limit" ? 2 : 0
        return (gap ? 10000 : 0) + severity * 1000 + (alerts.isEmpty ? 0 : 500) + Int(cpu ?? 0)
    }

    static func compact(_ samples: [Self], now: Int) -> [Self] {
        let points = samples.map { frame in
            ChartReading(at:frame.at,score:frame.importance,
                values:[frame.cpu,frame.ram.map(Double.init),frame.swap.map(Double.init),Double(frame.free)])
        }
        let selected = ChartReading.selected(points,now:now)
        return samples.filter { selected.contains($0.at) }
    }
}
