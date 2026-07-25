import Foundation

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
        check("close Chase (EN)",
              IntentParser.parse("close Chase") == .close(name: "Chase"))
        check("showAll (DE)",
              IntentParser.parse("zeig alle agenten") == .showAll)
        check("showAll (EN)",
              IntentParser.parse("show all agents") == .showAll)
        check("status Chase (DE)",
              IntentParser.parse("was macht Chase") == .status(name: "Chase"))
        check("status all (DE)",
              IntentParser.parse("wer ist fertig") == .status(name: nil))
        check("unrelated text returns nil",
              IntentParser.parse("guten morgen wie geht es dir") == nil)

        print("\nSessionStore round-trip:")
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-\(UUID().uuidString).db")
        let store = SessionStore(databaseURL: tmp)
        let sample = [
            StoredWindow(providerID: "codex", name: "Chase", x: 10, y: 20, width: 700, height: 440),
            StoredWindow(providerID: "qwen", name: "Zuma", x: 50, y: 60, width: 640, height: 400),
        ]
        store.saveWindows(sample)
        let loaded = store.loadWindows()
        check("row count round-trips", loaded.count == 2)
        check("provider round-trips", loaded.first?.providerID == "codex")
        check("name round-trips", loaded.last?.name == "Zuma")
        check("position round-trips", loaded.first?.x == 10 && loaded.first?.y == 20)
        check("size round-trips", loaded.last?.width == 640 && loaded.last?.height == 400)
        try? FileManager.default.removeItem(at: tmp)

        print("\n\(passed) passed, \(failed) failed")
        return failed == 0 ? 0 : 1
    }
}
