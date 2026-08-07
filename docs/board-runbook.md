# Board Orchestration — Kurzes Runbook

> **Kompatibilitäts-Runbook (Stand 2026-08-06).** Dieses Runbook beschreibt
> ausschließlich den expliziten Board-/Lead-Workflow, nicht den aktuellen
> Peer-Standard. Für neue Agents zuerst [`docs/current-state.md`](./current-state.md)
> und [`docs/first-session.md`](./first-session.md) lesen. Peer-Spawns,
> Peer-Send, Inbox und Memory brauchen keine Orchestrator-Rolle. Der entfernte
> Heavy-Run-Stack und `heavyRunsEnabled` sind keine gültigen Voraussetzungen
> mehr. MCP listet **keine** Board-Tools; Board läuft nur über die expliziten
> CLI-/Bridge-Verben `spawn` / `assign` / `result` / `collect` / `board`.

Die MCP-Facade listet ausschließlich den aktuellen Peer-Vertrag. `paintade_spawn`
im MCP ist daher ein Peer-Spawn und kein Board-Spawn; der folgende Board-Workflow
verwendet bewusst den expliziten CLI-/Bridge-Befehl `paintade spawn`.

## Demo (supervised, 2–3 Worker)

1. App starten, einen Agenten per **Krone** zum Lead machen (Board-Briefing erscheint).
2. Lead: `paintade spawn qwen Rocky`.
3. Lead: `paintade assign Rocky "…"` — Envelope im Worker-Terminal.
4. Worker meldet: `paintade result done <assignmentId> "…"`.
5. Lead: `paintade collect Rocky` **bevor** neu assign.

## Wenn Collect leer ist

| Symptom | Ursache | Fix |
| --- | --- | --- |
| Worker hat Freitext geschrieben | Report-Pfad nicht genutzt | Karte: **Done / Block / Fail**, Voice „Rocky ist fertig: …“, oder CLI `result` |
| „Zustellung fehlgeschlagen“ | 90s Queue-Timeout | Assign erneut, wenn Prompt bereit |
| „Worker arbeitet noch“ (Lead-Agent) | Kein supersede ohne cancel | `collect` oder `assign Rocky --cancel` |
| ungelesen-Hinweis | lastResult ohne collect | `collect` vor nächstem assign |

## Lead-Disziplin

- Agent-Lead darf **nicht** re-assignen solange `working` — muss cancel/collect.
- User darf superseden (Recovery).
- Collect markiert Ergebnis als **gesehen** (`seenByLead`).

## Nicht unattended

Keine unüberwachte Session mit ≥5 gemischten Providern. Qwen/Grok brauchen oft User-Result.

## Config

- `boardStaleAfterSec` — optional (60…86400)
