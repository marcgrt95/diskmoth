import Foundation

extension StorageService {
    func learning(_ args: AgentRequest) throws -> AgentResponse {
        let v = view()
        guard let db = v.database else { throw AgentError.store }
        let history = try DecisionHistory(db,now:v.now)
        let rows = try history.history(db,now:v.now).filter {
            (args.project == nil || args.project == $0.project || args.project == $0.projectID) &&
            (args.kind == nil || args.kind == $0.kind)
        }
        let binding = digest([v.stateDigest,try encoded(rows)])
        var data = try page(rows,request:args,binding:binding,token:v.token) { try jsonValue($0) as? JSONObject ?? [:] }
        data["decisionDays"] = 30
        data["outcomeDays"] = 90
        data["afterDays"] = 7
        data["partial"] = history.partial
        data["basis"] = dm("Vergangene Beobachtungen. Mehrere Generationen möglich. Keine aktuelle Platzprognose.")
        return AgentResponse(data)
    }

    /// The optional target only changes this simulation. The snapshot and IDs
    /// still belong to the real view. Explicit selection always uses check/prepare.
    func cleanupReport(_ args: AgentRequest, quality: Bool) throws -> AgentResponse {
        let v = view()
        let settings = args.targetGB.map { Settings(target:Int64($0)*gb) } ?? v.settings
        let missing = settings.missing(free:v.free)
        let plan: CleanupPlan?
        if settings.target != v.settings.target, let advice = v.advice {
            plan = advice.proposal(in:archive,settings:settings,free:v.free,actions:v.actions,now:v.now).1
        } else { plan = v.cleanup }
        let all = StorageView.candidates(advice:v.advice,cleanup:plan,archive:archive)
        let proposed = all.filter(\.option.suggested)
        let limit = args.limit ?? 3
        let sample = Array((quality ? all : proposed).prefix(limit))
        var checks = [CleanupCheck]()
        if args.fresh == true, let scan = v.scan, !sample.isEmpty {
            let paths = sample.map(\.path).filter { path in
                !privateAgentPath(path) && !scan.denied.contains { isUnder(path,$0.path) }
            }
            checks = v.dialogChecks(paths,adviser:adviser)
        }
        let residues = v.residues()
        let audit = CoverageAudit(scan:v.scan,report:residues,advice:v.advice,options:plan?.options ?? [],
                                  candidates:all,previous:archive.auditHistory(),checks:checks)
        if quality {
            var data = try jsonValue(audit) as? JSONObject ?? [:]
            data["requiresCheck"] = true
            data["scope"] = dm("Projektbestand und Werkzeugordner. Die Einzelprüfung umfasst nur die Stichprobe.")
            data["unchecked"] = max(0,all.count-checks.count)
            data["next"] = v.evidence == "current" ? "leftovers":"refresh"
            return AgentResponse(data)
        }
        let hasProof = plan != nil && v.database != nil && (v.free ?? -1) >= 0
        let conflict = audit.findings.contains { $0.priority == 1 && $0.code != "live_mismatch" }
        let usable = hasProof && !conflict
        let rows: [AgentCandidate]
        if !usable { rows = [] }
        else if args.fresh == true {
            let passed = Set(checks.filter(\.eligibleForDialog).map(\.path))
            rows = sample.filter { passed.contains($0.path) }
        } else { rows = proposed }
        let gain = usable ? checkedSum(rows.compactMap(\.option.privateBytes)) : nil
        let remaining = missing.flatMap { need in gain.map { max(0,need-$0) } }
        let package = v.merge()
        let estimate = v.recovery(folders:gain,package:package,stacks:StackReport.summary(archive).evidence)
        let rest = missing.flatMap { need in estimate.total.map { max(0,need-$0) } }
        let review = residues?.summary
        func number(_ bytes: Int64?) -> Any { nullable(bytes.map { Double($0)/Double(gb) }) }
        let next: String
        // Compare one reviewable group at a time, as in the window.
        let folders = Dictionary(grouping:rows,by:\.option.bundleID).values.compactMap {
            checkedSum($0.compactMap(\.option.privateBytes))
        }.max() ?? 0
        let stack = estimate.largestStackBytes ?? 0, merge = estimate.merge ?? 0
        if missing == 0 { next = "target_reached" }
        else if conflict { next = "quality" }
        else if merge > 0 && merge >= max(stack,folders) { next = "clones" }
        else if stack > folders { next = "stacks" }
        else if !hasProof { next = v.database == nil || v.free == nil ? "status":"refresh" }
        else if !rows.isEmpty { next = "check" }
        else if audit.checked > audit.passed { next = "refresh" }
        else { next = review == nil ? "quality":"leftovers" }
        var data: JSONObject = [
            "freeGB":number(v.free),"targetGB":number(settings.reserve),"missingGB":number(missing),
            "cleanupMode":settings.cleanupMode,
            "estimatedRecoverableGB":number(gain),"remainingAfterCleanupGB":number(remaining),
            "requiresInvestigationGB":number(review?.evidenceAt == nil ? nil : review?.reviewBytes),
            "protectedGB":number(review?.protectedBytes),"approvalRequired":true,
            "basis":args.fresh == true ? "private_checked_sample":"private_suggested",
            "inventoryBasis":"project_allocated_not_additive","scanAt":nullable(v.scan?.at),
            "evidence":v.evidence,"quality":audit.state,"gapTypes":audit.findings.count,
            "checked":checks.count,"passed":audit.passed,"suggested":proposed.count,
            "unchecked":max(0,proposed.count-checks.count),"snapshot":v.snapshot,
            "candidateIDs":Array(rows.prefix(limit)).map(\.id),"next":next,
            "mergeGB":number(estimate.merge),"stackGB":number(estimate.stacks),"stackID":nullable(estimate.stackID),
            "estimatedTotalGB":number(estimate.total),
            "remainingAfterAllGB":number(rest),"merge":MergeReport.fields(package)
        ]
        if args.fresh == true {
            data["items"] = rows.map { ["candidateId":$0.id,"path":$0.path,"kind":$0.kind,
                "privateBytes":nullable($0.option.privateBytes),"retainedEstimate":nullable($0.option.retainedEstimate)] as JSONObject }
        }
        if !quality, let residues {
            data["priorities"] = try jsonValue(ProjectPriorities(report:residues,policy:v.protection,db:v.database,scan:v.scan))
        }
        return AgentResponse(data,warnings:audit.findings.prefix(3).map(\.code))
    }
}
