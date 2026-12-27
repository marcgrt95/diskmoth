import Foundation

/// Index an immutable list of rules once per evaluation. Position is precedence.
/// Every entry contributes at most one position per ancestor, never a copy of the subtree.
struct RuleIndex {
    private var roots = [String:Int]()
    private var parents = [String:Int]()
    private var mixed = [String:Int]()
    private var moved = [dev_t:[String:Int]]()
    private var entries = [SessionLock]()

    static func walk(_ path: String, _ visit: (String) -> Void) {
        var prefix = path[...]
        while !prefix.isEmpty && prefix != "/" {
            visit(String(prefix))
            guard let slash = prefix.lastIndex(of:"/") else { return }
            prefix = prefix[..<slash]
        }
        visit("/")
    }

    init(_ paths: [String], both: Bool) {
        for (i,path) in paths.enumerated().reversed() {
            roots[path] = i
            if both { Self.walk(path) { parents[$0] = i } }
        }
    }

    init(locks: [SessionLock], merge: Bool = false) {
        entries = locks
        for (i,lock) in locks.enumerated().reversed() {
            let path = folded(lock.path)
            if lock.code == "mixed_parent" {
                // Policy intentionally compares mixed parents literally. MergeGate folds both.
                Self.walk(merge ? path : lock.path) { mixed[$0] = i }
                continue
            }
            roots[path] = i
            Self.walk(path) { parents[$0] = i }
            if let device = lock.movedDevice, let inode = lock.movedInode {
                moved[device,default:[:]][inode] = i
            }
        }
    }

    private func position(_ path: String) -> Int {
        var first = parents[path] ?? Int.max
        if !roots.isEmpty { Self.walk(path) { first = min(first,roots[$0] ?? Int.max) } }
        return first
    }

    func contains(_ foldedPath: String) -> Bool { position(foldedPath) != Int.max }

    func match(_ target: String, mergePath: String? = nil) -> SessionLock? {
        guard !entries.isEmpty else { return nil }
        var first = min(position(mergePath ?? folded(target)),mixed[mergePath ?? target] ?? Int.max)
        // A moved worktree still protects its original device/inode. Read live once per
        // target, even when many missing worktrees have the same device.
        if first != 0, !moved.isEmpty, let root = ProjectRoot(target),
           let stamp = DirectoryStamp.read(root.path), let i = moved[stamp.device]?[String(stamp.inode)] {
            first = min(first,i)
        }
        return first == Int.max ? nil : entries[first]
    }
}
