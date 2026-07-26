import AppKit
import Foundation
import SQLite3

/// A tiny self-test harness (run with `PaintADE --selftest`) that verifies the
/// intent parser and the SQLite round-trip without launching the GUI.
enum SelfTest {
    static func run() -> Int32 {
        var passed = 0
        var failed = 0

        func check(_ name: String, _ condition: Bool) {
            if condition {
                passed += 1
                print("  PASS  \(name)")
            } else {
                failed += 1
                print("  FAIL  \(name)")
            }
        }

        print("IntentParser:")
        check("open codex named Chase (DE)",
              IntentParser.parse("Öffne einen Codex Agent namens Chase") == .open(providerID: "codex", name: "Chase"))
        check("open gemini without name (DE)",
              IntentParser.parse("starte gemini") == .open(providerID: "gemini", name: nil))
        check("open browser as bare typed command",
              IntentParser.parse("Browser") == .openBrowser)
        check("open browser by voice phrasing",
              IntentParser.parse("Öffne einen Browser") == .openBrowser)

        print("\nDesktop command bridge:")
        check("agent URL opens a validated provider with a task",
              DesktopCommand.parse(URL(string: "paintade://agent?provider=claude&name=Researcher&task=Find%20primary%20sources")!) ==
              .openAgent(providerID: "claude", name: "Researcher", task: "Find primary sources", sourceName: nil))
        check("task URL decodes target and task text",
              DesktopCommand.parse(URL(string: "paintade://task?to=Researcher&text=Summarize%20the%20findings")!) ==
              .sendTask(name: "Researcher", text: "Summarize the findings", sourceName: nil))
        check("browser URL accepts HTTPS research targets",
              DesktopCommand.parse(URL(string: "paintade://browser?url=https%3A%2F%2Fexample.com%2Fresearch")!) ==
              .openBrowser(url: URL(string: "https://example.com/research")!, sourceName: nil))
        check("browser URL retains encoded query parameters",
              DesktopCommand.parse(URL(string: "paintade://browser?url=https%3A%2F%2Fexample.com%2Fresearch%3Fq%3Dweltwirtschaft%26lang%3Dde")!) ==
              .openBrowser(url: URL(string: "https://example.com/research?q=weltwirtschaft&lang=de")!, sourceName: nil))
        check("browser URL retains optional activity source",
              DesktopCommand.parse(URL(string: "paintade://browser?source=Lead")!) ==
              .openBrowser(url: nil, sourceName: "Lead"))
        check("desktop bridge retains optional activity source",
              DesktopCommand.parse(URL(string: "paintade://task?to=Researcher&text=Summarize&source=Lead")!) ==
              .sendTask(name: "Researcher", text: "Summarize", sourceName: "Lead"))
        check("desktop bridge rejects unknown providers",
              DesktopCommand.parse(URL(string: "paintade://agent?provider=unknown&name=Nope")!) == nil)
        check("desktop bridge rejects unsafe browser schemes",
              DesktopCommand.parse(URL(string: "paintade://browser?url=file%3A%2F%2F%2Fetc%2Fpasswd")!) == nil)

        print("\nBrowser navigation:")
        check("plain browser text becomes a search",
              BrowserNavigation.resolve("swift appkit canvas")?.host == "www.google.com")
        check("browser keeps explicit HTTPS URLs",
              BrowserNavigation.resolve("https://example.com/research") == URL(string: "https://example.com/research"))
        check("browser rejects local-file URLs",
              BrowserNavigation.resolve("file:///etc/passwd") == nil)

        print("\nOrchestrator contract:")
        check("briefing names the local paintade command",
              OrchestratorBriefing.prompt.contains("`paintade agent") &&
              OrchestratorBriefing.prompt.contains("`paintade task"))
        check("briefing exposes browser and focus controls",
              OrchestratorBriefing.prompt.contains("`paintade browser") &&
              OrchestratorBriefing.prompt.contains("`paintade focus"))
        check("source-tree paintade client is executable",
              PaintADETooling.helperDirectory.map {
                  FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("paintade").path)
              } == true)

        print("\nAuto-arrange policy:")
        check("unknown auto-arrange policy stays manual",
              AutoArrangeMode.resolve("surprise") == .manual)
        check("all auto-arrange policies round-trip",
              AutoArrangeMode.allCases.allSatisfy { AutoArrangeMode.resolve($0.rawValue) == $0 })
        check("automatic policy is explicitly opt-in",
              AutoArrangeMode.defaultMode == .manual)

        print("\nProvider launch readiness:")
        var providerReadiness = ProviderLaunchReadiness()
        providerReadiness.configure(command: "codex")
        check("provider waits for shell output before launch", providerReadiness.receivedOutput() == .sendProviderCommand)
        check("provider does not become ready before command is sent", providerReadiness.receivedOutput() == .none)
        providerReadiness.providerCommandDidSend()
        check("provider becomes ready only after provider output", providerReadiness.receivedOutput() == .ready)
        var shellReadiness = ProviderLaunchReadiness()
        shellReadiness.configure(command: nil)
        check("plain shell becomes ready on shell output", shellReadiness.receivedOutput() == .ready)

        print("\nProvider permission launch modes:")
        check("Codex YOLO explicitly marks the sandbox bypass", {
            let launch = providers.first { $0.id == "codex" }?.launchConfiguration(for: .yolo)
            return launch?.command?.contains("--dangerously-bypass-approvals-and-sandbox") == true &&
                launch?.badge?.contains("UNSANDBOXED") == true
        }())
        check("Claude Auto uses its scoped auto permission mode",
              providers.first { $0.id == "claude" }?.launchConfiguration(for: .automatic).command == "claude --permission-mode auto")
        check("Grok YOLO uses always approve",
              providers.first { $0.id == "grok" }?.launchConfiguration(for: .yolo).command == "grok --always-approve")
        check("Qwen YOLO uses its approval mode flag",
              providers.first { $0.id == "qwen" }?.launchConfiguration(for: .yolo).command == "qwen --approval-mode=yolo")
        check("OpenCode keeps its closest supported auto mode in YOLO",
              providers.first { $0.id == "opencode" }?.launchConfiguration(for: .yolo).command == "opencode --auto")
        check("unsupported Auto never guesses a Codex flag", {
            let launch = providers.first { $0.id == "codex" }?.launchConfiguration(for: .automatic)
            return launch?.command == "codex" && launch?.usesFallback == true
        }())
        check("plain terminal never receives provider permission flags",
              Provider.plainTerminal.launchConfiguration(for: .yolo).command == nil)
        check("permission modes safely resolve malformed persisted values",
              AgentPermissionMode.resolve("definitely-not-a-mode") == .normal)

        check("open claude named Editor (EN)",
              IntentParser.parse("open a claude agent named Editor") == .open(providerID: "claude", name: "Editor"))
        check("focus Chase (DE)",
              IntentParser.parse("fokussiere Chase") == .focus(name: "Chase"))
        check("focus Chase (DE, 'in den Fokus')",
              IntentParser.parse("Chase in den Fokus") == .focus(name: "Chase"))
        check("focus Chase (EN)",
              IntentParser.parse("focus Chase") == .focus(name: "Chase"))
        check("bring Chase nach vorne (DE)",
              IntentParser.parse("bring Chase nach vorne") == .focus(name: "Chase"))
        check("focus Skye via fuzzy 'Sky' (real transcript)",
              IntentParser.parse(" Fokussiere Sky.") == .focus(name: "Skye"))
        check("focus Marshall via fuzzy 'Marshal'",
              IntentParser.parse("fokussiere Marshal") == .focus(name: "Marshall"))
        check("close Chase does not misread 'close' as a name",
              IntentParser.parse("close Chase") == .close(name: "Chase"))
        check("sendTask (DE, 'er soll')",
              IntentParser.parse("Sag Chase, er soll die Architektur planen") == .sendTask(name: "Chase", text: "die Architektur planen"))
        check("sendTask (EN, 'to')",
              IntentParser.parse("tell Chase to plan the architecture") == .sendTask(name: "Chase", text: "plan the architecture"))
        check("sendTask (DE, no connector)",
              IntentParser.parse("schick Marshall die Tests schreiben") == .sendTask(name: "Marshall", text: "die Tests schreiben"))
        check("close Chase (DE)",
              IntentParser.parse("schließe Chase") == .close(name: "Chase"))
        check("close Chase (DE, 'beende')",
              IntentParser.parse("beende Chase") == .close(name: "Chase"))
        check("showAll (DE)",
              IntentParser.parse("zeig alle agenten") == .showAll)
        check("showAll (EN)",
              IntentParser.parse("show all agents") == .showAll)
        check("status Chase (DE)",
              IntentParser.parse("was macht Chase") == .status(name: "Chase"))
        check("status Chase (DE, 'wie ist')",
              IntentParser.parse("wie ist der Status von Chase") == .status(name: "Chase"))
        check("status without name (DE, 'wie ist')",
              IntentParser.parse("Wie ist der Status") == .status(name: nil))
        check("status all (DE)",
              IntentParser.parse("wer ist fertig") == .status(name: nil))
        check("provider only matched as whole word ('qwentool' is not Qwen)",
              IntentParser.parse("starte das qwentool") == .open(providerID: nil, name: nil))
        check("unrelated text returns nil",
              IntentParser.parse("guten morgen wie geht es dir") == nil)

        print("\nFuzzy name matching (custom pools):")
        check("exact match against open window names",
              IntentParser.fuzzyMatch("editor", in: ["Editor", "Research"]) == "Editor")
        check("letter drift resolves ('Edtor' -> Editor)",
              IntentParser.fuzzyMatch("Edtor", in: ["Editor", "Research"]) == "Editor")
        check("no near match returns nil",
              IntentParser.fuzzyMatch("xyz", in: ["Editor", "Research"]) == nil)

        print("\nBare names, pronouns & new phrasings:")
        check("bare name focuses (Chase)",
              IntentParser.parse("Chase") == .focus(name: "Chase"))
        check("bare name + filler, fuzzy (Sky bitte -> Skye)",
              IntentParser.parse("Sky bitte") == .focus(name: "Skye"))
        check("bare fillers only -> nil",
              IntentParser.parse("Ok bitte") == nil)
        check("two different bare names -> nil (ambiguous)",
              IntentParser.parse("Chase Skye") == nil)
        check("focus (DE, 'in den Vordergrund')",
              IntentParser.parse("Marshall in den Vordergrund") == .focus(name: "Marshall"))
        check("focus (DE, 'Fokus auf')",
              IntentParser.parse("Fokus auf Chase") == .focus(name: "Chase"))
        check("focus custom name via knownNames",
              IntentParser.parse("Fokus auf Orchestrator", knownNames: ["Orchestrator"]) == .focus(name: "Orchestrator"))
        check("sendTask (DE, recipient named late via 'an')",
              IntentParser.parse("Schick das gleiche Briefing an Skye") == .sendTask(name: "Skye", text: "das gleiche Briefing"))
        check("sendTask custom-name recipient stays positional",
              IntentParser.parse("schick Editor die Logs") == .sendTask(name: "Editor", text: "die Logs"))
        check("sendTask pronoun targets focused agent",
              IntentParser.parse("Sag ihm er soll warten") == .sendTaskToFocused(text: "warten"))
        check("sendTask strips task scaffolding ('die Aufgabe, …')",
              IntentParser.parse("Gib Marshall die Aufgabe, den Fehler im Login zu suchen") == .sendTask(name: "Marshall", text: "den Fehler im Login zu suchen"))
        check("sendTask strips 'die Aufgabe zu …' to the bare task",
              IntentParser.parse("Gebe Marshall die Aufgabe zu recherchieren") == .sendTask(name: "Marshall", text: "recherchieren"))
        check("sendTask scaffolding + dass-clause",
              IntentParser.parse("Gib Marshall die Aufgabe, dass er über Italien recherchiert") == .sendTask(name: "Marshall", text: "über Italien recherchiert"))
        check("scaffold strip respects word boundaries ('Aufgabenliste' survives)",
              IntentParser.parse("Sag Chase, er soll die Aufgabenliste kürzen") == .sendTask(name: "Chase", text: "die Aufgabenliste kürzen"))
        check("showAll (DE, 'zeig mir alle')",
              IntentParser.parse("Zeig mir alle") == .showAll)
        check("showAll (DE, 'Welche Agents laufen')",
              IntentParser.parse("Welche Agents laufen?") == .showAll)
        check("status (DE, trailing 'gerade')",
              IntentParser.parse("Was macht Chase gerade") == .status(name: "Chase"))
        check("open (DE, 'Mach einen … namens')",
              IntentParser.parse("Mach einen Claude-Agent namens Editor") == .open(providerID: "claude", name: "Editor"))
        check("'mach' without provider/name stays nil (no stray window)",
              IntentParser.parse("Mach Chase links gross") == nil)
        check("'mach' + hyphen-split provider stays nil (Codex-Ordner)",
              IntentParser.parse("Mach den Codex-Ordner auf") == nil)
        check("'zum' no longer misfocuses Zuma",
              IntentParser.parse("Bring zum Desktop") == nil)

        print("\nReview regressions:")
        check("separable verb survives ('hör zu' not stripped to 'hör')",
              IntentParser.parse("Sag Skye, hör zu") == .sendTask(name: "Skye", text: "hör zu"))
        check("separable verb survives ('fang damit an')",
              IntentParser.parse("Sag Chase, fang damit an") == .sendTask(name: "Chase", text: "fang damit an"))
        check("dative article skipped ('Gib dem Rocky den Ball')",
              IntentParser.parse("Gib dem Rocky den Ball") == .sendTask(name: "Rocky", text: "den Ball"))
        check("elliptical task 'das gleiche an Skye'",
              IntentParser.parse("Schick das gleiche an Skye") == .sendTask(name: "Skye", text: "das gleiche"))
        check("connector 'er sollte' not sliced mid-word",
              IntentParser.parse("Sag Chase, er sollte warten") == .sendTask(name: "Chase", text: "warten"))
        check("pronoun 'er' targets focused agent",
              IntentParser.parse("Sag, er soll warten") == .sendTaskToFocused(text: "warten"))
        check("showAll token rule yields to a named focus",
              IntentParser.parse("Zeig mir alle Fenster von Chase") == .focus(name: "Chase"))
        check("bare 'Das rockt' does not focus Rocky (substitution)",
              IntentParser.parse("Das rockt") == nil)
        check("colon trimmed from task (punctuated transcripts)",
              IntentParser.parse("Sag Chase: warte") == .sendTask(name: "Chase", text: "warte"))
        check("'Starte Chase' focuses the open window",
              IntentParser.parse("Starte Chase", knownNames: ["Chase"]) == .focus(name: "Chase"))
        check("'Starte Chase' opens under that name when closed",
              IntentParser.parse("Starte Chase") == .open(providerID: nil, name: "Chase"))
        check("custom name colliding with a command word stays addressable",
              IntentParser.parse("Fokus auf Status", knownNames: ["Status"]) == .focus(name: "Status"))

        print("\nNatural phrasings (real voice log, 2026-07-25):")
        check("polite focus ('Kannst du … in den Vordergrund holen?')",
              IntentParser.parse("Kannst du einmal Marshall in den Vordergrund holen?") == .focus(name: "Marshall"))
        check("cut-off sentence is detected as incomplete",
              IntentParser.parseResult("Kannst du einmal Chase die") == .incomplete)
        check("'Aufgabe geben' + 'dass … soll' (Ski -> Skye via phonetics)",
              IntentParser.parse("Kannst du einmal Ski bitte eine Aufgabe geben und zwar, dass sie recherchieren soll über Italien und den Wein?") == .sendTask(name: "Skye", text: "recherchieren soll über Italien und den Wein"))
        check("'Aufgabe geben zu …' (recipient before verb, zu-infinitive)",
              IntentParser.parse("Kannst du einmal Marshall die Aufgabe geben zu recherchieren über Italien?") == .sendTask(name: "Marshall", text: "recherchieren über Italien"))
        check("focus with trailing bitte",
              IntentParser.parse("Einmal Marshall in den Vordergrund holen bitte.") == .focus(name: "Marshall"))
        check("'bei X mal reintippen, dass …'",
              IntentParser.parse("Kannst du bei Marshall mal reintippen, dass er bitte über Italien recherchieren soll?") == .sendTask(name: "Marshall", text: "über Italien recherchieren soll"))
        check("'Sagt X, er soll …' (inflected sagen)",
              IntentParser.parse("Sagt Marshall, er soll Hallo sagen.") == .sendTask(name: "Marshall", text: "Hallo sagen"))
        check("greeting becomes small talk",
              IntentParser.parseResult("Hallo!") == .smallTalk(.greeting))

        print("\nSmall talk & social:")
        check("'Danke Chase' thanks without pulling focus",
              IntentParser.parseResult("Danke Chase") == .smallTalk(.thanks("Chase")))
        check("'Sag Chase danke' still sends a task (trigger beats thanks)",
              IntentParser.parse("Sag Chase danke") == .sendTask(name: "Chase", text: "danke"))
        check("'Kannst du mir einen Überblick geben' -> showAll",
              IntentParser.parse("Kannst du mir einen Überblick geben") == .showAll)
        check("'Hol X ran' focuses",
              IntentParser.parse("Hol Marshall ran") == .focus(name: "Marshall"))
        check("'Gibt es einen Fehler bei Chase?' is NOT a task (declarative gibt)",
              IntentParser.parse("Gibt es einen Fehler bei Chase?") == nil)

        print("\nCommand shortcuts (typed lane):")
        check("shortcut 'codex' opens Codex",
              ProviderShortcut.resolve("codex")?.id == "codex")
        check("shortcut 'agy' opens Gemini (via command)",
              ProviderShortcut.resolve("agy")?.id == "gemini")
        check("shortcut 'Terminal' opens a plain shell",
              ProviderShortcut.resolve("Terminal")?.id == "terminal")
        check("shortcut 'zsh' opens a plain shell",
              ProviderShortcut.resolve("zsh")?.id == "terminal")
        check("sentences are not shortcuts ('sag chase codex')",
              ProviderShortcut.resolve("sag chase codex") == nil)
        check("plain terminal resolves + isPlainShell",
              Provider.resolve(id: "terminal")?.isPlainShell == true)
        check("typed negation 'ja mach es nicht' declines",
              SafetyGate.classifyConfirmation("ja mach es nicht") == .no)
        check("offline parser does not know bare 'codex' (shortcut lane)",
              IntentParser.parse("codex") == nil)

        print("\nKölner Phonetik:")
        check("'Ski' and 'Skye' share a code",
              Phonetics.cologneCode("Ski") == Phonetics.cologneCode("Skye"))
        check("'Marshal' and 'Marshall' share a code",
              Phonetics.cologneCode("Marshal") == Phonetics.cologneCode("Marshall"))
        check("all pool names have distinct codes",
              Set(namePool.map { Phonetics.cologneCode($0) }).count == namePool.count)

        print("\nSafetyGate:")
        check("rm is dangerous",
              SafetyGate.classify(taskText: "rm -rf /tmp/build") != nil)
        check("git push is dangerous",
              SafetyGate.classify(taskText: "git push origin main") != nil)
        check("--force is dangerous",
              SafetyGate.classify(taskText: "git push --force") != nil)
        check("löschen is dangerous (DE)",
              SafetyGate.classify(taskText: "den Build-Ordner löschen") != nil)
        check("sudo is dangerous",
              SafetyGate.classify(taskText: "sudo systemctl restart nginx") != nil)
        check("pip install is dangerous",
              SafetyGate.classify(taskText: "pip install requests") != nil)
        check("harmless task is safe",
              SafetyGate.classify(taskText: "die Architektur planen") == nil)
        check("research about a dangerous word trips (accepted false positive)",
              SafetyGate.classify(taskText: "recherchiere über das Löschen von Dateien") != nil)
        check("'Ja, mach.' confirms",
              SafetyGate.classifyConfirmation("Ja, mach.") == .yes)
        check("'ok' confirms",
              SafetyGate.classifyConfirmation("ok") == .yes)
        check("'Nein' declines",
              SafetyGate.classifyConfirmation("Nein") == .no)
        check("'Auf keinen Fall' declines",
              SafetyGate.classifyConfirmation("Auf keinen Fall") == .no)
        check("'James Bond suchen' does NOT confirm",
              SafetyGate.classifyConfirmation("James Bond suchen") == .unclear)
        check("long unrelated sentence is unclear",
              SafetyGate.classifyConfirmation("Er soll die Architektur planen") == .unclear)

        print("\nIntentRouter normalize:")
        check("send_task with target",
              IntentRouter.normalize(#"{"action":"send_task","target":"Chase","text":"die Architektur planen"}"#,
                                     openNames: ["Chase", "Marshall"], lastFocused: nil) == .intent(.sendTask(name: "Chase", text: "die Architektur planen")))
        check("send_task without target uses lastFocused",
              IntentRouter.normalize(#"{"action":"send_task","target":null,"text":"warten"}"#,
                                     openNames: ["Chase"], lastFocused: "Chase") == .intent(.sendTaskToFocused(text: "warten")))
        check("drifted target resolves fuzzy ('Chasy' -> Chase)",
              IntentRouter.normalize(#"{"action":"focus","target":"Chasy"}"#,
                                     openNames: ["Chase"], lastFocused: nil) == .intent(.focus(name: "Chase")))
        check("hallucinated target becomes a clarification, not an action", {
            if case .answer = IntentRouter.normalize(#"{"action":"focus","target":"Jessica"}"#,
                                                     openNames: ["Chase"], lastFocused: nil) { return true }
            return false
        }())
        check("smalltalk answer passes through",
              IntentRouter.normalize(#"{"action":"smalltalk","answer":"Hallo!"}"#,
                                     openNames: [], lastFocused: nil) == .answer("Hallo!"))
        check("empty task text is rejected",
              IntentRouter.normalize(#"{"action":"send_task","target":"Chase","text":""}"#,
                                     openNames: ["Chase"], lastFocused: nil) == .unknown)
        check("garbage degrades to unknown",
              IntentRouter.normalize("das ist kein json", openNames: [], lastFocused: nil) == .unknown)
        check("```json fences are stripped",
              IntentRouter.normalize("```json\n{\"action\":\"show_all\"}\n```",
                                     openNames: [], lastFocused: nil) == .intent(.showAll))
        check("open validates the provider whitelist",
              IntentRouter.normalize(#"{"action":"open","provider":"klingon","target":null}"#,
                                     openNames: [], lastFocused: nil) == .intent(.open(providerID: nil, name: nil)))

        print("\nEchoGuard:")
        check("verbatim copy of a long utterance is an echo",
              EchoGuard.isEcho(transcript: "Hallo, ich höre. Sag zum Beispiel: Sag Marshall, er soll Hallo sagen.",
                               spoken: "Hallo! Ich höre. Sag zum Beispiel: Sag Marshall, er soll Hallo sagen.") == true)
        check("short confirmation is never an echo",
              EchoGuard.isEcho(transcript: "Ja, mach.", spoken: "Ja, mach.") == false)
        check("a different command is not an echo",
              EchoGuard.isEcho(transcript: "Fokussiere Chase bitte", spoken: "Aufgabe an Marshall gesendet") == false)

        print("\nTerminalRecorder:")
        let rec = TerminalRecorder()
        rec.append(ArraySlice("Hallo Welt\r\n".utf8))
        rec.append(ArraySlice("\u{1B}[32mSkye❯\u{1B}[0m ".utf8))
        check("ANSI stripped, last line kept", rec.lastLine == "Skye❯")
        check("fresh output is busy", rec.activity(now: Date()) == .busy)
        let rec2 = TerminalRecorder()
        rec2.append(ArraySlice("Fertig.\r\n❯ ".utf8))
        rec2.setLastOutputForTesting(Date().addingTimeInterval(-30))
        check("silent + prompt line = waiting", rec2.activity(now: Date()) == .waiting)
        let rec3 = TerminalRecorder()
        rec3.append(ArraySlice("Ergebnis: 42\r\n".utf8))
        rec3.setLastOutputForTesting(Date().addingTimeInterval(-30))
        check("silent without prompt = idle", rec3.activity(now: Date()) == .idle)
        check("no output at all = idle", TerminalRecorder().activity(now: Date()) == .idle)

        print("\nSessionStore round-trip:")
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-\(UUID().uuidString).db")
        let store = SessionStore(databaseURL: tmp)
        let sample = [
            StoredWindow(providerID: "codex", name: "Chase", x: 10, y: 20, width: 700, height: 440, workspace: nil),
            StoredWindow(providerID: "qwen", name: "Zuma", x: 50, y: 60, width: 640, height: 400, workspace: nil),
        ]
        store.saveWindows(sample)
        let loaded = store.loadWindows()
        check("row count round-trips", loaded.count == 2)
        check("provider round-trips", loaded.first?.providerID == "codex")
        check("name round-trips", loaded.last?.name == "Zuma")
        check("position round-trips", loaded.first?.x == 10 && loaded.first?.y == 20)
        check("size round-trips", loaded.last?.width == 640 && loaded.last?.height == 400)

        print("\nWorkspace persistence + migration:")
        let withWorkspace = [
            StoredWindow(providerID: "codex", name: "Chase", x: 1, y: 2, width: 700, height: 440, workspace: "/tmp/paintade-test", worldX: -120, worldY: 88, worldWidth: 700, worldHeight: 440),
            StoredWindow(providerID: "terminal", name: "Terminal", x: 3, y: 4, width: 640, height: 400, workspace: nil),
        ]
        store.saveWindows(withWorkspace)
        let reloaded = store.loadWindows()
        check("workspace round-trips (set)", reloaded.first?.workspace == "/tmp/paintade-test")
        check("workspace round-trips (NULL, never empty string)", reloaded.last?.workspace == nil)
        check("canvas world frame round-trips", reloaded.first?.worldX == -120 && reloaded.first?.worldY == 88 && reloaded.first?.worldWidth == 700 && reloaded.first?.worldHeight == 440)
        let browserSample = [
            StoredBrowser(id: "research-1", url: "https://example.com", title: "Example", sourceName: "Lead", x: 12, y: 34, width: 760, height: 520, worldX: 210, worldY: -40, worldWidth: 760, worldHeight: 520),
        ]
        store.saveBrowsers(browserSample)
        let loadedBrowsers = store.loadBrowsers()
        check("browser research card round-trips", loadedBrowsers.first?.id == "research-1" && loadedBrowsers.first?.title == "Example")
        check("browser research geometry round-trips", loadedBrowsers.first?.x == 12 && loadedBrowsers.first?.height == 520)
        check("browser research source round-trips", loadedBrowsers.first?.sourceName == "Lead")
        check("browser canvas world frame round-trips", loadedBrowsers.first?.worldX == 210 && loadedBrowsers.first?.worldY == -40 && loadedBrowsers.first?.worldWidth == 760 && loadedBrowsers.first?.worldHeight == 520)
        let taskSample = TaskActivity(
            id: "task-1",
            targetName: "Researcher",
            sourceName: "Lead",
            text: "Find primary sources",
            state: .assigned,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_010)
        )
        store.saveTaskActivities([taskSample])
        let loadedTasks = store.loadTaskActivities()
        check("task activity round-trips", loadedTasks.first?.targetName == "Researcher" && loadedTasks.first?.text == "Find primary sources")
        check("task activity preserves source and state", loadedTasks.first?.sourceName == "Lead" && loadedTasks.first?.state == .assigned)
        let reopened = SessionStore(databaseURL: tmp) // runs migrate() again
        check("migration idempotent on reopen", reopened.loadWindows().count == 2)
        check("browser migration is idempotent", reopened.loadBrowsers().count == 1)
        check("task activity migration is idempotent", reopened.loadTaskActivities().count == 1)
        try? FileManager.default.removeItem(at: tmp)

        // Legacy (pre-project) database: build the OLD schema by hand, then
        // let SessionStore migrate it.
        let legacyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-legacy-\(UUID().uuidString).db")
        var legacyDb: OpaquePointer?
        sqlite3_open(legacyURL.path, &legacyDb)
        sqlite3_exec(legacyDb, """
            CREATE TABLE windows (
                sort_order INTEGER PRIMARY KEY,
                provider   TEXT NOT NULL,
                name       TEXT NOT NULL,
                x          REAL NOT NULL,
                y          REAL NOT NULL,
                width      REAL NOT NULL,
                height     REAL NOT NULL
            );
            INSERT INTO windows (sort_order, provider, name, x, y, width, height)
            VALUES (0, 'codex', 'Chase', 1, 2, 700, 440);
            """, nil, nil, nil)
        sqlite3_close(legacyDb)
        let migrated = SessionStore(databaseURL: legacyURL)
        let legacyRows = migrated.loadWindows()
        check("legacy row survives migration", legacyRows.count == 1 && legacyRows.first?.name == "Chase")
        check("legacy workspace reads as NULL", legacyRows.first?.workspace == nil)
        let migratedAgain = SessionStore(databaseURL: legacyURL)
        check("legacy migration idempotent", migratedAgain.loadWindows().count == 1)
        try? FileManager.default.removeItem(at: legacyURL)

        // Schema v3 had browser persistence/attribution but no canonical
        // world frame. Upgrade it in place and prove the research card stays.
        let browserV3URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-browser-v3-\(UUID().uuidString).db")
        var browserV3Db: OpaquePointer?
        sqlite3_open(browserV3URL.path, &browserV3Db)
        sqlite3_exec(browserV3Db, """
            CREATE TABLE browser_cards (
                id TEXT PRIMARY KEY, url TEXT NOT NULL, title TEXT NOT NULL,
                source_name TEXT, x REAL NOT NULL, y REAL NOT NULL,
                width REAL NOT NULL, height REAL NOT NULL, sort_order INTEGER NOT NULL
            );
            INSERT INTO browser_cards VALUES ('v3', 'https://example.com', 'Example', 'Lead', 1, 2, 760, 520, 0);
            PRAGMA user_version = 3;
            """, nil, nil, nil)
        sqlite3_close(browserV3Db)
        let browserV4 = SessionStore(databaseURL: browserV3URL)
        let upgradedBrowser = browserV4.loadBrowsers().first
        check("browser v3 card survives world-frame migration", upgradedBrowser?.id == "v3" && upgradedBrowser?.sourceName == "Lead" && upgradedBrowser?.worldX == nil)
        browserV4.saveBrowsers([StoredBrowser(id: "v3", url: "https://example.com", title: "Example", sourceName: "Lead", x: 1, y: 2, width: 760, height: 520, worldX: 44, worldY: 55, worldWidth: 760, worldHeight: 520)])
        let browserV4Again = SessionStore(databaseURL: browserV3URL)
        check("browser v3 migration accepts saved world frame", browserV4Again.loadBrowsers().first?.worldX == 44 && browserV4Again.loadBrowsers().first?.worldY == 55)
        try? FileManager.default.removeItem(at: browserV3URL)

        print("\nFuzzyMatcher (launcher):")
        check("diacritic-insensitive ('schliesse' finds 'schließe Chase')",
              FuzzyMatcher.rank("schliesse", in: ["schließe Chase", "Marshall"]) { $0 }.count >= 1)
        check("subsequence match ('cha' finds 'Chase · Codex')",
              FuzzyMatcher.rank("cha", in: ["Chase · Codex", "Terminal"]) { $0 }.contains { $0.item == "Chase · Codex" })
        check("no match returns empty",
              FuzzyMatcher.rank("xyzqq", in: ["Chase", "Marshall"]) { $0 }.isEmpty)
        check("empty query matches everything",
              FuzzyMatcher.rank("", in: ["a", "b"]) { $0 }.count == 2)

        print("\nTerminal input:")
        check("agent task uses carriage-return submit byte",
              TerminalInput.submitting("über die Weltwirtschaft recherchieren") == "über die Weltwirtschaft recherchieren\r")
        check("agent task does not duplicate carriage return",
              TerminalInput.submitting("fertig\r") == "fertig\r")

        print("\nSystem speech profile:")
        check("system speech keeps ordinary feedback intact",
              SystemSpeechProfile.speakable("Chase ist fertig.") == "Chase ist fertig.")
        check("system speech spells technical initialisms",
              SystemSpeechProfile.speakable("Die CLI öffnet eine URL.") == "Die C L I öffnet eine U R L.")

        print("\nCanvasViewport:")
        var viewport = CanvasViewport()
        viewport.pan(by: NSPoint(x: 42, y: -18))
        check("canvas pan tracks world offset", viewport.offset == NSPoint(x: 42, y: -18))
        let zoomFactor = viewport.magnify(by: 0.25)
        check("canvas magnify returns applied factor", abs(zoomFactor - 1.25) < 0.001)
        check("canvas magnify updates zoom", abs(viewport.zoom - 1.25) < 0.001)
        _ = viewport.magnify(by: 10)
        check("canvas zoom is capped", viewport.zoom == CanvasViewport.maximumZoom)
        _ = viewport.magnify(by: -0.99)
        check("canvas zoom supports a distant overview", viewport.zoom == CanvasViewport.minimumZoom)
        check("canvas overview reaches a compact card scale", CanvasViewport.minimumZoom <= 0.16)
        viewport.reset()
        check("canvas reset restores default navigation", viewport.offset == .zero && viewport.zoom == CanvasViewport.defaultZoom)
        let transform = CanvasTransform(
            viewport: CanvasViewport(offset: NSPoint(x: 120, y: -45), zoom: 0.62),
            center: NSPoint(x: 720, y: 450)
        )
        let worldCard = NSRect(x: 180, y: 230, width: 700, height: 440)
        let roundTrip = transform.unproject(transform.project(worldCard))
        check("canvas world frame projects reversibly", abs(roundTrip.minX - worldCard.minX) < 0.001 && abs(roundTrip.minY - worldCard.minY) < 0.001 && abs(roundTrip.width - worldCard.width) < 0.001 && abs(roundTrip.height - worldCard.height) < 0.001)
        let requestedVisibleLayout = WindowLayout.frames(
            count: 3,
            canvas: NSRect(x: 24, y: 64, width: 1_392, height: 746)
        )
        let projectedReflow = requestedVisibleLayout.map { transform.project(transform.unproject($0)) }
        check("explicit reflow fills the current zoomed canvas", zip(requestedVisibleLayout, projectedReflow).allSatisfy { expected, actual in
            abs(expected.minX - actual.minX) < 0.001 && abs(expected.minY - actual.minY) < 0.001 &&
            abs(expected.width - actual.width) < 0.001 && abs(expected.height - actual.height) < 0.001
        })

        print("\nWindowLayout:")
        let layoutCanvas = NSRect(x: 0, y: 0, width: 1_200, height: 800)
        for count in 1...9 {
            let frames = WindowLayout.frames(count: count, canvas: layoutCanvas)
            check("layout \(count) returns one frame per window", frames.count == count)
            check("layout \(count) stays inside the workspace", frames.allSatisfy(layoutCanvas.contains))
            let hasOverlap = frames.enumerated().contains { index, frame in
                frames.dropFirst(index + 1).contains { frame.intersects($0) }
            }
            check("layout \(count) keeps windows separate", !hasOverlap)
        }

        print("\n\(passed) passed, \(failed) failed")
        return failed == 0 ? 0 : 1
    }
}
