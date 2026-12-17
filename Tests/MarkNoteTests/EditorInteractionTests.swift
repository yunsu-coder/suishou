import AppKit
import SwiftUI
import XCTest
@testable import MarkNote

final class EditorInteractionTests: XCTestCase {
    @MainActor
    func testDelayedCallbackCannotOverwriteReopenedFile() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(store.createNote(title: "笔记.md", category: ""))
        let revision = store.documentRevision
        XCTAssertTrue(store.createNote(title: "另一篇.md", category: ""))
        store.acceptEdit("旧输入", noteID: "笔记.md", revision: revision)
        XCTAssertFalse(store.dirty)
        store.openNote("笔记.md")
        store.acceptEdit("迟到的回调", noteID: "笔记.md", revision: revision)
        XCTAssertEqual(store.workingText, "")
        store.acceptEdit("新输入", noteID: "笔记.md", revision: store.documentRevision)
        XCTAssertEqual(store.workingText, "新输入")
        XCTAssertTrue(store.flush())
    }

    @MainActor
    func testCompositionAndReplacementUndo() throws {
        let tv = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        MarkdownEditorView.configure(tv, fontSize: 14, family: "mono", glass: 0)
        let window = NSWindow(contentRect: tv.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tv
        XCTAssertTrue(window.makeFirstResponder(tv))
        var changes: [String] = []
        let parent = MarkdownEditorView(text: "", fontSize: 14, onChange: { changes.append($0) },
            onLineChange: { _, _ in }, revision: 1, textViewRef: .constant(nil))
        let coordinator = parent.makeCoordinator()
        tv.delegate = coordinator
        coordinator.textView = tv
        tv.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                         replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(tv.hasMarkedText())
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: tv))
        XCTAssertTrue(changes.isEmpty)
        tv.insertText("中", replacementRange: tv.markedRange())
        XCTAssertEqual(changes.last, "中")
        XCTAssertFalse(changes.contains("zhong"))
        tv.breakUndoCoalescing()
        TestEnv.pump(0.05)
        tv.insertText("文", replacementRange: NSRange(location: 0, length: 1))
        tv.breakUndoCoalescing()
        XCTAssertEqual(changes.last, "文")
        let other = MarkdownTextView()
        XCTAssertFalse(tv.undoManager === other.undoManager)
        XCTAssertFalse(other.undoManager?.canUndo ?? true)
        tv.undoManager?.undo()
        XCTAssertEqual(tv.string, "中")
        XCTAssertEqual(changes.last, "中")
        tv.undoManager?.redo()
        XCTAssertEqual(changes.last, "文")
    }

    @MainActor
    func testNativeFindAndReplaceBar() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 450),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        let tv = MarkdownTextView(frame: scroll.bounds)
        MarkdownEditorView.configure(tv, fontSize: 14, family: "mono", glass: 0)
        scroll.documentView = tv
        window.contentView = scroll
        window.makeFirstResponder(tv)
        tv.showFindBar(replacing: false)
        TestEnv.pump(0.25)
        XCTAssertTrue(scroll.isFindBarVisible)
        tv.showFindBar(replacing: true)
        TestEnv.pump(0.25)
        XCTAssertTrue(scroll.isFindBarVisible)
        XCTAssertNotNil(scroll.findBarView)
    }

    @MainActor
    func testRecreatingEditorRestoresReadingPosition() throws {
        let positions = EditorPositions()
        let text = String(repeating: "一段用于测试滚动位置的正文。\n", count: 400)
        var current: NSTextView?
        func pane(_ name: String) -> some View {
            MarkdownEditorView(text: text, fontSize: 14, onChange: { _ in }, onLineChange: { _, _ in },
                fileExtension: "md", revision: 1, documentID: name,
                fileURL: URL(fileURLWithPath: "/tmp/" + name), positions: positions,
                textViewRef: Binding(get: { current }, set: { current = $0 })).id(name)
        }
        let host = NSHostingView(rootView: pane("A.md"))
        host.frame = CGRect(x: 0, y: 0, width: 600, height: 300)
        func mount(_ name: String) throws -> NSTextView {
            host.rootView = pane(name)
            host.layoutSubtreeIfNeeded()
            TestEnv.pump(0.12)
            return try XCTUnwrap(current)
        }
        let first = try mount("A.md")
        let selection = NSRange(location: 420, length: 3)
        first.setSelectedRange(selection)
        first.scroll(NSPoint(x: 0, y: 450))
        let y = try XCTUnwrap(first.enclosingScrollView).contentView.bounds.minY
        XCTAssertGreaterThan(y, 0)
        let second = try mount("B.md")
        XCTAssertFalse(first === second)
        XCTAssertEqual(second.selectedRange().location, 0)
        let restored = try mount("A.md")
        XCTAssertEqual(restored.selectedRange(), selection)
        XCTAssertEqual(try XCTUnwrap(restored.enclosingScrollView).contentView.bounds.minY, y, accuracy: 2)
    }

    func testPositionIsolationAndEviction() {
        let cache = EditorPositions()
        let url = URL(fileURLWithPath: "/a/notes.md")
        let range = NSRange(location: 100, length: 5)
        cache.remember(url, selection: range, origin: NSPoint(x: 0, y: 220))
        XCTAssertEqual(cache.position(for: url)?.origin.y, 220)
        XCTAssertEqual(cache.position(for: url)?.selection, range)
        XCTAssertNil(cache.position(for: URL(fileURLWithPath: "/b/notes.md")))
        for i in 1...100 {
            cache.remember(URL(fileURLWithPath: "/a/\(i).md"), selection: range, origin: .zero)
        }
        XCTAssertNil(cache.position(for: url))
    }
}
