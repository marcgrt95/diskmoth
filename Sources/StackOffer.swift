import Foundation

/// What the last check of all stacks still supports right now. A goal counts this amount.
/// Every path belongs to one source only: merging leaves these units alone, and units that a
/// deletion proposal already names stay with that proposal.
struct StackOffer {
    struct Part { let stackID, title: String; let count: Int; let bytes: Int64 }
    struct Later { let bytes: Int64; let count: Int; let projects: [String] }

    var parts = [Part]()
    var later: Later?
    var paths = Set<String>()
    var checkedAt: Int?

    var bytes: Int64 { parts.reduce(0) { $0+$1.bytes } }
    var count: Int { parts.reduce(0) { $0+$1.count } }

    static func read(_ v: StorageView,db: AgentStore,excluding projects: Set<String> = []) throws -> StackOffer {
        var offer = StackOffer()
        let rules = StackRules.read(v.archive)
        guard !rules.unreadable, let index = v.archive.stacks() else { return offer }
        let stacks = Dictionary(index.stacks.map { ($0.id,$0) },uniquingKeysWith:{ a,_ in a })
        let checks = StackEvidence.accepted(v.archive,index:index), skips = StackSkip.all(v.archive)
        let list = index.stacks.compactMap { stack -> StackCheck? in
            guard skips[stack.id] == nil, !rules.silent.contains(stack.id) else { return nil }
            return checks[stack.id]?[rules.amount(stack.id)]
        }
        guard !list.isEmpty else { return offer }
        let map = projects.isEmpty ? [:]:try SearchHistory.projectMap(db)
        func out(_ path: String) -> Bool { !projects.isEmpty && (ProjectRoot(path) == nil || SearchHistory.excluded(path,projects,map,db)) }
        var gate = try StackGate(v,db:db)
        gate.observe(list.flatMap { $0.units.map(\.path) },programs:false)
        var laterBytes: Int64 = 0, laterCount = 0, names = Set<String>()
        for check in list {
            // Rules, tasks and presence are asked again. Open files and content follow before the dialog.
            let units = check.units.filter { u in
                guard !out(u.path), let hold = gate.hold(u.path,changed:u.changed,born:u.born) else { return false }
                var st = stat()
                return hold.code == "activity_unknown" && lstat(u.path,&st) == 0 && st.st_birthtimespec.tv_sec == u.born
            }
            if !units.isEmpty {
                let gain = units.count == check.units.count ? check.gain:try SetGain.read(units.map(\.path)).gain
                offer.parts.append(.init(stackID:check.stackID,title:stacks[check.stackID]!.title,count:units.count,bytes:gain))
                offer.paths.formUnion(units.map(\.path))
            }
            if check.laterGain > 0, !out(stacks[check.stackID]!.place) {
                laterBytes += check.laterGain; laterCount += check.waits.count; names.formUnion(check.laterProjects)
            }
            offer.checkedAt = min(offer.checkedAt ?? check.at,check.at)
        }
        offer.parts.sort { $0.bytes == $1.bytes ? $0.stackID < $1.stackID:$0.bytes > $1.bytes }
        if laterBytes > 0 { offer.later = .init(bytes:laterBytes,count:laterCount,projects:names.sorted()) }
        return offer
    }

    var fields: JSONObject {
        ["bytes":bytes,"count":count,"stacks":parts.prefix(3).map { ["stackID":$0.stackID,"title":$0.title,"count":$0.count,"bytes":$0.bytes] as JSONObject },
         "waitingBytes":later?.bytes ?? 0,"waitingCount":later?.count ?? 0,"waitingProjects":Array((later?.projects ?? []).prefix(3)),
         "checkedAt":nullable(checkedAt),"confirm":"app"]
    }
}

extension MergePackage {
    /// Files inside a unit that may go leave with it. Merging them as well would count their blocks twice.
    func outside(_ paths: Set<String>) -> MergePackage {
        guard !paths.isEmpty else { return self }
        func inside(_ path: String) -> Bool {
            var part = path[...]
            while !part.isEmpty {
                if paths.contains(String(part)) { return true }
                guard let cut = part.lastIndex(of:"/") else { break }
                part = part[..<cut]
            }
            return false
        }
        return MergePackage(items:items.filter { !inside($0.source.path) && !inside($0.target.path) },held:held,at:at,
                            indexedAt:indexedAt,revision:revision,coverage:coverage)
    }
}
