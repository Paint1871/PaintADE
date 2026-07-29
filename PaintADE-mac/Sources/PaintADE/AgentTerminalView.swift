import AppKit
import SwiftTerm

/// A terminal view that launches a provider CLI inside its shell once the shell is
/// alive and has started drawing its prompt. For provider CLIs we then wait for
/// the provider's *own* first output before releasing queued work. A shell
/// prompt proves only that zsh is ready, not that `codex`, `agy`, etc. is.
final class AgentTerminalView: LocalProcessTerminalView {
    private var launchCommand: String?
    private var readiness = ProviderLaunchReadiness()
    /// Captured immediately after forkpty. This pins process-tree cleanup to
    /// the exact shell instance, not merely a PID that macOS may later reuse.
    private var rootProcessStart: String?

    /// SwiftTerm draws over a photo-backed desktop. Opt out of AppKit's opaque
    /// compositing path so its intentionally translucent background can reveal
    /// the glass/window layers underneath.
    override var isOpaque: Bool { false }

    /// Keeps glyphs fully opaque while making only SwiftTerm's *default cell
    /// background* translucent. SwiftTerm maps that default through
    /// `nativeBackgroundColor` (including alpha); its backing CALayer must be
    /// cleared separately or it paints a black slab underneath every cell.
    func applyTextPreservingGlass(background: NSColor) {
        nativeBackgroundColor = background
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.opacity = 1
        alphaValue = 1
    }

    /// Fired once the plain shell is ready, or once the launched provider CLI
    /// has emitted its first output.
    var onLaunchSent: (() -> Void)?
    /// Raw PTY output, mirrored for the TerminalRecorder (status answers).
    var onOutput: ((ArraySlice<UInt8>) -> Void)?

    /// nil = plain shell (no CLI to launch).
    func setLaunchCommand(_ command: String?) {
        launchCommand = command
        readiness.configure(command: command)
    }

    func captureRootProcessIdentity() {
        // `forkpty` returns before `ps` necessarily observes the child. A
        // short bounded retry avoids downgrading normal shutdown to an
        // unpinned PID while keeping card launch responsive.
        for _ in 0..<5 {
            if let start = ProcessTreeTermination.startTime(for: process.shellPid) {
                rootProcessStart = start
                return
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// Stop a provider session as a tree, not just its interactive shell.
    /// `LocalProcessTerminalView.terminate()` owns PTY cleanup and sends the
    /// final signal to the shell; we first end the currently attached
    /// provider/MCP descendants while they are still discoverable by PPID.
    func terminateProcessTree() {
        // `LocalProcess.terminate()` blindly signals its numeric shellPid.
        // Do not invoke it unless that PID still proves to be the exact
        // forkpty shell we launched; an exited/recycled PID must never cause
        // PaintADE to signal a different user's process.
        guard ProcessTreeTermination.isCurrent(pid: process.shellPid, expectedStart: rootProcessStart) else { return }
        ProcessTreeTermination.terminateDescendants(of: process.shellPid, expectedRootStart: rootProcessStart)
        terminate()
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let output = String(decoding: slice, as: UTF8.self)
        onOutput?(slice)
        super.dataReceived(slice: slice)
        switch readiness.receivedOutput(output) {
        case .none:
            break
        case .ready:
            notifyReady()
        case .sendProviderCommand:
            // Let the shell finish painting its prompt before inserting the
            // provider command. Output during this tiny window is ignored by
            // ProviderLaunchReadiness until the command is physically sent.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, let command = self.launchCommand, !command.isEmpty else { return }
                self.process.send(data: ArraySlice(Array((command + "\n").utf8)))
                self.readiness.providerCommandDidSend()
            }
        }
    }

    private func notifyReady() {
        DispatchQueue.main.async { [weak self] in self?.onLaunchSent?() }
    }
}
