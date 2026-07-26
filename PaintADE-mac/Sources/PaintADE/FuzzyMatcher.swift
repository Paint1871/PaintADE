import Foundation

/// fzf-style fuzzy matcher for the launcher popup: greedy subsequence
/// prefilter, then scored alignment (match +16, gap penalties, word-boundary
/// and consecutive bonuses, first-char x2). Candidates are PRE-FOLDED
/// (diacritic/case/width insensitive) because APFS/macOS strings are
/// NFD-decomposed — umlaut names would otherwise miss.
enum FuzzyMatcher {
    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
    }

    /// Returns matched items with scores, best first. Empty query matches
    /// everything (score 0) — the popup then shows its default list.
    static func rank<Item>(_ query: String, in items: [Item], title: (Item) -> String) -> [(item: Item, score: Int)] {
        let q = Array(fold(query))
        guard !q.isEmpty else {
            return items.map { (item: $0, score: 0) }
        }
        var scored: [(item: Item, score: Int)] = []
        for item in items {
            let candidate = Array(fold(title(item)))
            if let score = align(query: q, candidate: candidate) {
                scored.append((item: item, score: score))
            }
        }
        return scored.sorted { $0.score > $1.score }
    }

    private static func align(query: [Character], candidate: [Character]) -> Int? {
        // Phase 1: O(n) greedy subsequence prefilter.
        var j = 0
        for qc in query {
            while j < candidate.count, candidate[j] != qc { j += 1 }
            if j == candidate.count { return nil }
            j += 1
        }
        // Phase 2: greedy alignment with bonuses; every skipped candidate
        // character costs a gap point so scattered matches rank below
        // contiguous ones.
        var total = 0
        var gaps = 0
        var ci = 0
        var consecutive = 0
        for (qi, qc) in query.enumerated() {
            while candidate[ci] != qc {
                consecutive = 0
                gaps += 1
                ci += 1
            }
            var bonus = 16
            if qi == 0 { bonus *= 2 }
            if consecutive > 0 { bonus += 4 }
            if ci == 0 || candidate[ci - 1] == " " || candidate[ci - 1] == "-" || candidate[ci - 1] == "_" || candidate[ci - 1] == "·" {
                bonus += 8 // word boundary
            } else if !candidate[ci - 1].isLetter {
                bonus += 8 // non-word predecessor
            }
            total += bonus
            consecutive += 1
            ci += 1
        }
        return total - gaps
    }
}
