import Foundation

/// A structured command parsed from a voice (or text) instruction.
enum VoiceIntent: Equatable {
    case open(providerID: String?, name: String?)
    case openBrowser
    case showDesk(WorkspaceDeskPage)
    case focus(name: String)
    case sendTask(name: String, text: String)
    /// "Tell them to …" — address the most recently focused/open agent.
    case sendTaskToFocused(text: String)
    /// Save a workspace note. Agent-directed "tell X to remember …" stays a send.
    case remember(text: String)
    case close(name: String)
    case status(name: String?)
    case showAll
    /// Legacy compatibility intent; VoiceCoordinator refuses it in peer mode.
    case setLead(name: String)
    /// "What did Rocky report?" / collect
    case boardCollect(name: String)
    /// "Board status" / "Who is working?"
    case boardStatus
    /// "Rocky is done: …" user-origin board result
    case boardUserResult(name: String, status: BoardResultStatus, text: String)
}

/// Social speech that is not a command.
enum SmallTalkKind: Equatable {
    case greeting
    case thanks(String?)
    case praise
    case farewell
    case identity
    case help
}

/// The full classification of an utterance.
enum ParseResult: Equatable {
    case intent(VoiceIntent)
    case smallTalk(SmallTalkKind)
    case incomplete
    case none
}

/// An English-first keyword/heuristic parser for agent commands, with German
/// aliases retained for backward-compatible speech recognition. It handles
/// polite wrappers ("Could you ask …"), recipients anywhere in the sentence,
/// and fuzzy name matching including Kölner phonetics ("Ski" → Skye). It is
/// deliberately not full NLU — anything it cannot resolve deterministically
/// falls through to the LLM router.
///
/// `knownNames` are the names of the currently open windows; they are matched
/// in addition to the built-in `namePool`, so custom-named agents understand
/// commands too.
enum IntentParser {
    /// Classify a full utterance: command intent, small talk, an incomplete
    /// (cut-off) sentence, or nothing.
    static func parseResult(_ rawText: String, knownNames: [String] = []) -> ParseResult {
        let original = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = original.lowercased()
        let words = text
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        guard !words.isEmpty else { return .none }

        if isIncomplete(words: words) { return .incomplete }
        if let smallTalk = parseSmallTalk(text: text, words: words, knownNames: knownNames) {
            return .smallTalk(smallTalk)
        }
        if let intent = parseIntent(original, text: text, words: words, knownNames: knownNames) {
            return .intent(intent)
        }
        return .none
    }

    /// Compatibility shim: the command intent of an utterance, if any.
    static func parse(_ rawText: String, knownNames: [String] = []) -> VoiceIntent? {
        if case .intent(let intent) = parseResult(rawText, knownNames: knownNames) {
            return intent
        }
        return nil
    }

    // MARK: - Cut-off sentences

    /// Trailing function words mean the recording (or the user) stopped mid
    /// sentence: "Could you ask Chase to …" Prepositions that double as
    /// separable verb prefixes (zu, an, auf, …) are deliberately NOT included.
    private static let incompleteEndings: Set<String> = [
        "die", "der", "das", "den", "dem", "des", "eine", "einen", "einer", "eines", "ein",
        "the", "a", "an", "that", "and", "or", "because", "if", "he", "she", "it",
        "dass", "daß", "und", "oder", "sowie", "weil", "wenn", "er", "sie", "es",
    ]

    private static func isIncomplete(words: [String]) -> Bool {
        if words.count >= 3 && incompleteEndings.contains(words.last ?? "") {
            return true
        }
        // "Gib Rocky die Aufgabe" / "… Aufgabe geben" without a real body
        // (no dass/soll/zu + verb) — user stopped after the scaffolding.
        if words.count >= 3,
           words.contains(where: { sendTriggers.contains($0) }),
           (words.last == "aufgabe" || words.last == "auftrag"
            || (words.count >= 2 && taskScaffoldWords.contains(words[words.count - 1])
                && ["die", "eine", "den", "einen"].contains(words[words.count - 2]))) {
            let hasBodyMarker = words.contains(where: {
                $0 == "dass" || $0 == "daß" || $0 == "soll" || $0 == "sollte"
                    || $0 == "sollen" || $0 == "should" || $0 == "could" || $0 == "would" || $0 == "to"
            })
            // "zu recherchieren" counts as body
            let hasZuInfinitive: Bool = {
                guard let zu = words.firstIndex(of: "zu"), zu + 1 < words.count else { return false }
                return isInfinitive(words[zu + 1])
            }()
            return !hasBodyMarker && !hasZuInfinitive
        }
        return false
    }

    // MARK: - Small talk

    private static let greetingWords: Set<String> = ["hello", "hallo", "hi", "hey", "moin", "servus", "hallöchen"]
    private static let greetingPhrases = ["good morning", "good afternoon", "good evening", "guten morgen", "guten tag", "guten abend", "tag auch", "grüß dich", "grüß gott"]
    private static let thanksWords: Set<String> = ["danke", "dankeschön", "dankeeschön", "merci", "thanks", "thank", "thx"]
    private static let thanksPhrases = ["thank you", "thanks a lot", "vielen dank", "danke dir", "besten dank"]
    private static let praiseWords: Set<String> = ["great", "awesome", "super", "klasse", "toll", "perfekt", "top", "cool", "stark", "brav", "gut"]
    private static let praisePhrases = ["well done", "nice work", "great job", "gut gemacht", "sehr gut", "gut so"]
    private static let farewellWords: Set<String> = ["goodbye", "bye", "tschüss", "tschau", "ciao", "tschö"]
    private static let farewellPhrases = ["see you", "see you later", "good night", "auf wiedersehen", "bis gleich", "bis später", "bis dann", "gute nacht"]
    private static let identityPhrases = ["who are you", "what are you", "what is your name", "who am i talking to", "wer bist du", "was bist du", "wie heißt du", "wer ist da"]
    private static let helpWords: Set<String> = ["hilfe", "help"]
    private static let helpPhrases = ["what can you do", "how do you work", "what can i say", "how does this work", "was kannst du", "wie funktionierst du", "wie funktioniert das", "was kann ich sagen", "wie geht das"]

    private static func parseSmallTalk(text: String, words: [String], knownNames: [String]) -> SmallTalkKind? {
        // A command trigger beats small talk ("Sag Chase danke" sends a task).
        let hasTrigger = words.contains(where: { allTriggerWords.contains($0) })
        let hasThanks = words.contains(where: { thanksWords.contains($0) })
            || thanksPhrases.contains(where: { text.contains($0) })
        if hasThanks, !hasTrigger, words.count <= 6 {
            // "Danke Chase" thanks without yanking focus.
            return .thanks(findName(in: words, knownNames: knownNames))
        }
        guard !hasTrigger, words.count <= 5 else { return nil }
        // A resolved name means the utterance addresses an agent ("Hallo
        // Marshall" focuses), not the app.
        guard findName(in: words, knownNames: knownNames) == nil else { return nil }

        if words.contains(where: { greetingWords.contains($0) })
            || greetingPhrases.contains(where: { text.contains($0) }) { return .greeting }
        if words.contains(where: { praiseWords.contains($0) })
            || praisePhrases.contains(where: { text.contains($0) }) { return .praise }
        if words.contains(where: { farewellWords.contains($0) })
            || farewellPhrases.contains(where: { text.contains($0) }) { return .farewell }
        if identityPhrases.contains(where: { text.contains($0) }) { return .identity }
        if words.contains(where: { helpWords.contains($0) })
            || helpPhrases.contains(where: { text.contains($0) }) { return .help }
        return nil
    }

    // MARK: - Intents

    private static func parseIntent(_ original: String, text: String, words: [String], knownNames: [String]) -> VoiceIntent? {
        // Board product intents before generic send/status (avoid "fertig" collision).
        if let intent = parseBoardIntent(original, text: text, words: words, knownNames: knownNames) {
            return intent
        }
        if let intent = parseSendTask(original, words: words, knownNames: knownNames) { return intent }
        if let intent = parseRemember(original, text: text, words: words) { return intent }
        if let intent = parseDesk(text: text, words: words) { return intent }
        if browserWords.contains(where: { words.contains($0) }) { return .openBrowser }
        if let intent = parseOpen(words: words, knownNames: knownNames) { return intent }
        if let intent = parseClose(words: words, knownNames: knownNames) { return intent }
        if let intent = parseShowAll(text: text, words: words, knownNames: knownNames) { return intent }
        if let intent = parseFocus(words: words, knownNames: knownNames) { return intent }
        if let intent = parseStatus(text: text, words: words, knownNames: knownNames) { return intent }
        if let intent = parseBareName(words: words, knownNames: knownNames) { return intent }
        return nil
    }

    /// Board orchestration voice (collect / lead / status / user result).
    private static func parseBoardIntent(
        _ original: String,
        text: String,
        words: [String],
        knownNames: [String]
    ) -> VoiceIntent? {
        // Board overview
        if text.contains("board-status") || text.contains("board status")
            || text.contains("wer arbeitet") || text == "board"
            || (words.contains("board") && (words.contains("status") || words.contains("übersicht") || words.contains("uebersicht"))) {
            return .boardStatus
        }

        // User-origin result: "Rocky ist fertig: summary" / "Rocky fertig: …"
        if let colon = original.firstIndex(of: ":") {
            let head = String(original[..<colon]).trimmingCharacters(in: .whitespaces)
            let body = String(original[original.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !body.isEmpty {
                let headLower = head.lowercased()
                let headWords = headLower
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    .map(String.init)
                let status: BoardResultStatus?
                if headWords.contains("fertig") || headWords.contains("done") {
                    status = .done
                } else if headWords.contains("blockiert") || headWords.contains("blocked") {
                    status = .blocked
                } else if headWords.contains("fehlgeschlagen") || headWords.contains("failed") {
                    status = .failed
                } else {
                    status = nil
                }
                if let status,
                   let name = headWords.first(where: {
                       matchName($0, knownNames: knownNames) != nil
                   }).flatMap({ matchName($0, knownNames: knownNames) })
                    ?? knownNames.first(where: { headLower.contains($0.lowercased()) }) {
                    return .boardUserResult(name: name, status: status, text: body)
                }
            }
        }

        // Collect: "was hat Rocky gemeldet" / "collect Rocky" / "ergebnis von Rocky"
        if words.contains("collect")
            || words.contains("gemeldet")
            || (words.contains("ergebnis") && words.contains(where: { $0 == "von" || $0 == "von" }))
            || text.contains("was hat") {
            if let name = firstKnownName(in: words, knownNames: knownNames)
                ?? knownNames.first(where: { text.contains($0.lowercased()) }) {
                return .boardCollect(name: name)
            }
        }

        // Board lead: only explicit elect language — not a focus command.
        let electVerb = words.contains(where: {
            ["mach", "mache", "machen", "wird", "setze", "setz"].contains($0)
        })
        let electPhrase = text.contains("zum lead") || text.contains("als lead")
            || text.contains("als orchestrator") || text.contains("ist lead")
            || text.contains("führt") || text.contains("fuehrt")
        if electVerb || electPhrase {
            if words.contains("lead") || words.contains("orchestrator") || electPhrase {
                if let name = firstKnownName(in: words, knownNames: knownNames)
                    ?? knownNames.first(where: { text.contains($0.lowercased()) }) {
                    return .setLead(name: name)
                }
            }
        }
        return nil
    }

    private static func firstKnownName(in words: [String], knownNames: [String]) -> String? {
        for w in words {
            if let m = matchName(w, knownNames: knownNames) { return m }
        }
        return nil
    }

    private static func matchName(_ token: String, knownNames: [String]) -> String? {
        // Reuse open-window resolution if available as private — fuzzy via known list.
        let needle = token.lowercased()
        if let exact = knownNames.first(where: { $0.lowercased() == needle }) { return exact }
        if let prefix = knownNames.first(where: { $0.lowercased().hasPrefix(needle) && needle.count >= 3 }) {
            return prefix
        }
        return Phonetics.resolve(token, in: knownNames)
    }

    /// Send-task triggers include common English commands plus German verb
    /// families retained as speech aliases. Deliberately EXCLUDES declarative
    /// forms like "gibt"/"gab" (a status question is not a task).
    private static let sendTriggers: Set<String> = [
        // sagen
        "sag", "sage", "sagt", "sagen", "sagst", "sagte", "sagten", "gesagt",
        // schicken
        "schick", "schicke", "schickst", "schickt", "schicken", "schickte", "geschickt",
        // geben (incl. the "die Aufgabe geben" construction)
        "gib", "gebe", "gebt", "geben",
        // tippen / reintippen / eintippen
        "tipp", "tippe", "tippst", "tippt", "tippen", "tippte", "getippt",
        "reintippen", "eintippen", "lostippen",
        // English
        "ask", "tell", "send",
    ]

    private static let openTriggers: Set<String> = [
        "öffne", "offne", "open", "launch", "starte", "start", "erstelle", "create", "neuer", "neue", "new",
    ]
    /// Exact spoken/typed variants only. The browser is an app-level canvas
    /// card, not a Provider, so it must never fall through to the Codex
    /// default-provider path in `parseOpen`.
    private static let browserWords: Set<String> = ["browser", "webbrowser", "browzer", "brower"]
    private static let closeTriggers: Set<String> = [
        "schließe", "schliesse", "close", "beende", "beenden", "stoppe", "stop", "kill",
    ]
    private static let focusTriggers: Set<String> = [
        "fokussiere", "fokus", "focus", "select", "vorne", "front", "bring", "bringe",
        "wechsle", "wechsel", "switch", "zeig", "show", "vordergrund",
        "hol", "hole", "holen", "ran", "her", "herholen",
    ]
    private static let statusTriggers: Set<String> = [
        "status", "macht", "doing", "working", "done", "complete", "completed", "fertig", "finished",
        "tut", "tun", "arbeitet", "woran", "beschäftigt", "fortschritt",
    ]

    /// Every trigger word, used to keep small talk from swallowing commands.
    private static let allTriggerWords: Set<String> = {
        var all = sendTriggers
        all.formUnion(openTriggers)
        all.formUnion(closeTriggers)
        all.formUnion(focusTriggers)
        all.formUnion(statusTriggers)
        all.insert("mach")
        all.insert("mache")
        return all
    }()

    private static func parseSendTask(_ original: String, words: [String], knownNames: [String]) -> VoiceIntent? {
        // Locate the trigger. Separable verbs ("Du tippst das bei Chase rein")
        // are recognized as prefix + tippen-form anywhere in the sentence.
        var triggerIndex = words.firstIndex(where: { sendTriggers.contains($0) })
        if triggerIndex == nil {
            let prefixes: Set<String> = ["rein", "ein", "los"]
            let tippForms: Set<String> = ["tipp", "tippe", "tippst", "tippt", "tippen", "getippt"]
            if words.contains(where: { prefixes.contains($0) }),
               let tippIndex = words.firstIndex(where: { tippForms.contains($0) }) {
                triggerIndex = tippIndex
            }
        }
        guard let triggerIndex, triggerIndex + 1 < words.count else { return nil }

        // Pass A — scan forward from the trigger. Prefer OPEN agents, then the
        // name pool. Two-word open names ("Rocky Dean") beat a single-word
        // pool hit on the first token alone.
        var sawPronoun = false
        var firstContentIndex: Int?
        var name: String?
        var nameIndex: Int?
        /// Exclusive end index of the recipient span (for task slicing after
        /// multi-word names).
        var nameEndIndex: Int?
        var i = triggerIndex + 1
        while i < words.count {
            let word = words[i]
            if pronouns.contains(word) { sawPronoun = true; i += 1; continue }
            if stopWords.contains(word) { i += 1; continue }
            if firstContentIndex == nil { firstContentIndex = i }
            // Multi-word open-agent name first (knownNames only).
            if i + 1 < words.count,
               let multi = resolveMultiWordName(words[i], words[i + 1], knownNames: knownNames) {
                name = multi
                nameIndex = i
                nameEndIndex = i + 2
                break
            }
            if let match = resolveName(word, knownNames: knownNames) {
                name = match
                nameIndex = i
                nameEndIndex = i + 1
                break
            }
            i += 1
        }
        if name == nil, !sawPronoun, let firstContentIndex, firstContentIndex == triggerIndex + 1 {
            // Custom name only when it is the word right after the trigger —
            // and never treat pure scaffolding ("aufgabe") as a recipient.
            let candidate = words[firstContentIndex]
            if !taskScaffoldWords.contains(candidate) {
                name = capitalize(candidate)
                nameIndex = firstContentIndex
                nameEndIndex = firstContentIndex + 1
            }
        }

        // Pass B — the recipient may stand BEFORE the verb ("Kannst du bei
        // Marshall mal reintippen …", "… die Aufgabe geben"). Scan the whole
        // sentence, pool matches only (no custom fallback — arbitrary content
        // words must not become recipients at a distance).
        if name == nil {
            for (j, word) in words.enumerated() where j != triggerIndex {
                if pronouns.contains(word) { sawPronoun = true; continue }
                if stopWords.contains(word) { continue }
                if j + 1 < words.count,
                   let multi = resolveMultiWordName(word, words[j + 1], knownNames: knownNames) {
                    name = multi
                    nameIndex = j
                    nameEndIndex = j + 2
                    break
                }
                if let match = resolveName(word, knownNames: knownNames) {
                    name = match
                    nameIndex = j
                    nameEndIndex = j + 1
                    break
                }
            }
        }

        // Task text, in priority order:
        // 1. leftmost connector ("er soll", "dass", "to", …),
        // 2. recipient BEFORE verb → everything after the trigger,
        // 3. recipient right after the trigger → everything after the name,
        // 4. recipient later → the span between trigger and name.
        let triggerRange = wordRange(of: words[triggerIndex], in: original)
        var task = leftmostConnectorSlice(original) ?? ""

        if task.isEmpty, let nameIndex {
            if nameIndex < triggerIndex {
                // Recipient before the verb ("bei Marshall reintippen",
                // "die Aufgabe geben") — the task follows the trigger.
                if let triggerRange {
                    task = String(original[triggerRange.upperBound...])
                }
            } else if let nameRange = wordRange(of: words[nameIndex], in: original, from: triggerRange?.upperBound) {
                // For multi-word names, task starts after the LAST name token.
                let endIdx = nameEndIndex ?? (nameIndex + 1)
                let taskFrom: String.Index
                if endIdx > nameIndex + 1,
                   endIdx - 1 < words.count,
                   let endRange = wordRange(of: words[endIdx - 1], in: original, from: nameRange.lowerBound) {
                    taskFrom = endRange.upperBound
                } else {
                    taskFrom = nameRange.upperBound
                }
                if nameIndex > triggerIndex + 1, let triggerRange {
                    // Recipient named late: prefer the span between trigger
                    // and recipient ("Schick das gleiche Briefing an Skye"),
                    // but only if it actually carries content.
                    let between = String(original[triggerRange.upperBound..<nameRange.lowerBound])
                    let betweenWords = between
                        .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                        .map { String($0).lowercased() }
                    if betweenWords.contains(where: { !stopWords.contains($0) }) {
                        var b = between.trimmingCharacters(in: taskTrimSet)
                        // Drop the trailing preposition that marks the
                        // recipient. This strip lives ONLY here so separable
                        // prefixes survive elsewhere ("hör zu", "fang … an").
                        for suffix in [" an", " zu", " to"] where b.lowercased().hasSuffix(suffix) {
                            b = String(b.dropLast(suffix.count)).trimmingCharacters(in: taskTrimSet)
                            break
                        }
                        task = b
                    }
                }
                if task.isEmpty {
                    // Fallback: everything after the recipient
                    // ("schick Marshall die Tests schreiben",
                    //  "Gib dem Rocky den Ball").
                    task = String(original[taskFrom...])
                }
            }
        }

        if name == nil, sawPronoun {
            // "Sag ihm …" with no name: keep the text after the pronouns and
            // resolve the recipient to the focused agent at execution time.
            if task.isEmpty {
                task = textAfterTrigger(original, triggerWord: words[triggerIndex])
            }
            task = cleanTask(task)
            guard !task.isEmpty else { return nil }
            return .sendTaskToFocused(text: task)
        }

        guard let name else { return nil }
        task = cleanTask(task)
        // "Gib Rocky die Aufgabe" without actual work content — do not invent
        // a send. Caller falls through to incomplete / router / clarify.
        guard !task.isEmpty else { return nil }
        return .sendTask(name: name, text: task)
    }

    /// The task slice starting after the LEFTMOST connector in the sentence
    /// ("dass" beats "soll" when both occur: "… dass sie recherchieren soll …").
    private static func leftmostConnectorSlice(_ original: String) -> String? {
        let connectors = ["er solltest ", "er sollte ", "er sollten ", "er soll",
                          " solltest ", " sollte ", " sollen ", " soll ", " to ", "dass ", "daß "]
        var best: (lowerBound: String.Index, upperBound: String.Index, length: Int)?
        for connector in connectors {
            guard let range = original.range(of: connector, options: .caseInsensitive) else { continue }
            if best == nil
                || range.lowerBound < best!.lowerBound
                || (range.lowerBound == best!.lowerBound && connector.count > best!.length) {
                best = (range.lowerBound, range.upperBound, connector.count)
            }
        }
        guard let best else { return nil }
        return String(original[best.upperBound...])
    }

    /// For pronoun commands without a connector: everything after the trigger,
    /// minus leading pronouns/stop words ("Sag ihm die Tests" → "die Tests").
    private static func textAfterTrigger(_ original: String, triggerWord: String) -> String {
        guard let triggerRange = wordRange(of: triggerWord, in: original) else { return "" }
        var rest = String(original[triggerRange.upperBound...])
            .trimmingCharacters(in: .whitespaces)
        while let first = rest
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .first.map(String.init)?.lowercased(),
            pronouns.contains(first) || stopWords.contains(first),
            let range = rest.range(of: first, options: .caseInsensitive) {
            rest = String(rest[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        return rest
    }

    private static let taskTrimSet = CharacterSet(charactersIn: " ,.!?;:-–\"'")

    /// Trim a task slice: strip leading pronouns/fillers and task scaffolding
    /// ("die Aufgabe, …" — the recipient's CLI already knows it's a task),
    /// then reject slices that contain nothing but function words.
    private static func cleanTask(_ raw: String) -> String {
        var task = raw.trimmingCharacters(in: taskTrimSet)
        task = stripLeadingPronounsAndFillers(task)
        task = stripScaffolding(task)
        task = stripLeadingPronounsAndFillers(task) // again: "die Aufgabe, dass er … soll"
        // STT often invents a filler noun before pure scaffolding:
        // "gib Rocky Dean die Aufgabe" (Dean ≈ den/mal) → nothing left to send.
        task = stripOrphanBeforeBareScaffold(task)
        task = stripScaffolding(task)
        let rest = wordsOf(task).map { $0.lowercased() }
        if rest.isEmpty || !rest.contains(where: { !stopWords.contains($0) && !pronouns.contains($0) && !taskScaffoldWords.contains($0) }) {
            return ""
        }
        return task
    }

    private static let taskScaffoldWords: Set<String> = [
        "aufgabe", "aufgaben", "auftrag", "auftraege", "aufträge",
    ]

    /// If the slice is only `«orphan» die Aufgabe` / `eine Aufgabe`, drop it.
    /// Keeps real tasks like "Dean die Architektur prüfen".
    private static func stripOrphanBeforeBareScaffold(_ raw: String) -> String {
        let ws = wordsOf(raw)
        guard ws.count >= 2 else { return raw }
        let lower = ws.map { $0.lowercased() }
        // Exactly "X die/eine Aufgabe" with no further content.
        if lower.count == 3,
           (lower[1] == "die" || lower[1] == "eine" || lower[1] == "den" || lower[1] == "einen"),
           taskScaffoldWords.contains(lower[2]) {
            return ""
        }
        // "die/eine Aufgabe" alone
        if lower.count == 2,
           (lower[0] == "die" || lower[0] == "eine" || lower[0] == "den" || lower[0] == "einen"),
           taskScaffoldWords.contains(lower[1]) {
            return ""
        }
        return raw
    }

    private static func stripLeadingPronounsAndFillers(_ raw: String) -> String {
        var task = raw
        for _ in 0..<2 {
            guard let first = firstWord(of: task)?.lowercased() else { break }
            guard leadingPronouns.contains(first),
                  let range = task.range(of: first, options: .caseInsensitive) else { break }
            task = task[range.upperBound...].trimmingCharacters(in: taskTrimSet)
        }
        while let first = firstWord(of: task)?.lowercased() {
            if leadingFillers.contains(first),
               let range = task.range(of: first, options: .caseInsensitive) {
                task = task[range.upperBound...].trimmingCharacters(in: taskTrimSet)
                continue
            }
            if first == "zu" {
                let ws = wordsOf(task)
                if ws.count >= 2 && isInfinitive(ws[1]),
                   let range = task.range(of: first, options: .caseInsensitive) {
                    task = task[range.upperBound...].trimmingCharacters(in: taskTrimSet)
                    continue
                }
            }
            if first == "dass" || first == "daß",
               let range = task.range(of: first, options: .caseInsensitive) {
                task = task[range.upperBound...].trimmingCharacters(in: taskTrimSet)
                continue
            }
            break
        }
        return task
    }

    private static let taskScaffolds = [
        "die aufgabe", "eine aufgabe", "den auftrag", "einen auftrag",
        "die aufgaben", "den job", "einen job",
    ]

    /// Strip task scaffolding ("die Aufgabe, …" / "den Auftrag zu …") — but
    /// only on a word boundary, so "die Aufgabenliste" survives untouched.
    private static func stripScaffolding(_ raw: String) -> String {
        var task = raw
        while true {
            let lower = task.lowercased()
            guard let scaffold = taskScaffolds.first(where: { s in
                guard lower.hasPrefix(s) else { return false }
                let after = task.index(task.startIndex, offsetBy: s.count)
                return after >= task.endIndex || !task[after].isLetter
            }) else { break }
            task = String(task.dropFirst(scaffold.count)).trimmingCharacters(in: taskTrimSet)
        }
        return task
    }

    private static let leadingPronouns: Set<String> = ["er", "sie", "es", "du", "ihr", "ihn", "ihm"]
    private static let leadingFillers: Set<String> = [
        "bitte", "mal", "doch", "ruhig", "einfach", "kurz", "halt", "eben",
        "einmal", "zwar", "und", "noch", "schon", "zuerst", "jetzt", "gleich", "nämlich",
    ]

    private static func isInfinitive(_ word: String) -> Bool {
        let w = word.lowercased()
        return w.hasSuffix("en") || w.hasSuffix("ern") || w.hasSuffix("eln") || w.hasSuffix("ieren")
    }

    private static func firstWord(of s: String) -> String? {
        wordsOf(s).first
    }

    private static func wordsOf(_ s: String) -> [String] {
        s.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    private static func parseOpen(words: [String], knownNames: [String]) -> VoiceIntent? {
        let machTrigger = words.contains(where: { $0 == "mach" || $0 == "mache" })
        guard words.contains(where: { openTriggers.contains($0) }) || machTrigger else { return nil }

        // Match provider ids/labels as whole words only, so an unrelated word
        // that merely contains one (e.g. "qwentool") does not select a provider.
        // A bare "terminal" noun resolves to the plain shell — it must never
        // fall through to the nil → providers[0] (Codex) fallback.
        let realProviderID = providers.first { p in
            words.contains(p.id) || words.contains(p.label.lowercased())
        }?.id
            ?? words.compactMap({ SpeechVocabulary.providerWordAliases[$0] }).first
        let terminalNoun = words.contains("terminal")
        let providerID = realProviderID ?? (terminalNoun ? Provider.plainTerminal.id : nil)

        var name: String?
        let nameKeys = ["namens", "named", "genannt", "called"]
        if let keyIndex = words.firstIndex(where: { nameKeys.contains($0) }), keyIndex + 1 < words.count {
            name = capitalize(words[keyIndex + 1])
        } else if let asIndex = words.firstIndex(where: { $0 == "als" || $0 == "as" }), asIndex + 1 < words.count {
            name = capitalize(words[asIndex + 1])
        }

        // "mach"/"mache" only counts as an open command with an explicit name,
        // an agent noun, a genuine terminal request ("mach EIN Terminal auf"),
        // or a provider that IS the launch target — i.e. the last content
        // word ("mach codex auf"), not a modifier ("Mach den Codex-ORDNER
        // auf"). So "mach das IM Terminal" (referential) and "mach Chase
        // links groß" (layout) do not open stray windows either.
        if machTrigger, !words.contains(where: { openTriggers.contains($0) }) {
            let agentNouns = ["agent", "agenten", "agents"]
            let terminalLaunch = terminalNoun
                && (words.contains("ein") || words.contains("neues") || words.contains("neuen") || words.contains("neuer"))
            let providerWordIndex = words.firstIndex { w in
                providers.contains { p in p.id == w || p.label.lowercased() == w }
            }
            var providerIsTarget = false
            if realProviderID != nil, let idx = providerWordIndex {
                let rest = words[(idx + 1)...]
                providerIsTarget = !rest.contains { !stopWords.contains($0) }
            }
            let allowed = name != nil
                || words.contains(where: { agentNouns.contains($0) })
                || terminalLaunch
                || providerIsTarget
            if !allowed { return nil }
        }

        // "Starte Chase" / "open Skye": an open trigger plus an agent name (no
        // provider, no explicit naming) addresses that agent — focus its window
        // if it is open, otherwise open a window under that name.
        if providerID == nil, name == nil {
            let reserved = openTriggers.union(["mach", "mache"])
            for word in words where !stopWords.contains(word) && !reserved.contains(word) {
                if let openName = knownNames.first(where: { $0.lowercased() == word }) {
                    return .focus(name: openName)
                }
                if let poolName = recognizedNamePool.first(where: { $0.lowercased() == word }) {
                    return .open(providerID: nil, name: poolName)
                }
                break // only the first content word counts
            }
        }
        return .open(providerID: providerID, name: name)
    }

    private static func parseRemember(
        _ original: String,
        text: String,
        words: [String]
    ) -> VoiceIntent? {
        if words.contains(where: { sendTriggers.contains($0) }) { return nil }
        let prefixes = [
            "remember that ",
            "remember: ",
            "remember ",
            "save a note ",
            "note to self ",
            "merk dir dass ",
            "merk dir: ",
            "merk dir ",
            "merke dir ",
            "notiere: ",
            "notiere ",
        ]
        for prefix in prefixes where text.hasPrefix(prefix) {
            guard original.count >= prefix.count else { continue }
            let body = String(original.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard body.count >= 8 else { return nil }
            return .remember(text: body)
        }
        return nil
    }

    private static func parseDesk(text: String, words: [String]) -> VoiceIntent? {
        if text.contains("mission control")
            || text.contains("activity overview")
            || text.contains("workspace overview") {
            return .showDesk(.team)
        }
        if text.contains("sticky note")
            || text.contains("scratchpad")
            || text.contains("scratch pad") {
            return .showDesk(.note)
        }
        if text.contains("memory browser")
            || text.contains("shared memory")
            || text.contains("shared brain")
            || (words.contains("memory") && words.contains(where: { ["open", "show", "zeig", "zeige"].contains($0) })) {
            return .showDesk(.memory)
        }
        if text.contains("progress list")
            || text.contains("show progress")
            || text.contains("open progress")
            || (words.contains("checklist") && words.contains(where: { ["open", "show", "zeig", "zeige"].contains($0) })) {
            return .showDesk(.progress)
        }
        return nil
    }

    private static func parseClose(words: [String], knownNames: [String]) -> VoiceIntent? {
        guard words.contains(where: { closeTriggers.contains($0) }) else { return nil }
        guard let name = findName(in: words, knownNames: knownNames) else { return nil }
        return .close(name: name)
    }

    private static func parseShowAll(text: String, words: [String], knownNames: [String]) -> VoiceIntent? {
        let phrases = [
            "all agents", "which agents are open", "what agents are open", "what agents are running",
            "who is here", "who is open", "alle agenten", "wer läuft", "wer laeuft", "who is running",
            "show all", "zeig alle", "alle laufenden", "agents laufen", "agenten laufen",
            "which agents", "welche agents", "welche agenten", "wer ist da", "überblick",
        ]
        if phrases.contains(where: { text.contains($0) }) { return .showAll }
        let hasShow = words.contains(where: { ["zeig", "zeige", "show"].contains($0) })
        let hasAll = words.contains(where: { ["alle", "all"].contains($0) })
        // Only when no agent is addressed — otherwise "Zeig mir alle Fenster
        // von Chase" must stay a focus command.
        if hasShow && hasAll && findName(in: words, knownNames: knownNames) == nil {
            return .showAll
        }
        return nil
    }

    private static func parseFocus(words: [String], knownNames: [String]) -> VoiceIntent? {
        guard words.contains(where: { focusTriggers.contains($0) }) else { return nil }
        guard let name = findName(in: words, knownNames: knownNames) else { return nil }
        return .focus(name: name)
    }

    private static func parseStatus(text: String, words: [String], knownNames: [String]) -> VoiceIntent? {
        let matches = words.contains(where: { statusTriggers.contains($0) })
            || text.contains("was macht")
            || text.contains("wie ist")
            || text.contains("wie weit")
            || text.contains("what is")
            || text.contains("what's")
            || text.contains("what does")
            || text.contains("how is")
            || text.contains("how far")
        guard matches else { return nil }
        return .status(name: findName(in: words, knownNames: knownNames))
    }

    /// Least-specific rule, therefore last in the cascade: a transcript that is
    /// nothing but an agent name (plus fillers like "bitte") focuses that agent.
    /// "Chase" → focus Chase; "Sky bitte" → focus Skye; "hey Marshall" → focus Marshall.
    private static func parseBareName(words: [String], knownNames: [String]) -> VoiceIntent? {
        // A window whose name collides with a filler/stop word ("Status",
        // "Hallo") stays addressable: an exact open-name hit wins first.
        if words.count <= 2,
           let exact = knownNames.first(where: { kn in words.contains(kn.lowercased()) }) {
            return .focus(name: exact)
        }
        let pool = recognizedNamePool + knownNames
        let meaningful = words.filter { !bareNameFillers.contains($0) && !stopWords.contains($0) }
        guard (1...2).contains(meaningful.count) else { return nil }
        guard let name = bareFuzzyMatch(meaningful[0], in: pool) else { return nil }
        // Two words must resolve to the same name ("Chase Skye" is ambiguous).
        if meaningful.count == 2, bareFuzzyMatch(meaningful[1], in: pool) != name {
            return nil
        }
        return .focus(name: name)
    }

    // MARK: - Name resolution

    /// Command/filler words that must never be mistaken for an agent name.
    private static let stopWords: Set<String> = [
        // focus/window
        "fokussiere", "fokus", "focus", "bring", "bringe", "vorne", "front", "wechsle", "wechsel",
        "switch", "select", "vordergrund", "hintergrund", "hol", "hole", "holen", "ran", "her", "herholen",
        // close
        "schließe", "schliesse", "close", "beende", "beenden", "stoppe", "stop", "kill",
        // open
        "öffne", "offne", "open", "launch", "starte", "start", "erstelle", "create", "neuer", "neue", "new",
        // send — all trigger forms
        "sag", "sage", "sagt", "sagen", "sagst", "sagte", "sagten", "gesagt",
        "schick", "schicke", "schickst", "schickt", "schicken", "schickte", "geschickt",
        "gib", "gebe", "gebt", "geben",
        "tipp", "tippe", "tippst", "tippt", "tippen", "tippte", "getippt",
        "reintippen", "eintippen", "lostippen", "rein", "ein", "los",
        "ask", "tell", "send",
        // status / showAll
        "zeig", "zeige", "show", "alle", "all", "agenten", "agents", "agent", "status",
        "working", "done", "complete", "completed", "macht", "doing", "fertig", "what", "which", "who", "are", "is", "does", "how", "was", "wer", "ist", "wie", "soll", "sollte", "sollten",
        "tut", "tun", "arbeitet", "woran", "beschäftigt", "fortschritt",
        // articles, prepositions, conjunctions
        "er", "to", "that", "should", "could", "would", "dass", "daß", "nach", "in", "on", "from", "with", "for", "von", "of", "bei", "über", "für",
        "den", "die", "das", "dem", "der", "des", "the", "ein", "einen", "eine", "a", "an",
        "auf", "zu", "und", "oder", "im", "am", "vorm",
        // name keys
        "namens", "named", "genannt", "called", "als", "as",
        // politeness / wrappers
        "bitte", "please", "running", "open", "here", "you", "your", "can", "do", "it", "they", "läuft", "laeuft", "gerade", "mal", "mir", "me", "my",
        "zum", "zur", "kannst", "kann", "könntest", "könnte", "würde", "würden", "würdest",
        "du", "dich", "dir", "uns", "einmal", "eben", "halt", "einfach", "doch", "ruhig",
        "zwar", "nämlich", "schnell", "kurz",
        // pronouns
        "ihm", "ihn", "ihr", "sie", "him", "her", "them", "it", "they",
        // fillers
        "hey", "ok", "okay",
    ]

    /// Fillers that may surround a bare-name invocation ("Sky bitte", "hey Marshall").
    private static let bareNameFillers: Set<String> = [
        "bitte", "please", "mal", "hey", "ok", "okay", "hi", "hallo", "hello", "jo", "yo", "ähm", "hmm",
    ]

    /// Pronouns that refer to the focused agent instead of naming one.
    private static let pronouns: Set<String> = [
        "er", "ihm", "ihn", "ihr", "sie", "him", "her", "them", "it", "they",
    ]

    /// Find the first word that names an agent. An exact hit on an open
    /// window name wins over everything (keeps custom names that collide with
    /// command words — "Status", "Start" — addressable); otherwise the first
    /// non-stop word that resolves against the pool (exact → edit distance →
    /// Kölner phonetics).
    private static func findName(in words: [String], knownNames: [String] = []) -> String? {
        for word in words {
            if let exact = knownNames.first(where: { $0.lowercased() == word }) {
                return exact
            }
        }
        for word in words {
            guard !stopWords.contains(word) else { continue }
            if let match = resolveName(word, knownNames: knownNames) {
                return match
            }
        }
        return nil
    }

    /// Tiered resolution: exact → Levenshtein → Kölner phonetics ("Ski" → Skye).
    /// Open windows (`knownNames`) win over the static name pool so a closed
    /// pool name like "Rocky" cannot steal the match when only other agents
    /// are actually open — wait: we still want "Rocky" to resolve when the
    /// user says Rocky and Rocky is open. Prefer open first, then pool.
    private static func resolveName(_ word: String, knownNames: [String] = []) -> String? {
        if let open = Phonetics.resolve(word, in: knownNames) {
            return open
        }
        return Phonetics.resolve(word, in: recognizedNamePool)
    }

    /// Exact two-token match against open agent names only ("Rocky Dean").
    private static func resolveMultiWordName(_ a: String, _ b: String, knownNames: [String]) -> String? {
        guard !knownNames.isEmpty else { return nil }
        let compound = "\(a) \(b)".lowercased()
        return knownNames.first { $0.lowercased() == compound }
    }

    /// Match a word against a pool of names: exact case-insensitive match
    /// first, otherwise the closest name within edit distance ≤ 2 (names of
    /// 6+ chars) or ≤ 1 (shorter names). Used by `WindowManager` to resolve
    /// spoken names against the actually open windows.
    static func fuzzyMatch(_ word: String, in pool: [String]) -> String? {
        let w = word.lowercased()
        guard w.count >= 2 else { return nil }
        if let exact = pool.first(where: { $0.lowercased() == w }) {
            return exact
        }
        var best: (name: String, distance: Int)?
        for name in pool {
            let distance = levenshtein(w, name.lowercased())
            let threshold = name.count >= 6 ? 2 : 1
            if distance <= threshold, distance < (best?.distance ?? Int.max) {
                best = (name, distance)
            }
        }
        return best?.name
    }

    /// Stricter fuzzy match for bare-name utterances (no trigger word present):
    /// only insertions/deletions are tolerated — the typical STT letter drop
    /// ("Sky" → Skye, "Marshal" → Marshall) — not substitutions, so unrelated
    /// words like "rockt" do not focus Rocky.
    private static func bareFuzzyMatch(_ word: String, in pool: [String]) -> String? {
        let w = word.lowercased()
        guard w.count >= 2 else { return nil }
        if let exact = pool.first(where: { $0.lowercased() == w }) {
            return exact
        }
        var best: (name: String, distance: Int)?
        for name in pool {
            let n = name.lowercased()
            guard isSubsequence(w, of: n) || isSubsequence(n, of: w) else { continue }
            let distance = levenshtein(w, n)
            let threshold = name.count >= 6 ? 2 : 1
            if distance <= threshold, distance < (best?.distance ?? Int.max) {
                best = (name, distance)
            }
        }
        return best?.name
    }

    /// True iff every character of `short` appears in `long` in order.
    private static func isSubsequence(_ short: String, of long: String) -> Bool {
        var iterator = long.makeIterator()
        for char in short {
            var found = false
            while let next = iterator.next() {
                if next == char {
                    found = true
                    break
                }
            }
            if !found { return false }
        }
        return true
    }

    /// Whole-word, case-insensitive range of `word` in `s`, optionally starting
    /// at `start`. Keeps a trigger/name from matching inside a longer word
    /// ("sag" in "Versage") or latching onto an earlier occurrence of a
    /// repeated word ("Chase, sag Chase …").
    private static func wordRange(of word: String, in s: String, from start: String.Index? = nil) -> Range<String.Index>? {
        s.range(
            of: "\\b\(NSRegularExpression.escapedPattern(for: word))\\b",
            options: [.regularExpression, .caseInsensitive],
            range: (start ?? s.startIndex)..<s.endIndex
        )
    }

    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        let m = a.count, n = b.count
        if m == 0 { return n }
        if n == 0 { return m }
        var previous = Array(0...n)
        var current = Array(repeating: 0, count: n + 1)
        for i in 1...m {
            current[0] = i
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(current[j - 1] + 1, previous[j] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[n]
    }

    private static func capitalize(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }
}
