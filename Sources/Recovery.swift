import Foundation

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
        }
        let scanAt: Int
        var groups = [Group]()
        var scanStamp: String?
        var indexStamp: String?
        var generation: String?
        var measured = true
        enum CodingKeys: String, CodingKey { case scanAt }

        static func files(_ package: MergePackage?, scanAt: Int?) -> Evidence? {
            guard let package, let scanAt else { return nil }
            return Evidence(scanAt:scanAt,groups:package.items.map {
                Group(revision:package.revision,paths:[$0.source.path,$0.target.path],bytes:$0.bytes)
            })
        }

        static func piles(_ checks: [StackCheck], scanAt: Int) -> Evidence? {
            let groups = checks.compactMap { check -> Group? in
                guard check.at >= scanAt, check.packageID != nil, check.gain > 0, !check.units.isEmpty,
                      check.units.allSatisfy({ unit in
                          var st = stat()
                          return unit.proof != .chosen && lstat(unit.path,&st) == 0 &&
                              st.st_birthtimespec.tv_sec == unit.born && st.st_ctimespec.tv_sec <= check.at
                      }) else { return nil }
                return Group(revision:check.revision,paths:check.units.map(\.path),bytes:check.gain,stackID:check.stackID)
            }
            return groups.isEmpty ? nil : Evidence(scanAt:scanAt,groups:groups.sorted {
                $0.bytes == $1.bytes ? ($0.stackID ?? "") < ($1.stackID ?? "") : $0.bytes > $1.bytes
            })
        }
    }

    init(folders: Int64?, options: [CleanupPlan.Option], stacks: Evidence?, merge: Evidence?,
         scanAt: Int?, protection: Protection, free: Int64?) {
        guard let scanAt, let free, free >= 0, !protection.unreadable else {
            self.folders = nil; self.stacks = nil; self.merge = nil; total = nil; stackID = nil; largestStackBytes = nil
            return
        }
        self.folders = folders
        var occupied = CoverageAudit.Paths(), firstStack: Evidence.Group?
        if stacks != nil || merge?.groups.isEmpty == false {
            for option in options { occupied.insert(option.path) }
        }
        func contribution(_ source: Evidence?, isMerge: Bool) -> Int64? {
            guard let source, source.measured, source.scanAt == scanAt else { return nil }
            guard source.groups.isEmpty || source.groups.contains(where:{ $0.revision == protection.policyRevision })
            else { return nil }
            var sum: Int64 = 0
            for group in source.groups {
                guard group.bytes > 0, group.revision == protection.policyRevision,
                      !group.paths.isEmpty, !group.paths.contains(where:{
                          occupied.intersects($0) || protection.reason(for:$0) != nil
                      }) else { continue }
                guard let next = checkedSum([sum,group.bytes]) else { return nil }
                sum = next
                // A retained source may supply many identical copies. Count each target once.
                if isMerge, let target = group.paths.last { occupied.insert(target) }
                else {
                    if firstStack == nil { firstStack = group }
                    for path in group.paths { occupied.insert(path) }
                }
            }
            return sum
        }
        self.stacks = contribution(stacks,isMerge:false)
        stackID = self.stacks == nil ? nil : firstStack?.stackID
        largestStackBytes = self.stacks == nil ? nil : firstStack?.bytes
        self.merge = contribution(merge,isMerge:true)
        let known = [self.folders,self.stacks,self.merge].compactMap { $0 }
        total = known.isEmpty ? nil : checkedSum(known)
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
