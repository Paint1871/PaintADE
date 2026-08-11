# C11 CLI and MCP live run

Date: 2026-08-11

The signed debug bundle ran with a fresh temporary support root and a single
isolated Grok peer. The normal PaintADE support root and workspace were not
used. Capability values and session secrets were kept out of this file.

## User CLI facade

The bundled `Tools/paintade` client was invoked against the live bridge as the
user authority:

- `agents --json` returned `ok: true` and one ready peer.
- `peer_inbox --limit 5 --json` returned `ok: true` and an empty inbox.
- `memory_read --scope shared --limit 5 --json` returned `ok: true` and an
  empty result.

## Agent MCP facade

The bundled `paintade-mcp` stdio server was launched with the isolated
provider-card capability and the live PaintADE session identity. The request
sequence used the negotiated `2026-07-28` protocol:

- `initialize` returned the PaintADE server info and peer-first instructions.
- `paintade_list_agents` returned the live ready peer and
  `structuredContent` with `ok: true`.
- `paintade_preview` forwarded exactly one `https://example.com/` URL and
  returned `Preview opened.` with a research-card identifier.
- `paintade_send` stored a harmless loopback peer message, and
  `paintade_inbox` consumed it with `deliveredAt` and `inboxReadAt`.
- `paintade_complete_message` moved that same message to `complete`.

The live run therefore covers authenticated user CLI access, agent-scoped MCP
access, durable peer delivery through the MCP facade, structured MCP results,
and preview forwarding. No account identifier, token, transcript, or user
workspace content was copied into the repository.
