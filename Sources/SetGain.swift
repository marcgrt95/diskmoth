import Darwin
import Foundation

/// What removing a set of units returns. `gain` counts blocks that one file uses alone. `possible` adds
/// blocks that only seem to be shared inside the set. A changed copy elsewhere can still hold them, and
/// APFS does not tell, so nobody may promise that part.
struct SetGain: Equatable {
    var gain: Int64 = 0
    var possible: Int64 = 0

    static func read(_ paths: [String],cancelled: () -> Bool = { false }) throws -> SetGain {
        var set = Measure()
        for path in paths {
            let seal = try StackSeal.read(path,removable:false,cancelled:cancelled)
            try seal.visit(path) { dir,entry in
                guard !cancelled() else { throw AgentError.timeout }
                if entry.regular { set.add(dir,entry) }
            }
        }
        return set.result
    }

    /// Physical places of one open file.
    static func runs(_ fd: Int32,_ size: Int64) -> [Range<Int64>] {
        var result = [Range<Int64>](), at: off_t = 0
        while at < size {
            var place: off_t = 0, length: off_t = 0
            // Compressed files have no plain map. They count with their own blocks only.
            guard sp_extent(fd,at,size-at,&place,&length) == 0 else { return [] }
            if place >= 0 { result.append(place..<place+(length+4095)/4096*4096) }
            at += length
        }
        return result
    }

    private struct Measure {
        private struct Family { var seen = 0, members = 0; var runs = [Range<Int64>](); var own: Int64 = 0 }
        private var known = Set<UInt64>()
        private var families = [UInt64:Family]()
        private var gain: Int64 = 0

        mutating func add(_ dir: Int32,_ entry: StackSeal.Entry) {
            // Two names of one file hold the same blocks.
            guard known.insert(entry.inode).inserted else { return }
            var blocks = sp_blocks()
            guard sp_blocks_at(dir,entry.name,&blocks) == 0 else { return }
            gain += max(0,blocks.own)
            guard blocks.shares != 0 else { return }
            var family = families[blocks.family] ?? Family()
            family.seen += 1; family.members = max(family.members,Int(blocks.members)); family.own += max(0,blocks.own)
            // An untouched clone has the same blocks as its siblings. One map is enough.
            if family.runs.isEmpty { family.runs = Self.runs(dir,entry) }
            families[blocks.family] = family
        }

        var result: SetGain {
            // A family with a member outside keeps its blocks for certain.
            let inside = families.values.filter { $0.seen >= $0.members }, outside = families.values.filter { $0.seen < $0.members }
            let all = Self.sum(families.values.flatMap(\.runs)), kept = Self.sum(outside.flatMap(\.runs))
            return SetGain(gain:gain,possible:max(0,all-kept-inside.reduce(0) { $0+$1.own }))
        }

        private static func runs(_ dir: Int32,_ entry: StackSeal.Entry) -> [Range<Int64>] {
            let fd = openat(dir,entry.name,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK)
            guard fd >= 0 else { return [] }
            defer { close(fd) }
            return SetGain.runs(fd,entry.size)
        }

        private static func sum(_ runs: [Range<Int64>]) -> Int64 {
            var total: Int64 = 0, end = Int64.min
            for run in runs.sorted(by:{ $0.lowerBound < $1.lowerBound }) where run.upperBound > end {
                total += run.upperBound-max(end,run.lowerBound)
                end = run.upperBound
            }
            return total
        }
    }
}

extension StackSeal {
    /// Calls back once per entry with the open folder that holds it, parents first.
    func visit(_ path: String,_ body: (Int32,Entry) throws -> Void) throws {
        let dir = open((path as NSString).deletingLastPathComponent,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC)
        guard dir >= 0 else { throw Self.refuse("unreadable") }
        defer { close(dir) }
        var folders = [(index: Int32,fd: Int32)]()
        defer { for f in folders { close(f.fd) } }
        for (i,entry) in entries.enumerated() {
            // The list is in depth order, so finished folders are at the end.
            while let last = folders.last, last.index != entry.parent { close(last.fd); folders.removeLast() }
            let at = folders.last?.fd ?? dir
            let name = entry.parent < 0 ? (path as NSString).lastPathComponent:entry.name
            try body(at,entry.parent < 0 ? Entry(entry,name:name):entry)
            guard entry.folder else { continue }
            let fd = openat(at,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
            guard fd >= 0 else { throw Self.refuse("unreadable") }
            folders.append((Int32(i),fd))
        }
    }
}

extension StackSeal.Entry {
    init(_ e: Self,name: String) {
        self.init(parent:e.parent,name:name,mode:e.mode,inode:e.inode,birth:e.birth,size:e.size,modified:e.modified,generation:e.generation)
    }
}
