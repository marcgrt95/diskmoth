import Foundation

/// What the last check of all stacks still supports right now. A goal counts this amount.
/// Every path belongs to one source only: merging leaves these units alone, and units that a
/// deletion proposal already names stay with that proposal.
struct StackOffer {
    struct Part { let stackID, title: String; let count: Int; let bytes: Int64 }
    struct Later { let bytes: Int64; let count: Int; let projects: [String] }

    var parts = [Part]()
    var later: Later?
    var selection = RecoverySelection(options:[])
    var checkedAt: Int?

    var bytes: Int64 { checkedSum(parts.map(\.bytes)) ?? 0 }
    var count: Int { parts.reduce(0) { $0+$1.count } }

    static func read(_ v: StorageView,db: AgentStore,excluding projects: Set<String> = []) throws -> StackOffer {
        var offer = StackOffer(selection:RecoverySelection(options:v.cleanup?.options ?? []))
        let rules = StackRules.read(v.archive)
        guard !rules.unreadable, let index = v.archive.stacks() else { return offer }
        let stacks = Dictionary(index.stacks.map { ($0.id,$0) },uniquingKeysWith:{ a,_ in a })
        let checks = StackEvidence.accepted(v.archive,index:index), skips = StackSkip.all(v.archive)
        let proof = StackEvidence(policy:v.protection,rules:rules,skips:skips,now:v.now)
        let list = index.stacks.compactMap { stack -> StackCheck? in
            guard skips[stack.id] == nil, !rules.silent.contains(stack.id) else { return nil }
            return proof.validated(checks[stack.id]?[rules.amount(stack.id)],for:stack)
        }.sorted { $0.gain == $1.gain ? $0.stackID < $1.stackID:$0.gain > $1.gain }
        guard !list.isEmpty else { return offer }
        let map = projects.isEmpty ? [:]:try SearchHistory.projectMap(db)
        func out(_ path: String) -> Bool { !projects.isEmpty && (ProjectRoot(path) == nil || SearchHistory.excluded(path,projects,map,db)) }
        var gate = try StackGate(v,db:db)
        gate.observe(list.flatMap { $0.units.map(\.path) },programs:false)
        var laterBytes: Int64 = 0, laterCount = 0, names = Set<String>()
        for check in list {
            // Rules, tasks and presence are asked again. Open files and content follow before the dialog.
            guard check.units.allSatisfy({ u in
                !out(u.path) && u.witness.map(out) != true && gate.hold(u.path,changed:u.changed,born:u.born)?.code == "activity_unknown"
            }) else { continue }
            if !check.units.isEmpty {
                guard offer.selection.accept(check) else { continue }
                offer.parts.append(.init(stackID:check.stackID,title:stacks[check.stackID]!.title,count:check.units.count,bytes:check.gain))
            }
            if check.laterGain > 0, !out(stacks[check.stackID]!.place) {
                guard let sum = checkedSum([laterBytes,check.laterGain]) else { throw AgentError.store }
                laterBytes = sum; laterCount += check.waits.count; names.formUnion(check.laterProjects)
            }
            offer.checkedAt = min(offer.checkedAt ?? check.at,check.at)
        }
        guard checkedSum(offer.parts.map(\.bytes)+[laterBytes]) != nil else { throw AgentError.store }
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
    func outside(_ initial: RecoverySelection) throws -> MergePackage {
        var selection = initial
        let accepted = items.sorted {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return RecoverySelection.mergeKey($0.source.path,$0.target.path) < RecoverySelection.mergeKey($1.source.path,$1.target.path)
        }.filter { selection.accept(removing:[$0.target.path],keeping:[$0.source.path]) }
        guard checkedSum(accepted.map(\.bytes)) != nil else { throw AgentError.store }
        return MergePackage(items:accepted,held:held,at:at,indexedAt:indexedAt,revision:revision,coverage:coverage)
    }
}
