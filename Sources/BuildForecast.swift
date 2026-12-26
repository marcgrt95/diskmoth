import Foundation

struct BuildRun {
    let id, task, variant: String
    let start, end: Int
    let peak, growth: Int64
    let exclusion: String?

    init(_ row: [String], now: Int) {
        id = row[0]; task = row[1]; variant = row[2]
        start = Int(row[3]) ?? -1
        end = Int(row[4]) ?? -1
        peak = Int64(row[5]) ?? -1
        growth = Int64(row[6]) ?? 0
        let capacity = row[7...9].compactMap(Int64.init).filter { $0 >= 0 }
        let reasons = (try? decoded([String].self,row[15])) ?? ["unknown"]
        if row[10] != "succeeded" { exclusion = "not_successful" }
        else if row[11] != "0" || reasons.contains("overlap") { exclusion = "overlap" }
        else if row.count < 17 || Double(row[16])?.isFinite != true { exclusion = "sleep_unknown" }
        else if reasons.contains(where:{ $0.contains("sleep") }) { exclusion = "sleep_or_clock_change" }
        else if start < 0 || end < start || end > now { exclusion = "invalid_interval" }
        else if end - start < 5 || (Int(row[12]) ?? 0) < 3 { exclusion = "no_intermediate_sample" }
        else if !(0...15).contains(Int(row[13]) ?? -1) { exclusion = "sample_gap" }
        else if capacity.count != 3 || capacity[1] > min(capacity[0],capacity[2]) || peak != capacity[0]-capacity[1] {
            exclusion = "capacity_missing"
        } else if row[14] != "measured" || !reasons.isEmpty || Int64(row[6]) == nil {
            exclusion = reasons.first ?? "incomplete"
        } else { exclusion = nil }
    }

    static func read(_ db: AgentStore, project: String, now: Int) throws -> [BuildRun] {
        try db.rows("""
            SELECT id,taskKind,variant,startedAt,endedAt,observedPeak,netAllocated,freeStart,freeMinimum,freeEnd,
                   outcome,overlap,sampleCount,maxGap,quality,blockers,bootOffset
            FROM runs WHERE projectID=? AND startedAt>=? ORDER BY startedAt DESC,id
            """,[project,String(now-90*86400)]).map { BuildRun($0,now:now) }
    }
}

struct BuildForecast {
    let comparable: [BuildRun]
    let excluded: [String:Int]

    init(_ runs: [BuildRun], task: String, variant: String) {
        var kept = [BuildRun](), reasons = [String:Int]()
        var inspected = 0
        for run in runs {
            if variant == "unknown" { reasons["unknown_variant",default:0] += 1 }
            else if run.task != task { reasons["other_task",default:0] += 1 }
            else if run.variant != variant { reasons["other_variant",default:0] += 1 }
            else if inspected >= 30 { reasons["older",default:0] += 1 }
            else {
                inspected += 1
                if let reason = run.exclusion { reasons[reason,default:0] += 1 }
                else { kept.append(run) }
            }
        }
        comparable = kept
        excluded = reasons
    }

    var p90: Int64? {
        let peaks = comparable.map(\.peak).sorted()
        return peaks.count < 10 ? nil : peaks[(9*peaks.count+9)/10-1]
    }

    func report(free: Int64?, target: Int64) -> JSONObject {
        let peaks = comparable.map(\.peak).sorted()
        let n = peaks.count
        let p90 = self.p90
        let low = free.flatMap { value in p90.map { value - $0 } }
        return ["state":n < 5 ? "insufficient_history" : n < 10 ? "typical_only":"estimated",
                "n":n,"excluded":excluded,"from":nullable(comparable.last?.start),"to":nullable(comparable.map(\.end).max()),
                "sampleSeconds":5,"maxGapSeconds":15,"peakMedian":nullable(n < 5 ? nil : medianBytes(peaks)),
                "peakP90":nullable(p90),"observedMax":nullable(peaks.last),"freeNow":nullable(free),
                "expectedFreeLow":nullable(low),"possibleShortfall":nullable(low.map { max(0,-$0) }),
                "fitsObservedDemand":nullable(low.map { $0 >= 0 }),"target":nullable(Settings(target:target).reserve),
                "reserveMet":nullable(target > 0 ? low.map { $0 >= target } : nil),
                "quality":["freeNow":"APFS/measured at query if available","peaks":"observed samples, shorter peaks unknown",
                           "expectedFreeLow":"estimated with P90 from 10 runs"]]
    }
}
