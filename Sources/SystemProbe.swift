import Darwin
import Foundation

struct Volume: Codable {
    let id: String
    let name: String
    let role: String
    let bytes: Int64
}

struct APFSSnapshot: Codable {
    let name: String
    let volume: String
    var purgeable: Bool?
}

struct OpenDeleted: Codable {
    let path: String
    let process: String
    let bytes: Int64
}

struct SystemReading: Codable {
    var volumes: [Volume]?
    var snapshots: [APFSSnapshot]?
    var deleted: [OpenDeleted]?
}

struct Writer: Codable {
    let pid: Int32
    let process: String
    let app: String
    let written: UInt64
    var processKey: String?
    var paths: [String]?
    /// Working directory at sampling time, for writers of 8 MiB or more.
    var cwd: String?
}

struct Pulse: Codable {
    let at: Int
    let free: Int64
    let elapsed: Int?
    let writers: [Writer]
    var gapEvidence: GapEvidence? = nil
}

/// Runs a tool with a time limit. Returns nil when it cannot start or is cut off.
func execute(_ executable: String, _ args: [String], timeout seconds: Double = 8, cwd: String? = nil,
             outputLimit: Int? = nil, environment: [String: String] = [:], clean: Bool = false, input: Data? = nil) -> (status: Int32, output: Data)? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true) }
    if clean { process.environment = environment }
    else if !environment.isEmpty {
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
    }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    let source = input.map { _ in Pipe() }
    if let source { process.standardInput = source } else { process.standardInput = FileHandle.nullDevice }
    // Avoid the run-loop polling delay of waitUntilExit for hundreds of short git calls.
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    do { try process.run() } catch { return nil }
    if let source, let input {
        // A program that ends early must not take us with it.
        let feed = source.fileHandleForWriting
        _ = fcntl(feed.fileDescriptor, F_SETNOSIGPIPE, 1)
        DispatchQueue.global(qos: .utility).async { try? feed.write(contentsOf: input); try? feed.close() }
    }
    var cut = false
    let timeout = DispatchWorkItem {
        if process.isRunning {
            cut = true
            process.terminate()
        }
    }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: timeout)
    let output: Data
    if let outputLimit {
        let handle = pipe.fileHandleForReading
        var data = Data()
        while data.count <= outputLimit {
            let block = handle.readData(ofLength:min(65536,outputLimit+1-data.count))
            if block.isEmpty { break }
            data.append(block)
        }
        if data.count > outputLimit {
            handle.closeFile()
            if process.isRunning { process.terminate() }
            exited.wait()
            timeout.cancel()
            return nil
        }
        output = data
    } else { output = pipe.fileHandleForReading.readDataToEndOfFile() }
    exited.wait()
    timeout.cancel()
    return cut ? nil : (process.terminationStatus, output)
}

func run(_ executable: String, _ args: [String], allowEmptyExit: Bool = false,
         timeout seconds: Double = 8, cwd: String? = nil) -> Data? {
    guard let result = execute(executable, args, timeout: seconds, cwd: cwd) else { return nil }
    if result.status == 0 { return result.output }
    if allowEmptyExit && result.status == 1 { return result.output }
    return nil
}

private func diskPlist(_ args: [String]) -> [String: Any]? {
    guard let content = run("/usr/sbin/diskutil", args),
          let decoded = try? PropertyListSerialization.propertyList(from: content, format: nil)
    else { return nil }
    return decoded as? [String: Any]
}

private func mountedDevice(at path: String) -> String? {
    var info = statfs()
    guard statfs(path, &info) == 0 else { return nil }
    return withUnsafeBytes(of: info.f_mntfromname) { raw in
        guard let base = raw.baseAddress else { return nil }
        return (String(cString: base.assumingMemoryBound(to: CChar.self)) as NSString).lastPathComponent
    }
}

private struct OpenHandle {
    var pid: Int32 = 0
    var process = ""
    var path = ""
    var access = ""
    var type = ""
    var device = ""
    var inode = ""
    var bytes: Int64 = 0
}

private func handles(_ data: Data) -> [OpenHandle] {
    let fields = String(decoding: data, as: UTF8.self).split(separator: "\0")
    var pid: Int32 = 0
    var process = ""
    var current: OpenHandle?
    var result: [OpenHandle] = []
    for raw in fields {
        let field = raw.drop(while: { $0 == "\n" })
        guard let code = field.first else { continue }
        let value = String(field.dropFirst())
        switch code {
        case "p":
            if let current { result.append(current) }
            current = nil
            pid = Int32(value) ?? 0
            process = ""
        case "c": process = value
        case "f":
            if let current { result.append(current) }
            current = OpenHandle(pid: pid, process: process)
        case "a": current?.access = value
        case "t": current?.type = value
        case "D": current?.device = value
        case "i": current?.inode = value
        case "s": current?.bytes = Int64(value) ?? 0
        case "n": current?.path = value
        default: break
        }
    }
    if let current { result.append(current) }
    return result
}

func readSystem() -> SystemReading {
    let device = mountedDevice(at: dataRoot)
    let containers = diskPlist(["apfs", "list", "-plist"])?["Containers"] as? [[String: Any]]
    let allVolumes = containers?.map { $0["Volumes"] as? [[String: Any]] ?? [] }
    let sameContainer = allVolumes?.first { volumes in
        volumes.contains { ($0["DeviceIdentifier"] as? String) == device }
    }
    let volumes = sameContainer?.compactMap { item -> Volume? in
        guard let id = item["DeviceIdentifier"] as? String,
              let name = item["Name"] as? String,
              let size = (item["CapacityInUse"] as? NSNumber)?.int64Value else { return nil }
        return Volume(id: id, name: name,
                      role: (item["Roles"] as? [String])?.first ?? "", bytes: size)
    }
    func snapshots(at path: String, name: String) -> [APFSSnapshot]? {
        let args = ["apfs", "listSnapshots", path, "-plist"]
        return (diskPlist(args)?["Snapshots"] as? [[String: Any]])?.compactMap {
            guard let label = ($0["SnapshotName"] ?? $0["Name"]) as? String else { return nil }
            return APFSSnapshot(name: label, volume: name, purgeable: $0["Purgeable"] as? Bool)
        }
    }

    let dataSnapshots = snapshots(at: dataRoot, name: dm("Daten"))
    let systemSnapshots = snapshots(at: "/", name: "macOS")
    let allSnapshots = dataSnapshots.flatMap { data in systemSnapshots.map { data + $0 } }

    let deleted = run("/usr/sbin/lsof", ["-nP", "+L1", "-F0pcftsDin"], allowEmptyExit: true).map { raw in
        var seen = Set<String>()
        return handles(raw).filter {
            $0.type == "REG" && $0.bytes >= mib && !$0.device.isEmpty && !$0.inode.isEmpty
        }.sorted { $0.bytes > $1.bytes }.filter { entry in
            seen.insert(entry.device + ":" + entry.inode).inserted
        }.prefix(40).map {
            OpenDeleted(path: readablePath($0.path), process: $0.process, bytes: $0.bytes)
        }
    }
    return SystemReading(volumes: volumes, snapshots: allSnapshots, deleted: deleted)
}

private struct ProcessCounter {
    let started: UInt64
    let written: UInt64
    let process: String
    let path: String
    let parent: Int32
}

final class ProcessSampler {
    private var counters: [Int32: ProcessCounter] = [:]
    private var lastTime: Int?
    private var lastTick: UInt64 = 0

    func sample(at: Int, free: Int64) -> Pulse {
        let estimate = proc_listallpids(nil, 0)
        let elapsed = lastTime.map { at - $0 }.flatMap { $0 > 0 && $0 <= 90 ? $0 : nil }
        lastTime = at
        guard estimate > 0 else {
            counters.removeAll()
            return Pulse(at: at, free: free, elapsed: nil, writers: [])
        }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 256)
        let bufferSize = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let count = pids.withUnsafeMutableBufferPointer { proc_listallpids($0.baseAddress, bufferSize) }
        var next: [Int32: ProcessCounter] = [:]
        for pid in pids.prefix(max(0, Int(count))) where pid > 0 {
            var usage = rusage_info_v2()
            guard read_process_usage(pid, &usage) == 0 else { continue }
            if let prior = counters[pid], prior.started == usage.ri_proc_start_abstime {
                next[pid] = ProcessCounter(started: prior.started, written: usage.ri_diskio_byteswritten,
                                           process: prior.process, path: prior.path, parent: prior.parent)
                continue
            }
            var name = [CChar](repeating: 0, count: 1024)
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            var short = proc_bsdshortinfo()
            _ = proc_name(pid, &name, UInt32(name.count))
            _ = proc_pidpath(pid, &path, UInt32(path.count))
            _ = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &short, Int32(MemoryLayout.size(ofValue: short)))
            next[pid] = ProcessCounter(started: usage.ri_proc_start_abstime, written: usage.ri_diskio_byteswritten,
                                       process: String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self),
                                       path: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self),
                                       parent: Int32(short.pbsi_ppid))
        }
        guard elapsed != nil, !counters.isEmpty else {
            lastTick = mach_absolute_time()
            counters = next
            return Pulse(at: at, free: free, elapsed: nil, writers: [])
        }
        func appOf(_ pid: Int32) -> String {
            var current = pid
            var bundle = ""
            for _ in 0..<12 {
                guard let entry = next[current] else { break }
                let path = entry.path.lowercased()
                let name = entry.process.lowercased()
                if path.contains("/codex.app/") || path.contains("/.codex/") || name == "codex" { return "Codex" }
                if path.contains("/.claude/") || path.contains("/claude.app/") || name == "claude" {
                    return "Claude"
                }
                if bundle.isEmpty, let app = entry.path.components(separatedBy: "/").first(where: { $0.hasSuffix(".app") }) {
                    bundle = String(app.dropLast(4))
                }
                if entry.parent <= 1 || entry.parent == current { break }
                if let parent = next[entry.parent], parent.started > entry.started { break }
                current = entry.parent
            }
            return bundle
        }
        let since = lastTick
        lastTick = mach_absolute_time()
        let writers = next.compactMap { pid, entry -> Writer? in
            var old = counters[pid].flatMap { $0.started == entry.started ? $0.written : nil }
            // A process that started after the previous sample wrote everything within this interval.
            // Any other unknown PID has no baseline, so its lifetime writes are not claimed.
            if old == nil, since > 0, entry.started > since { old = 0 }
            guard let old, entry.written > old, entry.written - old >= UInt64(mib) else { return nil }
            let amount = entry.written - old
            let app = appOf(pid)
            return Writer(pid: pid, process: entry.process.isEmpty ? "PID \(pid)" : entry.process,
                          app: app, written: amount,
                          processKey: SessionIdentity.bootTime().map { digest([String($0),String(pid),String(entry.started)]) },
                          cwd: amount >= 8 * UInt64(mib) || ["Claude","Codex","Xcode"].contains(app) ? workingDirectory(pid) : nil)
        }.sorted { $0.written > $1.written }
        counters = next
        return Pulse(at: at, free: free, elapsed: elapsed, writers: Array(writers.prefix(12)))
    }
}

func resolveOpenPaths(_ writers: [Writer]) -> [Writer] {
    let ids = writers.filter { $0.written >= 32 * UInt64(mib) }.prefix(6).map { String($0.pid) }
    guard !ids.isEmpty,
          let raw = run("/usr/sbin/lsof", ["-nP", "-a", "-p", ids.joined(separator: ","), "-F0pfatns"],
                        allowEmptyExit: true) else { return writers }
    let open = Dictionary(grouping: handles(raw).filter {
        ($0.access == "w" || $0.access == "u") && $0.type == "REG" && $0.path.hasPrefix("/")
    }, by: \.pid)
    return writers.map { writer in
        var item = writer
        if let candidates = open[writer.pid] {
            var seen = Set<String>()
            item.paths = candidates.sorted { $0.bytes > $1.bytes }.map { readablePath($0.path) }
                .filter { seen.insert($0).inserted }.prefix(4).map { $0 }
        }
        return item
    }
}

func workingDirectory(_ pid: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard process_cwd(pid, &buffer, buffer.count) == 0 else { return nil }
    let path = String(cString: buffer)
    return path.isEmpty || path == "/" ? nil : readablePath(path)
}

struct RunningProcess {
    let pid: Int32
    let name: String
    let path: String
    let cwd: String?
    var parent: Int32 = 0
}

struct OpenFile {
    let pid: Int32
    let process: String
    let path: String
    let writing: Bool
}

/// What is running right now and which files it holds. Used to keep active builds,
/// worktrees and images out of cleanup recommendations.
struct Activity {
    var processes: [RunningProcess] = []
    var open: [OpenFile] = []
    var processListRead = false
    var openFilesRead = false
    var at = epoch()
    /// Processes per device and inode, including mappings whose descriptor is already closed.
    /// Filled only on request. A renamed or unlinked file is still found here.
    var holders = [String:Set<Int32>]()

    func held(_ device: Int32,_ inode: UInt64) -> Bool {
        !(holders["\(device):\(inode)"] ?? []).subtracting([getpid()]).isEmpty
    }

    /// Everyone who has the object open, without this process.
    func holding(_ device: Int32,_ inode: UInt64) -> Set<Int32> { (holders["\(device):\(inode)"] ?? []).subtracting([getpid()]) }

    /// Everyone who works inside `path`, by folder, open file or because the program itself lies there.
    func working(in path: String) -> Set<Int32> {
        Set(processes.filter { p in p.cwd.map { isUnder($0,path) } == true || isUnder(readablePath(p.path),path) }.map(\.pid) +
            open.filter { isUnder($0.path,path) }.map(\.pid)).subtracting([getpid()])
    }

    /// Names a person knows: the app around a program, or around the one that started it. At most three.
    func names(_ pids: Set<Int32>) -> [String] {
        let byID = Dictionary(processes.map { ($0.pid,$0) },uniquingKeysWith:{ a,_ in a })
        func name(_ pid: Int32) -> String? {
            var at = pid
            for _ in 0..<12 {
                if at == getpid() { return "DiskMoth" }
                guard let p = byID[at] else { break }
                if let app = p.path.split(separator:"/").first(where:{ $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
                at = p.parent
                if at <= 1 { break }
            }
            return byID[pid]?.name ?? open.first { $0.pid == pid }?.process
        }
        return Array(Set(pids.compactMap(name)).filter { !$0.isEmpty }.sorted().prefix(3))
    }

    static func capture(under roots: [String], deadline: Date? = nil, objects: Bool = false) -> Activity {
        var activity = Activity()
        let estimate = proc_listallpids(nil, 0)
        if estimate > 0 {
            var pids = [pid_t](repeating: 0, count: Int(estimate) + 256)
            let size = Int32(pids.count * MemoryLayout<pid_t>.stride)
            let count = pids.withUnsafeMutableBufferPointer { proc_listallpids($0.baseAddress, size) }
            activity.processListRead = count > 0 && Int(count) < pids.count
            for pid in pids.prefix(max(0, Int(count))) where pid > 0 {
                var name = [CChar](repeating: 0, count: 1024)
                var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
                _ = proc_name(pid, &name, UInt32(name.count))
                _ = proc_pidpath(pid, &path, UInt32(path.count))
                var short = proc_bsdshortinfo()
                _ = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &short, Int32(MemoryLayout.size(ofValue: short)))
                activity.processes.append(RunningProcess(pid: pid, name: String(cString: name),
                                                         path: String(cString: path), cwd: workingDirectory(pid), parent: Int32(bitPattern: short.pbsi_ppid)))
            }
        }
        let seconds = min(12,deadline?.timeIntervalSinceNow ?? 12)
        guard !roots.isEmpty, seconds > 0,
              let result = execute("/usr/sbin/lsof", ["-nP", objects ? "-F0pcfatDin":"-F0pcfatn"], timeout:seconds) else { return activity }
        activity.openFilesRead = result.status == 0 && !result.output.isEmpty
        let watched = Set(roots)
        func matches(_ path: String) -> Bool {
            if watched.count < 24 { return watched.contains { isUnder(path,$0) } }
            var part = path[...]
            while !part.isEmpty {
                if watched.contains(String(part)) { return true }
                guard let separator = part.lastIndex(of:"/") else { break }
                part = part[..<separator]
            }
            return watched.contains("/")
        }
        for handle in handles(result.output) where handle.type == "REG" || handle.type == "DIR" {
            if objects, handle.type == "REG" {
                // The object counts even without a path. An entry without an object could be any file.
                if handle.device.hasPrefix("0x"), let device = UInt32(handle.device.dropFirst(2),radix:16), let inode = UInt64(handle.inode) {
                    activity.holders["\(Int32(bitPattern:device)):\(inode)",default:[]].insert(handle.pid)
                } else if handle.pid != getpid() { activity.openFilesRead = false }
            }
            guard handle.path.hasPrefix("/") else { continue }
            let path = readablePath(handle.path)
            guard matches(path) else { continue }
            activity.open.append(OpenFile(pid: handle.pid, process: handle.process, path: path,
                                          writing: handle.access == "w" || handle.access == "u"))
        }
        return activity
    }

    func isRunning(_ names: [String]) -> Bool {
        processes.contains { process in
            names.contains { process.name == $0 || process.path.hasSuffix("/" + $0) || process.path.contains("/" + $0 + ".app/")
                || ($0.hasSuffix(".app") && process.path.contains("/" + $0 + "/")) }
        }
    }

    /// Processes that work inside `path`: by working directory or by an open file.
    func users(of path: String) -> [String] {
        var seen = Set<Int32>()
        var result: [String] = []
        let own = getpid()
        for process in processes where process.pid != own {
            if let cwd = process.cwd, isUnder(cwd, path), seen.insert(process.pid).inserted {
                result.append(dm("\(process.name) (PID \(process.pid)) hat dort sein Arbeitsverzeichnis"))
            }
        }
        for file in open where file.pid != own && isUnder(file.path, path) && seen.insert(file.pid).inserted {
            result.append(dm("\(file.process) (PID \(file.pid)) hält dort Dateien geöffnet"))
        }
        return result
    }
}
