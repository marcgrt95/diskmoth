import Foundation

/// Runs off the capacity clock, UI and database used for job protection.
final class HealthTimeline {
    private let queue = DispatchQueue(label:"diskmoth.load",qos:.utility, autoreleaseFrequency: .workItem)
    private let folder: URL
    private var history: HealthHistory?
    private var samples = [HealthFrame]()
    private var analysis = HealthAnalysis()
    private var stopped = false
    private var restored = false
    private var visible = true

    // Keep the latest menu reading and all unsaved frames. Reload the
    // timeline from its journal when the window opens, even between ticks.
    func setVisible(_ value: Bool) {
        queue.async { [self] in
            guard !stopped, visible != value else { return }
            visible = value
            if !visible {
                restored = false
                samples = backlog.pending.isEmpty ? Array(samples.suffix(1)) : backlog.pending
            } else if let last = samples.last {
                flush(now:last.at)
            }
            emit()
        }
    }

    private func emit() {
        let snapshot = samples
        let failed = !backlog.pending.isEmpty
        DispatchQueue.main.async { [update] in update(snapshot,failed) }
    }
    private var retryAfter = 0.0
    private var retryDelay = 5.0
    private var backlog = HealthBacklog()
    private let update: ([HealthFrame], Bool) -> Void

    init(folder: URL, update: @escaping ([HealthFrame], Bool) -> Void) {
        self.folder = folder
        self.update = update
    }

    func observe(_ sample: HealthSample) {
        queue.async { [self] in
            guard !stopped else { return }
            let frame = analysis.observe(sample)
            backlog.enqueue(frame)
            if ProcessInfo.processInfo.systemUptime >= retryAfter {
                flush(now:frame.at)
            }
            if visible || !backlog.pending.isEmpty {
                samples.append(frame)
                samples = HealthFrame.compact(samples,now:frame.at)
            } else { samples = [frame] }
            emit()
        }
    }

    private func flush(now: Int) {
        do {
            if history == nil { history = try HealthHistory(folder,write:true) }
            guard let store = history else { return }
            if visible && !restored {
                let cutoff = samples.first?.at ?? now
                samples = try store.chart(now:now).filter { $0.at < cutoff } + samples
                restored = true
            }
            try backlog.drain { try store.record($0) }
            retryAfter = 0
            retryDelay = 5
        } catch {
            history = nil
            retryAfter = ProcessInfo.processInfo.systemUptime + retryDelay
            retryDelay = min(60,2 * retryDelay)
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            if let last = samples.last, !backlog.pending.isEmpty { flush(now:last.at) }
            history = nil
        }
    }
}

struct HealthBacklog {
    private(set) var pending = [HealthFrame]()

    mutating func enqueue(_ frame: HealthFrame) {
        pending.append(frame)
        if pending.count > 60 {
            pending.removeFirst()
            pending[0].gap = true
        }
    }

    mutating func drain(_ write: (HealthFrame) throws -> Void) rethrows {
        while let first = pending.first {
            try write(first)
            pending.removeFirst()
        }
    }
}

/// Each payload carries only new frames plus the keys still in the chart.
/// Switches to other pages release the chart cache in WebKit.
struct HealthPanel: Encodable {
    let order: [Int]
    let samples: [HealthFrame]
    let stale, menu, saveFailed: Bool

    init(_ frames: [HealthFrame], known: Set<Int>, expanded: Bool, menu: Bool, saveFailed: Bool, now: Int) {
        let visible = expanded ? frames[...] : frames.suffix(1)
        order = visible.map(\.at)
        samples = visible.filter { !known.contains($0.at) }
        stale = visible.last.map { now < $0.at || now - $0.at > HealthHistory.freshness } ?? true
        self.menu = menu
        self.saveFailed = saveFailed
    }
}
