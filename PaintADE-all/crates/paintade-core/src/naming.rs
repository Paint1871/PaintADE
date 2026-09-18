//! Callsign pool and uniqueness. Numbered names are a last resort.

use std::collections::HashSet;

/// PaintADE-callsign pool from `Theme.namePool`.
pub const NAME_POOL: &[&str] = &[
    "Piko", "Keno", "Tavi", "Rumi", "Zeno", "Nemi", "Lumo", "Bimo", "Arlo", "Nova", "Cleo", "Otis",
    "Piper", "Atlas", "Rowan", "Vega", "Pixel", "Sable", "Echo", "Hazel", "Jasper", "Willow",
    "Clover", "Indigo",
];

/// Count of live cards with spawn depth > 0. User-created cards are not counted.
pub const GLOBAL_SPAWN_CEILING: u32 = 12;

/// Agent-to-agent spawn chain. User spawns stay depth 0.
pub const PEER_SPAWN_DEPTH_CEILING: u32 = 3;

/// Optional spawn display name limit.
pub const MAX_AGENT_NAME_LENGTH: usize = 80;

/// While any base callsign is free, return that name. Numbered variants are
/// only produced after `unique_display_name` when the whole pool is taken.
pub fn next_available(
    pool: &[&str],
    taken_names: &[impl AsRef<str>],
    starting_at: i32,
) -> (String, i32) {
    if pool.is_empty() {
        return ("Agent".to_string(), starting_at.saturating_add(1));
    }

    let taken: HashSet<String> = taken_names
        .iter()
        .map(|name| name.as_ref().trim().to_lowercase())
        .collect();
    let count = pool.len() as i32;
    let start = ((starting_at % count) + count) % count;

    for offset in 0..count {
        let index = (start + offset) % count;
        let candidate = pool[index as usize];
        if !taken.contains(&candidate.to_lowercase()) {
            return (candidate.to_string(), index + 1);
        }
    }

    (pool[start as usize].to_string(), start + 1)
}

/// First free numbered variant (`Keno 2`) after the base name is taken.
pub fn unique_display_name(base: &str, taken_names: &[impl AsRef<str>]) -> String {
    let taken: HashSet<String> = taken_names
        .iter()
        .map(|name| name.as_ref().trim().to_lowercase())
        .collect();
    let base = base.trim();
    if !taken.contains(&base.to_lowercase()) {
        return base.to_string();
    }
    let mut suffix = 2_u32;
    loop {
        let key = format!("{} {suffix}", base.to_lowercase());
        if !taken.contains(&key) {
            return format!("{base} {suffix}");
        }
        suffix = suffix.saturating_add(1);
        if suffix == u32::MAX {
            return format!("{base} {suffix}");
        }
    }
}

/// Allocate from `NAME_POOL`, then apply the numbered uniqueness fallback.
pub fn allocate_callsign(taken_names: &[impl AsRef<str>], starting_at: i32) -> (String, i32) {
    let (base, next_index) = next_available(NAME_POOL, taken_names, starting_at);
    (unique_display_name(&base, taken_names), next_index)
}

/// Display-name equality for targeting: Unicode-aware case-insensitive match
/// (Swift `caseInsensitiveCompare` parity — `eq_ignore_ascii_case` cannot
/// resolve `möbius` → `Möbius` even though the name pool dedups on the same
/// `to_lowercase` normalization).
pub fn display_names_equal(a: &str, b: &str) -> bool {
    a.eq_ignore_ascii_case(b) || a.to_lowercase() == b.to_lowercase()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pool_is_unique_and_has_twenty_four_names() {
        let normalized: Vec<String> = NAME_POOL.iter().map(|n| n.to_lowercase()).collect();
        assert_eq!(normalized.len(), NAME_POOL.len());
        assert_eq!(
            normalized.iter().cloned().collect::<HashSet<_>>().len(),
            NAME_POOL.len()
        );
        assert!(NAME_POOL.len() >= 24);
        assert_eq!(NAME_POOL[0], "Piko");
        assert_eq!(NAME_POOL[1], "Keno");
        assert_eq!(NAME_POOL[23], "Indigo");
    }

    #[test]
    fn automatic_names_skip_occupied_base_names() {
        let allocation = next_available(&["Piko", "Keno", "Tavi"], &["Keno"], 1);
        assert_eq!(allocation.0, "Tavi");
        assert_eq!(allocation.1, 3);
    }

    #[test]
    fn automatic_names_fall_back_to_base_only_after_pool_is_full() {
        let allocation = next_available(&["Piko", "Keno"], &["Piko", "Keno"], 1);
        assert_eq!(allocation.0, "Keno");
        assert_eq!(allocation.1, 2);
    }

    #[test]
    fn numbered_fallback_is_keno_2_when_entire_pool_is_taken() {
        let taken: Vec<String> = NAME_POOL.iter().map(|name| (*name).to_string()).collect();
        let (base, next) = next_available(NAME_POOL, &taken, 1);
        assert_eq!(base, "Keno");
        assert_eq!(next, 2);
        assert_eq!(unique_display_name(&base, &taken), "Keno 2");
        assert_eq!(allocate_callsign(&taken, 1).0, "Keno 2");
    }

    #[test]
    fn display_name_matching_is_unicode_aware() {
        // `caseInsensitiveCompare` parity: ASCII-only comparison cannot see
        // that `Möbius` and `möbius` are the same display name.
        assert!(display_names_equal("Möbius", "möbius"));
        assert!(display_names_equal("Keno", "KENO"));
        assert!(!display_names_equal("Keno", "Keno 2"));
        assert!(!display_names_equal("Möbius", "Mobius"));
    }

    #[test]
    fn spawn_ceilings_match_swift() {
        assert_eq!(GLOBAL_SPAWN_CEILING, 12);
        assert_eq!(PEER_SPAWN_DEPTH_CEILING, 3);
        assert_eq!(MAX_AGENT_NAME_LENGTH, 80);
    }
}
