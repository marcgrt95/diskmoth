import Foundation

struct Preference: Codable {
    let id: String
    let scope: String
    let selector: String
    let effect: String
    let until: Int?
    let revision: Int

    static func selector(scope: String, path: String, kind: String) -> String? {
        switch scope {
        case "path": return path
        case "category": return kind
        case "project": return ProjectRoot(path).map { $0.name + "/" + kind }
        default: return nil
        }
    }

    func matches(_ path: String, _ kind: String) -> Bool {
        if scope == "path" { return overlaps(path, selector) }
        return selector == Self.selector(scope: scope, path: path, kind: kind)
    }
}

func folded(_ path: String) -> String {
    readablePath(path).lowercased().precomposedStringWithCanonicalMapping
}

func overlaps(_ a: String, _ b: String) -> Bool {
    let x = folded(a), y = folded(b)
    return isUnder(x, y) || isUnder(y, x)
}

struct PolicyDecision: Codable {
    var verdict: String
    var reasonCodes: [String]
    var matchedRuleID: String?
    var priority = 0
    var retryAfter: Int?
}

extension AgentStore {
    func revision() throws -> Int {
        guard let n = try scalar("SELECT policyRevision FROM meta").flatMap(Int.init) else { throw AgentError.store }
        return n
    }

    func preferences() throws -> [Preference] {
        try rows("SELECT id,scope,selector,effect,until,revision FROM preferences ORDER BY id").map { row in
            guard ["path","category","project"].contains(row[1]), !row[2].isEmpty,
                  ["keep","defer","prefer"].contains(row[3]), let revision = Int(row[5]),
                  row[3] != "defer" || Int(row[4]) != nil else { throw AgentError.store }
            return Preference(id: row[0], scope: row[1], selector: row[2], effect: row[3], until: Int(row[4]), revision: revision)
        }
    }

    /// Caller holds BEGIN IMMEDIATE so the policy, pending plans and selection change together.
    func invalidateProposals(expected: Int) throws {
        guard try scalar("SELECT 1 FROM clone_plans WHERE state='active'") == nil,
              try run("UPDATE meta SET policyRevision=policyRevision+1 WHERE policyRevision=?", [String(expected)]) == 1
        else { throw AgentError.conflict }
        try run("UPDATE plans SET state='stale',revision=revision+1 WHERE state IN ('prepared','queued')")
    }

    func changePolicy(expected: Int, rule: Preference? = nil, removing: String? = nil) throws {
        try transaction {
            try invalidateProposals(expected:expected)
            if let rule {
                try run("INSERT OR REPLACE INTO preferences VALUES(?,?,?,?,?,?)",
                        [rule.id,rule.scope,rule.selector,rule.effect,rule.until.map(String.init),String(expected+1)])
            }
            if let removing { try run("DELETE FROM preferences WHERE id=?", [removing]) }
        }
    }
}

/// User choices are separate from scan history and survive pruning and restarts.
struct Protection: Codable {
    var paths: [String] = []
    var unreadable = false
    var hookGap: Bool?
    var blockedMessage: String {
        hookGap == true
            ? dm("DiskMoth fehlen Sitzungsmeldungen. Bis zum vollständigen Abgleich bleiben Löschungen gesperrt.")
            : dm("Die Liste „Behalten“ ist nicht lesbar. Löschungen bleiben gesperrt.")
    }
    var preferences: [Preference] = []
    var policyRevision = 0
    var locks: [SessionLock]? = nil { didSet { lookup = locks.map { RuleIndex(locks:$0) } } }
    private(set) var lookup: RuleIndex? = nil
    private enum CodingKeys: String, CodingKey { case paths, unreadable, hookGap, preferences, policyRevision, locks }

    func matchingLock(_ path: String) -> SessionLock? {
        if let lookup { return lookup.match(path) }
        return locks?.first { $0.covers(path) }
    }

    // Display only. A replacement receipt at the same root does not alter coverage.
    // Plans still bind all IDs, lock states and live generations in planDigest.
    var coverageKey: String {
        var policy = self
        policy.locks = nil
        let paths = Set((locks ?? []).map { lock in
            let mixed = lock.code == "mixed_parent"
            return digest([mixed ? "mixed":"tree",mixed ? lock.path:folded(lock.path),
                           lock.movedDevice.map(String.init) ?? "",lock.movedInode ?? ""])
        })
        return digest([(try? encoded(policy)) ?? "?"] + paths.sorted())
    }

    func planDigest(for paths: [String]) throws -> String {
        var scoped = self
        scoped.locks = (locks ?? []).filter { lock in paths.contains(where:lock.covers) }
        return digest([try encoded(scoped)])
    }

    static func read(from folder: URL = Archive.location(), now: Int = epoch(), forecastOnly: Bool = false) -> Protection {
        var result = legacy(folder)
        do {
            let db = try AgentStore(folder)
            result.policyRevision = try db.revision()
            let gap = HookDelivery.gapTime(folder) != nil
            result.locks = try SessionGuard.locks(db,now:now,forecastOnly:forecastOnly,readingGap:gap)
            result.preferences = try db.preferences().filter { ($0.until ?? Int.max) > now }
            if try db.revision() != result.policyRevision { result.unreadable = true }
            // Only a fully loaded policy may support advisory analysis during a gap.
            if gap && !result.unreadable {
                result.hookGap = true
                result.unreadable = true
            }
        } catch let error as AgentError where error.code == "notInitialized" {
            return result
        } catch { result.unreadable = true }
        return result
    }

    private static func legacy(_ folder: URL) -> Protection {
        do {
            let file = folder.appendingPathComponent("behalten.json")
            var status = stat()
            if lstat(file.path, &status) != 0 { return Protection(unreadable: errno != ENOENT) }
            guard status.st_mode & S_IFMT == S_IFREG else { return Protection(unreadable: true) }
            let data = try Data(contentsOf: file)
            let paths = try JSONDecoder().decode([String].self, from: data)
            guard paths.allSatisfy({ $0 == "/" || validAgentPath($0) }) else { return Protection(unreadable: true) }
            return Protection(paths: paths)
        } catch {
            return Protection(unreadable: true)
        }
    }

    func save(to folder: URL) throws {
        guard !unreadable else { throw CocoaError(.fileReadCorruptFile) }
        try JSONEncoder().encode(paths.sorted()).write(to: folder.appendingPathComponent("behalten.json"), options: .atomic)
    }

    func reason(for path: String) -> String? {
        if unreadable { return blockedMessage }
        if let match = paths.first(where: { overlaps(path, $0) }) {
            return dm("Steht auf deiner Liste „Behalten“ · ") + match
        }
        return matchingLock(path)?.reason
    }

    func decision(_ path: String, kind: String, eligible: Bool) -> PolicyDecision {
        if unreadable || paths.contains(where: { overlaps(path,$0) }) || protectedMaterial(path) {
            return PolicyDecision(verdict: "protected", reasonCodes: [hookGap == true ? "hook_gap" : unreadable ? "policy_unreadable" : "keep"])
        }
        let matches = preferences.filter { $0.matches(path, kind) }
        if let keep = matches.first(where: { $0.effect == "keep" }) {
            return PolicyDecision(verdict: "protected", reasonCodes: ["keep"], matchedRuleID: keep.id)
        }
        if let lock = matchingLock(path) {
            return PolicyDecision(verdict:"protected",reasonCodes:[lock.code],matchedRuleID:lock.id)
        }
        guard eligible else { return PolicyDecision(verdict: "protected", reasonCodes: ["insufficient_evidence"]) }
        if let rule = matches.filter({ $0.effect == "defer" }).max(by: { ($0.until ?? 0) < ($1.until ?? 0) }) {
            return PolicyDecision(verdict: "protected", reasonCodes: ["deferred"], matchedRuleID: rule.id, retryAfter: rule.until)
        }
        let prefer = matches.first { $0.effect == "prefer" }
        return PolicyDecision(verdict: "candidate", reasonCodes: [prefer == nil ? "regenerable" : "preferred"],
                              matchedRuleID: prefer?.id, priority: prefer == nil ? 0 : 1)
    }
}

extension Measure {
    // Managed media and devices remain visible in the inventory and in the evidence.
    var outsideGoal: Bool {
        if Discovery.reviewKinds.contains(kind) || ["backup", "simulator", "fcp"].contains(kind) { return true }
        return kind == "models" && members.contains {
            $0.path.hasSuffix("/.android/avd") || $0.path.hasSuffix("/Library/Android/sdk/system-images")
        }
    }
}

extension Advice {
    // Older evidence lacks a recursive manifest and the current policy generation.
    static let version = 9
    func current(for latest: Int?, at now: Int) -> Bool {
        rulesVersion == Self.version && scanAt == latest && at <= now && now - at <= 7200
    }
}
