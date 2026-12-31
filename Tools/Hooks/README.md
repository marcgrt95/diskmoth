# DiskMoth-Hooks 3.0

DiskMoth berechnet vor einem erkannten Build den Bedarf lokal aus gespeicherten Werten. Pro Sitzung liefern identische Warnungen dieselbe `deliveryID`. Clients können so wiederholte Leseabfragen von neuen Hinweisen unterscheiden. Der Hook fordert keine Lesesperre an und entscheidet nie selbst, einen Build auszulassen. Nur ein lokaler Client mit passendem Nachweis darf `display-v1` für einen wiederverwendbaren Export registrieren. Die [Aufrufe und Grenzen](../../Docs/analysis.md) gelten für beide Clients.

Die Brücke läuft lokal mit dem System-Python. Sie startet kein Modell. Ein eigener Worker hält die Besitznachweise im Speicher. Die Brücke liest nur strukturierte Felder und Metadaten unter bekannten Ausgabeverzeichnissen. Prompts, vollständige Befehle und Werkzeugantworten gelangen weder in die Warteschlange noch in die Datenbank.

```bash
/usr/bin/python3 -I -S Tools/Hooks/install.py preview
```

Geprüft sind Codex 0.179.0 und Claude Code 2.1.310. Die Vorschau zeigt die Versionen und die Anzahl der alten und neuen Einträge. Der Installer braucht die vorhandenen Konfigurationsdateien beider Clients und das private Verzeichnis `~/.local/share/diskmoth-hooks`. Bei einem älteren Client oder einer anderen Hauptversion bricht er ab.

Öffne DiskMoth vor der Einrichtung und warte auf die erste Messung. Die Hooks brauchen die Kennung des Verlaufs, damit der Start und die weiteren Schritte derselben Aufgabe zugeordnet bleiben.

Erst nach Prüfung und mit installierter App ab DiskMoth 5.0 Build 56 die angezeigte Kennung für `apply --confirm KENNUNG` einsetzen. Die Vorschau zeigt beide Clients. Den geänderten Codex-Hooks über den vorgesehenen Dialog vertrauen. Bereits laufende Aufgaben mit dem alten Worker abschließen. Für die Rücknahme derselben Version nach Abschluss aller neuen Aufgaben `rollback --confirm KENNUNG` verwenden. Die Rücknahme ersetzt nur die eigenen Einträge. Fremde Hooks bleiben erhalten. Die Archivdaten bleiben liegen.

Wer die Hooks aus Build 41 bis 53 nutzt, führt `/usr/bin/python3 -I -S Tools/Hooks/install.py preview` aus und danach `update --confirm KENNUNG` statt `apply`. Prüfe die sechs Codex-Hooks im vorgesehenen Dialog. Der Worker bleibt aktiv. Bei laufenden Aufgaben kann sich noch die vorige Version melden. Mit `undo-update --confirm KENNUNG` wechselst du zurück. Für den vollständigen Rückbau wartest du anschließend, bis alle Aufgaben beendet sind, und nutzt den vorigen Installer.

Mit Build 48 zeigt `agent health --json` unter `data.sinceUpdate.clients` pro Client, welche Empfänger seit dem Update Schritte gemeldet haben. `receiver` ist `current`, `legacy` (ohne aktuelle Kennung), `mixed` oder `unobserved`. `currentSignals` und `legacySignals` zählen Start und Ende separat. `baselineReasons` unterscheidet unvollständige Eingaben (`input`), fehlende Kennungen (`identity`), begrenzte Dateimessungen (`index`), Übertragungsgrenzen (`transport`) und ältere Meldungen ohne Grund (`legacy`). Eine stille Sitzung belegt keine vollständige Erfassung.

`signalsExcludingLinks` zählt Meldungen, bei denen der Empfänger symbolische Links im Ausgabeordner ausgelassen hat. Er folgt ihnen nicht. Fehlen bei der Folgemessung zugleich zuvor erfasste Dateien, bleibt die Zuordnung teilweise offen. Verschwindet der Arbeitsordner vor dem bestätigten Ende, endet die Zustellung mit `root_missing`. Die Sitzung bleibt geschützt. Ein alter Empfänger kann bis zum nächsten Sitzungsstart aktiv bleiben.

Build 52 besucht bis zu 16.384 Einträge pro Messung. Verschachtelte node_modules erfasst er wie Paketordner auf oberster Ebene nur als Verzeichnismarke. Sie belegt keine Byteänderung. Bei mehr als 64.000 Byte verweist die Meldung auf eine private, komprimierte Momentaufnahme im selben Ordner (bis 1 MiB, zusammen höchstens 8 MiB in der Warteschlange). Der Worker behält die Messung für Wiederholungen. Die App entfernt verwaiste Messdateien beim nächsten Minutentakt oder beim nächsten Eingang. Beschädigte Messungen verwirft der Worker als fehlerhafte Meldung. Zeit- und Größenlimits bleiben sichtbar. Frühere Lücken bleiben offen. Der Bericht erkennt ab jetzt Versionen 51 und 52 als kompatibel.

Bis Build 50 verdichtet der Empfänger große Ausgangs- und Folgemessungen im Arbeitsspeicher. Er übermittelt Dateinamen, Kennungen und belegte Bytes aus den bekannten Ausgabeordnern. Dateiinhalte liest er dafür nicht. Die Obergrenze von 64.000 Byte pro Eintrag in der Warteschlange bleibt bestehen. Kann DiskMoth den Ausschnitt innerhalb der Zeit, des Platzes oder der 2.000 besuchten Einträge nicht vollständig erfassen, bleibt die Lücke sichtbar. Bei sehr vielen unterschiedlichen Dateinamen kann das Größenlimit schon früher greifen. Frühere Messungen lassen sich nicht nachträglich vervollständigen.

DiskMoth verarbeitet Meldungen über 1 MiB in Blöcken, speichert nur wenige ausgewählte Felder für die Zuordnung kurzzeitig zwischen und schreibt keine Rohdaten auf die Platte. Die Grenzen liegen bei 128 MiB je Meldung und 64 Ebenen. Für das Einlesen und Prüfen stehen unter normalen Bedingungen 1,65 Sekunden zur Verfügung. Bei echten Fehlern bleiben Schutz und Meldung bestehen. Alte Lücken in der Statistik bleiben sichtbar.

Bei Claude bedeutet eine weitere Eingabe nicht zwangsläufig, dass die laufende Aufgabe endet. Echte Werkzeugkennungen haben Vorrang. Fehlt eine Kennung, ordnet DiskMoth offene Vorgänge nur dann zeitlich einander zu, wenn sie innerhalb derselben Aufgabe ein eindeutiges Paar bilden und Projekt, Werkzeug und Eingaben zusammenpassen. Das belegt keinen Zugriff auf eine bestimmte Datei. Im Zweifel bleibt die Zuordnung offen. Test mit `/usr/bin/python3 -I -S -B Tests/hook-input.py`.

Ab DiskMoth 5.0 enthalten `agent health`, `agent preflight` sowie Start und Lebenszeichen einer Sitzung auch `data.load`. Die Empfehlung betrifft den Start zusätzlicher Arbeit. Mit `agent health --at UNIX --json` kannst du die damalige Auslastung einzeln abfragen. Die App schreibt dafür einen eigenen lokalen Verlauf.

Ohne eindeutige ID, vor dem ersten vollständigen Lauf oder bei fehlenden Signalen zeigt `agent health` eine Lücke. Unbekannte Werkzeugketten liefern keinen Beleg für einen konkreten Build. Hohe Ereignisdichte kann das Zeit- oder Größenlimit erreichen. Fehlende Meldungen sind ein Hinweis. Offene Vorgänge schützen ihre Projektpfade. Der Monitor gleicht Lücken nach einer vollständigen Messung nach Zustellung aller älteren Meldungen ab. Unlesbare Schutzdaten bleiben ein Fehler. Keine Dateien im Verlauf manuell entfernen.

**Grenzen.** Der Hook erkennt Git-Projekte in `~/Documents/Code-Projekte/<Projekt>`, `~/.codex/worktrees/<ID>/<Projekt>` und `~/Worktrees/<Projekt>/<Baum>`. Ab 4.2 erkennt die mitgelieferte Brücke außerdem Git-Projekte in `~/Code-Projekte/<Projekt>` und direkt in einem selbst gewählten Projektordner. Du kannst auch ein einzelnes Git-Repository hinzufügen. Die Brücke liest die Liste bei jedem Ereignis neu. Hat ein Ordner inzwischen eine andere Kennung, musst du ihn neu auswählen. Ältere Brücken kennen nur die drei bisherigen Orte. Bei Paketcaches beobachtet er den Ordnerstempel. Das ist kein Beleg für den Zuwachs des ganzen Verzeichnisses. Seit Build 52 besucht der Empfänger bis zu 16.384 Einträge pro Messung. Er bricht früher ab, wenn die Zeit oder der Platz für die Übertragung nicht reicht. Bei einer Teilmessung bleibt die Zuordnung offen. Die Zahlen des nächsten Scans lassen sich über `storage_incidents` prüfen. Er ersetzt keine fehlende Startmessung.

Für die erste Abfrage genügen `storage_health` mit `{"days":7}` und `storage_incidents` mit `{"from":1800010800,"to":1800018900}` als Beispiel für Unix-Zeitstempel. Erst beim relevanten Fall mit `id` und `focus` die Details laden.


## Meldungen seit dem Update

`agent health --json` zeigt unter `data.sinceUpdate` den ersten Start dieses Builds, die Meldungen je Client, offene Zustellungen, Fehler und offene Aufgaben ohne Schritte mit Kontakt seit dem Update in den letzten fünf Minuten. Ältere Kontakte bleiben unter `agent sessions` sichtbar. Die App merkt sich dafür den Stand der Tageszähler. `allPhases` zeigt, ob der Client seitdem jede der vier Phasen mindestens einmal bestätigt hat. `baselineMissing` zählt bestätigte Meldungen ohne eindeutige Ausgangsmessung. In diesem Fall kann der Schritt vollständig erfasst sein, während die Zuordnung der Dateien offen bleibt. Ein Neustart desselben Builds ändert den Beginn nicht. Die Frist für das Löschen alter Ereignisse bleibt bestehen. `clients` und `decision` behalten das durch `--days` gewählte Zeitfenster. Eine alte Lücke bleibt dort sichtbar. Eine fehlende oder unlesbare Warteschlange erlaubt keine Entwarnung.

Vier bestätigte Phasen können zu verschiedenen Aufgaben gehören. Für einen vollständigen Ablauf prüft DiskMoth deshalb Start und Ende jedes Werkzeugs innerhalb derselben Aufgabe, Sitzung und Projektwurzel. Ein abgebrochener Build kann vollständig erfasst sein. Ein laufender Schritt mit aktuellem Kontakt bleibt offen und zählt für sich allein noch als unvollständig. Fehlt für einen Schritt jede Meldung, kann DiskMoth die Lücke nicht erkennen. Nach 30 Tagen lässt sich der gesamte Zeitraum seit dem Update nicht mehr belegen.

`agent sessions --json` zeigt pro Sitzung unter `tracking` die erfassten Werkzeugschritte, die offenen Aufrufe, das letzte Werkzeugsignal und die Art der Erfassung. Manuell gemeldete Ergebnisse zählen nicht als Werkzeugschritt. Die gleichen Felder liefert MCP.

- `recent` bedeutet, dass in den letzten fünf Minuten ein Werkzeug ein Signal geschickt hat. `idle` heißt, dass das letzte Signal länger zurückliegt. `open` heißt, dass ein Endsignal aussteht. Ein langer Build kann weiterlaufen.
- `heartbeat_only` belegt Kontakt. Auch alte Hooks oder manuelle Anmeldungen können diesen Zustand erzeugen. Das Feld `state` bleibt für den Schutz zuständig.
- `uncertain` kennzeichnet unklaren Kontakt. `orphan_candidate` setzt zusätzlich eine erste erfolgreiche Ruheprüfung voraus. Die zweite Prüfung und alle bisherigen Sperren bleiben bestehen.
- Bei `capture: joined_mid_task` kam der erste Schritt ohne bestätigten Aufgabenstart. Die Zuordnung setzt die Kennung der Aufgabe voraus. Alte Worker behalten ihre Nachweise. Nur wenn der Client Werkzeugereignisse sendet, kann DiskMoth Schritte protokollieren. Es ordnet parallele Aufgaben nie allein über Ordner, Zeit oder Prozess zu. Die nächste neue Sitzung mit den aktuellen Hooks nutzt das vollständige Protokoll.

Ab Build 52 erkennt der Empfänger auch gruppierte Branches wie `~/Worktrees/demo/feature/layout`. Er endet am ersten Checkout und prüft höchstens acht Ebenen unter `Worktrees`. Bei der Übergabe an einen bereits laufenden Worker vor Build 52 stellt die App die geprüfte Ordneridentität kurz in `project_folders` bereit. Sie gehört weder zur manuellen Auswahl noch zu einer Löschfreigabe. Der Worker behält die Nachweise laufender Sitzungen. Für die Erfassung sind pro Schritt und Richtung höchstens 550 ms für den Index vorgesehen.

Vollständige Ausgangsmessungen ab 2.000 Einträgen mit separater Messdatei bleiben bis zum Abschluss als ein Paket in der lokalen Datenbank. Die App prüft die Prüfsumme und speichert beim Abschluss nur die Unterschiede. Alte Einzelzeilen kann sie weiterhin vergleichen. Bei 64 manuell ausgewählten Projektordnern benötigt ein älterer Worker für gruppierte Worktrees einen freien Platz. Der neue Worker braucht keine Übergabezeile.

## Build 56

Die Ereignisse behalten ihren eigenen Puffer von 8 MiB. Bei vielen gleichzeitigen Schritten darf die Warteschlange auf dem Laufwerk für Dateimessungen über 8 MiB hinaus wachsen. Die Obergrenze ist dann der kleinere Wert aus 64 MiB und einem Hundertachtundzwanzigstel des verfügbaren Platzes. Unter 1 GiB freiem Platz oder bei unbekanntem Speicherstand bleibt es bei 8 MiB. Bereits erfasste Messungen bleiben erhalten. Bei einem Engpass hat die Meldung des Schritts weiter Vorrang.

## Build 54

Der Empfänger erkennt einzelne Leseaufrufe und eindeutige Ausgabeziele in builds, build, review, test-results und tmp. Er führt keine Befehle aus dem Eingabetext aus. Bei einem Zielwechsel zwischen Beginn und Ende bleibt die Ausgangsmessung offen. Nach vier Stunden ohne Meldung beginnt der nächste Werkzeugaufruf einen eigenen Abschnitt. Der bisherige Worker behält die Nachweise laufender Sitzungen. Die Aktualisierung bleibt freiwillig.

## Build 53

Die Warteschlange reserviert je 8 MiB für die Ereignisse und für große Dateimessungen. Ab 6 MiB im Ereignisbereich erhalten die verbleibenden 2 MiB Vorrang für die Zustellung der Schritte. Passt eine Dateimessung nicht mehr, melden die Hooks den Schritt mit `partial` und `transport`. Das belegt keine vollständige Ausgangsmessung. 4.096 Ereignisse bleiben die Obergrenze. Fehler beim Schreiben, eine blockierte oder volle Warteschlange haben eigene Fehlercodes. Der Monitor kann nach einem vollständigen Scan eine ältere Lücke abgleichen, auch wenn seit Scanbeginn weitere Schritte eingegangen sind. Historische Verluste lassen sich nicht rekonstruieren. Bestehende Sitzungen können vorerst den bisherigen Empfänger nutzen.
