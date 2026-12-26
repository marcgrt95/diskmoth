import Foundation

/// Counters, dates and random codes become one mark, so "lauf-0412-a" and "lauf-0977-c" share a form.
enum NameForm {
    @inline(__always) private static func digit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    @inline(__always) private static func upper(_ c: UInt8) -> Bool { c >= 65 && c <= 90 }
    @inline(__always) private static func lower(_ c: UInt8) -> Bool { c >= 97 && c <= 122 }
    @inline(__always) private static func hex(_ c: UInt8) -> Bool { digit(c) || (c >= 97 && c <= 102) || (c >= 65 && c <= 70) }
    @inline(__always) private static func word(_ c: UInt8) -> Bool { digit(c) || upper(c) || lower(c) || c >= 128 }

    /// `lead` is called once, after the first plain word.
    @inline(__always)
    static func scan(_ s: UnsafeBufferPointer<UInt8>,_ put: (UInt8) -> Void,lead: () -> Void) {
        var end = s.count, i = 0
        // A short suffix names a type and stays. ".2" is a counter.
        var dot = s.count-1
        while dot > 0 && s.count-dot <= 7 && s[dot] != 46 { dot -= 1 }
        if dot > 0 && s[dot] == 46 && s.count-dot > 1, s[(dot+1)...].allSatisfy(word), !s[(dot+1)...].allSatisfy(digit) { end = dot }
        var any = false, mark = false, gap = false, led = false
        while i < end {
            guard word(s[i]) else { gap = true; i += 1; continue }
            var j = i
            if end-i >= 36, s[i+8] == 45, s[i+13] == 45, s[i+18] == 45, s[i+23] == 45,
               (i..<i+36).allSatisfy({ hex(s[$0]) || s[$0] == 45 }) { j = i+36 }
            else { while j < end && word(s[j]) { j += 1 } }
            let n = j-i
            var digits = 0, big = 0, small = 0, hexes = 0, turns = 0
            for k in i..<j {
                let c = s[k]
                if digit(c) { digits += 1 } else if upper(c) { big += 1 } else if lower(c) { small += 1 }
                if hex(c) { hexes += 1 }
                if k > i && (upper(c) != upper(s[k-1]) || digit(c) != digit(s[k-1])) { turns += 1 }
            }
            let code = n == 36 && hexes == 32 || digits == n || n >= 7 && hexes == n && digits > 0
                || n <= 5 && digits > 0 && n-digits <= 2
                || n >= 6 && digits > 0 && big > 0 && small > 0 && turns >= 3
                || n >= 10 && digits >= 2 && digits*5 >= n || n >= 16 && turns >= 5
            if code {
                if !mark { if any && gap { put(45) }; put(35) }
                mark = true
            } else {
                if any && gap { put(45) }
                mark = false
                var run = false
                for k in i..<j {
                    let c = s[k]
                    if digit(c) { if !run { put(35) }; run = true }
                    else { put(upper(c) ? c+32:c); run = false }
                }
                if !led && n >= 4 { led = true; lead() }
            }
            any = true; gap = false; i = j
        }
        for k in end..<s.count { put(upper(s[k]) ? s[k]+32:s[k]) }
    }

    static func hash(_ s: UnsafeBufferPointer<UInt8>) -> (form: UInt64,lead: UInt64) {
        var h: UInt64 = 0xcbf29ce484222325, first: UInt64 = 0
        scan(s,{ h = (h ^ UInt64($0)) &* 0x100000001b3 },lead:{ first = h })
        return (h,first)
    }
    static func hash(_ name: String) -> (form: UInt64,lead: UInt64) {
        var name = name
        return name.withUTF8(hash)
    }
    static func text(_ name: String) -> String {
        var bytes = [UInt8](), name = name
        name.withUTF8 { scan($0,{ bytes.append($0) },lead:{}) }
        return String(decoding:bytes,as:UTF8.self)
    }
}

/// Watches arrivals while the scan walks. It never opens a file and adds no second walk.
/// A pile is a folder that keeps receiving packages which live briefly and then rest.
final class StackCollector {
    struct Child {
        let name: String
        let bytes: Int64
        let files: Int
        let born, changed: Int
        let folder, repo: Bool
        let form, lead: UInt64
        let shape: [UInt64]
    }
    /// One open folder of the walk.
    struct Folder {
        var files = 0
        var born = 0, changed = 0
        var media: Int64 = 0
        var own = false, repo = false
        var shape = [UInt64]()
        var children = [Child]()
    }
    struct Pile: Codable {
        let path: String
        let members: [Stack.Member]
        let count: Int
        let bytes, restingBytes: Int64
        let restingCount: Int
        /// Only for piles longer than the stored list.
        var days: [Stack.Day]?
    }
    struct Bundle: Codable {
        let path: String
        let bytes: Int64
        let files: Int
        let born, changed: Int
    }
    struct Result: Codable {
        var piles = [Pile](), bundles = [Bundle](), stores = [Bundle]()
        var limited = false
    }

    static let least = 256*mib
    static let part = mib
    static let stored = 1000
    private(set) var result = Result()
    private let personal: Set<String>

    init(home: String) {
        personal = Set(["","/Desktop","/Documents","/Downloads","/Movies","/Music","/Pictures","/Public","/Library",
                        "/Library/Application Support","/Library/Containers","/Library/Group Containers","/Applications"].map { home+$0 }
            + ["/","/Users","/Applications","/private","/opt"])
    }

    static func media(_ name: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let dot = name.lastIndex(of:46), name.count-dot <= 14 else { return false }
        return personalExtensions.contains(String(decoding:name[(dot+1)...],as:UTF8.self).lowercased())
    }

    /// Called when a folder is complete. Returns what its parent needs to know about it.
    func close(_ folder: Folder,path: String,bytes: Int64) -> Child? {
        guard bytes >= Self.part else { return nil }
        let name = (path as NSString).lastPathComponent
        if name.hasSuffix(".app"), !path.dropLast(4).contains(".app/") {
            if result.bundles.count < 20_000 {
                result.bundles.append(.init(path:path,bytes:bytes,files:folder.files,born:folder.born,changed:folder.changed))
            } else { result.limited = true }
        } else if name == ".git", bytes >= Self.least {
            result.stores.append(.init(path:path,bytes:bytes,files:folder.files,born:folder.born,changed:folder.changed))
        }
        // The parts of a store look like arrivals of their own. They belong to the program as well.
        if Self.sharded(folder.children) { result.piles.removeAll { isUnder($0.path,path) } }
        if folder.own, folder.children.count >= 3, bytes >= Self.least, folder.media*2 < bytes, let pile = pile(folder.children,path) {
            if result.piles.count < 2_000 { result.piles.append(pile) } else { result.limited = true }
        }
        // A repository belongs to its folder. It is never one of the packages.
        if [".git",".hg",".svn",".jj"].contains(name) { return nil }
        let id = NameForm.hash(name)
        return Child(name:name,bytes:bytes,files:folder.files,born:folder.born,changed:folder.changed,folder:true,
                     repo:folder.repo,form:id.form,lead:id.lead,shape:folder.shape)
    }

    /// Folders named 00 to ff are the index of a program that sorts files by their checksum. Nobody but the program
    /// knows what is still needed. Plain numbers alone are ordinary counters.
    static func sharded(_ list: [Child]) -> Bool {
        let codes = list.filter { $0.folder && (1...2).contains($0.name.utf8.count) && $0.name.utf8.allSatisfy { c in
            c >= 48 && c <= 57 || c >= 97 && c <= 102 || c >= 65 && c <= 70 } }
        let letters = codes.filter { $0.name.contains { $0.isLetter } }.count
        return codes.count >= 8 && codes.count*4 >= list.count*3 && letters*4 >= codes.count
    }

    /// Unpacking or cloning creates everything at once. Only separate arrivals make a pile, and only what nobody
    /// touched since a later one came is at rest. Expects the oldest first.
    static func arrivals(_ list: [(born: Int,changed: Int,bytes: Int64)]) -> (bursts: Int,resting: Int,bytes: Int64) {
        var bursts = list.isEmpty ? 0:1, latest = Int.min, resting = 0, bytes: Int64 = 0
        for (a,b) in zip(list,list.dropFirst()) where b.born-a.born > 600 { bursts += 1 }
        for item in list.reversed() {
            if latest > item.changed { resting += 1; bytes += item.bytes }
            latest = max(latest,item.born)
        }
        return (bursts,resting,bytes)
    }

    private static let closed = [".app/",".framework/",".xcframework/",".bundle/",".photoslibrary/",".fcpbundle/","/node_modules/",
                                 "/site-packages/","/.git/","/.venv/",".xcarchive/",".docc/","/.Trash/","/MobileSync/"]

    private func pile(_ all: [Child],_ path: String) -> Pile? {
        let inner = path+"/"
        guard !personal.contains(path), !Self.closed.contains(where:inner.contains) else { return nil }
        guard !Self.sharded(all) else { return nil }
        let list = all.sorted { ($0.born,$0.name) < ($1.born,$1.name) }
        let come = Self.arrivals(list.map { ($0.born,$0.changed,$0.bytes) })
        guard come.bursts >= 3, let first = list.first else { return nil }
        let total = list.reduce(Int64(0)) { $0+$1.bytes }
        guard total >= Self.least, list.filter(\.repo).count*2 < list.count else { return nil }
        let span = max(1,(list.map(\.changed).max() ?? 0)-first.born)
        // Long-lived siblings are the working parts of one tool, not arrivals.
        let life = max(6*3600,min(3*86_400,span*15/100))
        guard list.filter({ $0.changed-$0.born <= life }).count*10 >= list.count*6, related(list) else { return nil }
        let resting = come.resting, restingBytes = come.bytes
        guard restingBytes >= Self.least else { return nil }
        let members = list.sorted { ($0.changed,$0.name) > ($1.changed,$1.name) }.prefix(Self.stored).map {
            Stack.Member(path:inner+$0.name,bytes:$0.bytes,files:$0.files,born:$0.born,changed:$0.changed,folder:$0.folder)
        }
        return Pile(path:path,members:members,count:list.count,bytes:total,restingBytes:restingBytes,restingCount:resting,
                    days:list.count > Self.stored ? StackIndex.days(list.map { ($0.born,$0.bytes) }):nil)
    }

    /// Members share a name form, a first word, or their inner structure.
    private func related(_ list: [Child]) -> Bool {
        func share(_ key: (Child) -> UInt64) -> Int {
            Dictionary(grouping:list.filter { key($0) != 0 },by:key).values.filter { $0.count >= 3 }.reduce(0) { $0+$1.count }
        }
        if share(\.form)*2 >= list.count || list.count >= 5 && share(\.lead)*2 >= list.count { return true }
        let folders = list.filter { $0.folder && !$0.shape.isEmpty }
        guard folders.count >= 5 else { return false }
        var seen = [UInt64:Int]()
        for f in folders { for s in f.shape { seen[s,default:0] += 1 } }
        let least = max(2,folders.count/5)
        let alike = folders.reduce(0.0) { sum,f in sum+Double(f.shape.filter { seen[$0]! >= least }.count)/Double(f.shape.count) }
        return alike*4 >= Double(folders.count)
    }
}
