# PaintADE — Erste Session (Happy Path, ~20 Min)

| Field | Value |
| --- | --- |
| **Für** | Dich / Closed-Test (Gate B) |
| **Ziel** | Ein Lead + 1–2 Worker, assign → Ergebnis → collect |
| **Preis-Story** | Lifetime, BYOK — siehe `docs/v1-ship-bar.md` |

---

## Vor dem Start

1. **Mac** mit installierten CLIs (mindestens eines):
   - Lead: `claude` **oder** `codex` im PATH  
   - Optional Worker: nochmal Claude/Codex und/oder `qwen` / `grok`
2. App als **Bundle** starten (für Mic/Voice):
   ```bash
   cd PaintADE-mac && ./build_app.sh && open PaintADE.app
   ```
3. Optional besserer Voice-Stack: Groq-Key in  
   `~/Library/Application Support/PaintADE/config.json` → `groqApiKey`  
   (ohne Key: getippte Command Bar reicht für den Happy Path)

---

## Script (langweilig = gut)

### 1. Lead öffnen

- Unten **+** → Claude oder Codex  
- In der Titelzeile der Karte: **Person-Icon (Krone/Orchestrator)** anklicken  
- Du solltest ein **Lead-Briefing** im Terminal sehen (spawn/assign/collect/board)

### 2. Worker öffnen

- Nochmal **+** → z. B. Codex als zweiter Worker, optional Qwen  
- Beide Karten sichtbar auf dem Desktop

### 3. Aufgabe zuweisen (sicher, kurz)

**Getippt** in der Command Bar (Beispiel):

```text
Sag Chase, er soll in einem Satz erklären was eine README ist
```

Oder Lead im Terminal:

```text
paintade assign Chase "Erkläre in einem Satz was eine README ist"
```

- Gefährliche Wörter (`rm`, `sudo`, `git push`, …) lösen eine **Sicherheitsfrage** aus — für den Erstlauf vermeiden.
- Bei offener Board-Aufgabe erscheint in der Karte ein Streifen mit **Fertig / Block / Fail**.

### 4. Ergebnis melden

| Worker-Typ | So reportest du |
| --- | --- |
| Claude/Codex (MCP/CLI) | Tool `paintade_result` **oder** Terminal: `paintade result done <id> "…"` |
| Qwen/Grok / fauler Worker | Karte **Fertig** antippen und Kurztext **oder** Voice: `Rocky ist fertig: Kurzfassung` |

**Wichtig:** Freitext nur im Chat zählt **nicht** für collect. Ohne Report bleibt collect leer — das ist Absicht (ehrlich).

### 5. Collect

Voice oder Bar:

```text
Was hat Chase gemeldet?
```

Erwartung:

- Mit Report → Status + Text  
- Ohne Report → „arbeitet noch — kein Ergebnis“ oder ehrlich leer — **nie erfundenes Ergebnis**

### 6. Aufräumen

- Optional zweite kurze Aufgabe **nach** collect  
- Worker schließen (Bestätigung) → Board: geschlossen / idle, keine hängende `working`-Geisterzeile  

---

## Die 8 Phrasen (Voice **oder** Bar)

| | Phrase |
|---|---|
| Open | `Öffne Codex als Chase` |
| Focus | `Fokussiere Chase` |
| Send | `Sag Chase, er soll …` |
| Status | `Was macht Chase?` |
| Lead | `Mach Chase zum Lead` |
| Collect | `Was hat Chase gemeldet?` |
| User-Result | `Chase ist fertig: …` |
| Gate | `Ja, mach.` / `Nein.` |

---

## Wenn’s hakt

| Symptom | Check |
| --- | --- |
| „CLI fehlt“ | Provider-CLI im Terminal: `which claude` / `codex` |
| Collect leer | Worker hat nicht `paintade result` / Fertig / Voice-Override genutzt |
| Lead stumm | Orchestrator-Icon nochmal umschalten (max. 3 Wake-Versuche) |
| Keine Mic-Rechte | Bundle nutzen, nicht nur `swift run` |
| Router tot | `intentModel` in config.json: Default ist `openai/gpt-oss-120b` (kein altes llama) |

Mehr: `PaintADE-mac/VOICE-SETUP.md`, `docs/v1-ship-bar.md`.
