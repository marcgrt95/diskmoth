import Foundation

/// Only automatic work is staged. Measuring capacity, ownership, FSEvents,
/// job protection and explicit user requests never wait for these slots.
/// The monitor schedules one next slot relative to the previous callback.
/// A stalled queue or wake from sleep cannot release all tasks at once.
struct StartupWork {
    enum Stage: CaseIterable {
        case panel, advice, stacks, twins, simulators, maintenance
        var delay: Double {
            switch self {
            case .panel: return 2
            case .advice: return 3
            case .stacks: return 4
            case .twins: return 6
            case .simulators: return 5
            case .maintenance: return 4
            }
        }
    }

    private var remaining = Stage.allCases
    var next: Stage? { remaining.first }
    func pending(_ stage: Stage) -> Bool { remaining.contains(stage) }
    mutating func complete(_ stage: Stage) { remaining.removeAll { $0 == stage } }
    // A scan can still fail. Keep its dependents pending and let independent
    // maintenance pass them rather than dropping the restored inventory.
    mutating func release(_ stage: Stage, scanning: Bool) -> Bool {
        guard pending(stage) else { return false }
        complete(stage)
        if scanning && stage != .panel && stage != .maintenance {
            remaining.append(stage)
            return false
        }
        return true
    }
    // A fresh inventory invalidates each derived preview once. Preserve
    // pending ownership-independent work and coalesce repeated scans.
    mutating func afterInventory() {
        let derived: [Stage] = [.stacks, .twins, .simulators]
        remaining.removeAll { derived.contains($0) }
        remaining.append(contentsOf:derived)
    }
    mutating func finish() { remaining.removeAll() }

    // Cold caches must not monopolize the scan queue. A version bump that
    // doesn't change ProjectSample or the labels can reuse the previous keys.
    static let chartSchema = "45"
}
