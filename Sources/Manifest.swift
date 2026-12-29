import Foundation
import CryptoKit

func validAgentPath(_ path: String) -> Bool {
    guard path.hasPrefix("/"), !path.hasSuffix("/"), !path.contains("//"), path.utf8.count < 4096,
          !path.unicodeScalars.contains(where: {
              CharacterSet.controlCharacters.contains($0) || (0x202a...0x202e).contains($0.value) || (0x2066...0x2069).contains($0.value)
          }) else { return false }
    return !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
}

let videoExtensions: Set<String> = [
    "mov","mp4","m4v","avi","mkv","webm","mxf","ogv","mts","m2ts","flv","wmv","r3d","braw"
]
let personalExtensions: Set<String> = videoExtensions.union([
    "wav","mp3","ogg","m4a","aiff","aif","flac","opus","caf","aac","logicx","band","fcpxml","fcpbundle",
    "photoslibrary","psd","dng","cr3","arw","heic","pages","numbers","key","docx","xlsx","pptx",
    "pem","keychain","sqlitebackup","imovielibrary","fcplibrary","fcpbackup","safetensors"
])

private let protectedComponents = ["/mobilesync/backup/", "/coresimulator/", "/.android/avd/", "/android/sdk/system-images/",
        "/final cut backups/", "/original media/", "/.git/", "/.ssh/", "/voices/", "/stimmen/"]
private let privateComponents = ["/library/messages/", "/library/mail/", "/library/keychains/",
        "/library/safari/", "/.gnupg/", "/.aws/", "/.config/gh/", "/.password-store/", "/.env/",
        "/library/application support/addressbook/", "/library/mobile documents/"]

// A newly appended name can complete a protected sequence only if it
// matches the last component. Always use the full policy for such names.
private let protectedLeaves = Set((protectedComponents + privateComponents).compactMap {
    $0.split(separator:"/").last.map(String.init)
})

struct SamplePathCheck {
    private var parent = ""
    mutating func allows(_ path: String) -> Bool {
        guard validAgentPath(path) else { return false }
        guard path.utf8.allSatisfy({ $0 < 128 }), let slash = path.lastIndex(of:"/") else {
            return !privateAgentPath(path)
        }
        let directory = String(path[..<slash])
        if directory != parent {
            guard !privateAgentPath(directory) else { return false }
            parent = directory
        }
        let name = path[path.index(after:slash)...].lowercased()
        if protectedLeaves.contains(name) { return !privateAgentPath(path) }
        return !personalExtensions.contains((name as NSString).pathExtension)
    }
}

func protectedMaterial(_ path: String) -> Bool {
    let lower = path.lowercased()
    if protectedComponents.contains(where: {
        (lower + "/").contains($0)
    }) { return true }
    return lower.split(separator: "/").contains { personalExtensions.contains(($0.description as NSString).pathExtension) }
}

func privateAgentPath(_ path: String) -> Bool {
    let lower = path.lowercased() + "/"
    return protectedMaterial(path) || privateComponents.contains { lower.contains($0) }
}

/// Reject unsupported content, changes below an unchanged root, links and volume boundaries.
/// Only metadata goes into this digest. Godot's binary markers are rechecked by Adviser.
enum TreeManifest {
    struct Record {
        let name: String
        let info: stat
        let depth: Int
    }

    // Walk only the frozen list, relative to verified directory descriptors. A newly
    // added name can make rmdir fail but will never be passed to unlinkat.
    static func remove(_ path: String, records: [Record], stillValid: () -> Bool) throws {
        let stop = AgentError.conflict
        let parent = (path as NSString).deletingLastPathComponent
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(parent,flags)
        guard root >= 0 else { throw stop }
        defer { close(root) }
        var index = 0
        let deadline = Date().addingTimeInterval(30)
        func removeEntry(_ fd: Int32, depth: Int) throws {
            guard index < records.count, Date() < deadline else { throw stop }
            if index % 256 == 0 && !stillValid() { throw stop }
            let record = records[index]
            index += 1
            let name = record.name, expected = record.info
            var actual = stat()
            guard depth == record.depth, !name.contains("/"), name != ".", name != "..",
                  fstatat(fd,name,&actual,AT_SYMLINK_NOFOLLOW) == 0,
                  actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino,
                  actual.st_mode == expected.st_mode, actual.st_size == expected.st_size,
                  actual.st_ctimespec.tv_sec == expected.st_ctimespec.tv_sec,
                  actual.st_ctimespec.tv_nsec == expected.st_ctimespec.tv_nsec else { throw stop }
            let directory = actual.st_mode & S_IFMT == S_IFDIR
            if directory {
                let child = openat(fd,name,flags)
                guard child >= 0 else { throw stop }
                defer { close(child) }
                guard fstat(child,&actual) == 0, actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino else { throw stop }
                while index < records.count && records[index].depth > depth { try removeEntry(child,depth:depth+1) }
                guard fstatat(fd,name,&actual,AT_SYMLINK_NOFOLLOW) == 0,
                      actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino else { throw stop }
            }
            guard unlinkat(fd,name,directory ? AT_REMOVEDIR : 0) == 0 else { throw stop }
        }
        try removeEntry(root,depth:0)
    }

    static func read(_ path: String, kind: String, deadline: Date = Date().addingTimeInterval(12),
                     remember: (Record) -> Void = { _ in },
                     cancelled: () -> Bool = { false }) throws -> String {
        let refuse = AgentError("unsafe_tree", dm("Zusatzmaterial, Verknüpfung oder unvollständige Prüfung."))
        let root = readablePath(scanRoot)
        var volume = stat()
        guard validAgentPath(path), !protectedMaterial(path), path != root, isUnder(path, root),
              !overlaps(path, readablePath(Archive.location().path)), !overlaps(path, Archive.physical(Archive.location())),
              stat(scanRoot, &volume) == 0, let stamp = DirectoryStamp.read(path), volume.st_dev == stamp.device,
              Archive.testLocation == nil || Archive.permitsTestConfirmation(paths: [path]) else { throw refuse }
        var hash = SHA256()
        var left = 250_000
        let home = scanRoot == dataRoot ? NSHomeDirectory() : root
        if kind == "cache" || kind == "derived" {
            guard isUnder(path, home) else { throw refuse }
            let relative = String(path.dropFirst(home.count))
            if kind == "cache" && !["/.npm","/Library/Caches/pnpm","/Library/pnpm/store","/.pnpm-store","/.cache/uv",
                "/Library/Caches/pypoetry","/Library/Caches/pip","/Library/Caches/CocoaPods","/.gradle/caches",
                "/Library/Caches/ms-playwright","/Library/Caches/deno","/Library/Caches/Homebrew",
                "/Library/Caches/Yarn","/.bun/install/cache"].contains(relative) { throw refuse }
            if kind == "derived" && (relative as NSString).deletingLastPathComponent != "/Library/Developer/Xcode/DerivedData" { throw refuse }
        }
        if kind == "build" && ProjectRoot(path) == nil { throw refuse }
        if kind == "jest-cache" && path != (scanRoot == dataRoot ? "/private/tmp" : home + "/tmp") + "/" + Discovery.jestName { throw refuse }
        var matched = false
        func visit(_ current: String, _ depth: Int) throws {
            left -= 1
            guard left >= 0, depth <= 128, !cancelled(), Date() < deadline else { throw AgentError.timeout }
            var st = stat()
            guard lstat(current, &st) == 0, st.st_dev == stamp.device, st.st_uid == getuid(),
                  st.st_mode & S_IFMT == S_IFDIR || (st.st_mode & S_IFMT == S_IFREG && st.st_nlink == 1) else { throw refuse }
            guard local_data(&st) != 0 else { throw refuse }
            let name = (current as NSString).lastPathComponent
            remember(Record(name:name,info:st,depth:depth))
            guard validAgentPath(current), !protectedMaterial(current) else { throw refuse }
            if st.st_mode & S_IFMT == S_IFREG && !kind.hasPrefix("godot-") && kind != "review-run" && kind != "legacy-test" {
                let ext = (name as NSString).pathExtension.lowercased()
                guard !name.hasPrefix(".env"), ![".npmrc",".gitignore",".netrc","id_rsa","id_ed25519"].contains(name) else { throw refuse }
                // A source file in a loose subfolder must not inherit the parent's verdict.
                // A dependency needs a real package marker at its own root.
                let relative = String(current.dropFirst(path.count + 1))
                let parts = relative.split(separator:"/").map(String.init)
                var package = false
                let packageRoot = path.hasSuffix("/node_modules") ? -1 : parts.lastIndex(of:"node_modules")
                if let i = packageRoot,
                   i + 1 < parts.count {
                    let end = i + (parts[i+1].hasPrefix("@") ? 3 : 2)
                    if end < parts.count {
                        let directory = path + "/" + parts.prefix(end).joined(separator:"/")
                        var marker = stat()
                        package = lstat(directory + "/package.json",&marker) == 0 && marker.st_mode & S_IFMT == S_IFREG
                    }
                }
                let known = ["bin","log","tmp","cache","lock","dat","idx","db","db-shm","db-wal","sqlite","sqlite3",
                             "jar","aar","pom","module","class","dex","pack","gz","tgz","whl","pyc","pyo","o","a","so",
                             "dylib","pcm","swiftmodule","swiftdoc","swiftdeps","swiftinterface","dia","d","pch","map",
                             "json","plist","xcactivitylog","xcbuilddata","index","timestamp","md5","sha1","sha256","sha512"]
                let hashed = name.utf8.count >= 16 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                let generated = (path.hasSuffix("/.next") || relative.hasPrefix(".next/")) &&
                    (["js","css","woff","woff2","html","rsc","body","meta"].contains(ext) || name == "BUILD_ID")
                if kind == "jest-cache" {
                    guard Discovery.jestFile(relative) else { throw refuse }
                    matched = true
                }
                if kind == "build", path.hasSuffix("/module-cache") {
                    guard ["pcm","swiftmodule","timestamp"].contains(ext) else { throw refuse }
                    if ext != "timestamp" { matched = true }
                }
                guard kind == "jest-cache" || package || generated || known.contains(ext) || hashed || name == ".DS_Store" || name == "CACHEDIR.TAG"
                else { throw refuse }
            }
            let relative = current.dropFirst(path.count)
            let fields = "\(relative.utf8.count):\(relative):\(st.st_mode):\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):\(st.st_ctimespec.tv_sec):\(st.st_ctimespec.tv_nsec)\n"
            hash.update(data: Data(fields.utf8))
            if st.st_mode & S_IFMT == S_IFDIR {
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: current), names.count <= left,
                      Set(names).count == names.count else { throw refuse }
                for name in names.sorted() { try visit(current + "/" + name, depth + 1) }
                var end = stat()
                guard lstat(current, &end) == 0, end.st_ino == st.st_ino, end.st_dev == st.st_dev,
                      end.st_ctimespec.tv_sec == st.st_ctimespec.tv_sec, end.st_ctimespec.tv_nsec == st.st_ctimespec.tv_nsec else { throw refuse }
            }
        }
        try visit(path, 0)
        if kind == "jest-cache" || (kind == "build" && path.hasSuffix("/module-cache")) {
            guard matched else { throw refuse }
        }
        guard DirectoryStamp.read(path) == stamp else { throw refuse }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
