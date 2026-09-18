# PaintADE Multi-Agent Audit — Peer Bus, MCP, Voice and Inbox

> **Historische Momentaufnahme vom 2026-08-02.** Die Analyse bleibt als
> Begründung der Peer-first-Entscheidung erhalten. Damalige Selftest-Zahlen
> (z. B. 629) und offene Follow-ups sind Snapshot, kein Live-Stand. Für die
> heute gültige Implementierung und Bedienung
> [`docs/current-state.md`](./current-state.md)
> lesen.

| Field | Value |
| --- | --- |
| Date | 2026-08-02 |
| Scope | Peer communication, MCP facade, voice delivery, durable memory, live startup |
| Out of scope | `docs/gauntlet-loop-racing-game-prompt.md` and all Gauntlet artifacts |
| Build | `swift build -c debug` passed |
| Tests | `PaintADE --selftest`: 629 passed · `PaintADEMCP --selftest`: passed |
| Live proof | App running, Bridge schema migrated 11 → 12, Marshall read a real test message and a second inbox read returned empty |

## External comparison

The comparison used current primary documentation and open repositories:

- [A2A specification](https://github.com/a2aproject/A2A/blob/main/docs/specification.md): communication is a separate, structured task/message protocol; agents do not need access to each other’s internal memory or tools.
- [Microsoft Agent Framework A2A](https://learn.microsoft.com/en-us/agent-framework/journey/agent-to-agent): discovery, cross-boundary messaging, continuation tokens and event streams are separated from explicit workflows.
- [OpenAI Agents SDK](https://openai.github.io/openai-agents-python/agents/): peer handoffs are a runner capability; sessions carry conversational state, while the agent itself does not have to be appointed as a global orchestrator.
- [Letta shared memory blocks](https://docs.letta.com/guides/core-concepts/memory/memory-blocks): shared memory is an explicit, addressable surface that multiple agents can observe, not a giant prompt copied into every agent.
- [CrewAI agent delegation and memory](https://github.com/crewAIInc/crewAI/blob/main/docs/en/concepts/agents.mdx): delegation and memory are opt-in agent capabilities, not proof that every system needs a permanent lead.

The consistent design lesson is: MCP supplies tools/context; peer coordination needs a durable message/event surface; shared memory must be explicitly scoped and retrieved. A central app service may act as a transport and trust boundary, but it must not become a reasoning orchestrator.

## Findings and fixes

### P0 — Inbox read was replaying history

Before this audit, `peerInbox` loaded all messages for the target agent, marked queued rows delivered, then loaded the same unfiltered list again. The SQL query also used an ascending historical list. This caused old messages to be returned repeatedly and made large `limit` values look necessary.

Fix:

- added durable `peer_messages.inbox_read_at` (schema v12);
- agent inbox reads filter `inbox_read_at IS NULL`;
- each message is marked read exactly once when returned;
- FIFO order remains for unread work;
- default inbox size is 20 and the hard cap is 50;
- history is fetched by message id, not by replaying the mailbox.

### P0 — Wake-up was incorrectly treated as delivery

The PTY/control wake-up callback changed a queued message to `delivered` before the agent had called MCP/CLI. A wake-up failure also turned a retryable transport problem into a terminal failed message.

Fix:

- wake-up success no longer changes message state;
- wake-up failure leaves the message queued and retryable;
- `delivered` now means the agent actually read the inbox.

### P1 — MCP integer limits were silently ignored

The MCP schema declared `limit` as an integer, but the facade parsed it only as a string. A client sending JSON `{"limit": 1}` therefore fell back to the default.

Fix: MCP now validates and forwards numeric limits for inbox and memory calls.

### P1 — MCP pipe deadlock risk

The MCP facade waited for the CLI process to exit before draining stdout/stderr. A sufficiently large response could fill the OS pipe and block both processes.

Fix: both pipes are drained concurrently while the child runs; the existing bounded 30-second timeout remains in force.

### P2 — Client timeout was mislabeled as a batch size

The shell client’s `100` was 100 × 100 ms polling iterations, not 100 commands. It is now named/documented as a 30-second transport timeout with 300 polling iterations, aligned with the MCP facade.

## Live verification

1. Built and launched `/Users/lennox/Documents/PaintADE/PaintADE-mac/PaintADE.app`.
2. Confirmed a fresh app process and schema version 12.
3. Confirmed a live Marshall agent card and a connected `paintade-mcp` process.
4. Sent a reversible audit message through the user CLI to Marshall.
5. Marshall’s agent context pulled it through the authenticated `peer_inbox` path; the row received `inbox_read_at` and the original message reached `complete`.
6. A second authenticated `peer_inbox` call returned `Posteingang ist leer.` rather than replaying the old mailbox.

The remaining architecture boundary is intentional: PaintADE is the local transport, identity and persistence plane. It does not reason about task assignment on the peer path and does not require an elected agent.
