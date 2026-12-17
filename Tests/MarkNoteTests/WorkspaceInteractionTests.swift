import XCTest
@testable import MarkNote

final class WorkspaceInteractionTests: XCTestCase {
    @MainActor
    func testFlattenPreservesCollisionsAndActiveDocument() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "同名.md", category: ""))
        store.textChanged("原文")
        XCTAssertTrue(store.createNote(title: "同名.md", category: "旧"))
        store.textChanged("待移动")
        store.deleteCategory("旧")
        XCTAssertEqual(store.loadedNoteID, "同名 (1).md")
        XCTAssertEqual(try String(contentsOf: store.noteURL("同名.md"), encoding: .utf8), "原文")
        XCTAssertEqual(try String(contentsOf: store.noteURL("同名 (1).md"), encoding: .utf8), "待移动")
        store.textChanged("继续编辑")
        XCTAssertTrue(store.flush())
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.noteURL("旧").path))
    }

    @MainActor
    func testNestedRenameAndRepeatedMove() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "a.md", category: "稿件/旧/章节"))
        store.textChanged("正文")
        XCTAssertTrue(store.renameCategory("稿件/旧", to: "新"))
        let id = "稿件/新/章节/a.md"
        XCTAssertEqual(store.selectedNoteIDs, [id])
        XCTAssertEqual(store.openTabs, [id])
        XCTAssertTrue(store.assignCategory(id, "稿件/新/章节"))
        XCTAssertTrue(store.flush())
        XCTAssertEqual(try String(contentsOf: store.noteURL(id), encoding: .utf8), "正文")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.noteURL("稿件/旧").path))
    }

    @MainActor
    func testCrossFolderDragWithDuplicateNamesAndOrderEntries() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "a.md", category: "一"))
        XCTAssertTrue(store.createNote(title: "a.md", category: "二"))
        XCTAssertTrue(store.createNote(title: "b.md", category: "二"))
        TestEnv.pump()
        store.reorderNotes(["一/a.md", "一/a.md"], before: "二/b.md")
        let rows = store.treeRows(openFolders: []).map(\.id)
        let i = try XCTUnwrap(rows.firstIndex(of: "二/b.md"))
        XCTAssertEqual(rows[i-1], "二/a (1).md")
        XCTAssertTrue(rows.contains("二/a.md"))
        XCTAssertFalse(rows.contains("一/a.md"))
    }

    @MainActor
    func testTrashAndRestoreBatchDoesNotOverwriteNewText() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "a.md", category: ""))
        store.textChanged("被删的内容")
        XCTAssertTrue(store.createNote(title: "b.md", category: ""))
        XCTAssertEqual(store.deleteNotes(ids: ["a.md", "b.md", "a.md"]), 2)
        XCTAssertTrue(store.showUndoToast)
        XCTAssertTrue(store.createNote(title: "a.md", category: ""))
        store.textChanged("新内容")
        XCTAssertTrue(store.flush())
        store.undoDelete()
        XCTAssertFalse(store.showUndoToast)
        XCTAssertEqual(try String(contentsOf: store.noteURL("a.md"), encoding: .utf8), "新内容")
        XCTAssertEqual(try String(contentsOf: store.noteURL("a (1).md"), encoding: .utf8), "被删的内容")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.noteURL("b.md").path))
    }

    @MainActor
    func testTrashedFolderClearsNestedTabsAndRestoresTree() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "chapter.md", category: "书/上"))
        store.textChanged("第一章")
        store.deleteCategoryWithContents("书")
        XCTAssertNil(store.loadedNoteID)
        XCTAssertTrue(store.openTabs.isEmpty)
        store.undoDelete()
        XCTAssertEqual(try String(contentsOf: store.noteURL("书/上/chapter.md"), encoding: .utf8), "第一章")
    }

    @MainActor
    func testHistoryBackupFailureAndRecovery() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "历史.md"
        XCTAssertTrue(store.createNote(title: id, category: ""))
        store.textChanged("旧稿")
        store.saveNow()
        store.textChanged("新稿")
        store.saveNow()
        let count = store.listVersions(id).count
        store.saveNow()
        XCTAssertEqual(store.listVersions(id).count, count)
        let version = try XCTUnwrap(store.listVersions(id).first)
        XCTAssertTrue(store.restoreVersion(id, version.ts))
        XCTAssertEqual(store.workingText, "旧稿")
        XCTAssertEqual(store.listVersions(id).count, count + 1)
        let history = root.appendingPathComponent(".versions")
        try FileManager.default.moveItem(at: history, to: root.appendingPathComponent(".saved-versions"))
        try Data().write(to: history)
        store.textChanged("不能丢失的草稿")
        XCTAssertFalse(store.flush())
        XCTAssertTrue(store.dirty)
        XCTAssertNotNil(store.saveError)
        XCTAssertEqual(try String(contentsOf: store.noteURL(id), encoding: .utf8), "旧稿")
        try FileManager.default.removeItem(at: history)
        XCTAssertTrue(store.flush())
    }

    @MainActor
    func testMediaPreviewAndActiveTabRestore() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "一.md", category: ""))
        XCTAssertTrue(store.createNote(title: "二.md", category: ""))
        store.openNote("一.md")
        store.textChanged("未保存")
        try Data().write(to: store.noteURL("插图.png"))
        store.openNote("插图.png")
        XCTAssertEqual(store.previewID, "插图.png")
        XCTAssertEqual(store.tabTitle("一.md"), "一")
        XCTAssertEqual(try String(contentsOf: store.noteURL("一.md"), encoding: .utf8), "未保存")
        store.closeCurrentTab()
        XCTAssertNil(store.previewID)
        XCTAssertEqual(store.openTabs, ["一.md", "二.md"])
        let reopened = NotesStore()
        XCTAssertEqual(reopened.loadedNoteID, "一.md")
        XCTAssertEqual(reopened.workingText, "未保存")
    }

    @MainActor
    func testSearchIncludesPathAndUnsavedContent() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "a.md", category: "稿件"))
        TestEnv.pump()
        store.textChanged("新的章节")
        store.searchQuery = "稿件　章节"
        XCTAssertEqual(store.filteredIndex.map(\.id), ["稿件/a.md"])
        store.categoryFilter = "=none"
        XCTAssertTrue(store.filteredIndex.isEmpty)
        XCTAssertTrue(store.flush())
    }

    func testLineNumbersAndPreviewInvalidation() {
        let text = "甲\r\n\n😀\n第三段\n" as NSString
        for (index, number) in [(0,1),(1,1),(3,2),(4,3),(6,3),(7,4),(9,4),(11,5)] {
            XCTAssertEqual(EditorMetrics.lineNumber(at: index, in: text), number, "offset \(index)")
        }
        var state = PreviewRenderState()
        _ = state.shouldRender(md: "内容", meta: "主题", token: "a")
        state.reset()
        let update = state.shouldRender(md: "内容", meta: "主题", token: "a")
        XCTAssertTrue(update.render)
        XCTAssertFalse(update.resetScroll)
    }
}
