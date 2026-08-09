import Foundation

/// Pure name-pool selection used before WindowManager's final uniqueness
/// suffix. Keeping this separate makes the allocation rule easy to test:
/// while any base callsign is free, an automatic agent gets that callsign;
/// numeric suffixes are only needed once the whole pool is occupied.
enum AgentNaming {
    static func nextAvailable(
        pool: [String],
        takenNames: [String],
        startingAt: Int
    ) -> (name: String, nextIndex: Int) {
        guard !pool.isEmpty else { return ("Agent", startingAt + 1) }

        let taken = Set(takenNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let start = ((startingAt % pool.count) + pool.count) % pool.count

        for offset in 0..<pool.count {
            let index = (start + offset) % pool.count
            let candidate = pool[index]
            if !taken.contains(candidate.lowercased()) {
                return (candidate, index + 1)
            }
        }

        // Every base name is occupied. WindowManager will turn this base into
        // the first available numbered variant (for example, "Keno 2").
        return (pool[start], start + 1)
    }
}
