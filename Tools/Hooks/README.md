# DiskMoth-Hooks 3.0

DiskMoth berechnet vor einem erkannten Build den Bedarf lokal aus gespeicherten Werten. Pro Sitzung liefern identische Warnungen dieselbe `deliveryID`. Clients können so wiederholte Leseabfragen von neuen Hinweisen unterscheiden. Der Hook fordert keine Lesesperre an und entscheidet nie selbst, einen Build auszulassen. Nur ein lokaler Client mit passendem Nachweis darf `display-v1` für einen wiederverwendbaren Export registrieren. Die [Aufrufe und Grenzen](../../Docs/analysis.md) gelten für beide Clients.

Die Brücke läuft lokal mit dem System-Python. Sie startet kein Modell. Ein eigener Worker hält die Besitznachweise im Speicher. Die Brücke liest nur strukturierte Felder und Metadaten unter bekannten Ausgabeverzeichnissen. Prompts, vollständige Befehle und Werkzeugantworten gelangen weder in die Warteschlange noch in die Datenbank.

```bash
/usr/bin/python3 -I -S Tools/Hooks/install.py preview
```

Geprüft sind Codex 0.179.0 und Claude Code 2.1.310. Die Vorschau zeigt die Versionen und die Anzahl der alten und neuen Einträge. Der Installer braucht die vorhandenen Konfigurationsdateien beider Clients und das private Verzeichnis `~/.local/share/diskmoth-hooks`. Bei einem älteren Client oder einer anderen Hauptversion bricht er ab.

Erst nach Prüfung und mit installierter App 3.0 bis 5.0 die angezeigte Kennung für `apply --confirm KENNUNG` einsetzen. Die Vorschau zeigt beide Clients. Den geänderten Codex-Hooks über den vorgesehenen Dialog vertrauen. Bereits laufende Aufgaben mit dem alten Worker abschließen. Für die Rücknahme derselben Version nach Abschluss aller neuen Aufgaben `rollback --confirm KENNUNG` verwenden. Die Rücknahme ersetzt nur die eigenen Einträge. Fremde Hooks bleiben erhalten. Die Archivdaten bleiben liegen.

Wer die Hooks aus Build 41 oder 42 nutzt, führt `/usr/bin/python3 -I -S Tools/Hooks/install.py preview` aus und danach `update --confirm KENNUNG` statt `apply`. Prüfe die sechs Codex-Hooks im vorgesehenen Dialog. Der Worker bleibt aktiv. Bei laufenden Aufgaben kann sich noch die vorige Version melden. Mit `undo-update --confirm KENNUNG` wechselst du zurück. Für den vollständigen Rückbau wartest du anschließend, bis alle Aufgaben beendet sind, und nutzt den vorigen Installer.

DiskMoth verarbeitet Meldungen über 1 MiB in Blöcken, speichert nur wenige ausgewählte Felder für die Zuordnung kurzzeitig zwischen und schreibt keine Rohdaten auf die Platte. Die Grenzen liegen bei 128 MiB je Meldung und 64 Ebenen. Für das Einlesen und Prüfen stehen unter normalen Bedingungen 1,65 Sekunden zur Verfügung. Bei echten Fehlern bleiben Schutz und Meldung bestehen. Alte Lücken in der Statistik bleiben sichtbar.

Bei Claude bedeutet eine weitere Eingabe nicht zwangsläufig, dass die laufende Aufgabe endet. Echte Werkzeugkennungen haben Vorrang. Fehlt eine Kennung, ordnet DiskMoth offene Vorgänge nur dann zeitlich einander zu, wenn sie innerhalb derselben Aufgabe ein eindeutiges Paar bilden und Projekt, Werkzeug und Eingaben zusammenpassen. Das belegt keinen Zugriff auf eine bestimmte Datei. Im Zweifel bleibt die Zuordnung offen. Test mit `/usr/bin/python3 -I -S -B Tests/hook-input.py`.

Ab DiskMoth 5.0 enthalten `agent health`, `agent preflight` sowie Start und Lebenszeichen einer Sitzung auch `data.load`. Die Empfehlung betrifft den Start zusätzlicher Arbeit. Mit `agent health --at UNIX --json` kannst du die damalige Auslastung einzeln abfragen. Die App schreibt dafür einen eigenen lokalen Verlauf.

Ohne eindeutige ID, vor dem ersten vollständigen Lauf oder bei fehlenden Signalen zeigt `agent health` eine Lücke. Unbekannte Werkzeugketten liefern keinen Beleg für einen konkreten Build. Hohe Ereignisdichte kann das Zeit- oder Größenlimit erreichen. Eine überfüllte oder unlesbare Warteschlange blockiert Eingriffe. Vor einer Wiederaufnahme die aktive Arbeit und offene Meldungen prüfen. Erst wenn der Worker die Warteschlange abgearbeitet hat und ein neuer Vollscan den Zeitraum abdeckt, kann die App die Überlaufsperre aufheben. Keine Dateien im Verlauf manuell entfernen.

**Grenzen.** Der Hook erkennt Git-Projekte in `~/Documents/Code-Projekte/<Projekt>`, `~/.codex/worktrees/<ID>/<Projekt>` und `~/Worktrees/<Projekt>/<Baum>`. Ab 4.2 erkennt die mitgelieferte Brücke außerdem Git-Projekte in `~/Code-Projekte/<Projekt>` und direkt in einem selbst gewählten Projektordner. Du kannst auch ein einzelnes Git-Repository hinzufügen. Die Brücke liest die Liste bei jedem Ereignis neu. Hat ein Ordner inzwischen eine andere Kennung, musst du ihn neu auswählen. Ältere Brücken kennen nur die drei bisherigen Orte. Bei Paketcaches beobachtet er den Ordnerstempel. Das ist kein Beleg für den Zuwachs des ganzen Verzeichnisses. Die erste Stichprobe endet spätestens bei 2.000 Einträgen, dem Zeitlimit oder rund 55 kB Objektmetadaten. Bei einer Teilmessung bleibt die Zuordnung offen. Die Zahlen des nächsten Scans lassen sich über `storage_incidents` prüfen. Er ersetzt keine fehlende Startmessung.

Für die erste Abfrage genügen `storage_health` mit `{"days":7}` und `storage_incidents` mit `{"from":1800010800,"to":1800018900}` als Beispiel für Unix-Zeitstempel. Erst beim relevanten Fall mit `id` und `focus` die Details laden.
