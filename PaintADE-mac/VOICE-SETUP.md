# Voice-Setup (Groq STT + Piper TTS)

Die Sprachsteuerung nutzt **Groq Whisper** für die Erkennung (schnell, gutes Deutsch)
und **Piper** für natürliche Sprachausgabe. Beides wird über eine Config-Datei
eingeschaltet; ohne Config fällt die App auf die eingebauten Mac-Funktionen zurück.

## 1. Config-Datei anlegen

Pfad: `~/Library/Application Support/PaintADE/config.json`

```bash
mkdir -p "$HOME/Library/Application Support/PaintADE"
open -e "$HOME/Library/Application Support/PaintADE/config.json"
```

### Nur Groq (STT), Mac-Stimme für Ausgabe – der schnelle Einstieg

```json
{
  "groqApiKey": "gsk_DEIN_KEY"
}
```

### Groq (STT) + Piper (TTS) – komplett

```json
{
  "groqApiKey": "gsk_DEIN_KEY",
  "ttsEngine": "piper",
  "piperBinary": "/opt/homebrew/bin/piper",
  "piperModel": "/Users/lennox/piper-voices/de_DE-thorsten-medium.onnx",
  "confirmMode": "dangerous"
}
```

(`piperBinary`/`piperModel` an deine echten Pfade anpassen – siehe Schritt 3.)

### Bestätigungen (Sicherheitsmodell)

`confirmMode` steuert, wann die App vor Aktionen nachfragt:

- `"dangerous"` (Default): fragt nach bei gefährlichen Aufgaben (`rm`, `git push`,
  `sudo`, `löschen`, Installationen, `--force` …) und **immer** vor dem Beenden
  eines Agenten. Antwort per Stimme: „Ja, mach." / „Nein." (20 Sekunden Bedenkzeit).
- `"always"`: fragt vor jeder Aufgabe nach.
- `"never"`: nie nachfragen (Power-User, auf eigenes Risiko).

Negation wird respektiert: „Beende **nicht** Chase" macht nichts — ein „nicht"
*nach* dem Konnektor bleibt dagegen Aufgabeninhalt („Sag Chase, er soll **nicht** pushen").

### Intent-Router (Conversation-Ebene)

Was der Keyword-Parser nicht versteht, geht an einen schnellen LLM-Router auf
Groq — natürliche Formulierungen („Kannst du Marshall bitten, nach dem Fehler
zu schauen?"), Grüße mit Kontext („Hallo!" → „Chase und Marshall sind offen —
was kann ich für dich tun?"), Rückfragen. Erkannte Befehle bleiben weiter auf
dem deterministischen Offline-Pfad (keine Extra-Latenz, kein Netz).

```json
{
  "llmRouting": true,
  "intentModel": "llama-3.3-70b-versatile",
  "intentModelFallback": "openai/gpt-oss-120b"
}
```

- `llmRouting`: `false` schaltet die Conversation-Ebene komplett ab
  (Kill-Switch; dann nur Keyword-Parser).
- **Wichtig:** Groq stellt `llama-3.3-70b-versatile` UND `llama-3.1-8b-instant`
  am **16.08.2026** ab. Bei 404/429 wechselt die App automatisch auf
  `intentModelFallback` — zur Not dort ein aktuelles Modell eintragen.
- Datenschutz: Bei aktivem Routing gehen Transkript + Aufgabentext + die Namen
  der offenen Agenten an Groq (Audio geht für die Erkennung ohnehin dorthin).
  Terminal-Inhalte gehen NICHT an den Router (Ausnahme: `awarenessRouting`,
  siehe unten).

### Agent Awareness & Proaktivität (optional)

```json
{
  "awarenessRouting": false,
  "proactiveNotify": false
}
```

- Statusfragen funktionieren immer und offline: „Was macht Chase?" → „Chase
  arbeitet noch — zuletzt: <letzte Terminalzeile>" bzw. „Skye ist fertig und
  wartet auf deine Antwort" (anhand der PTY-Ausgabe erkannt).
- `awarenessRouting: true`: kurze Terminalauszüge (~200 Zeichen pro Agent)
  gehen zusätzlich an den Router, damit er Statusfragen natürlich formulieren
  kann. Default `false` (Terminalinhalte sind privat).
- `proactiveNotify: true`: wenn ein Agent eine per Stimme gegebene Aufgabe
  abgearbeitet hat, sagt die App einmalig Bescheid („Chase ist fertig mit der
  Aufgabe."). Default `false`.

### Aufgaben-Umschreibung (Task-Rewrite)

Gesprochene Aufgaben-Stichpunkte werden vor dem Eintippen in einen sauberen
Imperativ umgeformt — aus „über Italien recherchieren" wird
„Recherchiere über Italien." Die Agent-CLIs arbeiten mit echten Anweisungen
spürbar besser.

```json
{
  "taskRewrite": true,
  "rewriteModel": "qwen/qwen3.6-27b",
  "rewriteModelFallback": "openai/gpt-oss-20b"
}
```

- `taskRewrite: false` schaltet die Umschreibung ab — dann wird der gesprochene
  Text 1:1 getippt (maximale Wörtlichkeit).
- Der Inhalt wird dabei **nicht** verändert (nur Form), und die Sicherheits-
  prüfung läuft immer auf dem Originaltext.
- Schlägt die Umschreibung fehl (Netz, Modell weg, leere Antwort), wird
  automatisch der Originaltext gesendet — eine Aufgabe blockiert nie.
- Bei HTTP 404/429 wechselt die App automatisch auf `rewriteModelFallback`
  (wichtig, weil `qwen/qwen3.6-27b` Preview-Status hat und sich ändern kann).

## Command Center (Bar + Launcher + Eingabe)

### Die Bar (unten)

- **Mikrofon-Zone** links: leer = idle, roter Punkt mit Pulsring = hört zu. Klick
  startet/stoppert eine Diktat-Session (wie der Menüpunkt).
- **Eingabefeld**: zeigt im Ruhezustand das letzte Transkript. Klicken → tippen →
  **Enter** sendet smart: erst Intent („fokussiere Chase"), dann Provider-Shortcut
  (`codex`, `claude`, `agy`, `grok`, `qwen`, `opencode`, `terminal`/`shell`/`zsh`/`bash`),
  dann LLM-Router, dann Chat-Fallback an den fokussierten Agenten. **Esc** leert und
  entfokusiert, **↑/↓** blättert durch die letzten 20 Eingaben. Leeres Enter öffnet den Launcher.
- **Projekt-Dropdown**, **Lupe** und **„+"-Menü**: Projekt wechseln/öffnen/anlegen, die Spotlight-Suche öffnen sowie CLIs und Terminal starten. Die Identität offener Agenten steht bewusst an den Fenstern und in Spotlight, nicht mehr in einer zweiten Chip-Leiste.

### Der Launcher (⌥Space)

- **⌥Space** (Option+Leertaste) öffnet von überall eine kompakte Spotlight-artige Suche —
  keine Extra-Berechtigungen nötig. Fallback-Kombo falls belegt: **⌃⌥⇧K** (im Log protokolliert). Der globale Carbon-Hotkey ist die einzige Tastenkombination dafür; der Menüeintrag zeigt sie nur an, damit kein zweites Toggle entsteht.
- Suchbegriff matcht fuzzy (umlaut-tolerant) über offene Agenten, CLIs, Terminal,
  Projekte und Aktionen; ↑↓ wählen, Enter führt aus, **⌘Enter** sendet den rohen Text
  durch die Pipeline, Tab vervollständigt, Esc schließt.

### Projekte

- **Neues Projekt…** legt `~/Documents/PaintADE-Projekte/<name>` an (Konflikt → „Name 2"),
  **Projekt öffnen…** übernimmt einen beliebigen Ordner.
- Neu geöffnete Agent-Fenster starten im aktuellen Projekt; laufende Fenster bleiben,
  wo sie sind. Jedes Fenster merkt sich seinen Ordner über Neustarts hinweg.
- „Aus Liste entfernen" löscht nur den Eintrag, **nie** den Ordner.

### Verhalten im Gespräch

- **Unterbrechen (Barge-in):** Control drücken, während die App spricht →
  sie verstummt sofort und hört dir zu.
- **Echo-Schutz:** hört sich die App versehentlich selbst (Mikrofon nimmt die
  eigene Stimme auf), wird das Transkript verworfen — kein Befehl wird doppelt
  ausgeführt.
- Abgebrochene Sätze („Kannst du einmal Chase die …") merkt sich die App: den
  Rest kannst du im nächsten Satz nachliefern.

## 2. Groq-Key

- Account auf https://console.groq.com → API-Keys → Key erstellen (beginnt mit `gsk_`).
- Free-Tier, für normales Nutzen ausreichend.
- Alternativ: Key als Umgebungsvariable `GROQ_API_KEY` (wirkt, wenn das Bundle-Binary
  aus dem Terminal gestartet wird).

## 3. Piper installieren (nur für natürliche Stimme)

```bash
# CLI installieren
pip install piper-tts        # oder: pipx install piper-tts

# Pfad zum Binary herausfinden (in config.json als piperBinary eintragen)
which piper

# Deutsche Stimme (Thorsten, medium) herunterladen
mkdir -p ~/piper-voices && cd ~/piper-voices
curl -L -O https://huggingface.co/rhasspy/piper-voices/resolve/main/de/de_TH/thorsten/medium/de_DE-thorsten-medium.onnx
curl -L -O https://huggingface.co/rhasspy/piper-voices/resolve/main/de/de_TH/thorsten/medium/de_DE-thorsten-medium.onnx.json
```

Den `.onnx`-Pfad in `config.json` als `piperModel` eintragen.

Hinweis: RAM-Bedarf ~150 MB (medium), läuft auf der CPU. Falls die Piper-Flags bei dir
anders heißen, kurz `piper --help` prüfen und Bescheid geben.

## 4. Starten & testen

Das Bundle aus dem **Terminal** starten, dann siehst du die Diagnose-Logs:

```bash
cd PaintADE-mac
./PaintADE.app/Contents/MacOS/PaintADE
```

### Push-to-Talk: Control halten

- **Control-Taste halten** → die Aufnahme startet sofort (still, damit kein Wort abgeschnitten
  wird) → nach einem kurzen Moment ertönt ein Beep und oben erscheint **„🎙 Hört zu …"** →
  sprechen → **Control loslassen** → wird gesendet (kurzer Bestätigungston).
- **Schnelles Antippen** von Control (< ¼ Sekunde, z. B. für Ctrl+C) macht nichts — kein Beep,
  keine Aufnahme.
- Eine **andere Taste** drücken, während Control gehalten wird → Aufnahme wird verworfen
  (Terminal-Shortcuts wie Ctrl+C bleiben so voll funktionsfähig). **Esc** bricht ebenfalls ab.
- Nach 60 Sekunden stoppt die Aufnahme automatisch.
- Alternative ohne Halten: Menü **Voice ▸ „Sprechen (Control halten)"** bzw. **Ctrl+Shift+Cmd+V**
  startet/stoppert eine Diktat-Session (der Menüeintrag zeigt den Hört-zu-Status an; Beenden
  nur über den Menüpunkt oder Esc — Tastenloslassen beendet diese Session nicht).
- Push-to-Talk wirkt, solange PaintADE die vorderste App ist (auf dem Agent-Desktop der Normalfall).
- Im Terminal erscheinen `[Speech] …`-Logs (Groq-Transkript, ggf. Fehler).
- Bei Piper-Ausgabe: `[TTS] using Piper`; sonst `[TTS] using system voice`.

### Was du sagen kannst

| Befehl | Beispiel |
| --- | --- |
| Agent öffnen | „Öffne einen Codex-Agenten namens Chase" / „Starte Gemini" |
| Fokussieren | „Fokussiere Chase" / „Chase in den Vordergrund" / **einfach „Chase"** |
| Aufgabe senden | „Sag Chase, er soll die Architektur planen" / „Schick das gleiche Briefing an Skye" |
| Aufgabe an den aktiven Agenten | „Sag ihm, er soll warten" |
| Schließen | „Schließe Chase" / „Beende Marshall" |
| Status | „Was macht Chase?" / „Wie ist der Status?" |
| Alle anzeigen | „Zeig alle Agenten" / „Welche Agents laufen?" |

- Agent-Namen werden fehlertolerant erkannt („Sky" → Skye, „Marshal" → Marshall);
  frei vergebene Namen (z. B. „Editor") funktionieren ebenfalls, solange das Fenster offen ist.
- Doppelte Namen bekommen automatisch ein Suffix („Chase 2").
- Bei einem unverstandenen Befehl spricht die App aus, **was sie gehört hat** — so erkennst du
  sofort, ob die Erkennung oder der Befehl das Problem war.

## Fallback-Verhalten

- Kein `groqApiKey` → Erkennung über den eingebauten `SFSpeechRecognizer`
  (braucht die Berechtigungen im Bundle).
- **Groq-Fehler zur Laufzeit** (Netzwerk, Timeout, Quota) → die Aufnahme wird automatisch
  lokal über den `SFSpeechRecognizer` erkannt, statt stumm zu verfallen.
- `ttsEngine` nicht `piper` (oder Piper-Pfade fehlen) → Ausgabe über die Mac-Stimme.
  Tipp: In den Systemeinstellungen eine Premium-Stimme laden für besseren Klang.
- **Piper-Fehler zur Laufzeit** (Binary fehlt, Absturz, Wiedergabefehler) → die jeweilige
  Ansage wird über die Mac-Stimme ausgegeben (`[TTS] Piper failed …` im Log).
- Unterschiedliche Fehler werden unterschiedlich angesagt (Mikrofon nicht freigegeben,
  Spracherkennung nicht freigegeben, Netzwerkfehler, nichts verstanden) – nicht mehr
  nur ein einzelner generischer Satz.
- Die Groq-Erkennung bekommt alle Agent-Namen als Wortliste mit (Prompt-Conditioning),
  damit „Chase", „Skye" & Co. zuverlässig richtig erkannt werden.
