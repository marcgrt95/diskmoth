<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/lockup-dark.svg">
  <img src="Docs/lockup-light.svg" alt="DiskMoth" width="280">
</picture>

[English quick start](#english-quick-start) · [Erste Schritte](#in-drei-schritten-starten) · [Für Entwickler](#entwicklung)

DiskMoth ist eine kostenlose App für macOS ab Version 13. Sie zeigt dir, wie viel Platz auf deinem Mac frei ist, welche Ordner gewachsen sind und wo du Platz zurückgewinnen kannst.

Prüfe die Vorschläge und entscheide selbst, was weg kann. DiskMoth zeigt dir vor dem Löschen die genauen Pfade. Backups verwaltest du in der jeweiligen App.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/43b1ef89-9381-4e48-961d-a48dd8490a98">
  <img src="https://github.com/user-attachments/assets/99dba6ec-5d24-4f57-b455-4e6fe15ea46a" alt="DiskMoth mit Mondfalter in der Seitenleiste. Die Ansicht Aufräumen zeigt den Speicherverlauf und Vorschläge mit Beispieldaten.">
</picture>

## In drei Schritten starten

1. Installiere auf deinem Mac die Xcode Command Line Tools mit `xcode-select --install`, falls dir Git oder Swift fehlen. Du brauchst eine aktuelle Swift-Toolchain mit macOS-SDK.
2. Baue DiskMoth im Terminal. Der Build braucht weder einen Apple-Entwickleraccount noch ein eigenes Zertifikat.

   ```bash
   git clone https://github.com/marcgrt95/diskmoth.git
   cd diskmoth
   ./build.sh
   open .build/DiskMoth.app
   ```

3. Lass die erste Messung durchlaufen. Unter **Messung & Zugriff** siehst du, was macOS lesen lässt. Bei Bedarf verschiebst du die beendete App in deinen Ordner `~/Applications` und erteilst ihr unter **Datenschutz & Sicherheit → Festplattenvollzugriff** Zugriff. Ein neuer lokal signierter Build kann eine erneute Freigabe erfordern.

Die Menüleiste zeigt den aktuellen freien Speicher. Schließt du das Fenster, misst DiskMoth weiter. Das **×** oben rechts in der App beendet auch die Hintergrundmessung. Den Start bei der Anmeldung kannst du selbst einschalten.

## Wo anfangen?

| Frage | Ansicht |
| --- | --- |
| Was kann ich heute freigeben? | **Aufräumen** zeigt die größte geprüfte Gruppe und die Folgen einer Änderung. Öffne den Vorschlag, prüfe die einzelnen Pfade und wähle selbst aus. |
| Was ist heute gewachsen? | **Verlauf** vergleicht Messpunkte und Vollscans. Schreibzugriffe, Pfadzuwachs und ungeklärter Platzverlust stehen getrennt. |
| Warum liegen hier so viele Testversionen? | **Stapel** gruppiert ähnliche Pakete und zeigt, wofür eine spätere Fassung oder eine Kopie vorliegt. |
| Welches Projekt kostet mich Platz? | Wähle unter **Projekte** oder **Messung & Zugriff** den übergeordneten Ordner, etwa `~/Developer`. Die direkten Unterordner werden getrennt ausgewertet. Du kannst auch ein einzelnes Git-Repository auswählen. |
| Was kann ich ohne Löschen sparen? | **Gleiche Dateien zusammenlegen** vergleicht Inhalte vor dem Tausch. Auf APFS können mehrere Dateien dieselben Blöcke nutzen und sich danach unabhängig ändern. |

DiskMoth sucht standardmäßig unabhängig vom freien Speicher nach Vorschlägen. **Ziel festlegen** ist optional. Mit **Einmalig prüfen** planst du einen konkreten Platzbedarf, etwa für einen Build.

**Möglicher Gewinn** ist eine Schätzung. Nur aktuell geprüfte Ordner, Stapel und gleiche Dateien gehen in die Summe ein. Geteilte Blöcke, Snapshots und gleichzeitige Schreibvorgänge können die tatsächliche Änderung beeinflussen. Die Nachmessung zeigt den freien Platz auf dem Volume. Eine manuelle Auswahl ohne vollständigen Beleg erfordert besondere Aufmerksamkeit. Eine endgültige Löschung umgeht den Papierkorb.

## Was lokal bleibt

DiskMoth misst den internen APFS-Container. Es speichert Verlauf, Regeln und Aufträge im Benutzerordner unter `~/Library/Application Support/DiskMoth`. Dateinamen, Pfade und Prozessnamen können darin vorkommen. Nutze auf einem Firmen-Mac nur die dort erlaubten Zugriffsrechte. Externe Volumes und Cloud-Inhalte müssen getrennt betrachtet werden.

Die App funktioniert ohne Konto und KI. Die Schaltfläche **Für KI vorbereiten** öffnet einen Text zum Prüfen und Kopieren. Kontrolliere die enthaltenen Pfade vor der Weitergabe. Wenn du einen Fehler meldest, verwende erfundene Pfade und Beispieldaten.

## CLI und optionale Integration

Die folgenden Abfragen lesen den Messstand der App. Starte sie nach der ersten Messung im Checkout.

```bash
diskmoth="$PWD/.build/DiskMoth.app/Contents/MacOS/DiskMoth"
"$diskmoth" assistent --json
"$diskmoth" agent cleanup --json
"$diskmoth" agent stacks --json
"$diskmoth" loeschpruefung --json "$HOME/Developer/Demo/node_modules"
```

`recovery.total` nennt die gemeinsame Schätzung in Bytes. Fehlende Messwerte bleiben offen. `eligibleForDialog` bedeutet, dass du den Pfad zur Prüfung auswählen kannst. Die Bestätigung erfolgt in der App. Nur die App führt bestätigte Aufräumaktionen aus.

Codex und Claude können optional über die [lokalen Hooks](Tools/Hooks/README.md) und den MCP-Server mit DiskMoth arbeiten. Die Hooks werden separat eingerichtet. Der Server startet mit `"$diskmoth" mcp` und kommuniziert über stdin und stdout. Lokale Agenten können auch Aufgaben registrieren oder einen Dialog anfragen.

## Entwicklung

Swift und AppKit mit lokaler WebKit-Oberfläche. Die Tests verwenden künstliche Daten. Für eigene Prüfinstanzen immer einen neuen temporären Verlauf und eine künstliche Wurzel setzen.

```bash
trial="$(mktemp -d /private/tmp/diskmoth-demo.XXXXXXXX)"
export DISKMOTH_HOME="$trial/history" DISKMOTH_WURZEL="$trial/tree"
mkdir -p "$DISKMOTH_HOME" "$DISKMOTH_WURZEL"
diskmoth="$PWD/.build/DiskMoth.app/Contents/MacOS/DiskMoth"
bash Tests/scanner.sh "$diskmoth"
bash Tests/ablauf.sh "$diskmoth"
bash Tests/nachmessung.sh
bash Tests/scenarios.sh "$diskmoth" --release 4.2
python3 -B Tests/portable.py "$diskmoth"
node Tests/panel.test.js
```

Für die WebKit- und Chromium-Tests brauchst du zusätzlich Playwright mit beiden Browsern. Starte den Test mit `node Tests/webview.js`. Die App selbst braucht weder Node noch Playwright.

## English quick start

DiskMoth is a local disk usage and cleanup app for macOS 13 or later. Its interface is in German. It explains changes in free space, groups old builds and can share storage between identical files on APFS. It also works without developer tools running, a subscription or an AI account.

Clone this repository and run `./build.sh` on a Mac with a recent Swift toolchain and macOS SDK. Open `.build/DiskMoth.app`. If you grant Full Disk Access, keep the app at a stable path and check the permission after rebuilding.

Start on **Aufräumen** (cleanup). **Jetzt frei** shows free space and **Möglicher Gewinn** estimates how much you could reclaim. **Verlauf** shows when it changed. Under **Messung & Zugriff** you can select a folder containing projects or a single Git repo. **Endgültig löschen** permanently removes the selected files. Review each path before confirming.

[MIT-Lizenz](LICENSE)
