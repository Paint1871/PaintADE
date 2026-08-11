# Voice Setup (Fusion + Grok Realtime Voice)

The current PaintADE voice and UI surface is English-only. German speech
aliases may still be recognized for backward compatibility, but new prompts,
confirmations, TTS defaults and documentation use English.

PaintADE hat zwei getrennte Voice-Pfade mit auswählbarem Fusion-STT:

1. **Fusion Voice** — Push-to-talk mit wählbarem `Grok STT` (bestehende
   Grok-/SuperGrok-OAuth-Sitzung), `Groq Whisper` oder `On-device`-
   `SFSpeechRecognizer`, anschließend Parser / LLM-Router, SafetyGate und
   konfigurierbare TTS-Kaskade. `Auto` bewahrt die historische Groq-dann-
   macOS-Reihenfolge.
2. **Grok Realtime Voice** — native xAI-Realtime-Verbindung über die bestehende
   Grok-/SuperGrok-OAuth-Sitzung. Dieser Pfad ist ein Voice-to-Voice-Agent mit
   App-Tools und Pixel-Buddy.

## Fusion-Lanes

| Lane | Bedeutung | Beispiel |
|------|-----------|----------|
| **command** | Steuerbefehl | “Focus Rumi” |
| **dictate** | Rohtext in Agent-Terminal | “Tell Rumi: refactor auth” |
| **converse** | Frage / Smalltalk / Status | “What is Keno doing?” |
| **clarify** | Unklar → Rückfrage | abgebrochene Sätze |

Grok Realtime ersetzt nicht die Sicherheitslogik der Fusion-Pipeline. Seine
mutierenden App-Tools laufen ebenfalls durch PaintADEs Confirmation-Gates.
Fusion Voice wendet den SafetyGate **nach** einem optionalen Task-Rewrite auf
den tatsächlich versendeten finalen Text an und zitiert diesen in der
Bestätigungsfrage. Ein Rewrite ist keine Shell-Sandbox.

## Gemeinsames Command-Feedback

Ein Befehl aus dem Text-Dock, der Command-Suche oder Fusion Voice wird über
denselben Eingang verarbeitet. Oberhalb des Docks bleibt dafür genau eine
flüchtige Zeile sichtbar: Routing, optionale Bestätigung, Peer-Zustellung,
Inbox-Abholung, Arbeit und erst danach Abschluss. „Ja“ und „Nein“ führen die
ursprüngliche Zeile weiter; sie erzeugen keinen zweiten Verlaufseintrag.

Grok-Realtime-Tools verwenden denselben Feedback-Kanal. Der Buddy-/Neon-
Hand-off zeigt nur, dass PaintADE die Aktion angenommen hat. `DELIVERED`,
`WORKING` und `COMPLETE` werden erst aus dem dauerhaften Peer-Status abgeleitet;
ein Bestätigungs-Timeout erscheint als `EXPIRED`.

## Grok Realtime Voice

1. Installiere die Grok Build CLI und melde dich einmal mit der vorhandenen
   OAuth-Sitzung an. PaintADE liest dafür `~/.grok/auth.json`; Tokens werden
   nicht in PaintADEs `config.json` kopiert.
2. Öffne PaintADE → Settings → Connections und prüfe **Grok-OAuth**.
3. Öffne Settings → Voice und wähle Stimme/Buddy. Standard ist Modellalias
   `grok-voice-latest` und Stimme `eve`.
4. Starte/stoppe Realtime Voice mit `⌥⌘V`, durch Klick auf den Pixel-Buddy
   oder über den Waveform-Schalter im unteren Command-Dock. Der Buddy bleibt
   im PaintADE-Fullscreen-Space; der Dock-Schalter zeigt grau, amber, mint oder
   rot für off, starting, active oder error. Die Infoblase bleibt verborgen.

Der Realtime-Agent kann Agenten auflisten und als gleichberechtigte Peers
spawnen, Peer-Nachrichten senden, HTML-Ergebnisse präsentieren, Browserkarten
mit Metadaten auflisten/fokussieren und mit Bestätigung schließen, den
nicht-konsumierenden aktuellen Peer-Posteingang geöffneter Agenten anzeigen
sowie Shared Memory lesen/schreiben. Für gespeicherte Buddy-Bilder nutzt Voice
zuerst `paintade_list_images` und sendet bei einem ausdrücklichen Auftrag
`paintade_send` mit `image_id`; ein manueller Drop in ein Terminal bleibt eine
nicht absendende Bildreferenz. Board-Kompatibilitätsdaten, Bildinhalte und
Seiteninhalte werden dabei nicht an Voice übergeben. Für einfache Peer-Agenten
ist kein Orchestrator erforderlich.

Der Realtime-Pfad beendet sich standardmäßig nach 120 Sekunden ohne erkannte
Sprache. Das lässt sich mit `grokRealtimeIdleTimeoutSec` ändern; `0` schaltet
die automatische Abschaltung aus, maximal sind 3600 Sekunden.

Wenn Realtime läuft, unterdrückt PaintADE die normalen TTS-Bestätigungen, damit
Realtime-Stimme und Qwen/Grok/Piper/System-TTS nicht gleichzeitig sprechen.
Bei Stop oder Verbindungsabbruch werden offene Voice-Bestätigungen geleert und
die TTS-Unterdrückung zurückgesetzt. Audio- und Handshake-Pfade sind begrenzt
(Backpressure, Timeouts). Die native Eingabe versucht macOS Voice
Processing/AEC; falls die gewählte Audio-Route damit nicht startfähig ist,
wird automatisch auf den lokalen Output-Gate-Fallback gewechselt, der eigene
Wiedergabe während der Antwort nicht wieder als Mikrofon-Input hochlädt.
Details: [`docs/grok-realtime-voice.md`](../docs/grok-realtime-voice.md).

Normale Logs bleiben content-free. Rohdiagnostik (Transkripte/Tasks) nur lokal
über `PAINTADE_DEBUG_DIAGNOSTICS=1` und nicht teilen.

## Grok STT in Fusion Voice

Unter **Settings → Voice → Speech to text** kann `Grok STT` ausgewählt werden.
PaintADE sendet die kurze WAV-Aufnahme an xAIs Speech-to-Text-Endpunkt und
verwendet dafür dieselbe OAuth-Sitzung aus `~/.grok/auth.json` wie Grok TTS und
Grok Realtime. Der separate Grok-STT-Pfad gibt höchstens 30 kanonische
Agenten-/Providerbegriffe als Keyterms mit; zusätzliche Aussprachevarianten
bleiben in der lokalen Transcript-Reparatur. Der Realtime-Handshake lässt
optionale Keyterms bewusst weg, damit die Verbindung nicht an der
Backend-Validierung scheitert.

Wenn die OAuth-Sitzung oder der STT-Transport nicht verfügbar ist, fällt die
Aufnahme zuerst auf Groq Whisper zurück, sofern ein Groq-Key vorhanden ist,
und danach auf macOS Speech Recognition. Die Auswahl `Groq Whisper` und
`On-device` bleibt unabhängig davon verfügbar.

## 1. Config-Datei

Pfad: `~/Library/Application Support/PaintADE/config.json`

```bash
mkdir -p "$HOME/Library/Application Support/PaintADE"
open -e "$HOME/Library/Application Support/PaintADE/config.json"
```

### Empfohlen: Groq (STT) + Qwen TTS (Ausgabe)

**Token Plan (International, Key beginnt mit `sk-sp-`):**

```json
{
  "groqApiKey": "gsk_DEIN_KEY",
  "dashscopeApiKey": "sk-sp-…",
  "ttsEngine": "qwen",
  "qwenTtsModel": "qwen-audio-3.0-tts-plus",
  "qwenTtsVoice": "longanlingxin",
  "qwenTtsRegion": "token-plan",
  "qwenTtsLanguage": "English",
  "confirmMode": "dangerous",
  "llmRouting": true
}
```

**Pay-as-you-go DashScope (Key beginnt mit `sk-`, nicht `sk-sp-`):**

```json
{
  "dashscopeApiKey": "sk-…",
  "ttsEngine": "qwen",
  "qwenTtsModel": "qwen3-tts-flash",
  "qwenTtsVoice": "Cherry",
  "qwenTtsRegion": "intl"
}
```

Keys:

| Key | Quelle |
|-----|--------|
| `groqApiKey` | [console.groq.com](https://console.groq.com) |
| `dashscopeApiKey` | Model Studio **Token Plan** (`sk-sp-…`) oder payg DashScope (`sk-…`) |

Env-Fallbacks (nützlich beim Bundle-Start aus dem Terminal):

- `GROQ_API_KEY`
- `DASHSCOPE_API_KEY` oder `QWEN_API_KEY`

**Region / Endpoint (`qwenTtsRegion`):**

| Wert | Wann | Base |
|------|------|------|
| `token-plan` | Token Plan International (`sk-sp-`) | `token-plan.ap-southeast-1.maas.aliyuncs.com` |
| `intl` | Payg Singapore | `dashscope-intl.aliyuncs.com` |
| `cn` | Payg Beijing | `dashscope.aliyuncs.com` |

**Wichtig:** Token-Plan-Keys funktionieren **nicht** auf dem normalen DashScope-Payg-Host (401).  
`sk-sp-` Keys und `token-plan` Region gehören zusammen.

**Token-Plan-Stimmen** (Plus): z. B. `longanlingxin` (warm), `longanlufeng` (hell).  
Nur diese beiden Plus-Stimmen sind auf dem Token Plan freigeschaltet.  
`Cherry` / `Lenn` gehören zur payg-`qwen3-tts-flash`-Familie (anderer Key/Endpoint).

**English voice:** Token-Plan voices are trained for Chinese/English output.
**Instruct ist standardmäßig AUS** — freie Instruct-Texte liefern oft  
`Instruction is invalid!` und würden still auf Mac-TTS fallen.  
Wenn du eine *getestete* Instruct-Zeile hast:

```json
"qwenTtsInstruction": "…"
```

Bei Ablehnung retried die App einmal **ohne** Instruct.  
For a local English voice, use an English Piper model.

**STT „Qwen“:** Whisper verhört den Namen oft (Quen/Kwen/Gwen/Quinn).  
Die App korrigiert das nach dem Transkript und coach Whisper per Prompt.

Wenn `dashscopeApiKey` gesetzt ist und `ttsEngine` **nicht** in der Config steht, wählt die App automatisch `qwen`.

### Fallback-Kette (Ausgabe)

1. Primär: `ttsEngine` (`qwen` / `piper` / `system`)  
2. Bei Fehler: nächste verfügbare Engine  
3. Zuletzt immer: Mac-Systemstimme  

So bleibt eine Safety-Bestätigung nie stumm, wenn Qwen kurz offline ist.

### Nur Groq (STT), Mac-Stimme – schneller Einstieg

```json
{
  "groqApiKey": "gsk_DEIN_KEY",
  "sttEngine": "groq",
  "ttsEngine": "system"
}
```

### Grok OAuth für STT, TTS und Realtime

```json
{
  "sttEngine": "grok",
  "ttsEngine": "grok"
}
```

Einmal **Connections → Grok OAuth** verbinden; Realtime bleibt separat über
`⌥⌘V` bzw. den Waveform-Schalter startbar.

### Optional: Piper (lokal, offline)

```json
{
  "groqApiKey": "gsk_DEIN_KEY",
  "ttsEngine": "piper",
  "piperBinary": "/opt/homebrew/bin/piper",
  "piperModel": "/Users/lennox/piper-voices/en_US-lessac-medium.onnx"
}
```

Piper-Installation (falls gewünscht):

```bash
pip install piper-tts
mkdir -p ~/piper-voices && cd ~/piper-voices
curl -L -O https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_US/lessac/medium/en_US-lessac-medium.onnx
curl -L -O https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_US/lessac/medium/en_US-lessac-medium.onnx.json
```

## 2. Bestätigungen (Sicherheitsmodell)

`confirmMode`:

- `"dangerous"` (Default): fragt bei gefährlichen Tasks und vor Agent-Close  
- `"always"`: vor jeder Aufgabe  
- `"yolo"` / `"never"`: keine Nachfragen (Power-User)

Antwort per Stimme: “Yes, do it.” / “No.” (20 s TTL).

## 3. Intent-Router (Fusion Conversation)

```json
{
  "llmRouting": true,
  "intentModel": "openai/gpt-oss-120b",
  "intentModelFallback": "openai/gpt-oss-20b"
}
```

- Defaults avoid Groq's sunset models (`llama-3.3-70b-versatile` / `llama-3.1-8b-instant`, retired 2026-08-16). Override in `config.json` if you prefer another live model; fallback runs once on HTTP 404/429.  
- Parser-Hits bleiben offline und schnell.  
- Parser-Misses gehen an den Router mit **Agent-Aktivitäts-Snapshot** (busy/waiting/idle — ohne Terminaltext).  
- `awarenessRouting: true` sendet zusätzlich kurze Terminal-Snippets (privater).  
- Status-Fragen (`status` / `show_all`) werden als **Tools** in der App bzw.
  im VoiceCoordinator ausgeführt, nicht vom LLM erfunden.

## 4. Bedienung

PaintADE hat zwei absichtlich getrennte Bedienmodelle:

- **Fusion Voice:** `Control` halten = sprechen, loslassen = senden. Der
  STT-Pfad wird unter **Voice → Speech to text** als `Auto`, `Grok STT`,
  `Groq Whisper` oder `On-device` gewählt; danach folgen Intent-/SafetyGate-
  Verarbeitung und Diktat bzw. Desktop-Befehle.
- **Grok Realtime Voice:** `⌥⌘V`, den Pixel-Buddy oder den Waveform-Schalter im
  unteren Command-Dock anklicken = Verbindung starten/stoppen. Das ist der
  längere Voice-to-Voice-Pfad mit den aktuellen Peer- und Memory-Tools; der
  Dock-Schalter zeigt den aktuellen Zustand dauerhaft.
- Der Buddy kann in den Einstellungen unabhängig vom Realtime-Status ein- oder
  ausgeblendet werden; die Infoblase bleibt in der aktuellen Oberfläche
  verborgen.
- Während Grok Realtime aktiv ist, werden normale TTS-Bestätigungen unterdrückt.
  Außerhalb davon gilt die normale Kaskade: konfiguriertes Grok-TTS, Qwen,
  Piper oder Mac-Systemstimme.
- Barge-in im Fusion-Pfad: Control während die App spricht bricht die lokale
  TTS-Ausgabe ab.
- Relevante Logs: `[Speech]`, `[TTS]`, `[Fusion] lane=…`, `[Router]`,
  `[GrokRealtime]`.

## 5. Diagnose

| Symptom | Check |
|---------|--------|
| Robotische Stimme | `ttsEngine` ist `system` oder kein `dashscopeApiKey` |
| `[TTS] Qwen failed` | Key/Region, Netz, Kontingent; Cascade greift |
| `[Speech] Grok transcription failed` | OAuth/session, Netz oder xAI-STT; Groq/macOS fallback greift |
| Kein Mic | Bundle starten (`./build_app.sh` + `open PaintADE.app`), nicht nur `swift run` |
| Router stumm | `llmRouting` + `groqApiKey` |

## 6. Aktive Realtime-Architektur

Grok Realtime ist in PaintADE nativ implementiert: OAuth-/OIDC-Sitzung aus
`~/.grok/auth.json`, kurzlebiges Realtime-Secret, native macOS-Audioengine und
WebSocket. `grok-voice-latest` und `eve` sind die Defaults. Der Pfad unterstützt
für die sichtbare Eingabe-Transkription xAIs natives `grok-transcribe` und
keine optionalen Keyterms; Fusion-STT nutzt dieselbe OAuth-Quelle als separaten
Push-to-talk-Adapter. Der Pfad unterstützt
Agent-Liste, Peer-Spawn, Peer-Send, HTML-Previews, Browserkarten-Metadaten mit
Fokus/Bestätigungs-Schließen, gespeicherte Bildreferenzen über
`paintade_list_images`/`image_id`, den nicht-konsumierenden Peer-Posteingang
und Shared Memory.

`qwen3.5-omni-flash-realtime` ist **nicht** der aktuelle Realtime-Pfad. Die
Fusion-Pipeline (ausgewähltes STT → Parser/LLM-Router → SafetyGate) bleibt als separater
kurzer Command-/Diktatpfad bestehen. Normale TTS-Ausgabe bleibt der Fallback,
wenn Grok Realtime nicht aktiv ist; sie darf während einer laufenden Realtime-
Session nicht parallel sprechen.
