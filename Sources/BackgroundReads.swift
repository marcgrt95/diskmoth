import Foundation

/// One timeline for both background readers. Reserve at most a MiB per turn.
/// Only the reservation is locked. No lock is held during a pause, I/O or cancellation.
final class BackgroundReads: @unchecked Sendable {
    static let shared = BackgroundReads(start:ProcessInfo.processInfo.systemUptime)
    private let start: Double?
    init(start: Double? = nil) { self.start = start }

    func rate(at now: Double) -> Int {
        guard let start else { return 32 }
        return now-start < 20 ? 8 : now-start < 45 ? 16 : 32
    }
    static let block = 1 << 20
    private let lock = NSLock()
    private var next = 0.0

    func reserve(_ bytes: Int, now: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        let start = max(now,next)
        // An alias probe asks for only 16 bytes but opens a file and can
        // fault an entire page. Bound the number of these operations too.
        let charge = max(bytes,16 * 1024)
        next = start + Double(charge)/Double(rate(at:start) * Self.block)
        return start-now
    }

    func pace(_ bytes: Int) {
        let delay = reserve(bytes,now:ProcessInfo.processInfo.systemUptime)
        if delay > 0 { Thread.sleep(forTimeInterval:delay) }
    }

    // Scoped to the synchronous stack preview only. A CLI, dialog or final
    // verification on another queue must never inherit the automatic budget.
    struct Preview {
        let cancelled: () -> Bool
        let pace: (Int) -> Void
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
