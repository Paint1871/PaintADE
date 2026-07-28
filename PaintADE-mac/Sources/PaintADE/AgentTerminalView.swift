import AppKit
import SwiftTerm

/// A terminal view that launches a provider CLI inside its shell once the shell is
/// alive and has started drawing its prompt. For provider CLIs we then wait for
/// the provider's *own* first output before releasing queued work. A shell
/// prompt proves only that zsh is ready, not that `codex`, `agy`, etc. is.
final class AgentTerminalView: LocalProcessTerminalView {
    private var launchCommand: String?
    private var readiness = ProviderLaunchReadiness()
    private var decisionTail = ""
    private var hasProviderDecision = false

    /// SwiftTerm draws over a photo-backed desktop. Opt out of AppKit's opaque
    /// compositing path so its intentionally translucent background can reveal
    /// the glass/window layers underneath.
    override var isOpaque: Bool { false }

    /// Fired once the plain shell is ready, or once the launched provider CLI
    /// has emitted output *after* the shell's echo of its launch command.
    var onLaunchSent: (() -> Void)?
    /// Raw PTY output, mirrored for the TerminalRecorder (status answers).
    var onOutput: ((ArraySlice<UInt8>) -> Void)?
    /// A provider trust/approval prompt observed in unmodified PTY bytes.
    var onProviderDecision: (() -> Void)?

    /// nil = plain shell (no CLI to launch).
    func setLaunchCommand(_ command: String?) {
        launchCommand = command
        readiness.configure(command: command)
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let output = String(decoding: slice, as: UTF8.self)
        let readinessEvent = readiness.receivedOutput(output)
        decisionTail += output
        if decisionTail.count > 768 { decisionTail = String(decisionTail.suffix(768)) }
        if !hasProviderDecision, TerminalRecorder.looksLikeDecision(decisionTail) {
            hasProviderDecision = true
            onProviderDecision?()
        }
        onOutput?(slice)
        super.dataReceived(slice: slice)
        switch readinessEvent {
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

    /// Called only after a real local Return/Enter. Old bytes must not keep
    /// re-triggering the same decision once the provider has been answered.
    func clearProviderDecisionMarker() {
        hasProviderDecision = false
        decisionTail = ""
    }

    private func notifyReady() {
        DispatchQueue.main.async { [weak self] in self?.onLaunchSent?() }
    }
}
