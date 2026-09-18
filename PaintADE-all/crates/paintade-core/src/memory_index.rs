//! Thin ranking over shared memory. Not embeddings or FTS.

use crate::peer::{is_reserved_memory_key, PeerMemoryEntry};

const STOP_WORDS: &[&str] = &[
    "the", "a", "an", "and", "or", "to", "of", "for", "in", "on", "is", "it", "this", "that",
    "with", "from", "as", "at", "be", "by", "was", "are", "were", "please", "could", "would",
    "should", "can", "just", "into", "about", "your", "you", "me", "my", "our", "we", "them",
    "they", "der", "die", "das", "und", "oder", "den", "dem", "des", "ein", "eine", "einen",
    "einer", "mit", "von", "fuer", "für", "auf", "ist", "im", "ins", "bitte", "dass", "daß",
];

pub fn memory_search_tokens(text: &str) -> Vec<String> {
    text.to_lowercase()
        .split(|ch: char| !ch.is_alphanumeric())
        .filter(|token| token.chars().count() >= 3 && !STOP_WORDS.contains(token))
        .map(str::to_string)
        .collect()
}

pub fn memory_search_matches(entries: &[PeerMemoryEntry], query: &str) -> Vec<PeerMemoryEntry> {
    let trimmed = query.trim();
    let notes: Vec<PeerMemoryEntry> = entries
        .iter()
        .filter(|entry| !is_reserved_memory_key(&entry.key))
        .cloned()
        .collect();
    if trimmed.is_empty() {
        return notes;
    }
    let tokens = memory_search_tokens(trimmed);
    let raw = trimmed.to_lowercase();
    let mut ranked: Vec<(PeerMemoryEntry, i32)> = notes
        .into_iter()
        .filter_map(|entry| {
            let score = score(&entry, &tokens, &raw);
            (score > 0).then_some((entry, score))
        })
        .collect();
    ranked.sort_by(|lhs, rhs| {
        rhs.1
            .cmp(&lhs.1)
            .then_with(|| {
                rhs.0
                    .updated_at
                    .partial_cmp(&lhs.0.updated_at)
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
            .then_with(|| rhs.0.id.cmp(&lhs.0.id))
    });
    ranked.into_iter().map(|(entry, _)| entry).collect()
}

fn display_title(key: &str) -> String {
    let trimmed = key.trim();
    if trimmed.is_empty() {
        return "Untitled note".to_string();
    }
    let mut spaced = String::new();
    for ch in trimmed.chars() {
        if ch == '_' || ch == '-' {
            if !spaced.ends_with(' ') {
                spaced.push(' ');
            }
        } else {
            spaced.push(ch);
        }
    }
    let spaced = spaced.split_whitespace().collect::<Vec<_>>().join(" ");
    if spaced.is_empty() {
        return "Untitled note".to_string();
    }
    spaced
        .split(' ')
        .map(|word| {
            let mut chars = word.chars();
            match chars.next() {
                Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
                None => String::new(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn searchable_key(entry: &PeerMemoryEntry) -> String {
    format!("{} {}", entry.key, display_title(&entry.key))
        .to_lowercase()
        .chars()
        .map(|ch| if ch == '_' || ch == '-' { ' ' } else { ch })
        .collect()
}

fn score(entry: &PeerMemoryEntry, tokens: &[String], raw_query: &str) -> i32 {
    let key = searchable_key(entry);
    let value = entry.value.to_lowercase();
    let title = display_title(&entry.key).to_lowercase();
    if tokens.is_empty() {
        return i32::from(
            key.contains(raw_query) || value.contains(raw_query) || title.contains(raw_query),
        );
    }
    let mut score = 0;
    let mut key_hits = 0;
    let mut value_hits = 0;
    for token in tokens {
        if key.contains(token.as_str()) || title.contains(token.as_str()) {
            key_hits += 1;
            score += 3;
        } else if value.contains(token.as_str()) {
            value_hits += 1;
            score += 1;
        }
    }
    if key_hits == tokens.len() {
        score += 4;
    }
    if key_hits + value_hits == tokens.len() {
        score += 1;
    }
    score
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::peer::PeerMemoryScope;

    fn entry(key: &str, value: &str) -> PeerMemoryEntry {
        PeerMemoryEntry {
            id: key.to_string(),
            scope: PeerMemoryScope::Shared,
            scope_id: "workspace".into(),
            key: key.into(),
            value: value.into(),
            author_agent_id: None,
            author_name: "user".into(),
            created_at: 1.0,
            updated_at: 1.0,
        }
    }

    #[test]
    fn reserved_keys_are_hidden_from_search() {
        let entries = vec![
            entry("paintade.sticky", "secret scratch"),
            entry("deploy_plan", "ship the canvas"),
        ];
        let hits = memory_search_matches(&entries, "canvas");
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].key, "deploy_plan");
    }
}
