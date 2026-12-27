import Darwin
import Foundation
import IOKit

/// A missing reading is not a measured zero. Percentages use the whole machine,
/// rates are bytes per second and all other sizes are bytes.
struct HealthSample: Codable {
    var at: Int
    var free: Int64
    var elapsed: Double?
    var cpu: Double?
    var gpu: Double?
    var readPerSecond: Double?
    var writePerSecond: Double?
    var memoryUsed: Int64?
    var memoryTotal: Int64?
    var swapUsed: Int64?
    var swapTotal: Int64?
    var pressure: String?
    var thermal: String?
    var processes: [HealthProcess] = []
    var processCount = 0
    var unreadable = 0
    var skippedDirectories = 0
}

struct HealthProcess: Codable {
    var pid: Int32
    var processKey: String?
    var process: String
    var app: String
    var project: String?
    var worktree: String?
    var sessionID: String?
    var sessionClient: String?
    var sessionState: String?
    var attribution: String?
    var cpu: Double?
    var readPerSecond: Double?
    var writePerSecond: Double?
    var footprint: Int64?
    var isListener: Bool?
    var lastStepAt: Int?
}

private func rate(_ value: UInt64, _ previous: UInt64, _ elapsed: Double) -> Double? {
    guard elapsed > 0, value >= previous else { return nil }
    return Double(value - previous) / elapsed
}

struct HealthHost {
    struct Ticks {
        let user, system, idle, nice: UInt32

        func busy(since old: Self) -> Double? {
            // Mach exports wrapping 32-bit counters, one for each state.
            let active = Double(user &- old.user) + Double(system &- old.system) + Double(nice &- old.nice)
            let total = active + Double(idle &- old.idle)
            guard total > 0 else { return nil }
            return 100 * active / total
        }
    }

    struct Disk {
        let read, written: UInt64
    }

    var at: Int
    var continuous: UInt64
    var ticks: Ticks?
    var disks: [UInt64:Disk] = [:]
    static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom > 0 else { return 0 }
        return Double(info.numer) / Double(info.denom) / 1e9
    }()

    /// Discard rates across sleep, clock changes, long gaps and device changes.
    /// The new reading is still a valid baseline for the next interval.
    func interval(since previous: Self?, awake: UInt64, into sample: inout HealthSample) {
        guard let previous, continuous > previous.continuous, at > previous.at else { return }
        let seconds = Double(awake) * Self.secondsPerTick
        let wall = Double(continuous - previous.continuous) * Self.secondsPerTick
        guard seconds > 0, seconds <= 90, abs(seconds - wall) < 0.5,
              abs(wall - Double(at - previous.at)) < 2 else { return }
        sample.elapsed = seconds
        if let old = previous.ticks { sample.cpu = ticks?.busy(since:old) }
        guard !disks.isEmpty, disks.count == previous.disks.count else { return }
        var read = 0.0, written = 0.0
        for (id, disk) in disks {
            guard let prior = previous.disks[id],
                  let r = rate(disk.read,prior.read,seconds),
                  let w = rate(disk.written,prior.written,seconds) else { return }
            read += r
            written += w
        }
        sample.readPerSecond = read
        sample.writePerSecond = written
    }

    /// Fetch only the requested dictionary. Never keep drivers alive between
    /// snapshots or enumerate volume names and serial numbers.
    private static func services(_ kind: String, _ key: String, visit: (io_service_t,[String:Any]) -> Void) {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching(kind),
              IOServiceGetMatchingServices(kIOMainPortDefault,matching,&iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            if let values = IORegistryEntryCreateCFProperty(service,key as CFString,nil,0)?
                .takeRetainedValue() as? [String:Any] { visit(service,values) }
        }
    }

    /// Disk images also publish IOBlockStorageDriver statistics. Their bytes
    /// already reach the backing drive. RAM disks are not physical drives either.
    private static func physical(_ driver: io_service_t) -> Bool {
        var device: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(driver,kIOServicePlane,&device) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(device) }
        guard let ports = IORegistryEntryCreateCFProperty(device,"Protocol Characteristics" as CFString,nil,0)?
            .takeRetainedValue() as? [String:Any],
            let location = ports["Physical Interconnect Location"] as? String,
            ["Internal","External","Internal/External"].contains(location) else { return false }
        return ports["Physical Interconnect"] as? String != "Virtual Interface"
    }

    mutating func read(into sample: inout HealthSample) {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_,host) }
        var cpu = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue:cpu) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to:&cpu) { ptr in
            ptr.withMemoryRebound(to:integer_t.self,capacity:Int(count)) {
                host_statistics(host,HOST_CPU_LOAD_INFO,$0,&count)
            }
        }
        if result == KERN_SUCCESS {
            let (user,system,idle,nice) = cpu.cpu_ticks
            ticks = Ticks(user:user,system:system,idle:idle,nice:nice)
        }
        sample.memoryTotal = Int64(exactly:ProcessInfo.processInfo.physicalMemory)
        var vm = vm_statistics64_data_t()
        count = mach_msg_type_number_t(MemoryLayout.size(ofValue:vm) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to:&vm) { ptr in
            ptr.withMemoryRebound(to:integer_t.self,capacity:Int(count)) {
                host_statistics64(host,HOST_VM_INFO64,$0,&count)
            }
        }
        if status == KERN_SUCCESS, let total = sample.memoryTotal {
            // Anonymous pages exclude the file cache. Count the physical size
            // of the compressor, not the uncompressed pages it represents.
            let pages = Int64(vm.internal_page_count) - Int64(vm.purgeable_count)
                + Int64(vm.wire_count) + Int64(vm.compressor_page_count)
            let used = pages * Int64(vm_kernel_page_size)
            if used > 0 && used <= total { sample.memoryUsed = used }
        }
        var level: Int32 = 0
        var size = MemoryLayout.size(ofValue:level)
        if sysctlbyname("kern.memorystatus_vm_pressure_level",&level,&size,nil,0) == 0 {
            sample.pressure = [1:"normal",2:"warning",4:"critical"][level]
        }
        var swap = xsw_usage()
        size = MemoryLayout.size(ofValue:swap)
        if sysctlbyname("vm.swapusage",&swap,&size,nil,0) == 0, swap.xsu_used <= swap.xsu_total {
            sample.swapUsed = Int64(exactly:swap.xsu_used)
            sample.swapTotal = Int64(exactly:swap.xsu_total)
        }
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: sample.thermal = "nominal"
        case .fair: sample.thermal = "fair"
        case .serious: sample.thermal = "serious"
        case .critical: sample.thermal = "critical"
        @unknown default: break
        }
        Self.services("IOBlockStorageDriver","Statistics") { service, values in
            var id: UInt64 = 0
            guard Self.physical(service), IORegistryEntryGetRegistryEntryID(service,&id) == KERN_SUCCESS,
                  let read = values["Bytes (Read)"] as? UInt64,
                  let written = values["Bytes (Write)"] as? UInt64 else { return }
            disks[id] = Disk(read:read,written:written)
        }
        Self.services("IOAccelerator","PerformanceStatistics") { _, values in
            if let load = values["Device Utilization %"] as? Double, (0...100).contains(load) {
                sample.gpu = max(sample.gpu ?? 0,load)
            }
        }
    }
}

/// Only the local session ID and project labels leave the sampler. A hook's
/// registering process may be gone long before its work finishes.
struct HealthJob {
    let id: String
    let client: String
    let root: ProjectRoot
    let pid: Int32
    let start: UInt64?
    let state: String
    var openStep: Int?
    var lastStep: Int?
    var registeredAt: Int?

    static func read(_ db: AgentStore, at: Int, tracking: Set<String>) throws -> [HealthJob] {
        guard tracking.count <= 256 else { throw AgentError.store }
        let ids = Array(tracking)
        let extra = ids.isEmpty ? "" : " OR id IN (" + ids.map { _ in "?" }.joined(separator:",") + ")"
        let rows = try db.rows("""
            WITH selected AS (
                SELECT id,pid,processStart,client,startedAt,heartbeatAt,endedAt,state
                FROM sessions WHERE endedAt IS NULL\(extra) LIMIT 257
            )
            SELECT s.id,s.pid,s.processStart,s.client,t.canonicalPath,t.device,t.inode,s.startedAt,
                   s.heartbeatAt,s.endedAt,s.state,
                   max(CASE WHEN k.endedAt IS NULL THEN k.startedAt END),max(k.startedAt),max(k.endedAt)
            FROM selected s JOIN session_roots t ON t.sessionID=s.id JOIN runs r ON r.sessionID=s.id
            LEFT JOIN run_steps k ON k.runID=r.id AND k.basis='hook'
            GROUP BY s.id
            """,ids)
        // Never resolve an ambiguous match using a truncated list.
        guard rows.count <= 256 else { throw AgentError.store }
        return rows.compactMap { row -> HealthJob? in
            guard sessionKey(row[0]), row[0].hasPrefix("S_"), let pid = Int32(row[1]), pid > 0,
                  ["codex","claude"].contains(row[3]),
                  let root = ProjectRoot(row[4]), root.path == row[4],
                  let stamp = DirectoryStamp.read(root.path), String(stamp.device) == row[5],
                  String(stamp.inode) == row[6], let start = Int(row[7]), start > 0, start <= at,
                  let heartbeat = Int(row[8]) else { return nil }
            let state: String
            if row[9].isEmpty {
                let fresh = row[10] == "active" && heartbeat >= start && heartbeat <= at && at - heartbeat < 300
                state = fresh ? "active" : "uncertain"
            } else {
                guard let end = Int(row[9]), end >= start, end <= at, tracking.contains(row[0]) else { return nil }
                state = "finished"
            }
            // The first PreToolUse can itself trigger registration. Its hook
            // timestamp precedes the CLI round trip. Ignore older queued events.
            func observed(_ value: String) -> Int? {
                Int(value).flatMap { (max(1,start - 5)...at).contains($0) ? $0 : nil }
            }
            return HealthJob(id:row[0],client:row[3],root:root,pid:pid,start:UInt64(row[2]),state:state,
                openStep:observed(row[11]),lastStep:[observed(row[12]),observed(row[13])].compactMap { $0 }.max(),
                registeredAt:start)
        }
    }
}

struct HealthAttribution {
    private(set) var sessions: [String:String] = [:]

    /// Use a validated parent before a contextual hint. Retain the identity of
    /// a child seen under a wrapper if the wrapper later exits and launchd adopts it.
    mutating func apply(_ batch: ProcessBatch, to sample: inout HealthSample, jobs: [HealthJob]?,
                        roots: [Int32:ProjectRoot], cores: Int) {
        var retained: [String:String] = [:]
        let open = (jobs ?? []).filter { $0.state != "finished" }
        let owners = Dictionary(grouping:open,by:\.pid)
        let byPath = Dictionary(grouping:open,by:{ $0.root.path })
        let byID = Dictionary(uniqueKeysWithValues:(jobs ?? []).map { ($0.id,$0) })
        sample.processCount = batch.count
        sample.unreadable = max(0,batch.count - batch.current.count)
        sample.processes.reserveCapacity(batch.current.count)
        for (pid, counter) in batch.current {
            let ids = batch.lineage(pid)
            let app = batch.appOf(ids)
            let process = counter.process.isEmpty ? app : counter.process
            var item = HealthProcess(pid:pid,processKey:counter.processKey,process:process,app:app,
                                     footprint:Int64(exactly:counter.footprint))
            if let elapsed = sample.elapsed, batch.tick > batch.since,
               let old = batch.baseline(pid,counter) {
                if cores > 0, counter.user >= old.user, counter.system >= old.system {
                    // Mach absolute ticks on both Intel and Apple silicon.
                    let used = Double(counter.user - old.user) + Double(counter.system - old.system)
                    item.cpu = min(100, 100 * used / Double(batch.tick - batch.since) / Double(cores))
                }
                item.readPerSecond = rate(counter.read,old.read,elapsed)
                item.writePerSecond = rate(counter.written,old.written,elapsed)
            }
            let root = ids.lazy.compactMap { roots[$0] }.first
            if let root {
                item.project = root.name
                item.worktree = root.worktree
                item.attribution = roots[pid] != nil ? "cwd" : "ancestor"
            }
            // A busy store has supplied no evidence about the end of a run.
            // Keep a previous strong binding only while the same process lives.
            if let key = item.processKey, let prior = sessions[key],
               jobs == nil || byID[prior]?.state == "uncertain" {
                retained[key] = prior
            }
            var candidate: HealthJob?
            var evidence = "session"
            var ambiguous = false
            if !owners.isEmpty {
                // A nested wrapper wins over its callers. Only CWD evidence
                // inside this subtree may distinguish sessions on a shared PID.
                var local: ProjectRoot?
                for owner in ids {
                    if local == nil { local = roots[owner] }
                    guard let jobs = owners[owner], let parent = batch.current[owner] else { continue }
                    let eligible = jobs.filter { $0.start == parent.started }
                    guard !eligible.isEmpty else { continue }
                    let matches = eligible.filter { local == nil || $0.root.path == local?.path }
                    guard matches.count == 1, let nearest = matches.first else { ambiguous = true; break }
                    // A long-lived MCP host can have children from earlier calls.
                    if owner != pid, let registered = nearest.registeredAt,
                       (counter.startedAt ?? 0) < registered { continue }
                    if nearest.state == "active" { candidate = nearest }
                    else { ambiguous = true }
                    break
                }
            }
            if !ambiguous, candidate == nil, let key = counter.processKey,
               let id = sessions[key], let prior = byID[id], prior.state != "uncertain" {
                if let root, root.path != prior.root.path { ambiguous = true }
                else { candidate = prior }
            }
            if !ambiguous, candidate == nil, let direct = roots[pid], let matching = byPath[direct.path],
               ["Codex","Claude"].contains(app) {
                // A shared server or an old shell in the same checkout does not
                // become part of a new step merely because it is still running.
                let sameClient = matching.filter { $0.client == app.lowercased() }
                if sameClient.count > 1 { ambiguous = true }
                else if let job = sameClient.first, job.state == "active", let open = job.openStep,
                        let born = counter.startedAt, born >= open, born <= sample.at {
                    candidate = job
                    evidence = "step"
                }
            }
            if ambiguous {
                item.attribution = "ambiguous"
            } else if let job = candidate {
                item.project = job.root.name
                item.worktree = job.root.worktree
                item.sessionID = job.id
                item.sessionClient = job.client.capitalized
                item.sessionState = job.state
                item.attribution = evidence
                item.lastStepAt = job.lastStep
                if evidence == "session", job.pid != pid, let key = item.processKey {
                    retained[key] = job.id
                }
            }
            sample.processes.append(item)
        }
        sessions = retained
    }
}

/// A CWD lookup has to traverse the filesystem. Cap new lookups, reuse writer
/// observations, and skip recently unproductive checks on the same process.
/// Never reuse a previous path as evidence for this interval.
struct HealthDirectories {
    private var misses: [Int32:Int] = [:]
    private var cursor: Int32 = 0
    private(set) var skipped = 0
    static let budget = 64

    mutating func read(_ batch: ProcessBatch, writers: [Writer], at: Int,
                       cwd: (Int32) -> String? = workingDirectory,
                       start: (Int32) -> String? = SessionGuard.processStart) -> [Int32:ProjectRoot] {
        let known = Dictionary(uniqueKeysWithValues:writers.compactMap { writer in
            writer.cwd.map { (writer.pid,$0) }
        })
        var next: [Int32:Int] = [:]
        var candidates: [(pid:Int32,cpu:Double,io:Double)] = []
        for (pid,counter) in batch.current where counter.own && known[pid] == nil {
            guard !counter.path.hasPrefix("/System/Library/"), !counter.path.hasPrefix("/usr/libexec/") else { continue }
            let old = batch.baseline(pid,counter)
            func growth(_ current: UInt64, _ last: UInt64?) -> Double {
                guard let last, last < current else { return 0 }
                return Double(current - last)
            }
            let cpu = growth(counter.user,old?.user) + growth(counter.system,old?.system)
            let io = growth(counter.read,old?.read) + growth(counter.written,old?.written)
            if let old, old.started == counter.started, old.image == counter.image,
               let last = misses[pid], at >= last, at - last < 60,
               cpu * HealthHost.secondsPerTick < 0.1, io < 65536 {
                next[pid] = last
                continue
            }
            candidates.append((pid,cpu,io))
        }
        // Reserve at least half the budget for a round robin. A permanently
        // busy group must not hide a small quiet process with a larger PID.
        var selected = Set<Int32>()
        if candidates.count > Self.budget {
            let cpu = candidates.filter { $0.cpu > 0 }.sorted { $0.cpu > $1.cpu }
            let io = candidates.filter { $0.io > 0 }.sorted { $0.io > $1.io }
            selected.formUnion(cpu.prefix(Self.budget / 4).map(\.pid))
            selected.formUnion(io.prefix(Self.budget / 4).map(\.pid))
            let rest = candidates.map(\.pid).filter { !selected.contains($0) }.sorted { a,b in
                if (a > cursor) != (b > cursor) { return a > cursor }
                return a < b
            }
            let turn = rest.prefix(Self.budget - selected.count)
            selected.formUnion(turn)
            if let last = turn.last { cursor = last }
        } else {
            selected.formUnion(candidates.map(\.pid))
        }
        skipped = candidates.count - selected.count
        selected.formUnion(known.keys.filter { batch.current[$0]?.own == true })
        var roots: [Int32:ProjectRoot] = [:]
        for pid in selected {
            guard let counter = batch.current[pid], let path = known[pid] ?? cwd(pid),
                  let root = ProjectRoot(path), start(pid) == String(counter.started) else {
                next[pid] = at
                continue
            }
            roots[pid] = root
        }
        misses = next
        return roots
    }
}

/// Confined to CapacityRecorder's serial process queue. All host and process
/// rates use the same awake interval and the existing writer sampler's PID list.
final class HealthProbe {
    private let folder: URL?
    private let sampler = ProcessSampler()
    private var previous: HealthHost?
    private var attribution = HealthAttribution()
    private var directories = HealthDirectories()

    init(folder: URL? = nil) { self.folder = folder }

    func sample(at: Int, free: Int64) -> (Pulse,HealthSample) {
        var sample = HealthSample(at:at,free:free)
        var host = HealthHost(at:at,continuous:mach_continuous_time())
        host.read(into:&sample)
        let (pulse,batch) = sampler.inspect(at:at,free:free)
        if batch.tick > batch.since {
            host.interval(since:previous,awake:batch.tick - batch.since,into:&sample)
        }
        previous = host

        let roots = directories.read(batch,writers:pulse.writers,at:at)
        sample.skippedDirectories = directories.skipped
        let jobs = folder.flatMap {
            try? HealthJob.read(AgentStore($0),at:at,tracking:Set(attribution.sessions.values))
        }
        attribution.apply(batch,to:&sample,jobs:jobs,roots:roots,cores:ProcessInfo.processInfo.activeProcessorCount)

        // Inspect only a few of the largest potential development servers. No
        // socket addresses, ports, arguments or environment are collected.
        let servers: Set<String> = ["node","bun","deno","python","python3","java","ruby","php","dotnet","next-server","vite"]
        let candidates = sample.processes.indices.filter { index in
            let item = sample.processes[index]
            return item.project != nil && batch.current[item.pid]?.own == true && servers.contains(item.process.lowercased())
        }.sorted { (sample.processes[$0].footprint ?? 0) > (sample.processes[$1].footprint ?? 0) }
        for index in candidates.prefix(12) {
            let pid = sample.processes[index].pid
            guard let counter = batch.current[pid] else { continue }
            let state = sp_tcp_listener(pid,counter.started)
            if state >= 0 { sample.processes[index].isListener = state == 1 }
        }
        return (pulse,sample)
    }
}
