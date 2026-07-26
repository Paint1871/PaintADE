import AppKit
import SwiftTerm

/// A terminal view that launches a provider CLI inside its shell once the shell is
/// alive and has started drawing its prompt. Waiting for the first output (instead of
/// a fixed delay) keeps this robust across fast and slow shell startups (.zshrc etc.).
/// Plain shells (nil command) skip the launch but still fire onLaunchSent — without
/// that, queued input would be stranded in pendingInputs forever.
final class AgentTerminalView: LocalProcessTerminalView {
    private var pendingCommand: String??
    private var didQueueLaunch = false

    /// SwiftTerm draws over a photo-backed desktop. Opt out of AppKit's opaque
    /// compositing path so its intentionally translucent background can reveal
    /// the glass/window layers underneath.
    override var isOpaque: Bool { false }

    /// Fired once, right after the provider CLI command has been sent to the shell.
    var onLaunchSent: (() -> Void)?
    /// Raw PTY output, mirrored for the TerminalRecorder (status answers).
    var onOutput: ((ArraySlice<UInt8>) -> Void)?

    /// nil = plain shell (no CLI to launch).
    func setLaunchCommand(_ command: String?) {
        pendingCommand = .some(command)
        didQueueLaunch = false
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        onOutput?(slice)
        super.dataReceived(slice: slice)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.didQueueLaunch else { return }
            // Outer unwrap: launch command was set (nil = not yet; .some(nil)
            // = plain shell, .some(.some(cmd)) = CLI to launch).
            guard case .some(let inner) = self.pendingCommand else { return }
            self.didQueueLaunch = true
            // Give the shell a beat to finish drawing its prompt, then run the
            // CLI (if any). onLaunchSent ALWAYS fires.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                if let command = inner, !command.isEmpty {
                    self.process.send(data: ArraySlice(Array((command + "\n").utf8)))
                }
                self.onLaunchSent?()
            }
        }
    }
}
