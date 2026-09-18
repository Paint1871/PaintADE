# ADE Feature Demand — Research & Boundary Notes

| Field | Value |
| --- | --- |
| **Status** | Research / discussion input — **not** a ship decision, **not** a build plan |
| **Date** | 2026-08-05 |
| **Author** | Research pass (web + X + PaintADE current-state) |
| **Audience** | Owner + evaluating agent (second pass: challenge, cut, re-prioritize) |
| **Canonical product truth** | [`docs/current-state.md`](./current-state.md) |
| **Ship cut line** | [`docs/v1-ship-bar.md`](./v1-ship-bar.md) |
| **Intent** | Collect what the market signals as important in an **Agent Desktop Environment (ADE)**, map it to PaintADE, and **draw a line** so we do not drift into an allround productivity suite |

> **Snapshot-Hinweis (2026-08-05, fortgeschrieben 2026-08-06):** Die Matrix
> „Was PaintADE heute schon abdeckt“ und die folgenden Produktideen sind
> Research-/Diskussionsmaterial, keine Implementierungsbeschreibung. Seit dem
> Snapshot sind u. a. Inbox-CAS, SafetyGate post-rewrite, Bridge-Lock,
> Capabilities, Retention und XCTest/CI gelandet. Bei Abweichungen gelten
> [`docs/current-state.md`](./current-state.md),
> [`docs/testing.md`](./testing.md) und der aktuelle Quellcode.

---

## 0. Auftrag an den evaluierenden Agenten

Bitte **nicht** als Feature-Backlog abnicken. Aufgabe:

1. Jede „P0/P1“-Aussage hier **anfechten**: Brauchen wir das wirklich für PaintADE, oder ist es Feature-Tourism?
2. Die **ADE-vs-Allrounder-Grenze** (§4) schärfen oder umschreiben, wenn sie falsch gezogen ist.
3. Vorschlagen, was **bewusst nie** in PaintADE landet — auch wenn der Markt es will.
4. Am Ende: kurze Empfehlung **„build / park / never“** pro Kandidat, mit Begründung gegen Happy Path und Lifetime-25–50$-Support-Boundary.

**Nicht bauen.** Nur bewerten.

---

## 1. Was ist eine ADE hier (Arbeitsdefinition)

Aus README und Produktziel:

> PaintADE is a **local Agent Desktop Environment** for running and controlling cloud-based **CLI agents** from one native macOS app.

Kernidee:

- LLMs bleiben in ihren Cloud-CLIs (BYOK).
- PaintADE ist die **native Shell**: Fenster, Identität, Layout, Voice, Peer-Bus, Memory-Tools, Safety, Previews.
- Agents sind **Peers**, kein Pflicht-Orchestrator.

**ADE = Raum + Steuerung + Sichtbarkeit für Agenten-Teams.**  
**Nicht** = Ersatz für IDE, Notion, Todoist, Slack, Project Management SaaS, Computer-Use-Operator.

Wenn ein Feature genauso gut in Notion/Things/Linear leben kann und Agents es dort nicht brauchen, gehört es **nicht** zur ADE.

---

## 2. Was PaintADE heute schon abdeckt

Referenz: `docs/current-state.md`, `README.md` (Stand 2026-08-05).

| Fähigkeit | Vorhanden? | Form |
| --- | --- | --- |
| Multi-CLI-Agent-Fenster (PTY) | Ja | Named cards, Canvas, Persistenz |
| Peer-Messaging | Ja | send / inbox / get / complete |
| Shared / scoped Memory | Ja | memory_write / read / search (Tool-first) |
| Voice (Fusion + Grok Realtime) | Ja | inkl. App-Tools (spawn, send, focus, close, preview, memory, inbox-summary) |
| Fokus / Layout / Spotlight | Ja | Spotlight-Fokus, Command Dock, ⌥Space |
| Browser + HTML-Preview | Ja | Research-Karten, scoped HTTP-/HTML-Preview über `paintade_preview`; kein Seiteninhalt- oder Research-Release-Pfad |
| Bild-Handoff | Ja | Buddy-Inventar → Agent-Terminal |
| Safety / Audit | Ja | Confirmations, YOLO getrennt, audit.jsonl |
| Arbeitsübersicht | Ja | read-only Workspace-Map (Agents, Browserkarten, Peer-Nachrichten, Audit) |
| Explizites Board / frühere Heavy Runs | Board-Kompatibilität | **nicht** aktueller MCP-Produktvertrag; der frühere Heavy-Run-Stack ist entfernt |
| Menschlicher Scratchpad / Notiz-UI | Nein | — |
| Checkbare Todo-/Progress-UI | Nein | (Tasks existieren im System; keine Checkbox-Fläche) |
| Kanban-Board-UI | Nein (als Produkt) | historisch Board-Pfad, depriorisiert |
| Cost / Token-Observability UI | Nein | — |
| Mobile / Remote-Schedule | Nein | — |

**Stärken im Markt:** Raum, Namen, Voice, Peer-Shell, Safety, Preview-Freigabe.  
**Lücken, die der Markt oft füllt:** sichtbarer Arbeitsstand (Notes/Progress/Board), Session-Mission-Control, Cost-Attribution.

---

## 3. Marktsignale (Web + X) — verdichtet

Quellenarten: Multi-Agent-Desktop-Reviews (Nimbalyst, Intent, Eigent/Hermes-Cowork, Claude Agent View, VS Code Agent Sessions), Reddit computer-use Threads, X-Wishlists und Produkt-Pitches (2025–2026). Keine einzelne Umfrage mit N=groß; Muster sind **wiederkehrend**, nicht wissenschaftlich gewichtet.

### 3.1 Sehr häufig / hohe emotionale Priorität

| Thema | Was Leute sagen | ADE-Relevanz |
| --- | --- | --- |
| **Session-Chaos** | Viele parallele Terminals, alle heißen „zsh“; wer wartet auf mich? | **Kern-ADE** |
| **Named / statusful Agents** | Farbe, Name, idle/working/needs-you | **Kern-ADE** |
| **Unified dashboard / agent list** | Claude Agent View, VS Code sessions, Nimbalyst | **Kern-ADE** |
| **While-agent-runs scratch notes** | „Ich will Gedanken notieren ohne den Task zu unterbrechen“ (X) | **Grenzfall** — dünn ADE, dick Notion |
| **Progress across sessions** | `claude-progress.txt`, checkable notes agents can tick; „was ist done vs open?“ | **Grenzfall** — Progress-Object ja, Todo-App nein |
| **Kanban / big picture** | Hermes Kanban gelobt; Wishlist: Task-Dashboard statt Chat-Threads | **Grenzfall** — leichte Tafel ja, PM-Suite nein |
| **Shared brain / memory UI** | Shared company brain, versioning, search, permissions (X high engagement) | **Teil ADE** (memory) / **Team-SaaS** (SSO, RBAC) |
| **Artifact review** | Redlines, accept/reject, comments on plans/diffs | **Teil ADE** (Preview/Freigabe) / rest IDE/Git |
| **Isolation & trust** | Sandbox/VM, nicht unkontrolliert auf Personal Desktop | **Kern-Trust**, anderes Produktprofil als local CLI shell |
| **Cost / attribution** | Welcher Agent, welches Modell, was hat es gekostet? | **Observability** — nützlich, nicht ADE-Definition |

### 3.2 Häufig, aber eher Phase 2+ oder anderes Produkt

- Scheduled tasks / remote agents on dev server pick up work  
- Mobile monitoring while agents run  
- E-mail as agent inbox / junior-associate background agents  
- Full computer-use on real desktop or cloud VM  
- Collaboration object graph (Slack-replacement: comments, presence, branches of work)  
- Portable skills marketplace across tools  

### 3.3 Gegen-Signal (wichtig für die Linie)

- Over-scaffolding / heavy multi-agent frameworks werden öffentlich hinterfragt: oft reicht ein fähiges Modell + Tools + Memory.  
- PaintADE hat Heavy-Run/Orchestrator bewusst depriorisiert (peer-first).  
- Ein **neues Kanban+Notes+PM** würde denselben Overbuild-Fehler riskieren, den der Markt bei Orchestratoren kritisiert.

---

## 4. Die Linie: ADE vs. Allround-Programm

### 4.1 Entscheidungsfragen (für jedes Feature)

Ein Feature gehört in PaintADE nur, wenn **mindestens zwei** gelten:

1. **Agent-native:** Agents (oder der Voice-Agent) müssen es lesen/schreiben/steuern können — nicht nur der Mensch in einer Neben-App.  
2. **Desktop-Raum:** Es löst Orientierung, Steuerung oder Freigabe **zwischen mehreren laufenden Agent-Fenstern** — nicht generische Produktivität.  
3. **Session-Kontinuität:** Es verhindert Context-Verlust zwischen Agent-Turns/Sessions **im PaintADE-Workspace**, ohne externes PM-Tool zu ersetzen.  
4. **Happy-Path-Treue:** Es verbessert den v1 Happy Path (spawn → peer send → sehen → antworten → preview) spürbar; sonst warten.

Ein Feature gehört **nicht** in PaintADE, wenn:

- Es primär **persönliche Life-Organization** ist (Einkaufsliste, Kalender, Habit-Tracker).  
- Es ein **vollständiges Dokumentations-/Wiki-System** wäre (Notion-Ersatz).  
- Es **Team-Collaboration-SaaS** voraussetzt (SSO, RBAC, shared company brain mit Permissions).  
- Es **IDE-Aufgaben** übernimmt (Diff-Editor, Debugger, PR-Review-UI).  
- Es den Support-Scope einer **25–50$ Lifetime-BYOK-App** sprengt.  
- Es den geparkten Heavy-Orchestrator **als Pflichtpfad** zurückholt.

### 4.2 Vorgeschlagene Grenzformel (zur Debatte)

| In der ADE (erlaubt, dünn) | Außerhalb (nie / anderes Produkt) |
| --- | --- |
| Scratchpad am Canvas: 1 Fläche, pin, „an Agent senden“ | Volles Notizbuch mit Ordnern, Tags, Graph-View |
| Progress: kurze Checkliste pro **Projekt** (open/done, optional Owner=Agent) | Todoist/Linear: Prioritäten, Due Dates, Labels, Recurring, Subprojects |
| Status-Tafel: Spalten aus **Agent-Status + Peer-Tasks** (needs you / running / done) | Multi-Board Portfolio, Sprint Planning, Story Points |
| Memory-Browser: search/pin scoped keys, die Agents schon nutzen | Company knowledge base mit Versioning + SSO |
| Preview + Freigabe von Agent-Ergebnissen | Redline-Word-Processor, Legal CLM |
| Audit + grobe Aktivität („seit wann busy“) | Full APM/Token-Billing-Dashboard |
| Local peer bus + pull inbox | Slack-Ersatz, Presence, org-wide comments graph |

**Faustregel:**  
> PaintADE speichert und zeigt **Arbeitsstand des Agent-Teams im Raum**.  
> Der User organisiert **sein Leben und seine Docs** woanders.

### 4.3 Die Gefahr der schleichenden Expansion

```
ADE-Kern: Fenster · Voice · Peer · Memory · Safety · Preview
    ↓ „nur eine Notiz“
Scratchpad
    ↓ „und abhaken“
Todos
    ↓ „und Spalten“
Kanban
    ↓ „und Due Dates / Labels“
Project Management
    ↓ „und Docs / Wiki“
Allround Workspace
    ↓
Support-Hölle + unklarer Produktkern + Lifetime-Preis untragbar
```

Jeder Schritt fühlt sich klein an. Die Summe ist ein anderes Produkt.

---

## 5. Kandidaten — mit Bewertungshinweisen (noch keine Entscheidung)

Jeder Kandidat: **Signal** · **Fit ADE** · **Risiko Allrounder** · **Abhängigkeit** · **Vorschlag für Evaluator**

### 5.1 Menschlicher Scratchpad (Schnellnotiz)

| | |
| --- | --- |
| **Signal** | Stark auf X: Notizen während Agent läuft, ohne Task zu unterbrechen |
| **Fit ADE** | Mittel–hoch, **wenn** max. eine Fläche + „an fokussierten/benannten Agent senden“ + optional Memory-Spiegel |
| **Risiko Allrounder** | Hoch, sobald Ordner/Tags/Markdown-Wiki |
| **Abhängigkeit** | Gering; kann auf bestehendem Memory oder Session-Store sitzen |
| **Evaluator** | build dünn? park? never? — Grenzfall #1 |

**Minimal viable ADE-Form (falls je):** eine sticky note / pane im Workspace, keine Library.

### 5.2 Checkbare Progress-Liste pro Projekt

| | |
| --- | --- |
| **Signal** | Stark: Session-übergreifend done vs open; Agents sollen abhaken können |
| **Fit ADE** | Hoch, wenn es das **Progress-Object** ist (nicht persönliche Todos) |
| **Risiko Allrounder** | Mittel–hoch bei Due dates, Priorities, recurring |
| **Abhängigkeit** | Memory-Tools oder schmales Schema; Voice „was ist noch offen?“ |
| **Evaluator** | Oft näher am ADE-Kern als „Notizen“. Prüfen vs. nur `memory_*` + Doku-Konvention |

**Minimal viable ADE-Form:** `open[]` / `done[]` pro Projekt, human + agent write, UI = kurze Liste.

### 5.3 Leichtes Kanban / Spalten-View

| | |
| --- | --- |
| **Signal** | Stark in Produkten (Hermes, Nimbalyst) und Wishlists |
| **Fit ADE** | Mittel — gut als **View** über Agent-Status + Peer-Tasks |
| **Risiko Allrounder** | Sehr hoch, wenn eigenes Ticket-System + Workflow-Engine |
| **Abhängigkeit** | Arbeitsübersicht; **nicht** Heavy-Run-Revival |
| **Evaluator** | View vs. System trennen. „Spalten über Existierendem“ vs. „neues Board-Produkt“ |

**Warnung:** PaintADE hatte Board/Orchestrator-Pfade; peer-first war bewusste Korrektur. Kanban darf das nicht still rückgängig machen.

### 5.4 Memory-Browser-UI

| | |
| --- | --- |
| **Signal** | Shared brain / search / visible context |
| **Fit ADE** | Hoch — Memory existiert schon tool-first; UI macht es menschlich nutzbar |
| **Risiko Allrounder** | Mittel (Wiki-Creep) |
| **Abhängigkeit** | Bestehende memory_* |
| **Evaluator** | Oft besseres ROI als neues Todo-System: **sichtbar machen was schon da ist** |

### 5.5 Arbeitsübersicht → Mission Control

| | |
| --- | --- |
| **Signal** | Unified session dashboard = Marktstandard |
| **Fit ADE** | **Kern** |
| **Risiko Allrounder** | Niedrig, wenn read-focused und an bestehende States gebunden |
| **Abhängigkeit** | Schon vorhanden; UX/Prominenz |
| **Evaluator** | Eher **Polish/Promote** als neues Feature. Primärfläche statt Settings-Menü? |

### 5.6 Cost / Attribution Observability

| | |
| --- | --- |
| **Signal** | Mittel–hoch bei Power-Usern |
| **Fit ADE** | Mittel — hilfreich, nicht definitionsstiftend |
| **Risiko Allrounder** | Niedrig |
| **Abhängigkeit** | Provider liefern oft keine sauberen Token-Zahlen |
| **Evaluator** | park bis Gate C+? Grob „busy seit“ reicht oft |

### 5.7 Scheduling / Remote / Mobile

| | |
| --- | --- |
| **Signal** | Klar in Wishlists |
| **Fit ADE** | Anderes Produktprofil (always-on server + mobile client) |
| **Risiko** | Scope-Explosion, Support |
| **Evaluator** | **never for v1**; own product line later |

### 5.8 Computer-use / Desktop Operator

| | |
| --- | --- |
| **Signal** | Riesig im Markt, anderes Segment |
| **Fit ADE** | **Nein** — PaintADE = CLI-Workspace, nicht Operator |
| **Evaluator** | **never** im ADE-Kern (explizit abgrenzen in Messaging) |

---

## 6. Was wirklich wichtig erscheint (Research-Fazit, anfechtbar)

Sortiert nach **ADE-Definitionstreue**, nicht nach Hype:

### Wirklich wichtig (Kern-ADE — schon großteils da oder schärfen)

1. **Orientierung:** wer läuft, wer wartet, Fokus, Namen, Layout  
2. **Steuerung:** spawn, send, voice, safety, close with confirm  
3. **Peer-Vertrag:** ehrliche Zustellung, Inbox-Pull, keine Fake-Orchestration  
4. **Ergebnis sehen:** Preview / scoped result presentation
5. **Kontinuität light:** Memory + (optional) Progress-Object — **nicht** Wiki  

### Wahrscheinlich wichtig, aber dünn halten

6. **Scratchpad** — nur wenn „während Agent läuft“ + Handoff an Agent  
7. **Progress checklist** — nur projektbezogen, checkable by agents  
8. **Mission Control UX** — Arbeitsübersicht first-class, nicht Feature-Zoo  

### Markt will es, ADE braucht es oft nicht

9. Voll-Kanban / PM  
10. Notion-Notes  
11. Mobile/Remote schedule  
12. Company brain + SSO  
13. Cost APM  
14. Computer-use  

### Strategische Versuchung widerstehen

- Board/Heavy-Run als Default zurückbringen, nur weil „Kanban trendy“  
- Jede Produktivitätsmetapher in den Canvas ziehen  
- Scope bis der Lifetime-Preis unhaltbar wird  

---

## 7. Beziehung zu v1 Ship Bar

Aus `docs/v1-ship-bar.md`:

- Happy Path: spawn → peer → sehen → antworten; German voice optional  
- Gate A/B/C vor Feature-Tourism  
- Unsupervised multi-agent **nicht** Gate C  
- Support boundary: Mac-only, German-first, best-effort updates  

**Implikation für diese Research:**  
Selbst wenn Scratchpad/Progress „richtig“ sind, sind sie **nach** stabilem Happy Path und Closed Test — es sei denn, der Evaluator zeigt, dass der Happy Path **ohne** sichtbaren Arbeitsstand scheitert.

Frage an den Evaluator:

> Scheitert der Happy Path heute an fehlenden Notizen/Todos — oder an Reliability, Provider-Unterschieden, Voice-Kanten, Onboarding?

Wenn Reliability: **keine** Notes bauen.  
Wenn „ich verliere den Faden bei 4 Agents“: dann **Mission Control + dünne Progress**, nicht Allrounder.

---

## 8. Vergleichsanker (kurz)

| Produktklasse | Was sie betonen | PaintADE-Differenz |
| --- | --- | --- |
| Terminal multiplexer / Agent View | Session-Liste, Status | + Canvas, Voice, Peer, native Mac shell |
| Nimbalyst / Hermes-Kanban | Board + parallel sessions | PaintADE peer-first, multi-CLI, Voice |
| Eigent / Cowork desktops | Multi-agent workforce, browser/desktop control | PaintADE: **CLI-first**, nicht computer-use workforce |
| Notion AI / shared brain pitches | Docs, agents on company data | PaintADE: **local agent room**, not knowledge suite |
| Cloud sandboxes / Operator | Isolation + computer use | Anderes Segment; PaintADE ehrlich local login boundary |

---

## 9. Offene Fragen für den zweiten Agenten

1. Ist die ADE-Definition in §1 scharf genug, oder zu eng/zu weit?  
2. Reicht **Memory + Doku-Konvention** (z. B. `PROGRESS.md` im Projekt) statt nativer Todo-UI?  
3. Ist Scratchpad ein eigenes Objekt oder nur ein UI auf `memory_write`?  
4. Sollte „needs you“ aus Terminal-Heuristik + Peer-Inbox genügen, ohne Kanban?  
5. Welche **drei Never-Features** sollen in README/Marketing explizit stehen?  
6. Wenn nur **eine** Sache aus §5 gebaut werden dürfte nach Gate B: welche und warum?  
7. Wo kollidiert „dünnes Progress-Object“ mit dem geparkten Board-Code — Revival-Risiko?

---

## 10. Erwartetes Output des evaluierenden Agenten

Bitte am Ende liefern:

```text
## Verdict
- ADE definition: (confirm / rewrite)
- Line ADE vs allrounder: (confirm / rewrite)

## Per candidate (scratchpad, progress, kanban, memory UI, mission control, cost, remote, computer-use)
- decision: build-thin | park | never
- why (1–3 sentences)
- max scope if build-thin (bullet anti-features)

## Single next bet (if any)
- one sentence

## Explicit never-list for PaintADE v1–v1.x
- bullets
```

---

## 11. Quellen-Hinweis (nicht exhaustiv)

- PaintADE: `README.md`, `docs/current-state.md`, `docs/v1-ship-bar.md`, `AGENTS.md`  
- Markt/Web: Multi-agent desktop comparisons (Intent, Nimbalyst, Claude Agent View, VS Code multi-agent, Eigent/Cowork), computer-use isolation discussions, progress-file / session continuity patterns  
- X: Wishlists zu notes-while-agent-runs, task/kanban dashboards, shared company brain, collaboration objects, agent hub controls  

Details und Zitate leben in der Recherche-Session; dieses Dokument hält **Schlüsse und die Grenzfrage** fest, keine vollständige Linkliste.

---

## 12. Status dieser Datei

- **Keine** Implementierungsfreigabe.  
- **Keine** Änderung an `current-state.md` nötig, bis der Evaluator und der Owner entscheiden.  
- Bei Annahme dünner Features: zuerst Ship-Bar/Happy-Path prüfen, dann Design-Doc, dann Code — nicht umgekehrt.
