# Vor einem Build mit DiskMoth 3.2

Codex und Claude nutzen dieselbe Entscheidung. Die normalen Hooks melden die Arbeit und lesen gespeicherte Werte. Sie lösen keinen zweiten Modellaufruf aus. Wer nur das Budget braucht, liest `agent preflight --session "$session" --json`. Eine unvollständige Prognose unterbricht keinen Auftrag.

Für eine eigene Integration zeigt [claude-session.py](claude-session.py) die private Pipe am Dateideskriptor 3. Der Besitznachweis bleibt nur im Speicher des lokalen Prozesses. Das gilt auch für Codex. Übergebe ihn bei jeder schreibenden Operation als erste Zeile über stdin. Eine Sitzungsrevision beginnt bei 0 und ändert sich auch beim Heartbeat. Verwende die aktuelle Revision, serialisiere die Aufrufe und wiederhole bei einer verlorenen Antwort dieselbe Anfrage unverändert. MCP liest den Zustand und erhält keinen Nachweis.

## Einen bestehenden Godot-Export verwenden

1. Der lokale Client startet eine Sitzung mit `--task display --variant debug` oder `test`. Er kennt das Werkzeug, die Zielarchitektur und das Preset. Diese Regel gilt nur für einen Darstellungstest. Ein Test des eigentlichen Builds braucht immer einen neuen Export.
2. Vor dem ersten Export erfasst der Besitzer die Eingaben. Das Beispiel nimmt Godot 4.4.1 unter `/Applications/Godot.app` an. Der Suffix ist der Anfang der SHA-256-Prüfsumme der ausführbaren Datei, mindestens 12 und höchstens 32 Stellen. Den vollständigen Wert prüft DiskMoth selbst. Die Architektur meldet der Build-Client. Die Befehle in diesem Abschnitt laufen im Client mit der beschriebenen Pipe.
3. Das Projekt enthält `project.godot` und `export_presets.cfg`. Lokale Änderungen, ignorierte Dateien, Assets und Abhängigkeiten zählen mit. Ausgenommen sind Git-Metadaten, der Godot-Importordner `.godot`, `.DS_Store` und der separate Ordner `review`. Dort dürfen keine versionierten Eingaben liegen. Abhängigkeiten außerhalb des Baums, eigene Build-Skripte, Plugins, Geheimnisse oder variable Umgebungswerte schließen die Integration aus. Obergrenzen sind 8.192 Einträge, 512 MiB Eingaben und 2 GiB Ausgabe. Bei Lücken bleibt die Prüfung offen.
4. Eine neu erstellte Test-App liegt als einzige Ausgabe in `review/<Lauf>`. Registriere den Ordner mit `--kind test-export --purpose display-v1 --retain until-review` und beende die Sitzung. Die App prüft die Eingaben im Hintergrund erneut. Erst nach erfolgreichem Abschluss, Ruheprüfung und Abnahme kommt der Export infrage.
5. Die nächste Sitzung erfasst vor dem Darstellungstest ebenfalls die Eingaben. `preflight` liefert eine höchstens drei Minuten alte Zuordnung oder den Zustand der eigenen aktiven Nutzung. Nur bei `verified_match` kann der Besitzer die Lesesperre anfordern. Bei `inspect`, `no_match`, Zeitablauf oder Konflikt bleibt der neue Export eingeplant.

```bash
"$sp" agent reuse capture --session "$session" --architecture arm64 \
  --toolchain "godot-4.4.1-$shaPrefix" --revision "$rev" --request-id in-01 --json
"$sp" agent preflight --session "$session" --json
"$sp" agent reuse acquire --session "$session" --artifact "$artifactID" \
  --generation "$generation" --revision "$rev" --request-id read-01 --json
# Nur den zurückgegebenen Pfad lesen. Keine Inhalte verändern.
"$sp" agent reuse release --session "$session" --lease "$leaseID" \
  --revision "$rev" --request-id end-01 --json
```

`acquire` prüft die Eingaben und die gesamte Ausgabe noch einmal. Nur eine erfolgreiche Antwort mit gültiger Frist berechtigt zum Lesen. Sende alle 60 Sekunden den bestehenden Heartbeat. Nach drei Minuten ohne Kontakt endet die Nutzung. Bei `uncertain` bleiben Eingriffe blockiert, bis der Besitzer den Abschluss meldet oder DiskMoth nach Sitzungsende zweimal Ruhe feststellt. Ein nachträglicher Treffer zählt nie als freigegebener Speicher.

## Gleiche Dateien zusammenlegen

Ein Client kann den Stand lesen, aber nichts bestätigen und nichts tauschen. `agent clones` nennt das aktuelle Paket mit Dateien, Gewinn und Gründen fürs Warten. Mit der `packageID` folgen die einzelnen Dateien.

```bash
"$sp" agent clones --json
"$sp" agent clones --project "$projectID" --json
"$sp" agent clones --id "$packageID" --limit 20 --json
"$sp" agent receipt --id "$actionID" --json
```

| Zustand | Bedeutung | Nächster Schritt |
| --- | --- | --- |
| `ready` | Gleiche Dateien ruhen und sind belegt. | Unter **Aufräumen → Gleiche Dateien zusammenlegen** prüfen. |
| `waiting` | Eine Aufgabe, ein Programm oder eine Abnahme hält alle Kandidaten. | Den Auslöser unter `trigger` abwarten. Nicht abfragen, bis er eintritt. |
| `index_missing` | Noch kein Vergleich seit dem Update. | Den nächsten Vollscan abwarten. |
| `empty` | Keine gleichen Dateien ab 64 KB. | Mit dem Speicherziel weiterarbeiten. |

Die `packageID` steht für genau diese Dateien in genau dieser Fassung. Ändert sich eine davon, gibt es ein neues Paket. Der frühere Zweck `clone-safe-v1` für einzelne Testprotokolle bleibt beim Melden gültig, hat aber keine Wirkung mehr.

# Eine Speicherfrage mit DiskMoth 2.7

Die Beispielwerte stammen aus künstlichen Daten. Ersetze die Zeitgrenzen durch die Messzeiten, die du untersuchen willst. Für den eigenen Mac verwende die installierte Version erst nach dem Update. Beim Testen im Checkout brauchen App, CLI und MCP dasselbe separate Archiv und eine eigene Testwurzel. `Tests/analysis.sh` legt beides an.

```bash
sp="$PWD/.build/DiskMoth.app/Contents/MacOS/DiskMoth"
"$sp" agent status --json
"$sp" agent investigate --from 1800000000 --to 1800003600 --json
"$sp" agent forecast --project demo --task export --variant release --json
"$sp" agent outcomes --project demo --kind godot-builds --json
"$sp" agent duplicates --project demo --limit 3 --json
"$sp" agent prevent --project demo --json
```

Stelle zuerst die kurze Frage. Wenn ein Cursor aus derselben Session vorliegt, genügt häufig `agent changes --since "$cursor" --json`. Liefere die tatsächlichen Messzeiten. Nenne Verluste nach der letzten Pfadmessung gesondert. Rufe nur passende Details ab.

| Frage | MCP-Werkzeug | Argumente |
| --- | --- | --- |
| Wie viel fehlt zum Ziel? | `storage_status` | `{}` |
| Wo sind 30 GB hin? | `storage_investigate` | `{"from":1800000000,"to":1800003600}` |
| Wie viel braucht ein weiterer Export? | `storage_forecast` | `{"project":"demo","task":"export","variant":"release"}` |
| Bleibt der Gewinn? | `storage_outcomes` | `{"project":"demo","kind":"godot-builds"}` |
| Gibt es Kopien? | `storage_duplicates` | `{"project":"demo","limit":3}` |
| Was kann das Projekt ändern? | `storage_prevent` | `{"project":"demo","inspectConfig":true}` |

**Beispielantwort für die Messwerte aus dem Test**

> Zwischen den Vollscans verlor der Container 30 GB. Lesbare Pfade wuchsen um 18 GB und das VM-Volume um 4 GB. 8 GB bleiben offen. Snapshots sind vorhanden, ihre Größe ist unbekannt. Seit der letzten Nachmessung gingen weitere 3 GB verloren.
>
> Bei zehn vergleichbaren Exporten lag der Median bei 5,5 GB und P90 bei 9 GB. Mit 60 GB frei wären am Tiefpunkt etwa 51 GB übrig. Damit wäre die Reserve von 200 GB unterschritten.

**Nur bei einer offenen Frage nachmessen**

```bash
"$sp" agent investigate --from 1800000000 --to 1800003600 --fresh --project demo --json
"$sp" agent job --id "$jobID" --json
```

Lies `jobID` aus der Antwort und warte auf `final`. Die Nachmessung gilt für den aktuellen Stand. Bei einer Frage nach identischen Ausgaben starte anschließend bei Bedarf den Dateiindex.

```bash
"$sp" agent duplicates --project demo --refresh --json
"$sp" agent job --id "$jobID" --json
"$sp" agent duplicates --project demo --json
```

Bei `partial` zuerst den Grund prüfen. Liegt ein `resumeCursor` vor, kann der Client mit `--refresh --resume "$resumeCursor" --budget-mib 4096` fortsetzen. Ein geänderter Stand erfordert einen neuen Start. Bei abgebrochener Erfassung der Dateiliste fehlt der Cursor. Dann die Zahl der registrierten Ausgaben eingrenzen. Für MCP heißen die Felder `refresh`, `resume` und `budgetMiB`. Nur der ursprüngliche Client kann mit `agent cancel --id "$jobID" --json` oder `storage_cancel` abbrechen.

**Eine Ursache prüfen**

Nutze bei `prevent` die ID, die angegebenen Läufe und den Prüfauftrag. Wenn die zuständige Session einen Build ändert, vergleiche vorher und nachher dieselbe Aufgabe und Variante mit `messen`. Der Vergleich umfasst die beobachtete Spitze und den bleibenden Pfadzuwachs. Bei `reference_only` gibt es eine Fundstelle. Die Ursache muss die Session noch prüfen.

Prüfe Löschvorschläge separat mit `agent candidates` und `agent check`. Kein Befund aus diesen Analysen erteilt eine Löschfreigabe. Die [README](../README.md) beschreibt den Weg zur Bestätigung und zum Ergebnis.
