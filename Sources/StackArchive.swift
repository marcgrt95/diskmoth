import Compression
import CryptoKit
import Darwin
import Foundation

/// Reads a ZIP without unpacking it to disk. Anything unusual is refused, never guessed.
final class StackArchive {
    struct Item {
        /// Without a trailing slash.
        let path: String
        let mode: UInt16
        let size: Int64
        let crc: UInt32
        fileprivate let method: UInt16
        fileprivate let packed, header: Int64
        var folder: Bool { mode & S_IFMT == S_IFDIR }
        var link: Bool { mode & S_IFMT == S_IFLNK }
    }

    let items: [Item]
    private let fd: Int32
    private let length: Int64

    static let maximum = 200_000

    init?(_ path: String) {
        fd = open_local_file(path)
        var st = stat()
        guard fd >= 0, fstat(fd,&st) == 0, st.st_size >= 22 else { length = 0; items = []; if fd >= 0 { close(fd) }; return nil }
        length = st.st_size
        guard let list = Self.directory(fd,length) else { items = []; close(fd); return nil }
        items = list
    }
    deinit { if fd >= 0 { close(fd) } }

    private static func read(_ fd: Int32,_ at: Int64,_ count: Int) -> [UInt8]? {
        guard at >= 0, count >= 0 else { return nil }
        var buffer = [UInt8](repeating:0,count:count), done = 0
        while done < count {
            let n = buffer.withUnsafeMutableBytes { BackgroundReads.read(fd,$0.baseAddress!+done,count-done,at+Int64(done)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            done += n
        }
        return buffer
    }
    private static func number(_ b: [UInt8],_ at: Int,_ bytes: Int) -> Int64 {
        (0..<bytes).reduce(0) { $0 | Int64(b[at+$1]) << (8*Int64($1)) }
    }

    private static func directory(_ fd: Int32,_ length: Int64) -> [Item]? {
        // The end record has to close the file. A comment could hide a second directory.
        guard let end = read(fd,length-22,22), number(end,0,4) == 0x06054b50, number(end,20,2) == 0 else { return nil }
        let count = Int(number(end,10,2)), size = number(end,12,4), start = number(end,16,4)
        // Split and ZIP64 archives are left out.
        guard number(end,4,4) == 0, number(end,8,2) == Int64(count), count > 0, count < 0xffff, start != 0xffffffff,
              start+size == length-22, size < 256*1024*1024, let raw = read(fd,start,Int(size)) else { return nil }
        var list = [Item](), at = 0, seen = Set<String>()
        for _ in 0..<count {
            guard at+46 <= raw.count, number(raw,at,4) == 0x02014b50 else { return nil }
            let made = number(raw,at+4,2) >> 8, flags = number(raw,at+8,2), method = UInt16(number(raw,at+10,2))
            let crc = UInt32(number(raw,at+16,4)), packed = number(raw,at+20,4), size = number(raw,at+24,4)
            let name = Int(number(raw,at+28,2)), extra = Int(number(raw,at+30,2)), comment = Int(number(raw,at+32,2))
            let mode = UInt16(number(raw,at+38,4) >> 16), header = number(raw,at+42,4)
            // Only archives that carry unix rights, no encryption, stored or deflated.
            guard at+46+name+extra+comment <= raw.count, made == 3, flags & 0x41 == 0, method == 0 || method == 8,
                  packed != 0xffffffff, size != 0xffffffff, header+30 <= start,
                  var path = String(bytes:raw[(at+46)..<(at+46+name)],encoding:.utf8), !path.isEmpty else { return nil }
            at += 46+name+extra+comment
            let folder = path.hasSuffix("/")
            if folder { path.removeLast() }
            let kind = mode & S_IFMT, parts = path.split(separator:"/",omittingEmptySubsequences:false)
            guard kind == (folder ? S_IFDIR:kind), [S_IFREG,S_IFDIR,S_IFLNK].contains(kind), !path.hasPrefix("/"),
                  !parts.contains(where:{ $0.isEmpty || $0 == "." || $0 == ".." }),
                  // On this volume two spellings of one name overwrite each other when unpacked.
                  seen.insert(folded(path)).inserted,
                  let local = read(fd,header,30+name), number(local,0,4) == 0x04034b50, number(local,6,2) == flags,
                  number(local,8,2) == Int64(method), number(local,26,2) == Int64(name),
                  local[30...].elementsEqual(raw[(at-extra-comment-name)..<(at-extra-comment)]) else { return nil }
            list.append(Item(path:path,mode:mode,size:size,crc:crc,method:method,packed:packed,header:header))
        }
        return at == raw.count ? list:nil
    }

    /// Unpacks one entry in memory, piece by piece. Returns the number of bytes only if size and checksum hold.
    func stream(_ item: Item,_ take: (UnsafeRawBufferPointer) -> Bool) -> Bool {
        guard let head = Self.read(fd,item.header,30), Self.number(head,0,4) == 0x04034b50 else { return false }
        var at = item.header+30+Self.number(head,26,2)+Self.number(head,28,2), left = item.packed
        guard at+left <= length else { return false }
        var crc: UInt32 = 0, size: Int64 = 0
        func give(_ part: UnsafeRawBufferPointer) -> Bool {
            crc = sp_crc(crc,part.baseAddress,part.count)
            size += Int64(part.count)
            return size <= item.size && take(part)
        }
        let chunk = 256*1024
        if item.method == 0 {
            guard item.packed == item.size else { return false }
            while left > 0 {
                guard let part = Self.read(fd,at,Int(min(left,Int64(chunk)))), part.withUnsafeBytes(give) else { return false }
                at += Int64(part.count); left -= Int64(part.count)
            }
            return crc == item.crc && size == item.size
        }
        let state = UnsafeMutablePointer<compression_stream>.allocate(capacity:1)
        defer { state.deallocate() }
        guard compression_stream_init(state,COMPRESSION_STREAM_DECODE,COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return false }
        defer { compression_stream_destroy(state) }
        var out = [UInt8](repeating:0,count:chunk), ended = false
        while !ended {
            guard let part = left > 0 ? Self.read(fd,at,Int(min(left,Int64(chunk)))):[] else { return false }
            at += Int64(part.count); left -= Int64(part.count)
            let last = left == 0
            let ok = part.withUnsafeBufferPointer { source -> Bool in
                state.pointee.src_ptr = source.baseAddress ?? UnsafePointer(bitPattern:1)!
                state.pointee.src_size = source.count
                while true {
                    let result = out.withUnsafeMutableBytes { target -> (compression_status,Bool) in
                        state.pointee.dst_ptr = target.bindMemory(to:UInt8.self).baseAddress!
                        state.pointee.dst_size = chunk
                        let status = compression_stream_process(state,last ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue):0)
                        let made = chunk-state.pointee.dst_size
                        return (status,made == 0 || give(UnsafeRawBufferPointer(rebasing:target[..<made])))
                    }
                    guard result.1 else { return false }
                    if result.0 == COMPRESSION_STATUS_END { ended = true; return state.pointee.src_size == 0 && last }
                    guard result.0 == COMPRESSION_STATUS_OK else { return false }
                    if state.pointee.dst_size > 0 { return state.pointee.src_size == 0 && !last }
                }
            }
            guard ok else { return false }
        }
        return crc == item.crc && size == item.size
    }

    /// The checksum of an unpacked entry, as the list of a signed app stores it.
    func hash(_ item: Item) -> Data? {
        var sum = SHA256()
        return stream(item) { sum.update(bufferPointer:$0); return true } ? Data(sum.finalize()):nil
    }

    func data(_ item: Item,limit: Int = 4*1024*1024) -> Data? {
        guard item.size <= limit else { return nil }
        var data = Data()
        return stream(item) { data.append(contentsOf:$0); return true } ? data:nil
    }
}

/// Marks beside the content: a comment, a color, whatever a person or a tool attached to a file.
enum StackAttributes {
    /// Kept by macOS or by the signature itself. They say nothing that anybody could miss.
    private static func technical(_ name: String) -> Bool {
        ["com.apple.provenance","com.apple.lastuseddate#PS","com.apple.macl","com.apple.quarantine","com.apple.TextEncoding"].contains(name) ||
            name.hasPrefix("com.apple.cs.") || name.hasPrefix("com.apple.root.")
    }

    /// Name to value. nil if they cannot be read.
    static func read(_ path: String) -> [String:Data]? {
        let length = listxattr(path,nil,0,XATTR_NOFOLLOW)
        guard length != 0 else { return [:] }
        guard length > 0, length < 1<<20 else { return nil }
        var raw = [CChar](repeating:0,count:length)
        guard listxattr(path,&raw,length,XATTR_NOFOLLOW) == length else { return nil }
        var result = [String:Data]()
        for name in raw.split(separator:0).map({ String(decoding:$0.map(UInt8.init(bitPattern:)),as:UTF8.self) }) where !technical(name) {
            let size = getxattr(path,name,nil,0,0,XATTR_NOFOLLOW)
            guard size >= 0, size <= 16*1024*1024 else { return nil }
            var value = Data(count:size)
            guard value.withUnsafeMutableBytes({ getxattr(path,name,$0.baseAddress,size,0,XATTR_NOFOLLOW) }) == size else { return nil }
            if name == "com.apple.FinderInfo", value.allSatisfy({ $0 == 0 }) { continue }
            result[name] = value
        }
        return result
    }

    /// An archive keeps the marks of a file in a second one. True if that holds nothing but technical ones.
    static func empty(_ d: Data) -> Bool {
        let b = [UInt8](d)
        func number(_ at: Int,_ n: Int) -> Int? { at >= 0 && at+n <= b.count ? (0..<n).reduce(0) { $0<<8 | Int(b[at+$1]) }:nil }
        guard number(0,4) == 0x00051607, let entries = number(24,2), entries <= 16 else { return false }
        for i in 0..<entries {
            guard let kind = number(26+12*i,4), let at = number(30+12*i,4), let size = number(34+12*i,4), at+size <= b.count else { return false }
            if kind == 2 {
                // An untouched resource fork consists of its fixed head only.
                if size > 286 { return false }
            } else if kind == 9 {
                guard size >= 32, b[at..<(at+32)].allSatisfy({ $0 == 0 }) else { return false }
                guard size > 70 else { continue }
                guard number(at+34,4) == 0x41545452, let count = number(at+34+34,2) else { return false }
                var p = at+34+36
                for _ in 0..<count {
                    guard let n = number(p+10,1), n > 1, p+11+n <= b.count else { return false }
                    guard technical(String(decoding:b[(p+11)..<(p+10+n)],as:UTF8.self)) else { return false }
                    p += (11+n+3) & ~3
                }
            } else { return false }
        }
        return true
    }
}

/// What a signed program may do, as its signature says: camera, network, keychain groups.
enum StackRights {
    /// `read` returns exactly the asked bytes. nil if the program cannot be understood, empty if it asks for nothing.
    static func read(_ size: Int64,_ read: (Int64,Int) -> [UInt8]?) -> [String:Any]? {
        func big(_ b: [UInt8],_ at: Int) -> Int { at+4 <= b.count ? (0..<4).reduce(0) { $0<<8 | Int(b[at+$1]) }:-1 }
        func little(_ b: [UInt8],_ at: Int) -> Int { at+4 <= b.count ? (0..<4).reduce(0) { $0 | Int(b[at+$1])<<(8*$1) }:-1 }
        guard let head = read(0,8) else { return nil }
        var parts = [Int64(0)]
        if [0xcafebabe,0xcafebabf].contains(big(head,0)) {
            let count = big(head,4), wide = big(head,0) == 0xcafebabf, step = wide ? 32:20
            guard count > 0, count < 20, let list = read(8,count*step) else { return nil }
            parts = (0..<count).map { Int64(big(list,$0*step+(wide ? 12:8))) }
        }
        var result = [String:Any]()
        for base in parts {
            guard base >= 0, let top = read(base,32), [0xfeedfacf,0xfeedface].contains(little(top,0)) else { return nil }
            let count = little(top,16), length = little(top,20), start = little(top,0) == 0xfeedfacf ? 32:28
            guard count < 10_000, length > 0, length < 1<<24, let list = read(base+Int64(start),length) else { return nil }
            var at = 0
            for _ in 0..<count {
                let kind = little(list,at), step = little(list,at+4)
                guard step >= 8, at+step <= list.count else { return nil }
                if kind == 0x1d {
                    let from = base+Int64(little(list,at+8)), many = little(list,at+12)
                    guard many > 12, many < 1<<26, let seal = read(from,many), big(seal,0) == 0xfade0cc0 else { return nil }
                    for i in 0..<max(0,min(64,big(seal,8))) where big(seal,12+i*8) == 5 {
                        let blob = big(seal,16+i*8), size = big(seal,blob+4)
                        guard blob > 0, big(seal,blob) == 0xfade7171, size >= 8, blob+size <= seal.count,
                              let all = (try? PropertyListSerialization.propertyList(from:Data(seal[(blob+8)..<(blob+size)]),options:[],format:nil)) as? [String:Any] else { return nil }
                        result.merge(all) { old,_ in old }
                    }
                }
                at += step
            }
        }
        return result
    }
    static func file(_ path: String) -> [String:Any]? {
        let fd = open_local_file(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd,&st) == 0 else { return nil }
        return read(st.st_size) { at,count in
            guard count > 0, at >= 0, at+Int64(count) <= st.st_size else { return nil }
            var bytes = [UInt8](repeating:0,count:count), done = 0
            while done < count {
                let n = bytes.withUnsafeMutableBytes { BackgroundReads.read(fd,$0.baseAddress!+done,count-done,at+Int64(done)) }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return nil }
                done += n
            }
            return bytes
        }
    }
    static func data(_ d: Data?) -> [String:Any]? {
        guard let d else { return nil }
        let bytes = [UInt8](d)
        return read(Int64(bytes.count)) { at,count in count > 0 && at >= 0 && Int(at)+count <= bytes.count ? Array(bytes[Int(at)..<(Int(at)+count)]):nil }
    }
    /// True if the newer program may do everything the older one could. The right to be debugged is no loss.
    static func covers(_ new: [String:Any]?,_ old: [String:Any]?) -> Bool {
        guard let new, let old else { return false }
        return old.allSatisfy { key,value in key.hasSuffix("get-task-allow") || new[key].map { NSArray(object:$0).isEqual(to:[value]) } == true }
    }
}

/// Only for the lifetime of one synchronous automatic preview. Keep no paths
/// or content. A hit still requires two freshly opened, matching descriptors.
final class PreviewComparisons {
    struct Version: Hashable {
        let volume: dev_t, inode: ino_t, size: off_t
        let born, bornNS, modified, modifiedNS, changed, changedNS: Int
        init(_ s: stat) {
            volume = s.st_dev; inode = s.st_ino; size = s.st_size
            born = s.st_birthtimespec.tv_sec; bornNS = s.st_birthtimespec.tv_nsec
            modified = s.st_mtimespec.tv_sec; modifiedNS = s.st_mtimespec.tv_nsec
            changed = s.st_ctimespec.tv_sec; changedNS = s.st_ctimespec.tv_nsec
        }
    }

    struct Pair: Hashable {
        let left, right: Version
        init(_ a: stat,_ b: stat) {
            let swap = (a.st_dev,a.st_ino) > (b.st_dev,b.st_ino)
            left = Version(swap ? b:a); right = Version(swap ? a:b)
        }
    }

    private var results = [Pair:Bool]()
    private let lock = NSLock()
    subscript(_ pair: Pair) -> Bool? {
        get { lock.lock(); defer { lock.unlock() }; return results[pair] }
        set {
            lock.lock(); defer { lock.unlock() }
            if results.count < 4096 { results[pair] = newValue }
        }
    }
}

/// Streams a plain file through a comparison without keeping it in memory.
enum StackBytes {
    private static func room(_ size: Int64) -> Int { Int(max(1,min(size,mib))) }
    static func pieces(_ fd: Int32,_ size: Int64,_ take: (UnsafeRawBufferPointer) -> Bool) -> Bool {
        // Builds hold thousands of small files. A full buffer for each of them costs more than reading.
        var buffer = [UInt8](repeating:0,count:room(size)), at: Int64 = 0
        while at < size {
            let request = BackgroundReads.preview == nil ? buffer.count : Int(min(Int64(buffer.count),size-at))
            let n = buffer.withUnsafeMutableBytes { BackgroundReads.read(fd,$0.baseAddress!,request,at) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0, buffer.withUnsafeBytes({ take(UnsafeRawBufferPointer(rebasing:$0[..<n])) }) else { return false }
            at += Int64(n)
        }
        return at == size
    }
    /// The file and the unpacked entry are the same, byte by byte. A checksum of four bytes can meet by chance.
    static func same(_ path: String,_ zip: StackArchive,_ item: StackArchive.Item) -> Bool {
        let fd = open_local_file(path)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat(), other = [UInt8](), at: Int64 = 0
        guard fstat(fd,&st) == 0, st.st_size == item.size else { return false }
        return zip.stream(item) { part in
            if other.count < part.count { other = [UInt8](repeating:0,count:part.count) }
            var done = 0
            while done < part.count {
                let n = other.withUnsafeMutableBytes { BackgroundReads.read(fd,$0.baseAddress!+done,part.count-done,at+Int64(done)) }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            at += Int64(done)
            return other.withUnsafeBytes { memcmp($0.baseAddress!,part.baseAddress!,part.count) == 0 }
        }
    }
    static func same(_ a: String,_ b: String) -> Bool { compare(a,b) == true }
    /// Nothing if one of them could not be read to the point where the answer is clear.
    static func compare(_ a: String,_ b: String,stop: () -> Bool = { false }) -> Bool? {
        let x = open_local_file(a), y = open_local_file(b)
        defer { if x >= 0 { close(x) }; if y >= 0 { close(y) } }
        var s = stat(), t = stat()
        guard x >= 0, y >= 0, fstat(x,&s) == 0, fstat(y,&t) == 0 else { return nil }
        guard s.st_size == t.st_size else { return false }
        if let preview = BackgroundReads.preview, s.st_size >= mib,
           s.st_mode & S_IFMT == S_IFREG, t.st_mode & S_IFMT == S_IFREG {
            let pair = PreviewComparisons.Pair(s,t)
            guard !stop(), !preview.cancelled() else { return nil }
            let known = preview.comparisons[pair]
            guard let answer = known ?? comparePreview(x,y,size:s.st_size,stop:stop),
                  !stop(), !preview.cancelled(), fstat(x,&s) == 0, fstat(y,&t) == 0,
                  pair == PreviewComparisons.Pair(s,t) else { return nil }
            if known == nil { preview.comparisons[pair] = answer }
            return answer
        }
        var other = [UInt8](repeating:0,count:room(s.st_size)), at: Int64 = 0, differs = false
        let whole = pieces(x,s.st_size) { part in
            guard !stop() else { return false }
            var done = 0
            while done < part.count {
                let n = other.withUnsafeMutableBytes { BackgroundReads.read(y,$0.baseAddress!+done,part.count-done,at+Int64(done)) }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            at += Int64(done)
            differs = other.withUnsafeBytes { memcmp($0.baseAddress!,part.baseAddress!,part.count) != 0 }
            return !differs
        }
        return whole ? true:differs ? false:nil
    }
    /// A mismatch near either edge is common in builds. Matching edges
    /// prove nothing. Visit every remaining byte exactly once before success.
    private static func comparePreview(_ x: Int32,_ y: Int32,size: Int64,stop: () -> Bool) -> Bool? {
        let edge: Int64 = 65536
        let block = BackgroundReads.block
        let lhs = UnsafeMutableRawPointer.allocate(byteCount:block,alignment:16)
        let rhs = UnsafeMutableRawPointer.allocate(byteCount:block,alignment:16)
        defer { lhs.deallocate(); rhs.deallocate() }
        func fill(_ fd: Int32,_ buffer: UnsafeMutableRawPointer,_ offset: Int64,_ length: Int) -> Bool {
            var done = 0
            while done < length {
                if stop() { return false }
                let n = BackgroundReads.read(fd,buffer+done,length-done,offset+Int64(done))
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                done += n
            }
            return true
        }
        for range in [0..<edge, (size-edge)..<size, edge..<(size-edge)] {
            var offset = range.lowerBound
            while offset < range.upperBound {
                let length = min(block,Int(range.upperBound-offset))
                guard fill(x,lhs,offset,length), fill(y,rhs,offset,length) else { return nil }
                if memcmp(lhs,rhs,length) != 0 { return false }
                offset += Int64(length)
            }
        }
        return true
    }

    private static let lock = NSLock()
    private static var answers = [String:Bool]()
    /// The answer of an earlier look, as long as neither file changed since. Good enough to inform, not to delete.
    static func remembered(_ a: String,_ b: String,stop: () -> Bool) -> Bool? {
        let x = StackTwin.look(a), y = StackTwin.look(b)
        guard !x.isEmpty, !y.isEmpty else { return nil }
        let key = [a,x,b,y].joined(separator:"\0")
        lock.lock(); let hit = answers[key]; lock.unlock()
        if let hit { return hit }
        guard let fresh = compare(a,b,stop:stop), StackTwin.look(a) == x, StackTwin.look(b) == y else { return nil }
        lock.lock(); if answers.count > 50_000 { answers.removeAll() }; answers[key] = fresh; lock.unlock()
        return fresh
    }
    /// The whole content of a small file.
    static func data(_ path: String,_ most: Int64 = 16*1024*1024) -> Data? {
        let fd = open_local_file(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat(), data = Data()
        guard fstat(fd,&st) == 0, st.st_size <= most, pieces(fd,st.st_size,{ data.append(contentsOf:$0); return true }) else { return nil }
        return data
    }
    static func head(_ path: String,_ count: Int = 16) -> [UInt8] {
        let fd = open_local_file(path)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var buffer = [UInt8](repeating:0,count:count)
        let n = buffer.withUnsafeMutableBytes { BackgroundReads.read(fd,$0.baseAddress!,count,0) }
        return Array(buffer.prefix(max(0,n)))
    }
}
