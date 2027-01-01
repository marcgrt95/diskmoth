import Darwin
import Foundation

let dataRoot = "/System/Volumes/Data"
let gb: Int64 = 1_000_000_000
let mib: Int64 = 1_048_576

struct Entry: Codable {
    var path: String
    var bytes: Int64
    var newBytes: Int64
    var group: String
    var kind: String
    /// Logical size, stored only when a file is sparse (far more bytes addressed than allocated).
    var logical: Int64?
}

struct Group: Codable {
    var group: String
    var bytes: Int64 = 0
    var newBytes: Int64 = 0
}

struct Denial: Codable {
    var path: String
    var reason: String
    /// nil: macOS refused access. Other values describe an intentional skip, a stall or a time limit.
    var kind: String?

    var isSkipped: Bool {
        kind == "skipped" || (kind == "blocked" && reason.hasPrefix("Übersprungen:"))
            || (kind == nil && reason.hasPrefix("iCloud-Ordner übersprungen,"))
    }
}

struct Scan: Codable {
    var from: Int
    var at: Int
    var day: Int
    var free: Int64?
    var capacity: Int64?
    var visible: Int64
    var newBytes: Int64
    var files: Int
    var directories: Int
    var deniedCount: Int
    var vanished: Int
    var denied: [Denial]
    var entries: [Entry]
    var groups: [Group]
    var system: SystemReading?
    /// Scan root when it is not the whole data volume.
    var root: String?
    /// True when a folder stalled or the time budget ran out. Totals then miss those parts.
    var partial: Bool?
    var exportsLimited: Bool?
    var referencedPaths: [String]?
    var residueID: String?
    var residue: ResidueIndex?
    /// Only in the fresh result. The archive keeps it as its own file.
    var arrivals: StackCollector.Result?

    var blocked: [Denial] { denied.filter { !$0.isSkipped && ($0.kind == "blocked" || $0.kind == "budget") } }
    var skipped: [Denial] { denied.filter(\.isSkipped) }
    var accessDeniedCount: Int { max(0, deniedCount - blocked.count - skipped.count) }
    var incomplete: Bool { partial == true }
}

/// A queued user action can lift the delay without touching the walker's lock.
final class ScanPacing {
    private let lock = NSLock()
    private var requested = false
    func expedite() { lock.lock(); requested = true; lock.unlock() }
    // Charge actual thread CPU, not time spent waiting on the filesystem.
    // Every few seconds give other work in this process priority. Maintain
    // progress even while busy, and do not charge CPU from other programs.
    static let share = min(0.08,max(0.01,Double(ProcessInfo.processInfo.activeProcessorCount)*0.0018))
    static func adjustedShare(other: Double) -> Double {
        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
        return min(share,max(min(0.012,cores*0.00035),cores*0.0039-other))
    }
    private var baseline: (time:Double,total:Double,walker:Double)?
    private var target = ScanPacing.share
    func rest(cpu: Double, elapsed: Double, consumed: UInt64) {
        let time = ProcessInfo.processInfo.systemUptime
        if baseline == nil || time-(baseline?.time ?? time) >= 3 {
            let total = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID))/1e9
            let walker = Double(consumed)/1e9
            if let last = baseline {
                let other = max(0,total-last.total-(walker-last.walker))/(time-last.time)
                target = Self.adjustedShare(other:other)
            }
            baseline = (time,total,walker)
        }
        var delay = Self.delay(cpu:cpu,elapsed:elapsed,target:target)
        while delay > 0 {
            lock.lock(); let stop = requested; lock.unlock()
            if stop { return }
            pause(seconds:min(0.25,delay))
            delay -= 0.25
        }
    }
    static func delay(cpu: Double, elapsed: Double, target: Double = share) -> Double {
        min(1.5,max(0,cpu/target-elapsed))
    }
    func pause(seconds: Double = 0.035) {
        lock.lock(); let needed = !requested; lock.unlock()
        if needed { BackgroundReads.shared.checkpoint(); Thread.sleep(forTimeInterval:seconds) }
    }
}

struct ScanOptions {
    var root = dataRoot
    var now = Date()
    /// Folders left out on purpose, by user-facing path, with the reason shown in the app.
    var skip: [String: String] = [:]
    var retry: Set<String> = []
    /// Folders that are never measured and never reported (the app's own archive).
    var exclude: Set<String> = []
    /// Seconds one folder may take before the scan moves on without it.
    var stall: TimeInterval = 20
    /// Overall time limit, used for targeted re-measurements.
    var budget: TimeInterval?
    var pacing: ScanPacing?
    var includeRoot = false
    var totalsOnly = false
    var sampleArchive: Archive?
    var scanSamples: (() -> [Pulse]?)?
    var blockTest = ProcessInfo.processInfo.environment["DISKMOTH_TEST_BLOCKADE"]
}

enum Category {
    static let other = dm("Dateien und Apps")

    static func folder(name: String, path: String, parent: String) -> String {
        switch name {
        case ".git": return dm("Git-Daten")
        case ".codex": return dm("Codex-Daten")
        case ".claude": return dm("Claude-Daten")
        case "Worktrees": return "Worktrees"
        case ".Trash", ".Trashes": return dm("Papierkorb")
        case "DerivedData" where path.contains("/Developer/Xcode/"): return "Xcode"
        case "CoreSimulator" where path.contains("/Library/Developer/"): return dm("Simulatoren")
        case "Caches" where path.contains("/Library/"): return "Caches"
        case ".cache", ".npm", ".pnpm-store": return "Caches"
        case "com.docker.docker", ".docker", "com.orbstack.Orbstack": return dm("Docker und VM-Images")
        case "vm_bundles" where path.contains("/Application Support/"): return dm("Docker und VM-Images")
        case "MobileSync" where path.contains("/Library/Application Support/"): return dm("Geräte-Backups")
        case "T", "C":
            if path.contains("/var/folders/") { return dm("Temporäre Dateien") }
        case "Render Files", "Transcoded Media", "Proxy Media", "High Quality Media":
            if let source = FinalCutMedia.locate(path) { return "Final Cut " + source.media.title }
        default: break
        }

        if path.contains("/Code-Projekte/") || path.contains("/Worktrees/") || ProjectRoot(path) != nil {
            switch name {
            case "node_modules", ".venv", ".build": return dm("Abhängigkeiten")
            case ".next", ".turbo", ".vercel", "test-results", "playwright-report", "blob-report":
                return dm("Builds und Tests")
            case "artifacts", ".artifacts", "builds": return dm("Prüfartefakte")
            default: break
            }
        }
        if path == "/private/tmp" { return dm("Temporäre Dateien") }
        if name.hasSuffix(".fcpbundle") { return dm("Final Cut Mediatheken") }
        if name.hasSuffix(".photoslibrary") { return dm("Fotos-Mediatheken") }
        return parent
    }
}

func epoch(_ date: Date) -> Int {
    Int(date.timeIntervalSince1970)
}
func epoch() -> Int { epoch(Date())+clockShift }
/// Rest periods look at the change time, which no test can set back. A test moves the clock instead,
/// so every rule runs unchanged. Without an own test history the shift is always zero.
private let clockShift: Int = Archive.testLocation == nil ? 0:
    min(30,max(0,Int(ProcessInfo.processInfo.environment["DISKMOTH_TAGE"] ?? "") ?? 0))*86_400

func readablePath(_ path: String) -> String {
    guard path.hasPrefix(dataRoot) else { return path }
    let relative = String(path.dropFirst(dataRoot.count))
    if relative.isEmpty { return "/" }
    // These are user-facing firmlinks. Other data-volume paths can exist only at the mount point.
    let firmlinks = ["/Users/", "/Applications/", "/Library/", "/private/", "/opt/", "/usr/local/"]
    if firmlinks.contains(where: { relative.hasPrefix($0) || relative == String($0.dropLast()) }) {
        return relative
    }
    return path
}

func capacity(at root: String = dataRoot) -> (free: Int64, total: Int64)? {
    var info = statvfs()
    guard statvfs(root, &info) == 0 else { return nil }
    return (Int64(info.f_bavail) * Int64(info.f_frsize),
            Int64(info.f_blocks) * Int64(info.f_frsize))
}

func isUnder(_ path: String, _ root: String) -> Bool {
    path == root || root == "/" || (path.hasPrefix(root) && path.utf8.count > root.utf8.count
        && path.utf8[path.utf8.index(path.utf8.startIndex, offsetBy: root.utf8.count)] == UInt8(ascii: "/"))
}

/// Walks a folder tree. Each folder listing is one unit of work that can be abandoned:
/// if a folder does not answer within `stall` seconds, a new thread carries on with the
/// rest of the tree and the folder is reported as blocked.
private final class Walker {
    private struct Child { let name: String; let device: dev_t; let blocks: Int64; let born: Int }
    private struct FileRecord {
        let name: String?
        let bytes: Int64
        let size: Int64
        let birth: Int
        let changed: Int
        let ctime: Int
        let nanos: Int
        let inode: ino_t
        let links: nlink_t
    }
    private struct Listing {
        var error: Int32 = 0
        var repo = false
        var projectMarker = false
        var environment = false
        var targets = [String]()
        var limited = false
        var capture = false
        var links = 0
        var device: dev_t = 0
        var blocks: Int64 = 0
        var dirs: [Child] = []
        var singleBytes: Int64 = 0, singleNew: Int64 = 0
        var singleCount = 0
        var files: [FileRecord] = []
        var arrivals = StackCollector.Folder()
        var problems: [(String, Int32)] = []
    }
    private struct Frame {
        let path: String
        let visible: String
        let group: String
        var bytes: Int64
        var newBytes: Int64 = 0
        var pending: [Child]
        var arrivals = StackCollector.Folder()
        var scope: ResidueCollector.Scope?
    }

    private let options: ScanOptions
    private let collector: ResidueCollector?
    private let stacks: StackCollector?
    private let day: Int
    private let directoryThreshold = 16 * mib
    private let fileThreshold = 32 * mib
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var generation = 0
    private var finished = false
    private var started = false
    private var current: (path: String, visible: String, since: DispatchTime)?
    private var stack: [Frame] = []
    private var rootDevice: dev_t = 0
    private var hardlinks = Set<ino_t>()
    private var groups: [String: Group] = [:]
    private var directories: [Entry] = []
    private var exports: [Entry] = []
    private var largeFiles: [Entry] = []
    private var recentFiles: [Entry] = []
    private var result: Scan

    init(_ options: ScanOptions) {
        self.options = options
        let home = scanRoot == dataRoot ? NSHomeDirectory() : readablePath(scanRoot)
        collector = options.root == scanRoot && !options.includeRoot && options.budget == nil ? ResidueCollector(home:home,now:epoch(options.now)) : nil
        stacks = collector == nil ? nil:StackCollector(home:home)
        let started = epoch(options.now)
        if let collector, let archive = options.sampleArchive {
            autoreleasepool {
                collector.graph.prepare(options.scanSamples?() ?? archive.pulses(),at:started)
            }
        }
        day = epoch(Calendar.current.startOfDay(for: options.now))
        result = Scan(from: started, at: started, day: day, visible: 0, newBytes: 0,
                      files: 0, directories: 0, deniedCount: 0, vanished: 0,
                      denied: [], entries: [], groups: [])
    }

    private func problem(_ path: String, _ error: Int32) {
        if error == ENOENT {
            collector?.graph.vanished(readablePath(path))
            result.vanished += 1
            return
        }
        deny(readablePath(path), String(cString: strerror(error)), nil)
    }

    private func deny(_ visible: String, _ reason: String, _ kind: String?) {
        result.deniedCount += 1
        if result.denied.count < 2_000 || kind != nil {
            result.denied.append(Denial(path: visible, reason: reason, kind: kind))
        }
    }

    private func list(_ path: String, capture: ResidueCollector.Capture) -> Listing {
        var listing = Listing()
        if let test = options.blockTest, path == test {
            while true { sleep(3_600) }
        }
        guard let dir = opendir(path) else {
            listing.error = errno
            return listing
        }
        defer { closedir(dir) }
        let fd = dirfd(dir)
        // Outside a known workspace only retain the names in an actual checkout.
        if capture == .ifGit {
            var marker = stat()
            listing.capture = fstatat(fd,".git",&marker,AT_SYMLINK_NOFOLLOW) == 0 &&
                [S_IFDIR,S_IFREG].contains(marker.st_mode & S_IFMT)
        } else { listing.capture = capture == .known || capture == .probe }
        var own = stat()
        if fstat(fd, &own) == 0 {
            listing.device = own.st_dev
            listing.blocks = Int64(own.st_blocks) * 512
            listing.arrivals.own = own.st_uid == getuid()
            listing.arrivals.born = own.st_birthtimespec.tv_sec
        }
        if capture == .probe && own.st_uid != getuid() { listing.capture = false }
        func link(_ name: UnsafePointer<CChar>) {
            listing.links += 1
            guard listing.capture else { return }
            guard listing.targets.count < 4096 else { listing.limited = true; return }
            var buffer = [CChar](repeating:0,count:4097)
            let n = readlinkat(fd,name,&buffer,4096)
            if n > 0 && n < 4096, let target = String(validatingUTF8:buffer) { listing.targets.append(target) }
            else { listing.limited = true }
        }
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { listing.problems.append((path, errno)) }
                break
            }
            let type = Int32(entry.pointee.d_type)
            if type != DT_LNK && type != DT_DIR && type != DT_REG && type != DT_UNKNOWN { continue }
            withUnsafePointer(to: &entry.pointee.d_name) { raw in
                let name = UnsafeRawPointer(raw).assumingMemoryBound(to: CChar.self)
                if type == DT_LNK { link(name); return }
                if name[0] == 46 && (name[1] == 0 || (name[1] == 46 && name[2] == 0)) { return }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    listing.problems.append((path + "/" + String(cString: name), errno))
                    return
                }
                let mode = info.st_mode & S_IFMT
                if mode == S_IFLNK { link(name); return }
                var id: (form: UInt64,lead: UInt64)?
                let text = stacks == nil ? nil:UnsafeBufferPointer(start:UnsafeRawPointer(raw).assumingMemoryBound(to:UInt8.self),count:strlen(name))
                if let text, listing.arrivals.shape.count < 48 {
                    let found = NameForm.hash(text)
                    id = found
                    if !listing.arrivals.shape.contains(found.form) { listing.arrivals.shape.append(found.form) }
                }
                if name[0] == 46, (mode == S_IFDIR || mode == S_IFREG), strcmp(name,".git") == 0 { listing.repo = true }
                if mode == S_IFDIR {
                    listing.dirs.append(Child(name: String(cString: name), device: info.st_dev,
                                              blocks: Int64(info.st_blocks) * 512,born:info.st_birthtimespec.tv_sec))
                } else if mode == S_IFREG {
                    guard info.st_dev == listing.device else { return }
                    if listing.capture && info.st_uid == getuid() {
                        if name[0] == 112 && strcmp(name,"pyvenv.cfg") == 0 { listing.environment = true }
                        if capture == .probe && ["project.godot","Package.swift","Cargo.toml","pyvenv.cfg","package.json","pyproject.toml"].contains(String(cString:name)) {
                            listing.projectMarker = true
                        }
                    }
                    let bytes = Int64(info.st_blocks) * 512
                    if options.totalsOnly, info.st_nlink == 1 {
                        listing.singleBytes += bytes
                        if info.st_birthtimespec.tv_sec >= day { listing.singleNew += bytes }
                        listing.singleCount += 1
                        return
                    }
                    if let text, bytes >= StackCollector.part, local_data(&info) != 0 {
                        let found = id ?? NameForm.hash(text)
                        if StackCollector.media(text) { listing.arrivals.media += bytes }
                        listing.arrivals.children.append(.init(name:String(cString:name),bytes:bytes,files:1,born:info.st_birthtimespec.tv_sec,
                            changed:max(info.st_mtimespec.tv_sec,info.st_birthtimespec.tv_sec),folder:false,repo:false,
                            form:found.form,lead:found.lead,shape:[]))
                    }
                    listing.files.append(FileRecord(
                        name: listing.capture || bytes >= fileThreshold ? String(cString: name) : nil, bytes: bytes,
                        size: Int64(info.st_size), birth: info.st_birthtimespec.tv_sec,
                        changed: max(info.st_mtimespec.tv_sec,info.st_birthtimespec.tv_sec),
                        ctime:info.st_ctimespec.tv_sec,nanos:info.st_ctimespec.tv_nsec,
                        inode: info.st_ino, links: info.st_nlink))
                }
            }
        }
        return listing
    }

    private func fold() {
        guard let folder = stack.popLast() else { return }
        if let stacks {
            let child = stacks.close(folder.arrivals,path:folder.visible,bytes:folder.bytes)
            if !stack.isEmpty {
                let up = stack.count-1
                stack[up].arrivals.files += folder.arrivals.files
                stack[up].arrivals.media += folder.arrivals.media
                stack[up].arrivals.changed = max(stack[up].arrivals.changed,folder.arrivals.changed)
                if let child { stack[up].arrivals.children.append(child) }
            }
        }
        if stack.isEmpty {
            result.visible = folder.bytes
            result.newBytes = folder.newBytes
            if options.includeRoot && !options.totalsOnly {
                directories.append(Entry(path: folder.visible, bytes: folder.bytes,
                                         newBytes: folder.newBytes, group: folder.group, kind: "dir"))
            }
            return
        }
        let parent = stack.count - 1
        stack[parent].bytes += folder.bytes
        stack[parent].newBytes += folder.newBytes
        if options.totalsOnly { return }
        // With cache-wide shared blobs, a model directory may contain only snapshot links.
        let modelDirectory = folder.visible.contains("/.cache/huggingface/hub/models--")
            && (folder.visible as NSString).deletingLastPathComponent.hasSuffix("/.cache/huggingface/hub")
        if folder.bytes >= directoryThreshold || stack.count <= 2 || modelDirectory {
            directories.append(Entry(path: folder.visible, bytes: folder.bytes, newBytes: folder.newBytes,
                                     group: folder.group, kind: "dir"))
        }
    }

    private func integrate(_ listing: Listing, path: String, visible: String) {
        if listing.error != 0 {
            problem(path, listing.error)
            if stack.isEmpty { finished = true }
            return
        }
        if stack.isEmpty { rootDevice = listing.device }
        for (failed, code) in listing.problems { problem(failed, code) }
        let group = options.totalsOnly ? Category.other : Category.folder(name: (path as NSString).lastPathComponent, path: visible,
                                    parent: stack.last?.group ?? Category.other)
        var frame = Frame(path: path, visible: visible, group: group, bytes: listing.blocks,
                          pending: listing.dirs)
        if listing.capture {
            frame.scope = collector?.directory(visible,parent:stack.last?.scope,repo:listing.repo,links:listing.links,
                projectMarker:listing.projectMarker,environment:listing.environment)
            if let scope = frame.scope, !listing.targets.isEmpty || listing.limited {
                collector?.graph.record(listing.targets,directory:visible,scope:scope,limited:listing.limited)
            }
        }
        result.directories += 1
        result.files += listing.singleCount
        frame.bytes += listing.singleBytes
        frame.newBytes += listing.singleNew
        frame.arrivals = listing.arrivals
        frame.arrivals.repo = listing.repo
        frame.arrivals.files = listing.files.count
        frame.arrivals.changed = listing.files.reduce(listing.arrivals.born) { max($0,$1.changed) }
        var groupBytes: Int64 = 0
        var groupNew: Int64 = 0
        for file in listing.files {
            result.files += 1
            let duplicate = file.links > 1 && !hardlinks.insert(file.inode).inserted
            if let scope = frame.scope {
                collector?.add(scope,directory:visible,name:file.name,bytes:file.bytes,changed:file.changed,links:file.links,duplicate:duplicate,inode:file.inode,ctime:file.ctime,nanos:file.nanos,logical:file.size,birth:file.birth)
            }
            if duplicate { continue }
            let fresh = file.birth >= day ? file.bytes : 0
            frame.bytes += file.bytes
            frame.newBytes += fresh
            if options.totalsOnly { continue }
            groupBytes += file.bytes
            groupNew += fresh
            guard file.bytes >= fileThreshold, let name = file.name else { continue }
            let sparse = file.size - file.bytes >= 64 * mib ? file.size : nil
            let entry = Entry(path: visible == "/" ? "/" + name : visible + "/" + name, bytes: file.bytes,
                              newBytes: fresh, group: group, kind: "file", logical: sparse)
            if ["pck","zip"].contains((name as NSString).pathExtension.lowercased()),
               Discovery.kind(entry) == "export-file" {
                if exports.count < 4096 { exports.append(entry) }
                else { result.exportsLimited = true }
            }
            largeFiles.append(entry)
            if fresh > 0 { recentFiles.append(entry) }
            if largeFiles.count > 1_000 {
                largeFiles = Array(largeFiles.sorted { $0.bytes > $1.bytes }.prefix(500))
            }
            if recentFiles.count > 1_000 {
                recentFiles = Array(recentFiles.sorted { $0.bytes > $1.bytes }.prefix(500))
            }
        }
        if options.totalsOnly { stack.append(frame); return }
        groups[group, default: Group(group: group)].bytes += groupBytes
        groups[group, default: Group(group: group)].newBytes += groupNew
        stack.append(frame)
    }

    /// Decides under the lock what to read next. Returns nil when this worker should stop.
    private func next() -> (path: String, visible: String)? {
        while true {
            if finished { return nil }
            if !started {
                started = true
                return (options.root, readablePath(options.root))
            }
            guard !stack.isEmpty else {
                finished = true
                return nil
            }
            guard let child = stack[stack.count - 1].pending.popLast() else {
                fold()
                if stack.isEmpty { finished = true }
                continue
            }
            let parent = stack[stack.count - 1].path
            let path = parent == "/" ? "/" + child.name : parent + "/" + child.name
            let visible = readablePath(path)
            if child.device != rootDevice || options.exclude.contains(visible) { continue }
            if options.root == dataRoot
                && ["/Volumes", dataRoot + "/Volumes", dataRoot + "/home"].contains(visible) { continue }
            if let reason = options.skip[visible] {
                deny(visible, reason, "skipped")
                continue
            }
            return (path, visible)
        }
    }

    private func work(_ mine: Int) {
        var slice = DispatchTime.now()
        var consumed = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        while true {
            // Yield between listings, outside both the lock and the stall watchdog.
            if let pacing = options.pacing, DispatchTime.now() >= slice + .milliseconds(2) {
                let used = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                pacing.rest(cpu:Double(used &- consumed)/1e9,
                             elapsed:Double(DispatchTime.now().uptimeNanoseconds &- slice.uptimeNanoseconds)/1e9,consumed:used)
                slice = .now()
                consumed = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            }
            let keepGoing = autoreleasepool { () -> Bool in
                lock.lock()
                guard generation == mine, let target = next() else {
                    let stop = finished && generation == mine
                    lock.unlock()
                    if stop { done.signal() }
                    return false
                }
                current = (target.path, target.visible, .now())
                let capture = stack.last?.scope != nil ? ResidueCollector.Capture.known : collector?.capture(target.visible) ?? .none
                lock.unlock()
                let listing = list(target.path,capture:capture)
                lock.lock()
                // A stalled listing that returns late belongs to an abandoned generation.
                guard generation == mine else {
                    lock.unlock()
                    return false
                }
                current = nil
                integrate(listing, path: target.path, visible: target.visible)
                lock.unlock()
                return true
            }
            if !keepGoing { return }
        }
    }

    private func spawn(_ generation: Int) {
        let thread = Thread { [self] in work(generation) }
        thread.qualityOfService = .utility
        thread.stackSize = 1 << 20
        thread.start()
    }

    func run() throws -> Scan {
        // DispatchTime measures awake time. Sleep must not turn a healthy folder into a week-long exclusion.
        let deadline = options.budget.map { DispatchTime.now() + $0 }
        spawn(0)
        while done.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
            lock.lock()
            if finished {
                lock.unlock()
                break
            }
            if let stuck = current, DispatchTime.now() > stuck.since + options.stall {
                generation += 1
                current = nil
                result.partial = true
                deny(stuck.visible, dm("Ordner hat die Abfrage länger als \(Int(options.stall)) Sekunden blockiert."), "blocked")
                if stack.isEmpty { finished = true }
                let replacement = generation
                let over = finished
                lock.unlock()
                if over { break }
                spawn(replacement)
                continue
            }
            if let deadline, DispatchTime.now() > deadline {
                generation += 1
                current = nil
                result.partial = true
                if let open = stack.last {
                    deny(open.visible, dm("Zeitlimit der Nachmessung erreicht. Der Wert ist eine Untergrenze."), "budget")
                }
                while !stack.isEmpty { fold() }
                finished = true
                lock.unlock()
                break
            }
            lock.unlock()
        }
        lock.lock()
        defer { lock.unlock() }
        guard result.directories > 0, stack.isEmpty else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [
                NSLocalizedDescriptionKey: dm("Der Startordner \(options.root) ist nicht lesbar.")])
        }
        let size = capacity(at: options.root)
        result.at = epoch()
        result.residue = collector?.finish(at:result.at)
        result.residueID = result.residue?.id
        result.arrivals = stacks?.result
        result.free = size?.free
        result.capacity = size?.total
        result.groups = groups.values.sorted { $0.bytes > $1.bytes }
        if options.root != dataRoot { result.root = readablePath(options.root) }
        let biggest = largeFiles.sorted { $0.bytes > $1.bytes }.prefix(500)
        let recent = recentFiles.sorted { $0.bytes > $1.bytes }.prefix(500)
        var filePaths = Set<String>()
        result.entries = directories + (Array(biggest) + Array(recent) + exports).filter { filePaths.insert($0.path).inserted }
        return result
    }
}

func inventory(_ options: ScanOptions = ScanOptions()) throws -> Scan {
    let walker = autoreleasepool { Walker(options) }
    return try walker.run()
}
