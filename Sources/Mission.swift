import Foundation

/// A path balance always covers the entire registered run. An I/O observation is
/// independent of that balance and can never supply an artifact or a delete target.
struct Mission: Codable {
    struct Track: Codable {
        let id, client, project, task, root, state: String
        let from: Int
        var to: Int
        var sessionID: String?
        var variant: String?
        var growth, peak, written: Int64?
        var measuredAt: Int?
        var shared = false
        var parallel = false
        var paths = [String]()
        var more = 0
    }
    let tracks: [Track]
    let omitted: Int
    let sampledAt: Int?

    static func observed(_ pulses: [Pulse], from: Int, to: Int) -> [Track] {
        var index = [String:Int](), result = [Track]()
        for pulse in pulses where pulse.at >= from && pulse.at <= to {
            guard let seconds = pulse.elapsed, (1...90).contains(seconds) else { continue }
            for w in pulse.writers where ["Codex","Claude","Xcode"].contains(w.app) {
                let paths = (w.paths ?? []).filter { validAgentPath($0) && !privateAgentPath($0) }
                let roots = Set(paths.compactMap { ProjectRoot($0)?.path })
                guard roots.count <= 1, w.paths == nil || (!paths.isEmpty && paths.count == w.paths?.count &&
                          paths.allSatisfy({ ProjectRoot($0) != nil })),
                      let root = roots.first ?? w.cwd.flatMap({ ProjectRoot($0)?.path }),
                      let project = ProjectRoot(root), !privateAgentPath(root), validAgentPath(root),
                      let written = Int64(exactly:w.written) else { continue }
                let key = w.app + ":" + root
                let start = pulse.at - seconds
                if index[key].map({ start - result[$0].to > 45 }) ?? true {
                    index[key] = result.count
                    result.append(Track(id:"io_" + digest([key,String(start)]),client:w.app,project:project.name,
                        task:w.process,root:root,state:"observed",from:start,to:pulse.at,written:0))
                }
                guard let i = index[key] else { continue }
                result[i].to = pulse.at
                result[i].written = result[i].written.flatMap { checkedSum([$0,written]) }
                for p in paths where isUnder(p,root) && !result[i].paths.contains(p) && result[i].paths.count < 8 {
                    result[i].paths.append(p)
                }
            }
        }
        return result
    }

    struct Live {
        let at: Int
        let values: [String:RunMeasurement.Value]
    }

    // Only while the window is open or on explicit request. No walks on the monitor queue.
    static func sample(_ db: AgentStore, now: Int) throws -> Live {
        let paths = try db.rows("""
            SELECT t.path FROM run_roots t JOIN runs r ON r.id=t.runID JOIN sessions s ON s.id=r.sessionID
            WHERE r.endedAt IS NULL AND s.state='active' AND s.heartbeatAt>? AND t.source<>'shared'
            AND t.before IS NOT NULL ORDER BY r.startedAt DESC,t.path LIMIT 8
            """,[String(now-300)]).map { $0[0] }
        return Live(at:now,values:RunMeasurement.measure(paths,budget:1.5))
    }

    static func read(_ db: AgentStore, pulses: [Pulse], from: Int, to: Int, now: Int,
                     live: Live? = nil, project: String? = nil) throws -> Mission {
        let records = try db.rows(AgentStore.sessionQuery + """
             WHERE s.startedAt<=? AND (r.endedAt IS NULL OR r.endedAt>=?) AND (? IS NULL OR s.project=? OR s.projectID=?)
             ORDER BY s.endedAt IS NULL DESC,s.startedAt DESC,s.id LIMIT 201
            """,[String(to),String(from),project,project,project])
        var tracks = [Track]()
        for row in records.prefix(200) {
            let s = try SessionRecord(row)
            guard let r = try db.rows("""
                SELECT variant,endedAt,observedPeak,overlap,freeStart,freeMinimum,sampleCount,ioBytes
                FROM runs WHERE id=?
                """,[s.runID]).first else { continue }
            let roots = try db.rows("""
                SELECT path,before,identity,source,attributedBytes FROM run_roots WHERE runID=? ORDER BY path
                """,[s.runID])
            let state = s.status(now)
            var t = Track(id:s.runID,client:s.client,project:s.project,task:s.task,root:s.root,state:state,
                from:s.started,to:Int(r[1]) ?? (state == "uncertain" ? s.heartbeat : now),sessionID:s.id,variant:r[0])
            guard t.to >= from else { continue }
            t.parallel = r[3] == "1"
            t.shared = roots.contains { $0[3] == "shared" }
            t.written = Int64(r[7])
            t.peak = Int64(r[2])
            if s.ended == nil, let start = Int64(r[4]), let low = Int64(r[5]), low >= 0, start >= low,
               (Int(r[6]) ?? 0) >= 2 { t.peak = start-low }
            var amounts = [Int64]()
            for item in roots where item[3] != "shared" {
                if s.ended != nil {
                    if let n = Int64(item[4]) { amounts.append(n) }
                } else if state == "active", let live, live.at >= s.started, (0...75).contains(now-live.at),
                          let value = live.values[item[0]], let bytes = value.bytes, let before = Int64(item[1]), before >= 0,
                          item[2].isEmpty || item[2] == value.identity {
                    amounts.append(bytes-before)
                }
            }
            if !amounts.isEmpty && amounts.count == roots.count {
                t.growth = checkedSum(amounts)
                t.measuredAt = s.ended ?? live?.at
            }
            let outputs = try db.rows("""
                SELECT DISTINCT a.canonicalPath FROM artifacts a JOIN artifact_sources x ON a.id=x.artifactID
                WHERE x.sessionID=? ORDER BY a.canonicalPath LIMIT 21
                """,[s.id]).map { $0[0] }
            let paths = (outputs + roots.map { $0[0] }.filter { !outputs.contains($0) }).filter { !privateAgentPath($0) }
            t.paths = Array(paths.prefix(20))
            t.more = max(0,paths.count-20)
            tracks.append(t)
        }
        let io = observed(pulses,from:from,to:to).filter { project == nil || project == $0.project }
        tracks += io
        tracks.sort { a,b in
            if (a.state == "active") != (b.state == "active") { return a.state == "active" }
            return a.to != b.to ? a.to > b.to : a.id < b.id
        }
        return Mission(tracks:Array(tracks.prefix(240)),omitted:max(0,tracks.count-240)+max(0,records.count-200),
                       sampledAt:pulses.last?.at)
    }
}

extension StorageService {
    func mission(_ args: AgentRequest) throws -> AgentResponse {
        let now = clock(), end = args.to ?? now
        let start = args.from ?? max(0,end-86400)
        guard start < end, end <= now, end-start <= 7*86400 else { throw AgentError.invalid }
        let db = try AgentStore(archive.folder)
        let live = end >= now-45 ? try Mission.sample(db,now:now) : nil
        let report = try Mission.read(db,pulses:archive.pulses(),from:start,to:end,now:now,live:live,project:args.project)
        let items = report.tracks.filter { args.id == nil || $0.id == args.id }
        var result = try page(items,request:args,binding:digest(items.map(\.id)),token:LocalToken(db.secret)) { t in
            var data = try jsonValue(t) as? JSONObject ?? [:]
            if args.id == nil { data.removeValue(forKey:"paths"); data.removeValue(forKey:"root") }
            return data
        }
        result["omittedAtLeast"] = report.omitted
        result["sampledAt"] = nullable(report.sampledAt)
        result["scope"] = "whole runs intersecting interval; observed I/O is not growth; APFS peak is container-wide; never sum"
        return AgentResponse(result)
    }
}
