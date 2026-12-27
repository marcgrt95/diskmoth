import Foundation

enum FinalCutMedia: String, Hashable {
    case render, optimized, proxy, transcoded

    var title: String {
        switch self {
        case .render: return dm("Renderdateien")
        case .optimized: return dm("Optimierte Medien")
        case .proxy: return dm("Proxy-Medien")
        case .transcoded: return dm("Umcodierte Medien")
        }
    }

    /// Final Cut stores generated media in an event inside a library.
    static func locate(_ path: String) -> (library: URL, event: URL, media: FinalCutMedia)? {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        let media: FinalCutMedia
        let event: URL
        switch (url.lastPathComponent, parent.lastPathComponent) {
        case ("Render Files", _): media = .render; event = parent
        case ("Transcoded Media", _): media = .transcoded; event = parent
        case ("High Quality Media", "Transcoded Media"): media = .optimized; event = parent.deletingLastPathComponent()
        case ("Proxy Media", "Transcoded Media"): media = .proxy; event = parent.deletingLastPathComponent()
        default: return nil
        }
        let library = event.deletingLastPathComponent()
        guard library.pathExtension == "fcpbundle" else { return nil }
        return (library, event, media)
    }
}

struct HuggingFaceModel: Decodable {
    let id: String
    let size: String

    var name: String { String(id.dropFirst("model/".count)) }
    var folder: String { "models--" + name.replacingOccurrences(of: "/", with: "--") }

    static func parse(_ data: Data) -> [Self]? {
        guard let rows = try? JSONDecoder().decode([Self].self, from: data) else { return nil }
        var seen = Set<String>()
        return rows.filter {
            $0.id.range(of: #"\Amodel/[A-Za-z0-9_][A-Za-z0-9_.-]*(?:/[A-Za-z0-9_][A-Za-z0-9_.-]*)?\z"#,
                        options: .regularExpression) != nil && !$0.name.contains("--") && !$0.name.contains("..")
                && seen.insert($0.id).inserted
        }
    }

    static func listed(in hub: String) -> [Self]? {
        let tools = ["/opt/homebrew/bin/hf","/usr/local/bin/hf"]
        let environment = ["HOME":"/var/empty","PATH":"/usr/bin:/bin","PYTHONNOUSERSITE":"1",
                           "HF_HUB_OFFLINE":"1","HF_HUB_DISABLE_TELEMETRY":"1"]
        if Archive.testLocation != nil {
            let env = ProcessInfo.processInfo.environment
            guard Archive.permitsTestConfirmation(paths:[hub]), env["HF_TEST_NO_REPORT"]==nil,
                  let json = env["HF_TEST_REPORT"],json.utf8.count<=1048576 else { return nil }
            return parse(Data(json.utf8))
        }
        guard let tool = tools.first(where: { FileManager.default.isExecutableFile(atPath:$0) }),
              let result = execute(tool,["cache","ls","--cache-dir",hub,"--format","json"],timeout:5,cwd:"/",
                                   outputLimit:1048576,environment:environment,clean:true),
              result.status==0 else { return nil }
        return parse(result.output)
    }

    static func quotedCache(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func preview(in hub: String) -> String {
        "hf cache rm " + id + " --dry-run --cache-dir " + Self.quotedCache(hub)
    }
}
