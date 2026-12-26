import Foundation

/// Counts from the scanner's existing file metadata. No file opens, identifiers,
/// paths, messages, compression probes or archive writes.
struct SessionStorage: Codable {
    static let roots = [".codex/sessions":"codex", ".codex/archived_sessions":"codex", ".claude/projects":"claude"]
    static let threshold: Int64 = 100_000_000

    struct LargeLog: Codable {
        let minimumBytes: Int64
        let ageWeeks: Int?
        let compressed: Bool
    }

    var files = 0, compressedFiles = 0, olderPlainFiles = 0, largeFiles = 0
    var bytes: Int64 = 0, compressedBytes: Int64 = 0, olderPlainBytes: Int64 = 0, otherBytes: Int64 = 0
    var largest = [LargeLog]()
    var archiveStatus = "managed_only"

    private mutating func limit() {
        largest.sort {
            if $0.minimumBytes != $1.minimumBytes { return $0.minimumBytes > $1.minimumBytes }
            if $0.compressed != $1.compressed { return !$0.compressed }
            return ($0.ageWeeks ?? -1) > ($1.ageWeeks ?? -1)
        }
        if largest.count > 5 { largest.removeLast(largest.count - 5) }
    }

    mutating func record(tool: String, name: String, allocated: Int64, logical: Int64,
                         changed: Int, now: Int, singleLink: Bool) {
        let lower = name.lowercased()
        let compressed = lower.hasSuffix(".jsonl.zst") || lower.hasSuffix(".jsonl.gz") ||
            (tool == "codex" && lower.hasPrefix("rollout-") && lower.hasSuffix(".zst"))
        guard compressed || lower.hasSuffix(".jsonl") else { otherBytes += allocated; return }
        let age = changed > 0 && changed <= now ? (now - changed)/86400 : nil
        files += 1
        bytes += allocated
        if compressed {
            compressedFiles += 1
            compressedBytes += allocated
        } else if (age ?? -1) >= 30 && singleLink && logical > 0 && logical <= allocated {
            olderPlainFiles += 1
            olderPlainBytes += allocated
        }
        if allocated >= Self.threshold {
            largeFiles += 1
            let step: Int64 = 10_000_000
            largest.append(.init(minimumBytes:allocated/step*step,ageWeeks:age.map { $0/7 },compressed:compressed))
            limit()
        }
    }

    mutating func merge(_ other: Self) {
        files += other.files
        bytes += other.bytes
        compressedFiles += other.compressedFiles
        compressedBytes += other.compressedBytes
        olderPlainFiles += other.olderPlainFiles
        olderPlainBytes += other.olderPlainBytes
        otherBytes += other.otherBytes
        largeFiles += other.largeFiles
        largest += other.largest
        limit()
    }
}
