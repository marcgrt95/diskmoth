import CoreServices
import Foundation

struct HotFolder {
    let path: String
    var events: Int
    var last: Int
}

/// Collects folder-level file system events. The monitor asks it which folders changed
/// when free space jumps, and re-measures only those.
final class Watcher {
    private let queue = DispatchQueue(label: "io.github.marcgrt95.diskmoth.ereignisse", qos: .utility, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var folders: [String: HotFolder] = [:]
    private var ignored: [String]
    private(set) var running = false
    // Only periodic observations may coalesce. A hint is never a byte value.
    // Arm before reading so changes during enumeration also invalidate it.
    struct QuietRoots {
        private var sampled = [String:Int]()
        mutating func select(_ work: [[String]], at: Int, available: Bool) -> [String] {
            sampled = sampled.filter { at >= $0.value && at-$0.value < 9 }
            if !available { sampled.removeAll() }
            var selected = [String]()
            for row in work {
                let root = row[0]
                if let previous = sampled[root], previous == Int(row[1]) { continue }
                if available { sampled[root] = at }
                selected.append(root)
                if selected.count == 8 { break }
            }
            return selected
        }
        mutating func change(_ path: String, lost: Bool) {
            guard !sampled.isEmpty else { return }
            if lost { sampled.removeAll(); return }
            let changed = path.lowercased()
            sampled = sampled.filter { item in
                let root = item.key.lowercased()
                return !isUnder(changed,root) && !isUnder(root,changed)
            }
        }
    }
    private var hints = QuietRoots()
    private var observing = false
    func periodicRoots(_ work: [[String]], at: Int) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return hints.select(work,at:at,available:observing && gaps.isEmpty)
    }
    private var coarse = 0
    private var gaps = [String:Int]()
    func affected(_ path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gaps.keys.contains { overlaps($0,path) }
    }
    func clearGap(under path: String, through generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        gaps = gaps.filter { $0.value > generation || !isUnder($0.key,path) }
    }
    var needsScan: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !gaps.isEmpty
    }
    var gapVersion: Int {
        lock.lock()
        defer { lock.unlock() }
        return coarse
    }

    init(ignore: [String]) {
        ignored = ignore + ["/private/var/db", "/private/var/log", "/private/var/run", "/Library/Logs",
                            "/System/Volumes/Data/.Spotlight-V100", "/System/Volumes/Data/.fseventsd",
                            "/private/var/folders/zz", "/dev"]
    }

    func start(_ roots: [String]) {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info, let list = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
            let watcher = Unmanaged<Watcher>.fromOpaque(info).takeUnretainedValue()
            watcher.record(list, Array(UnsafeBufferPointer(start: flags, count: count)))
        }
        let options = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, roots as CFArray,
                                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2.0, options)
        else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        running = FSEventStreamStart(created)
        lock.lock(); observing = running; lock.unlock()
        stream = created
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        lock.lock(); observing = false; hints = QuietRoots(); lock.unlock()
        running = false
    }

    private func record(_ paths: [String], _ flags: [FSEventStreamEventFlags]) {
        let now = epoch()
        lock.lock()
        defer { lock.unlock() }
        for (index, raw) in paths.enumerated() {
            let lost = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped)
            var path = readablePath(raw)
            while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
            hints.change(path,lost:index >= flags.count || flags[index] & lost != 0)
            if ignored.contains(where: { isUnder(path, $0) }) || path.contains("/Library/Logs") { continue }
            if index >= flags.count || flags[index] & lost != 0 {
                coarse += 1
                if gaps.count >= 512 { gaps = [readablePath(scanRoot):coarse] }
                else { gaps[path] = coarse }
            }
            folders[path, default: HotFolder(path: path, events: 0, last: now)].events += 1
            folders[path]?.last = now
        }
        if folders.count > 20_000 {
            let cut = folders.values.map(\.last).sorted()[folders.count / 2]
            folders = folders.filter { $0.value.last > cut }
        }
    }

    /// Folders with events since `since`, busiest first.
    func hot(since: Int) -> [HotFolder] {
        lock.lock()
        defer { lock.unlock() }
        return folders.values.filter { $0.last >= since }.sorted { $0.events > $1.events }
    }

    /// Seconds since the last event at or below `path`, or nil when nothing was seen.
    func quiet(under path: String, now: Int = epoch()) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return folders.values.filter { isUnder($0.path, path) }.map { now - $0.last }.min()
    }

    func forget(before: Int) {
        lock.lock()
        folders = folders.filter { $0.value.last >= before }
        lock.unlock()
    }
}

/// Reduces changed folders to a few roots worth re-measuring. A changed folder below a
/// known one maps to the first unknown level, so a new build folder is measured as a whole.
func probeRoots(hot: [HotFolder], scan: Scan, limit: Int = 10) -> [String] {
    let boundary = scan.root ?? "/"
    var sizes = Dictionary(scan.entries.filter { $0.kind == "dir" }.map { ($0.path, $0.bytes) },
                           uniquingKeysWith: { first, _ in first })
    // Full scans retain the total of their root even when it is absent from the entry list.
    sizes[boundary] = scan.visible
    var votes: [String: Int] = [:]
    for folder in hot where isUnder(folder.path, boundary) {
        var root = folder.path
        while sizes[root] == nil {
            let parent = (root as NSString).deletingLastPathComponent
            if sizes[parent] != nil { break }
            root = parent
        }
        // Never start a volume-wide probe. The next full scan covers very large folders.
        if (sizes[root] ?? 0) > 60 * gb || root == "/" { continue }
        if boundary == "/" && root.split(separator: "/").count < 2 { continue }
        votes[root, default: 0] += folder.events
    }
    let ranked = votes.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map(\.key)
    var chosen: [String] = []
    for root in ranked where chosen.count < limit {
        if chosen.contains(where: { isUnder(root, $0) }) { continue }
        chosen.removeAll { isUnder($0, root) }
        chosen.append(root)
    }
    return chosen
}
