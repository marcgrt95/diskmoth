import Foundation

struct LossEpisode {
    struct Point {
        let at: Int
        let free: Int64
    }

    struct Root {
        let path: String
        let before, after: Int64?
        var writer: String?
        var reason: String?
    }

    static func followUp(start: Point, end: Point, clearedPath: String, observations: [Root], decision: JSONObject) -> JSONObject {
        let own = observations.filter { $0.path == clearedPath }
        let returned = own.contains { $0.before == 0 && ($0.after ?? 0) > 0 }
        return ["netFreeDeltaBytes":end.free-start.free,"returned":returned,
                "cause":returned ? "observed_return":decision["cause"] as? String ?? "unknown"]
    }

    static func trigger(_ points: [Point], at end: Point, last: Point?, action: Bool, build: Bool) -> (Point,String)? {
        let recent = points.filter { $0.at <= end.at && end.at-$0.at <= 1800 }
        if action { return (recent.last ?? end,"action") }
        if let fast = recent.filter({ end.at-$0.at <= 120 }).max(by:{ $0.free < $1.free }),
           fast.free-end.free >= gb { return (fast,build ? "build":"burst") }
        if let last, last.at < end.at, last.free-end.free >= 2*gb { return (last,"probe") }
        if let slow = recent.max(by:{ $0.free < $1.free }), slow.free-end.free >= 2*gb { return (slow,"slow") }
        return nil
    }

    static func balance(start: Int64, minimum: Int64, end: Int64, pathLoss: Int64?,
                        before: Int64? = nil) -> JSONObject {
        let loss = start-end
        return ["freeLossBytes":loss,"peakLossBytes":max(0,start-minimum),"recoveryBytes":end-minimum,
                "pendingFreeLossBytes":loss-(pathLoss ?? 0)-(before ?? 0),"priorFreeLossBytes":nullable(before)]
    }

    // Only top-level deltas enter the sum. Child rows are retained as evidence.
    static func sum(_ values: [Root]) -> Int64? {
        var roots = [String](), amounts = [Int64]()
        for r in values.sorted(by:{ $0.path.count < $1.path.count }) {
            guard let before = r.before, let after = r.after, !roots.contains(where:{ isUnder(r.path,$0) }) else { continue }
            roots.append(r.path)
            amounts.append(after-before)
        }
        return roots.isEmpty ? nil:checkedSum(amounts)
    }

    static func comparable(_ old: Scan, _ new: Scan) -> Bool {
        !old.incomplete && !new.incomplete && old.root == new.root && old.vanished == 0 && new.vanished == 0 &&
        old.denied.count == old.deniedCount && new.denied.count == new.deniedCount &&
        Set(old.denied.map(\.path)) == Set(new.denied.map(\.path))
    }
}

extension AgentStore {
    private static let lossColumns = """
      SELECT id,fromAt,lowAt,toAt,freeStart,freeMinimum,freeEnd,state,reason,nextCheckAt,revision,trigger,round,updatedAt
      FROM loss_episodes
      """

    func incidentIDs(_ from: Int, _ to: Int) throws -> [String] {
        try rows("SELECT id FROM loss_episodes WHERE fromAt<=? AND toAt>=? ORDER BY fromAt DESC,id LIMIT 10",
                 [String(to),String(from)]).map { $0[0] }
    }

    /// The observed minimum includes both endpoints. Missing probes never extend path coverage.
    @discardableResult
    func observeLoss(points: [LossEpisode.Point], end: LossEpisode.Point, last: LossEpisode.Point?,
                     gap: Bool = false, action: Bool = false, build: Bool = false,
                     container: String, boot: String) throws -> (probe:Bool,burst:Bool) {
        let signal = LossEpisode.trigger(points,at:end,last:last,action:action,build:build)
        return try transaction {
            let time = String(end.at)
            try run("""
              UPDATE loss_episodes SET state='partial',reason=coalesce(reason,'deadline'),nextCheckAt=NULL,revision=revision+1
              WHERE state IN ('observing','awaiting_scan') AND (bootID<>? OR containerID<>? OR updatedAt<=? OR toAt>?)
              """,[boot,container,String(end.at-3600),time])
            if let row = try rows(Self.lossColumns + " WHERE containerID=? AND bootID=? AND state IN ('observing','awaiting_scan') ORDER BY fromAt DESC LIMIT 1",[container,boot]).first,
               let start = Int(row[13]), let low = Int64(row[5]), let round = Int(row[12]) {
                let elapsed = end.at-start
                let partial = elapsed >= 3600
                let due = !partial && (Int(row[9]) ?? Int.max) <= end.at
                let nextRound = round + (due ? 1:0)
                let next = nextRound < 3 && !partial ? String(start+[15,60,180][nextRound]):nil
                let state = partial ? "partial":nextRound >= 3 ? "awaiting_scan":"observing"
                let reason = gap ? "event_gap":partial ? "deadline":row[8]
                try run("""
                  UPDATE loss_episodes SET lowAt=?,freeMinimum=?,toAt=?,freeEnd=?,state=?,round=?,nextCheckAt=?,
                    reason=?,revision=revision+CASE WHEN freeMinimum<>? OR state<>? OR coalesce(reason,'')<>? OR round<>? THEN 1 ELSE 0 END WHERE id=?
                  """,[end.free < low ? time:row[2],String(min(low,end.free)),time,String(end.free),state,
                       String(nextRound),next,reason,String(min(low,end.free)),state,reason,String(nextRound),row[0]])
                try run("INSERT OR REPLACE INTO loss_points VALUES(?,?,?)",[row[0],time,String(end.free)])
                return (due,elapsed < 120)
            }
            guard let (begin,trigger) = signal, begin.at <= end.at else { return (false,false) }
            if let previous = try scalar("SELECT max(toAt) FROM loss_episodes WHERE bootID=? AND containerID=?",[boot,container]).flatMap(Int.init),
               previous >= begin.at && !action { return (false,false) }
            let low = (points.filter { $0.at >= begin.at && $0.at <= end.at } + [begin,end]).min { $0.free < $1.free }!
            let id = randomID("L_")
            try run("""
              INSERT INTO loss_episodes(id,containerID,bootID,fromAt,lowAt,toAt,freeStart,freeMinimum,freeEnd,
                trigger,state,coverage,reason,nextCheckAt,updatedAt)
              VALUES(?,?,?,?,?,?,?,?,?,?,'observing','none',?,?,?)
              """,[id,container,boot,String(begin.at),String(low.at),time,String(begin.free),
                   String(low.free),String(end.free),trigger,gap ? "event_gap":"missing_baseline",String(end.at+15),time])
            for point in [begin]+points.filter({ $0.at > begin.at && $0.at < end.at }).suffix(180)+[end] {
                try run("INSERT OR IGNORE INTO loss_points VALUES(?,?,?)",[id,String(point.at),String(point.free)])
            }
            return (true,true)
        }
    }

    func lossInterval(from: LossEpisode.Point, to: LossEpisode.Point, roots: [LossEpisode.Root],
                      basis: String, visible: Int64?, other: Int64?, gap: Bool, complete: Bool) throws {
        guard from.at < to.at else { return }
        let amount = complete && !gap ? visible:nil
        let loss = from.free-to.free
        let residual = amount.flatMap { v in other.flatMap { o in checkedSum([loss,-v,-o]) } }
        let coverage = gap ? "event_gap":!complete ? "access_changed":amount == nil ? "missing_baseline":
            other == nil ? "partial_roots":"measured"
        try transaction {
            guard let row = try rows(Self.lossColumns + " WHERE state IN ('observing','awaiting_scan') AND fromAt<=? ORDER BY fromAt DESC LIMIT 1",[String(to.at)]).first,
                  let start = Int(row[1]), let freeStart = Int64(row[4]), let low = Int64(row[5]) else { return }
            let id = row[0], seq = String((Int(try scalar("SELECT max(seq) FROM loss_intervals WHERE episodeID=?",[id]) ?? "") ?? 0)+1)
            let usable = from.at != start || from.free == freeStart
            let reason = usable ? coverage:"different_baseline"
            try run("""
              INSERT INTO loss_intervals VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
              """,[id,seq,String(from.at),String(to.at),basis,String(loss),amount.map(String.init),other.map(String.init),
                   residual.map(String.init),usable && residual != nil ? "measured":"partial",reason,String(from.free),String(to.free)])
            // Bind an observed directory to indexed children without attributing the
            // entire directory to a writer. Multiple candidates always remain shared.
            let evidence = try rows("""
              SELECT t.stepID,t.relation,t.pathKey,r.canonicalPath,t.relativePath FROM output_traces t
              JOIN run_steps s ON s.stepID=t.stepID JOIN runs x ON x.id=s.runID
              JOIN session_roots r ON r.sessionID=x.sessionID
              WHERE t.firstAt<=? AND t.lastAt>=? AND t.change NOT IN ('baseline','directory_stamp')
              ORDER BY t.lastAt DESC LIMIT 2001
              """,[String(to.at),String(from.at)])
            var children = [String:Set<String>]()
            if evidence.count <= 2000 {
                for trace in evidence where !trace[4].isEmpty {
                    var path = trace[3]+"/"+trace[4]
                    while path.count > trace[3].count {
                        path = (path as NSString).deletingLastPathComponent
                        children[path,default:[]].insert(trace[0])
                    }
                }
            }
            let direct = Dictionary(grouping:evidence,by:{ $0[2] })
            for root in roots.prefix(2000) where validAgentPath(root.path) && !privateAgentPath(root.path) {
                let pathKey = digest([archiveID,root.path])
                let exact = direct[pathKey] ?? []
                let ids = (children[root.path] ?? []).union(exact.map { $0[0] })
                let matched = ids.count == 1 && evidence.count <= 2000 ? ids.first:nil
                let before = complete && !gap ? root.before:nil
                let relation = before == nil ? "firstObserved":ids.count > 1 ? "conflicting":
                    matched == nil ? "unknown":exact.first?[1] ?? "descendant"
                try run("""
                  INSERT OR IGNORE INTO loss_roots(episodeID,seq,pathKey,before,peak,after,relation,source,confidence,
                    writerKey,stepID,reason,path) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
                  """,[id,seq,pathKey,before.map(String.init),[before,root.after].compactMap{$0}.max().map(String.init),
                       root.after.map(String.init),relation,basis,matched == nil ? "observed":"linked",root.writer,matched,
                       root.reason ?? reason,root.path])
            }
            try run("INSERT OR REPLACE INTO loss_points VALUES(?,?,?)",[id,String(to.at),String(to.free)])
            let settled = usable && residual.map { abs($0) < 256*mib && ($0 == 0 || abs($0) < abs(loss)/10) } == true
            let time = String(to.at)
            try run("""
              UPDATE loss_episodes SET lowAt=?,freeMinimum=?,toAt=?,freeEnd=?,state=?,coverage=?,reason=?,
                scanFrom=?,scanTo=?,nextCheckAt=?,revision=revision+1 WHERE id=? AND toAt<=?
              """,[low > to.free ? time:row[2],String(min(low,to.free)),time,String(to.free),settled ? "closed":row[7],
                   coverage,settled ? nil:reason,String(from.at),time,settled ? nil:row[9],id,time])
        }
    }

    func incidents(_ args: AgentRequest, local: Bool = false) throws -> JSONObject {
        if let id = args.id {
            guard let row = try rows(Self.lossColumns + " WHERE id=?",[id]).first else { throw AgentError("incident_missing",dm("Einbruch nicht gefunden.")) }
            var decision = try lossDecision(row)
            if args.focus != nil { decision["next"] = NSNull() }
            var data: JSONObject = ["decision":decision,"incidentID":id,"reasons":[decision["reasonCode"]!]]
            if args.focus == "paths" {
                data["points"] = try rows("SELECT at,free FROM loss_points WHERE episodeID=? ORDER BY at",[id]).map {
                    ["at":Int($0[0]) ?? 0,"free":Int($0[1]) ?? 0]
                }
            }
            if let focus = args.focus {
                let gaps = focus == "gaps"
                let detail = try rows(gaps ? """
                  SELECT startAt,endAt,coverageCode,quality FROM loss_intervals
                  WHERE episodeID=? AND quality<>'measured' ORDER BY seq
                  """:"""
                  SELECT i.startAt,i.endAt,t.pathKey,t.path,t.before,t.peak,t.after,t.relation,t.confidence,t.writerKey,
                    t.stepID,t.reason,s.runID FROM loss_roots t JOIN loss_intervals i USING(episodeID,seq)
                  LEFT JOIN run_steps s ON s.stepID=t.stepID WHERE t.episodeID=?
                  \(focus == "writers" ? "AND (t.writerKey IS NOT NULL OR t.stepID IS NOT NULL)":"")
                  ORDER BY i.seq,t.peak DESC,t.pathKey
                  """,[id])
                let part = try page(detail,request:args,binding:digest([id,row[10],focus,try encoded(detail)]),token:LocalToken(secret)) { r -> JSONObject in
                    var item: JSONObject = ["from":nullable(Int(r[0])),"to":nullable(Int(r[1]))]
                    if gaps { item["reasonCode"] = r[2]; return item }
                    let before = Int64(r[4]), after = Int64(r[6]), peak = Int64(r[5])
                    item["pathKey"] = r[2]
                    item["label"] = String((r[3] as NSString).lastPathComponent.prefix(80))
                    if local { item["path"] = r[3] }
                    item["beforeBytes"] = nullable(before)
                    item["afterBytes"] = nullable(after)
                    item["peakBytes"] = nullable(peak)
                    item["temporaryBytes"] = nullable(peak.flatMap { p in after.flatMap { a in before.map { max(0,p-max(a,$0)) } } })
                    item["relation"] = r[7]
                    item["confidence"] = r[8]
                    item["writerKey"] = r[9]
                    item["stepID"] = r[10]
                    item["reasonCode"] = r[11]
                    item["runID"] = r[12]
                    item["protection"] = "observation_only"
                    return item
                }
                data.merge(part) { _,value in value }
            }
            return data
        }
        guard let from = args.from, let to = args.to, from < to else { throw AgentError.invalid }
        let list = try rows(Self.lossColumns+" WHERE toAt>=? AND fromAt<=? ORDER BY fromAt DESC,id",[String(from),String(to)])
        return try page(list,request:args,binding:digest([archiveID]+list.map { $0[0]+"/"+$0[10] }),token:LocalToken(secret)) { r in
            ["id":r[0],"decision":try lossDecision(r)]
        }
    }

    private func lossDecision(_ r: [String]) throws -> JSONObject {
        guard let from = Int(r[1]),let to = Int(r[3]),let free = Int64(r[4]),let low = Int64(r[5]),let end = Int64(r[6]) else { throw AgentError.store }
        let intervals = try rows("""
          SELECT startAt,endAt,freeLoss,visibleDelta,otherDelta,residual,basis,quality,coverageCode,freeStart,freeEnd
          FROM loss_intervals WHERE episodeID=? AND endAt>=? AND endAt<=? ORDER BY endAt DESC,seq DESC
          """,[r[0],r[1],r[3]])
        let span = intervals.first { $0[7] == "measured" }
        let aligned = span ?? intervals.first { $0[8] == "partial_roots" }
        let prior = aligned.flatMap { (Int($0[0]) ?? from) > from ? Int64($0[9]).map { free-$0 }:nil }
        var values = LossEpisode.balance(start:free,minimum:low,end:end,pathLoss:aligned.flatMap { Int64($0[2]) },before:prior)
        if let comparison = aligned, let start = Int(comparison[0]), let a = Int64(comparison[9]), let b = Int64(comparison[10]) {
            values["pendingFreeLossBytes"] = b-end
            if start < from {
                values["preEpisodeInterval"] = ["from":start,"to":from,"freeLossBytes":a-free] as JSONObject
            }
        }
        values["from"] = from
        values["to"] = to
        values["lowAt"] = nullable(Int(r[2]))
        values["revision"] = nullable(Int(r[10]))
        values["probeAtLow"] = intervals.contains { $0[1] == r[2] }
        values["pathInterval"] = NSNull()
        if let s = span {
            values["pathInterval"] = ["from":nullable(Int(s[0])),"to":nullable(Int(s[1])),"freeLossBytes":nullable(Int64(s[2])),
                "visibleDeltaBytes":nullable(Int64(s[3])),"otherDeltaBytes":nullable(Int64(s[4])),
                "residualBytes":nullable(Int64(s[5]))] as JSONObject
        }
        if let part = aligned, part[7] == "partial", let loss = Int64(part[2]), let visible = Int64(part[3]) {
            values["partialInterval"] = ["from":nullable(Int(part[0])),"to":nullable(Int(part[1])),
                "visibleDeltaBytes":visible,"uncoveredDeltaBytes":loss-visible] as JSONObject
        }
        let tracks = try rows("""
          SELECT pathKey,before,peak,after FROM loss_roots JOIN loss_intervals USING(episodeID,seq)
          WHERE episodeID=? AND startAt>=? AND endAt<=? ORDER BY seq
          """,[r[0],r[1],r[3]])
        let temporary: [Int64] = Dictionary(grouping:tracks,by:{ $0[0] }).values.compactMap { samples in
            guard let before = samples.first.flatMap({ Int64($0[1]) }),let after = samples.last.flatMap({ Int64($0[3]) }),
                  let peak = samples.compactMap({ Int64($0[2]) }).max() else { return nil }
            return max(0,peak-max(before,after))
        }
        values["largestTemporaryBytes"] = nullable(temporary.max())
        values["cause"] = tracks.contains { $0[1] != "" && $0[3] != "" && $0[1] != $0[3] } ? "observed_change":"unknown"
        let reason = r[8].isEmpty ? "measured":r[8]
        return Decision.make(r[0],to,r[7],reason,span == nil ? dm("Für den gesamten Zeitraum fehlt eine vergleichbare Pfadmessung."):dm("Die Bilanz trennt Pfade, Volumes und offenen Rest."),
            values,next:intervals.isEmpty ? nil:Decision.read(.incidents,["id":r[0],"focus":"paths"]),check:Int(r[9]))
    }
}
