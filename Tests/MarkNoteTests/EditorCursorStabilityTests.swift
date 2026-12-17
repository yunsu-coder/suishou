import XCTest
@testable import MarkNote

final class EditorCursorStabilityTests: XCTestCase {
    func testSameDocumentRefreshPreservesAndClampsCaret() {
        XCTAssertEqual(MarkdownEditorView.restoredSelection(
            previous: NSRange(location: 42, length: 3), textLength: 100, documentChanged: false),
                       NSRange(location: 42, length: 3))
        XCTAssertEqual(MarkdownEditorView.restoredSelection(
            previous: NSRange(location: 98, length: 8), textLength: 100, documentChanged: false),
                       NSRange(location: 98, length: 2))
        XCTAssertEqual(MarkdownEditorView.restoredSelection(
            previous: NSRange(location: 42, length: 3), textLength: 20, documentChanged: false),
                       NSRange(location: 20, length: 0))
    }

    func testChangingDocumentStillStartsAtTop() {
        XCTAssertEqual(MarkdownEditorView.restoredSelection(
            previous: NSRange(location: 42, length: 3), textLength: 100, documentChanged: true),
                       NSRange(location: 0, length: 0))
    }
}
