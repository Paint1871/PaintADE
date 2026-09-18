# Orchestrator Runs — UI Model & Persistence Design

> **Historisches UI-/Persistenzmodell:** Dieses Canvas-Run-Modell beschreibt
> ausschließlich einen früheren Entwurfsstand. Der Claim-/Heavy-Run-/
> Orchestrator-Stack ist im aktuellen Main-Stand entfernt und nicht per
> Konfiguration reaktivierbar; übrig bleibt nur die explizite Board-
> Kompatibilität. Der normale PaintADE-Produktpfad ist Peer-first und
> rollenneutral; siehe [`docs/current-state.md`](./current-state.md).

Scope: the Canvas run/team view **as a data model**, the run panel that consumes
it, edges/badges between the native floating windows, run clustering compatible
with auto-arrange + world-frame persistence, and the **SQLite v6 schema** with a
gated migration and restart semantics. Status/lifecycle contracts, bridge verbs
and the orchestrator event loop are defined here only where the UI/persistence
consumes or enforces them; the orchestrator-loop design owns the wire surface.

Ground rule: the run view is an **orientation layer**, not a ticketing app.
Read-only rows, hard caps, three controls, glass like everything else.

---

## 1. New files / extended files

New (all under `PaintADE-mac/Sources/PaintADE/`):

| File | Content |
| --- | --- |
| `RunModel.swift` | `RunStatus`, `RunTransitions`, `Run`, `RunPlanEntry`, `RunLimits`, `RunSecuritySnapshot`, `RunSynthesis`, `RunSourceCitation`, `RunEvent` + `RunEventKind`, `RunDecision`, `RunCompletionGate`, `RunSecurityBadge` — all pure, headless-testable |
| `RunCenter.swift` | The run model owner (holds runs/events/decisions, persists through `SessionStore`, emits content-free audit + change events, restart rules) |
| `RunOverviewPanel.swift` | The glass run panel (sibling pattern of `ActivityOverviewPanel.swift`) |
| `CanvasEdges.swift` | `CanvasEdge`, `CanvasEdgeGeometry` (pure world→polyline clipping) and `RunClusterLayout` (pure cluster frames) |

Extended:

| File | Change |
| --- | --- |
| `SessionStore.swift` | v6 migration block; `runs`, `run_events`, `run_members`, `run_decisions`, `research_releases` CRUD; `task_activity`/`browser_cards` columns |
| `TaskActivity.swift` | `runID`, `planEntryID`, `depth` fields (all optional/defaulted → old rows stay valid) |
| `WindowManager.swift` | Owns `RunCenter`; task hooks emit run events; `runOverview()` snapshot; `canvasEdges()`; `clusterRun(_:)`; spawn-near-cluster; research-release metadata write; restart ordering |
| `AgentWindowController.swift` | Run badge segment in `setWindowTitle` (attributed string, like the existing `ORCHESTRATOR` segment) |
| `BrowserWindowController.swift` | `runID` + `· R<n>` in `titleText()` |
| `DesktopBackground.swift` | `edgesLayer` (sibling of `gridLayer`), `setCanvasEdges(_:)`, projection center |
| `AppDelegate.swift` | Panel wiring, menu items, `onActivityChanged` fan-out to run panel + edges |
| `ActivityOverviewPanel.swift` | Optional compact "AKTIVER RUN" row (provider closure, nil → no row) |
| `AppConfig.swift` | Five `run*` limit keys with defaults (hand-editable, like all keys) |
| `SelfTest.swift` | New sections (~40 checks, see §9) |

`WindowLayout`, `BridgeACL`, `BridgeServer`, `AuditLog` are **not** modified by
this scope.

---

## 2. The run data model (`RunModel.swift`)

### 2.1 Status + transitions

```swift
enum RunStatus: String, CaseIterable, Equatable {
    case planning    // orchestrator elected, decomposing; no delegation yet
    case running     // delegating / integrating
    case waiting     // parked on a user decision or a research release
    case paused      // user said pause — intent survives relaunch
    case blocked     // workers blocked or limit hit; needs orchestrator/user action
    case suspended   // survived a relaunch — the run record lives, its PTYs do not
    case completed   // gate passed (see §6), synthesis recorded
    case failed      // gave up (orchestrator or user, with reason)
    case cancelled   // user/orchestrator stopped it
}
```

`RunTransitions.allows(from:to:)` mirrors the style of `TaskTransitions` — one
pure choke point, pinned by tests:

| from | allowed to |
| --- | --- |
| planning | running, cancelled, failed, suspended |
| running | waiting, paused, blocked, completed, failed, cancelled, suspended |
| waiting | running, paused, blocked, cancelled, failed, suspended |
| paused | running (resume), cancelled, failed |
| blocked | running, paused, cancelled, failed, suspended |
| suspended | running (resume + recovery briefing), cancelled, failed |
| completed / failed / cancelled | — (terminal) |

Two restart-relevant decisions, stated plainly:

- **`paused` survives relaunch unchanged.** It is an explicit user intent; a
  crash must not "unpause" a run. Its open tasks still become `interrupted`
  (existing `WindowManager.init` sweep), and the recovery briefing on resume
  names them.
- **Everything else non-terminal becomes `suspended`.** Not `waiting` (nothing
  is pending from the user), not `failed` (nothing failed) — the PTYs died, the
  record did not. The panel renders `suspended` as „Run unterbrochen —
  Neustart" with resume/cancel controls.

### 2.2 Core structs

```swift
struct Run: Equatable {
    let id: String                       // UUID, addressed like task ids (≥8-char unique prefix ok)
    var goal: String                     // user-given; UI content, not audit content
    var status: RunStatus
    var orchestratorAgentID: String?     // stable windows.id of the elected card
    var orchestratorName: String?
    var plan: [RunPlanEntry]             // orchestrator-authored, app-validated shape
    var limits: RunLimits                // snapshot at start (hard caps, §7)
    var security: RunSecuritySnapshot    // snapshot at start (badge, §8)
    var synthesis: RunSynthesis?         // gate-enforced, see §6
    var failReason: String?
    let createdAt: Date
    var startedAt: Date?                 // planning → running
    var endedAt: Date?                   // any terminal state
    var updatedAt: Date

    var isTerminal: Bool { … }           // completed/failed/cancelled
    var displayIndex: Int                // set by RunCenter: 1-based over all runs → "R3"
}

struct RunPlanEntry: Equatable, Codable {
    let id: String                       // orchestrator-chosen, run-unique ("p1"…"pN")
    var title: String                    // ≤ 120 chars, enforced at ingest
    var dependsOn: [String]              // plan entry ids; cycles rejected at ingest
    var taskID: String?                  // linked TaskActivity once delegated
    var required: Bool                   // gate-relevant (default true)
}

struct RunLimits: Equatable, Codable {
    var maxWorkers = 4                   // distinct worker cards in this run
    var maxParallel = 3                  // non-terminal run tasks at once
    var maxRetriesPerTask = 2
    var maxRuntimeMinutes = 60           // startedAt → now
    var maxDelegationDepth = 2           // orchestrator=0, its workers=1, their sub-workers=2
}

struct RunSecuritySnapshot: Equatable, Codable {
    var confirmMode: String              // AppConfig.confirmMode at run start
    var agentPermissionMode: String      // AppConfig.agentPermissionMode at run start
    var capturedAt: Date
}

struct RunSynthesis: Equatable, Codable {
    var text: String                     // the actual synthesis (≤ 12 000 chars)
    var facts: [String]
    var assumptions: [String]
    var openPoints: [String]
    var sources: [RunSourceCitation]     // must cite released research (§6)
    var completedAt: Date
}

struct RunSourceCitation: Equatable, Codable {
    let releaseID: String                // FK → research_releases.id (validated)
    let pageTitle: String
    let url: String
    let releasedAt: Date
    let targetAgentName: String?
}

struct RunEvent: Equatable {
    var seq: Int?                        // assigned by SQLite (AUTOINCREMENT)
    let runID: String
    let kind: RunEventKind
    let actor: String                    // "user" | agent name | "app"
    let taskID: String?
    let agentID: String?
    let researchID: String?
    let detail: String                   // content-free code, ≤ 64 chars, no newlines
    let createdAt: Date
}

enum RunEventKind: String, CaseIterable, Codable {
    case runStarted, runPlanning, runRunning, runWaiting, runPaused, runResumed
    case runBlocked, runSuspended, runCompleted, runFailed, runCancelled
    case planUpdated
    case taskCreated, taskAck, taskDone, taskBlocked, taskFailed
    case taskRetry, taskCancelled, taskInterrupted
    case researchReleased
    case decisionRaised, decisionAnswered
    case synthesisReady
    case limitHit
}

struct RunDecision: Equatable {
    let id: String
    let runID: String
    let question: String                 // ≤ 600 chars
    var answer: String?                  // ≤ 2 000 chars
    let raisedBy: String                 // agent name (resolved, never free text)
    let relatedTaskID: String?
    let raisedAt: Date
    var answeredAt: Date?
}
```

Content rules (pinned by tests, mirroring the audit discipline):

- `run_events.detail` carries **codes only**: `retry:2`, `limit:retries`,
  `decision:<id>`, `relaunch`, `gate:missing-synthesis`. `RunCenter.recordEvent`
  rejects detail > 64 chars or containing a newline. Task text, results, goal
  and synthesis never enter events.
- `runs`/`run_decisions` DO carry goal/question/synthesis text — that is local
  UI state in the same class as `task_activity.text` (owner-only directory,
  never transmitted, never in `audit.jsonl`).

### 2.3 The panel-facing snapshot (`RunOverview`)

Built pure by `WindowManager.runOverview()` from `RunCenter` + `taskActivities`
+ `agentRegistry` + `browserWindows` — the same pattern as today's
`activityOverview() -> WorkspaceActivityOverview`. The panel never touches
SQLite or live controllers.

```swift
struct RunOverview: Equatable {
    struct PlanEntryView: Equatable {
        let id: String
        let title: String
        let dependsOn: [String]
        let state: PlanEntryState        // .open .active .done .blocked .failed .stalled
        let agentName: String?           // via linked task's target
        let linkedTaskID: String?
    }
    struct TaskRow: Equatable {
        let id: String
        let display: String              // result ?? text, truncated 56
        let route: String                // "Lead → Chase" + " · Retry N"
        let state: TaskActivityState
        let stateTitle: String
        let updatedAt: Date
        let planEntryID: String?
        let targetAgentName: String
    }
    struct ReportRow: Equatable {        // newest done/failed results
        let agentName: String
        let at: Date
        let excerpt: String              // 80 chars of task.result
        let ok: Bool
    }
    struct DecisionRow: Equatable {
        let id: String
        let question: String             // truncated 90
        let raisedBy: String
        let raisedAt: Date
        let answered: Bool
    }
    struct ResearchRow: Equatable {
        let id: String
        let title: String
        let host: String
        let releasedCount: Int
    }
    struct SynthesisView: Equatable {
        let head: String                 // first 3 lines of text
        let counts: (facts: Int, assumptions: Int, open: Int)
        let sourceCount: Int
    }

    let id: String
    let displayIndex: Int                // → "R3"
    let goal: String
    let status: RunStatus
    let statusTitle: String              // German, e.g. "Unterbrochen (Neustart)"
    let elapsed: TimeInterval?
    let orchestratorName: String?
    let progress: (done: Int, total: Int, blocked: Int)
    let plan: [PlanEntryView]            // dependency-sorted; cycle-safe order
    let tasks: [TaskRow]                 // newest first, cap 8
    let lastReports: [ReportRow]         // cap 3
    let decisions: [DecisionRow]         // open first, cap 3
    let research: [ResearchRow]          // run-linked browser cards, cap 3
    let synthesis: SynthesisView?
    let limits: RunLimits
    let security: (line: String, tone: SecurityTone, drifted: Bool)   // §8
    let controls: Set<RunControlAction>  // which of pause/resume/cancel are legal now
}

enum RunControlAction: Equatable { case pause, resume, cancel }
```

Plan-entry state derivation (pure, tested):

- no `taskID` → `.open` (grey)
- linked task `assigned|acknowledged` → `.active` (cyan)
- `done` → `.done` (mint), `blocked` → `.blocked` (amber), `failed` → `.failed`
  (red), `cancelled|interrupted` → `.stalled` (dim)

Colors are the existing `Accent` set — no new palette.

### 2.4 `RunCenter` — ownership and change flow

```swift
final class RunCenter {
    private let store: SessionStore
    private(set) var runs: [Run]             // newest first
    private(set) var recentEvents: [RunEvent] // in-memory tail, cap 200 (file/DB is truth)
    var auditEvent: ((AuditEvent) -> Void)?
    var onChanged: (() -> Void)?

    // lifecycle (each runs RunTransitions, persists, appends the run event,
    // audits content-free, fires onChanged)
    func startRun(goal: String, orchestrator: AgentRecord, limits: RunLimits,
                  security: RunSecuritySnapshot) throws -> Run   // refuses while another run is active
    func setStatus(_ status: RunStatus, runID: String, actor: String, detail: String)
    func updatePlan(_ entries: [RunPlanEntry], runID: String)     // validates ids/lengths/cycles
    func attach(taskID: String, planEntryID: String, runID: String)
    func recordDecision(...) / answerDecision(...)
    func submitSynthesis(_ synthesis: RunSynthesis, runID: String) throws // runs §6 gate
    func recordEvent(_ kind: RunEventKind, runID: String, actor: String,
                     taskID: String? = nil, agentID: String? = nil,
                     researchID: String? = nil, detail: String = "")
    func applyRelaunch()                     // §5
    // reads
    func activeRun() -> Run?
    func events(runID: String, sinceSeq: Int?, limit: Int) -> [RunEvent]
}
```

**One active run at a time** (any non-terminal status). `startRun` while one is
active returns a conflict — this is the app-side guard against overlapping team
views and competing limit counters. Finished runs stay in history; the panel
shows the active run only, plus a one-line „Zuletzt: R2 erledigt" footer.

`WindowManager` integration points (exact hooks):

- `deliverTask(...)` — the attribution happens BEFORE the existing
  `taskActivities.insert`/`saveTaskActivities` (so the first save already
  carries it): if an active run exists and `sourceAgentID` equals its
  orchestrator id or is in `run_members`, set `activity.runID`; `depth` =
  source task's depth + 1 for sub-delegation, 1 for orchestrator-originated
  deliveries (bridge `.task` handler passes the caller's open task depth
  through; missing source → 1). AFTER the save: `runCenter.recordEvent(.taskCreated, …)`.
- `transitionTask(...)` — inside the single choke point, after the existing
  audit event: map `newState` → `RunEventKind` (`ack→taskAck`, `done→taskDone`,
  …) and record when the task has a `runID`. This is automatic and cannot be
  skipped by any caller — the event trail is a byproduct of the transition
  table, not a second code path.
- `interruptOpenTasks(of:)` and the relaunch sweep — record `taskInterrupted`
  per affected run task.
- `releaseResearch(...)` — after the existing audit event:
  `store.recordResearchRelease(...)` (metadata only) +
  `runCenter.recordEvent(.researchReleased, researchID:, taskID:, agentID:)`.

---

## 3. Run panel (`RunOverviewPanel.swift`)

A sibling of `ActivityOverviewPanel`, not an extension of it — the
Arbeitsübersicht stays the small orientation layer it documents itself as.
Identical chrome contract: borderless `NSPanel`, `.floating`,
`[.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]`,
`Theme.makeGlass(cornerRadius: 12, tintAlpha: Theme.glassAlphaPopup)`, rebuild
on show + `refreshIfVisible()`, outside-click dismissal.

Geometry: width **500**, max height **600**, anchored **top-left** of the
workspace screen's `visibleFrame` (`x = minX + 24`, `y = maxY - h - 72`) — the
Arbeitsübersicht owns top-right; the two never overlap.

Sections, top to bottom, all from `RunOverview`, all read-only except the three
header controls:

1. **Header** — `R3  ·  RUN` left (mono 13 semibold), goal truncated 64, status
   chip colored by status (planning/waiting amber-dim, running cyan, paused/
   suspended dim, blocked amber, completed mint, failed/cancelled red), elapsed
   `12:34` right. Controls: two 20pt bordered glyph buttons — pause/resume
   (`pause.fill`/`play.fill`, toggling) and cancel (`xmark`) — shown per
   `overview.controls`; cancel routes through the same confirmation policy as
   closing an agent (`config.bypassesConfirmations` ? direct : `NSAlert`
   „Run abbrechen? Offene Aufgaben werden nicht mehr ausgeführt.").
2. **Security line** — mono 9, e.g. `APP: BESTÄTIGUNGEN · CLI: NORMAL` dim;
   `APP-YOLO · CLI-YOLO` red (`Accent.red`); suffix `· GEÄNDERT SEIT START`
   amber when the live config drifted from the snapshot (§8).
3. **PLAN** — `sectionLabel("PLAN")`; one 24pt row per entry (cap 10, overflow
   `+ N weitere`): state dot (6pt, §2.3 colors) + title truncated 44 + dim
   dependency hint `↳ p1` when `dependsOn` non-empty (dependency *arrows* live
   on the canvas, §4 — the panel stays textual); click focuses the linked
   task's agent card (`onFocusAgent`), dimmed when unlinked.
4. **AUFGABEN** — reuse the exact `compactRow(title:subtitle:trailing:color:symbol:)`
   look from `ActivityOverviewPanel` (36pt rows, same fonts/alphas); newest
   first, cap 8; click → focus target agent.
5. **LETZTE BERICHTE** — cap 3, 2-line rows: agent name + `HH:mm` and an 80-char
   result excerpt; mint/red check symbol. This is the "last reports" surface;
   content is local UI (same class as the overview's task detail today).
6. **OFFENE ENTSCHEIDUNGEN** — cap 3, amber `questionmark.circle` rows; answered
   ones drop off. Answering happens through bar/voice/CLI (orchestrator-loop
   design) — the panel only shows what is open; row tooltip carries the full
   question, click focuses the orchestrator card.
7. **RECHERCHE** — run-linked browser cards (cap 3): title 44, host, trailing
   `Freigegeben N×` mint or `Browser` cyan; click → `onFocusBrowser(id)` (new
   callback; `WindowManager.focus` gains a browser path by stable research id).
8. **SYNTHESIS** — only when present: `checkmark.seal` mint + first 3 lines
   truncated + `5 Fakten · 2 Annahmen · 1 offen · 3 Quellen`; click expands a
   second rebuild with the full lists (one toggle, no scroll machinery).
9. **Footer** — limits compact: `4 Worker · 3 parallel · 2 Retries · 60 min`
   dim + progress `5/9 erledigt · 1 blockiert` right; a limit currently hit
   renders its token amber.

Empty state (no active run): single dim line `Kein aktiver Run.` + one hint
line `Start via bar/voice: „Run: <ziel>"` — no button, no form. Starting a run
is a bar/voice/orchestrator action (orchestrator-loop design); the panel never
takes a goal input. That is the line this design does not cross.

Wiring in `AppDelegate` (mirrors the existing overview wiring 1:1):

```swift
private lazy var runOverview = RunOverviewPanel()
runOverview.screenProvider = workspaceScreen
runOverview.runProvider = { [weak self] in self?.windowManager.runOverview() }
runOverview.onFocusAgent = { [weak self] in _ = self?.windowManager.focus(name: $0) }
runOverview.onFocusBrowser = { [weak self] in self?.windowManager.focusBrowser(id: $0) }
runOverview.onControl = { [weak self] action in self?.windowManager.applyRunControl(action) }
// existing hook, extended (fan-out):
windowManager.onActivityChanged = { [weak self] in
    self?.activityOverview.refreshIfVisible()
    self?.runOverview.refreshIfVisible()
    self?.backgroundView?.setCanvasEdges(self?.windowManager.canvasEdges() ?? [])
}
```

Entry points, exactly where the Arbeitsübersicht lives today: a
`Run-Übersicht anzeigen` item in the command bar's settings menu, directly
under the existing `Arbeitsübersicht anzeigen` item (same `list.bullet.rectangle`
symbol, same `onOpenRunOverview` closure pattern as `onOpenActivityOverview`,
`CommandBarController.swift:717`); a `Fenster ▸ Run-Übersicht` menu item
(`AppDelegate.installMenu`); and the AKTIVER-RUN row inside the
Arbeitsübersicht itself. No new bar chrome — the bar stays the 600×34 capsule.

`ActivityOverviewPanel` addition (minimal): a new optional closure
`var runProvider: (() -> RunOverview?)?` and `var onOpenRunPanel: (() -> Void)?`;
when a non-terminal run exists, one 36pt row right under the header:
`R3 · goal… · 5/9 · läuft`, cyan pulse dot while running. nil provider → the
panel is byte-identical to today (regression-safe).

---

## 4. Canvas edges + badges

### 4.1 Edges: a background layer, like the grid

Cards are native `NSWindow`s floating above `DesktopBackgroundWindow`, so the
only surface that can draw connection lines without adding another window (and
its hit-test/Spaces/ordering risk in the full-screen Space) is the background
view — exactly where `gridLayer` already lives. Lines therefore render
**under** the cards. This is the desired subtle look: an edge is only visible
in the gap between two cards, and endpoints are clipped to the card frames so
nothing pokes under a window.

`DesktopBackground.swift` additions:

```swift
private let edgesLayer = CAShapeLayer()      // added AFTER gridLayer (above grid, below cards)
edgesLayer.fillColor = nil
edgesLayer.lineWidth = 1
// state tints, all quiet: active white α0.14, blocked Accent.amber α0.20,
// done Accent.mint α0.12, research Accent.cyan α0.16 dashed [3,3]
private var worldEdges: [CanvasEdge] = []
private var projectionCenter: NSPoint = .zero

func setCanvasEdges(_ edges: [CanvasEdge])            // world-space; re-projects
func setProjectionCenter(_ center: NSPoint)           // = visibleFrame center
```

Projection uses the *same* `CanvasTransform` math as `WindowManager` —
`CanvasTransform(viewport: canvasViewport, center: projectionCenter).project(...)`,
where `projectionCenter` MUST equal the `visibleFrame` center WindowManager
used when it unprojected the card frames (otherwise edges drift from cards).
`AppDelegate` passes it wherever it already passes the viewport:
`setCanvasViewport(_:center:)` (new second parameter, defaulted `nil` so the
two existing call sites at `AppDelegate.swift:43`/`:51` compile unchanged),
computed from `workspaceScreen()?.visibleFrame`, and re-passed from
`backgroundNeedsRebake` (already observes resize/screen-change notifications).
During pan/zoom the background re-projects the cached world edges locally in
`updateEdgesLayer()` — no round-trip to `WindowManager`, identical to how the
grid follows the camera today. Window moves/resize go through the existing
`onFrameChanged → scheduleSave` debounce (0.4 s), which additionally calls
`onCanvasEdgesChanged` → `setCanvasEdges(windowManager.canvasEdges())`.

`CanvasEdges.swift` (pure):

```swift
struct CanvasEdge: Equatable {
    enum State { case active, blocked, done, research }
    let fromWorld: NSRect       // source card world frame
    let toWorld: NSRect         // target card world frame
    let state: State
}

enum CanvasEdgeGeometry {
    /// Center-to-center line clipped to both frame boundaries; nil when the
    /// frames overlap or either is degenerate (nothing to show in the gap).
    static func segment(_ edge: CanvasEdge) -> (NSPoint, NSPoint)?
    /// Runs a hard cap (24): most-recent task edges first, research last.
    static func capped(_ edges: [CanvasEdge], at max: Int = 24) -> [CanvasEdge]
}
```

`WindowManager.canvasEdges()` derives edges from run membership, never from
terminal content:

- for each non-terminal run task whose source AND target cards are open members:
  edge orchestrator/source-card → target-card, state from the task state
  (`blocked → .blocked`, else `.active`); recently completed (last 3 done) get
  a fading `.done` edge so integration is visible briefly;
- for each run-linked browser card with `releasedCount > 0`: `.research` edge
  browser → release target card (from `research_releases.target_agent_id`).

Endpoint dots: a 4pt circle at the target end, same color α0.35 — enough to
read direction at overview zoom. No labels on edges (the panel carries text).

### 4.2 Badges in the title bars

Cards carry identity in the title already (`name · provider · YOLO · ORCHESTRATOR`).
The run badge is one more attributed segment — no new view, no new layout:

```swift
// AgentWindowController
private(set) var runBadge: RunBadge?
struct RunBadge: Equatable { let label: String; let openTasks: Int; let tone: Tone
                             enum Tone { case active, blocked, done } }
func setRunBadge(_ badge: RunBadge?)   // stores + calls setWindowTitle(missingCLI:)
```

`setWindowTitle` appends `  ·  R3⟡2` (label + open-run-task count; the `⟡`
stands in for a small SF symbol attachment, `diamond` 7pt) tinted cyan/amber/
mint per tone; at `displayedCanvasScale < 0.5` only `R3` (the count drops first,
mirroring how the title already degrades at overview zoom). `BrowserWindowController`
gains `var runID: String?` and appends `· R3` in `titleText()` when set —
consistent with its existing `· FREIGEGEBEN` treatment.

`WindowManager.updateRunBadges()` runs after every run/task/membership change
(folded into the existing `onActivityChanged` call sites): each member
controller gets its badge from the run's tasks targeting that agent; non-members
get `nil` (badge removed). Closing a card already revokes its capability and
interrupts its tasks — the badge dies with the controller, nothing to clean up.

---

## 5. Run clustering + restart semantics

### 5.1 Clustering (compatible with auto-arrange + world frames)

Cluster geometry is a **pure function**, tested headless like `WindowLayout`:

```swift
// CanvasEdges.swift
struct RunClusterFrames: Equatable {
    let orchestrator: NSRect
    let workers: [NSRect]
    let research: [NSRect]
}
enum RunClusterLayout {
    /// Orchestrator: tall card left. Workers: 2-column grid right of it.
    /// Research: a row beneath the workers. All frames in the SAME coordinate
    /// space as the caller's `origin`; gaps 24pt; nothing overlaps (pinned).
    static func frames(orchestratorSize: NSSize, workerSizes: [NSSize],
                       researchSizes: [NSSize], origin: NSPoint) -> RunClusterFrames
}
```

`WindowManager.clusterRun(_ runID:, animated: Bool = true)`:

1. Collect member controllers (run_members ∩ open windows) + run-linked browser
   cards; use their CURRENT world sizes (respect what the user resized).
2. Origin = current cluster centroid if the members already sit together, else
   the visible-canvas-center world point (`spawnCanvasFrame` math, unprojected).
3. Compute `RunClusterFrames`, write into `agentWorldFrames`/`browserWorldFrames`,
   `applyWorldFrames(animated: true)`, `saveNow()`. **The camera never moves** —
   the same invariant `arrangeWindows()` already holds.

When it runs:

- **Explicitly**: `Fenster ▸ Run gruppieren` + a `rectangle.3.group` control in
  the run panel header. Always available, like the existing arrange command.
- **On run start**: automatically only when `autoArrangeMode == .automatic`
  (the opt-in reflow policy). `manual`/`newCards` users keep their arrangement;
  clustering is never forced on them.
- **Spawn placement**: while a run is active, `spawnAgent` for a run member
  passes the cluster centroid to `spawnCanvasFrame(size:index:near:)` (new
  optional `near:` parameter, default nil = today's behavior), so new workers
  land beside the team instead of screen-center.
- **Automatic reflow with an active run**: `arrangeWindows()` (open/close
  events in automatic mode) lays out the run subset with `RunClusterLayout` and
  remaining cards with `WindowLayout.frames` in the leftover slots — grouping
  without a second mode. No active run → byte-identical to today.

Persistence: **nothing new for geometry.** World frames already persist per
card (`windows.world_*`, `browser_cards.world_*`); membership persists in
`run_members`; the cluster is re-derivable on demand. A relaunch restores
frames exactly as saved; the panel's „Gruppieren" is one click if the user
wants the team reassembled.

### 5.2 Restart: what survives, what dies

A relaunch kills every PTY; cards are restored as new PTYs with the **same
stable agent ids** (`windows.id`). The run record survives. Ordering in
`WindowManager.init` (after the existing store loads):

1. **Existing sweep runs first**: assigned/acknowledged tasks → `interrupted`
   (unchanged code) — so the suspended run sees the true task state.
2. `runCenter = RunCenter(store:)` loads runs/events/decisions/releases.
3. `runCenter.applyRelaunch()`: every run with status ∈ {planning, running,
   waiting, blocked} → `suspended` (+ `runSuspended` event, actor `app`, detail
   `relaunch`). `paused` stays `paused`. Terminal stays terminal. Persist.
4. Later, `restoreOrCreateDefaults()` restores the windows (existing code) and
   fires the orchestrator briefing once the registry is complete (existing
   pattern). The **recovery briefing** for a suspended run hooks the SAME
   "after full restore" seam: if the active run is `suspended` and its
   orchestrator card restored, the app types ONE recovery block into the
   orchestrator card — run id + goal, the current plan, the task list with
   `interrupted` markers, the exact event-trail pointer (`paintade run events
   <id>`, verb owned by the orchestrator-loop design), and the completion-gate
   reminder. It goes through `sendInput` and therefore through
   `ProviderLaunchReadiness` — nothing is typed into a CLI that has not
   produced output (the Phase-D login/awaiting-input states gate it too).
5. Resume itself is user-driven (panel control / bar / voice): `suspended →
   running` is refused while the orchestrator card is absent — the user then
   either cancels the run or elects a new orchestrator, which rebinds
   `runs.orchestrator_agent_id` (the only run field a re-election mutates).

States this implies, summarized:

| before relaunch | after relaunch | open tasks | user action |
| --- | --- | --- | --- |
| planning/running/waiting/blocked | **suspended** | interrupted | resume (re-briefs) or cancel |
| paused | **paused** | interrupted | resume continues paused intent |
| completed/failed/cancelled | unchanged | unchanged | none |

A suspended run can never silently self-resume: no timer, no auto-typing. The
app waited for the user before; it waits after.

---

## 6. Completion gate (app-enforced, anti-fake-success)

The orchestrator saying "done" in its terminal means nothing to the run state.
`completed` is only reachable through `RunCenter.submitSynthesis` /
`completeRun`, which run this pure gate first (`RunModel.swift`, tested):

```swift
enum RunCompletionVerdict: Equatable {
    case ready
    case missingTasks([String])      // required plan entries without done task
    case blockedOrFailed([String])   // run tasks still blocked/failed/assigned/acked
    case missingSynthesis
    case weakSynthesis               // empty facts, or sources missing although
                                     // research_releases exist for this run
    case badCitations([String])      // cited releaseID not in research_releases
}

enum RunCompletionGate {
    static func evaluate(run: Run,
                         tasks: [TaskActivity],
                         releaseIDs: Set<String>) -> RunCompletionVerdict
}
```

Rules, exactly:

1. Every plan entry with `required == true` has a `taskID`, and that task is
   `.done`. (Optional entries don't block.)
2. No run task is in `assigned|acknowledged|blocked|failed` — everything the
   run created is in a terminal state (`done|cancelled|interrupted` count as
   "not pending" only when no required entry depends on them; interrupted
   required work blocks completion — a restart cannot launder success).
3. `run.synthesis != nil`, `text` non-empty, `facts` non-empty.
4. If ≥ 1 row in `research_releases` references this run, `synthesis.sources`
   is non-empty and every citation's `releaseID` exists in that set —
   citations are checkable against real releases, not invented.

On `.ready`: status `completed`, `endedAt = now`, `synthesisReady` +
`runCompleted` events, audit `run.completed` (content-free). On anything else
the transition is refused and returned to the caller (bridge error
`conflict` with the verdict code in the message; panel shows the verdict as the
footer state line, e.g. „2 Aufgaben offen · Synthese fehlt"). `failed` likewise
requires a reason string (stored in `runs.failReason`, surfaced in the panel) —
no silent failure, no silent success.

---

## 7. Limits — config keys, columns, enforcement points

Config (`AppConfig`, hand-editable like all keys; defaults chosen conservative):

| key | default | hard cap (clamped at load) | meaning |
| --- | --- | --- | --- |
| `runMaxWorkers` | 4 | 8 | distinct worker cards per run |
| `runMaxParallel` | 3 | = maxWorkers | non-terminal run tasks at once |
| `runMaxRetries` | 2 | 5 | per task (on top of existing `retry_count`) |
| `runMaxRuntimeMinutes` | 60 | 480 | startedAt → now |
| `runMaxDepth` | 2 | 3 | delegation depth |

Snapshotted into `runs.limits_json` at `startRun` — a config edit affects new
runs only, exactly like `agentPermissionMode` affects new cards only.

Enforcement points (pure helpers here; the orchestrator-loop design wires them):

- `RunLimits.workerLimitHit(members:)`, `.parallelLimitHit(openTasks:)`,
  `.retryLimitHit(task:)`, `.runtimeExceeded(now:)`, `.depthLimitHit(depth:)`
  — all pure over counts; the loop calls them before delegating/retrying and
  records `.limitHit` events (detail `limit:workers` etc.).
- `task_activity.depth` (new column) makes depth enforceable server-side in the
  bridge `task` handler regardless of what the orchestrator claims: a delivery
  whose source task depth ≥ max is refused `conflict`.
- The panel footer shows each limit live and tints the token amber while hit —
  limits are visible, not hidden throttles.

---

## 8. Security badge (run level)

`RunSecuritySnapshot` captures `confirmMode` + `agentPermissionMode` at run
start. The badge is pure derivation (`RunSecurityBadge`, tested):

```swift
static func display(snapshot: RunSecuritySnapshot,
                    live: AppConfig) -> (line: String, tone: Accent, drifted: Bool)
// "APP: BESTÄTIGUNGEN · CLI: NORMAL"  → .slate (dim)
// "APP: YOLO · CLI: NORMAL"           → .amber
// "CLI: YOLO"  or  "APP: YOLO · CLI: YOLO" → .red
// live differs from snapshot          → suffix " · GEÄNDERT SEIT START", amber
```

Shown in the panel (§3.2) and included in the run briefing data so the
orchestrator-loop design can print it into the contract. Per-card provider
badges (`YOLO · UNSANDBOXED`) remain in the card titles — the run badge states
the *modes the run started under*; the card badge states what *that process*
actually runs. Both are honest at the same time.

Audit: every `RunCenter` mutation emits a content-free `AuditEvent`
(`run.started` detail `workers:N`, `run.completed`, `run.suspended` detail
`relaunch`, `run.cancelled`, `decision.raised` detail id, `limit.hit` detail
limit name, `synthesis.ready` detail `sources:N`). Goal/result/synthesis text
never reaches `audit.jsonl` — the existing invariant, extended unchanged.

---

## 9. SQLite v6 schema + gated migration

### 9.1 New tables (CREATE IF NOT EXISTS — naturally idempotent)

```sql
CREATE TABLE IF NOT EXISTS runs (
    id                  TEXT PRIMARY KEY,
    goal                TEXT NOT NULL,
    status              TEXT NOT NULL,
    orchestrator_agent_id TEXT,
    orchestrator_name   TEXT,
    plan_json           TEXT,               -- [RunPlanEntry], NULL until first plan
    limits_json         TEXT NOT NULL,
    security_json       TEXT NOT NULL,
    synthesis_json      TEXT,
    fail_reason         TEXT,
    created_at          REAL NOT NULL,
    started_at          REAL,
    ended_at            REAL,
    updated_at          REAL NOT NULL
);

CREATE TABLE IF NOT EXISTS run_events (
    seq        INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id     TEXT NOT NULL,
    kind       TEXT NOT NULL,
    actor      TEXT NOT NULL,
    task_id    TEXT,
    agent_id   TEXT,
    research_id TEXT,
    detail     TEXT NOT NULL DEFAULT '',
    created_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_run_events_run_seq ON run_events (run_id, seq);

CREATE TABLE IF NOT EXISTS run_members (
    run_id    TEXT NOT NULL,
    agent_id  TEXT NOT NULL,
    role      TEXT NOT NULL,              -- 'orchestrator' | 'worker'
    joined_at REAL NOT NULL,
    PRIMARY KEY (run_id, agent_id)
);

CREATE TABLE IF NOT EXISTS run_decisions (
    id          TEXT PRIMARY KEY,
    run_id      TEXT NOT NULL,
    question    TEXT NOT NULL,
    answer      TEXT,
    raised_by   TEXT NOT NULL,
    task_id     TEXT,
    raised_at   REAL NOT NULL,
    answered_at REAL
);

CREATE TABLE IF NOT EXISTS research_releases (
    id              TEXT PRIMARY KEY,
    research_id     TEXT NOT NULL,        -- browser_cards.id
    run_id          TEXT,
    task_id         TEXT,
    target_agent_id TEXT,
    page_title      TEXT NOT NULL,        -- public metadata only;
    page_url        TEXT NOT NULL,        -- NEVER summary text, DOM, cookies
    released_at     REAL NOT NULL
);
```

### 9.2 New columns (gated ALTER, v5 pattern)

- `task_activity`: `run_id TEXT`, `plan_entry_id TEXT`,
  `depth INTEGER NOT NULL DEFAULT 0`
- `browser_cards`: `run_id TEXT`

Migration block in `SessionStore.migrate()` — same all-or-nothing gating as v5
(a failed ALTER leaves `user_version = 5`, next launch retries):

```swift
if version < 6 {
    var ok = true
    // New tables first — CREATE IF NOT EXISTS cannot fail on a half-run.
    for ddl in v6Tables where sqlite3_exec(db, ddl, nil, nil, nil) != SQLITE_OK {
        ok = false; log("could not create v6 table — will retry on next launch"); break
    }
    let additions: [(String, String, String)] = [
        ("task_activity", "run_id", "TEXT"),
        ("task_activity", "plan_entry_id", "TEXT"),
        ("task_activity", "depth", "INTEGER NOT NULL DEFAULT 0"),
        ("browser_cards", "run_id", "TEXT"),
    ]
    if ok {
        for (table, column, type) in additions where !columnExists(table, column) {
            if sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN \(column) \(type);",
                            nil, nil, nil) != SQLITE_OK {
                ok = false
                log("could not add \(table).\(column) — will retry on next launch")
                break
            }
        }
    }
    if ok { sqlite3_exec(db, "PRAGMA user_version = 6;", nil, nil, nil) }
}
```

Load/save changes:

- `loadTaskActivities`/`saveTaskActivities`: SELECT/INSERT lists grow the three
  columns at the END (indices 13/14/15) — legacy rows read `run_id`/`plan_entry_id`
  as nil and `depth` as 0; the existing `TaskActivityState(stored:)`
  "completed"→`done` mapping is untouched.
- `loadBrowsers`/`saveBrowsers`: `run_id` appended (index 12).
- New CRUD, all transactional like the existing save methods:
  `loadRuns()/saveRuns(_:)` (plan/limits/security/synthesis serialized with
  `JSONSerialization` over the Codable structs — same dependency-free style as
  the rest of the store), `appendRunEvent(_:) -> Int` (seq from
  `sqlite3_last_insert_rowid`, and inside the same transaction a cap:
  `DELETE FROM run_events WHERE run_id = ? AND seq NOT IN (SELECT seq … ORDER BY seq DESC LIMIT 500)`
  — 500 events per run, newest survive), `loadRunEvents(runID:sinceSeq:limit:)`,
  `loadRunMembers/saveRunMembers`, `loadDecisions/saveDecision`,
  `recordResearchRelease/loadResearchReleases(runID:)`.
- `TaskActivity` gains `var runID: String? = nil; var planEntryID: String? = nil;
  var depth: Int = 0` — every existing initializer call site compiles unchanged.

Runs are never pruned (rows are small, history is the point); terminal runs
older than the newest 25 are dropped only if the table exceeds 100 rows
(one-line DELETE in `saveRuns`, keeps the DB bounded without losing recent
history).

### 9.3 SessionStore stays the only writer

`RunCenter` calls `SessionStore` methods; the bridge handler and the panel read
snapshots from `RunCenter`/`WindowManager`, never the DB directly. The
append-only `audit.jsonl` keeps its separate role (content-free security trail)
— `run_events` is the run's own trail (content-free too, but richer: task/agent/
research ids, retry counts, limit codes).

---

## 10. Regression audit — what must not change (307 checks stay green)

- `SessionStore` public methods keep their signatures; v5 SELECT/INSERT column
  order is preserved, new columns appended. The v5 self-test fixture
  (`paintade-selftest-proto-*`, user_version=4→5→6 path) must still pass
  unchanged; the new v6 fixture starts at user_version=5.
- `TaskTransitions`, `BridgeACL`, `BridgeProtocol`, `AuditLog` untouched.
- `ActivityOverviewPanel` renders identically when `runProvider == nil`
  (the new row is closure-gated).
- `DesktopBackgroundView`: grid layer, wallpaper bake sequencing, gesture
  handling untouched; `setCanvasViewport(_:)` keeps a one-argument form
  (second parameter defaulted) so both existing call sites compile.
- `WindowLayout.frames` untouched; `spawnCanvasFrame` keeps its two-argument
  behavior when `near:` is nil; `arrangeWindows()` without an active run is
  byte-identical (guarded branch).
- `AgentWindowController.setWindowTitle` output for `runBadge == nil` is
  byte-identical to today's attributed string.
- Bridge handler behavior unchanged in this scope; the new `task_activity.depth`
  default 0 means pre-v6 traffic reads as depth 0 (orchestrator level) — no
  refusal can be triggered by legacy rows.
- Restart: the existing assigned/acknowledged→interrupted sweep runs BEFORE run
  suspension; its observable result for runs-less databases is unchanged.
- `onActivityChanged` fan-out adds two cheap calls (panel rebuild is guarded by
  `isPresented`; edges recompute is a pure fold over ≤ 24 edges).

---

## 11. Self-test additions (~40 checks, `SelfTest.swift`)

New section **„Run model & schema v6"** (after the v5 block, same fixture
style — hand-built v5 database via `sqlite3_exec`, then `SessionStore(databaseURL:)`):

1. **Transitions** — `RunTransitions`: planning→running ok; running→paused/
   waiting/blocked/completed ok; paused→running resume; **paused survives
   relaunch list** (not in `applyRelaunch`'s suspend set); suspended→running;
   terminal states refuse everything; self-transitions refused.
2. **Completion gate** — required done + synthesis → `.ready`; one required
   entry unlinked → `.missingTasks`; run task blocked → `.blockedOrFailed`;
   synthesis nil → `.missingSynthesis`; facts empty → `.weakSynthesis`;
   releases exist + sources empty → `.weakSynthesis`; cited releaseID not in
   the store set → `.badCitations`; interrupted required task blocks `.ready`.
3. **v5→v6 migration** — v5 fixture db (windows with ids, task_activity with
   protocol columns, one browser card, user_version=5): after open, task rows
   intact with `run_id == nil`, `depth == 0`; browser `run_id == nil`;
   `PRAGMA user_version == 6`; reopen idempotent; a v5 task save/load
   round-trip with the new columns set and unset.
4. **runs round-trip** — run with 3 plan entries (one `dependsOn` the other),
   limits, security snapshot; reload equal (plan deps survive JSON); synthesis
   with 2 citations round-trips; `fail_reason` round-trips.
5. **run_events** — append 6 kinds, reload ordered by seq; `sinceSeq:` filter
   returns only newer; cap: append 505 → 500 remain, the OLDEST five gone,
   newest seq intact; detail > 64 chars refused at `RunCenter.recordEvent`;
   detail with newline refused.
6. **members / decisions / releases round-trip** — member replace semantics
   (same PK re-save), decision answer update, release metadata fields
   (and a pin: the releases table has no summary column — schema-shape check
   via `PRAGMA table_info`).
7. **Restart rules** — fixture runs in all nine statuses through
   `RunCenter.applyRelaunch()`: planning/running/waiting/blocked → suspended;
   paused/completed/failed/cancelled unchanged; each suspension wrote exactly
   one `runSuspended` event with detail `relaunch`.
8. **RunOverview assembly** — progress counts (done/total/blocked), plan state
   derivation for each task state (incl. stalled for interrupted), task cap 8,
   reports cap 3, `controls` set per status (running → pause+cancel; paused →
   resume+cancel; suspended → resume+cancel; completed → empty).
9. **RunClusterLayout** — 1 orchestrator + 3 workers + 2 research: frames
   pairwise non-overlapping (rect intersection empty), orchestrator leftmost,
   deterministic (two calls equal), gap ≥ 24 between all pairs.
10. **CanvasEdgeGeometry** — segment clips to frame boundaries (endpoints on
    the rects, not centers); overlapping frames → nil; degenerate frame → nil;
    cap 24 keeps newest-first ordering.
11. **Security badge** — dangerous+normal → slate line text exact; yolo+yolo →
    red; snapshot ≠ live → `drifted == true` and suffix present.
12. **Limits helpers** — each `…LimitHit` pure check at boundary (== max is a
    hit for workers/parallel/retries/depth; runtime uses >).
13. **Restart task/run ordering** — a store with one assigned run-task + one
    running run, through the init sequence (interrupt sweep then applyRelaunch):
    task `.interrupted`, run `.suspended` (not the other way around).

Visual parts (panel rendering, edges on screen, badges) are not headless-
testable — verify by eye per the established convention, with a live run
scripted through the CLI in the verification notes.

---

## 12. Build order (each step compiles + self-tests green before the next)

1. `RunModel.swift` + transition/gate/badge tests (pure; no store yet).
2. `SessionStore` v6 migration + CRUD + the migration tests; `TaskActivity`
   fields; 307 + new store checks green.
3. `RunCenter` (persistence wiring, events, restart rules) + its tests.
4. `CanvasEdges.swift` + `RunClusterLayout` pure tests.
5. `WindowManager` hooks (events byproduct, badges, edges, clustering, restart
   ordering, `runOverview()`).
6. `RunOverviewPanel` + `AppDelegate` wiring + Arbeitsübersicht run row +
   menu/bar entry points — visual verification.
7. Docs: HANDOFF section, this doc linked from README; the orchestrator-loop
   design consumes `RunCenter` + the `depth` column + the gate verdicts.
