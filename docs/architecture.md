# Architecture Notes

## System Shape

PaintADE should be a local desktop control layer around cloud-based CLI agents.

The app owns:

- windows and layouts
- terminal sessions
- session names and metadata
- voice command interpretation
- spoken confirmations
- local state and logs

The cloud CLIs own:

- model intelligence
- coding and reasoning behavior
- provider-specific authentication
- provider-specific tool permissions

## Main Components

### Desktop Shell

The desktop shell renders the workspace, agent panes, status bar, desktop switcher, and command surfaces.

It should support:

- focused agent view
- split layouts
- grid layouts
- project desktops
- agent list
- session status indicators

### Terminal Runtime

The terminal runtime owns PTY processes for each agent.

Responsibilities:

- start a CLI in a workspace
- stream output into xterm.js
- write user or voice-generated input into the PTY
- detect process exit
- store recent output for summaries and status

### Session Registry

The session registry is the app's lightweight awareness layer.

Each session should track:

- id
- display name
- provider
- workspace path
- current desktop
- process status
- latest task
- recent terminal output
- layout position

### Voice Pipeline

The voice pipeline has four stages:

1. Capture audio.
2. Transcribe speech to text.
3. Convert text into a structured command.
4. Execute the command and speak a short result.

The command router should produce structured intents instead of blindly typing recognized text into terminals.

Example:

```json
{
  "action": "send_task",
  "target": "Chase",
  "text": "Plan the voice-control architecture."
}
```

### Safety Layer

The safety layer decides whether an action needs confirmation.

Require confirmation for:

- deleting files
- killing processes
- running arbitrary shell commands outside an agent session
- package installs
- git push or release actions
- exposing secrets
- sending large tasks to many agents at once

## First Implementation Principle

Keep orchestration light.

The app should first become excellent at controlling named agent sessions through voice. Complex multi-agent planning can come later after the basic loop is fast and reliable.

