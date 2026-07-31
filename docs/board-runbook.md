# Board Orchestration — Kurzes Runbook

## Demo (supervised, 2–3 Worker)

1. App starten, einen Agenten per **Krone** zum Lead machen (Board-Briefing erscheint).
2. Lead: `paintade spawn qwen Rocky` (oder MCP `paintade_spawn`).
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

- `heavyRunsEnabled: false` (Default) — Board-Pfad
- `boardStaleAfterSec` — optional (60…86400)
