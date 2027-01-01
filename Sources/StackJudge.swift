import Darwin
import Foundation
import Security

enum StackMarks {
    /// A Finder tag is a decision the person already made.
    static func tagged(_ path: String) -> Bool {
        let size = getxattr(path,"com.apple.metadata:_kMDItemUserTags",nil,0,0,XATTR_NOFOLLOW)
        guard size > 0, size < 65_536 else { return size >= 65_536 }
        var data = Data(count:size)
        let n = data.withUnsafeMutableBytes { getxattr(path,"com.apple.metadata:_kMDItemUserTags",$0.baseAddress,size,0,XATTR_NOFOLLOW) }
        guard n > 0, let tags = try? PropertyListSerialization.propertyList(from:data,options:[],format:nil) as? [Any] else { return true }
        return !tags.isEmpty
    }
    /// A tag or a comment at the item or at a folder around it, up to the place of the stack.
    static func marked(_ path: String,upTo place: String) -> Bool {
        var at = path
        while at.count > 1 {
            if tagged(at) || getxattr(at,"com.apple.metadata:kMDItemFinderComment",nil,0,0,XATTR_NOFOLLOW) > 0 { return true }
            if at == place || !isUnder(at,place) { return false }
            at = (at as NSString).deletingLastPathComponent
        }
        return false
    }
}

extension StackJudge {
    static func packages(for stack: Stack,keeps: [Int],waiting: Bool = false,db: AgentStore,service: StorageService,
                         cancelled: @escaping () -> Bool = { false }) throws -> [Int:StackPackage] {
        try StackJudge(service.view(),db:db,cancelled:cancelled).packages(for:stack,keeps:keeps,waiting:waiting)
    }
}

/// Turns a finding into a package. Every unit needs a proof that holds against what stays right now.
final class StackJudge {
    /// Content facts belong to one exact seal. An unchanged seal means unchanged content.
    private struct Facts { let valid, released: Bool; let code: Data? }
    private static let lock = NSLock()
    private static var facts = [String:Facts]()

    /// An app bundle or an archive that holds exactly one.
    private struct Build {
        let path: String
        let archive: Bool
        let product: String
        var group: String
        /// Folders between the package and the build. Only variants inside one package use it.
        var inner = "", member = ""
        /// Equal for exact copies, which do not count as another version.
        let mark: String
        let born, modified: Int
        let version: [Int]
        /// Without the additions that only a look at the whole stack can give.
        var base: String { group.split(separator:"|",omittingEmptySubsequences:false).prefix(archive ? 4:3).joined(separator:"|") }
    }
    private struct Content {
        let folders, links: Set<String>
        /// Relative path to size.
        let files: [String:Int64]
    }

    private let v: StorageView
    private let db: AgentStore
    var cancelled: () -> Bool
    private var seals = [String:StackSeal](), contents = [String:Content](), failures = [String:String]()
    private var archives = [String:StackArchive]()
    private var sizes = [String:Int64]()
    private var intact = [String:Bool](), read = 0.0, links: [String]?, notes: Set<String>?, pointed: TimeInterval = 0
    private var attributes = [String:(seal: String,marks: [String:[String:Data]])]()
    /// Every choice of how many stay asks about the same pairs. Only one look at a stack remembers them, a check
    /// before a removal never does.
    private var pairs: [String:(holds: Bool,missing: [String])]?

    init(_ v: StorageView,db: AgentStore,cancelled: @escaping () -> Bool = { false }) {
        self.v = v; self.db = db; self.cancelled = cancelled
    }

    // MARK: Package

    /// One reading serves every choice of how many builds stay, so the numbers fit together.
    func packages(for stack: Stack,keeps: [Int],waiting: Bool = false) throws -> [Int:StackPackage] {
        _ = sp_quiet_reads()
        let live = autoreleasepool { members(stack) }, at = epoch()
        if pairs == nil { pairs = [:] }
        var gate = try autoreleasepool { try StackGate(v,db:db) }
        let builds = stack.sign == .pile || stack.sign == .product ? autoreleasepool { found(live) }:[]
        let leftovers = stack.sign == .pile && Self.temporary(stack.place) ? live:[]
        autoreleasepool { gate.observe(builds.map(\.path)+leftovers.map(\.path)) }
        let links = autoreleasepool { Self.pointers(stack.sign == .product ? "":stack.place,live) }
        let notes = autoreleasepool { Self.noted(builds.map(\.path)) }
        var result = [Int:StackPackage]()
        for keep in Set(keeps) where keep >= 1 && !cancelled() {
            var units = [StackUnit](), held = [String:StackPackage.Held](), unique = [String]()
            var stay = [String:[Build]]()
            for (group,list) in Dictionary(grouping:builds,by:\.group) { stay[group] = newest(list,keep) }
            let (going,resting) = Self.leftover(leftovers,keep)
            let kept = (stay.values.flatMap { $0.map(\.path) }+resting.map(\.path)).sorted()
            func wait(_ hold: StackGate.Hold,_ bytes: Int64) {
                var sum = held[hold.code] ?? .init()
                sum.count += 1; sum.bytes += bytes
                if let until = hold.until { sum.until = min(sum.until ?? until,until) }
                sum.projects = Array(Set(sum.projects+hold.projects).sorted().prefix(5))
                held[hold.code] = sum
            }
            func offer(_ path: String,_ product: String?,_ born: Int,_ prove: (StackSeal) -> (StackProof,String?)?) {
                guard let seal = sealed(path) else { wait(.init(code:failures[path] ?? "unreadable"),0); return }
                let own = own(seal,path)
                if StackMarks.marked(path,upTo:Self.edge(stack,path)) { wait(.init(code:"tagged"),own); return }
                if Self.used(path,links,stack) { wait(.init(code:"referenced"),own); return }
                if notes.contains(path) { wait(.init(code:"noted"),own); return }
                let hold = gate.hold(path,seal,changed:seal.changed,born:born)
                if let hold, !(waiting && StackGate.passing.contains(hold.code)) { wait(hold,own); return }
                guard let (proof,witness) = prove(seal) else { wait(.init(code:"no_proof"),own); return }
                var backing: String?
                if let witness {
                    guard let other = sealed(witness,removable:false) else { wait(.init(code:"no_proof"),own); return }
                    backing = other.seal
                }
                units.append(StackUnit(path:path,proof:proof,witness:witness,product:product,bytes:seal.bytes,files:seal.files,
                                       born:born,changed:seal.changed,seal:seal.seal,witnessSeal:backing))
            }
            for (group,list) in Dictionary(grouping:builds,by:\.group).sorted(by:{ $0.key < $1.key }) {
                let keepers = stay[group] ?? [], names = Set(keepers.map(\.path))
                for build in list where !names.contains(build.path) && !cancelled() {
                    autoreleasepool { offer(build.path,build.product,build.born) { _ in self.proof(build,keepers,&unique) } }
                }
            }
            for m in going where !cancelled() {
                guard let seal = sealed(m.path) else { wait(.init(code:failures[m.path] ?? "unreadable"),0); continue }
                // Gone by now, or dated in the future: no rest, and no day on which it ends.
                let last = max(m.changed,seal.changed,StackGate.touched(m.path))
                if last > at-Self.rest { wait(.init(code:"recent",until:last > at ? nil:last+Self.rest),own(seal,m.path)); continue }
                if Self.running(stack.place,gate.activity) { wait(.init(code:"process_open"),m.bytes); continue }
                offer(m.path,nil,m.born) { _ in
                    let own = self.personal(m.path)
                    unique += own.prefix(20)
                    return own.isEmpty ? (.temporary,nil):nil
                }
            }
            units.sort { $0.bytes == $1.bytes ? $0.path < $1.path:$0.bytes > $1.bytes }
            // An archive that proves another unit stays, even if it could go by itself.
            let witnesses = Set(units.compactMap(\.witness))
            units.removeAll { witnesses.contains($0.path) }
            // One run takes what one dialog can show. The rest follows in the next one.
            if units.count > StackRun.maximum {
                let rest = units[StackRun.maximum...]
                held["next_run"] = .init(count:rest.count,bytes:rest.reduce(0) { $0+(sizes[$1.seal] ?? 0) })
                units = Array(units.prefix(StackRun.maximum))
            }
            let list = Array(Set(unique)).sorted(), gain = units.isEmpty ? nil:try SetGain.read(units.map(\.path),cancelled:cancelled)
            let package = StackPackage(stack:stack,units:units,gain:gain?.gain ?? 0,possible:gain?.possible ?? 0,
                                       held:held,kept:kept,unique:Array(list.prefix(200)),uniqueCount:list.count,keep:keep,at:at,revision:gate.revision)
            guard package.sound else { throw AgentError.conflict }
            result[keep] = package
        }
        if cancelled() { throw AgentError("cancelled",dm("Die Prüfung wurde beendet."),4) }
        return result
    }

    /// Only the app calls this, for members the person picked. Every lock still applies.
    func chosen(_ stack: Stack,paths: [String],keep: Int) throws -> StackPackage {
        _ = sp_quiet_reads()
        let live = autoreleasepool { members(stack) }, at = epoch()
        guard !paths.isEmpty, paths.count <= 500, Set(paths).count == paths.count, stack.sign == .pile || stack.sign == .product,
              Set(paths).isSubset(of:Set(live.map(\.path))) else {
            throw AgentError("changed",dm("Die Auswahl passt nicht mehr zum Stapel. Wähle die Pakete noch einmal aus."),4)
        }
        guard !Self.record(stack.place) else {
            throw AgentError("client_history",dm("Hier liegt der Verlauf deiner Aufgaben. Verwalte ihn im jeweiligen Programm."),4)
        }
        var gate = try autoreleasepool { try StackGate(v,db:db) }
        gate.observe(paths)
        let newest = Set(live.sorted { ($0.changed,$0.path) > ($1.changed,$1.path) }.prefix(max(1,keep)).map(\.path))
        let links = Self.pointers(stack.sign == .product ? "":stack.place,live)
        var units = [StackUnit](), held = [String:StackPackage.Held]()
        for m in live where paths.contains(m.path) {
            var hold: StackGate.Hold?
            let seal = sealed(m.path)
            if newest.contains(m.path) { hold = .init(code:"newest") }
            else if let seal {
                hold = StackMarks.marked(m.path,upTo:Self.edge(stack,m.path)) ? .init(code:"tagged"):Self.used(m.path,links,stack) ? .init(code:"referenced"):
                    gate.hold(m.path,seal,changed:seal.changed,born:m.born)
            } else { hold = .init(code:failures[m.path] ?? "unreadable") }
            if let hold {
                var sum = held[hold.code] ?? .init()
                sum.count += 1; sum.bytes += m.bytes; sum.until = hold.until; sum.projects = hold.projects
                held[hold.code] = sum
            } else if let seal {
                units.append(StackUnit(path:m.path,proof:.chosen,witness:nil,product:nil,bytes:seal.bytes,files:seal.files,
                                       born:m.born,changed:seal.changed,seal:seal.seal,witnessSeal:nil))
            }
        }
        let gain = units.isEmpty ? nil:try SetGain.read(units.map(\.path),cancelled:cancelled)
        let going = Set(units.map(\.path)), (only,twins,blind) = alone(units.map(\.path),live.map(\.path).filter { !going.contains($0) })
        if cancelled() { throw AgentError("cancelled",dm("Die Prüfung wurde beendet."),4) }
        var package = StackPackage(stack:stack,units:units,gain:gain?.gain ?? 0,possible:gain?.possible ?? 0,
                                   held:held,kept:newest.sorted(),unique:Array((blind+only.map(\.path)).prefix(200)),uniqueCount:blind.count+only.count,keep:keep,at:at,revision:gate.revision)
        package.twins = twins
        guard package.sound else { throw AgentError.conflict }
        return package
    }

    /// Files of the picked packages without the same content in one that stays. What a person made comes first, then size.
    /// Every copy that was found comes back as it was, so that the run can hold the app to it.
    /// A file that could not be compared in time counts as found nowhere: this list may say too much, never too little.
    /// `known` keeps answers about unchanged files. Only the preview may use them, never what leads to a deletion.
    private func alone(_ picked: [String],_ staying: [String],near limit: Int = 6,until end: TimeInterval? = nil,known: Bool = false,stop: () -> Bool = { false })
        -> (only: [StackLone],twins: [String:[StackTwin]],blind: [String]) {
        func files(_ path: String) -> [(path: String,size: Int64)]? {
            guard let seal = sealed(path,removable:false) else { return nil }
            if seal.entries.count == 1, seal.entries[0].regular { return [(path,seal.entries[0].size)] }
            return content(path)?.files.map { (path+"/"+$0.key,$0.value) }
        }
        // Builds hold thousands of files of one size. A few of the same name and a few others are enough to look at.
        struct Kind: Hashable { let size: Int64; let name: Substring? }
        func name(_ path: String) -> Substring { path[(path.lastIndex(of:"/").map(path.index(after:)) ?? path.startIndex)...] }
        var there = [Kind:[String]](), total = [Int64:Int](), names = Set<Substring>(), whole = true
        for path in staying {
            guard !cancelled(), let list = files(path) else { whole = false; continue }
            for f in list {
                total[f.size,default:0] += 1; names.insert(name(f.path))
                for kind in [Kind(size:f.size,name:name(f.path)),Kind(size:f.size,name:nil)] where there[kind,default:[]].count < limit { there[kind,default:[]].append(f.path) }
            }
        }
        let until = end ?? ProcessInfo.processInfo.systemUptime+30
        func over() -> Bool { cancelled() || ProcessInfo.processInfo.systemUptime >= until }
        var result = [StackLone](), twins = [String:[StackTwin]](), going = [(path: String,size: Int64,root: String,own: Bool)](), blind = [String]()
        for path in picked {
            guard let list = files(path) else { blind.append(path); continue }
            for f in list { going.append((f.path,f.size,path,Self.authored(f.path))) }
        }
        // The person already asked something else. Sorting many thousand names would only hold up the next one.
        if stop() { return ([],[:],[]) }
        // When time runs out, the many small ones are done and what a person made even before them.
        going.sort { $0.own == $1.own ? ($0.size == $1.size ? $0.path < $1.path:$0.size < $1.size):$0.own }
        func lone(_ f: (path: String,size: Int64,root: String,own: Bool),_ sure: Bool) {
            result.append(StackLone(path:f.path,root:f.root,size:f.size,own:f.own,sure:sure,stays:!sure ? nil:names.contains(name(f.path))))
        }
        var copies = [(file: (path: String,size: Int64,root: String,own: Bool),twin: StackTwin)]()
        for f in going {
            if stop() { return ([],[:],[]) }
            // An empty file is nothing but its name.
            let mine = name(f.path), near = (there[Kind(size:f.size,name:mine)] ?? [])+(f.size == 0 ? []:(there[Kind(size:f.size,name:nil)] ?? []).filter { name($0) != mine })
            var found = false, sure = whole && (f.size == 0 || near.count == total[f.size,default:0])
            for other in near {
                guard !over() else { sure = false; break }
                // Looked at before the comparison: a change in between ends the promise as well.
                let twin = StackTwin(other)
                switch known ? StackBytes.remembered(f.path,other,stop:over):StackBytes.compare(f.path,other,stop:over) {
                case true?: found = true; copies.append((f,twin))
                case false?: break
                case nil: sure = false
                }
                if found { break }
            }
            if !found { lone(f,sure) }
        }
        // The first copy was found a while ago. What changed since is no copy any more.
        for (file,twin) in copies {
            if twin.holds { twins[file.root,default:[]].append(twin) } else { lone(file,false) }
        }
        return (result.sorted { $0.own == $1.own ? ($0.size == $1.size ? $0.path < $1.path:$0.size > $1.size):$0.own },twins,blind)
    }

    /// The same question before the person decides. Every answer needs a new judge, this one remembers the folders as they were.
    func loss(_ stack: Stack,paths: [String],seconds: Double = 45) -> StackLoss? {
        _ = sp_quiet_reads()
        // One limit for everything: reading the folders and comparing what lies in them.
        let stop = cancelled, until = ProcessInfo.processInfo.systemUptime+seconds
        cancelled = { stop() || ProcessInfo.processInfo.systemUptime >= until }
        defer { cancelled = stop }
        let live = members(stack).map(\.path), going = Set(paths)
        guard !paths.isEmpty, going.isSubset(of:Set(live)), stack.sign == .pile || stack.sign == .product else {
            var none = StackLoss(picks:paths); none.failed = true
            return none
        }
        let (only,_,blind) = alone(paths,live.filter { !going.contains($0) },near:40,until:until,known:true,stop:stop)
        guard !stop() else { return nil }
        // Nothing of a folder is lost only if all of it was seen.
        return StackLoss(picks:paths,place:stack.sign == .product ? "":stack.place,lone:only,blind:blind)
    }

    /// Asked again after the dialog and before the first move. It starts from the disk, not from the package.
    func verifier(_ package: StackPackage) -> (StackUnit) -> Bool {
        pairs = nil
        var asked = Set<String>()
        return { [self] unit in
            // The unit itself is always read again. What stays is read at least every ten seconds.
            let now = ProcessInfo.processInfo.systemUptime
            if now-read > 10 { read = now; seals = [:]; contents = [:]; archives = [:]; failures = [:] }
            // A link or a tag can appear while the dialog is open. This look never survives it, however fast the answer
            // comes: whoever asks about a unit again has started a new round.
            let again = !asked.insert(unit.path).inserted
            if again { asked = [unit.path] }
            if again || now-pointed > 0.5 { links = nil; notes = nil }
            for key in [unit.path,"w:"+unit.path] { seals[key] = nil; failures[key] = nil }
            contents[unit.path] = nil; archives[unit.path] = nil
            if links == nil { links = Self.pointers(package.stack.sign == .product ? "":package.stack.place,members(package.stack)) }
            if notes == nil { notes = Self.noted((package.units.map(\.path)+package.kept).filter { !Self.temporary(($0 as NSString).deletingLastPathComponent) }) }
            pointed = ProcessInfo.processInfo.systemUptime
            if Self.used(unit.path,links!,package.stack) || StackMarks.marked(unit.path,upTo:Self.edge(package.stack,unit.path)) ||
                unit.proof != .chosen && notes!.contains(unit.path) { return false }
            switch unit.proof {
            case .chosen: return true
            case .temporary:
                let place = package.stack.place
                guard Self.temporary(place), (unit.path as NSString).deletingLastPathComponent == place,
                      let changed = sealed(unit.path)?.changed, max(changed,StackGate.touched(unit.path)) <= epoch()-Self.rest else { return false }
                return personal(unit.path).isEmpty && !Self.running(place,Activity.capture(under:[]))
            case .copy,.archived,.superseded:
                guard let old = build(unit.path), let witness = unit.witness, package.kept.contains(witness) || unit.proof == .archived else { return false }
                if unit.proof == .archived { return packed(old,witness) }
                // Every build that was named as staying has to be there. Otherwise fewer than promised remain.
                let peers = package.kept.filter { StackJudge.same($0,old) }, stay = peers.compactMap(build)
                guard stay.count == peers.count, let new = stay.first(where:{ $0.path == witness }), new.base == old.base else { return false }
                if unit.proof == .copy { return equal(old,new) }
                var ignored = [String]()
                return replaced(old,new,&ignored)
            }
        }
    }
    private static func same(_ path: String,_ build: Build) -> Bool {
        path.lowercased().hasSuffix(".zip") == build.archive && NameForm.text((path as NSString).lastPathComponent) == NameForm.text((build.path as NSString).lastPathComponent)
    }

    /// Leftovers without any other proof rest longer than everything else.
    static let rest = 3*86_400

    // MARK: What is there

    /// Folders that macOS hands out for temporary files. A file name never makes a folder temporary.
    static func temporary(_ place: String) -> Bool {
        let p = place.split(separator:"/").map(String.init)
        if p.count == 6, p.starts(with:["private","var","folders"]), p[5] == "T" { return true }
        return container(place) != nil
    }
    private static func container(_ place: String) -> String? {
        let base = StackGate.home+"/Library/Containers/"
        guard place.hasPrefix(base), place.hasSuffix("/Data/tmp"), place.dropFirst(base.count).split(separator:"/").count == 3 else { return nil }
        return (place as NSString).deletingLastPathComponent
    }
    /// Conversations and logs of the coding clients belong to those programs.
    static func record(_ place: String) -> Bool {
        ["/.codex/sessions","/.codex/archived_sessions","/.claude/projects"].contains { (place+"/").contains($0+"/") }
    }

    /// The folder is read again. A package that arrived after the scan counts as the newest.
    private func members(_ stack: Stack) -> [Stack.Member] {
        func look(_ path: String,_ known: Stack.Member?) -> Stack.Member? {
            var st = stat()
            guard lstat(path,&st) == 0, [S_IFDIR,S_IFREG].contains(st.st_mode & S_IFMT) else { return nil }
            return .init(path:path,bytes:known?.bytes ?? Int64(st.st_blocks)*512,files:known?.files ?? 1,born:st.st_birthtimespec.tv_sec,
                         changed:max(known?.changed ?? 0,st.st_mtimespec.tv_sec),folder:st.st_mode & S_IFMT == S_IFDIR)
        }
        let known = Dictionary(stack.members.map { ($0.path,$0) },uniquingKeysWith:{ a,_ in a })
        if stack.sign == .product { return stack.members.compactMap { look($0.path,$0) } }
        return Self.names(stack.place).compactMap { look(stack.place+"/"+$0.name,known[stack.place+"/"+$0.name]) }
    }
    private static func names(_ path: String) -> [(name: String,type: UInt8)] {
        let fd = open(path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
        guard fd >= 0, let dir = fdopendir(fd) else { if fd >= 0 { close(fd) }; return [] }
        defer { closedir(dir) }
        var list = [(String,UInt8)]()
        while let e = readdir(dir) {
            let name = withUnsafePointer(to:&e.pointee.d_name) { $0.withMemoryRebound(to:CChar.self,capacity:Int(e.pointee.d_namlen)+1) { String(validatingUTF8:$0) } }
            if let name, name != ".", name != ".." { list.append((name,e.pointee.d_type)) }
        }
        return list.sorted { $0.0 < $1.0 }
    }

    private func found(_ members: [Stack.Member]) -> [Build] {
        var list = [Build](), visited = 0
        func walk(_ path: String,_ folder: Bool,_ depth: Int) {
            guard !cancelled(), visited < 2_000_000 else { return }
            visited += 1
            let lower = path.lowercased()
            if folder && lower.hasSuffix(".app") || !folder && lower.hasSuffix(".zip") {
                if let b = build(path) { list.append(b) }
                return
            }
            let name = (lower as NSString).lastPathComponent
            guard folder, depth < 9, ![".git","node_modules"].contains(name), !name.hasSuffix(".framework") else { return }
            for item in Self.names(path) where item.type == DT_DIR || item.type == DT_REG { walk(path+"/"+item.name,item.type == DT_DIR,depth+1) }
        }
        for m in members {
            let from = list.count
            walk(m.path,m.folder,0)
            for i in from..<list.count {
                list[i].member = m.path
                let folder = (list[i].path as NSString).deletingLastPathComponent
                list[i].inner = isUnder(folder,m.path) ? Self.form(String(folder.dropFirst(m.path.count))):""
                // Debug and release of one product are two things, not two versions.
                let words = Set(folder.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init))
                list[i].group += Self.kinds.intersection(words).sorted().map { "|"+$0 }.joined()
            }
        }
        // Two builds of one product inside one package can be variants. Folder names that come back in another
        // package tell them apart. A name that exists once is only the name of a run.
        for (group,part) in Dictionary(grouping:list.indices,by:{ list[$0].group }) {
            guard Dictionary(grouping:part,by:{ list[$0].member }).values.contains(where:{ Set($0.map { list[$0].mark }).count > 1 }) else { continue }
            var homes = [Substring:Set<String>]()
            for i in part { for name in list[i].inner.split(separator:"/") { homes[name,default:[]].insert(list[i].member) } }
            for i in part { list[i].group = group+"|"+list[i].inner.split(separator:"/").filter { homes[$0]!.count > 1 }.joined(separator:"/") }
        }
        return list
    }
    private static let kinds: Set<String> = ["debug","release","profile","staging","production","nightly","beta","arm64","x86_64","intel","universal"]

    private func build(_ path: String) -> Build? {
        var st = stat(), exe = stat()
        guard lstat(path,&st) == 0 else { return nil }
        let form = NameForm.text((path as NSString).lastPathComponent), born = st.st_birthtimespec.tv_sec
        if st.st_mode & S_IFMT == S_IFDIR {
            guard let info = BundleFacts.read(path) else { return nil }
            let deep = lstat(path+"/Contents",&exe) == 0
            guard lstat(path+(deep ? "/Contents/MacOS/":"/")+info.executable,&exe) == 0, exe.st_mode & S_IFMT == S_IFREG else { return nil }
            return Build(path:path,archive:false,product:info.id,group:["app",info.id,form].joined(separator:"|"),
                         mark:"\(exe.st_size)/\(exe.st_mtimespec.tv_sec).\(exe.st_mtimespec.tv_nsec)",born:born,modified:exe.st_mtimespec.tv_sec,version:info.version)
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_size >= mib, let zip = archive(path) else { return nil }
        let tops = Set(zip.items.compactMap { $0.path.split(separator:"/").first.map(String.init) }.filter { $0 != "__MACOSX" })
        guard tops.count == 1, let top = tops.first, top.lowercased().hasSuffix(".app"),
              let plist = zip.items.first(where:{ $0.path == top+"/Contents/Info.plist" }).flatMap({ zip.data($0) }),
              let dict = (try? PropertyListSerialization.propertyList(from:plist,options:[],format:nil)) as? [String:Any],
              let id = dict["CFBundleIdentifier"] as? String else { return nil }
        return Build(path:path,archive:true,product:id,group:["zip",id,form,NameForm.text(top)].joined(separator:"|"),
                     mark:"\(st.st_size)/\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)",born:born,modified:st.st_mtimespec.tv_sec,
                     version:BundleFacts.version(dict))
    }
    private func archive(_ path: String) -> StackArchive? {
        if let hit = archives[path] { return hit }
        let zip = StackArchive(path)
        // Every open archive holds a descriptor.
        if archives.count > 200 { archives.removeAll() }
        archives[path] = zip
        return zip
    }

    /// The newest by arrival and the newest by build date. A copied old build must not push out a new one.
    /// A broken build stays without counting. Otherwise the last one that works could go.
    private func newest(_ list: [Build],_ keep: Int) -> [Build] {
        let works = list.contains(where:sound)
        func top(_ date: (Build) -> Int) -> [Build] {
            var result = [Build](), count = 0
            for b in list.sorted(by:{ (date($0),$0.path) > (date($1),$1.path) }) {
                if count >= keep || cancelled() { break }
                if result.contains(where:{ identical($0,b) }) { continue }
                result.append(b)
                if !works || sound(b) { count += 1 }
            }
            return result
        }
        var seen = Set<String>()
        return (top(\.born)+top(\.modified)).filter { seen.insert($0.path).inserted }.sorted { ($0.modified,$0.path) > ($1.modified,$1.path) }
    }
    /// The newest of every name form stay. A form that is too rare to be a series stays as a whole.
    private static func leftover(_ list: [Stack.Member],_ keep: Int) -> (going: [Stack.Member],staying: [Stack.Member]) {
        var going = [Stack.Member](), staying = [Stack.Member]()
        for same in Dictionary(grouping:list,by:{ NameForm.text(($0.path as NSString).lastPathComponent) }).values {
            guard same.count >= 3 else { continue }
            let sorted = same.sorted { ($0.changed,$0.path) > ($1.changed,$1.path) }
            staying += sorted.prefix(keep); going += sorted.dropFirst(keep)
        }
        return (going.sorted { $0.path < $1.path },staying)
    }
    /// A sandboxed program works inside its own container, even while it holds no file open.
    private static func running(_ place: String,_ activity: Activity?) -> Bool {
        guard let home = container(place) else { return false }
        guard let activity, activity.processListRead else { return true }
        return activity.processes.contains { $0.cwd.map { isUnder(readablePath($0),home) } == true }
    }

    /// A link such as "latest", an alias, a start job or a note names a package that is still in use.
    private static func pointers(_ place: String,_ members: [Stack.Member]) -> [String] {
        let home = StackGate.home, own = Set(members.map(\.path)), root = members.first.flatMap { ProjectRoot($0.path)?.path }
        // From the stack up to its project. Without a project up to the home folder.
        var above = [String](), up = place.isEmpty ? "":(place as NSString).deletingLastPathComponent
        while up.count > 1, isUnder(up,home), up != home, above.count < 8 {
            above.append(up)
            if up == root { break }
            up = (up as NSString).deletingLastPathComponent
        }
        if above.isEmpty, !place.isEmpty { above = [(place as NSString).deletingLastPathComponent] }
        // Builds of one product lie in several places.
        let beside = Set(members.prefix(2000).map { ($0.path as NSString).deletingLastPathComponent }).subtracting([place]).sorted().prefix(200)
        let near = ([place]+above).filter { !$0.isEmpty }+(place.isEmpty ? Array(beside):[])
        func deeper(_ folder: String) -> [String] {
            var list = [String]()
            for item in names(folder).prefix(5000) where item.type == DT_DIR && list.count < 100 {
                let path = folder+"/"+item.name
                if ![".git","node_modules",".build","DerivedData"].contains(item.name), !own.contains(path), !isUnder(place,path) { list.append(path) }
            }
            return list
        }
        var inner = [(base: String,folder: String)]()
        for r in [place,root ?? ""] where !r.isEmpty { for f in deeper(r) { inner.append((r,f)) } }
        // Where editors and helpers keep their settings, on every level above.
        for r in above where r != root { for name in [".vscode",".idea",".zed",".cursor",".claude",".codex","scripts","tools","bin"] { inner.append((r,r+"/"+name)) } }

        func links(_ folder: String) -> [String] {
            names(folder).compactMap { item in
                let path = folder+"/"+item.name
                if item.type == DT_LNK {
                    // The real path, through every further link. A link into nothing uses nothing.
                    guard let real = realpath(path,nil) else { return nil }
                    defer { Darwin.free(real) }
                    return folded(String(cString:real))
                }
                guard item.type == DT_REG, StackBytes.head(path) == Array("book".utf8)+[0,0,0,0]+Array("mark".utf8)+[0,0,0,0] else { return nil }
                return (try? URL(resolvingAliasFileAt:URL(fileURLWithPath:path),options:[.withoutUI,.withoutMounting])).map { folded(Archive.physical($0)) }
            }
        }
        let common = [home,home+"/Desktop",home+"/Applications",home+"/bin",home+"/.local/bin","/Applications","/usr/local/bin"]
        let folders = members.count <= 2000 ? members.filter(\.folder).map(\.path):[]
        var result = Set<String>()
        for list in [near,inner.map(\.folder),common,folders] { for folder in list { result.formUnion(links(folder)) } }

        // Scripts, notes and settings. A list that names most of the packages is a record, not a use.
        let packages = members.map { m in (path:m.path,whole:Self.short(plain(readablePath(m.path))),last:plain((m.path as NSString).lastPathComponent),
                                             parent:plain(((m.path as NSString).deletingLastPathComponent as NSString).lastPathComponent),needs:Self.words(plain((m.path as NSString).lastPathComponent))) }
        let start = Self.short(plain(readablePath(home)))+"/"
        func read(_ path: String,_ base: String?,_ folder: String = "") {
            var st = stat()
            guard lstat(path,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0 else { return }
            // Only a tool writes a report of this size, and it writes down everything. A script counts at any size.
            let record = Self.reports((path as NSString).lastPathComponent) && base != nil
            if st.st_size > 4*mib {
                if !record { result.formUnion(Self.rough(path,st.st_size,packages.map { ($0.path,$0.last) }).map(folded)) }
                return
            }
            guard let raw = text(path) else { return }
            var text = plain(raw)
            text = Self.short(text)
            for (a,b) in [("$home/",start),("${home}/",start),("~/",start)] where text.contains(a) {
                text = text.replacingOccurrences(of:a,with:b)
            }
            let words = Self.words(text), below = base.map { Self.short(plain(readablePath($0))).count+1 }
            func says(_ name: String,_ check: (Range<String.Index>) -> Bool = { _ in true }) -> Bool {
                Self.words(name).isSubset(of:words) && mentions(text,name,check)
            }
            func placed(_ hit: Range<String.Index>) -> Bool {
                hit.lowerBound > text.startIndex && text[text.index(before:hit.lowerBound)] == "/" || hit.upperBound < text.endIndex && text[hit.upperBound] == "/"
            }
            let named = packages.filter { m in
                // Every way to name a package ends with its own name.
                guard m.needs.isSubset(of:words), !isUnder(path,m.path) else { return false }
                if says(m.whole) { return true }
                guard let base, let below, isUnder(m.path,base) else { return false }
                // Beside the packages their plain name is enough. Elsewhere "cache" or "final" are only words.
                let own = String(m.whole.dropFirst(below)), clear = m.last.contains(where:\.isNumber) && m.last.count >= 4
                if says(own,{ folder == place || clear || own.contains("/") || placed($0) }) { return true }
                return clear && own != m.last && says(m.last) { hit in
                    // "other/lauf-1" is somebody else's run. "$OUT/lauf-1" or "../lauf-1" may be this one.
                    guard hit.lowerBound > text.startIndex, text[text.index(before:hit.lowerBound)] == "/" else { return true }
                    let before = text[..<text.index(before:hit.lowerBound)], part = String(before.suffix(while:{ !$0.isWhitespace && !"/\"'`=:,;(".contains($0) }))
                    return ["",".",".."].contains(part) || part.contains(where:{ "$})".contains($0) }) || part == m.parent
                }
            }
            if !record || named.count <= max(5,members.count/2) { result.formUnion(named.map { folded($0.path) }) }
        }
        for (base,folder) in near.map({ (base:$0,folder:$0) })+inner {
            // Thousands of reports are records. Every script is looked at, wherever it stands in the list.
            var records = 0
            for item in Self.names(folder) where item.type == DT_REG && uses(item.name) {
                if Self.reports(item.name) { records += 1; if records > 5000 { continue } }
                if BackgroundReads.preview?.cancelled() == true { return members.map { folded($0.path) } }
                autoreleasepool { read(folder+"/"+item.name,base,folder) }
            }
        }
        // A script inside one package may work with another one. The report of a run only tells what happened.
        for folder in place.isEmpty ? []:folders {
            for item in Self.names(folder) where item.type == DT_REG && uses(item.name) && !Self.reports(item.name) { read(folder+"/"+item.name,place,folder) }
        }
        for item in Self.names(home+"/Library/LaunchAgents") where item.type == DT_REG { read(home+"/Library/LaunchAgents/"+item.name,nil) }
        read(home+"/Library/Preferences/com.apple.dock.plist",nil)
        return Array(result)
    }
    /// A reference to the package holds every build inside it. One to the whole place says nothing about a single package.
    private static func used(_ path: String,_ links: [String],_ stack: Stack) -> Bool {
        let own = folded(path)
        let top = stack.sign == .product ? (((own as NSString).deletingLastPathComponent) as NSString).deletingLastPathComponent:folded(stack.place)
        return links.contains { isUnder($0,own) || $0 != top && isUnder($0,top) && isUnder(own,$0) }
    }
    /// Builds of one product lie anywhere. Only their own folder speaks for them.
    private static func edge(_ stack: Stack,_ path: String) -> String { stack.sign == .product ? (path as NSString).deletingLastPathComponent:stack.place }
    /// Builds with a note beside them that no other build has. Reports of a tool come back in every run, a person writes once.
    private static func noted(_ builds: [String]) -> Set<String> {
        func notes(_ folder: String) -> Set<String> {
            Set(names(folder).filter { $0.type == DT_REG && ["txt","md","markdown","rtf","pages","doc","docx","webloc"].contains(($0.name as NSString).pathExtension.lowercased()) }
                .map { NameForm.text($0.name.lowercased()) })
        }
        let folders = Set(builds.map { ($0 as NSString).deletingLastPathComponent })
        guard folders.count > 1 else { return [] }
        var found = [String:Set<String>](), count = [String:Int]()
        for f in folders { found[f] = notes(f); for n in found[f]! { count[n,default:0] += 1 } }
        return Set(builds.filter { found[($0 as NSString).deletingLastPathComponent]!.contains { count[$0] == 1 } })
    }
    /// A long script or a packed program in text form. Any mention of a name holds the package, however it is meant.
    /// What is too long even for that could name every one of them.
    private static func rough(_ path: String,_ size: Int64,_ packages: [(path: String,name: String)]) -> [String] {
        if StackBytes.head(path,4096).contains(0) { return [] }
        guard size <= 64*mib, var bytes = StackBytes.data(path,64*mib) else { return packages.map(\.path) }
        bytes.withUnsafeMutableBytes { raw in for i in raw.indices where raw[i] > 64 && raw[i] < 91 { raw[i] += 32 } }
        return bytes.withUnsafeBytes { all in
            packages.filter { p in
                var name = Array(p.name.utf8)
                // A mask in front of a blank or a sign for a letter may split the name. Its longest plain part is enough.
                name = name.split(whereSeparator:{ !(($0 > 47 && $0 < 58) || ($0 > 96 && $0 < 123) || [45,46,95].contains($0)) }).max { $0.count < $1.count }.map(Array.init) ?? name
                return memmem(all.baseAddress!,all.count,name,name.count) != nil
            }.map(\.path)
        }
    }
    private static func reports(_ name: String) -> Bool {
        ["","json","jsonc","md","markdown","txt","rst","html","htm","plist","webloc","url"].contains((name.lowercased() as NSString).pathExtension) &&
            !["makefile","justfile","dockerfile","procfile","rakefile"].contains(name.lowercased())
    }
    private static func uses(_ name: String) -> Bool {
        let lower = name.lowercased(), ext = (lower as NSString).pathExtension
        return ["makefile","justfile","dockerfile","procfile","rakefile"].contains(lower) ||
            ["","sh","bash","zsh","fish","command","py","js","mjs","cjs","ts","rb","pl","swift","lua","gd","cfg","ini","conf","toml","yml","yaml","json","jsonc",
             "plist","xcconfig","mk","env","applescript","code-workspace","md","markdown","txt","rst","html","htm","webloc","url"].contains(ext)
    }
    private static func text(_ path: String) -> String? {
        guard let data = StackBytes.data(path) else { return nil }
        if data.starts(with:Array("bplist".utf8)) {
            func strings(_ any: Any) -> [String] {
                if let s = any as? String { return [s] }
                if let list = any as? [Any] { return list.flatMap(strings) }
                if let dict = any as? [String:Any] { return dict.values.flatMap(strings) }
                return []
            }
            return (try? PropertyListSerialization.propertyList(from:data,options:[],format:nil)).map { strings($0).joined(separator:"\n") }
        }
        return data.contains(0) ? nil:String(decoding:data,as:UTF8.self)
    }
    /// macOS ignores case in names, scripts mask spaces, pages and property lists encode them.
    private static func plain(_ text: String) -> String {
        var t = text
        if t.contains("%") {
            // Only complete pairs of digits. A lone sign stays what it is.
            let raw = Array(t.utf8)
            var open = [UInt8](), i = 0
            open.reserveCapacity(raw.count)
            func digit(_ at: Int) -> UInt8? { at < raw.count ? Character(UnicodeScalar(raw[at])).hexDigitValue.map(UInt8.init):nil }
            while i < raw.count {
                if raw[i] == 37, let a = digit(i+1), let b = digit(i+2), a<<4 | b != 0 { open.append(a<<4 | b); i += 3 } else { open.append(raw[i]); i += 1 }
            }
            t = String(decoding:open,as:UTF8.self)
        }
        t = t.lowercased().precomposedStringWithCanonicalMapping
        for (a,b) in [("\\ "," "),("\\/","/"),("&amp;","&")] where t.contains(a) { t = t.replacingOccurrences(of:a,with:b) }
        return t
    }
    /// Two spellings of the same system folders.
    private static func short(_ text: String) -> String {
        guard text.contains("/private/") else { return text }
        return text.replacingOccurrences(of:"/private/var/",with:"/var/").replacingOccurrences(of:"/private/tmp/",with:"/tmp/")
    }
    private static func edge(_ c: Character) -> Bool { !(c.isLetter || c.isNumber || c == "_" || c == "-") }
    private static func words(_ text: String) -> Set<Substring> { Set(text.split(whereSeparator:edge)) }
    /// The name as a whole word, so "lauf-1" does not match "lauf-12".
    private static func mentions(_ text: String,_ name: String,_ check: (Range<String.Index>) -> Bool = { _ in true }) -> Bool {
        guard !name.isEmpty else { return false }
        var from = text.startIndex
        while let hit = text.range(of:name,options:.literal,range:from..<text.endIndex) {
            if (name.hasPrefix("/") || hit.lowerBound == text.startIndex || edge(text[text.index(before:hit.lowerBound)])) &&
                (hit.upperBound == text.endIndex || edge(text[hit.upperBound])), check(hit) { return true }
            from = text.index(after:hit.lowerBound)
        }
        return false
    }

    // MARK: Content

    private func sealed(_ path: String,removable: Bool = true) -> StackSeal? {
        let key = (removable ? "":"w:")+path
        if let hit = seals[key] { return hit }
        if failures[key] != nil { return nil }
        do {
            let seal = try autoreleasepool { try StackSeal.read(path,removable:removable,cancelled:cancelled) }
            seals[key] = seal
            return seal
        } catch { failures[key] = (error as? AgentError)?.code ?? "unreadable"; return nil }
    }

    private func content(_ path: String) -> Content? {
        if let hit = contents[path] { return hit }
        guard let seal = sealed(path,removable:false) else { return nil }
        var names = [String](), folders = Set<String>(), links = Set<String>(), files = [String:Int64]()
        names.reserveCapacity(seal.entries.count)
        for e in seal.entries {
            let up = e.parent < 0 ? nil:names[Int(e.parent)]
            let name = up.map { $0.isEmpty ? e.name:$0+"/"+e.name } ?? ""
            names.append(name)
            guard !name.isEmpty else { continue }
            if e.folder { folders.insert(name) } else if e.regular { files[name] = e.size } else { links.insert(name) }
        }
        let result = Content(folders:folders,links:links,files:files)
        contents[path] = result
        return result
    }
    /// Build tools put a checksum into file names. Everything else has to match literally.
    private static func form(_ path: String) -> String { path.split(separator:"/").map { NameForm.text(String($0)) }.joined(separator:"/") }

    private func facts(_ path: String) -> Facts? {
        guard let seal = sealed(path,removable:false) else { return nil }
        Self.lock.lock()
        let hit = Self.facts[seal.seal]
        Self.lock.unlock()
        if let hit { return hit }
        var code: SecStaticCode?, info: CFDictionary?
        var facts = Facts(valid:false,released:Self.published(path),code:nil)
        if SecStaticCodeCreateWithPath(URL(fileURLWithPath:path) as CFURL,[],&code) == errSecSuccess, let code {
            let whole = SecCSFlags(rawValue:kSecCSStrictValidate|kSecCSCheckNestedCode|kSecCSCheckAllArchitectures)
            let valid = SecStaticCodeCheckValidity(code,whole,nil) == errSecSuccess
            SecCodeCopySigningInformation(code,SecCSFlags(rawValue:kSecCSSigningInformation),&info)
            let d = info as? [String:Any] ?? [:]
            let signer = (d[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? ""
            let shipped = ["Developer ID","Apple Distribution","3rd Party Mac Developer","Apple Mac OS Application Signing","Software Signing"].contains(where:signer.hasPrefix)
            facts = Facts(valid:valid,released:facts.released || shipped,code:d[kSecCodeInfoUnique as String] as? Data)
        }
        Self.lock.lock()
        if Self.facts.count > 20_000 { Self.facts.removeAll() }
        Self.facts[seal.seal] = facts
        Self.lock.unlock()
        return facts
    }
    private static func published(_ path: String) -> Bool {
        var st = stat()
        // The notary ticket or a store receipt.
        return lstat(path+"/Contents/CodeResources",&st) == 0 && st.st_mode & S_IFMT == S_IFREG || lstat(path+"/Contents/_MASReceipt",&st) == 0
    }

    // MARK: Proofs

    private func proof(_ old: Build,_ keepers: [Build],_ unique: inout [String]) -> (StackProof,String?)? {
        guard !old.archive || archive(old.path) != nil else { return nil }
        if !old.archive, facts(old.path)?.released != false { return nil }
        guard let marks = marks(old) else { return nil }
        for new in keepers where equal(old,new) { return (.copy,new.path) }
        var single = [String]()
        for new in keepers {
            var missing = [String]()
            if replaced(old,new,&missing) { return (.superseded,new.path) }
            if single.isEmpty || missing.count < single.count { single = missing }
        }
        if !old.archive {
            let parent = (old.path as NSString).deletingLastPathComponent
            for item in Self.names(parent) where item.type == DT_REG && item.name.lowercased().hasSuffix(".zip") {
                if packed(old,parent+"/"+item.name) { return (.archived,parent+"/"+item.name) }
            }
        }
        unique += single.isEmpty ? marks.keys.sorted().prefix(5).map { $0.isEmpty ? old.path:old.path+"/"+$0 }:single
        return nil
    }

    /// A build that would still start: the seal of an app, or every checksum of an archive and of the app inside.
    private func sound(_ b: Build) -> Bool {
        if !b.archive { return facts(b.path)?.valid == true }
        guard let seal = sealed(b.path,removable:false) else { return false }
        if let hit = intact[seal.seal] { return hit }
        let result = whole(b.path)
        intact[seal.seal] = result
        return result
    }
    /// Every bundle inside keeps what its signature lists, every program is the one that was signed, and every entry unpacks.
    private func whole(_ path: String) -> Bool {
        guard let zip = archive(path) else { return false }
        let items = Dictionary(zip.items.map { ($0.path,$0) },uniquingKeysWith:{ a,_ in a }), mark = "/_CodeSignature/CodeResources"
        guard let top = zip.items.first(where:{ !$0.path.hasPrefix("__MACOSX") })?.path.split(separator:"/").first.map(String.init),
              items[top+"/Contents"+mark] != nil else { return false }
        var checked = Set<String>()
        for name in items.keys.sorted() where name.hasSuffix(mark) && !name.hasPrefix("__MACOSX/") {
            let base = String(name.dropLast(mark.count))
            guard let list = zip.data(items[name]!), let rules = (try? PropertyListSerialization.propertyList(from:list,options:[],format:nil)) as? [String:Any],
                  let files = rules["files2"] as? [String:Any],
                  let info = [base+"/Info.plist",base+"/Resources/Info.plist"].lazy.compactMap({ items[$0] }).first.flatMap({ zip.data($0) }),
                  let dict = (try? PropertyListSerialization.propertyList(from:info,options:[],format:nil)) as? [String:Any],
                  let exe = dict["CFBundleExecutable"] as? String,
                  let program = [base+"/MacOS/"+exe,base+"/"+exe].lazy.compactMap({ items[$0] }).first(where:{ !$0.link && !$0.folder }),
                  let code = zip.data(program,limit:Self.largest), StackSignature.holds(code,info:info,resources:list) else { return false }
            checked.insert(program.path)
            for (name,entry) in files {
                guard let fields = entry as? [String:Any], fields["optional"] as? Bool != true else { continue }
                if let target = fields["symlink"] as? String {
                    guard let item = items[base+"/"+name], item.link, zip.data(item) == Data(target.utf8) else { return false }
                }
                guard let sum = fields["hash2"] as? Data else { continue }
                guard !cancelled(), let item = items[base+"/"+name], zip.hash(item) == sum else { return false }
            }
        }
        return zip.items.allSatisfy { item in
            if item.folder || checked.contains(item.path) { return true }
            var first = true, code: Data?
            guard !cancelled(), zip.stream(item,{ part in
                if first {
                    first = false
                    if !item.link, let kinds = Self.code(Array(part.prefix(4096))), Self.programs(kinds) { code = Data() }
                }
                if item.size <= Self.largest { code?.append(contentsOf:part) }
                return true
            }) else { return false }
            return code.map { item.size <= Self.largest && StackSignature.holds($0) } ?? true
        }
    }
    /// A program in an archive is read as a whole.
    private static let largest = 1<<28

    /// Marks of a person or a tool, by relative path. "" is the build itself. nil if they cannot be read.
    private func marks(_ b: Build) -> [String:[String:Data]]? {
        if let hit = attributes[b.path], hit.seal == sealed(b.path,removable:false)?.seal { return hit.marks }
        guard let seal = sealed(b.path,removable:false), let own = StackAttributes.read(b.path) else { return nil }
        var result = own.isEmpty ? [:]:["":own]
        if !b.archive {
            guard let x = content(b.path) else { return nil }
            for name in x.folders.union(x.files.keys) {
                guard let list = StackAttributes.read(b.path+"/"+name) else { return nil }
                if !list.isEmpty { result[name] = list }
            }
        }
        attributes[b.path] = (seal.seal,result)
        return result
    }
    /// Documents, recordings and marks inside a leftover. A temporary place proves nothing about them.
    private func personal(_ path: String) -> [String] {
        guard let x = content(path) else { return [path] }
        func marked(_ p: String) -> Bool { StackAttributes.read(p).map { !$0.isEmpty } ?? true }
        var st = stat()
        let single = lstat(path,&st) == 0 && st.st_mode & S_IFMT == S_IFREG
        var result = single && !Self.generated(path,Int64(st.st_size)) || marked(path) ? [path]:[]
        for name in x.files.keys.sorted() {
            let file = path+"/"+name
            if !Self.generated(file,x.files[name] ?? 1) || marked(file) { result.append(file) }
        }
        return result
    }

    /// What a program wrote for itself, recognised by its content. A name proves nothing: a log can be a protocol
    /// of a person, and an unknown format may hold the only copy of something. Both stay.
    private static func generated(_ path: String,_ size: Int64) -> Bool {
        if size == 0 { return true }
        let head = StackBytes.head(path,4096)
        if authored(path) || head.isEmpty { return false }
        if code(head) != nil { return true }
        // Modules and headers that a compiler keeps ready for itself.
        let compiled: [[UInt8]] = [Array("CPCH".utf8),[0xe2,0x9c,0xa8,0x0e],[0xe2,0x9c,0xa8,0x07],[0xe2,0x9c,0xa8,0x05]]
        if compiled.contains(where:{ head.starts(with:$0) }) { return true }
        // The number of a process and nothing else.
        return ["pid","lock"].contains((path as NSString).pathExtension.lowercased()) && size <= 16 && head.allSatisfy { (48...57).contains($0) || [10,13,32].contains($0) }
    }

    /// Something a person writes or records. A different version of it never counts as replaced.
    static let authored: Set<String> = personalExtensions.union(["md","markdown","txt","rtf","rtfd","pdf","csv","tsv","doc","xls","ppt",
                                                                       "odt","ods","odp","tex","ipynb","sqlite","sqlite3","db","blend","fig","sketch"])
    private static func authored(_ path: String) -> Bool { authored.contains((path as NSString).pathExtension.lowercased()) }
    /// Written by a compiler, recognised by its first bytes: what it is and for which processors. Packed pictures,
    /// levels or data are no code, even if a tool packed them.
    static func code(_ head: [UInt8]) -> Set<String>? {
        func number(_ at: Int,_ big: Bool) -> UInt32? {
            guard at+4 <= head.count else { return nil }
            let four = head[at..<at+4]
            return (big ? Array(four):four.reversed()).reduce(0) { $0<<8 | UInt32($1) }
        }
        if [0xfeedfacf,0xfeedface].contains(number(0,false)), let cpu = number(4,false), let sub = number(8,false) {
            return ["\(cpu)/\(sub & 0xffffff)"]
        }
        if let magic = number(0,true), [0xcafebabe,0xcafebabf].contains(magic), let n = number(4,true), n > 0, n < 20 {
            let step = magic == 0xcafebabe ? 20:32
            let parts = (0..<Int(n)).compactMap { i in number(8+i*step,true).flatMap { cpu in number(12+i*step,true).map { "\(cpu)/\($0 & 0xffffff)" } } }
            return parts.count == Int(n) ? Set(parts):nil
        }
        for (name,magic) in [("metal","MTLB"),("nib","NIBArchive"),("library","!<arch>\n")] where head.starts(with:Array(magic.utf8)) { return [name] }
        return nil
    }
    private static func programs(_ kinds: Set<String>) -> Bool { kinds.contains { $0.contains("/") } }
    /// Info.plist or the list of the signature, but only where macOS itself looks for them.
    private enum Part { case settings, signature }
    private static func part(_ path: String) -> Part? {
        let result: Part
        var p = path.split(separator:"/").map(String.init)
        if p.last == "Info.plist" { result = .settings; p.removeLast() }
        else if p.suffix(2) == ["_CodeSignature","CodeResources"] { result = .signature; p.removeLast(2) }
        else { return nil }
        if p.last == "Contents" { p.removeLast() }
        else {
            if p.last == "Resources", p.count >= 4, p[p.count-3] == "Versions" { p.removeLast() }
            if p.count >= 3, p[p.count-2] == "Versions" { p.removeLast(2) }
        }
        guard let last = p.last else { return result }
        return ["app","framework","xpc","appex","bundle","plugin"].contains((last as NSString).pathExtension.lowercased()) ? result:nil
    }
    /// The same settings, apart from what counts versions and builds.
    private static func settings(_ old: Data?,_ new: Data?) -> Bool {
        func read(_ d: Data?) -> [String:Any]? {
            guard let d, let all = (try? PropertyListSerialization.propertyList(from:d,options:[],format:nil)) as? [String:Any] else { return nil }
            return all.filter { key,_ in
                let k = key.lowercased()
                return !(["cfbundleversion","cfbundleshortversionstring","cfbundlegetinfostring","buildmachineosbuild","nshumanreadablecopyright"].contains(k) || key.hasPrefix("DT") ||
                    ["commit","revision","timestamp","builddate","buildnumber","buildtime","githash"].contains(where:k.contains))
            }
        }
        guard let a = read(old), let b = read(new) else { return false }
        return NSDictionary(dictionary:a).isEqual(to:b)
    }

    /// The same down to the marks a person left.
    private func equal(_ a: Build,_ b: Build) -> Bool {
        guard a.group == b.group, identical(a,b), let m = marks(a) else { return false }
        return m == marks(b)
    }
    /// The same content. Two of these are one version, whatever their dates and names say.
    private func identical(_ a: Build,_ b: Build) -> Bool {
        a.archive == b.archive && remembered("=",a,b) { _ in matching(a,b) }.holds
    }
    private func remembered(_ kind: String,_ a: Build,_ b: Build,_ look: (inout [String]) -> Bool) -> (holds: Bool,missing: [String]) {
        let key = [kind,a.path,a.mark,b.path,b.mark].joined(separator:"\0")
        if let hit = pairs?[key] { return hit }
        var missing = [String]()
        let result = (holds:look(&missing),missing:missing)
        if !cancelled() { pairs?[key] = result }
        return result
    }
    private func matching(_ a: Build,_ b: Build) -> Bool {
        if a.archive { return StackBytes.same(a.path,b.path) }
        guard let x = content(a.path), let y = content(b.path), x.files == y.files, x.folders == y.folders, x.links == y.links,
              x.links.allSatisfy({ Self.target(a.path+"/"+$0) == Self.target(b.path+"/"+$0) }),
              x.files.keys.allSatisfy({ Self.rights(a.path+"/"+$0) == Self.rights(b.path+"/"+$0) }) else { return false }
        if let f = facts(a.path), let g = facts(b.path), f.valid, g.valid, let c = f.code, c == g.code { return true }
        return x.files.keys.allSatisfy { !cancelled() && StackBytes.same(a.path+"/"+$0,b.path+"/"+$0) }
    }
    /// Read and run. The right to write says nothing about what a build can do.
    private static func rights(_ path: String) -> UInt16 {
        var st = stat()
        return lstat(path,&st) == 0 ? st.st_mode & 0o555:0
    }
    private static func target(_ path: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath:path) }

    /// An older build whose every file lives on in a newer one that still works. Only compiled code may differ.
    /// Pictures, scripts, tables or a note have to be the same byte by byte, in the same place.
    private func replaced(_ old: Build,_ new: Build,_ missing: inout [String]) -> Bool {
        let result = remembered("<",old,new) { compare(old,new,&$0) }
        missing += result.missing
        return result.holds
    }
    private func compare(_ old: Build,_ new: Build,_ missing: inout [String]) -> Bool {
        guard old.base == new.base, sound(new), !new.version.lexicographicallyPrecedes(old.version),
              let own = marks(old), let other = marks(new) else { return false }
        let before = missing.count
        for (path,list) in own where other[path] != list { if missing.count < before+20 { missing.append(path.isEmpty ? old.path:old.path+"/"+path) } }
        if old.archive {
            let rest = replacedArchive(old,new,&missing)
            return rest && missing.count == before
        }
        guard let x = content(old.path), let y = content(new.path), let f = facts(old.path), !f.released else { return false }
        func alone(_ path: String) { if missing.count < before+20 { missing.append(old.path+"/"+path) } }
        for path in x.links where !y.links.contains(path) || Self.target(old.path+"/"+path) != Self.target(new.path+"/"+path) { alone(path) }
        for path in x.files.keys.sorted() {
            let here = old.path+"/"+path, there = new.path+"/"+path
            let need = Self.rights(here)
            guard !cancelled(), y.files[path] != nil, Self.rights(there) & need == need else { alone(path); continue }
            if StackBytes.same(here,there) { continue }
            if let part = Self.part(path) {
                if part == .signature || Self.settings(StackBytes.data(here),StackBytes.data(there)) { continue }
            } else if !Self.authored(path), let a = Self.code(StackBytes.head(here,4096)), let b = Self.code(StackBytes.head(there,4096)), a.isSubset(of:b),
                      Self.programs(a) == false || StackRights.covers(StackRights.file(there),StackRights.file(here)) { continue }
            alone(path)
        }
        return missing.count == before
    }

    private func replacedArchive(_ old: Build,_ new: Build,_ missing: inout [String]) -> Bool {
        guard let a = archive(old.path), let b = archive(new.path) else { return false }
        let before = missing.count, there = Dictionary(b.items.map { ($0.path,$0) },uniquingKeysWith:{ x,_ in x })
        func head(_ zip: StackArchive,_ item: StackArchive.Item) -> [UInt8] {
            var bytes = [UInt8]()
            _ = zip.stream(item) { bytes += $0.prefix(4096-bytes.count); return bytes.count < 4096 }
            return bytes
        }
        for item in a.items {
            // Files that only carry marks. Without a mark of a person they mean nothing.
            if item.path == "__MACOSX" || item.folder && item.path.hasPrefix("__MACOSX/") { continue }
            if (item.path as NSString).lastPathComponent.hasPrefix("._"), !item.folder, !item.link, a.data(item).map(StackAttributes.empty) == true { continue }
            guard let other = there[item.path], other.mode & S_IFMT == item.mode & S_IFMT else {
                if item.folder { continue }
                if missing.count < before+20 { missing.append(old.path+" › "+item.path) }
                continue
            }
            if item.folder { continue }
            let need = item.mode & 0o555
            if item.link || other.mode & need == need {
                if item.size == other.size, item.crc == other.crc, let sum = a.hash(item), sum == b.hash(other) { continue }
                if let part = Self.part(item.path) {
                    if part == .signature || Self.settings(a.data(item),b.data(other)) { continue }
                } else if !item.link, !Self.authored(item.path), let x = Self.code(head(a,item)), let y = Self.code(head(b,other)), x.isSubset(of:y),
                          Self.programs(x) == false || StackRights.covers(StackRights.data(b.data(other,limit:1<<28)),StackRights.data(a.data(item,limit:1<<28))) { continue }
            }
            if missing.count < before+20 { missing.append(old.path+" › "+item.path) }
        }
        return missing.count == before
    }

    /// The archive beside a build holds all of it, byte by byte and with every right, and nothing in it is damaged.
    private func packed(_ app: Build,_ path: String) -> Bool {
        guard let zip = archive(path), let x = content(app.path), marks(app)?.isEmpty == true else { return false }
        let top = (app.path as NSString).lastPathComponent
        let items = Dictionary(zip.items.filter { $0.path == top || $0.path.hasPrefix(top+"/") }.map { (String($0.path.dropFirst(top.count+1)),$0) },uniquingKeysWith:{ a,_ in a })
        func rights(_ name: String) -> UInt16? {
            var st = stat()
            return lstat(name.isEmpty ? app.path:app.path+"/"+name,&st) == 0 ? st.st_mode & 0o7777:nil
        }
        // A folder that the archive only knows from the names inside would come back with other rights.
        guard x.folders.union([""]).allSatisfy({ name in items[name].map { $0.folder && rights(name) == $0.mode & 0o7777 } ?? false }) else { return false }
        for name in x.links {
            guard let item = items[name], item.link, let data = zip.data(item), String(data:data,encoding:.utf8) == Self.target(app.path+"/"+name) else { return false }
        }
        for name in x.files.keys {
            guard !cancelled(), let item = items[name], !item.folder, !item.link, rights(name) == item.mode & 0o7777,
                  StackBytes.same(app.path+"/"+name,zip,item) else { return false }
        }
        let read = Set(x.files.keys.map { top+"/"+$0 })
        return zip.items.allSatisfy { item in item.folder || read.contains(item.path) || !cancelled() && zip.stream(item) { _ in true } }
    }

    /// Lower bound of one unit, for amounts that wait or stay.
    private func own(_ seal: StackSeal,_ root: String) -> Int64 {
        if let hit = sizes[seal.seal] { return hit }
        var sum: Int64 = 0, seen = Set<UInt64>(), names = [String]()
        for e in seal.entries {
            let path = e.parent < 0 ? root:names[Int(e.parent)]+"/"+e.name
            names.append(path)
            if e.regular, seen.insert(e.inode).inserted { sum += max(0,private_size(path)) }
        }
        sizes[seal.seal] = sum
        return sum
    }
}

private extension Substring {
    func suffix(while ok: (Character) -> Bool) -> Substring {
        var at = endIndex
        while at > startIndex, ok(self[index(before:at)]) { at = index(before:at) }
        return self[at...]
    }
}
