import Foundation

/// Shared projection. No git, subprocesses, recursive walks or serialization of the path list.
struct StorageView {
    let archive: Archive
    let now: Int
    let free: Int64?
    let settings: Settings
    let scan: Scan?
    let dates: [Int]
    let recent: [Probe]
    let protection: Protection
    let actions: [ActionRecord]
    let advice: Advice?
    let cleanup: CleanupPlan?
    let evidence: String
    let database: AgentStore?
    let storeState: String
    let identity: String
    let snapshot: String
    let stateDigest: String
    let token: LocalToken
    var latestPathAt: Int? { recent.last?.at ?? scan?.at }
    var pending: Int64? { free.flatMap { f in (recent.last?.free ?? scan?.free).map { max(0, $0 - f) } } }
    var missing: Int64? { settings.missing(free:free) }

    init(_ archive: Archive, now: Int, free: Int64?, fresh: Bool = false, forecastOnly: Bool = false,
         refreshIfStale: Bool = false) {
        self.archive = archive
        self.now = now
        self.free = free
        let config = archive.settings()
        settings = config
        let times = archive.scans()
        dates = times
        var current = times.last.flatMap(archive.scan)
        let cached = fresh ? nil : archive.rawAdvice()
        let refresh = fresh || (refreshIfStale && cached?.current(for:current?.at,at:now) != true)
        if refresh, let scan = current { current?.residue = archive.residue(for:scan) }
        scan = current
        let probes = archive.probes().filter {
            $0.at >= (current?.at ?? 0) && $0.since >= (current?.at ?? 0) && $0.at <= now && !$0.roots.isEmpty
        }
        recent = probes
        let policy = Protection.read(from: archive.folder, now: now, forecastOnly:forecastOnly)
        protection = policy
        let records = archive.actions()
        actions = records
        let raw: Advice?
        if refresh, let current, let free {
            raw = Adviser().evaluate(scan:current,target:config.target,free:free,budget:refreshIfStale ? 6 : 10)
        } else { raw = cached }
        let evidenceTime = refresh ? max(now,epoch()) : now
        let currentAdvice = raw.flatMap {
            $0.current(for: current?.at, at: evidenceTime) && ($0.policyRevision ?? 0) == policy.policyRevision && !policy.unreadable
                ? Adviser().applying(policy, to: $0, target: config.target, free: free) : nil
        }
        evidence = currentAdvice != nil ? "current" : raw == nil ? "missing" : "stale"
        let proposal = currentAdvice?.proposal(in:archive,settings:config,free:free,actions:records,now:now)
        advice = proposal?.0
        let plan = proposal?.1
        cleanup = plan
        let store: AgentStore?
        do {
            store = try AgentStore(archive.folder)
            storeState = "ready"
        } catch {
            store = nil
            storeState = (error as? AgentError)?.code == "notInitialized" ? "notInitialized" : "unavailable"
        }
        database = store
        let local = digest([archive.folder.path, scanRoot, String(getuid())])
        identity = local
        token = LocalToken(store?.secret ?? local)
        // Archive replaces these files atomically, even for two writes within a second.
        let files = ["\(current?.at ?? 0).scan", "empfehlungen.lzfse", "nachmessungen.lzfse", "massnahmen.json"].map { name -> String in
            var st = stat()
            guard lstat(archive.folder.appendingPathComponent(name).path, &st) == 0 else { return "-" }
            return "\(st.st_ino).\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
        }
        let resultRev = (try? store?.scalar("SELECT resultRevision FROM meta")) ?? "0"
        let state = digest(files + [local, String(Advice.version), (try? encoded(policy)) ?? "?", resultRev,
                                    String(config.target), evidence, String(probes.last?.at ?? 0)] +
                           (plan?.options.map { $0.path + ":" + String($0.recentDeletes) } ?? []))
        stateDigest = state
        // A small capacity fluctuation must not invalidate pages unless it changes the proposed set.
        snapshot = "s_" + digest([state] + (plan?.options.filter(\.suggested).map(\.path) ?? []))
    }

    func candidates() -> [AgentCandidate] {
        Self.candidates(advice:advice,cleanup:cleanup,archive:archive)
    }

    static func candidates(advice: Advice?, cleanup: CleanupPlan?, archive: Archive) -> [AgentCandidate] {
        guard let advice, let cleanup else { return [] }
        let identity = digest([archive.folder.path,scanRoot,String(getuid())])
        var members: [String:(String, Member)] = [:]
        for group in advice.measures where group.action == "delete" {
            for member in group.members { members[member.path] = (group.kind, member) }
        }
        return cleanup.options.compactMap { option -> AgentCandidate? in
            guard let (kind, member) = members[option.path], let stamp = member.stamp else { return nil }
            let id = "k_" + digest([identity,kind,option.path,String(Advice.version),String(stamp.device),
                                     String(stamp.inode),String(stamp.modified),String(stamp.nanoseconds),member.manifest ?? ""])
            return AgentCandidate(id: id, kind: kind, option: option, member: member)
        }
    }

    func requireEvidence() throws -> CleanupPlan {
        guard !protection.unreadable else { throw AgentError.store }
        guard let cleanup else { throw AgentError("evidence_" + evidence, dm("Aktuelle Belege fehlen."), 3, "refresh") }
        return cleanup
    }

    func status() throws -> AgentResponse {
        let cursor = try? currentCursor()
        var warnings = [String]()
        if cursor == nil { warnings.append("snapshot_pending") }
        if protection.unreadable { warnings.append("policy_unreadable") }
        if protection.hookGap == true { warnings.append("hook_gap") }
        if free == nil { warnings.append("capacity_unknown") }
        let bundles = cleanup?.bundles ?? []
        let groups: [JSONObject] = bundles.prefix(5).map { group in
            let parts = group.id.split(separator: ":", maxSplits: 1)
            return ["id":"g_" + String(digest([identity,group.id]).prefix(20)),
                    "kind":String(parts[0]),"project":nullable(parts.count > 1 ? String(parts[1].prefix(48)) : nil),
                    "count":group.count,"suggestedCount":group.suggestedCount,"suggestedPrivateBytes":group.suggestedBytes,
                    "unknownCount":group.unknownCount]
        }
        let interval: JSONObject = ["from":nullable(dates.dropLast().last),"to":nullable(scan?.at),"complete":scan?.incomplete == false]
        let cov = scan.map { ["denied":$0.accessDeniedCount,"blocked":$0.blocked.count,"skipped":$0.skipped.count] }
        let proof: JSONObject = ["state":evidence,"at":nullable(advice?.at),"requiresCheck":true]
        var result: JSONObject = [
            "snapshot":snapshot,"cursor":nullable(cursor),"agentStore":storeState,"free":nullable(free),
            "target":nullable(settings.reserve),"cleanupMode":settings.cleanupMode,"missing":nullable(missing),"scan":interval,"coverage":nullable(cov),
            "latestPathAt":nullable(latestPathAt),"pendingFreeLoss":nullable(pending),"evidence":proof,
            "groups":groups,"moreGroups":max(0,bundles.count - groups.count),"count":nullable(cleanup?.options.count),
            "suggestedPrivateBytes":nullable(cleanup?.suggestedBytes),"remaining":nullable(cleanup?.remaining),
            "quality":["free":"APFS/measured@at","pendingFreeLoss":"APFS/unknown cause/latestPathAt..at",
                       "suggestedPrivateBytes":"APFS private/estimated@evidence","projects":"blocks/measured or approximate"]
        ]
        if let report = residues() {
            result["priorities"] = try jsonValue(ProjectPriorities(report:report,policy:protection,db:database,scan:scan))
            result["leftovers"] = try jsonValue(report.summary)
            if report.summary.inspectionLimited { warnings.append("inspection_limited") }
            if report.summary.incomplete { warnings.append("partial_inventory") }
            if report.summary.evidenceAt == nil { warnings.append("activity_unverified") }
        } else { warnings.append("inventory_missing") }
        if scan?.exportsLimited == true { warnings.append("export_inventory_limited") }
        result["actionScope"] = AgentScope.note
        result["manualFindings"] = try jsonValue(advice?.manualFindings ?? [])
        result["openSessions"] = protection.locks?.filter { $0.code.hasPrefix("session_") }.count ?? 0
        result["mode"] = Reserve.mode(settings.target)
        if let database, let alerts = try? BuildBudget.warnings(database,free:free), !alerts.isEmpty {
            result["budgetWarnings"] = try jsonValue(alerts)
        }
        result["beforeBuild"] = "preflight"
        let package = merge(), stacks = StackReport.summary(archive)
        result["merge"] = MergeReport.fields(package)
        result["stacks"] = try jsonValue(stacks.brief)
        result["recovery"] = try jsonValue(recovery(folders:cleanup?.suggestedBytes,package:package,stacks:stacks.evidence))
        result["pendingReview"] = protection.locks?.filter { $0.code == "pending_review" }.count ?? 0
        if let db = database, let job = try? db.scalar("""
            SELECT id FROM jobs WHERE type IN ('investigate','duplicates') AND state IN ('queued','running')
            AND deadline>? LIMIT 1
            """,[String(now)]) { result["analysisJobID"] = job }
        if cleanup == nil { result["next"] = protection.unreadable ? "policy" : scan == nil ? "scan" : "refresh" }
        if scan != nil && pending == nil { warnings.append("path_capacity_unknown") }
        if let day = ProjectReport.read(archive, hours: 24, endpointsOnly: true) {
            let leaders = day.rows.filter { ($0.delta ?? 0) != 0 }.sorted {
                let a = ($0.delta ?? 0).magnitude, b = ($1.delta ?? 0).magnitude
                return a == b ? $0.project < $1.project : a > b
            }
            let items: [JSONObject] = leaders.prefix(3).map {
                ["project":String($0.project.prefix(48)),"delta":nullable($0.delta),"approximate":$0.approximate,"excluded":$0.excluded]
            }
            result["projects"] = ["from":nullable(day.from),"to":day.to,"items":items,"more":max(0,leaders.count - 3)] as JSONObject
        }
        if let scan, let balance = probeBalance(scan: scan, probes: recent) { result["probeBalance"] = try jsonValue(balance) }
        if let trend = SpaceTrend(archive.pulses(), now: now) { result["trend"] = try jsonValue(trend) }
        return AgentResponse(result, warnings: warnings)
    }
}

final class StorageService {
    let archive: Archive
    let clock: () -> Int
    let capacityReading: () -> Int64?
    let adviser: Adviser
    let cancelled: () -> Bool
    // A committed MCP request must still get its reply if cancellation races the write.
    var testMeasurement: (([String])->[String:RunMeasurement.Value])?
    func measureRun(_ paths: [String]) -> [String:RunMeasurement.Value] {
        if Archive.testLocation != nil, let testMeasurement { return testMeasurement(paths) }
        return RunMeasurement.measure(paths,cancelled:cancelled)
    }

    var beginCommit: () -> Bool = { true }

    init(archive: Archive, adviser: Adviser = Adviser(), clock: @escaping () -> Int = { epoch() },
         capacityReading: @escaping () -> Int64? = { capacity(at: scanRoot)?.free },
         cancelled: @escaping () -> Bool = { false }) {
        self.archive = archive
        self.adviser = adviser
        adviser.policyClock = clock
        self.clock = clock
        self.capacityReading = capacityReading
        self.cancelled = cancelled
    }

    func view() -> StorageView { StorageView(archive, now: clock(), free: capacityReading()) }

    func perform(_ operation: Operation, _ args: AgentRequest, channel: SessionChannel = SessionChannel()) throws -> AgentResponse {
        guard !cancelled() else { throw AgentError.timeout }
        switch operation {
        case .providers,.refreshProvider,.clones: return try decisionRequest(operation,args)
        case .stacks: return try StackReport.read(AgentStore(archive.folder),args,archive:archive)
        case .simulators: return SimDesk.report(archive)
        case .stackDialog:
            return try StackReport.ask(AgentStore(archive.folder,write:true),args,archive:archive,source:channel.transport,now:clock(),
                                       commit:{ [self] in !cancelled() && beginCommit() })
        case .reuseAcquire,.reuseRelease,.reuseCapture: return try sessionOperation(operation,args,channel:channel)
        case .areas, .reviews, .resolve, .resolutions, .resolution, .resumeResolution, .receipt:
            return try decisionRequest(operation,args)
        case .health:
            return try healthReport(args)
        case .incidents:
            return try AgentResponse(AgentStore(archive.folder,write:false).incidents(args))
        case .cleanup, .quality: return try cleanupReport(args,quality:operation == .quality)
        case .learning: return try learning(args)
        case .leftovers: return try view().leftovers(args)
        case .mission: return try mission(args)
        case .preflight: return try preflight(args)
        case .inbox:
            let current = view()
            guard let db = current.database else { throw AgentError.store }
            return try CleanupInbox.read(db,candidates:current.candidates(),now:current.now,
                project:args.project,session:args.session,suggest:true).report(args,view:current)
        case .investigate, .duplicates, .cancel, .outcomes, .forecast, .prevent:
            return try analyze(operation,args,channel:channel)
        case .sessionStart, .sessionHeartbeat, .sessionFinish, .sessions, .register, .run, .runs, .summary:
            return try sessionOperation(operation,args,channel:channel)
        case .plan, .result, .dialog, .prepare, .refresh, .job: return try handlePlan(operation, args,source:channel.transport)
        case .status: return try view().status()
        case .changes: return try view().changes(args)
        case .capabilities:
            return AgentResponse(["localOnly":Operation.allCases.filter(\.localOnly).map(\.rawValue),"providers":ProviderRegistry.ids,"operations":Operation.allCases.map(\.rawValue),"tools":ToolRegistry.tools,
                                  "versions":MCPServer.versions,"schema":AgentStore.schema,"build":AgentStore.build,"productVersion":AgentStore.product,"planFormat":AgentStore.planFormat,
                                  "scanAt":nullable(archive.scans().last),"agentStore":view().storeState,
                                  "cloneExecution":"native_dialog","awaitingUserOpen":true,"limits":["providerSeconds":5,"leaseSeconds":180,"cloneMinimumMiB":0,"cloneMinimumKiB":TwinIndex.minimum/1024,"cloneTargets":MergeRun.maximum,"resolutionRound":10,"exclusions":32,"page":50,"targets":100,"message":1048576,"planSeconds":600,"hashSeconds":30,"hashMiB":2048,"maxHashMiB":8192,"probeSeconds":15,"probeRoots":10,"configFiles":20,"configBytes":2097152,"findings":3]])
        case .candidates:
            let v = view()
            let plan = try v.requireEvidence()
            let options = v.candidates().filter { $0.matches(args) }.sorted {
                if $0.option.suggested != $1.option.suggested { return $0.option.suggested }
                return false // stable sort keeps the shared CleanupPlan order
            }
            var output = try page(options, request: args, binding: v.snapshot, token: v.token) { $0.detail(plan) }
            output["snapshot"] = v.snapshot
            output["quality"] = ["allocatedBytes":"scan/measured@scanAt","privateBytes":"APFS/estimated@evidenceAt"]
            return AgentResponse(output)
        case .explain:
            let v = view(), path = readablePath(args.path!)
            if privateAgentPath(path) || v.scan?.denied.contains(where: { isUnder(path,$0.path) }) == true {
                var classification: JSONObject?
                if protectedMaterial(path), let db = v.database,
                   let row = try db.rows("SELECT kind,retain,generation FROM artifacts WHERE canonicalPath=? AND replacedAt IS NULL",[path]).first,
                   ArtifactStamp.read(path)?.generation == row[2] {
                    classification = ["kind":row[0],"retain":row[1],"conflict":row[0] == "test-export"]
                }
                return AgentResponse(["origin":nullable(classification),"path":NSNull(),"source":"redacted","allocatedBytes":NSNull(),
                                      "decision":["verdict":"protected","reasonCodes":["private_or_unreadable"]] as JSONObject,
                                      "candidateId":NSNull(),"next":"keep"])
            }
            let entry = v.scan?.entries.first { $0.path == path }
            let change = Change(path: path, amount: 0, bytes: entry?.bytes ?? 0, before: 0, kind: entry?.kind ?? "unknown",
                                group: entry?.group ?? "", approx: true, gone: false, source: "scan")
            let group = (v.advice.map { $0.measures + $0.protected } ?? []).first { $0.members.contains { $0.path == path } }
            let member = group?.members.first { $0.path == path }
            var insight = PathDescriptions(advice:v.advice,store:v.database,policy:v.protection).explain(change)
            let origin = try v.database.flatMap { try provenance(path,db:$0,now:v.now) }
            var decision = member?.policy ?? v.protection.decision(path, kind: group?.kind ?? "", eligible: false)
            let invalid = origin?["current"] as? Bool == false
            if invalid {
                decision = PolicyDecision(verdict:"protected",reasonCodes:["generation_changed"])
                insight.verdict = dm("Behalten")
                insight.reason = dm("Die gemeldete Ausgabe wurde verändert oder ersetzt.")
                insight.step = dm("Neue Version prüfen.")
            }
            let residual = v.residues()?.rows.filter { $0.path == path } ?? []
            return AgentResponse(["path":path,"scanAt":nullable(v.scan?.at),"source":entry != nil ? "scan" : member != nil ? "inspection":residual.isEmpty ? "unknown":"inventory",
                                  "leftovers":try residual.map { try ResidueReport.detail($0) },
                                  "origin":nullable(origin),"allocatedBytes":nullable(member?.bytes ?? entry?.bytes),"insight":try jsonValue(insight),
                                  "decision":try jsonValue(decision),"consequences":nullable(group?.consequences),
                                  "candidateId":nullable(invalid ? nil : v.candidates().first { $0.path == path }?.id)])
        case .check:
            let current = view()
            guard let scan = current.scan else { throw AgentError("scan_missing", dm("Vollscan fehlt.")) }
            let paths = args.paths!.map(readablePath)
            func visible(_ path: String) -> Bool {
                !privateAgentPath(path) && !scan.denied.contains { isUnder(path,$0.path) }
            }
            var checks = current.dialogChecks(paths.filter(visible),adviser:adviser,compare:args.compare == true,cancelled:cancelled).makeIterator()
            let items: [JSONObject] = try paths.map { path in
                guard visible(path), let check = checks.next(), check.path == path else {
                    return ["path":NSNull(),"eligibleForDialog":false,"dialogStatus":"private_or_unreadable","reasons":["private_or_unreadable"]]
                }
                var item = try jsonValue(check) as? JSONObject ?? [:]
                item.removeValue(forKey: "manifest")
                let codes: [String]
                if let policy = check.policy, check.eligibleForDialog || policy.verdict == "protected" {
                    codes = policy.reasonCodes
                } else {
                    codes = check.eligibleForDialog ? ["regenerable"] : [check.dialogStatus ?? "insufficient_evidence"]
                }
                item["reasons"] = codes
                // Never export filenames, PIDs, branches or user-defined rules from local explanations.
                let messages = ["manual_review":dm("Nur einzeln prüfen. Kein Löschvorschlag."),
                    "refresh_required":dm("Belege erneuern und erneut prüfen."),
                    "pending_review":dm("Abnahme offen."), "deferred":dm("Später erneut prüfen."),
                    "regenerable":dm("Im Dialog wählbar."), "preferred":dm("Im Dialog wählbar."),
                    "keep":dm("Geschützt."), "insufficient_evidence":dm("Belege reichen nicht aus.")]
                item.removeValue(forKey:"dialogHint")
                item["explanation"] = check.dialogHint.map { [$0] } ?? codes.map { messages[$0] ?? dm("In DiskMoth prüfen.") }
                return item
            }
            return AgentResponse(["total":items.count,"items":items,"nextPage":NSNull(),"source":"scan/measured@scanAt"])
        case .policy:
            let p = Protection.read(from: archive.folder, now: clock())
            guard !p.unreadable else { throw AgentError.store }
            let rows = p.preferences + p.paths.sorted().map {
                Preference(id:"keep_" + digest([$0]),scope:"path",selector:$0,effect:"keep",until:nil,revision:p.policyRevision)
            }
            var result = try page(rows, request: args, binding: digest([try encoded(p)]), token: view().token) {
                var row = try jsonValue($0) as? JSONObject ?? [:]
                if $0.scope == "path" && privateAgentPath($0.selector) {
                    row["selector"] = NSNull()
                    row["id"] = NSNull()
                }
                return row
            }
            result["revision"] = p.policyRevision
            result["order"] = ["hard_exclusions","keep","activity_and_evidence","defer","prefer"]
            return AgentResponse(result)
        }
    }
}
