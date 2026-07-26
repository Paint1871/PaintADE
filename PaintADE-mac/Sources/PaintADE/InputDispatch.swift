import Foundation

/// Where an utterance/command came from. Voice goes through STT-specific
/// pre-processing (echo guard, fragment memory, task rewrite); typed input
/// is deliberate prose and skips those.
enum InputSource: Equatable {
    case voice
    case typed
}

/// The modality seam for replies. Production speaks (the butler identity
/// applies to typed commands too); tests can inject a silent channel.
protocol FeedbackChannel: AnyObject {
    func respond(_ text: String)
}
