import Foundation
import ImageIO

enum ArtifactInspector {
    /// Only immediate, typed run directories. Never classify individual images or
    /// scripts, a virtual environment, a loose log or the review folder itself.
    static func manifest(_ path: String, deadline: Date = Date().addingTimeInterval(8), kind: String? = nil, since: Double? = nil) throws -> String {
        let refuse = AgentError("unverified_output",dm("Kein vollständig belegter Prüflauf."))
        guard let project = ProjectRoot(path), project.worktree != nil,
              (path as NSString).deletingLastPathComponent == project.path + "/review",
              let stamp = DirectoryStamp.read(path) else { throw refuse }
        var older = false
        let hash = try TreeManifest.read(path,kind:"review-run",deadline:deadline) { record in
            let time = record.info.st_birthtimespec
            if let since, Double(time.tv_sec) + Double(time.tv_nsec) / 1e9 < since { older = true }
        }
        guard !older else { throw refuse }
        let names = try FileManager.default.contentsOfDirectory(atPath:path)
        guard !names.isEmpty, names.count <= 1000 else { throw refuse }
        for name in names {
            guard !name.hasPrefix(".diskmoth-") else { throw refuse }
            let item = path + "/" + name
            guard Date() < deadline else { throw AgentError.timeout }
            if let kind, kind != "review-evidence" {
                let allowed = ["test-export":"app","test-log":"log","screenshot":"png","import-cache":"pyc"]
                guard allowed[kind] == (name as NSString).pathExtension else { throw refuse }
            }
            if name.hasSuffix(".app"), GodotOutput.inspectExport(item,cutoff:Int.max) == nil { continue }
            guard let file = ArtifactStamp.read(item), !file.directory else { throw refuse }
            switch (name as NSString).pathExtension {
            case "png":
                guard let image = CGImageSourceCreateWithURL(URL(fileURLWithPath:item) as CFURL,nil),
                      CGImageSourceGetType(image) as String? == "public.png",
                      CGImageSourceGetCount(image) == 1, CGImageSourceGetStatus(image) == .statusComplete,
                      CGImageSourceCopyPropertiesAtIndex(image,0,nil) != nil else { throw refuse }
            case "log":
                let handle = try FileHandle(forReadingFrom:URL(fileURLWithPath:item))
                defer { try? handle.close() }
                let header = String(decoding:try handle.read(upToCount:256) ?? Data(),as:UTF8.self)
                guard ["Test Suite ","TAP version 13","============================= test session starts",
                       "Godot Engine v"].contains(where:{ header.hasPrefix($0) }) else { throw refuse }
            case "pyc":
                let handle = try FileHandle(forReadingFrom:URL(fileURLWithPath:item))
                defer { try? handle.close() }
                guard name.range(of:#"^.+\.cpython-3[0-9]{1,2}\.pyc$"#,options:.regularExpression) != nil,
                      let magic = try handle.read(upToCount:17), magic.count == 17,
                      magic[1] == 13, magic[2] == 13, magic[3] == 10, magic[16] & 0x7f == 99 else { throw refuse }
            default: throw refuse
            }
        }
        guard DirectoryStamp.read(path) == stamp,
              try TreeManifest.read(path,kind:"review-run",deadline:deadline) == hash else { throw refuse }
        return hash
    }

    static func runs(_ db: AgentStore, only: Set<String>? = nil, deadline: Date = Date().addingTimeInterval(30)) throws -> [String:String] {
        let rows = try db.rows("""
            SELECT a.canonicalPath,a.generation,a.manifest,s.gitHead,s.worktreeID,a.kind
            FROM artifacts a JOIN artifact_sources src ON src.artifactID=a.id JOIN sessions s ON src.sessionID=s.id
            WHERE a.replacedAt IS NULL AND a.reviewState='released' AND a.retain IN ('temporary','until-review','until-finish')
              AND src.evidenceKind='verified' AND s.state='succeeded' AND a.manifest IS NOT NULL
              AND a.purpose IS NOT 'clone-safe-v1' AND a.kind IN ('screenshot','test-log','test-export','review-evidence','import-cache')
              AND NOT EXISTS (SELECT 1 FROM artifact_sources other WHERE other.artifactID=a.id
                    AND (other.sessionID<>s.id OR other.kind<>a.kind))
            ORDER BY a.id
            """)
        var result = [String:String]()
        var workspaces = [String:Workspace]()
        for row in rows where only?.contains(row[0]) ?? true {
            guard Date() < deadline else { break }
            guard let root = ProjectRoot(row[0]), root.worktree != nil,
                  (row[0] as NSString).deletingLastPathComponent == root.path + "/review",
                  ArtifactStamp.read(row[0])?.generation == row[1],
                  let workspace = workspaces[root.path] ?? (try? Workspace(root.path,archiveID:db.archiveID)),
                  workspace.head == row[3], workspace.worktreeID == row[4] else { continue }
            workspaces[root.path] = workspace
            result[row[0]] = row[2]
        }
        return result
    }

    static func member(_ path: String, kind: String, label: String, reason: String, cutoff: Int,
                       deadline: Date, matching: String? = nil) -> Member? {
        var bytes: Int64 = 0, invalid = false
        let hash = try? TreeManifest.read(path,kind:kind,deadline:deadline) { record in
            let blocks = record.info.st_blocks
            guard record.info.st_mtimespec.tv_sec <= cutoff, blocks >= 0,
                  blocks <= (Int64.max - bytes) / 512 else { invalid = true; return }
            bytes += blocks * 512
        }
        guard let hash, !invalid, matching == nil || hash == matching else { return nil }
        return Member(path:path,bytes:bytes,verdict:"neu erzeugbar",reasons:[reason],
                      label:label + " · " + (path as NSString).lastPathComponent,manifest:hash)
    }
}
