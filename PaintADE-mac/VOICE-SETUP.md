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
  "piperModel": "/Users/lennox/piper-voices/de_DE-thorsten-medium.onnx"
}
```

(`piperBinary`/`piperModel` an deine echten Pfade anpassen – siehe Schritt 3.)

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

- **Ctrl+Shift+Cmd+V** → Beep (hört zu) → sprechen → **Ctrl+Shift+Cmd+V** (stoppen).
- Im Terminal erscheinen `[Speech] …`-Logs (Groq-Transkript, ggf. Fehler).
- Bei Piper-Ausgabe: `[TTS] using Piper`; sonst `[TTS] using system voice`.

## Fallback-Verhalten

- Kein `groqApiKey` → Erkennung über den eingebauten `SFSpeechRecognizer`
  (braucht die Berechtigungen im Bundle).
- `ttsEngine` nicht `piper` (oder Piper-Pfade fehlen) → Ausgabe über die Mac-Stimme.
  Tipp: In den Systemeinstellungen eine Premium-Stimme laden für besseren Klang.
