# BitLife — Design-Recherche und Übertragung auf PaintADE

| Field | Value |
| --- | --- |
| **Status** | Umgesetzte Design-Notiz — beschreibt, was aus der BitLife-Recherche in PaintADE gelandet ist und was bewusst nicht |
| **Date** | 2026-09-21 |
| **Anlass** | Review-Auftrag: „Sieht noch nicht hübsch aus — recherchiere BitLife, wie es funktioniert und wie sie das machen, und setze das weiter um." |
| **Canonical product truth** | [`docs/current-state.md`](./current-state.md) |

---

## 1. Wie BitLife funktioniert (Recherche-Kurzfassung)

BitLife ist eine Text-Life-Simulation: Ein einziger Lebenslauf wird als
chronologischer **Event-Log** erzählt. Jede Zeile trägt ein kleines
Kind-Icon (Schule, Herz, Job, Unfall), einen Alters-Stempel und einen
einzigen Satz — die Farbe des Icons trägt die Valenz, nicht der Text.
Entscheidungen kommen als **Decision Card**: eine Frage, Konsequenz im
Wortlaut, zwei bis vier klare Buttons. Der Charakter oben zeigt
permanent **Alter** und Kernzustände; alles andere bleibt flüchtig.
BitLife gewinnt seine Lesbarkeit nicht durch Dichte, sondern durch ein
strenges, wiederkehrendes Zeilenformat: Icon → Alter → Ereignis.

Drei Mechaniken übertragen sich 1:1 auf den Agent-Desktop:

1. **Event-Log mit Kind-Icons** — PaintADEs `CommandFeedbackEntry`-Strom
   ist bereits ein Lebenslauf pro Befehl (routing → delivered → working
   → completed). Er las bisher nur über die Zustandsfarbe.
2. **Age-Stamp** — BitLife zeigt „Age: N" permanent. PaintADEs Analogon
   ist die stabile Agent-ID: ihre Sitzungslebensdauer.
3. **Decision Card** — die Safety-Confirmation ist strukturell dieselbe
   Karte: eine Frage, Konsequenz im Wortlaut, Yes/No, TTL statt Timer.

## 2. Was umgesetzt wurde

- **Kind-Glyphs im Feedback-Streifen** (`FeedbackStrip.tsx`): Jede Zeile
  trägt jetzt ein monospaced Glyph vor dem Zustandswort — `▸` routing/
  starting, `→` queued/delivering/delivered, `…` working, `?`
  confirmation, `!` partial, `✕` failed, `–` cancelled/expired, `·`
  info, `✓` Abschluss. Der Verlauf scannt damit über Form, nicht nur
  über Farbe — dieselbe Lesbarkeitsregel wie BitLives Icon-Spalte,
  bewusst ohne Emoji (Terminal-Register bleibt gewahrt).
- **`age`-Stempel im Kartenkopf** (`GlassCard.tsx` + `App.tsx`): Am Ende
  des Metadatenlaufs steht `age 42s` / `age 7m` / `age 2h 15m` — das
  Sitzungsalter der stabilen Agent-ID. Ein Restart behält die ID und
  damit das Alter: derselbe „Charakter" läuft weiter, kein neues Leben.
  Projektwechsel (Karten nur versteckt) setzt es ebenfalls nicht zurück.
  Der Stempel tickt auf einer 15-s-Uhr und bleibt der leiseste Chip im
  Lauf — Metadaten, kein Status.
- **Decision Card** (bestehend): Die Safety-Confirmation war bereits
  BitLife-förmig — Frage mit Konsequenz, TTL-Balken, Yes/No. Kein
  Umbau nötig; die Notiz dokumentiert die Parität.

## 3. Was bewusst nicht übernommen wurde

- **Kein Emoji, keine Herzen, keine Währung.** BitLives buntes Register
  bricht das Terminal-Glas; die Glyphs bleiben im Monospace-Zeichenraum.
- **Keine Zufallsereignisse / Gamification.** BitLife unterhält durch
  Zufall; PaintADE-Agenten arbeiten. Kein Streak-, Level- oder
  Achievement-Layer auf Karten.
- **Kein persistenter Lebenslauf.** BitLife speichert das ganze Leben;
  Feedback-Einträge und der Age-Stamp bleiben session-only — die
  bestehende Privacy-/Retention-Regel (kein Task-Text, kein Verlauf auf
  Platte) hat Vorrang vor BitLives Gedächtnis-Metapher.
- **Keine Vitalbalken.** BitLives Glück/Gesundheit/Smarts-Balken hätten
  kein ehrliches Agent-Äquivalent; der vorhandene Statuslauf
  (`AGENT ·`/`TASK ·`) bleibt die einzige Zustandszeile.
