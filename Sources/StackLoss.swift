import Foundation

/// What a person would lose with exactly these folders, asked while they still choose. It only informs: the dialog
/// compares again from the disk, and the run holds the app to that.
struct StackLoss: Codable, Equatable {
    struct File: Codable, Equatable {
        let path, name: String
        /// Where it lies inside the stack.
        let place: String
        let bytes: Int64
        /// Files behind this line. An app or a document that is a folder stands here once.
        var inside: Int?
        /// A file of the same name stays with other content, or none does. Nothing if that is not certain.
        var stays: Bool?
        /// Quick Look shows something useful.
        var look = true
    }
    let picks: [String]
    var files = [File]()
    var count = 0
    var bytes: Int64 = 0
    /// Files behind the lines that are not shown.
    var more = 0
    /// Something could not be compared and counts as lost.
    var partial = false
    /// Picked folders nobody could read. Nothing is known about their files, not even how many.
    var blind = [String]()
    /// The choice no longer fits the stack.
    var failed = false

    static let lines = 40
    /// Their inside says nothing to a person.
    private static let tools: Set<String> = ["app","framework","bundle","xcarchive","xcodeproj","git"]

    init(picks: [String]) { self.picks = picks }

    init(picks: [String],place: String,lone: [StackLone],blind: [String]) {
        self.picks = picks; self.blind = blind.map { ($0 as NSString).lastPathComponent }
        partial = lone.contains { !$0.sure }
        count = lone.count; bytes = lone.reduce(0) { $0+$1.size }
        var groups = [String:(first: StackLone,bytes: Int64,count: Int,own: Bool)](), order = [String]()
        for f in lone {
            let path = Self.home(f.path,f.root)
            if groups[path] == nil { order.append(path); groups[path] = (f,0,0,false) }
            groups[path]!.bytes += f.size; groups[path]!.count += 1; groups[path]!.own = groups[path]!.own || !Self.tool(path) && (f.own || path != f.path)
        }
        let ranked = order.sorted {
            let a = groups[$0]!, b = groups[$1]!
            return a.own == b.own ? (a.bytes == b.bytes ? $0 < $1:a.bytes > b.bytes):a.own
        }
        files = ranked.prefix(Self.lines).map { path in
            let g = groups[path]!, whole = path != g.first.path, above = (path as NSString).deletingLastPathComponent
            return File(path:path,name:(path as NSString).lastPathComponent,place:place.isEmpty ? above:isUnder(above,place) && above != place ? String(above.dropFirst(place.count+1)):"",
                        bytes:g.bytes,inside:whole ? g.count:nil,stays:whole ? nil:g.first.stays,look:!Self.tool(path))
        }
        more = ranked.dropFirst(Self.lines).reduce(0) { $0+groups[$1]!.count }
    }

    private static func tool(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return tools.contains((name as NSString).pathExtension.lowercased()) || name == ".git" || name == "node_modules"
    }
    /// The outermost app or document around a file, up to the picked folder.
    private static func home(_ path: String,_ root: String) -> String {
        var at = path, found = path
        while at != root, at.count > root.count {
            at = (at as NSString).deletingLastPathComponent
            if tool(at) || StackWorth.kinds.contains((at as NSString).pathExtension.lowercased()) { found = at }
        }
        return found
    }
}

/// A file without the same content in anything that stays.
struct StackLone {
    let path: String
    /// The picked folder it lies in.
    let root: String
    let size: Int64
    /// Of a kind that people record or write.
    let own: Bool
    /// Every candidate was compared. Without it the file only counts as lost to be on the safe side.
    let sure: Bool
    let stays: Bool?
}
