import Foundation

/// One timeline for both background readers. Reserve at most a MiB per turn.
/// Only the reservation is locked. No lock is held during a pause, I/O or cancellation.
final class BackgroundReads: @unchecked Sendable {
    static let shared = BackgroundReads()
    static let block = 1 << 20
    private let lock = NSLock()
    private var next = 0.0

    func reserve(_ bytes: Int, now: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        let start = max(now,next)
        next = start + Double(bytes)/Double(32 * Self.block)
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
