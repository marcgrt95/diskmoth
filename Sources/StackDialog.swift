import Foundation

/// The words of the confirmation. Kept apart from AppKit so that a test can read every case.
struct StackDialog {
    let title, text, list, button: String
    /// Set where the last version could go. The dialog then looks different and its button stays locked until the person ticks this.
    let tick: String?

    static func alarm(_ size: OwnSize,gain: Int64?) -> String {
        let grown = "\(size.freshUpper ? "Bis zu ":"")\(format(size.fresh)) eigenen Speicherplatz belegen die Dateien, die in den letzten sieben Tagen dazugekommen sind. "
        guard let gain, gain > 0 else { return grown+"DiskMoth zeigt, was sich dort sammelt." }
        return grown+"Beim Löschen sparst du \(format(gain))."
    }

    private static func noun(_ units: [StackUnit]) -> (one: String,many: String,this: String) {
        let kinds = Set(units.map(\.proof))
        guard kinds.count == 1, let kind = kinds.first else { return ("Paket","Pakete","Dieses Paket") }
        switch kind {
        case .superseded: return ("älteren Build","ältere Builds","Dieser Build")
        case .copy: return ("Kopie","Kopien","Diese Kopie")
        case .archived: return ("entpacktes Paket","entpackte Pakete","Dieses Paket")
        case .temporary: return ("temporäres Paket","temporäre Pakete","Dieses Paket")
        case .chosen: return ("ausgewähltes Paket","ausgewählte Pakete","Dieses Paket")
        }
    }

    init(_ f: StackCheckpoint) {
        // Older steps without a name go with the last one, so a number would be wrong.
        title = f.history ? "Alle Zwischenstände von Codex löschen?":f.refs.count == 1 ? "1 Zwischenstand von Codex löschen?":"\(f.refs.count) Zwischenstände von Codex löschen?"
        tick = f.unique.isEmpty ? nil:"Ich brauche die früheren Fassungen meiner Dateien nicht mehr."
        var parts = ["Du sparst \(format(f.bytes)). Die Zwischenstände landen nicht im Papierkorb.",
            "Danach kann Codex nicht mehr zeigen, was sich bei älteren Schritten in diesem Projekt geändert hat. Deine Commits, deine Projektdateien und der Git-Index bleiben unverändert."]
        if f.history {
            parts[1] = "Danach kann Codex nicht mehr zeigen, was sich bei älteren Schritten in diesem Projekt geändert hat. Deine Projektdateien und der Git-Index bleiben unverändert."
            if f.unique.isEmpty { parts.append("Dieses Projekt hat keinen Commit. Frühere Fassungen gibt es nur in den Zwischenständen.") }
        }
        switch f.unique.count {
        case 0: parts.append("Alle Dateien aus den Zwischenständen liegen auch im Projektordner, jeweils mit demselben Inhalt.")
        case 1: parts.append("Eine Dateiversion gibt es nur in den Zwischenständen. Du löschst sie endgültig.")
        default: parts.append("\(f.unique.count) Dateiversionen gibt es nur in den Zwischenständen. Du löschst sie endgültig.")
        }
        parts.append("Beim Löschen sperrt DiskMoth den Git-Index. Meldet Git „index.lock exists“, warte kurz und lösche die Sperre nicht von Hand.")
        if f.mixed > 0 { parts.append("Ein Teil der Daten bleibt erhalten, weil Git ihn zusammen mit anderen Projektdaten gespeichert hat.") }
        if !f.unique.isEmpty { parts.insert(f.history ? "Das Projekt hat noch keinen Commit, und frühere Fassungen deiner Dateien liegen nur in diesen Zwischenständen. Nach dem Löschen bleibt dir nur der aktuelle Stand im Projektordner. Brich im Zweifel ab."
            :"Einige frühere Fassungen deiner Dateien liegen nur in diesen Zwischenständen. Nach dem Löschen bleiben dir der aktuelle Stand im Projektordner und die in Git gesicherten Fassungen. Brich im Zweifel ab.",at:0) }
        text = parts.joined(separator:"\n\n")
        let singles = f.unique.sorted { $0.bytes == $1.bytes ? $0.path < $1.path:$0.bytes > $1.bytes }
        func line(_ s: StackCheckpoint.Single) -> String {
            format(s.bytes).padding(toLength:10,withPad:" ",startingAt:0)+(s.path.isEmpty ? "ohne Namen, "+s.object.prefix(12):s.path)
        }
        list = "Projekt\n"+f.repo+(singles.isEmpty ? "":"\n\nNur in den Zwischenständen · Größe nach dem Entpacken · größte zuerst\n"+singles.map(line).joined(separator:"\n"))
        button = "Zwischenstände löschen"
    }

    init(_ p: StackPackage,later: Bool) {
        let n = p.units.count, word = Self.noun(p.units), chosen = p.units.contains { $0.proof == .chosen }
        title = n == 1 ? "1 \(word.one) löschen\(later ? ", sobald die Aufgaben fertig sind":"")?"
            :"\(n) \(word.many) löschen\(later ? ", sobald die Aufgaben fertig sind":"")?"
        tick = chosen ? "Ich habe nachgesehen und brauche diese Dateien nicht mehr.":nil
        var parts = chosen ? [p.worth?.high == false ? "Prüfe noch einmal, ob du den gesamten Inhalt der ausgewählten Ordner löschen möchtest. Brich im Zweifel ab und sieh im Finder nach."
            :"Das könnte die einzige Fassung deiner Dateien sein. Lösche sie nur, wenn du ganz sicher bist, dass du sie nicht mehr brauchst. Brich im Zweifel ab und sieh im Finder nach."]:[]
        let more = p.possible > 0 ? " Weitere \(format(p.possible)) sparst du nur, wenn keine Kopie außerhalb der Auswahl dieselben Speicherblöcke nutzt.":""
        parts.append("Du sparst mindestens \(format(p.gain)).\(more) Gelöschte Dateien landen nicht im Papierkorb.")
        if chosen {
            // The same name in ten builds is one word for the person.
            let names = p.unique.map { ($0 as NSString).lastPathComponent }.reduce(into:[String]()) { if !$0.contains($1) { $0.append($1) } }
            let first = Array(names.prefix(3)), rest = p.uniqueCount-p.unique.filter { first.contains(($0 as NSString).lastPathComponent) }.count
            parts.append("Du hast selbst ausgewählt, was du löschen möchtest. DiskMoth kann nicht bestätigen, dass du es nicht mehr brauchst. "+(names.isEmpty
                ? "Jede ausgewählte Datei gibt es auch in einem Paket, das du behältst."
                :"Du löschst \(rest > 0 || first.count < 2 ? first.joined(separator:", "):first.dropLast().joined(separator:", ")+" und "+first.last!)\(rest > 0 ? " und \(rest) weitere Datei\(rest == 1 ? "":"en")":"") endgültig. DiskMoth hat dafür in den übrigen Paketen keine Kopie gefunden."))
        } else {
            let kinds = Set(p.units.map(\.proof))
            var lost = [String]()
            if kinds.contains(.superseded) { lost.append("Gelöschte Builds lassen sich nicht wiederherstellen. Du kannst sie auch nicht mehr starten oder vergleichen. Die übrigen Fassungen sind vollständig und unverändert. DiskMoth hat nicht geprüft, ob sie laufen.") }
            if kinds.contains(.copy) { lost.append("Für jede gelöschte Kopie behältst du eine Fassung mit identischem Inhalt.") }
            if kinds.contains(.archived) { lost.append("Jedes entpackte Paket ist vollständig in der ZIP-Datei daneben enthalten. Die ZIP-Datei bleibt erhalten.") }
            if kinds.contains(.temporary) { lost.append("Gelöschte temporäre Pakete lassen sich nicht wiederherstellen.") }
            parts.append(lost.joined(separator:" "))
        }
        if p.uniqueCount > 0 && !chosen {
            parts.append(p.uniqueCount == 1 ? "Eine Datei fehlt in den übrigen Fassungen. Deshalb behältst du das Paket mit dieser Datei.":"\(p.uniqueCount) Dateien fehlen in den übrigen Fassungen. Deshalb behältst du die Pakete mit diesen Dateien.")
        }
        parts.append(later
            ? "Die Freigabe gilt 24 Stunden und nur für diese Fassungen. Sie verfällt, wenn du DiskMoth beendest. Vor dem Löschen prüft DiskMoth alles erneut. Geänderte Pakete bleiben erhalten. Das gilt auch, wenn sich die Fassung ändert, die du behalten willst."
            :"DiskMoth prüft jedes Paket direkt vor dem Löschen erneut. Was sich geändert hat oder gerade in Gebrauch ist, bleibt erhalten.")
        text = parts.joined(separator:"\n\n")
        func line(_ u: StackUnit) -> String { format(u.bytes).padding(toLength:10,withPad:" ",startingAt:0)+u.path }
        var blocks = ["Wird gelöscht\n"+p.units.map(line).joined(separator:"\n")]
        // The person approves what stays as well: these versions back the proofs.
        let backing = Set(p.units.compactMap(\.witness)).union(p.kept).sorted()
        if !backing.isEmpty { blocks.append("Bleibt\n"+backing.map { String(repeating:" ",count:10)+$0 }.joined(separator:"\n")) }
        if chosen, !p.unique.isEmpty { blocks.append("Fehlt in allen Fassungen, die du behältst\n"+p.unique.map { String(repeating:" ",count:10)+$0 }.joined(separator:"\n")) }
        list = blocks.joined(separator:"\n\n")
        button = later ? "Löschen vormerken":"Endgültig löschen"
    }
}
