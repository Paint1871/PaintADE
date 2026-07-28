# PaintADE Visual System

The interface is a calm canvas for work, not a collection of terminal skins.
Every visible surface follows these tokens from `Theme.swift`.

## Foundations

- **Spacing:** 4 / 8 / 12 / 16 / 24 points. Hairlines and glyph alignment may use sub-pixel values only where AppKit needs them.
- **Corners:** controls 8, dock 12, panels 14, cards 18 points.
- **Glass:** `card` for agent/browser cards, `dock` for the command bar, `panel` for progressive disclosure, `inset` for compact wells. The token owns both corner radius and transparency.
- **Color:** provider colors identify a card quietly; semantic state colors communicate work, attention, completion or failure. Decorative colors are not introduced ad hoc.

## Type hierarchy

- `agentName` — the human identity of a card.
- `role` — provider, project or explanatory context.
- `status` — concise semantic work state; never terminal diagnostics.
- `body` — readable task/result copy.
- `meta` and `section` — quiet supporting information.
- `terminal` — the only deliberately technical face; terminal contents retain their monospaced character.

## Motion

Motion has meaning only: appearance, focus, state change and attention. It honours Reduce Motion and must not be used as decoration.

## Surface rule

Normal work speaks through the Canvas, cards and Command Bar. Bridge/MCP implementation details belong in diagnostics or audit, never in normal task language.
