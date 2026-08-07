# PaintADE Hardening Audit — 2026-08-02

> **Historische Momentaufnahme vom 2026-08-02.** Dieses Audit dokumentiert den
> damaligen Prüfstand. Spätere Hardening-Arbeit (2026-08-06 deep-dive: CAS,
> Bridge-Lock, SafetyGate post-rewrite, Retention, XCTest/CI) ist in
> [`docs/current-state.md`](./current-state.md),
> [`docs/testing.md`](./testing.md) und
> [`docs/agent-workplan-deep-dive-2026-08-06.md`](./agent-workplan-deep-dive-2026-08-06.md)
> nachvollziehbar.

## Ergebnis

Der Peer-/MCP-Pfad ist nach dem Audit build- und laufzeitgeprüft. Es gibt keinen festen Orchestrator im Peer-Vertrag, keine große Rollen-Anleitung im MCP-Handshake und keinen Orchestrator-Button in der getesteten Oberfläche.

Der alte Gauntlet-Loop-Racing-Game-Prompt war ausdrücklich nicht Teil dieses Audits und wurde nicht verändert.

## Behobene Befunde

- Peer-Nachrichten besitzen jetzt eine explizite, idempotente Statusmaschine. `queued` wird ausschließlich durch den Inbox-Pull zu `delivered`; danach sind nur sinnvolle Übergänge bis `complete`/`failed` möglich. Terminale Nachrichten können nicht wieder geöffnet werden.
- Ein Agent darf eine Nachricht erst abschließen, nachdem er sie über `paintade_inbox` gelesen hat. Damit werden versehentliche oder fremde Statusänderungen nicht als erfolgreiche Zustellung ausgegeben.
- MCP-Eingaben haben harte Größen-, Enum- und Bereichsgrenzen. Ungültige Limits werden als Tool-Fehler zurückgegeben, statt still auf einen Default zurückzufallen.
- MCP-Tool-Ergebnisse enthalten neben dem Text weiterhin das stabile Bridge-Envelope als `structuredContent`. Clients müssen JSON nicht erst aus einem Textfeld extrahieren.
- Die MCP-Verhandlung unterstützt `2026-07-28` sowie Fallbacks auf `2025-11-25` und `2025-06-18`. Nicht implementierte MCP-Task-Capabilities werden nicht beworben.
- Bridge-Requests begrenzen Token, Command, Argumentanzahl, Schlüssel und Werte. Temporäre Atomic-Write-Dateien tragen zusätzlich eine UUID und kollidieren dadurch nicht bei parallelen Writes.
- Die SQLite-Datenbank verweigert nicht-reguläre Pfade und wird beim Öffnen auf `0600` gesetzt und verifiziert.

## Gegencheck mit anderen Agent-Protokollen

- MCP definiert den Handshake, Tool-Schemas und Tool-Ergebnisfehler; es ist kein eingebauter Reasoning-Orchestrator. Das passt zur Trennung in PaintADE: MCP/Bridge für Identität, Transport und Persistenz; Agenten entscheiden selbst, ob sie einen Peer einbeziehen.
- A2A trennt AgentCard, Message, Task und Artifact und beschreibt einen zustandsbehafteten, asynchronen Task-Lebenszyklus. PaintADE bildet für den aktuellen Peer-Pfad die wichtigen Teile mit Agent-Identität, durable Message, Inbox-Pull und terminalem Status ab, ohne einen Lead zu erzwingen.
- Der OpenAI Agents SDK beschreibt sowohl Manager/Agents-as-tools als auch dezentrale Handoffs und explizite Sessions. Daraus folgt für PaintADE: Peer-Kommunikation und Memory bleiben optional und werden nur bei Bedarf über Tools angefordert, statt in jeden Prompt injiziert zu werden.

Quellen:

- [MCP-Versionierung](https://modelcontextprotocol.io/docs/2026-07-28/learn/versioning)
- [MCP-Schema und Tool-Vertrag](https://modelcontextprotocol.io/specification/2025-11-25/schema)
- [MCP-Tasks und Lebenszyklus](https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/tasks)
- [A2A-Spezifikation](https://github.com/a2aproject/A2A/blob/main/docs/specification.md)
- [OpenAI Agents SDK: Agents](https://openai.github.io/openai-agents-python/agents/)
- [OpenAI Agents SDK: Sessions](https://openai.github.io/openai-agents-python/sessions/)

## Verifikation

- `swift build -c debug` — erfolgreich.
- `swift run PaintADE --selftest` — **631 passed, 0 failed**.
- `swift run PaintADEMCP --selftest` — Protokollverhandlung, Tool-Contract, Limits und Peer-Tools erfolgreich.
- `./build_app.sh debug` — Bundle assembliert, ad-hoc signiert, `Info.plist` gültig.
- Live `paintade agents --json` — Marshall ist `ready`.
- Live MCP `initialize` — Antwort mit `protocolVersion: 2026-07-28`.
- Live Peer-Ping — `queued → delivered → complete`; erneuter Versuch `complete → processing` wird als `conflict` abgewiesen.
- Live-Dateirechte — `session.json` und `sessions.db` sind `0600`.
- Computer-Use-Sichtprüfung — Marshall-Karte sichtbar, Voice-Menü vorhanden, kein Orchestrator-Button sichtbar.

## Verbleibende Grenzen

- MCP-Tool-Aufrufe laufen lokal synchron über die Bridge und haben ein 30-Sekunden-Limit. Der durable Peer-Lebenszyklus ist separat; MCP-Tasks werden derzeit nicht als Capability angeboten.
- Die Voice-Kette wurde auf UI-/Bridge-Ebene geprüft, aber kein echter Mikrofon-Transkriptionslauf automatisiert, weil dafür eine echte Audioquelle und Providerantwort nötig sind.
- Die Oberfläche wurde bewusst nicht kosmetisch verändert: Der geprüfte Zustand ist funktional klar und enthält den unerwünschten Orchestrator-Schalter bereits nicht.
