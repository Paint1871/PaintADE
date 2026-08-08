import Foundation

/// The product language for the current release.
///
/// Keeping language-dependent runtime values here gives the app one seam for
/// adding a locale selector later without changing the peer protocol, stored
/// status values, or provider command contracts.
enum AppLanguage {
    static let localeIdentifier = "en-US"
    static let locale = Locale(identifier: localeIdentifier)
    static let speechRecognitionLocale = localeIdentifier
    static let speechLanguageCode = "en"
    static let ttsLanguage = "English"

    static let voiceResponseInstruction = "Respond in English, briefly, warmly, and concretely."
}
