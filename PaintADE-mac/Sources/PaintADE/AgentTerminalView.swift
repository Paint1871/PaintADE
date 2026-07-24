import AppKit
import SwiftTerm

/// A terminal view that launches a provider CLI inside its shell once the shell is
/// alive and has started drawing its prompt. Waiting for the first output (instead of
/// a fixed delay) keeps this robust across fast and slow shell startups (.zshrc etc.).
final class AgentTerminalView: LocalProcessTerminalView {
    private var pendingCommand: String?
    private var didQueueLaunch = false

    func setLaunchCommand(_ command: String) {
        pendingCommand = command
        didQueueLaunch = false
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        super.dataReceived(slice: slice)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.didQueueLaunch, let command = self.pendingCommand else { return }
            self.didQueueLaunch = true
            // Give the shell a beat to finish drawing its prompt, then run the CLI.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.process.send(data: ArraySlice(Array((command + "\n").utf8)))
            }
        }
    }
}
