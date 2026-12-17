import XCTest
@testable import MarkNote

final class TabStateTests: XCTestCase {

    @MainActor
    func testClosingActiveTabKeepsTreeSelectionAndCanReopen() throws {
        let (store, _) = try TestEnv.makeStore()
        XCTAssertTrue(store.createNote(title: "A.md", category: ""))
        XCTAssertTrue(store.createNote(title: "B.md", category: ""))
        XCTAssertEqual(store.loadedNoteID, "B.md")
        store.closeTab("B.md")

        XCTAssertEqual(store.loadedNoteID, "A.md")
        XCTAssertEqual(store.selectedNoteID, "A.md")
        XCTAssertEqual(store.selectedNoteIDs, Set(["A.md"]), "关闭标签后树选择必须同步，否则再点同一行不会触发打开")

        store.openNote("B.md")
        XCTAssertEqual(store.loadedNoteID, "B.md")
        XCTAssertTrue(store.openTabs.contains("B.md"))
        XCTAssertEqual(store.selectedNoteIDs, Set(["B.md"]))
    }

    @MainActor
    func testReopenLastClosedTabAfterRestartAndRename() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "开头.md", category: "旧目录"))
        store.textChanged("要保留的正文")
        store.closeCurrentTab()
        XCTAssertTrue(store.openTabs.isEmpty)
        XCTAssertTrue(store.renameCategory("旧目录", to: "新目录"))

        let restarted = NotesStore()
        XCTAssertEqual(restarted.closedTabs, ["新目录/开头.md"])
        restarted.reopenClosedTab()
        XCTAssertEqual(restarted.loadedNoteID, "新目录/开头.md")
        XCTAssertEqual(restarted.workingText, "要保留的正文")
        XCTAssertTrue(restarted.closedTabs.isEmpty)
    }

    @MainActor
    func testCycleAndCloseOtherTabsKeepsDraftAndChoosesRequestedTab() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a.md", "b.md", "c.md"] {
            XCTAssertTrue(store.createNote(title: name, category: ""))
        }
        store.selectAdjacentTab(1)
        XCTAssertEqual(store.loadedNoteID, "a.md")
        store.selectAdjacentTab(-1)
        XCTAssertEqual(store.loadedNoteID, "c.md")
        store.textChanged("保存后再关闭")
        store.closeOtherTabs(keeping: "b.md")
        XCTAssertEqual(store.loadedNoteID, "b.md")
        XCTAssertEqual(store.openTabs, ["b.md"])
        XCTAssertEqual(try String(contentsOf: store.noteURL("c.md"), encoding: .utf8), "保存后再关闭")
        store.reopenClosedTab()
        XCTAssertEqual(store.loadedNoteID, "a.md")
    }

    @MainActor
    func testClosingLastTabClearsSelectionAndAllowsSameFileToReopen() throws {
        let (store, _) = try TestEnv.makeStore()
        XCTAssertTrue(store.createNote(title: "Only.md", category: ""))
        store.closeTab("Only.md")

        XCTAssertNil(store.loadedNoteID)
        XCTAssertNil(store.selectedNoteID)
        XCTAssertTrue(store.selectedNoteIDs.isEmpty)
        XCTAssertTrue(store.openTabs.isEmpty)

        store.openNote("Only.md")
        XCTAssertEqual(store.loadedNoteID, "Only.md")
        XCTAssertEqual(store.selectedNoteIDs, Set(["Only.md"]))
        XCTAssertTrue(store.openTabs.contains("Only.md"))
    }
}
