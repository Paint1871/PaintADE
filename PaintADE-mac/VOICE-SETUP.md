# Voice-Setup (Fusion: Groq STT + Qwen TTS)

PaintADE nutzt einen **Fusion-Voice-Koordinator**:

1. **STT** — Groq Whisper (cloud) mit `SFSpeechRecognizer`-Fallback  
2. **Verstehen** — Keyword-Parser (schnell) → LLM-Intent-Router (Fusion-Lanes)  
3. **Handeln** — nur erlaubte App-Aktionen + SafetyGate  
4. **Sprechen** — **Qwen TTS** (natürlich), optional Piper, sonst Mac-Stimme  

## Fusion-Lanes

| Lane | Bedeutung | Beispiel |
|------|-----------|----------|
| **command** | Steuerbefehl | „Fokussiere Chase“ |
| **dictate** | Rohtext in Agent-Terminal | „Schreib Chase: refactor auth“ |
| **converse** | Frage / Smalltalk / Status | „Was macht Marshall?“ |
| **clarify** | Unklar → Rückfrage | abgebrochene Sätze |

Realtime-Duplex (Qwen Omni) ist **noch nicht** verdrahtet. Wenn es kommt, nur für die Converse-Lane — nie als Ersatz für Parser/SafetyGate.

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
  "qwenTtsLanguage": "German",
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

**Deutscher Akzent:** Token-Plan-Stimmen sind chinesisch/englisch trainiert.  
**Instruct ist standardmäßig AUS** — freie Instruct-Texte liefern oft  
`Instruction is invalid!` und würden still auf Mac-TTS fallen.  
Wenn du eine *getestete* Instruct-Zeile hast:

```json
"qwenTtsInstruction": "…"
```

Bei Ablehnung retried die App einmal **ohne** Instruct.  
Für nativ deutsches Timbre: **Piper** (`de_DE-thorsten`).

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
  "ttsEngine": "system"
}
```

### Optional: Piper (lokal, offline)

```json
{
  "groqApiKey": "gsk_DEIN_KEY",
  "ttsEngine": "piper",
  "piperBinary": "/opt/homebrew/bin/piper",
  "piperModel": "/Users/lennox/piper-voices/de_DE-thorsten-medium.onnx"
}
```

Piper-Installation (falls gewünscht):

```bash
pip install piper-tts
mkdir -p ~/piper-voices && cd ~/piper-voices
curl -L -O https://huggingface.co/rhasspy/piper-voices/resolve/main/de/de_TH/thorsten/medium/de_DE-thorsten-medium.onnx
curl -L -O https://huggingface.co/rhasspy/piper-voices/resolve/main/de/de_TH/thorsten/medium/de_DE-thorsten-medium.onnx.json
```

## 2. Bestätigungen (Sicherheitsmodell)

`confirmMode`:

- `"dangerous"` (Default): fragt bei gefährlichen Tasks und vor Agent-Close  
- `"always"`: vor jeder Aufgabe  
- `"yolo"` / `"never"`: keine Nachfragen (Power-User)

Antwort per Stimme: „Ja, mach.“ / „Nein.“ (20 s TTL).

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
- Status-Fragen (`status` / `show_all`) werden als **Tools** im Koordinator ausgeführt, nicht vom LLM erfunden.

## 4. Bedienung

- **Control halten** = sprechen, loslassen = senden  
- Menü Voice / ⌃⇧⌘V = Toggle-Diktat  
- Barge-in: Control während die App spricht → bricht Qwen/Piper/System ab  
- Logs im Terminal: `[Speech]`, `[TTS]`, `[Fusion] lane=…`, `[Router]`

## 5. Diagnose

| Symptom | Check |
|---------|--------|
| Robotische Stimme | `ttsEngine` ist `system` oder kein `dashscopeApiKey` |
| `[TTS] Qwen failed` | Key/Region, Netz, Kontingent; Cascade greift |
| Kein Mic | Bundle starten (`./build_app.sh` + `open PaintADE.app`), nicht nur `swift run` |
| Router stumm | `llmRouting` + `groqApiKey` |

## 6. Architektur-Notiz (Phase 5 — Realtime später)

Optional später: `qwen3.5-omni-flash-realtime` **nur** für längere Converse-Sessions.  
Commands und Safety bleiben utterance-basiert (STT → Parser/Router → Gate).  
Kein Full-Replace des Fusion-Stacks.
