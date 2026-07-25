import Foundation

/// Kölner Phonetik — maps a word to a digit code describing how it *sounds* in
/// German. Speech recognition regularly Germanizes the English agent names
/// ("Ski" for "Skye", "Marshal" for "Marshall"); edit distance cannot rescue
/// those (ski → skye is a substitution + insertion), but the phonetic codes
/// are identical (both 84).
enum Phonetics {
    /// The Kölner Phonetik code of a word (digits only, deduplicated, no zeros).
    static func cologneCode(_ input: String) -> String {
        let normalized = input.lowercased()
            .replacingOccurrences(of: "ä", with: "a")
            .replacingOccurrences(of: "ö", with: "o")
            .replacingOccurrences(of: "ü", with: "u")
            .replacingOccurrences(of: "ß", with: "ss")
        let letters = Array(normalized.unicodeScalars)
            .filter { CharacterSet.letters.contains($0) }
            .map { Character($0) }

        var raw = ""
        var previous = ""
        for (i, c) in letters.enumerated() {
            let next = i + 1 < letters.count ? String(letters[i + 1]) : ""
            let digit: String
            switch c {
            case "a", "e", "i", "j", "o", "u", "y":
                digit = "0"
            case "b":
                digit = "1"
            case "p":
                digit = next == "h" ? "3" : "1"
            case "d", "t":
                digit = (next == "c" || next == "s" || next == "z") ? "2" : "3"
            case "f", "v", "w":
                digit = "3"
            case "g", "k", "q":
                digit = "4"
            case "c":
                let soft = ["a", "h", "k", "l", "o", "q", "r", "u", "x"]
                if i == 0 {
                    digit = soft.contains(next) ? "4" : "8"
                } else {
                    digit = (soft.contains(next) && previous != "s" && previous != "z") ? "4" : "8"
                }
            case "x":
                digit = (previous == "k" || previous == "q") ? "8" : "48"
            case "l":
                digit = "5"
            case "m", "n":
                digit = "6"
            case "r":
                digit = "7"
            case "s", "z":
                digit = "8"
            default:
                digit = "" // h and anything non-German: uncoded
            }
            raw += digit
            if c != "h" { previous = String(c) }
        }

        var code = ""
        var last: Character?
        for ch in raw where ch != "0" {
            if ch != last { code.append(ch) }
            last = ch
        }
        return code
    }

    /// Tiered name resolution for trigger-bearing commands:
    /// exact match → Levenshtein (the existing fuzzy rules) → Kölner code,
    /// where the phonetic tier only fires if exactly one candidate shares the
    /// code, so it can never pick the wrong agent.
    static func resolve(_ word: String, in pool: [String]) -> String? {
        let w = word.lowercased()
        guard w.count >= 2 else { return nil }
        if let exact = pool.first(where: { $0.lowercased() == w }) {
            return exact
        }
        if let byDistance = IntentParser.fuzzyMatch(w, in: pool) {
            return byDistance
        }
        let code = cologneCode(w)
        guard !code.isEmpty else { return nil }
        let matches = pool.filter { cologneCode($0) == code }
        return matches.count == 1 ? matches[0] : nil
    }
}
