import AppKit
import Security

extension StorageService {
    func handlePlan(_ operation: Operation, _ args: AgentRequest,source: String = "CLI") throws -> AgentResponse {
        let now = clock()
        if operation == .refresh && archive.owner() == nil { throw AgentError.noApp }
        let db = try AgentStore(archive.folder,write:operation.writes)
        switch operation {
        case .refresh:
            guard let at = archive.latest()?.at else { throw AgentError("scan_missing",dm("Vollscan fehlt.")) }
            guard try db.connected(archive) else { throw AgentError.noApp }
            let id = try db.refresh(scanAt:at,now:now)
            try db.signal()
            return try db.job(id,now:now)
        case .job: return try db.job(args.id!,now:now)
        case .prepare:
            let plan = try prepare(args,store:db,source:source)
            return try plan.report(target:archive.settings().target,now:now,detail:true)
        case .dialog:
            let id = args.id!
            let item = try db.plan(id)
            let connected = try db.connected(archive)
            if !connected && item.state == "prepared" && item.expiresAt > now {
                guard Archive.testLocation == nil, scanRoot == dataRoot, archive.owner() == nil,
                      Bundle.main.bundleIdentifier == "io.github.marcgrt95.diskmoth",
                      Bundle.main.bundleURL.pathExtension == "app",
                      Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String == AgentStore.build else { throw AgentError.noApp }
                var code: SecStaticCode?
                let url = Bundle.main.bundleURL
                guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                      SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess else { throw AgentError.noApp }
                let config = NSWorkspace.OpenConfiguration()
                config.arguments = ["--background"]
                config.activates = false
                let semaphore = DispatchSemaphore(value:0)
                let launch = LaunchResult()
                NSWorkspace.shared.openApplication(at:url, configuration:config) { running, error in
                    launch.success = error == nil && running?.bundleURL == url
                    semaphore.signal()
                }
                guard semaphore.wait(timeout:.now()+5) == .success, launch.success else { throw AgentError.noApp }
            }
            guard !cancelled(), beginCommit() else { throw AgentError.timeout }
            let queued = try db.queue(id,now:clock())
            if queued.state == "queued" { try db.signal() }
            return try queued.report(target:archive.settings().target,now:clock())
        default:
            let plan = try db.plan(args.id!)
            var report = try plan.report(target:archive.settings().target,now:now,detail:operation == .plan)
            if operation == .result {
                let receipt = try db.receipt(AgentRequest(id:plan.actionID),now:now)
                report.data["receipt"] = receipt["decision"]
                for key in ["followUpState","lastReadingAt","incidentIDs"] { report.data[key] = receipt[key] }
                if plan.final { report.data["nextCheckAt"] = receipt["nextCheckAt"] }
            }
            return report
        }
    }

    func prepare(_ args: AgentRequest, store db: AgentStore, manualID: String? = nil,
                 title: String = "DiskMoth", source: String = "App") throws -> PreparedPlan {
        guard let request = args.requestID else { throw AgentError.invalid }
        var canonical = args
        canonical.candidates = args.candidates?.sorted()
        let fingerprint = digest([try encoded(canonical),title])
        if let plan = try db.lookup(request,request:true) {
            guard plan.requestDigest == fingerprint else { throw AgentError.requestConflict }
            return plan
        }
        let v = view()
        if let id = args.resolution, let revision = args.revision {
            let target = try db.validTarget(id,revision:revision,now:clock())
            guard let free = v.free else { throw Resolution.missing }
            guard free < target.target else { throw Resolution.conflict }
        }
        guard v.snapshot == args.snapshot, let scan = v.scan else { throw AgentError.conflict }
        _ = try v.requireEvidence()
        let available = v.candidates()
        let selected: [AgentCandidate]
        if let list = args.candidates {
            let ids = Set(list)
            guard !ids.isEmpty && ids.count == list.count else { throw AgentError.invalid }
            selected = available.filter { ids.contains($0.id) }
            guard selected.count == ids.count else { throw AgentError.conflict }
        } else {
            guard args.kind != nil, args.project != nil else { throw AgentError.invalid }
            selected = available.filter { $0.matches(args) && $0.option.suggested }
            if let worktree = args.worktree, Set(selected.compactMap { $0.project?.path }).count > 1 {
                throw AgentError("ambiguous",dm("Mehrere Arbeitsordner für \(worktree). Kandidaten einzeln wählen. ") +
                                 selected.prefix(10).map(\.id).joined(separator:" "),4,"candidates")
            }
        }
        guard !selected.isEmpty else { throw AgentError("empty_selection",dm("Kein passender Vorschlag."),3,"candidates") }
        guard selected.count <= 100 else { throw AgentError("narrow_selection",dm("Höchstens 100 Ordner auswählen."),2) }
        let checks = adviser.checkCleanup(selected.map(\.path),scan:scan,free:v.free ?? 0)
        var items: [PreparedPlan.Item] = [], refused: [PreparedPlan.Refusal] = []
        for (c,check) in zip(selected,checks) {
            guard check.eligibleForDialog, check.kind == c.kind, let hash = check.manifest,
                  hash == c.member.manifest, let stamp = c.member.stamp, stamp == DirectoryStamp.read(c.path) else {
                refused.append(.init(path:c.path,code:check.eligibleForDialog ? "changed" : "protected"))
                continue
            }
            items.append(.init(candidateID:c.id,path:c.path,kind:c.kind,stamp:stamp,manifestDigest:hash,
                               allocated:c.option.bytes,estimatedPrivateBytes:c.option.privateBytes,scope:OutcomeScope.resolve(c.path,db:db),objectGeneration:ArtifactStamp.read(c.path)?.generation))
        }
        guard !cancelled(), clock() - v.now < 120, try db.revision() == v.protection.policyRevision,
              archive.scans().last == scan.at else { throw AgentError.conflict }
        let now = clock()
        var plan = PreparedPlan(id:manualID ?? randomID("p_"),archiveID:db.archiveID,build:AgentStore.planFormat,
                                requestID:request,requestDigest:fingerprint,snapshotID:v.snapshot,createdAt:now,expiresAt:now+600,
                                policyRevision:v.protection.policyRevision,policyDigest:try v.protection.planDigest(for:items.map(\.path)),
                                rulesVersion:Advice.version,actionID:UUID().uuidString,title:title,items:items)
        plan.manual = manualID != nil
        plan.resolutionID = args.resolution
        plan.resolutionRevision = args.revision
        plan.source = source
        plan.refused = refused
        if items.isEmpty || args.resolution != nil && !refused.isEmpty {
            plan.state = "stale"
            plan.recheckCandidates = items.map(\.candidateID)
        }
        return try db.insert(plan)
    }
}

private final class LaunchResult: @unchecked Sendable { var success = false }

extension AgentStore {
    func connected(_ archive: Archive) throws -> Bool {
        guard let pid = archive.owner() else { return false }
        let tag = (try? String(contentsOf: directory.appendingPathComponent("owner"),encoding:.utf8)) ?? ""
        // The entry still names an earlier run. The app measures already and takes the store next.
        guard tag.hasSuffix("/\(pid)") else {
            throw AgentError("busy",dm("DiskMoth läuft, hat den Auftragsspeicher aber noch nicht übernommen. Gleich noch einmal versuchen."),4)
        }
        guard tag == ownerTag(pid) else { throw AgentError("version_mismatch",dm("Andere App-Version oder anderes Archiv.")) }
        return true
    }
}

/// Only the app supplies a confirmation closure. No CLI, job payload or tool can call it.
final class PlanCoordinator {
    let service: StorageService
    let db: AgentStore
    var prompt: (([Member],PreparedPlan) -> Bool)?
    let confirm: ([Member]) -> Bool
    init(_ service: StorageService, db: AgentStore, confirm: @escaping ([Member]) -> Bool) {
        self.service = service
        self.db = db
        self.confirm = confirm
    }

    private func persist(_ p: inout PreparedPlan,_ state: String) throws {
        p.eventAt = service.clock()
        try db.persist(&p,state)
    }

    func valid(_ plan: PreparedPlan, removing: Bool = false) -> Bool {
        let policy = Protection.read(from:service.archive.folder,now:service.clock())
        guard !policy.unreadable, let hash = try? policy.planDigest(for:plan.items.map(\.path)),
              (try? db.scalar("SELECT blocked FROM plans WHERE id=?", [plan.id])) == "0" else { return false }
        return plan.policyDigest == hash && (removing || plan.expiresAt > service.clock()) && !service.cancelled()
    }

    /// Reconstruct the frozen set from this app's inventory. Database paths are never authority.
    func execute(_ id: String) throws -> PreparedPlan {
        var p = try db.plan(id)
        guard p.state == "queued" else { return p }
        try persist(&p,"checking")
        do {
            let v = service.view()
            if let id = p.resolutionID, let rev = p.resolutionRevision {
                guard let bound = try? db.validTarget(id,revision:rev,now:service.clock()),
                      let free = v.free, free < bound.target, v.snapshot == p.snapshotID else { return try reject(&p) }
            }
            guard valid(p), let scan = v.scan, !p.items.isEmpty, p.items.count <= 100,
                  Set(p.items.map(\.candidateID)).count == p.items.count else { return try reject(&p) }
            let candidates = v.candidates()
            let pairs = p.items.compactMap { item -> (PreparedPlan.Item,AgentCandidate)? in
                guard let c = candidates.first(where: { $0.id == item.candidateID }),
                      c.path == item.path, c.member.stamp == item.stamp, c.member.manifest == item.manifestDigest,
                      c.kind == item.kind, c.option.bytes == item.allocated, c.option.privateBytes == item.estimatedPrivateBytes else { return nil }
                return (item,c)
            }
            let members = pairs.map { $0.1.member }
            let checks = members.isEmpty ? []:service.adviser.checkCleanup(members.map(\.path),scan:scan,free:v.free ?? 0)
            guard valid(p), checks.count == members.count else { return try reject(&p) }
            var passed = Set<String>(), failures = [String:String]()
            for ((item,c),check) in zip(pairs,checks) {
                if CoverageAudit.agrees(c,check) { passed.insert(item.candidateID) }
                else if DirectoryStamp.read(item.path) != item.stamp { failures[item.path] = "directory_changed" }
                else if !check.eligibleForDialog { failures[item.path] = check.policy?.reasonCodes.first ?? "protected" }
                else { failures[item.path] = "manifest_changed" }
            }
            guard passed.count == p.items.count else {
                // Never narrow a consent request in place, even when only one item changed.
                p.recheckCandidates = p.items.filter { passed.contains($0.candidateID) }.map(\.candidateID)
                p.refused += p.items.map {
                    .init(path:$0.path,code:passed.contains($0.candidateID) ? "new_plan_required":failures[$0.path] ?? "snapshot_changed")
                }
                try persist(&p,"stale")
                return p
            }
            try persist(&p,"awaitingConfirmation")
            guard prompt?(members,p) ?? confirm(members) else { try persist(&p,"cancelled"); return p }
            guard valid(p) else { return try reject(&p) }
            p.freeBefore = service.capacityReading()
            try persist(&p,"executing")
            for item in p.items {
                let path = item.path
                let fresh = valid(p) ? service.archive.latest().flatMap {
                    service.adviser.checkCleanup([path],scan:$0,free:p.freeBefore ?? 0).first
                } : nil
                guard let check = fresh, check.eligibleForDialog, check.kind == item.kind,
                      check.manifest == item.manifestDigest, DirectoryStamp.read(path) == item.stamp, valid(p) else {
                    let code: String
                    if fresh == nil || !valid(p) { code = "snapshot_changed" }
                    else if DirectoryStamp.read(path) != item.stamp { code = "directory_changed" }
                    else if fresh?.eligibleForDialog == false { code = fresh?.policy?.reasonCodes.first ?? "protected" }
                    else { code = "manifest_changed" }
                    p.refused.append(.init(path:path,code:code))
                    try persist(&p,"executing")
                    continue
                }
                p.unknown.append(path)
                try persist(&p,"executing")
                let outcome = removeConfirmed([path],checks:[check],stamps:[path:item.stamp],now:service.clock,stillValid:{ self.valid(p) },duringRemoval:{ self.valid(p,removing:true) })
                if outcome.unknown.contains(path) {
                    try persist(&p,"executing")
                    continue
                }
                p.unknown.removeAll { $0 == path }
                if outcome.removed == [path] {
                    var info = stat()
                    if lstat(path,&info) == 0 {
                        guard info.st_dev != item.stamp.device || info.st_ino != item.stamp.inode else {
                            p.unknown.append(path)
                            try persist(&p,"executing")
                            continue
                        }
                        p.recreated = (p.recreated ?? [])+[path]
                    } else if errno != ENOENT {
                        p.unknown.append(path)
                        try persist(&p,"executing")
                        continue
                    }
                    p.removed.append(path)
                    p.removalTimes = (p.removalTimes ?? [:]).merging([path:service.clock()]) { old,_ in old }
                }
                else { p.refused.append(.init(path:path,code:"remove_failed")) }
                try persist(&p,"executing")
            }
            p.freeAfter = service.capacityReading()
            p.nextCheckAt = service.clock()+4
            try persist(&p,"settling")
            return p
        } catch {
            if !p.final { try? persist(&p,"interrupted") }
            throw error
        }
    }

    private func reject(_ item: inout PreparedPlan) throws -> PreparedPlan {
        let state = item.expiresAt <= service.clock() ? "expired" : "stale"
        item.refused += item.items.map { .init(path:$0.path,code:state) }
        try persist(&item,state)
        return item
    }

    func settle(_ id: String, final: Bool) throws -> PreparedPlan {
        var p = try db.plan(id)
        guard p.state == "settling" else { return p }
        p.freeAfter = service.capacityReading()
        p.settledAt = p.freeAfter == nil ? nil : service.clock()
        p.nextCheckAt = final ? nil : service.clock()+25
        let result = !p.unknown.isEmpty ? "partial" : p.removed.isEmpty ? "failed" : p.refused.isEmpty ? "completed" : "partial"
        try persist(&p,final ? result : "settling")
        return p
    }
}
