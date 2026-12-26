import Foundation

/// How many versions stay per stack, which stacks the person wants to keep, and when a growth
/// message went out. Kept outside the preferences table so that 3.3 still opens the archive.
struct StackRules: Codable, Equatable {
    static let choices = [1,3,5]
    static let standard = 3
    static let name = "stapelregeln.json"
    /// Says that there were rules. Without it a deleted file would look like a first start.
    static let mark = "stapelregeln.vorhanden"
    static let alarm: Int64 = 5*gb

    var version = 1
    var keep = [String:Int]()
    var silent = Set<String>()
    var told = [String:Int]()
    /// The file exists but cannot be read. Then nothing may go: a lost rule is not a missing rule.
    var unreadable = false
    private enum CodingKeys: String, CodingKey { case version, keep, silent, told }

    static func read(_ archive: Archive) -> StackRules {
        let url = archive.folder.appendingPathComponent(name)
        var st = stat()
        guard lstat(url.path,&st) == 0 else {
            guard errno == ENOENT else { return StackRules(unreadable:true) }
            let never = lstat(archive.folder.appendingPathComponent(mark).path,&st) != 0 && errno == ENOENT
            return StackRules(unreadable:!never)
        }
        guard let data = try? Data(contentsOf:url), let rules = try? JSONDecoder().decode(StackRules.self,from:data),
              rules.version == 1, rules.keep.values.allSatisfy(choices.contains) else { return StackRules(unreadable:true) }
        return rules
    }

    func save(_ archive: Archive) throws {
        guard !unreadable else { throw AgentError.store }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var st = stat()
        let mark = archive.folder.appendingPathComponent(Self.mark)
        if lstat(mark.path,&st) != 0 { try Data().write(to:mark,options:.atomic) }
        try encoder.encode(self).write(to:archive.folder.appendingPathComponent(Self.name),options:.atomic)
    }

    /// The only way out of unreadable or lost rules, and only a click in the app takes it.
    /// The broken file stays beside the new one, so nothing a person once set is destroyed.
    static func restart(_ archive: Archive) throws {
        guard read(archive).unreadable else { return }
        let url = archive.folder.appendingPathComponent(name)
        var st = stat()
        if lstat(url.path,&st) == 0 {
            let aside = archive.folder.appendingPathComponent("stapelregeln.defekt-\(randomID("")).json")
            guard renamex_np(url.path,aside.path,UInt32(RENAME_EXCL)) == 0 else { throw AgentError.store }
        } else if errno != ENOENT { throw AgentError.store }
        try StackRules().save(archive)
    }

    func amount(_ stack: String) -> Int { keep[stack] ?? Self.standard }

    /// Asked again right before every run. A rule set after the dialog wins over the dialog.
    func veto(_ stack: String,keep: Int) -> String? {
        unreadable ? "policy_unreadable":silent.contains(stack) ? "kept_by_user":amount(stack) > keep ? "keep_raised":nil
    }

    /// Stacks whose packages of the last seven days hold the limit in blocks of their own. Clones of something older
    /// cost nothing and stay quiet. Without a reading there is no message. Each stack speaks at most once a day.
    mutating func due(_ stacks: [Stack],sizes: [String:OwnSize],now: Int,limit: Int64 = alarm) -> [(stack: Stack,growth: Int64)] {
        guard !unreadable else { return [] }
        told = told.filter { now-$0.value < 7*86_400 && $0.value <= now }
        let list = stacks.compactMap { stack -> (stack: Stack,growth: Int64)? in
            guard !silent.contains(stack.id), told[stack.id].map({ now-$0 >= 86_400 }) ?? true,
                  let size = sizes[stack.id], size.fresh >= limit else { return nil }
            return (stack,size.fresh)
        }.sorted { $0.growth == $1.growth ? $0.stack.id < $1.stack.id:$0.growth > $1.growth }
        for item in list { told[item.stack.id] = now }
        return list
    }
}
