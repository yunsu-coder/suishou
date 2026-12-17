import XCTest
@testable import MarkNote

final class NoteNavigationTests: XCTestCase {
    @MainActor
    func testRecentUsesOpenOrderAndFavoritesTrackMoves() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertTrue(store.createNote(title: "一.md", category: "章节"))
        XCTAssertTrue(store.createNote(title: "二.md", category: "章节"))
        store.toggleFavorite("章节/一.md")
        store.openNote("章节/一.md")
        XCTAssertEqual(store.recentNoteIDs, ["章节/一.md", "章节/二.md"])

        XCTAssertTrue(store.renameCategory("章节", to: "稿件"))
        XCTAssertEqual(store.favoriteNoteIDs, ["稿件/一.md"])
        XCTAssertEqual(store.recentNoteIDs, ["稿件/一.md", "稿件/二.md"])

        let reopened = NotesStore()
        XCTAssertEqual(reopened.favoriteNoteIDs, ["稿件/一.md"])
        XCTAssertEqual(reopened.recentNoteIDs, ["稿件/一.md", "稿件/二.md"])
        reopened.toggleFavorite("稿件/一.md")
        XCTAssertTrue(reopened.favoriteNoteIDs.isEmpty)
    }

    @MainActor
    func testNavigationListsAreScopedToWorkspace() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "同名.md", category: ""))
        store.toggleFavorite("同名.md")

        let other = root.appendingPathComponent("另一个工作台")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        store.switchWorkspace(other.path)
        XCTAssertTrue(store.favoriteNoteIDs.isEmpty)
        XCTAssertTrue(store.recentNoteIDs.isEmpty)
        XCTAssertTrue(store.createNote(title: "同名.md", category: ""))
        XCTAssertFalse(store.isFavorite("同名.md"))

        store.switchWorkspace(root.path)
        XCTAssertTrue(store.isFavorite("同名.md"))
        XCTAssertEqual(store.recentNoteIDs, ["同名.md"])
    }
}
