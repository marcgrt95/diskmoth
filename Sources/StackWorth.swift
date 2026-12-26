import Foundation

/// What lies in packages without a proof: files a person made, and whether git has an earlier version.
/// Only names and metadata are read. It never allows or refuses anything, it decides how clearly the app warns.
struct StackWorth: Codable, Equatable {
    var own = 0
    /// The largest ones by name, at most three.
    var names = [String]()
    /// Where the largest ones lie, for a look at them.
    var largest = [String]()
    /// Anything that is not plainly the product of a tool: texts, code, pictures, unknown names. The app does not call them theirs.
    var notes = false
    /// Not everything was looked at, so `own` is a lower bound.
    var partial = false
    /// none, no_commit, outside, ignored, some, known or unknown. It speaks about the own files, without any about the packages.
    var git = "unknown"
    /// The clear warning. Only apps and files of tools that were all looked at do without it.
    var high = false
    /// Own files per package, without the empty ones.
    var members = [String:Int]()

    /// Certificates and models are work for a tool, not something a person recorded or wrote.
    static let kinds = personalExtensions.subtracting(["pem","keychain","safetensors"])
        .union(["pdf","doc","xls","ppt","odt","ods","odp","rtf","rtfd","ipynb","blend","fig","sketch"])
    /// Whoever finds only these has seen what compilers, engines and caches leave behind.
    private static let made: Set<String> = ["o","a","so","dylib","tbd","pyc","class","dex","pcm","pch","swiftmodule","swiftdoc","swiftinterface","dia","d",
                                            "pck","ctex","idx","lock","pid","cache","tmp","log"]
    /// Their inside belongs to a tool. A sound in an app is part of the app.
    private static let closed: Set<String> = ["app","framework","bundle","xcarchive","xcodeproj","node_modules","git"]

    static func read(_ paths: [String],limit: Int = 60_000,seconds: Double = 4,cancelled: () -> Bool = { false }) -> StackWorth {
        var result = StackWorth(), found = [(path: String,size: Int64)](), seen = 0
        let end = Date().addingTimeInterval(seconds)
        // Git gets the last quarter, whatever the folders took.
        let until = ProcessInfo.processInfo.systemUptime+seconds*0.75
        func over() -> Bool { seen >= limit || seen % 16 == 0 && (ProcessInfo.processInfo.systemUptime >= until || cancelled()) }
        /// True if the whole name is settled, so nobody has to look below it.
        func take(_ path: String,_ member: String) -> Bool {
            let kind = (path as NSString).pathExtension.lowercased(), own = kinds.contains(kind)
            guard own || !made.contains(kind) else { return false }
            var info = stat()
            guard lstat(path,&info) == 0 else { result.partial = true; return false }
            let folder = info.st_mode & S_IFMT == S_IFDIR
            guard folder && own || info.st_mode & S_IFMT == S_IFREG && info.st_size > 0 else { return false }
            guard own else { if (path as NSString).lastPathComponent != ".DS_Store" { result.notes = true }; return false }
            result.own += 1; result.members[member,default:0] += 1
            found.append((path,info.st_size))
            return folder
        }
        for member in paths {
            guard !over() else { result.partial = true; break }
            seen += 1
            if take(member,member) || closed.contains((member as NSString).pathExtension.lowercased()) { continue }
            var info = stat()
            guard lstat(member,&info) == 0 else { result.partial = true; continue }
            guard info.st_mode & S_IFMT == S_IFDIR else { continue }
            // A folder that cannot be read is not an empty one.
            guard let walk = FileManager.default.enumerator(at:URL(fileURLWithPath:member,isDirectory:true),includingPropertiesForKeys:nil,options:[],
                                                            errorHandler:{ _,_ in result.partial = true; return true }) else { result.partial = true; continue }
            while let url = walk.nextObject() as? URL {
                seen += 1
                guard !over() else { result.partial = true; break }
                let last = url.lastPathComponent
                if closed.contains((last as NSString).pathExtension.lowercased()) || last == "node_modules" || last == ".git" { walk.skipDescendants(); continue }
                if take(url.path,member) { walk.skipDescendants() }
            }
        }
        found.sort { $0.size == $1.size ? $0.path < $1.path:$0.size > $1.size }
        result.largest = found.prefix(20).map(\.path)
        for name in found.map({ ($0.path as NSString).lastPathComponent }) where !result.names.contains(name) {
            result.names.append(name)
            if result.names.count == 3 { break }
        }
        if !cancelled() { result.git = history(found.isEmpty ? paths:found.map(\.path),end) }
        result.high = result.own > 0 || result.notes || result.partial || !["none","ignored","known"].contains(result.git)
        return result
    }

    /// Does git hold an earlier version? States a client left behind do not count, they may go next.
    /// Being listed is not enough either: only a commit keeps a version.
    private static func history(_ paths: [String],_ end: Date) -> String {
        // More than one command can take is not answered by a part of it.
        guard let first = paths.first, paths.count <= 500 else { return "unknown" }
        var homes = [String:String]()
        func home(_ path: String) -> String {
            let above = (path as NSString).deletingLastPathComponent
            if let known = homes[above] { return known }
            let root = StackGate.repository(path) ?? ""
            homes[above] = root
            return root
        }
        let root = home(first)
        guard paths.allSatisfy({ home($0) == root }) else { return "unknown" }
        if root.isEmpty { return "none" }
        guard let refs = Workspace.git(root,["for-each-ref","--count=1","--format=%(refname)","refs/heads","refs/tags","refs/remotes"],deadline:end) else { return "unknown" }
        // A question that ran out of time is no answer.
        if Workspace.git(root,["rev-parse","-q","--verify","HEAD"],deadline:end) == nil { return refs.isEmpty && Date() < end ? "no_commit":"unknown" }
        let names = paths.filter { isUnder($0,root) && $0 != root }.map { String($0.dropFirst(root.count+1)) }
        guard names.count == paths.count else { return "unknown" }
        let part = names.map { ":(top,literal)"+$0 }
        func list(_ arguments: [String]) -> Set<String>? {
            Workspace.git(root,arguments+["-z","--"]+part,deadline:end).map { Set($0.split(separator:"\0").map(String.init)) }
        }
        /// A document can be a folder. It counts with everything inside.
        func holds(_ set: Set<String>,_ name: String) -> Bool { set.contains(name) || set.contains(name+"/") || set.contains { $0.hasPrefix(name+"/") } }
        guard let saved = list(["ls-tree","-r","--name-only","--full-tree","HEAD"]), let loose = list(["ls-files","--others","--exclude-standard","--directory"]) else { return "unknown" }
        let kept = names.filter { holds(saved,$0) && !holds(loose,$0) }.count, open = names.filter { name in holds(loose,name) || loose.contains { $0.hasSuffix("/") && name.hasPrefix($0) } }.count
        if kept == names.count { return "known" }
        if kept > 0 || names.contains(where:{ holds(saved,$0) }) { return "some" }
        if open == names.count { return "outside" }
        guard open == 0, let listed = list(["ls-files"]), listed.isEmpty else { return "unknown" }
        return "ignored"
    }
}
