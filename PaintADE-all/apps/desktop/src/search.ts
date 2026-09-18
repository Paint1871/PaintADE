/// Port of `FuzzyMatcher.swift`: fzf-style fuzzy ranking for the dock command
/// search. Greedy subsequence prefilter, then scored alignment (match +16,
/// gap penalties, word-boundary and consecutive bonuses, first-char x2).
/// Candidates are matched pre-folded (diacritic/case/width insensitive).

export function fold(value: string): string {
  // NFKD strips width/compatibility forms; the mark class strips diacritics;
  // lowercase approximates Unicode case folding for the English catalog.
  return value.normalize("NFKD").replace(/\p{M}/gu, "").toLowerCase();
}

/// Score of `query` against `candidate`, or null when the query is not a
/// subsequence. Empty queries score every candidate at 0.
export function fuzzyScore(query: string, candidate: string): number | null {
  const q = [...fold(query)];
  const c = [...fold(candidate)];
  if (q.length === 0) return 0;

  // Phase 1: O(n) greedy subsequence prefilter.
  let j = 0;
  for (const qc of q) {
    while (j < c.length && c[j] !== qc) j += 1;
    if (j === c.length) return null;
    j += 1;
  }

  // Phase 2: greedy alignment with bonuses; every skipped candidate
  // character costs a gap point so scattered matches rank below
  // contiguous ones.
  let total = 0;
  let gaps = 0;
  let ci = 0;
  let consecutive = 0;
  for (let qi = 0; qi < q.length; qi += 1) {
    while (c[ci] !== q[qi]) {
      consecutive = 0;
      gaps += 1;
      ci += 1;
    }
    let bonus = 16;
    if (qi === 0) bonus *= 2;
    if (consecutive > 0) bonus += 4;
    const prev = ci === 0 ? undefined : c[ci - 1];
    if (ci === 0 || prev === " " || prev === "-" || prev === "_" || prev === "·") {
      bonus += 8; // word boundary
    } else if (prev !== undefined && !/\p{L}/u.test(prev)) {
      bonus += 8; // non-word predecessor
    }
    total += bonus;
    consecutive += 1;
    ci += 1;
  }
  return total - gaps;
}

/// Best-first ordering; ties keep catalog order (CommandCenterPopup.sort).
export function fuzzyRank<T>(query: string, items: T[], title: (item: T) => string): T[] {
  if (fold(query).length === 0) return items.slice();
  const scored: { item: T; score: number; order: number }[] = [];
  items.forEach((item, order) => {
    const score = fuzzyScore(query, title(item));
    if (score !== null) scored.push({ item, score, order });
  });
  scored.sort((a, b) => b.score - a.score || a.order - b.order);
  return scored.map((entry) => entry.item).slice(0, 50);
}
