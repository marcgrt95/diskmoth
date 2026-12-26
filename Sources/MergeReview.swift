import Foundation

/// A read-only suggestion. It never sets a candidate ID, approves an artifact
/// or affects the daily total. No network access or Git history changes.
struct MergeReview: Codable {
    let basis: String
    let commit: String
    let reference: String
    let manifestChecked: Bool

    static func evidence(root: String, head: String, initial: String? = nil, deadline: Date? = nil) -> String? {
        func git(_ args: [String]) -> String? { Workspace.git(root,args,deadline:deadline) }
        guard [40,64].contains(head.count), head.allSatisfy(\.isHexDigit),
              let main = git(["rev-parse","--verify","refs/remotes/origin/main^{commit}"]) else { return nil }
        if git(["merge-base","--is-ancestor",head,main]) != nil { return "ancestor" }
        guard let tree = git(["rev-parse","--verify",head+"^{tree}"]),
              initial.map({ start in
                  guard let base = git(["rev-parse","--verify",start+"^{tree}"]) else { return false }
                  return base != tree
              }) ?? true,
              let history = git(["log","-400","--format=%T",main]),
              history.split(separator:"\n").contains(Substring(tree)) else { return nil }
        return "tree"
    }

    // Only the worktree's own HEAD log carries checkout times. Commit dates
    // can predate the run by months. Never substitute today's HEAD for gaps.
    static func historicalHead(_ log: String, start: Int, end: Int, initial: String) -> String? {
        guard start < end else { return nil }
        var previous = Int.max
        var last: String?
        for line in log.split(separator:"\n") {
            let parts = line.split(separator:" ")
            guard parts.count == 2, parts[0].hasPrefix("HEAD@{"), parts[0].last == "}",
                  let at = Int(parts[0].dropFirst(6).dropLast()), at <= previous,
                  [40,64].contains(parts[1].count), parts[1].allSatisfy(\.isHexDigit) else { return nil }
            previous = at
            if at > end { continue }
            let commit = String(parts[1])
            if at <= start { return commit == initial && last != initial ? last : nil }
            if last == nil { last = commit }
        }
        return nil
    }

    static func suggestions(_ packages: [CleanupInbox.Package], db: AgentStore, eligible: Set<String>,
                            activity supplied: Activity? = nil) throws -> [String:MergeReview] {
        let deadline = Date().addingTimeInterval(4)
        let records = try SessionIdentity.available(db)
        var pending = [(SessionRecord,String?,[CleanupInbox.Output])]()
        for package in packages where package.outcome == "succeeded" {
            if Date() >= deadline { break }
            let outputs = package.outputs.filter { eligible.contains($0.id) }
            guard !outputs.isEmpty else { continue }
            let s = try db.session(package.id)
            guard try SessionIdentity.idleRoot(s,db:db), s.sameRoot() else { continue }
            var completed: String?
            if records, let row = try db.rows("SELECT finishedHead FROM session_identity WHERE sessionID=?",[s.id]).first {
                guard !row[0].isEmpty else { continue }
                completed = row[0]
            }
            pending.append((s,completed,outputs))
            if pending.count == 12 { break }
        }
        guard !pending.isEmpty else { return [:] }
        let activity = supplied ?? Activity.capture(under:Array(Set(pending.map { $0.0.root })),deadline:deadline)
        guard activity.processListRead, activity.openFilesRead else { return [:] }
        var result = [String:MergeReview]()
        for (s,completed,outputs) in pending {
            if Date() >= deadline { break }
            guard activity.users(of:s.root).isEmpty, try SessionIdentity.matches(s,db:db,deadline:deadline),
                  Workspace.git(s.root,["status","--porcelain","--untracked-files=normal"],deadline:deadline) == "" else { continue }
            let head: String
            if let completed { head = completed }
            else {
                guard let end = s.ended,
                      let log = Workspace.git(s.root,["reflog","show","--format=%gD %H","--date=unix","--max-count=400","HEAD"],deadline:deadline),
                      let old = historicalHead(log,start:s.started,end:end,initial:s.head) else { continue }
                head = old
            }
            guard head != s.head, let match = evidence(root:s.root,head:head,initial:s.head,deadline:deadline),
                  try SessionIdentity.idleRoot(s,db:db) else { continue }
            for output in outputs {
                guard Date() < deadline else { break }
                guard let row = try db.rows("""
                    SELECT manifest FROM artifacts WHERE id=? AND generation=? AND canonicalPath=?
                        AND replacedAt IS NULL AND reviewState='pending' AND retain='until-review'
                    """,[output.id,output.generation,output.path]).first,
                    row[0].isEmpty || (try? ArtifactInspector.manifest(output.path,deadline:deadline)) == row[0],
                    ArtifactStamp.read(output.path)?.generation == output.generation,
                    try SessionIdentity.idleRoot(s,db:db), Date() < deadline else { continue }
                result[output.id] = MergeReview(basis:completed == nil ? "reflog-" + match : match,
                                               commit:String(head.prefix(12)),reference:"origin/main",manifestChecked:!row[0].isEmpty)
            }
        }
        return result
    }
}
