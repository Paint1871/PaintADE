//! Kölner-Phonetik name rescue — `Phonetics.swift` parity. Speech
//! recognition regularly Germanizes the English callsigns ("Ski" for Skye,
//! "Kino" for Keno); plain edit distance cannot rescue those pairs, but
//! their phonetic codes are identical.

/// `IntentParser.levenshtein` parity — classic DP over chars.
fn levenshtein(a: &str, b: &str) -> usize {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    let (m, n) = (a.len(), b.len());
    if m == 0 {
        return n;
    }
    if n == 0 {
        return m;
    }
    let mut previous: Vec<usize> = (0..=n).collect();
    let mut current = vec![0usize; n + 1];
    for i in 1..=m {
        current[0] = i;
        for j in 1..=n {
            let cost = if a[i - 1] == b[j - 1] { 0 } else { 1 };
            current[j] = (current[j - 1] + 1)
                .min(previous[j] + 1)
                .min(previous[j - 1] + cost);
        }
        std::mem::swap(&mut previous, &mut current);
    }
    previous[n]
}

/// `IntentParser.fuzzyMatch` parity — exact case-insensitive hit first, then
/// the closest name within edit distance ≤ 2 (6+ chars) or ≤ 1 (shorter).
pub fn fuzzy_match(word: &str, pool: &[String]) -> Option<String> {
    let w = word.to_lowercase();
    if w.chars().count() < 2 {
        return None;
    }
    if let Some(exact) = pool.iter().find(|name| name.to_lowercase() == w) {
        return Some(exact.clone());
    }
    let mut best: Option<(usize, &String)> = None;
    for name in pool {
        let distance = levenshtein(&w, &name.to_lowercase());
        let threshold = if name.chars().count() >= 6 { 2 } else { 1 };
        if distance <= threshold && distance < best.map(|(d, _)| d).unwrap_or(usize::MAX) {
            best = Some((distance, name));
        }
    }
    best.map(|(_, name)| name.clone())
}

/// Like `fuzzy_match`, but refuses to break distance ties: when two pool
/// names sit at the same best distance the match resolves nothing instead
/// of picking whichever an unordered pool happened to yield first. Used for
/// the shared peer/voice resolver, where a typo must never silently
/// retarget a send ("keno2" must not choose between "Keno" and "Keno 2").
pub fn fuzzy_match_unique(word: &str, pool: &[String]) -> Option<String> {
    let w = word.to_lowercase();
    if w.chars().count() < 2 {
        return None;
    }
    if let Some(exact) = pool.iter().find(|name| name.to_lowercase() == w) {
        return Some(exact.clone());
    }
    let mut best: Option<(usize, &String)> = None;
    let mut tied = false;
    for name in pool {
        let distance = levenshtein(&w, &name.to_lowercase());
        let threshold = if name.chars().count() >= 6 { 2 } else { 1 };
        if distance > threshold {
            continue;
        }
        match best {
            Some((d, other)) if distance == d => tied |= **other != *name,
            Some((d, _)) if distance < d => {
                best = Some((distance, name));
                tied = false;
            }
            None => best = Some((distance, name)),
            _ => {}
        }
    }
    if tied {
        None
    } else {
        best.map(|(_, name)| name.clone())
    }
}

/// `Phonetics.cologneCode` parity — Kölner Phonetik digits, deduplicated, no
/// zeros. `h` is uncoded and invisible to the predecessor lookahead.
pub fn cologne_code(input: &str) -> String {
    let normalized = input
        .to_lowercase()
        .replace('ä', "a")
        .replace('ö', "o")
        .replace('ü', "u")
        .replace('ß', "ss");
    let letters: Vec<char> = normalized.chars().filter(|c| c.is_alphabetic()).collect();

    let mut raw = String::new();
    let mut previous: Option<char> = None;
    for (i, c) in letters.iter().enumerate() {
        let next = letters.get(i + 1).copied();
        let digit = match c {
            'a' | 'e' | 'i' | 'j' | 'o' | 'u' | 'y' => "0",
            'b' => "1",
            'p' => {
                if next == Some('h') {
                    "3"
                } else {
                    "1"
                }
            }
            'd' | 't' => {
                if matches!(next, Some('c') | Some('s') | Some('z')) {
                    "2"
                } else {
                    "3"
                }
            }
            'f' | 'v' | 'w' => "3",
            'g' | 'k' | 'q' => "4",
            'c' => {
                let soft = matches!(
                    next,
                    Some('a')
                        | Some('h')
                        | Some('k')
                        | Some('l')
                        | Some('o')
                        | Some('q')
                        | Some('r')
                        | Some('u')
                        | Some('x')
                );
                if i == 0 {
                    if soft {
                        "4"
                    } else {
                        "8"
                    }
                } else if soft && !matches!(previous, Some('s') | Some('z')) {
                    "4"
                } else {
                    "8"
                }
            }
            'x' => {
                if matches!(previous, Some('k') | Some('q')) {
                    "8"
                } else {
                    "48"
                }
            }
            'l' => "5",
            'm' | 'n' => "6",
            'r' => "7",
            's' | 'z' => "8",
            _ => "",
        };
        raw.push_str(digit);
        if *c != 'h' {
            previous = Some(*c);
        }
    }

    let mut code = String::new();
    let mut last = '\0';
    for ch in raw.chars() {
        if ch == '0' {
            continue;
        }
        if ch != last {
            code.push(ch);
        }
        last = ch;
    }
    code
}

/// `Phonetics.resolve` parity — tiered: exact → edit distance → Kölner code,
/// where the phonetic tier fires only when exactly one candidate shares the
/// code, so it can never pick the wrong agent. The distance tier refuses
/// ties (`fuzzy_match_unique`) — callers here pass unordered pools, so a
/// "first" match would not even be deterministic.
pub fn phonetics_resolve(word: &str, pool: &[String]) -> Option<String> {
    let w = word.to_lowercase();
    if w.chars().count() < 2 {
        return None;
    }
    if let Some(exact) = pool.iter().find(|name| name.to_lowercase() == w) {
        return Some(exact.clone());
    }
    if let Some(by_distance) = fuzzy_match_unique(&w, pool) {
        return Some(by_distance);
    }
    let code = cologne_code(&w);
    if code.is_empty() {
        return None;
    }
    let matches: Vec<&String> = pool
        .iter()
        .filter(|name| cologne_code(name) == code)
        .collect();
    if matches.len() == 1 {
        Some(matches[0].clone())
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pool(names: &[&str]) -> Vec<String> {
        names.iter().map(|name| name.to_string()).collect()
    }

    #[test]
    fn germanized_callsigns_share_the_cologne_code() {
        // The documented STT pairs: identical codes, no edit-distance rescue.
        assert_eq!(cologne_code("Ski"), cologne_code("Skye"));
        assert_eq!(cologne_code("Kino"), cologne_code("Keno"));
        assert_eq!(cologne_code("Marshal"), cologne_code("Marshall"));
    }

    #[test]
    fn exact_match_wins_over_everything() {
        let agents = pool(&["Keno", "Kino"]);
        assert_eq!(phonetics_resolve("kino", &agents).as_deref(), Some("Kino"));
    }

    #[test]
    fn levenshtein_tier_rescues_letter_drift() {
        let agents = pool(&["Keno", "Nemi"]);
        assert_eq!(phonetics_resolve("kenoo", &agents).as_deref(), Some("Keno"));
        assert_eq!(phonetics_resolve("kino", &agents).as_deref(), Some("Keno"));
    }

    #[test]
    fn phonetic_tier_only_fires_on_a_unique_code() {
        // Both "Nemi" and "Nemo" code identically — an ambiguous phonetic hit
        // resolves nothing instead of guessing. ("nummy" stays outside the
        // edit-distance tier, so only the phonetic code can match.)
        let agents = pool(&["Nemi", "Nemo"]);
        assert_eq!(cologne_code("Nemi"), cologne_code("Nemo"));
        assert_eq!(phonetics_resolve("nummy", &agents), None);
    }

    #[test]
    fn unrelated_words_stay_unresolved() {
        let agents = pool(&["Keno", "Skye"]);
        assert_eq!(phonetics_resolve("rockt", &agents), None);
        assert_eq!(phonetics_resolve("k", &agents), None);
    }

    #[test]
    fn unique_distance_rescue_refuses_ties() {
        // "keno2" is one edit from both "Keno" and "Keno 2" — a misspelled
        // send must never pick one arbitrarily.
        let agents = pool(&["Keno", "Keno 2"]);
        assert_eq!(fuzzy_match_unique("keno2", &agents), None);
        assert_eq!(phonetics_resolve("keno2", &agents), None);
        // An unambiguous drift still resolves.
        let agents = pool(&["Keno", "Keno 2"]);
        assert_eq!(
            fuzzy_match_unique("kenoo", &agents).as_deref(),
            Some("Keno")
        );
    }
}
