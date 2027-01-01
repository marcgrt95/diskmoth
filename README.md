<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/lockup-dark.svg">
  <img src="Docs/lockup-light.svg" alt="DiskMoth" width="280">
</picture>

[English quick start](#english-quick-start) · [Erste Schritte](#in-drei-schritten-starten) · [Für Entwickler](#entwicklung)

DiskMoth ist eine kostenlose App für macOS ab Version 13. Sie zeigt dir, was deinen Mac auslastet, wie viel Platz auf deinem Mac frei ist, welche Ordner gewachsen sind und wo du Platz zurückgewinnen kannst.

Wenn Deutsch in macOS an erster Stelle steht, spricht DiskMoth Deutsch. In allen anderen Fällen wählt die App Englisch.

Prüfe die Vorschläge und entscheide selbst, was weg kann. DiskMoth zeigt dir vor dem Löschen die genauen Pfade. Backups verwaltest du in der jeweiligen App.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/43b1ef89-9381-4e48-961d-a48dd8490a98">
  <img src="https://github.com/user-attachments/assets/99dba6ec-5d24-4f57-b455-4e6fe15ea46a" alt="DiskMoth mit Mondfalter in der Seitenleiste. Die Ansicht Aufräumen zeigt den Speicherverlauf und Vorschläge mit Beispieldaten.">
</picture>

## DiskMoth 5.0 · Build 56

Bei geschlossenem Fenster behält die Menüleiste den letzten Lastwert. Die App speichert die Messungen weiter und lädt die Kurve beim Öffnen neu. Die Liste der Projektdateien wird beim Öffnen aus dem letzten Bestand aufgebaut.

Der Empfänger wartet bei parallelen Meldungen kurz auf die Warteschlange. Wenn sich ein Ordner während der Claude-Messung ändert, kann der Empfänger die Stichprobe einmal im verbleibenden Zeitbudget wiederholen. Er verwirft dabei den ersten Versuch. Fehlt der Start ganz, bleibt die Zuordnung offen. Die App rekonstruiert keine Ausgangswerte aus späteren Meldungen.


Der automatische Vollscan berücksichtigt die CPU-Zeit des Lesethreads. Je nach Auslastung kann er länger dauern. Manuelle Scans starten ohne diese Pausen. Beim automatischen Dateivergleich setzt DiskMoth die Arbeit bei der ersten offenen Größengruppe fort. Vor einer Aktion prüft die App die Dateien erneut.

Die Zustandsabfrage zählt nur Empfänger 56 als aktuell. Ältere Meldungen bleiben sichtbar. Die App bündelt bei eindeutiger Zuordnung den Eingang und den Arbeitsschritt in einer Transaktion. Neue Datenbanken nutzen Seiten mit 1 KiB. Bestehende Datenbanken behalten ihre Seitengröße. `Tests/writes55.py` prüft das Wachstum des SQLite-Protokolls mit acht Schritten. Die physische Schreibrate des Macs wird dabei nicht gemessen.


**Kurzabfrage für Codex und Claude**

`assistent --top --json` liest den vorhandenen Bestand. `dialog` zeigt bis zu fünf Vorschläge der App nach geschätztem privatem Gewinn. `priorities.items` listet bis zu fünf getrennte Projektpfade nach belegter Größe. `allocatedBytes` ist kein freier Gewinn. Die Listen lassen sich nicht addieren. Prüfe Alter, Herkunft, Verweise, Nutzung und Wiederherstellung im Projekt. Bei `activity: owner_check` gilt die Sitzungsregel für den Dialog. Eine neue Messung oder ein Aufruf der App ist für die Projektprüfung freiwillig. Dasselbe Inventar nutzen das Fenster, `agent status`, `agent cleanup` und die zugehörigen MCP-Werkzeuge.

**Übergabe am Ende eines Laufs**

Die Sitzung kann ihre eigenen Ausgaben mit `agent register --session ID --path PFAD --kind test-export --purpose reproducible-v1 --retain until-finish --json` melden. Wie bei allen Änderungen an der Sitzung braucht sie ihren Besitznachweis über die Standardeingabe. Das geht auch für `package-cache` und `import-cache`. Nach erfolgreichem Ende zeigt `projectHandoff` bis zu fünf Hinweise zur Prüfung. DiskMoth unterscheidet ausdrücklich gemeldete Ausgaben (`completed_declaration`) von automatisch erkannten neuen Caches (`completed_cache`). Ersetzte und gemeinsam beanspruchte Ausgaben zählen nicht. Der Hinweis gilt für den gemeldeten Stand. Einzelne Dateien können sich seitdem geändert haben. Die Übergabe erteilt keine Löschrechte.

**Hintergrundbetrieb und Messgrenzen**

Die App lädt die Oberfläche beim ersten Öffnen. Bei geschlossenem Fenster teilen sich die automatischen Dateivergleiche ein Lesebudget von 512 KiB pro Sekunde. Das gilt für die verglichenen Daten, zusätzliche Systemzugriffe sind möglich. Die Vorschau großer Stapel kann dadurch länger dauern. Die App bündelt Messwerte und verschiebt erfolglose Vergleiche je Pfad um bis zu zwei Minuten. Sitzungen mit unklarem Kontakt zählen weiter bei Überschneidungen. Ein ausbleibender Messwert bleibt offen. Der Empfänger für Build 54 erkennt einfache Leseaufrufe und vergleicht bei eindeutigen Ausgabezielen nur deren Stand vor und nach dem Aufruf. Weitere Nebenausgaben sind dabei nicht erfasst. Eine Zuordnung belegt das gemeldete Ziel und den beobachteten Unterschied, keine alleinige Verursachung. [Hinweise zum optionalen Update der Hooks](Tools/Hooks/README.md).

Die isolierte Prüfung `python3 -B Tests/field54.py BINARY` nutzt den lokalen Build aus `.build` und einen eigenen temporären Verlauf.

**Build 54 for local tools.** Run `assistent --top --json` for up to five app suggestions and five independent project checks. Only the first list estimates reclaimable space. Never add the lists together. Active sessions and missing reports do not prohibit independent checks under the project’s own rules. A successful session can hand off reproducible outputs with the existing registration command, purpose `reproducible-v1` and retention `until-finish`. Check `projectHandoff` for owner declarations and automatically detected caches. Neither grants deletion rights. The optional hook update compares explicit output targets only. Side effects elsewhere may be absent.


DiskMoth unterstützt Codex und Claude auf Wunsch. Die zuständige Projektsitzung darf eigene, belegbar reproduzierbare und ungenutzte Ausgaben nach ihren Projektregeln selbst beurteilen. Der Bestätigungsdialog gilt für Aktionen in DiskMoth. Eine aktive Sitzung, eine Meldelücke und die 15 Minuten Ruhezeit erfordern keine Wartezeit für die Projektprüfung.

Bei einer reinen Sitzungssperre nennt die Pfadprüfung für bekannte Ausgabeordner `ownerReview: project_rules_now`. Prüfe jede einzelne Ausgabe auf Herkunft, Verweise, Schutzmarker und aktuelle Nutzung. Die Angabe gilt nie pauschal für den Ordner. `--compare` zeigt auch bei laufender Sitzung identische Test-Apps mit dem nächsten Schritt `verify_unused_copy`. Das Vergleichsexemplar bleibt erhalten. Bei Teilprüfungen, Originalen, Belegen, fremden Dateien und unklarer Nutzung bleibt das Ergebnis offen. DiskMoth verändert über diese Hinweise keine Dateien.

DiskMoth is optional for both Codex and Claude. Session and cooldown flags govern DiskMoth actions. The project owner can check individual reproducible outputs right away under the project rules. Verify origin, references, protection markers and actual use. Keep the comparison copy, originals, evidence and work in progress. A match never authorizes deletion.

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
| Was hat meinen Mac ausgebremst? | **Auslastung** zeigt die größten Verbraucher am gewählten Messpunkt. |
| Was kann ich heute freigeben? | **Aufräumen** zeigt die größte geprüfte Gruppe und die Folgen einer Änderung. Öffne den Vorschlag, prüfe die einzelnen Pfade und wähle selbst aus. |
| Was ist heute gewachsen? | **Verlauf** vergleicht Messpunkte und Vollscans. Schreibzugriffe, Pfadzuwachs und ungeklärter Platzverlust stehen getrennt. |
| Warum liegen hier so viele Testversionen? | **Stapel** gruppiert ähnliche Pakete und zeigt, wofür eine spätere Fassung oder eine Kopie vorliegt. |
| Welches Projekt kostet mich Platz? | Wähle unter **Projekte** oder **Messung & Zugriff** den übergeordneten Ordner, etwa `~/Developer`. Die direkten Unterordner werden getrennt ausgewertet. Du kannst auch ein einzelnes Git-Repository auswählen. |
| Was kann ich ohne Löschen sparen? | **Gleiche Dateien zusammenlegen** vergleicht Inhalte vor dem Tausch. Auf APFS können mehrere Dateien dieselben Blöcke nutzen und sich danach unabhängig ändern. |

DiskMoth sucht standardmäßig unabhängig vom freien Speicher nach Vorschlägen. **Ziel festlegen** ist optional. Mit **Einmalig prüfen** planst du einen konkreten Platzbedarf, etwa für einen Build.

**Möglicher Gewinn** ist eine Schätzung. Nur aktuell geprüfte Ordner, Stapel und gleiche Dateien gehen in die Summe ein. Geteilte Blöcke, Snapshots und gleichzeitige Schreibvorgänge können die tatsächliche Änderung beeinflussen. Die Nachmessung zeigt den freien Platz auf dem Volume. Eine manuelle Auswahl ohne vollständigen Beleg erfordert besondere Aufmerksamkeit. Eine endgültige Löschung umgeht den Papierkorb.

## Was lokal bleibt

**Festplattenvollzugriff.** Beim Start und vor jedem Vollscan prüft die App, ob sie eine geschützte Systemdatei öffnen kann, ohne deren Inhalt zu lesen. App und CLI nutzen denselben Befund. Bleibt er unklar oder läuft die App nicht, ist keine verlässliche Aussage möglich. Gesperrte Pfade weist DiskMoth einzeln aus.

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

## Auslastung in DiskMoth 5.0

**Ab Build 46** laufen die Messung des freien Platzes und der Schutz offener Aufgaben ab dem Start. DiskMoth verteilt die weiteren Prüfungen auf die ersten Sekunden und verwendet unveränderte Verlaufsmarken über Updates hinweg.

**Löschprüfung für Agenten.** `loeschpruefung --json`, `agent check` und `storage_check` unterscheiden mit `dialogStatus` zwischen Schutz und fehlender Unterstützung. Bei `policy_unresolved` lässt sich eine Projekt- oder Kategorieregel noch nicht ausschließen. Der Pfad bleibt stehen. `protected`, `private_or_unreadable` und `path_unverified` bedeuten stehen lassen. Bei `not_indexed` fehlt ein eigener Scan-Eintrag, bei `no_rule` die passende Regel und bei `file_only` handelt es sich um eine Einzeldatei. Daraus folgt keine Löschfreigabe. Die Projektsitzung kann ihre eigenen Ausgaben mit Build-Beleg, unveränderter Dateiidentität und aktueller Nutzung gesondert beurteilen. Fremde Arbeit, Originale, Berichte und Rückfallkopien bleiben geschützt. Nur `eligibleForDialog=true` erlaubt die Auswahl im Dialog.

**Build 51** teilt das Lesebudget zwischen automatischer Stapelprüfung und Dateivergleich auf. In den ersten 45 Sekunden sind es zusammen 2 MiB/s, danach 4 MiB/s. Bei physischen Zugriffen über 8 MiB/s bremst DiskMoth zusätzlich. Die Hintergrundprüfung kann länger dauern. Manuelle Vergleiche und die letzte Prüfung vor einem Eingriff bleiben unverändert. Große Werkzeugschritte brauchen auch den neuen Hook-Empfänger. [Update und Grenzen](Tools/Hooks/README.md).

**Build 50** schreibt den Verlauf in Blöcken von bis zu 256 Messpunkten in eine einzige komprimierte Datei. Die bisherigen Versionen können sie weiterhin lesen. Vor dem Kürzen am bisherigen Limit von 12 MiB prüft DiskMoth im Zweifel noch einmal mit dem alten Verfahren. Beim Dateivergleich speichert die App die 32 Bytes jeder Prüfsumme direkt im Index und sortiert Einzelstücke vor der Git-Prüfung aus. Messabstände, Aufbewahrung und Schutzregeln bleiben gleich.

**Build 49** prüft bei Dateien ab 1 MiB in der automatischen Stapelvorschau zuerst Anfang und Ende. Bei einem Unterschied spart DiskMoth sich den Rest. Stimmen beide überein, liest es auch die Mitte vollständig. Nur innerhalb derselben Vorschau merkt es sich das Ergebnis für bis zu 4.096 unveränderte Dateipaare. Vor dem Löschen prüft DiskMoth erneut.

Beim Dublettenvergleich schließt DiskMoth einzelne neue Dateien aus, wenn ihre drei Stichproben zu keiner bekannten Datei dieser Größe passen. Fehlt eine Stichprobe zu einer gespeicherten Prüfsumme, holt DiskMoth pro Durchgang höchstens acht nach. Bei Unsicherheit vergleicht es die vollständigen Prüfsummen. Eine Stichprobe allein belegt nie eine Kopie.

**Build 48** verteilt nach automatischen Vollscans die Stapelprüfung, den Dateivergleich und die Simulatorvorschau auf drei Zeitpunkte. DiskMoth begrenzt automatische Inhaltsvergleiche in den ersten 45 Sekunden auf 8 MiB/s, danach auf 16 MiB/s. Bei vielen physischen Lesezugriffen pausieren auch die Verzeichnissuche und automatische Vergleiche kurz. Das gesamte Laufwerk kann höhere Spitzen zeigen. Bei stark wachsendem Speicherbedarf bricht DiskMoth die betroffene Stapelvorschau ab. Bestätigungen prüfen den Inhalt weiterhin unabhängig.

**Ab Build 47** zählt auch der kurze Blick in einen Dateikopf mit mindestens 16 KiB zum Lesebudget. Bei gleichzeitigen Anfragen wartet DiskMoth bis zu 350 Millisekunden auf eine laufende Prüfung offener Dateien. Anfragen mit eigenem Zeitlimit starten direkt. Für die Simulatorvorschau kann die App Größen ausgeschalteter Geräte aus der letzten Stunde übernehmen, wenn Datenordner, Apps und Änderungsstand übereinstimmen. Sie prüft Schutzregeln und laufende Prozesse neu. Vor dem Zurücksetzen ermittelt sie die Größe unabhängig von der Vorschau.

**Ab Build 44** wartet DiskMoth zwischen automatischen Vollscans je nach Dauer des letzten Scans fünf bis 30 Minuten. Die kurzen Messungen und gezielten Nachmessungen laufen weiter. Der Scanner legt zwischen Ordnern Pausen ein. Eine manuelle Messung oder ein vorgemerkter Stapel hebt diese Pausen auf. Manuelle Prüfungen und Bestätigungen laufen unabhängig davon. Andere Zugriffe, etwa auf Metadaten, kommen hinzu. Stichproben helfen nur beim Aussortieren. Vor dem Zusammenlegen prüft die App beide Dateien vollständig.

Unter **Messqualität** siehst du die Meldungen seit dem ersten Start des installierten Builds getrennt vom Rückblick. Bei den offenen Aufgaben zeigt DiskMoth, ob ein Werkzeug noch auf sein Endsignal wartet, wann der letzte Schritt ankam und ob nur der Kontakt besteht. Details und Grenzen stehen in der [Hook-Anleitung](Tools/Hooks/README.md).

Wenn dein Mac langsam wird, öffne **Auslastung**. Klicke auf eine Spitze oder springe mit den Pfeiltasten von Messung zu Messung. Die vier Kurven zeigen CPU, Arbeitsspeicher, Swap und freien Platz zur selben Zeit. Darunter siehst du die größten gemessenen Beiträge von Apps, Projekten und Sitzungen. **Zur letzten Messung** bringt dich zurück. Unten kannst du CPU und RAM zusätzlich in der Menüleiste einblenden.

DiskMoth misst normalerweise alle 15 Sekunden, in der geöffneten Ansicht alle fünf Sekunden. Für die letzten 15 Minuten siehst du alle Messpunkte. Bei älteren Werten behält die Ansicht die Tiefst- und Höchstwerte jeder Kurve, die stärkste Diagnose und die Ränder von Messlücken. Der Zeitraum bis zu einer Stunde nutzt Minutenblöcke, der Rest Viertelstunden. Eine Lücke beginnt nach mehr als 45 Sekunden, bei einem Neustart oder wenn zwei Messungen zeitlich nicht vergleichbar sind.

- **CPU und RAM.** 100 % CPU entsprechen allen logischen Kernen des Mac. Die Prozesswerte beruhen auf der verbrauchten Rechenzeit und dem Speicherbedarf laut macOS. Der Speicherdruck und die Änderung der Swap-Belegung helfen, Engpässe einzuschätzen. Für die Grafik zeigt DiskMoth die höchste verfügbare Auslastung eines Geräts. macOS liefert die thermische Last als Stufe.
- **Laufwerke.** Die Datenraten beziehen sich auf erfasste physische Laufwerke, einschließlich externer Laufwerke. Die Prozesswerte stammen aus eigenen Zählern. Die beobachtete Schreibmenge einer Gruppe zählt ab der angegebenen Uhrzeit und enthält Überschreibungen. Wie viel Platz tatsächlich verloren ging, siehst du am freien Speicher.
- **Zuordnung.** Die App prüft die Prozesshierarchie, das Arbeitsverzeichnis und, falls vorhanden, die lokale Sitzungskennung. Für eine indirekte Zuordnung müssen Client, Projektordner und offener Arbeitsschritt zusammenpassen. Die Ansicht zeigt die größten Gruppen und markiert mehrdeutige Zuordnungen. Sehr kurze Prozesse können zwischen zwei Messungen liegen. Die geschätzte CPU-Differenz enthält auch Unterschiede zwischen den Messzeitpunkten.
- **Auffälligkeiten.** DiskMoth meldet unter anderem mögliche Neustartschleifen, fünf Minuten ohne erkennbare Aktivität bei einem erfassten Test und Server, die nach einem belegten Aufgabenende weiterhin auf Verbindungen warten. Prüfe den Fortschritt im jeweiligen Projekt. Alle Hinweise dienen zur Diagnose. Du entscheidest selbst, ob du eine Aufgabe beendest.

Der Verlauf liegt lokal in `load-v1.sqlite` im Datenordner der App. Er enthält Messzeiten, Werte, gekürzte Gruppenlisten mit App-, Prozess- und Projektnamen sowie lokalen Sitzungskennungen. Argumente, Umgebungsvariablen und Portnummern bleiben außen vor. DiskMoth zeigt bis zu 24 Stunden und entfernt ältere Einträge beim Start der Messung und danach etwa alle fünf Minuten. Bei geschlossener App ruht diese Bereinigung.

### Mit Codex und Claude arbeiten

```bash
diskmoth="$HOME/Applications/DiskMoth.app/Contents/MacOS/DiskMoth"
"$diskmoth" agent health --json
"$diskmoth" agent preflight --json
```

`data.load` nennt den Stand, den wichtigsten Engpass und die Empfehlung. Mit `agent health --at UNIX --json` erhältst du die Details zur letzten Messung bis zu diesem Zeitpunkt, höchstens 45 Sekunden davor. Über **Für KI vorbereiten** kannst du den Auftrag mit dem ausgewählten Zeitpunkt kopieren. Die MCP-Werkzeuge heißen `storage_health` und `storage_preflight`. Die vorhandene Hook-Auswertung unterstützt weiterhin `--days 1…30`.

Beim Start und beim Lebenszeichen einer registrierten Sitzung erhält der Client die Empfehlung automatisch. `go` bedeutet freie Kapazität, `watch` weiter beobachten, `limit` weniger parallel starten und `wait` vor einer weiteren großen Aufgabe erneut prüfen. Bei `unknown` fehlt eine aktuelle Grundlage. Die Auswertung läuft lokal ohne Modellaufruf.

Mit `messen --wait 60 -- BEFEHL` wartet DiskMoth vor dem Start bis zu 60 Sekunden. Bei mehreren solchen Aufrufen erhält pro geeigneter Messung ein Auftrag den nächsten Startplatz. Nach Ablauf der Frist startet der Auftrag mit einem Hinweis, auch wenn aktuelle Messwerte fehlen. Erlaubt sind 1 bis 300 Sekunden. Bei einem vorhandenen Aufgabenplaner kannst du dessen Startbefehl nach `--` einsetzen. Der Planer prüft seine eigenen Sperren weiterhin selbst.

## Messlücken in 4.2 ab Build 40

DiskMoth misst den freien Platz normalerweise alle 15 Sekunden, bei einem Einbruch auch alle fünf Sekunden. Prozesssuche, Auswertung und das Schreiben des Verlaufs laufen getrennt. Bei hoher Last kann die Prozesszuordnung fehlen, obwohl ein Speicherwert vorliegt. Wenn macOS schläft oder keinen Wert liefert, bleibt die Messreihe unterbrochen.

Bei mehr als 180 Sekunden Abstand verbindet eine gestrichelte Linie die beiden Messpunkte. Fahre in der Übersicht oder im Verlauf mit der Maus darüber. Unter der großen Kurve öffnest du die Liste der Messlücken auch per Tastatur. Die Änderung vergleicht den freien Platz an beiden Enden. Ein Minus bedeutet weniger freien Platz. Was dazwischen geschah, bleibt offen.

`diagnose --json` nennt unter `diagnosis.gapSeconds` die Überschneidung mit dem gewählten Zeitraum. `diagnosis.measurementGaps` enthält bei Bedarf die letzten zwölf betroffenen Lücken mit beiden Zeitstempeln und `freeChange` in Byte für das gesamte Intervall. Bei neuen Lücken enthält `evidence` Hinweise auf Ruhezustand, einen Start der App, einen Sprung der Systemzeit, Probleme beim Lesen oder eine Verzögerung ohne bekannte Ursache. Für ältere Lücken fehlen diese Angaben. Die bisherige Datei bleibt lesbar.

Die Tests `bash Tests/gaps.sh` und `python3 -B Tests/gap-window.py BINARY` nutzen eigene temporäre Verläufe. Ersetze `BINARY` durch den Pfad zum gebauten Programm unter `.build`.

## Entwicklung

Build 52 startet die Oberfläche unter `.build` nur mit eigenem Testverlauf und eigenem Scanordner. Die private und die öffentliche App teilen eine Sperre für den Hintergrundbetrieb. Bei geschlossenem Fenster entfallen die Berechnungen für die Detailansicht. Eine neue Messung aktualisiert weiterhin die Menüleiste und die Warnungen. Die [Hooks](Tools/Hooks/README.md) erkennen gruppierte Worktrees und verarbeiten größere Ausgangsmessungen.


Swift und AppKit mit lokaler WebKit-Oberfläche. Die Tests verwenden künstliche Daten. Für eigene Prüfinstanzen immer einen neuen temporären Verlauf und eine künstliche Wurzel setzen.

```bash
trial="$(mktemp -d /private/tmp/diskmoth-demo.XXXXXXXX)"
export DISKMOTH_HOME="$trial/history" DISKMOTH_WURZEL="$trial/tree"
mkdir -p "$DISKMOTH_HOME" "$DISKMOTH_WURZEL"
diskmoth="$PWD/.build/DiskMoth.app/Contents/MacOS/DiskMoth"
export DISKMOTH_LANGUAGE=de  # Die bestehenden Textvergleiche erwarten Deutsch.
xcrun swiftc Sources/DiskLanguage.swift Tests/LanguageChoice.swift -o .build/choice
.build/choice
python3 -B Tests/language.py "$diskmoth"
bash Tests/scanner.sh "$diskmoth"
bash Tests/ablauf.sh "$diskmoth"
bash Tests/nachmessung.sh
bash Tests/scenarios.sh "$diskmoth" --release 5.0
python3 -B Tests/portable.py "$diskmoth"
node Tests/panel.test.js
bash Tests/health.sh
bash Tests/panel-io.sh
python3 -B Tests/health-window.py "$diskmoth"
```

Für die WebKit- und Chromium-Tests brauchst du zusätzlich Playwright mit beiden Browsern. Starte `node Tests/webview.js` und `node Tests/health-panel.js`. Die App selbst braucht weder Node noch Playwright.

### Sprache prüfen

Mit `DISKMOTH_LANGUAGE=en` oder `DISKMOTH_LANGUAGE=de` kannst du die Sprache für einen einzelnen Prozess vorgeben. Ohne diese Variable gilt die erste bevorzugte Sprache, einschließlich regionaler Varianten wie `de-AT` und `de-CH`. Der englische Katalog liegt in `Resources/English.json`. Übergib nur feste Texte an `dm` in Swift und `translateUI` im WebView. Pfade und Dateinamen kommen als Argumente dazu. Übersetze weder Befehle noch maschinenlesbare Kennungen.

### Universal-Build und DMG

```bash
./build.sh .build/universal --universal
bash Tools/dmg.sh --preview
python3 -B Tests/localized-window.py .build/dist/DiskMoth-5.0.0-universal-preview.dmg
```

Der erste Aufruf baut die App für Apple Silicon und Intel. Der zweite baut sie in einem neuen Ordner noch einmal und erstellt ein lokales Test-DMG mit SHA-256-Prüfsumme unter `.build/dist`. Der Fenstertest kopiert die App aus dem DMG und startet beide Sprachen mit getrennten Testordnern.

Für die Verteilung sind eine Signatur mit Developer ID Application und ein Schlüsselbundprofil für `notarytool` vorgesehen. Setze `DISKMOTH_SIGNING_IDENTITY` und `DISKMOTH_NOTARY_PROFILE` und starte `bash Tools/dmg.sh --release`. Das Skript signiert App und DMG, reicht beide bei Apple ein, heftet die Tickets an und prüft das Ergebnis. Es veröffentlicht nichts auf GitHub.

## English quick start

In 5.0, open **System load** and select a peak to see which apps, projects and sessions were active at that time. The CPU scale covers the whole Mac. Compare memory pressure, swap, drive traffic and free space at the same instant. Short-lived processes may go unobserved. GPU figures depend on available device counters. You can show CPU and RAM in the menu bar. DiskMoth flags possible stalls and lingering servers for review.

The local load history includes process and project names and local session IDs. DiskMoth displays up to 24 hours and prunes older frames during monitoring. Use `agent health --json` for current load, `agent health --at UNIX --json` for a historical snapshot and `agent preflight --json` before a build. Optional `messen --wait 60 -- COMMAND` staggers participating launches, then starts the command after at most 60 seconds even if readings are unavailable.

In build 40 and later, dashed lines connect readings more than three minutes apart. Hover over the chart or open **Sampling gaps** below History to check the duration, change in free space and available evidence. A dashed line does not imply a steady change. The capacity timer runs independently of process lookups, analysis and disk writes. Older readings do not include a cause.

DiskMoth is a local disk usage and cleanup app for macOS 13 or later. It uses German when German is your first preferred language in macOS and English otherwise. It explains changes in free space, groups old builds and can share storage between identical files on APFS. It also works without developer tools running, a subscription or an AI account.

Clone this repository and run `./build.sh` on a Mac with a recent Swift toolchain and macOS SDK. Open `.build/DiskMoth.app`. If you grant Full Disk Access, keep the app at a stable path and check the permission after rebuilding.

Start with **Clean Up**. **Free now** shows available space and **Potential savings** estimates how much you could reclaim. **History** shows when free space changed. In **Scans & Access**, select a parent folder or a single Git repository. Review each path before you confirm. **Delete permanently** bypasses the Trash.

DiskMoth stores scan history locally. Review any paths before sharing a report. File names, saved notes, CLI commands and machine-readable identifiers keep their original spelling. To test either language, set `DISKMOTH_LANGUAGE=en` or `DISKMOTH_LANGUAGE=de` for that process.

For Apple silicon and Intel, run `./build.sh .build/universal --universal`. Use `bash Tools/dmg.sh --preview` for local testing only. Distribution builds use `bash Tools/dmg.sh --release` with a Developer ID Application identity in `DISKMOTH_SIGNING_IDENTITY` and a notarytool keychain profile in `DISKMOTH_NOTARY_PROFILE`. The script verifies the disk image and writes its SHA-256 checksum in `.build/dist`.

[MIT-Lizenz](LICENSE)

Use `dialogStatus` with `agent check` or MCP `storage_check`. A missing scan entry (`not_indexed`), unsupported rule (`no_rule`) or single file (`file_only`) is neither an explicit hold nor permission to delete. Confirm provenance and current use independently. Keep protected or unverified paths untouched.

Build 51 shares 2 MiB/s for 45 seconds, then 4 MiB/s across automatic comparisons. Manual checks and final verification are unchanged. Update the hook receivers for larger snapshots. Previous gaps remain visible.

Build 50 writes history in batches of up to 256 samples to a single file that earlier versions can still read. The duplicate index stores each 32-byte digest inline. Sampling, retention and safeguards stay the same.

Build 49 checks both ends of large files first during automatic stack previews. Only a mismatch can end the comparison early. Each preview can reuse up to 4,096 results for unchanged file pairs. Duplicate detection uses samples to rule out candidates. Final checks still verify the content independently.

In Build 48, DiskMoth shared an 8 MiB/s content read budget for 45 seconds and then 16 MiB/s between automatic duplicate and stack checks. Metadata, manual checks and final verification are separate. Space readings and targeted probes continue. Use `agent sessions --json` for tool activity and `agent health --json` for `sinceUpdate`. A heartbeat protects an open task but does not prove progress. Older clients may only send heartbeats. Steps appear once the client sends tool events. Missing history stays marked.

### Verschachtelte Testausgaben prüfen

Prüfe bei einer pauschalen Sitzungssperre den betroffenen Lauf unter `review` oder `builds`. Ein Pfad je Vergleich genügt. Die Prüfung verwendet den vorhandenen Scan und läuft nur auf Anfrage.

```bash
"$diskmoth" loeschpruefung --compare --json "$PWD/review/lab"
"$diskmoth" agent check --path "$PWD/review/lab" --compare --json
```

MCP nutzt `storage_check` mit einem absoluten Pfad in `paths` und `compare: true`. Der Kurzbericht nennt die Anzahl. Die Details stehen unter `projectReview.findings`. Ohne Vergleich bleibt die normale Prüfung unverändert.

- `identical_app` nennt die zweite App unter `keep`. DiskMoth vergleicht die Struktur, Namen, Dateimodi und SHA-256 über alle Dateien. Eine Signaturprüfung und der Abgleich mit den Projektbelegen bleiben Aufgabe des Projekts.
- Melde in der laufenden Projektsitzung ein neu erzeugtes künstliches TIFF über `agent register --session "$sessionID" --path "$datei" --kind review-evidence --purpose synthetic-tiff-v1 --retain until-finish --json`. Nutze wie bei den übrigen Meldungen den privaten Besitznachweis über stdin. MCP hält ihn innerhalb der Verbindung. Erst nach erfolgreichem Abschluss zählt die unveränderte Generation als `declared_synthetic_export`. Die Meldung belegt die Aussage der Sitzung. Die tatsächliche Herkunft prüft das Projekt.
- `raster_log_only` verweist auf ein früheres Messprotokoll. Prüfe Herkunft und Aufbewahrung im Projekt. `needingProof` zählt TIFFs ohne abgeschlossene Meldung.
- `scopedSessions` zählt alte Sitzungssperren, die für den Einzelfund auf andere Bereiche begrenzt werden konnten. `hold` nennt einen verbleibenden Hinderungsgrund. Ein fehlender Wert erlaubt die fachliche Prüfung. Verweise, Originale, Berichte und benötigte Vergleichskopien bleiben geschützt.

Die Projektprüfung erteilt keine Löschfreigabe. Die Auswahl im Dialog bleibt an `eligibleForDialog` gebunden. Bei `partial` prüfe einen kleineren Teilbaum. Bei überlappenden Abfragen darfst du weder die Größen addieren noch die erhaltene Kopie in einer zweiten Auswahl entfernen.

### Inspect nested test outputs

Use `agent check --path "$PWD/review/lab" --compare --json` on one project directory under `review` or `builds`. MCP accepts `storage_check` with a single absolute path in `paths` and `compare: true`. The optional comparison runs on demand. Check `projectReview.findings` for duplicate app bundles and synthetic TIFF exports. Always preserve the `keep` copy. Verify signatures and project references separately. A `hold` blocks the item. If `partial` is true, narrow the request. Never sum overlapping results.

In the owning session, register each new synthetic TIFF using `kind=review-evidence`, `purpose=synthetic-tiff-v1` and `retain=until-finish`. Only a successful session and the same file generation qualify. A raster log alone calls for owner review. Neither a declaration nor an advisory finding grants deletion permission.


Bei fehlenden Hook-Meldungen zeigt der explizite Projektvergleich weiter Befunde mit `hookGap: true`. `hook_gap` warnt vor fehlenden Meldungen. Bekannte Aufgaben schützen ihre Pfade. Andere Vorschläge bleiben prüfbar. Eine beschädigte Schutzliste blockiert weiterhin auch den Vergleich.

If hook events are missing, explicit project comparisons still report findings with `hookGap: true`. The warning does not block unrelated checks. Known tasks still protect their paths. Invalid protection data still blocks comparison.
