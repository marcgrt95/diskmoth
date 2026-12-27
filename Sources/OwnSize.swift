import Darwin
import Foundation

/// What a stack really holds: blocks that no file outside of it uses. The scan counts every clone in full,
/// so a folder of clones looks large and gives almost nothing back.
struct OwnSize: Codable, Equatable {
    static let name = "stapelgroessen.lzfse"
    static let week = 7*86_400
    /// A reading stays good for an hour while the stack looks the same. Clones elsewhere can change it unseen.
    static let lifetime = 3600

    let stackID: String
    let at: Int
    /// What the scan said about the stack. Another value asks for another reading.
    let mark: String
    /// Blocks that one file uses alone. Nobody else can hold them.
    let sure: Int64
    /// Blocks of clones whose siblings all lie in this stack, as APFS counts them. Only a copy that was changed
    /// later could still hold them from elsewhere.
    let shared: Int64
    /// Blocks that changed copies in here have in common. APFS does not say who else holds them, often the original
    /// does. They are named, but they never count.
    var loose: Int64 = 0
    /// The same two amounts for the packages that arrived within the last seven days.
    var freshSure: Int64 = 0, freshShared: Int64 = 0
    var freshCount = 0
    /// Something could not be read, so there may be more.
    var partial = false

    var bytes: Int64 { sure+shared }
    var fresh: Int64 { freshSure+freshShared }
    /// More than one percent rests on blocks that only seem to belong here.
    var more: Bool { loose*100 > bytes }
    var upper: Bool { shared*100 > bytes }
    var freshUpper: Bool { freshShared*100 > fresh }

    static func mark(_ s: Stack) -> String {
        digest([s.id,String(s.bytes),String(s.count),s.members.first?.path ?? "",String(s.members.first?.changed ?? 0)])
    }
    func fits(_ stack: Stack,now: Int) -> Bool { mark == Self.mark(stack) && at <= now && now-at < Self.lifetime }

    /// Looks at metadata only. No content is read, and no cloud file is fetched.
    static func read(_ stack: Stack,now: Int = epoch(),cancelled: () -> Bool = { false }) throws -> OwnSize {
        guard sp_quiet_reads() == 0 else { throw AgentError.store }
        var all = BlockSet(), fresh = BlockSet(), count = 0, partial = false
        for (path,arrived) in try packages(stack,&partial) {
            let recent = arrived > now-week && arrived <= now+60
            if recent { count += 1 }
            try walk(path,cancelled) { entry in
                guard let entry else { partial = true; return }
                guard let blocks = BlockSet.look(entry.path) else { partial = true; return }
                // A second name outside keeps the blocks. The last name inside completes the file.
                guard let new = all.complete(entry,recent) else { return }
                let runs = blocks.shares != 0 ? all.runs(of:blocks) ?? BlockSet.runs(entry.path,entry.size):[]
                all.add(blocks,runs)
                if new { fresh.add(blocks,runs) }
            }
        }
        let whole = all.result
        var part = fresh.result
        // Git packs its objects again and again, so the date of a file says nothing here. Objects have no clones:
        // what the store grew by is its own space.
        if stack.sign == .checkpoint { part = (max(0,min(whole.own,stack.bytes-(stack.weekAgo ?? stack.bytes))),0,0) }
        return OwnSize(stackID:stack.id,at:now,mark:mark(stack),sure:whole.own,shared:whole.shared,loose:whole.loose,freshSure:part.own,freshShared:part.shared,
                       freshCount:count,partial:partial)
    }

    private struct Entry { let path: String; let inode: UInt64; let links: Int; let size: Int64 }

    /// The same packages that the scan added up, each with its arrival.
    private static func packages(_ s: Stack,_ partial: inout Bool) throws -> [(String,Int)] {
        if s.sign == .checkpoint {
            guard access(s.place+"/.git",R_OK) == 0 else { throw AgentError("unreadable",dm("Der Git-Speicher lässt sich nicht lesen."),4) }
            return [(s.place+"/.git",0)]
        }
        if s.sign == .product {
            if s.count > s.members.count { partial = true }
            return s.members.map { ($0.path,arrival($0.path) ?? $0.born) }
        }
        let fd = open(s.place,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
        guard fd >= 0 else { throw AgentError("unreadable",dm("Der Ordner lässt sich nicht lesen."),4) }
        defer { close(fd) }
        return try StackSeal.names(fd).filter { ![".git",".hg",".svn",".jj"].contains($0) }.map { (s.place+"/"+$0,arrival(s.place+"/"+$0) ?? 0) }
    }

    /// The day something came to its folder. Unpacked and copied files often carry the dates of their original.
    static func arrival(_ path: String) -> Int? {
        var born = 0, added = 0
        return sp_arrival(path,&born,&added) == 0 ? max(born,added):nil
    }

    private static func walk(_ root: String,_ cancelled: () -> Bool,_ body: (Entry?) -> Void) throws {
        guard let name = strdup(root) else { return body(nil) }
        defer { Darwin.free(name) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [name,nil]
        guard let walk = fts_open(&arguments,FTS_PHYSICAL|FTS_NOCHDIR|FTS_XDEV,nil) else { return body(nil) }
        defer { fts_close(walk) }
        var visited = 0
        while let item = fts_read(walk) {
            visited += 1
            if visited % 256 == 0, cancelled() { throw AgentError.timeout }
            switch Int32(item.pointee.fts_info) {
            case FTS_D:
                if var st = item.pointee.fts_statp?.pointee, local_data(&st) == 0 { fts_set(walk,item,FTS_SKIP) }
            case FTS_F:
                guard var st = item.pointee.fts_statp?.pointee, let raw = item.pointee.fts_path else { continue }
                if st.st_blocks == 0 || local_data(&st) == 0 { continue }
                body(Entry(path:String(cString:raw),inode:st.st_ino,links:Int(st.st_nlink),size:st.st_size))
            case FTS_DNR,FTS_ERR,FTS_NS: body(nil)
            default: continue
            }
        }
    }

    /// Adds up blocks without counting one twice.
    private struct BlockSet {
        private struct Family { var seen = 0, members = 0; var runs = [Range<Int64>]() }
        private var families = [UInt64:Family](), links = [UInt64:(seen: Int,recent: Bool)]()
        private var own: Int64 = 0

        static func look(_ path: String) -> sp_blocks? {
            var blocks = sp_blocks()
            return sp_blocks_at(AT_FDCWD,path,&blocks) == 0 ? blocks:nil
        }
        /// Nothing while names are missing, then whether the file is new. One name in an older package makes it old.
        mutating func complete(_ entry: Entry,_ recent: Bool) -> Bool? {
            guard entry.links > 1 else { return recent }
            var file = links[entry.inode] ?? (0,true)
            file.seen += 1; file.recent = file.recent && recent
            links[entry.inode] = file
            return file.seen == entry.links ? file.recent:nil
        }
        /// An untouched clone has the same blocks as its siblings. One map is enough.
        func runs(of blocks: sp_blocks) -> [Range<Int64>]? { families[blocks.family]?.runs }

        mutating func add(_ blocks: sp_blocks,_ runs: [Range<Int64>]) {
            own += max(0,blocks.own)
            guard blocks.shares != 0 else { return }
            var family = families[blocks.family] ?? Family(runs:runs)
            family.seen += 1; family.members = max(family.members,Int(blocks.members))
            families[blocks.family] = family
        }

        /// A shared block that only one file in here uses is held by somebody outside. So is every block of a
        /// family with a member outside. What a complete family uses counts once.
        var result: (own: Int64,shared: Int64,loose: Int64) {
            var edges = [(at: Int64,files: Int,whole: Int,outside: Int)]()
            for f in families.values {
                let away = f.seen < f.members ? 1:0, whole = f.seen > 1 && away == 0 ? 1:0
                for run in f.runs {
                    edges.append((run.lowerBound,f.seen,whole,away)); edges.append((run.upperBound,-f.seen,-whole,-away))
                }
            }
            edges.sort { $0.at < $1.at }
            var shared: Int64 = 0, loose: Int64 = 0, files = 0, whole = 0, outside = 0, last: Int64 = 0
            for edge in edges {
                if outside == 0 {
                    if whole > 0 { shared += edge.at-last } else if files > 1 { loose += edge.at-last }
                }
                files += edge.files; whole += edge.whole; outside += edge.outside; last = edge.at
            }
            return (own,shared,loose)
        }

        static func runs(_ path: String,_ size: Int64) -> [Range<Int64>] {
            let fd = open_local_file(path)
            guard fd >= 0 else { return [] }
            defer { close(fd) }
            return SetGain.runs(fd,size)
        }
    }
}

struct OwnSizes: Codable {
    var version = 1
    var items = [OwnSize]()
}

extension Archive {
    func ownSizes() -> [String:OwnSize] {
        guard let data = try? Data(contentsOf:folder.appendingPathComponent(OwnSize.name)),
              let raw = try? (data as NSData).decompressed(using:.lzfse) as Data,
              let list = try? JSONDecoder().decode(OwnSizes.self,from:raw), list.version == 1 else { return [:] }
        return Dictionary(list.items.map { ($0.stackID,$0) },uniquingKeysWith:{ a,_ in a })
    }
    func save(_ sizes: [String:OwnSize]) throws {
        let list = OwnSizes(items:sizes.values.sorted { $0.stackID < $1.stackID })
        let data = try (JSONEncoder().encode(list) as NSData).compressed(using:.lzfse) as Data
        try data.write(to:folder.appendingPathComponent(OwnSize.name),options:.atomic)
    }
}

extension Dictionary where Key == String, Value == OwnSize {
    /// Only readings of exactly this state. An older one could name more than the stack still holds.
    func matching(_ stacks: [Stack]) -> [String:OwnSize] {
        let marks = Dictionary<String,String>(stacks.map { ($0.id,OwnSize.mark($0)) },uniquingKeysWith:{ a,_ in a })
        return filter { marks[$0.key] == $0.value.mark }
    }
}

extension Sequence where Element == Stack {
    /// Largest own space first. A stack without a reading counts with what rests in it until the reading is there.
    func ranked(_ sizes: [String:OwnSize]) -> [Stack] {
        let list: [(stack: Stack,bytes: Int64)] = map { ($0,sizes[$0.id]?.bytes ?? $0.weight) }
        return list.sorted { a,b in a.bytes == b.bytes ? a.stack.id < b.stack.id:a.bytes > b.bytes }.map(\.stack)
    }
}
