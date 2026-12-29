import Foundation

/// Additional parents apply to project attribution. Membership is never a deletion permit.
/// Keep the validated prefixes in memory. Scanners ask this question for every directory.
final class ProjectFolders {
    static let shared = ProjectFolders()
    private let lock = NSLock()
    private var entries: [Entry] = []
    struct Selection {
        let path: String
        let single: Bool
        let prefix: String
        init(path: String, single: Bool) {
            self.path = path
            self.single = single
            prefix = path + "/"
        }
    }
    private var selections: [Selection] = []
    private var unavailable = false

    private struct Entry {
        let path: String
        let inode: ino_t
        let created: Int
        let single: Bool

        init?(_ row: [String]) {
            guard row.count == 4, validAgentPath(row[0]), let number = ino_t(row[1]), ["0","1"].contains(row[3]),
                  let birth = Int(row[2]) else { return nil }
            path = row[0]
            inode = number
            created = birth
            single = row[3] == "1"
        }

        init(_ path: String) throws {
            let home = ProjectRoot.home
            var base = stat(), folder = stat()
            guard ProjectFolders.validParent(path), let stamp = DirectoryStamp.read(path),
                  stat(home,&base) == 0, base.st_dev == stamp.device, lstat(path,&folder) == 0,
                  folder.st_dev == stamp.device, folder.st_ino == stamp.inode else { throw Issue.invalid }
            var directory = path, repository = false
            while directory != home {
                var info = stat()
                if lstat(directory + "/.git", &info) == 0 {
                    guard directory == path else { throw Issue.repository }
                    guard [S_IFDIR,S_IFREG].contains(info.st_mode & S_IFMT) else { throw Issue.invalid }
                    repository = true
                } else if errno != ENOENT { throw Issue.invalid }
                directory = (directory as NSString).deletingLastPathComponent
            }
            self.path = path
            single = repository
            created = folder.st_birthtimespec.tv_sec
            inode = stamp.inode
        }

        var current: Bool {
            guard let actual = try? Entry(path) else { return false }
            return created == actual.created && inode == actual.inode && single == actual.single
        }
    }

    enum Issue: String, Error {
        case invalid = "Wähle einen lokalen Ordner in deinem Benutzerordner."
        case repository = "Dieser Ordner liegt innerhalb eines Git-Repositorys. Wähle den Hauptordner des Repositorys aus."
        case duplicate = "Dieser Ordner steht schon in der Liste."
        case intersecting = "Dieser Ordner überschneidet sich mit einem Projektordner in der Liste. Wähle einen anderen Ordner."
        case busy = "DiskMoth ist noch beschäftigt. Warte, bis die Messung, die laufende Aufgabe, das Löschen oder die Prüfung abgeschlossen ist."
        case limit = "Die Liste enthält bereits 64 Projektordner. Entferne zuerst einen Eintrag."
        case failed = "DiskMoth konnte die Liste nicht speichern. Versuche es erneut."
    }

    private init() { reload() }

    static func validParent(_ path: String) -> Bool {
        let home = ProjectRoot.home
        guard validAgentPath(path), path.hasPrefix(home + "/"), !privateAgentPath(path),
              !overlaps(path, Archive.location().path) else { return false }
        let components = path.dropFirst(home.count + 1).lowercased().split(separator: "/")
        let excluded = ["library","movies","music","pictures","applications","backups","backups.backupdb","node_modules"]
        guard !components.contains(where: { $0.hasPrefix(".") || excluded.contains(String($0)) || $0.hasSuffix(".app") }),
              !["documents","desktop","downloads"].contains(components.joined(separator:"/")) else { return false }
        return !ProjectRoot.reservedParents.contains { overlaps(path,$0) }
    }

    // A pre-52 worker cannot discover a grouped branch by itself. Hand it
    // the same checked identity as a single checkout, only between receive
    // and attach. Worktrees is a reserved prefix, never a user selection.
    static var builtInTrees: String { ProjectRoot.home + "/Worktrees/" }
    static func bridgeTree(_ path: String, start: Bool, db: AgentStore) throws {
        guard path.hasPrefix(builtInTrees), path.dropFirst(builtInTrees.count).split(separator:"/").count >= 3 else { return }
        if !start {
            if try db.scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='project_folders'") != nil {
                try db.run("DELETE FROM project_folders WHERE path=? AND single=1",[path])
            }
            return
        }
        var st = stat(), base = stat()
        guard ProjectRoot.nestedTree(path) == path, let stamp = DirectoryStamp.read(path),
              stat(ProjectRoot.home,&base) == 0, stamp.device == base.st_dev,
              lstat(path,&st) == 0, st.st_ino == stamp.inode, st.st_dev == stamp.device,
              !overlaps(path,Archive.physical(Archive.location())),
              Archive.testLocation == nil || Archive.permitsTestConfirmation(paths:[path]) else { throw AgentError.invalid }
        try db.run("CREATE TABLE IF NOT EXISTS project_folders(path TEXT PRIMARY KEY, inode TEXT NOT NULL, birth INTEGER NOT NULL, single INTEGER NOT NULL CHECK(single IN (0,1)))")
        // The worker delivers serially. Clear an abandoned handoff after a crash.
        try db.run("DELETE FROM project_folders WHERE substr(path,1,length(?))=? AND single=1",[builtInTrees,builtInTrees])
        guard let count = Int(try db.scalar("SELECT count(*) FROM project_folders") ?? ""), count < 64 else { throw AgentError.store }
        try db.run("INSERT INTO project_folders VALUES(?,?,?,1)",[path,String(stamp.inode),String(st.st_birthtimespec.tv_sec)])
    }

    // A separate table is added on the first selection. Existing schema-6 stores stay readable.
    private static func read(_ db: AgentStore) throws -> [Entry] {
        guard try db.scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='project_folders'") != nil else { return [] }
        let rows = try db.rows("SELECT path,inode,birth,single FROM project_folders WHERE substr(path,1,length(?))<>? ORDER BY path LIMIT 65",[builtInTrees,builtInTrees])
        let list = rows.compactMap { Entry($0) }
        guard list.count == rows.count, list.count <= 64 else { throw Issue.failed }
        return list
    }

    private func publish(_ list: [Entry], unavailable: Bool = false) {
        let active = list.filter(\.current).map { Selection(path:$0.path,single:$0.single) }
        lock.lock()
        entries = list
        selections = active
        self.unavailable = unavailable
        lock.unlock()
    }

    func reload() {
        do { publish(try Self.read(AgentStore(Archive.location()))) }
        catch let failure as AgentError where failure.code == "notInitialized" { publish([]) }
        catch { publish([],unavailable:true) }
    }

    var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map(\.path)
    }

    var active: [Selection] {
        lock.lock()
        defer { lock.unlock() }
        return selections
    }

    var unreadable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return unavailable
    }

    /// Check again in the session writer's transaction. Another process can remove
    /// a parent between resolving the Git root and registering the new session.
    static func contains(root: String, db: AgentStore) throws -> Bool {
        let parent = (root as NSString).deletingLastPathComponent
        return try read(db).contains { $0.path == ($0.single ? root : parent) && $0.current }
    }

    /// Only the measurement owner changes the list. Never hold the cache lock while
    /// checking the filesystem, opening SQLite, or running policy and session checks.
    func update(_ path: String, remove: Bool, db: AgentStore, revision: Int) throws {
        let add = remove ? nil : try Entry(path)
        let list = try db.transaction { () -> [Entry] in
            let previous = try Self.read(db)
            try db.run("CREATE TABLE IF NOT EXISTS project_folders(path TEXT PRIMARY KEY, inode TEXT NOT NULL, birth INTEGER NOT NULL, single INTEGER NOT NULL CHECK(single IN (0,1)))")
            if let add {
                guard previous.count < 64 else { throw Issue.limit }
                if previous.count == 63, try db.scalar("SELECT count(*) FROM project_folders") == "64" {
                    throw Issue.busy
                }
                guard !previous.contains(where:{ folded($0.path) == folded(path) }) else { throw Issue.duplicate }
                guard !previous.contains(where:{ overlaps($0.path,path) }) else { throw Issue.intersecting }
                try db.run("INSERT INTO project_folders VALUES(?,?,?,?)",[path,String(add.inode),String(add.created),add.single ? "1" : "0"])
            } else {
                let locks = try SessionGuard.locks(db,now:epoch())
                guard !locks.contains(where: { overlaps(path,$0.path) &&
                    ["session_active","session_uncertain","needs_recovery"].contains($0.code) }) else { throw Issue.busy }
                guard try db.run("DELETE FROM project_folders WHERE path=?",[path]) == 1 else { throw Issue.invalid }
            }
            try db.invalidateProposals(expected:revision)
            return try Self.read(db)
        }
        publish(list)
    }
}
