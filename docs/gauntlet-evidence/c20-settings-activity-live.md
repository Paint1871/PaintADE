# C20 Settings and activity live run

Date: 2026-08-11

The current signed debug bundle ran under the isolated `com.paintade.gauntletc17`
bundle identifier and support root. No normal PaintADE defaults, agent
workspace, account identifier, or task content was used.

Visible runtime evidence:

- `⌘,` opened the Settings child window at the Overview page.
- The Settings navigation reached the Activity page, which visibly described
  the read-only workspace view and exposed `Open activity overview`.
- Activating that row opened the workspace-owned `Activity overview` window,
  which rendered the empty-state count and `No active agents yet.` without
  inventing activity.

The source-level accessibility labels, English copy, VoiceOver grouping, and
Esc/outside-click dismissal contracts remain covered by the Settings and
Activity panel implementations; this run adds signed-bundle evidence for the
navigation and child-window projection.
