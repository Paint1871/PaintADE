# Local Agent Desktop Environment mit Voice Control

> **Aktueller Implementierungs-Hinweis (2026-08-06):** Dies ist die ursprüngliche
> Produkt-/Anforderungsskizze. Für den tatsächlich laufenden Stand zuerst
> [`docs/current-state.md`](docs/current-state.md) lesen. PaintADE ist aktuell
> eine native Swift/AppKit-Anwendung mit einem rollenneutralen Peer-Bus; der
> frühere Orchestrator-zentrierte Wortlaut unten ist keine Voraussetzung. Grok
> Realtime Voice ist implementiert, der Fusion-Voice-Pfad bleibt separat, und
> nur die explizite Board-Kompatibilität ist erhalten. Der frühere
> Claim-/Heavy-Run-Stack ist entfernt und nicht reaktivierbar. Hardening zu
> Inbox-CAS, Spawn-Rollback, SafetyGate post-rewrite, Bridge-Lock, Capabilities
> und Retention ist gelandet — siehe `docs/current-state.md` und
> `docs/testing.md`.

## Kurzbeschreibung

Eine lokale Desktop-App, die mehrere Cloud-LLM-CLI-Agenten wie Codex, Claude, Gemini, Grok oder OpenCode in eingebetteten Terminal-Fenstern verwaltet. Jeder Agent bekommt einen Namen, ein Projekt, eine Rolle und ein sichtbares Fenster. Die App kann per Voice gesteuert werden und gibt per Audio Feedback zurueck.

Die App selbst laeuft lokal auf dem eigenen Rechner. Die LLMs bleiben cloudbasiert und werden ueber ihre jeweiligen CLIs genutzt.

## Kernidee

Die App ist eine Voice-gesteuerte Agent-Zentrale.

Der Nutzer spricht mit einem lokalen Voice-Agenten. Dieser kann:

- Agenten starten
- Aufgaben an Agenten senden
- Fenster fokussieren
- Layouts aendern
- Status abfragen
- Desktop- und Projektbereiche wechseln
- Terminalausgaben grob zusammenfassen
- per Audio bestaetigen, was passiert ist

Die eigentliche Denk- und Coding-Arbeit machen weiterhin die CLI-Agenten.

## Beispiel-Workflow

Nutzer:

```text
Oeffne einen neuen Codex-Agent namens Chase im PaintADE-Projekt.
```

Voice-Agent:

```text
Okay, ich starte Chase im PaintADE-Projekt.
```

App:

- erstellt eine neue Terminal-Session
- startet `codex` im passenden Projektordner
- setzt den Session-Namen auf `Chase`
- zeigt das Fenster im aktuellen Desktop

Nutzer:

```text
Sag Chase, er soll die Voice-Control-Architektur planen.
```

Voice-Agent:

```text
Alles klar, ich gebe Chase die Aufgabe.
```

App schreibt in Chase' Terminal:

```text
Plane die Voice-Control-Architektur fuer die lokale ADE. Achte auf Intent-Erkennung, Audio-Feedback, Session-State und Sicherheit.
```

Voice-Agent:

```text
Chase hat die Aufgabe bekommen.
```

Nutzer:

```text
Was macht Chase gerade?
```

Voice-Agent:

```text
Chase plant gerade die Architektur. Die letzte sichtbare Ausgabe erwaehnt Intent-Erkennung, Session-State und Sicherheitsbestaetigungen.
```

## Hauptmodule

## 1. Desktop Shell

Verantwortlich fuer die App-Oberflaeche.

Funktionen:

- mehrere Agent-Fenster
- eingebettete Terminals
- Tabs oder Desktops
- Fokusmodus
- Split-Layouts
- Projektumschaltung
- Statusleiste
- Agent-Liste
- Command Palette

Moeglicher Stack:

- Tauri oder Electron
- React oder Svelte
- xterm.js
- SQLite fuer lokalen State

## 2. Terminal Runtime

Verwaltet echte CLI-Prozesse.

Funktionen:

- Agent-Prozess starten
- Terminal-Input senden
- Terminal-Output lesen
- Prozessstatus erkennen
- Logs speichern
- Session soweit moeglich wiederherstellen
- unterschiedliche CLI-Profile unterstuetzen

Beispiele:

```text
Codex Agent: codex
Claude Agent: claude
Gemini Agent: gemini
Grok Agent: grok
OpenCode Agent: opencode
```

Jede Session hat ungefaehr diesen State:

```json
{
  "id": "session_123",
  "name": "Chase",
  "provider": "codex",
  "workspace": "/Users/lennox/Documents/PaintADE",
  "status": "running",
  "lastTask": "Plane die Voice-Control-Architektur",
  "layout": "focused-left",
  "desktop": "PaintADE"
}
```

## 3. Voice Input

Verwandelt Sprache in Text.

Optionen:

- Parakeet lokal
- Whisper.cpp lokal
- optional spaeter Cloud-STT

Anforderungen:

- Push-to-talk am Anfang
- spaeter optional Wake Word
- deutsche und englische Sprache
- schnelle Zwischenresultate
- saubere Erkennung von Agent-Namen

Beispiel:

```text
Bring Chase in den Fokus
```

wird zu:

```text
Bring Chase in den Fokus
```

## 4. Intent Router

Der Intent Router entscheidet, was der Nutzer will.

Aus Sprache wird ein strukturierter Befehl:

```json
{
  "action": "focus_agent",
  "target": "Chase"
}
```

Oder:

```json
{
  "action": "send_task",
  "target": "Chase",
  "text": "Schreib einen Aufsatz ueber lokale Agent Desktop Environments."
}
```

Die App sollte nicht blind alles tippen. Sie sollte zuerst verstehen:

- Ist das ein UI-Befehl?
- Ist das ein Auftrag an einen Agent?
- Ist das eine Statusfrage?
- Ist das gefaehrlich?
- Muss der Nutzer bestaetigen?

## 5. Voice Feedback und Text-to-Speech

Die App redet zurueck.

Funktionen:

- Bestaetigung nach Aktionen
- Rueckfragen bei Unklarheit
- Warnung bei riskanten Aktionen
- Zusammenfassung von Agent-Status
- kurze Audio-Antworten statt langer Vortraege

Beispiele:

```text
Okay, Chase ist im Fokus.
Ich habe Marshall die Aufgabe gegeben.
Ich finde keinen Agent namens Sky. Meintest du Skye?
Das wuerde einen Shell-Befehl ausfuehren. Soll ich fortfahren?
Chase scheint fertig zu sein und wartet auf deine Antwort.
```

TTS-Optionen:

- System-TTS von macOS oder Windows
- Piper lokal
- Coqui lokal
- spaeter bessere Voice-Modelle

Fuer das MVP reicht System-TTS.

## 6. Layout Engine

Steuert die Fenster innerhalb der App.

Voice-Befehle:

```text
Chase gross machen
Marshall nach rechts
Zeig alle Agenten
Mach Chase links gross und Skye rechts klein
Wechsel zum Gemini-Desktop
Oeffne Projekt PaintADE
```

Layouts:

- Single Focus
- Two Column Split
- Main plus Side Stack
- Grid
- desktop-spezifisches Layout
- gespeicherte Presets

## 7. Agent Awareness Light

Am Anfang braucht es kein schweres Multi-Agent-System. Es reicht ein einfacher lokaler Agent-Index.

Die App weiss:

- welche Agenten existieren
- woran sie ungefaehr arbeiten
- welcher Output zuletzt kam
- welcher Agent in welchem Projekt laeuft
- ob ein Agent wartet, arbeitet oder fertig wirkt

Damit kann Voice sowas beantworten:

```text
Chase arbeitet an der Architektur. Marshall hatte zuletzt einen CLI-Fehler. Skye wartet auf Eingabe.
```

Das reicht fuer Version 1.

## 8. Command Examples

Agent starten:

```text
Oeffne einen neuen Codex namens Chase.
Starte Gemini als Research.
Mach einen Claude-Agent namens Editor im aktuellen Projekt.
```

Aufgaben senden:

```text
Sag Chase, er soll die Tests schreiben.
Gib Marshall die Aufgabe, den Fehler im Login zu suchen.
Schick das gleiche Briefing an Skye.
```

Fenster steuern:

```text
Bring Chase nach vorne.
Mach Marshall rechts klein.
Zeig alle laufenden Agents.
Fokus auf Orchestrator.
```

Status:

```text
Was macht Chase?
Wer ist fertig?
Welche Agents laufen?
Hat jemand einen Fehler?
```

Meta-Steuerung:

```text
Stoppe Chase.
Pausiere Voice.
Oeffne ein neues Desktop fuer Research.
Wechsel zurueck zum PaintADE Desktop.
```

## Sicherheitsmodell

Voice darf nicht ungefragt gefaehrliche Sachen tun.

Aktionen mit Bestaetigung:

- Dateien loeschen
- Git push
- Paketinstallationen
- Shell-Befehle ausserhalb von Agent-Terminals
- Credentials anzeigen
- mehrere Agenten gleichzeitig mit grossen Aufgaben starten
- Prozesse beenden

Beispiel:

Nutzer:

```text
Loesch den Build-Ordner.
```

Voice-Agent:

```text
Das loescht lokale Dateien. Soll ich das wirklich machen?
```

Erst nach:

```text
Ja, mach.
```

wird es ausgefuehrt.

## MVP-Version

Die erste brauchbare Version sollte koennen:

- Desktop-App oeffnen
- Codex-, Claude- und Gemini-Terminals starten
- Agenten benennen
- Agenten fokussieren
- Textaufgaben per Voice senden
- einfache Layouts steuern
- Audio-Bestaetigungen geben
- Session-State lokal speichern
- letzte Terminalausgaben anzeigen
- einfache Statusfragen beantworten

Nicht noetig fuer MVP:

- perfekte Multi-Agent-Orchestrierung
- autonomes Task-Splitting
- vollstaendiges Memory-System
- Wake Word
- lokale LLMs
- komplexe Rechteverwaltung

## Grobe Schwierigkeit

Fuer dieses Konzept mit Cloud-CLI-Agenten:

| Bereich | Schwierigkeit |
| --- | --- |
| App-Shell mit Terminals | mittel |
| Agent-Namen und Session-State | leicht bis mittel |
| Voice-to-text | mittel |
| Voice-Intent-Router | mittel bis schwer |
| TTS-Feedback | leicht bis mittel |
| Layout- und Fokus-Steuerung | mittel |
| Status aus Terminal ableiten | mittel bis schwer |
| Polierte Gesamt-ADE | schwer, aber realistisch |

Einschaetzung:

- Demo: 1 bis 2 Wochen
- Echtes MVP: 4 bis 8 Wochen
- Sehr gute taegliche Nutzung: 3 bis 6 Monate
- Richtig poliertes Produkt: 6 bis 12 Monate

## Empfohlene erste Version

Das erste Ziel sollte sein:

```text
Eine lokale App, in der man per Voice benannte CLI-Agenten starten, fokussieren und beauftragen kann, und die per Stimme bestaetigt, was sie getan hat.
```

Das ist der zentrale Produkt-Moment. Sobald das funktioniert, kann der Rest schrittweise ausgebaut werden: bessere Layouts, bessere Awareness, bessere Summaries, bessere Workspaces und spaeter komplexere Agent-Orchestrierung.
