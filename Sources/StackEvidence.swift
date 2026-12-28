import Foundation

/// A timestamp alone cannot identify two scans written in the same second.
struct StackEvidence {
    static func scanStamp(_ archive: Archive,at: Int) -> String? {
        fileStamp(archive.folder.appendingPathComponent("\(at).scan"))
    }

    static func indexStamp(_ archive: Archive) -> String? {
        fileStamp(archive.folder.appendingPathComponent("stapel.lzfse"))
    }

    private static func fileStamp(_ url: URL) -> String? {
        var st = stat()
        guard lstat(url.path,&st) == 0,
              st.st_mode & S_IFMT == S_IFREG, st.st_uid == geteuid() else { return nil }
        return digest([String(st.st_dev),String(st.st_ino),String(st.st_size),
                       String(st.st_mtimespec.tv_sec),String(st.st_mtimespec.tv_nsec),
                       String(st.st_ctimespec.tv_sec),String(st.st_ctimespec.tv_nsec)])
    }

    static func matches(_ index: StackIndex,latest: Int?,stamp: String?) -> Bool {
        index.rules == StackIndex.rules && index.generation?.isEmpty == false &&
            index.scanAt == latest && stamp != nil && stamp == index.scanStamp
    }

    static func current(_ index: StackIndex,in archive: Archive) -> Bool {
        matches(index,latest:archive.scans().last,stamp:scanStamp(archive,at:index.scanAt))
    }

    static func accepted(_ saved: StackChecks?,index: StackIndex,latest: Int?,stamp: String?,now: Int) -> [String:[Int:StackCheck]] {
        guard matches(index,latest:latest,stamp:stamp), let saved, saved.generation == index.generation,
              saved.scanAt == index.scanAt else { return [:] }
        let ids = Set(index.stacks.map(\.id))
        var result = [String:[Int:StackCheck]](), seen = [String:Set<Int>]()
        for c in saved.items where ids.contains(c.stackID) && StackRules.choices.contains(c.keep) {
            guard seen[c.stackID,default:[]].insert(c.keep).inserted else {
                result[c.stackID]?[c.keep] = nil
                if result[c.stackID]?.isEmpty == true { result[c.stackID] = nil }
                continue
            }
            guard c.at >= index.scanAt, c.at <= now, !c.units.contains(where:{ $0.proof == .chosen }) else { continue }
            result[c.stackID,default:[:]][c.keep] = c
        }
        return result
    }

    static func accepted(_ archive: Archive,index: StackIndex) -> [String:[Int:StackCheck]] {
        accepted(archive.stackChecks(),index:index,latest:archive.scans().last,stamp:scanStamp(archive,at:index.scanAt),now:epoch())
    }
    struct LockSnapshot {
        let list: [(path:String, lock:SessionLock)]
        let moved: Bool
        let key: String

        init(_ all: [SessionLock]) {
            list = all.map { (folded($0.path),$0) }
            moved = all.contains { $0.movedDevice != nil }
            key = digest(list.flatMap { [$0.path,$0.lock.code,$0.lock.id] })
        }

        func value(_ stack: Stack) -> String {
            let places = stack.sign == .product ? stack.members.map(\.path):[stack.place]
            let scope = RuleIndex(places.map(folded),both:true)
            var seen = [dev_t:Set<String>]()
            if moved {
                for root in Set(places.compactMap({ ProjectRoot($0)?.path })) {
                    if let s = DirectoryStamp.read(root) { seen[s.device,default:[]].insert(String(s.inode)) }
                }
            }
            return digest(list.compactMap { entry -> String? in
                let lock = entry.lock
                if scope.contains(entry.path) { return lock.code+" "+lock.id }
                if let d = lock.movedDevice, let i = lock.movedInode, seen[d]?.contains(i) == true {
                    return lock.code+" "+lock.id
                }
                return nil
            }.sorted())
        }

        /// Queue receipts change more often than the protection of a path.
        func preview(_ stack: Stack,_ check: StackCheck) -> String {
            preview(stack,extra:Set(check.units.map(\.path)+check.units.compactMap(\.witness)+Array(check.waits.keys)))
        }

        func preview(_ stack: Stack,extra: Set<String>) -> String {
            var paths = Set(stack.sign == .product ? stack.members.map(\.path):[stack.place])
            paths.formUnion(extra)
            let hits = list.compactMap { entry -> String? in
                let lock = entry.lock
                guard paths.contains(where:lock.covers) else { return nil }
                return digest([lock.code == "mixed_parent" ? lock.path:entry.path,lock.code,
                               lock.movedDevice.map(String.init) ?? "",lock.movedInode ?? ""])
            }
            return digest(Set(hits).sorted())
        }
    }

    private let policy: Protection
    private var rules: StackRules
    private let skips: [String:StackSkip]
    private let now: Int
    let snapshot: LockSnapshot
    private final class Files {
        var seen: [String:stat] = [:]
        var absent = Set<String>()
        func read(_ path: String) -> stat? {
            if let value = seen[path] { return value }
            guard !absent.contains(path) else { return nil }
            var value = stat()
            guard validAgentPath(path), Archive.testLocation == nil || Archive.permitsTestConfirmation(paths:[path]),
                  lstat(path,&value) == 0, [S_IFREG,S_IFDIR].contains(value.st_mode & S_IFMT) else {
                absent.insert(path)
                return nil
            }
            seen[path] = value
            return value
        }
    }
    private let files = Files()

    init(policy: Protection,rules: StackRules,skips: [String:StackSkip],now: Int) {
        self.policy = policy; self.rules = rules; self.skips = skips; self.now = now
        snapshot = LockSnapshot(policy.locks ?? [])
    }

    /// The window can show what another keep choice would save. It shares
    /// the exact same file observations, without changing today's offer.
    func alternative(_ check: StackCheck,for stack: Stack) -> StackCheck? {
        var choice = self
        choice.rules.keep[stack.id] = check.keep
        return choice.validated(check,for:stack)
    }

    func current(_ check: StackCheck,for stack: Stack) -> Bool {
        guard !rules.unreadable, check.at <= now, check.stackID == stack.id, check.keep == rules.amount(stack.id),
              !rules.silent.contains(stack.id), skips[stack.id] == nil else { return false }
        // The separate Git decision depends on the project lock as well.
        // Expire its prior state when active work ends or the recheck releases it.
        if stack.sign == .checkpoint {
            return check.units.isEmpty && check.packageID == nil && !policy.unreadable
                && check.previewLocks == snapshot.preview(stack,check)
        }
        guard stack.sign == .pile || stack.sign == .product else { return check.units.isEmpty && check.packageID == nil }
        guard !policy.unreadable, policy.policyRevision == check.revision, check.previewLocks == snapshot.preview(stack,check),
              check.gain >= 0, check.laterGain >= 0, checkedSum([check.gain,check.laterGain]) != nil else { return false }
        guard check.laterGain == 0 || !check.waits.isEmpty else { return false }
        if !check.waits.isEmpty {
            guard let sec = check.checkedFromSec, let nsec = check.checkedFromNsec, sec <= check.at,
                  check.waits.keys.allSatisfy({ path in
                      guard let file = files.read(path) else { return false }
                      return Self.before(file.st_ctimespec,sec:sec,nsec:nsec)
                  }) else { return false }
        }
        if check.units.isEmpty { return check.packageID == nil && check.gain == 0 }
        return StackPackage.sound(check.units) && check.packageID == StackPackage.identifier(
            stackID:stack.id,keep:check.keep,revision:check.revision,units:check.units)
    }

    static func before(_ changed: timespec,sec: Int,nsec: Int) -> Bool {
        sec >= 0 && (0..<1_000_000_000).contains(nsec) && changed.tv_sec >= 0 &&
            (0..<1_000_000_000).contains(changed.tv_nsec) && (changed.tv_sec,changed.tv_nsec) < (sec,nsec)
    }

    func offerable(_ check: StackCheck) -> Bool {
        guard check.gain > 0, !check.units.isEmpty, let sec = check.checkedFromSec, let nsec = check.checkedFromNsec,
              sec <= check.at, check.at <= now, StackPackage.sound(check.units) else { return false }
        for u in check.units {
            guard u.proof != .chosen, !u.seal.isEmpty, policy.reason(for:u.path) == nil,
                  !policy.preferences.contains(where:{ $0.effect != "prefer" && ($0.until ?? Int.max) > now && $0.matches(u.path,"stack") }),
                  let item = files.read(u.path), item.st_birthtimespec.tv_sec == u.born,
                  Self.before(item.st_ctimespec,sec:sec,nsec:nsec) else { return false }
            if let path = u.witness {
                guard u.witnessSeal?.isEmpty == false, let witness = files.read(path),
                      Self.before(witness.st_ctimespec,sec:sec,nsec:nsec) else { return false }
            }
        }
        return true
    }

    func validated(_ check: StackCheck?,for stack: Stack) -> StackCheck? {
        guard let check, current(check,for:stack), check.units.isEmpty || offerable(check) else { return nil }
        return check
    }
}
