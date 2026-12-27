import Foundation

enum LossAnalysis {
    /// Count only volumes that can be matched one-to-one in the same container.
    /// The VM role already includes swap. Snapshot counts have no byte value.
    static func volumeDelta(_ old: Scan, _ new: Scan) -> [VolumeDelta]? {
        guard let a = old.system?.volumes, let b = new.system?.volumes, !a.isEmpty,
              Set(a.map(\.id)).count == a.count, Set(b.map(\.id)).count == b.count,
              Set(a.map(\.id)) == Set(b.map(\.id)), a.filter({ $0.role == "Data" }).count <= 1 else { return nil }
        var result = [VolumeDelta]()
        for v in b {
            guard !v.id.isEmpty, !v.role.isEmpty, v.bytes >= 0,
                  let before = a.first(where: { $0.id == v.id && $0.role == v.role }), before.bytes >= 0 else { return nil }
            let delta = v.bytes - before.bytes
            if delta != 0 { result.append(VolumeDelta(name:v.name,role:v.role,amount:delta)) }
        }
        return result
    }

    static func reconcile(_ d: inout Diagnosis, old: Scan, new: Scan, comparison: Comparison) {
        if let volumes = volumeDelta(old,new) {
            d.volumes = volumes
            d.volumeGrowth = checkedSum(volumes.filter { $0.role != "Data" }.map(\.amount))
        }
        guard !old.incomplete, !new.incomplete, old.root == new.root,
              old.deniedCount == old.denied.count, new.deniedCount == new.denied.count,
              comparison.coverage.allSatisfy({ $0.bytes != nil }),
              let lost = d.scanLost, let other = d.volumeGrowth, other != .min, comparison.net != .min else { return }
        d.open = checkedSum([lost,-comparison.net,-other]).flatMap { $0 == .min ? nil : $0 }
    }

    static func report(from: Int, to: Int, now: Int, archive: Archive, currentFree: () -> Int64?) -> JSONObject {
        let pulses = archive.pulses().filter { $0.at <= to }
        let probes = archive.probes().filter { $0.at <= to }.sorted { $0.at < $1.at }
        let d = diagnose(from:from,to:to,archive:archive,pulses:pulses,probes:probes,storedOnly:true)
        let scan = archive.scans().last(where: { $0 <= to }).flatMap(archive.scan)
        let recent = probes.filter { $0.since >= (scan?.at ?? 0) && $0.at > (scan?.at ?? 0) && !$0.roots.isEmpty }
        let last = recent.last
        let latest = last?.at ?? scan?.at
        let baseline = last?.free ?? scan?.free
        let endPulse = pulses.last.flatMap { to - $0.at <= 180 ? $0 : nil }
        let live = to == now
        let end = live ? currentFree() : (latest == to ? baseline ?? endPulse?.free : endPulse?.free)
        let endAt = live || latest == to ? to : endPulse?.at
        let start = archive.scan(from)?.free ?? probes.last(where: { $0.at == from })?.free ?? d.freeBefore
        let lost = start.flatMap { a in end.map { a - $0 } }
        let pending = baseline.flatMap { value -> Int64? in
            guard let latest, latest >= from, let endAt, endAt >= latest, let end else { return nil }
            return max(0,value - end)
        }
        var intervals = [JSONObject](), observations = [JSONObject](), hints = [JSONObject]()
        var checks = [(Int,UInt64,Int,String)]()
        func note(_ kind: String, _ basis: String, _ next: String, _ bytes: Int64? = nil,
                  _ confidence: String = "low", _ overlaps: [String] = ["scan"]) -> JSONObject {
            ["kind":kind,"basis":basis,"confidence":confidence,"bytes":nullable(bytes),"overlapsWith":overlaps,"next":next]
        }
        if let a = d.scanFrom, let b = d.scanTo {
            intervals.append(["kind":"scan","from":a,"to":b,"scanLost":nullable(d.scanLost),
                "netAllocated":nullable(d.growth),"otherVolumeDelta":nullable(d.volumeGrowth),
                "residual":nullable(d.open),"quality":d.open == nil ? "unknown":"estimated",
                "source":"APFS and comparable scan blocks","reason":d.open.map { $0 < 0 ? "countermovement" : $0 > 0 ? "unexplained":"balanced" } ?? "incomplete_or_unmatched"])
            if !d.coverage.isEmpty {
                var item = note("access_change",dm("Geänderter Zugriff zählt nicht als Zuwachs."),"check_access",nil,"high")
                item["count"] = d.coverage.count
                item["seconds"] = b-a
                observations.append(item)
                checks.append((3,0,1,"check_access"))
            }
        }
        if d.open == nil {
            checks.append((3,lost?.magnitude ?? 0,1,"check_scan_coverage"))
            observations.append(note("missing_baseline",dm("Scan, Kapazität oder Volume-Zuordnung fehlt."),"check_scan_coverage",nil,"high"))
        } else if let value = d.open, value < 0 {
            hints.append(note("countermovement",dm("Mehr Pfadwachstum als Containerverlust. Geteilte Blöcke sind möglich."),"check_private_blocks",value))
            checks.append((1,value.magnitude,2,"check_private_blocks"))
        }
        if let scan, let last, last.at >= from {
            let balance = probeBalance(scan:scan,probes:recent)
            let growth = balance.flatMap { !scan.incomplete && $0.comparedRoots > 0 ? $0.measuredGrowth : nil }
            let rest = balance.flatMap { b in growth.flatMap { n in n == .min ? nil : checkedSum([b.freeLoss,-n]) } }
            intervals.append(["kind":"probe","from":scan.at,"to":last.at,"freeLoss":nullable(balance?.freeLoss),
                "netAllocated":nullable(growth),"residual":nullable(rest),"comparedRoots":balance?.comparedRoots ?? 0,
                "quality":growth == nil ? "unknown":"estimated","source":"probeBalance","reason":"partial_coverage"])
            if rest == nil || (rest ?? 0) > 0 { checks.append((2,rest?.magnitude ?? 0,2,"check_changed_roots")) }
        }
        if let latest, latest >= from, latest < to {
            intervals.append(["kind":"pending","from":latest,"to":to,"freeAt":nullable(endAt),
                "pendingFreeLoss":nullable(pending),"quality":pending == nil ? "unknown":"measured",
                "source":"APFS","reason":"cause_unknown"])
            if pending == nil || (pending ?? 0) > 0 { checks.append((3,pending?.magnitude ?? 0,2,"check_changed_roots")) }
        }
        let compacted = max(0,min(now-86400,to)-max(from,now-7*86400))
        var previous = from, gap = 0
        for p in pulses where p.at >= from {
            if p.at-previous > (p.at < now-86400 ? 90 : 45) { gap += p.at-previous }
            previous = p.at
        }
        if to-previous > (to < now-86400 ? 90 : 45) { gap += to-previous }
        for (kind,seconds,basis) in [("sample_gap",gap,dm("Die Messreihe ist unterbrochen, Ursache und Zwischenwerte sind unbekannt.")),
                                    ("compacted",compacted,dm("Ältere Messpunkte auf Minuten verdichtet."))] where seconds > 0 {
            var item = note(kind,basis,"check_timeline",nil,"high",["requested"])
            item["seconds"] = seconds
            if kind == "sample_gap", let details = d.measurementGaps {
                item["measurementGaps"] = details.map { gap -> JSONObject in
                    ["from":gap.from, "to":gap.to, "freeChange":gap.freeChange,
                     "reason":gap.evidence?.reason ?? "unknown"]
                }
            }
            observations.append(item)
            checks.append((2,0,1,"check_timeline"))
        }
        if let scan, scan.at >= from {
            if let count = scan.system?.snapshots?.count, count > 0 {
                var hint = note("snapshots","APFS meldet Snapshots ohne zugeordnete Bytezahl.","check_snapshots")
                hint["count"] = count
                hints.append(hint)
                checks.append((1,0,1,"check_snapshots"))
            }
            if let files = scan.system?.deleted, !files.isEmpty {
                let bytes = checkedSum(files.map(\.bytes))
                hints.append(note("open_deleted",dm("Noch geöffnet, logische Größe am Scanende."),"check_handles",bytes,"medium"))
                checks.append((1,bytes?.magnitude ?? 0,1,"check_handles"))
            }
        }
        if d.written > 0 {
            hints.append(note("process_io",dm("Schreibmenge einschließlich Überschreibungen und anderer Volumes."),"compare_runs",
                              Int64(exactly:d.written),"low",["requested","scan","probe"]))
            checks.append((1,d.written,2,"compare_runs"))
        }
        if (d.open ?? 0) > 0 { checks.append((1,d.open?.magnitude ?? 0,3,"check_private_blocks")) }
        var seen = Set<String>()
        let next = checks.sorted { (-$0.0,UInt64.max-$0.1,$0.2,$0.3) < (-$1.0,UInt64.max-$1.1,$1.2,$1.3) }
            .compactMap { seen.insert($0.3).inserted ? $0.3 : nil }
        let request: JSONObject = ["from":from,"to":to,"freeBefore":nullable(start),"freeAfter":nullable(end),
            "freeAt":nullable(endAt),"freeLoss":nullable(lost),"source":"APFS","quality":lost == nil ? "unknown":"measured"]
        return ["requested":request,"intervals":intervals,"unexplained":nullable(d.open),
                "unexplainedScope":["kind":"scan","from":nullable(d.scanFrom),"to":nullable(d.scanTo)] as JSONObject,"pendingFreeLoss":nullable(pending),
                "observations":observations,"hypotheses":hints,"nextChecks":Array(next.prefix(3))]
    }
}
