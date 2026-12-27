import Foundation

@main
struct LanguageChoice {
    static func main() {
        for tag in ["de", "de-DE", "de-AT", "de_CH", "DE-Latn-DE"] {
            precondition(DiskLanguage.usesGerman(tag), tag)
        }
        for tag in [nil, "", "da", "en-DE", "fr-CH", "ja-JP", "deu"] {
            precondition(!DiskLanguage.usesGerman(tag), tag ?? "nil")
        }
        print("German first preference and English fallback OK")
    }
}
