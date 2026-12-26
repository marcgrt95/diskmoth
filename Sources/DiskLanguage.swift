import Foundation

/// Pick the first preference only. A secondary German locale must not win on a French Mac.
enum DiskLanguage {
    static func usesGerman(_ language: String?) -> Bool {
        language?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first == "de"
    }
    static let german: Bool = {
        let env = ProcessInfo.processInfo.environment
        if let override = env["DISKMOTH_LANGUAGE"], ["en","de"].contains(override) {
            return override == "de"
        }
        return usesGerman(Locale.preferredLanguages.first)
    }()
    static let locale = Locale(identifier: german ? "de_DE" : "en_US")

    private static let catalog: [String:String] = {
        guard !german, let url = Bundle.main.url(forResource: "English", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let table = try? JSONDecoder().decode([String:String].self, from: data) else { return [:] }
        return table
    }()
    static var pageScript: String? {
        guard !german, let data = try? JSONEncoder().encode(catalog) else { return nil }
        return "window.diskMothEnglish = " + String(decoding: data, as: UTF8.self) + ";"
    }

    static func lookup(_ text: String) -> String {
        guard !german else { return text }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let result = catalog[key], let range = text.range(of: key) else { return text }
        return text.replacingCharacters(in: range, with: result)
    }
}

/// Keep user data out of lookup keys. Interpolated values can contain braces or even
/// translations themselves and must never be treated as format strings.
struct DiskCopy: ExpressibleByStringInterpolation, StringInterpolationProtocol {
    typealias StringInterpolation = DiskCopy
    var pattern = ""
    var arguments = [String]()
    init(stringLiteral value: String) { pattern = value }
    init(stringInterpolation: DiskCopy) { self = stringInterpolation }
    init(literalCapacity: Int, interpolationCount: Int) {
        pattern.reserveCapacity(literalCapacity)
        arguments.reserveCapacity(interpolationCount)
    }
    mutating func appendLiteral(_ text: String) { pattern += text }
    mutating func appendInterpolation<T>(_ value: T) {
        pattern += "{\(arguments.count)}"
        arguments.append(String(describing: value))
    }
    private static let slots = try! NSRegularExpression(pattern: #"\{([0-9]+)\}"#)
    var rendered: String {
        let text = DiskLanguage.lookup(pattern)
        if arguments.isEmpty { return text }
        let out = NSMutableString(string: text)
        let matches = Self.slots.matches(in: text, range: NSRange(location: 0, length: out.length))
        for match in matches.reversed() {
            if let i = Int(out.substring(with: match.range(at: 1))), arguments.indices.contains(i) {
                out.replaceCharacters(in: match.range, with: arguments[i])
            }
        }
        return out as String
    }
}

func dm(_ copy: DiskCopy) -> String { copy.rendered }
