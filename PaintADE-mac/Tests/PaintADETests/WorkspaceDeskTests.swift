import XCTest
@testable import PaintADE

final class WorkspaceDeskTests: XCTestCase {
    func testMemoryKeysRenderAsHumanTitles() {
        XCTAssertEqual(WorkspaceDesk.displayTitle(forKey: "onboarding_foreground_rule"), "Onboarding Foreground Rule")
        XCTAssertEqual(WorkspaceDesk.displayTitle(forKey: "Marshall_Deutschland_Quellen"), "Marshall Deutschland Quellen")
        XCTAssertEqual(WorkspaceDesk.displayTitle(forKey: "  build-note  "), "Build Note")
        XCTAssertEqual(WorkspaceDesk.displayTitle(forKey: "   "), "Untitled note")
        XCTAssertEqual(WorkspaceDesk.authorLabel(for: "user"), "You")
        XCTAssertEqual(WorkspaceDesk.authorLabel(for: "Keno"), "Keno")
        XCTAssertEqual(WorkspaceDesk.authorLabel(for: "  "), "Unknown")
        XCTAssertEqual(WorkspaceDeskPage.memory.symbol, "square.stack")
        XCTAssertEqual(WorkspaceDeskPage.memory.help, "Shared notes for this workspace")
    }

    func testMemorySearchRanksKeyTokensAndSkipsReservedRows() {
        let now = Date()
        func entry(id: String, key: String, value: String) -> PeerMemoryEntry {
            PeerMemoryEntry(
                id: id,
                scope: .shared,
                scopeID: "workspace",
                key: key,
                value: value,
                authorAgentID: nil,
                authorName: "user",
                createdAt: now,
                updatedAt: now
            )
        }
        let notes = [
            entry(id: "1", key: "Marshall_Deutschland_Quellen", value: "Archive links"),
            entry(id: "2", key: "build-note", value: "keep the MCP contract"),
            entry(id: "3", key: WorkspaceDesk.progressKey, value: #"{"items":[]}"#),
        ]
        let matches = PeerMemoryIndex.matches(notes, query: "Marshall Deutschland")
        XCTAssertEqual(matches.map(\.key), ["Marshall_Deutschland_Quellen"])
        XCTAssertEqual(PeerMemoryIndex.key(from: "Onboarding stays in the foreground"), "onboarding_stays_foreground")
        let related = PeerMemoryIndex.related(notes, to: "Research Marshall Deutschland sources")
        XCTAssertEqual(related.map(\.key), ["Marshall_Deutschland_Quellen"])
        XCTAssertTrue(PeerMemoryIndex.related(notes, to: "please check this").isEmpty)
    }

    func testReservedKeysStayOnTheExistingMemorySurface() {
        XCTAssertEqual(WorkspaceDesk.progressKey, "paintade.progress")
        XCTAssertEqual(WorkspaceDesk.stickyKey, "paintade.sticky")
        XCTAssertEqual(WorkspaceDesk.pinsKey, "paintade.pins")
        XCTAssertTrue(WorkspaceDesk.isReservedKey("paintade.progress"))
        XCTAssertFalse(WorkspaceDesk.isReservedKey("build-note"))
        XCTAssertEqual(WorkspaceDesk.pageID(projectID: nil), "default")
        XCTAssertEqual(WorkspaceDesk.pageID(projectID: "  proj-1  "), "proj-1")
    }

    func testProgressAcceptsOpenDoneAndPagesFormats() {
        let agentFormat = WorkspaceProgressDocument.decode(
            #"{"open":["Inspect README"],"done":["Start agents"]}"#
        )
        XCTAssertEqual(agentFormat.list(for: WorkspaceDesk.defaultPageID).openCount, 1)
        XCTAssertEqual(agentFormat.list(for: WorkspaceDesk.defaultPageID).doneCount, 1)
        XCTAssertEqual(agentFormat.list(for: "other").items, [])

        var pages = WorkspaceProgressDocument.decode(
            #"{"pages":{"proj-1":{"items":[{"id":"a","text":"Ship Mission Control","done":false}]}}}"#
        )
        XCTAssertEqual(pages.list(for: "proj-1").openItems.first?.text, "Ship Mission Control")
        var list = pages.list(for: "proj-1")
        XCTAssertTrue(list.toggle("a"))
        pages.setList(list, for: "proj-1")
        let encoded = WorkspaceProgressDocument.decode(pages.encode())
        XCTAssertEqual(encoded.list(for: "proj-1").doneItems.first?.id, "a")
    }

    func testProgressAddToggleAndLimitStayThin() {
        var list = ProgressList.empty
        XCTAssertNotNil(list.add("  Check the canvas  "))
        XCTAssertEqual(list.openItems.first?.text, "Check the canvas")
        XCTAssertNil(list.add("   "))
        let id = list.items[0].id
        XCTAssertTrue(list.toggle(id))
        XCTAssertEqual(list.doneCount, 1)
        XCTAssertTrue(list.remove(id))
        XCTAssertTrue(list.items.isEmpty)

        for index in 1...WorkspaceDesk.maxProgressItems {
            XCTAssertNotNil(list.add("Item \(index)"))
        }
        XCTAssertNil(list.add("one more"))
    }

    func testStickyPagesStayIsolatedWhenSavingAnotherProject() {
        var document = WorkspaceStickyDocument.empty
        document.setText("Default note", for: WorkspaceDesk.defaultPageID)
        document.setText("Project note", for: "proj-1")
        document.setText("Edited default", for: WorkspaceDesk.defaultPageID)
        let decoded = WorkspaceStickyDocument.decode(document.encode())
        XCTAssertEqual(decoded.text(for: WorkspaceDesk.defaultPageID), "Edited default")
        XCTAssertEqual(decoded.text(for: "proj-1"), "Project note")
    }

    func testStickyAndPinsRoundTripIncludingRawNote() {
        let raw = WorkspaceStickyDocument.decode("Remember the preview path")
        XCTAssertEqual(raw.text(for: WorkspaceDesk.defaultPageID), "Remember the preview path")

        var pages = WorkspaceStickyDocument.empty
        pages.setText("Project note", for: "proj-1")
        let decoded = WorkspaceStickyDocument.decode(pages.encode())
        XCTAssertEqual(decoded.text(for: "proj-1"), "Project note")
        XCTAssertEqual(decoded.text(for: WorkspaceDesk.defaultPageID), "")

        var pins = WorkspacePinDocument.decode(#"{"ids":["mem_1","mem_1"," "]}"#)
        XCTAssertEqual(pins.ids, ["mem_1"])
        pins.setPinned("mem_2", pinned: true)
        pins.setPinned("mem_1", pinned: false)
        XCTAssertEqual(WorkspacePinDocument.decode(pins.encode()).ids, ["mem_2"])
    }

    func testPeerMemoryDeleteDoesNotNeedASchemaBump() {
        let store = SessionStore(databaseURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-desk-\(UUID().uuidString).db"))
        XCTAssertTrue(store.isOperational)
        let entry = PeerMemoryEntry(
            id: "mem_desk_delete",
            scope: .shared,
            scopeID: "workspace",
            key: "build-note",
            value: "keep the MCP contract",
            authorAgentID: nil,
            authorName: "user",
            createdAt: Date(),
            updatedAt: Date()
        )
        XCTAssertTrue(store.savePeerMemory(entry))
        XCTAssertEqual(store.loadPeerMemory(id: "mem_desk_delete")?.key, "build-note")
        XCTAssertTrue(store.deletePeerMemory(id: "mem_desk_delete"))
        XCTAssertNil(store.loadPeerMemory(id: "mem_desk_delete"))
        XCTAssertTrue(store.isOperational)
    }
}
