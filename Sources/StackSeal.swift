import CryptoKit
import Darwin
import Foundation

/// The frozen content of one folder, bundle or file. Metadata only, no content is read.
///
/// The seal survives a rename of the whole unit and nothing else. For everything below the root
/// the change time counts, which no program can set back. A rename renews it for the root alone,
/// so there the write generation of APFS, the dates and the marks take its place.
struct StackSeal {
    struct Entry {
        /// Position of the folder in the list. -1 for the root.
        let parent: Int32
        let name: String
        let mode: UInt16
        let inode: UInt64
        let birth, size, modified: Int64
        let generation: UInt32

        var folder: Bool { mode & S_IFMT == S_IFDIR }
        var regular: Bool { mode & S_IFMT == S_IFREG }
    }
    let seal: String
    /// Parents before their content.
    let entries: [Entry]
    let device: Int32
    let bytes: Int64
    let files: Int
    /// Last change anywhere inside, in seconds.
    let changed: Int

    static let maximum = 1_000_000

    /// `removable` also asks for everything a later removal needs. A witness only has to be readable.
    static func read(_ path: String,removable: Bool = true,deadline: Date = Date().addingTimeInterval(120),
                     cancelled: () -> Bool = { false }) throws -> StackSeal {
        guard validAgentPath(path), path != "/" else { throw refuse("outside") }
        guard !overlaps(path,Archive.physical(Archive.location())), !overlaps(path,Archive.location().path) else { throw refuse("own_storage") }
        let parent = (path as NSString).deletingLastPathComponent
        let dir = open(parent,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
        guard dir >= 0 else { throw refuse(errno == ENOENT ? "changed":errno == EPERM || errno == EACCES ? "needs_access":"unreadable") }
        defer { close(dir) }
        return try read(dir,(path as NSString).lastPathComponent,removable:removable,deadline:deadline,cancelled:cancelled)
    }

    /// Relative to a folder that the caller holds open. The run uses this for its private stage.
    static func read(_ dir: Int32,_ name: String,removable: Bool = true,deadline: Date = Date().addingTimeInterval(120),
                     cancelled: () -> Bool = { false }) throws -> StackSeal {
        guard sp_quiet_reads() == 0, sp_apfs(dir) == 1 else { throw refuse("unsupported") }
        var home = stat()
        guard fstat(dir,&home) == 0 else { throw refuse("unreadable") }
        let w = try withoutActuallyEscaping(cancelled) { stop -> Walk in
            var w = Walk(device:home.st_dev,removable:removable,deadline:deadline,cancelled:stop)
            try w.visit(dir,name,parent:-1,depth:0)
            w.cancelled = { false }
            return w
        }
        // A second name outside would keep the blocks and could still be in use.
        for (_,link) in w.links where link.seen != link.count { throw refuse("hard_link") }
        return StackSeal(seal:w.hash.finalize().map { String(format:"%02x",$0) }.joined(),entries:w.entries,device:home.st_dev,
                         bytes:w.bytes,files:w.files,changed:w.changed)
    }

    static func refuse(_ code: String) -> AgentError { AgentError(code,dm("DiskMoth konnte den Inhalt nicht zuverlässig erfassen."),4) }

    private struct Walk {
        let device: Int32
        let removable: Bool
        let deadline: Date
        var cancelled: () -> Bool
        var hash = SHA256()
        var entries = [Entry]()
        var links = [UInt64:(count: Int,seen: Int)]()
        var bytes: Int64 = 0
        var files = 0, changed = 0

        init(device: Int32,removable: Bool,deadline: Date,cancelled: @escaping () -> Bool) {
            self.device = device; self.removable = removable; self.deadline = deadline; self.cancelled = cancelled
        }

        mutating func visit(_ dir: Int32,_ name: String,parent: Int32,depth: Int) throws {
            guard entries.count < StackSeal.maximum, depth <= 100 else { throw refuse("too_large") }
            if entries.count % 256 == 0, cancelled() || Date() >= deadline { throw AgentError.timeout }
            var st = stat()
            guard fstatat(dir,name,&st,AT_SYMLINK_NOFOLLOW) == 0 else { throw refuse(errno == ENOENT ? "changed":"unreadable") }
            let kind = st.st_mode & S_IFMT, root = parent < 0
            guard st.st_dev == device else { throw refuse("other_volume") }
            guard local_data(&st) != 0 else { throw refuse("cloud_only") }
            guard kind == S_IFDIR || kind == S_IFREG || kind == S_IFLNK && !root else { throw refuse("unsupported") }
            var generation: UInt32 = 0, rules: UInt32 = 0
            guard sp_trait(dir,name,&generation,&rules) == 0 else { throw refuse("unreadable") }
            guard kind != S_IFREG || generation != 0 else { throw refuse("process_open") }
            if removable {
                guard st.st_uid == getuid() else { throw refuse("foreign_owner") }
                // A lock or an access rule is a decision by a person or a program. It is never undone here.
                guard st.st_flags & UInt32(UF_IMMUTABLE|UF_APPEND|SF_IMMUTABLE|SF_APPEND|SF_RESTRICTED|SF_NOUNLINK) == 0 else { throw refuse("locked") }
                guard rules == 0 else { throw refuse("access_rule") }
                guard kind != S_IFDIR || st.st_mode & 0o700 == 0o700 else { throw refuse("not_permitted") }
                // Commits and stashes can exist only here.
                guard name.lowercased() != ".git" else { throw refuse("repository") }
            }
            if kind == S_IFREG {
                files += 1
                if st.st_nlink > 1 { links[st.st_ino,default:(Int(st.st_nlink),0)].seen += 1 }
                if st.st_nlink == 1 || links[st.st_ino]?.seen == 1 { bytes += Int64(st.st_blocks)*512 }
            }
            let modified = ns(st.st_mtimespec), change = ns(st.st_ctimespec)
            changed = max(changed,Int(modified/1_000_000_000),root ? 0:Int(change/1_000_000_000))
            let index = Int32(entries.count)
            entries.append(Entry(parent:parent,name:name,mode:st.st_mode,inode:st.st_ino,birth:ns(st.st_birthtimespec),
                                 size:st.st_size,modified:modified,generation:generation))
            // The name of the root is the caller's business. It differs in the stage.
            var fields = "\(parent):\(root ? 0:name.utf8.count):\(root ? "":name):\(st.st_mode):\(st.st_uid):\(st.st_gid):\(st.st_flags):" +
                "\(st.st_ino):\(ns(st.st_birthtimespec)):\(st.st_size):\(modified):\(generation):\(st.st_nlink):\(rules)"
            fields += root ? ":root":":\(change)"
            if kind == S_IFLNK {
                guard let target = StackSeal.link(dir,name) else { throw refuse("unreadable") }
                fields += ":\(target.count):\(target.base64EncodedString())"
            }
            guard root || kind == S_IFDIR else { return hash.update(data:Data((fields+"\n").utf8)) }

            let fd = openat(dir,name,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK|(kind == S_IFDIR ? O_DIRECTORY:0))
            guard fd >= 0 else { throw refuse(errno == EPERM ? "needs_access":"unreadable") }
            defer { close(fd) }
            var held = stat()
            guard fstat(fd,&held) == 0, held.st_ino == st.st_ino, held.st_dev == st.st_dev else { throw refuse("changed") }
            if root { fields += ":"+(try StackSeal.marks(fd)) }
            hash.update(data:Data((fields+"\n").utf8))
            guard kind == S_IFDIR else { return }
            for child in try StackSeal.names(fd) { try visit(fd,child,parent:index,depth:depth+1) }
            var end = stat()
            guard fstat(fd,&end) == 0, ns(end.st_ctimespec) == change, ns(end.st_mtimespec) == modified else { throw refuse("changed") }
        }

        private func ns(_ t: timespec) -> Int64 { Int64(t.tv_sec)*1_000_000_000+Int64(t.tv_nsec) }
        private func refuse(_ code: String) -> AgentError { StackSeal.refuse(code) }
    }

    static func names(_ fd: Int32) throws -> [String] {
        let copy = openat(fd,".",O_RDONLY|O_DIRECTORY|O_CLOEXEC)
        guard copy >= 0, let dir = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            throw refuse("unreadable")
        }
        defer { closedir(dir) }
        var result = [String]()
        errno = 0
        while let item = readdir(dir) {
            let name = withUnsafePointer(to:&item.pointee.d_name) {
                $0.withMemoryRebound(to:CChar.self,capacity:Int(item.pointee.d_namlen)+1) { String(validatingUTF8:$0) }
            }
            guard let name else { throw refuse("unsupported") }
            if name != "." && name != ".." { result.append(name) }
            errno = 0
        }
        guard errno == 0 else { throw refuse("unreadable") }
        // Compared byte by byte. Swift would treat two spellings of one letter as equal.
        return result.sorted { a,b in a.withCString { x in b.withCString { strcmp(x,$0) < 0 } } }
    }

    private static func link(_ dir: Int32,_ name: String) -> Data? {
        var buffer = [UInt8](repeating:0,count:Int(PATH_MAX)+1)
        let count = readlinkat(dir,name,&buffer,buffer.count)
        return count > 0 && count < buffer.count ? Data(buffer.prefix(count)):nil
    }

    /// Finder tags and other marks at the root. A rename hides their change time.
    /// macOS itself updates the three names left out.
    private static func marks(_ fd: Int32) throws -> String {
        let length = flistxattr(fd,nil,0,0)
        guard length >= 0 else { throw refuse("unreadable") }
        guard length > 0 else { return "" }
        var raw = [CChar](repeating:0,count:length)
        guard flistxattr(fd,&raw,length,0) == length else { throw refuse("changed") }
        let own = ["com.apple.provenance","com.apple.lastuseddate#PS","com.apple.macl"]
        let names = raw.split(separator:0).map { String(decoding:$0.map(UInt8.init(bitPattern:)),as:UTF8.self) }
        return digest(try names.filter { !own.contains($0) }.sorted().flatMap { name -> [String] in
            let size = fgetxattr(fd,name,nil,0,0,0)
            guard size >= 0, size <= 16*Int(mib) else { throw refuse("unreadable") }
            var value = Data(count:size)
            let got = value.withUnsafeMutableBytes { fgetxattr(fd,name,$0.baseAddress,size,0,0) }
            guard got == size else { throw refuse("changed") }
            return [name,SHA256.hash(data:value).map { String(format:"%02x",$0) }.joined()]
        })
    }
}
