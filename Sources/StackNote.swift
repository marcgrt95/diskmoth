import Foundation

/// Remembers that approvals existed, so that a restart can say they are over. It names no path, no package
/// and no confirmation, and only the view reads it. A forged note is a sentence on the screen, nothing more.
struct StackNote: Codable, Equatable {
    static let name = "stapelvormerkung.json"
    let stackID, title: String
    let at: Int

    static func read(_ archive: Archive,now: Int = epoch()) -> [StackNote] {
        let path = archive.folder.appendingPathComponent(name).path
        var st = stat()
        guard lstat(path,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= 65_536, let data = FileManager.default.contents(atPath:path),
              let list = try? JSONDecoder().decode([StackNote].self,from:data) else { return [] }
        return list.prefix(50).filter { sessionKey($0.stackID) && $0.at <= now+60 && now-$0.at < 7*86_400 }
            .map { StackNote(stackID:$0.stackID,title:String($0.title.prefix(80)),at:$0.at) }
    }

    static func write(_ list: [StackNote],_ archive: Archive) {
        let url = archive.folder.appendingPathComponent(name)
        if list.isEmpty { unlink(url.path) } else { try? JSONEncoder().encode(list).write(to:url,options:.atomic) }
    }
}
