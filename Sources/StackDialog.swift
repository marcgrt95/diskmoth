import Foundation

/// The words of the confirmation. Kept apart from AppKit so that a test can read every case.
struct StackDialog {
    let title, text, list, button: String
    /// Set where the last version could go. The dialog then looks different and its button stays locked until the person ticks this.
    let tick: String?

    static func alarm(_ size: OwnSize,gain: Int64?) -> String {
        let grown = dm("\(size.freshUpper ? dm("Bis zu "):"")\(format(size.fresh)) eigenen Speicherplatz belegen die Dateien, die in den letzten sieben Tagen dazugekommen sind. ")
        guard let gain, gain > 0 else { return grown+dm("DiskMoth zeigt, was sich dort sammelt.") }
        return grown+dm("Beim Löschen sparst du \(format(gain)).")
    }

    private static func noun(_ units: [StackUnit]) -> (one: String,many: String,this: String) {
        let kinds = Set(units.map(\.proof))
        guard kinds.count == 1, let kind = kinds.first else { return (dm("Paket"),dm("Pakete"),dm("Dieses Paket")) }
        switch kind {
        case .superseded: return (dm("älteren Build"),dm("ältere Builds"),dm("Dieser Build"))
        case .copy: return (dm("Kopie"),dm("Kopien"),dm("Diese Kopie"))
        case .archived: return (dm("entpacktes Paket"),dm("entpackte Pakete"),dm("Dieses Paket"))
        case .temporary: return (dm("temporäres Paket"),dm("temporäre Pakete"),dm("Dieses Paket"))
        case .chosen: return (dm("ausgewähltes Paket"),dm("ausgewählte Pakete"),dm("Dieses Paket"))
        }
    }

    init(_ f: StackCheckpoint) {
        // Older steps without a name go with the last one, so a number would be wrong.
        title = f.history ? dm("Alle Zwischenstände von Codex löschen?"):f.refs.count == 1 ? dm("1 Zwischenstand von Codex löschen?"):dm("\(f.refs.count) Zwischenstände von Codex löschen?")
        tick = f.unique.isEmpty ? nil:dm("Ich brauche die früheren Fassungen meiner Dateien nicht mehr.")
        var parts = [dm("Du sparst \(format(f.bytes)). Die Zwischenstände landen nicht im Papierkorb."),
            dm("Danach kann Codex nicht mehr zeigen, was sich bei älteren Schritten in diesem Projekt geändert hat. Deine Commits, deine Projektdateien und der Git-Index bleiben unverändert.")]
        if f.history {
            parts[1] = dm("Danach kann Codex nicht mehr zeigen, was sich bei älteren Schritten in diesem Projekt geändert hat. Deine Projektdateien und der Git-Index bleiben unverändert.")
            if f.unique.isEmpty { parts.append(dm("Dieses Projekt hat keinen Commit. Frühere Fassungen gibt es nur in den Zwischenständen.")) }
        }
        switch f.unique.count {
        case 0: parts.append(dm("Alle Dateien aus den Zwischenständen liegen auch im Projektordner, jeweils mit demselben Inhalt."))
        case 1: parts.append(dm("Eine Dateiversion gibt es nur in den Zwischenständen. Du löschst sie endgültig."))
        default: parts.append(dm("\(f.unique.count) Dateiversionen gibt es nur in den Zwischenständen. Du löschst sie endgültig."))
        }
        parts.append(dm("Beim Löschen sperrt DiskMoth den Git-Index. Meldet Git „index.lock exists“, warte kurz und lösche die Sperre nicht von Hand."))
        if f.mixed > 0 { parts.append(dm("Ein Teil der Daten bleibt erhalten, weil Git ihn zusammen mit anderen Projektdaten gespeichert hat.")) }
        if !f.unique.isEmpty { parts.insert(f.history ? dm("Das Projekt hat noch keinen Commit, und frühere Fassungen deiner Dateien liegen nur in diesen Zwischenständen. Nach dem Löschen bleibt dir nur der aktuelle Stand im Projektordner. Brich im Zweifel ab.")
            :dm("Einige frühere Fassungen deiner Dateien liegen nur in diesen Zwischenständen. Nach dem Löschen bleiben dir der aktuelle Stand im Projektordner und die in Git gesicherten Fassungen. Brich im Zweifel ab."),at:0) }
        text = parts.joined(separator:"\n\n")
        let singles = f.unique.sorted { $0.bytes == $1.bytes ? $0.path < $1.path:$0.bytes > $1.bytes }
        func line(_ s: StackCheckpoint.Single) -> String {
            format(s.bytes).padding(toLength:10,withPad:" ",startingAt:0)+(s.path.isEmpty ? dm("ohne Namen, ")+s.object.prefix(12):s.path)
        }
        list = dm("Projekt\n")+f.repo+(singles.isEmpty ? "":dm("\n\nNur in den Zwischenständen · Größe nach dem Entpacken · größte zuerst\n")+singles.map(line).joined(separator:"\n"))
        button = dm("Zwischenstände löschen")
    }

    init(_ p: StackPackage,later: Bool) {
        let n = p.units.count, word = Self.noun(p.units), chosen = p.units.contains { $0.proof == .chosen }
        title = n == 1 ? dm("1 \(word.one) löschen\(later ? dm(", sobald die Aufgaben fertig sind"):"")?")
            :dm("\(n) \(word.many) löschen\(later ? dm(", sobald die Aufgaben fertig sind"):"")?")
        tick = chosen ? dm("Ich habe nachgesehen und brauche diese Dateien nicht mehr."):nil
        var parts = chosen ? [p.worth?.high == false ? dm("Prüfe noch einmal, ob du den gesamten Inhalt der ausgewählten Ordner löschen möchtest. Brich im Zweifel ab und sieh im Finder nach.")
            :dm("Das könnte die einzige Fassung deiner Dateien sein. Lösche sie nur, wenn du ganz sicher bist, dass du sie nicht mehr brauchst. Brich im Zweifel ab und sieh im Finder nach.")]:[]
        let more = p.possible > 0 ? dm(" Weitere \(format(p.possible)) sparst du nur, wenn keine Kopie außerhalb der Auswahl dieselben Speicherblöcke nutzt."):""
        parts.append(dm("Du sparst mindestens \(format(p.gain)).\(more) Gelöschte Dateien landen nicht im Papierkorb."))
        if chosen {
            // The same name in ten builds is one word for the person.
            let names = p.unique.map { ($0 as NSString).lastPathComponent }.reduce(into:[String]()) { if !$0.contains($1) { $0.append($1) } }
            let first = Array(names.prefix(3)), rest = p.uniqueCount-p.unique.filter { first.contains(($0 as NSString).lastPathComponent) }.count
            parts.append(dm("Du hast selbst ausgewählt, was du löschen möchtest. DiskMoth kann nicht bestätigen, dass du es nicht mehr brauchst. ")+(names.isEmpty
                ? dm("Jede ausgewählte Datei gibt es auch in einem Paket, das du behältst.")
                :dm("Du löschst \(rest > 0 || first.count < 2 ? first.joined(separator:", "):first.dropLast().joined(separator:", ")+dm(" und ")+first.last!)\(rest > 0 ? dm(" und \(rest) weitere Datei\(rest == 1 ? "":(DiskLanguage.german ? "en":"s"))"):"") endgültig. DiskMoth hat dafür in den übrigen Paketen keine Kopie gefunden.")))
        } else {
            let kinds = Set(p.units.map(\.proof))
            var lost = [String]()
            if kinds.contains(.superseded) { lost.append(dm("Gelöschte Builds lassen sich nicht wiederherstellen. Du kannst sie auch nicht mehr starten oder vergleichen. Die übrigen Fassungen sind vollständig und unverändert. DiskMoth hat nicht geprüft, ob sie laufen.")) }
            if kinds.contains(.copy) { lost.append(dm("Für jede gelöschte Kopie behältst du eine Fassung mit identischem Inhalt.")) }
            if kinds.contains(.archived) { lost.append(dm("Jedes entpackte Paket ist vollständig in der ZIP-Datei daneben enthalten. Die ZIP-Datei bleibt erhalten.")) }
            if kinds.contains(.temporary) { lost.append(dm("Gelöschte temporäre Pakete lassen sich nicht wiederherstellen.")) }
            parts.append(lost.joined(separator:" "))
        }
        if p.uniqueCount > 0 && !chosen {
            parts.append(p.uniqueCount == 1 ? dm("Eine Datei fehlt in den übrigen Fassungen. Deshalb behältst du das Paket mit dieser Datei."):dm("\(p.uniqueCount) Dateien fehlen in den übrigen Fassungen. Deshalb behältst du die Pakete mit diesen Dateien."))
        }
        parts.append(later
            ? dm("Die Freigabe gilt 24 Stunden und nur für diese Fassungen. Sie verfällt, wenn du DiskMoth beendest. Vor dem Löschen prüft DiskMoth alles erneut. Geänderte Pakete bleiben erhalten. Das gilt auch, wenn sich die Fassung ändert, die du behalten willst.")
            :dm("DiskMoth prüft jedes Paket direkt vor dem Löschen erneut. Was sich geändert hat oder gerade in Gebrauch ist, bleibt erhalten."))
        text = parts.joined(separator:"\n\n")
        func line(_ u: StackUnit) -> String { format(u.bytes).padding(toLength:10,withPad:" ",startingAt:0)+u.path }
        var blocks = [dm("Wird gelöscht\n")+p.units.map(line).joined(separator:"\n")]
        // The person approves what stays as well: these versions back the proofs.
        let backing = Set(p.units.compactMap(\.witness)).union(p.kept).sorted()
        if !backing.isEmpty { blocks.append(dm("Bleibt\n")+backing.map { String(repeating:" ",count:10)+$0 }.joined(separator:"\n")) }
        if chosen, !p.unique.isEmpty { blocks.append(dm("Fehlt in allen Fassungen, die du behältst\n")+p.unique.map { String(repeating:" ",count:10)+$0 }.joined(separator:"\n")) }
        list = blocks.joined(separator:"\n\n")
        button = later ? dm("Löschen vormerken"):dm("Endgültig löschen")
    }
}
