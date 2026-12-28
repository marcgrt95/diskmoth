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
}
