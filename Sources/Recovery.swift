import Foundation

/// A retained witness can back several proposals. No proposal may consume it.
struct RecoverySelection {
    private var removed = CoverageAudit.Paths(), witnesses = CoverageAudit.Paths()

    init(options: [CleanupPlan.Option]) {
        for option in options { removed.insert(option.path) }
    }

    mutating func accept(removing: [String],keeping: [String]) -> Bool {
        guard !removing.isEmpty else { return false }
        var own = CoverageAudit.Paths()
        for path in removing {
            guard !removed.intersects(path), !witnesses.intersects(path), !own.intersects(path) else { return false }
            own.insert(path)
        }
        guard !keeping.contains(where:{ removed.intersects($0) || own.intersects($0) }) else { return false }
        for path in removing { removed.insert(path) }
        for path in keeping { witnesses.insert(path) }
        return true
    }

    mutating func accept(_ check: StackCheck) -> Bool {
        accept(removing:check.units.map(\.path),keeping:check.units.compactMap(\.witness))
    }

    static func stacks(_ checks: [StackCheck]) -> [StackCheck] {
        var selection = Self(options:[])
        return checks.sorted { $0.gain == $1.gain ? $0.stackID < $1.stackID:$0.gain > $1.gain }
            .filter { $0.packageID != nil && selection.accept($0) }
    }

    static func mergeKey(_ source: String,_ target: String) -> (String,String) {
        (CoverageAudit.canonical(target),CoverageAudit.canonical(source))
    }
}

/// Disjoint estimates from the three separately confirmed actions. Missing sources
/// stay unknown. Never add waits, occupied sizes, hand-picked units or receipts.
struct Recovery: Codable {
    let folders, stacks, merge, total: Int64?
    let stackID: String?
    let largestStackBytes: Int64?

    /// These paths never cross the boundary to the window or an agent.
    struct Evidence: Codable, Equatable {
        struct Group: Equatable {
            let revision: Int
            let paths: [String]
            let bytes: Int64
            var stackID: String?
            var witnesses: [String] = []
        }
        let scanAt: Int
        var groups = [Group]()
        var scanStamp: String?
        var indexStamp: String?
        var generation: String?
        var measured = true
        var complete = true
        enum CodingKeys: String, CodingKey { case scanAt }

        static func files(_ package: MergePackage?, scanAt: Int?) -> Evidence? {
            guard let package, let scanAt else { return nil }
            return Evidence(scanAt:scanAt,groups:package.items.map {
                Group(revision:package.revision,paths:[$0.source.path,$0.target.path],bytes:$0.bytes)
            })
        }

        static func piles(_ checks: [StackCheck], scanAt: Int,complete: Bool = true) -> Evidence? {
            let groups = checks.compactMap { check -> Group? in
                guard check.at >= scanAt, check.packageID != nil, check.gain > 0, !check.units.isEmpty,
                      !check.units.contains(where:{ $0.proof == .chosen }) else { return nil }
                return Group(revision:check.revision,paths:check.units.map(\.path),bytes:check.gain,stackID:check.stackID,
                             witnesses:Array(Set(check.units.compactMap(\.witness))).sorted())
            }
            return Evidence(scanAt:scanAt,groups:groups,complete:complete)
        }
    }

    init(folders: Int64?, options: [CleanupPlan.Option], stacks: Evidence?, merge: Evidence?,
         scanAt: Int?, protection: Protection, free: Int64?) {
        guard let scanAt, let free, free >= 0, !protection.unreadable else {
            self.folders = nil; self.stacks = nil; self.merge = nil; total = nil; stackID = nil; largestStackBytes = nil
            return
        }
        var selection = RecoverySelection(options:options), firstStack: Evidence.Group?, overflow = false
        func contribution(_ source: Evidence?, isMerge: Bool) -> Int64? {
            guard let source, source.measured, source.scanAt == scanAt,
                  source.groups.isEmpty || source.groups.contains(where:{ $0.revision == protection.policyRevision })
            else { return nil }
            let ordered = source.groups.sorted { a,b in
                if a.bytes != b.bytes { return a.bytes > b.bytes }
                if !isMerge { return (a.stackID ?? "") < (b.stackID ?? "") }
                return RecoverySelection.mergeKey(a.paths.first ?? "",a.paths.last ?? "") <
                       RecoverySelection.mergeKey(b.paths.first ?? "",b.paths.last ?? "")
            }
            var sum: Int64 = 0
            for group in ordered {
                guard group.bytes > 0, group.revision == protection.policyRevision,
                      !group.paths.contains(where:{ protection.reason(for:$0) != nil }) else { continue }
                if isMerge {
                    guard group.paths.count == 2, selection.accept(removing:[group.paths[1]],keeping:[group.paths[0]]) else { continue }
                } else {
                    guard selection.accept(removing:group.paths,keeping:group.witnesses) else { continue }
                    if firstStack == nil { firstStack = group }
                }
                guard let next = checkedSum([sum,group.bytes]) else { overflow = true; return nil }
                sum = next
            }
            return sum > 0 || source.complete ? sum:nil
        }
        let pile = contribution(stacks,isMerge:false), files = contribution(merge,isMerge:true)
        let known = [folders,pile,files].compactMap { $0 }
        total = overflow || known.isEmpty ? nil : checkedSum(known)
        self.folders = total == nil ? nil:folders
        self.stacks = total == nil ? nil:pile
        self.merge = total == nil ? nil:files
        stackID = self.stacks == nil ? nil : firstStack?.stackID
        largestStackBytes = self.stacks == nil ? nil : firstStack?.bytes
    }

    var line: String? {
        guard let total, total > 0 else { return nil }
        var text = dm("Geschätzter Gewinn · \(format(total))")
        if let folders, folders > 0 { text += dm(" · Ordner \(format(folders))") }
        if let stacks, stacks > 0 { text += dm(" · Stapel \(format(stacks))") }
        if let merge, merge > 0 { text += dm(" · Gleiche Dateien zusammenlegen \(format(merge))") }
        return text
    }
}

extension StorageView {
    func recovery(folders: Int64?, package: MergePackage?, stacks: Recovery.Evidence?) -> Recovery {
        Recovery(folders:folders,options:cleanup?.options ?? [],stacks:stacks,
                 merge:.files(package,scanAt:scan?.at),scanAt:scan?.at,protection:protection,free:free)
    }
}
