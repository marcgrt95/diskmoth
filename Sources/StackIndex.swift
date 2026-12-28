import Darwin
import Foundation

/// Finished findings of one scan. A finding is a lead. Only StackJudge turns it into a package.
struct StackIndex: Codable {
    static let version = 1
    static let alarm = 5*gb
    static let week = 7*86_400

    struct Point: Codable, Equatable { let at: Int; let bytes: Int64 }

    var version = StackIndex.version
    /// Which rules found these stacks. An index of an older version stays readable and asks for a new scan.
    static let rules = 3
    var rules: Int?
    let at, scanAt: Int
    let stacks: [Stack]
    /// Per stack, oldest first.
    let curves: [String:[Point]]
    /// The scan left folders out or reached a limit, so there may be more.
    let partial: Bool
    /// Occupied on the data volume without a readable file that explains it. Cloned files count twice in
    /// the scan, so the real amount is at least this one.
    var unseen: Int64?
    var generation: String? = nil
    var scanStamp: String? = nil

    /// Short enough for a session key, which every click in the window has to be. "p_" belongs to deletion plans.
    static func id(_ sign: Stack.Sign,_ key: String) -> String { "st_"+digest(["stack",sign.rawValue,folded(key)]).prefix(40) }

    // MARK: Build

    /// Runs after a scan. The history is only read again for stacks that were not known before.
    static func build(_ scan: Scan,archive: Archive,previous: StackIndex? = nil,expectedStamp: String? = nil,running: () -> Bool = { true }) -> StackIndex? {
        func unchanged() -> Bool {
            expectedStamp == nil || (scan.at == archive.scans().last && expectedStamp == StackEvidence.scanStamp(archive,at:scan.at))
        }
        guard let found = scan.arrivals, unchanged() else { return nil }
        var stacks = piles(found,scan.at)
        stacks += products(found,outside:stacks.map(\.place),scan.at)
        stacks += checkpoints(found,scan.at)
        stacks = distinct(stacks)
        var curves = [String:[Point]](), alarms = [String:Point](), fresh = [Stack]()
        for s in stacks {
            guard let known = previous?.curves[s.id], let last = known.last, last.at < scan.at else { fresh.append(s); continue }
            curves[s.id] = known+[Point(at:scan.at,bytes:s.bytes)]
            if let old = previous?.stacks.first(where:{ $0.id == s.id }), let at = old.alarmAt, let bytes = old.alarmBytes {
                alarms[s.id] = Point(at:at,bytes:bytes)
            }
        }
        if !fresh.isEmpty {
            for (id,list) in history(fresh,archive:archive,before:scan.at,running:running) { curves[id] = list }
            for s in fresh { curves[s.id,default:[]].append(Point(at:scan.at,bytes:s.bytes)) }
        }
        for i in stacks.indices {
            let id = stacks[i].id, list = curves[id] ?? []
            stacks[i].weekAgo = base(list,at:scan.at)
            if let hit = episode(list) {
                // The first moment of a growth that still lasts, not a new date after every scan.
                let first = alarms[id] ?? hit
                stacks[i].alarmAt = first.at
                stacks[i].alarmBytes = first.bytes
            }
            curves[id] = thin(list)
        }
        stacks.sort { $0.bytes == $1.bytes ? $0.place < $1.place:$0.bytes > $1.bytes }
        guard unchanged() else { return nil }
        return StackIndex(rules:rules,at:epoch(),scanAt:scan.at,stacks:stacks,curves:curves,partial:found.limited || scan.incomplete,
                          unseen:scan.incomplete ? nil:scan.system?.volumes?.first { $0.role == "Data" }.map { max(0,$0.bytes-scan.visible) },
                          generation:randomID("i_"),scanStamp:expectedStamp)
    }

    // MARK: Growth

    /// Bytes one week before. A shorter history gives its oldest value, so growth is a lower bound.
    static func base(_ list: [Point],at: Int) -> Int64? {
        list.last(where:{ $0.at <= at-week })?.bytes ?? list.first(where:{ $0.at < at })?.bytes
    }
    static func episode(_ list: [Point]) -> Point? {
        var start: Point?
        for p in list {
            if let before = base(list,at:p.at), p.bytes-before >= alarm { start = start ?? p } else { start = nil }
        }
        return start
    }
    static func thin(_ list: [Point]) -> [Point] {
        guard let last = list.last else { return [] }
        let recent = list.filter { $0.at >= last.at-2*week }
        var kept = [Point]()
        for p in recent where kept.last.map({ p.at-$0.at >= 2*week/56 }) ?? true { kept.append(p) }
        if kept.last != last { kept.append(last) }
        return kept
    }
    private static func history(_ stacks: [Stack],archive: Archive,before: Int,running: () -> Bool) -> [String:[Point]] {
        var owner = [String:String](), result = [String:[Point]]()
        for s in stacks {
            if s.sign == .product { for m in s.members { owner[m.path] = s.id } }
            else { owner[s.sign == .checkpoint ? s.place+"/.git":s.place] = s.id }
        }
        for at in archive.scans() where at < before && running() {
            autoreleasepool {
                guard let scan = archive.load(at) else { return }
                var sum = [String:Int64]()
                for entry in scan.entries where entry.kind == "dir" {
                    if let id = owner[entry.path] { sum[id,default:0] += entry.bytes }
                }
                // Below the limit of the inventory a folder counts as zero.
                for s in stacks { result[s.id,default:[]].append(Point(at:at,bytes:sum[s.id] ?? 0)) }
            }
        }
        return result
    }

    // MARK: Findings

    static func days(_ members: [(born: Int,bytes: Int64)]) -> [Stack.Day] {
        let calendar = Calendar.current
        var sums = [Int:(Int,Int64)]()
        for m in members {
            let day = Int(calendar.startOfDay(for:Date(timeIntervalSince1970:Double(m.born))).timeIntervalSince1970)
            let old = sums[day] ?? (0,0)
            sums[day] = (old.0+1,old.1+m.bytes)
        }
        return sums.map { Stack.Day(day:$0.key,count:$0.value.0,bytes:$0.value.1) }.sorted { $0.day < $1.day }
    }

    private static func piles(_ found: StackCollector.Result,_ at: Int) -> [Stack] {
        // A pile inside a member of another pile belongs to that one.
        var outer = Set<String>(), result = [Stack]()
        for pile in found.piles.sorted(by:{ $0.path.count < $1.path.count }) {
            var part = pile.path[...], nested = false
            while let cut = part.lastIndex(of:"/"), cut > part.startIndex {
                part = part[..<cut]
                if outer.contains(String(part)) { nested = true; break }
            }
            guard !nested else { continue }
            outer.insert(pile.path)
            let sign: Stack.Sign = pile.path.contains("/CoreSimulator/Devices/") ? .simulator:.pile
            // System folders of a simulated device clean themselves up.
            if sign == .simulator, !pile.path.hasSuffix("/Containers/Bundle/Application") { continue }
            result.append(Stack(id:id(sign,pile.path),sign:sign,title:title(pile.path),place:pile.path,members:pile.members,
                                count:pile.count,bytes:pile.bytes,restingBytes:pile.restingBytes,restingCount:pile.restingCount,
                                days:pile.days ?? days(pile.members.map { ($0.born,$0.bytes) })))
        }
        return result
    }

    /// Builds of one app in several places. No single folder shows them as a pile.
    private static func products(_ found: StackCollector.Result,outside: [String],_ at: Int) -> [Stack] {
        let taken = Set(outside)
        let fixed = ["/Applications/","/System/","/Library/",NSHomeDirectory()+"/Applications/",NSHomeDirectory()+"/Library/"]
        var groups = [String:[(StackCollector.Bundle,String)]]()
        for b in found.bundles where b.bytes >= 8*mib {
            guard !fixed.contains(where:b.path.hasPrefix), !b.path.contains("/.Trash/"), !b.path.contains("/node_modules/"),
                  !within(b.path,taken), let info = BundleFacts.read(b.path) else { continue }
            groups[info.id,default:[]].append((b,info.name))
        }
        return groups.compactMap { id,list -> Stack? in
            guard list.count >= 3 else { return nil }
            let sorted = list.map(\.0).sorted { ($0.changed,$0.path) > ($1.changed,$1.path) }
            let total = sorted.reduce(Int64(0)) { $0+$1.bytes }
            let come = StackCollector.arrivals(sorted.sorted { ($0.born,$0.path) < ($1.born,$1.path) }.map { ($0.born,$0.changed,$0.bytes) })
            guard come.bursts >= 3, come.bytes >= StackCollector.least else { return nil }
            let members = sorted.prefix(StackCollector.stored).map {
                Stack.Member(path:$0.path,bytes:$0.bytes,files:$0.files,born:$0.born,changed:$0.changed,folder:true)
            }
            var place = sorted[0].path
            while place != "/", !sorted.allSatisfy({ isUnder($0.path,place) }) || place == sorted[0].path {
                place = (place as NSString).deletingLastPathComponent
            }
            var s = Stack(id:Self.id(.product,id),sign:.product,title:list[0].1+dm(" in \(list.count) Fassungen"),place:place,members:Array(members),
                          count:sorted.count,bytes:total,restingBytes:come.bytes,restingCount:come.resting,
                          days:days(sorted.map { ($0.born,$0.bytes) }))
            s.product = id
            return s
        }
    }

    private static func within(_ path: String,_ places: Set<String>) -> Bool {
        var part = path[...]
        while let cut = part.lastIndex(of:"/"), cut > part.startIndex {
            part = part[..<cut]
            if places.contains(String(part)) { return true }
        }
        return false
    }

    static let checkpointRefs = "refs/codex/turn-diffs/checkpoints"

    private static func checkpoints(_ found: StackCollector.Result,_ at: Int) -> [Stack] {
        found.stores.compactMap { store in
            var info = stat()
            guard lstat(store.path+"/"+checkpointRefs,&info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            let place = (store.path as NSString).deletingLastPathComponent
            return Stack(id:id(.checkpoint,place),sign:.checkpoint,title:dm("Zwischenstände von Codex in ")+(place as NSString).lastPathComponent,
                         place:place,members:[],count:0,bytes:store.bytes,restingBytes:0,restingCount:0,days:[])
        }
    }

    // MARK: Names

    /// Says what the folder is and where it belongs, without guessing what is inside.
    static func title(_ path: String) -> String {
        let parts = path.split(separator:"/").map(String.init), name = parts.last ?? path
        if let i = parts.firstIndex(of:"CoreSimulator"), parts.indices.contains(i+2), parts[i+1] == "Devices" {
            let file = "/"+parts[...(i+2)].joined(separator:"/")+"/device.plist"
            let device = NSDictionary(contentsOfFile:file)?["name"] as? String
            return dm("Test-Apps im Simulator")+(device.map { " „\($0)“" } ?? "")
        }
        if let i = parts.firstIndex(of:"Containers"), parts.indices.contains(i+2), parts[i+2] == "Data", ["tmp","T"].contains(name) {
            return dm("Zwischendateien von „\(app(parts[i+1]))“")
        }
        if parts.starts(with:["private","var","folders"]) && name == "T" { return dm("Temporäre Dateien deiner Programme") }
        if parts == ["private","tmp"] { return dm("Temporäre Dateien in /tmp") }
        // Folders named after a date or a code say little. Their parent does.
        var shown = parts
        while shown.count > 1, NameForm.text(shown[shown.count-1]).allSatisfy({ "#-".contains($0) }) { shown.removeLast() }
        let label = shown.last ?? name
        // A worktree carries the name of its project, so the project alone would name the wrong folder.
        if let root = ProjectRoot(path), let tree = root.worktree, root.path != path {
            let what = short(label,18), project = short(root.name,11)
            return "„\(what)“ in \(project)/\(short(tree,longest-7-what.count-project.count))"
        }
        for (folder,tool) in [(".codex","Codex"),(".claude","Claude"),(".cache",dm("Zwischenspeicher"))] where parts.contains(folder) && label != folder {
            return tool == dm("Zwischenspeicher") ? dm("„\(short(label,26))“ im Zwischenspeicher"):dm("„\(short(label,26))“ von \(tool)")
        }
        if let root = ProjectRoot(path), root.path != path { return "„\(short(label,26))“ in \(short(root.name,16))" }
        guard shown.count > 1, !["Documents","Desktop","Downloads",NSUserName()].contains(shown[shown.count-2]) else { return label }
        return "„\(short(label,26))“ in \(short(shown[shown.count-2],16))"
    }
    /// Two stacks never share a title. Whoever decides about a folder has to know which one is meant.
    static func distinct(_ stacks: [Stack]) -> [Stack] {
        var result = stacks, used = Set(stacks.map(\.title))
        for (title,group) in Dictionary(grouping:stacks.indices,by:{ stacks[$0].title }).sorted(by:{ $0.key < $1.key }) where group.count > 1 {
            // Nearest folder first. Builds of one name differ in their bundle id, not in their place.
            let trails = group.map { i in
                Array((stacks[i].product.map { $0.split(separator:".") } ?? stacks[i].place.split(separator:"/")).map(String.init).reversed())
            }
            for (n,i) in group.enumerated() {
                let others = trails.enumerated().filter { $0.offset != n }.map(\.element)
                let own = trails[n].indices.first { k in !others.contains { $0.indices.contains(k) && folded($0[k]) == folded(trails[n][k]) } }.map { trails[n][$0] }
                var next = own.map { join(title,$0) }
                // Cut names can meet again. The id never does.
                if next.map(used.contains) ?? true { next = join(title,String(stacks[i].id.suffix(6))) }
                result[i].title = next!
                used.insert(next!)
            }
        }
        return result
    }
    private static func join(_ title: String,_ mark: String) -> String {
        let end = " · "+short(mark,16), room = longest-end.count
        guard title.count > room else { return title+end }
        let cut = String(title.prefix(room-2)), open = cut.contains("„") && !cut.contains("“")
        return cut+"…"+(open ? "“":"")+end
    }
    /// Agents cut titles here.
    private static let longest = 48
    /// Both parts stay readable, and the closing quote survives.
    private static func short(_ text: String,_ most: Int) -> String { text.count <= most ? text:text.prefix(most-1)+"…" }
    private static func app(_ id: String) -> String {
        id.split(separator:".").last.map(String.init) ?? id
    }
}

/// The few fields of an Info.plist that name a product.
struct BundleFacts: Equatable {
    let id, name, executable: String
    var version = [Int]()

    /// Marketing version first, then the build number. Other text counts as unknown.
    static func version(_ dict: [String:Any]) -> [Int] {
        ["CFBundleShortVersionString","CFBundleVersion"].flatMap { key -> [Int] in
            let parts = (dict[key] as? String ?? "").split(separator:".").prefix(4).map { Int($0.prefix { $0.isNumber }) ?? 0 }
            return parts+Array(repeating:0,count:4-parts.count)
        }
    }

    static func read(_ bundle: String) -> BundleFacts? {
        for inner in ["/Contents/Info.plist","/Info.plist"] {
            let fd = open_local_file(bundle+inner)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd,&info) == 0, info.st_size > 0, info.st_size < 4*1024*1024 else { return nil }
            let data = FileHandle(fileDescriptor:fd,closeOnDealloc:false).readDataToEndOfFile()
            guard let dict = (try? PropertyListSerialization.propertyList(from:data,options:[],format:nil)) as? [String:Any],
                  let id = dict["CFBundleIdentifier"] as? String, id.utf8.count <= 512,
                  let executable = dict["CFBundleExecutable"] as? String else { return nil }
            let file = ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension
            return .init(id:id,name:dict["CFBundleDisplayName"] as? String ?? dict["CFBundleName"] as? String ?? file,executable:executable,version:version(dict))
        }
        return nil
    }
}
