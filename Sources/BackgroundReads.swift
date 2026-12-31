import Foundation

/// One timeline for both background readers. Reserve at most a MiB per turn.
/// Only the reservation is locked. No lock is held during a pause, I/O or cancellation.
final class BackgroundReads: @unchecked Sendable {
    static let shared = BackgroundReads(start:ProcessInfo.processInfo.systemUptime)
    private let start: Double?
    init(start: Double? = nil) { self.start = start }

    func rate(at now: Double) -> Int {
        guard let start else { return 32 }
        return now-start < 45 ? 2 : 4
    }
    static let block = 1 << 20
    private let lock = NSLock()
    private var next = 0.0
    private var hidden = false

    // Only the app monitor participates. CLI, foreground verification and
    // confirmed operations never run on this shared preview timeline.
    func setHidden(_ value: Bool) {
        lock.lock()
        hidden = value
        lock.unlock()
    }

    func reserve(_ bytes: Int, now: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        let start = max(now,next)
        // An alias probe asks for only 16 bytes but opens a file and can
        // fault an entire page. Bound the number of these operations too.
        let charge = max(bytes,16 * 1024)
        let limit = hidden ? Self.block / 2 : rate(at:start) * Self.block
        next = start + Double(charge)/Double(limit)
        return start-now
    }

    // Include physical reads from directory walks, APFS and read-ahead.
    // Sample at most ten times per second per process. Never sleep under lock.
    struct Feedback {
        var time: Double?, bytes: UInt64 = 0, until = 0.0
        mutating func update(now: Double, read: UInt64) {
            defer { time = now; bytes = read }
            guard let last = time, now > last, read >= bytes else {
                until = now
                return
            }
            until = max(now, max(last,until) + Double(read-bytes)/Double(8 * BackgroundReads.block))
        }
    }
    private var feedback = Feedback()
    private var footprint: UInt64 = 0
    final class Allowance {
        private var ceiling: UInt64?
        private(set) var exceeded = false
        func permits(_ bytes: UInt64) -> Bool {
            if ceiling == nil { ceiling = max(512 << 20, min(bytes, 768 << 20) + (192 << 20)) }
            if bytes >= (ceiling ?? 0) { exceeded = true }
            return !exceeded
        }
    }

    @discardableResult func checkpoint(_ allowance: Allowance? = nil) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if now - (feedback.time ?? -1) >= 0.1 {
            var usage = rusage_info_v2()
            if read_process_usage(getpid(),&usage) == 0 {
                feedback.update(now:now,read:usage.ri_diskio_bytesread)
                footprint = usage.ri_phys_footprint
            }
        }
        let wait = feedback.until-now
        let room = allowance?.permits(footprint) ?? true
        lock.unlock()
        if wait > 0 { Thread.sleep(forTimeInterval:min(0.5,wait)) }
        return room
    }

    func pace(_ bytes: Int) {
        checkpoint()
        let delay = reserve(bytes,now:ProcessInfo.processInfo.systemUptime)
        if delay > 0 { Thread.sleep(forTimeInterval:delay) }
    }

    // Scoped to the synchronous stack preview only. A CLI, dialog or final
    // verification on another queue must never inherit the automatic budget.
    struct Preview {
        let cancelled: () -> Bool
        let pace: (Int) -> Void
        let comparisons = PreviewComparisons()
    }
    @TaskLocal static var preview: Preview?

    static func read(_ fd: Int32,_ ptr: UnsafeMutableRawPointer,_ bytes: Int,_ offset: Int64) -> Int {
        guard let preview else { return pread(fd,ptr,bytes,offset) }
        let amount = min(block,bytes)
        if preview.cancelled() { errno = ECANCELED; return -1 }
        preview.pace(amount)
        if preview.cancelled() { errno = ECANCELED; return -1 }
        return pread(fd,ptr,amount,offset)
    }
}
