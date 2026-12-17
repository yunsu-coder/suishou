import XCTest
@testable import MarkNote

final class EditingSafetyTests: XCTestCase {
    @MainActor
    func testSwitchFlushesToOldRoot() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let target = other.appendingPathComponent("a.md")
        try Data("新库".utf8).write(to: target)
        XCTAssertTrue(store.createNote(title: "a.md", category: ""))
        store.textChanged("旧库")
        store.switchWorkspace(other.path)
        XCTAssertEqual(try Data(contentsOf: target), Data("新库".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a.md")), Data("旧库".utf8))
        XCTAssertTrue(store.openTabs.isEmpty)
        XCTAssertNil(store.loadedNoteID)
        store.openNote("a.md")
        XCTAssertEqual(store.workingText, "新库")
        XCTAssertTrue(store.createNote(title: "b.md", category: ""))
        store.switchWorkspace(root.path)
        XCTAssertEqual(store.openTabs, ["a.md"])
        store.switchWorkspace(other.path)
        XCTAssertEqual(store.openTabs, ["a.md", "b.md"])
    }

    @MainActor
    func testWriteFailurePreservesEditorUntilRetry() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "a.md", category: "folder"))
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        store.textChanged("保留草稿")
        XCTAssertFalse(store.flush())
        XCTAssertNotNil(store.saveError)
        XCTAssertNil(store.lastSavedAt)
        store.closeTab("folder/a.md")
        store.reloadIndex()
        TestEnv.pump()
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(store.workingText, "保留草稿")
        XCTAssertEqual(store.loadedNoteID, "folder/a.md")
        try FileManager.default.removeItem(at: folder)
        XCTAssertTrue(store.flush())
        XCTAssertNil(store.saveError)
        XCTAssertEqual(try Data(contentsOf: store.noteURL("folder/a.md")), Data("保留草稿".utf8))
    }

    @MainActor
    func testSelectionCannotRedirectSaveAndRenameTracksTabs() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "a.md", category: ""))
        XCTAssertTrue(store.createNote(title: "b.md", category: ""))
        store.textChanged("B")
        store.selectedNoteID = "a.md"
        store.openNote("a.md")
        XCTAssertEqual(store.workingText, "")
        XCTAssertTrue(store.renameNote("b.md", to: "second"))
        let rev = store.documentRevision
        store.closeTab("a.md")
        XCTAssertGreaterThan(store.documentRevision, rev)
        XCTAssertEqual(store.loadedNoteID, "second.md")
        XCTAssertEqual(store.workingText, "B")
        store.textChanged("改名后")
        XCTAssertTrue(store.renameNote("second.md", to: "final"))
        XCTAssertTrue(store.flush())
        XCTAssertEqual(store.selectedNoteID, "final.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.noteURL("second.md").path))
    }

    @MainActor
    func testQuickOpenRanksTitlesAndCombinesTerms() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["项目.md", "项目B.md", "旧项目.md"] {
            XCTAssertTrue(store.createNote(title: name, category: "Work"))
        }
        TestEnv.pump()
        XCTAssertEqual(QuickOpenView.matches(store.index, query: "项目 work").map(\.id),
                       ["Work/项目.md", "Work/项目B.md", "Work/旧项目.md"])
        XCTAssertEqual(QuickOpenView.matches(store.index, query: "WORK b.MD").count, 1)
    }
}
