import AppKit

/// Wires speech recognition to the agent-control primitives:
/// transcript -> IntentParser -> WindowManager action -> spoken confirmation.
final class VoiceCoordinator {
    private let windowManager: WindowManager
    private let speechController: SpeechController

    init(windowManager: WindowManager, config: AppConfig) {
        self.windowManager = windowManager
        self.speechController = SpeechController(config: config)
        speechController.onTranscript = { [weak self] text in
            self?.handle(transcript: text)
        }
    }

    func toggleDictation() {
        speechController.toggle()
    }

    var isAvailable: Bool {
        speechController.available
    }

    private func handle(transcript: String) {
        let speech = windowManager.speech
        guard !transcript.isEmpty else {
            speech.speak("Ich habe dich nicht verstanden. Bitte nochmal.")
            return
        }
        print("[Voice] transcript: '\(transcript)'")
        guard let intent = IntentParser.parse(transcript) else {
            speech.speak("Das habe ich nicht verstanden.")
            return
        }
        execute(intent, speech: speech)
    }

    private func execute(_ intent: VoiceIntent, speech: SpeechFeedback) {
        switch intent {
        case .open(let providerID, let name):
            let provider = providers.first { $0.id == providerID } ?? providers[0]
            // openWindow speaks "{name} gestartet".
            windowManager.openWindow(for: provider, requestedName: name)

        case .focus(let name):
            if windowManager.focus(name: name) {
                speech.speak("\(name) im Fokus")
            } else {
                speech.speak("Kein Agent namens \(name) gefunden")
            }

        case .sendTask(let name, let text):
            if windowManager.sendTask(toName: name, text: text) {
                speech.speak("Aufgabe an \(name) gesendet")
            } else {
                speech.speak("Kein Agent namens \(name) gefunden")
            }

        case .close(let name):
            // closeAgent speaks "{name} beendet" on success.
            if !windowManager.closeAgent(named: name) {
                speech.speak("Kein Agent namens \(name) gefunden")
            }

        case .status(let name):
            reportStatus(name: name, speech: speech)

        case .showAll:
            reportStatus(name: nil, speech: speech)
        }
    }

    private func reportStatus(name: String?, speech: SpeechFeedback) {
        let agents = windowManager.agents()
        if let name {
            if agents.contains(where: { $0.name.lowercased() == name.lowercased() }) {
                speech.speak("\(name) ist aktiv")
            } else {
                speech.speak("Kein Agent namens \(name) gefunden")
            }
        } else if agents.isEmpty {
            speech.speak("Keine Agenten geöffnet")
        } else {
            let names = agents.map { $0.name }.joined(separator: ", ")
            speech.speak("Aktiv sind: \(names)")
        }
    }
}
