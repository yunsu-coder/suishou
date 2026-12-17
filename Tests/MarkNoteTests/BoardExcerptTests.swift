import XCTest
@testable import MarkNote

final class BoardExcerptTests: XCTestCase {
    func testUTF16AndRepeatedSentence() throws {
        let sentence = "窗外的风停了。"
        let body = "🌙第一章\n\(sentence)\n她抬头。\n\(sentence)"
        let selection = (body as NSString).range(of: sentence, options: .backwards)
        let excerpt = try XCTUnwrap(BoardExcerpt(noteID: "章节/起点.md", body: body, selection: selection))
        XCTAssertEqual(excerpt.line, 4)
        guard case .found(let exact) = excerpt.locate(in: body) else { return XCTFail("Expected original context") }
        XCTAssertEqual(exact, selection)
        guard case .found(let moved) = excerpt.locate(in: "🍃\n" + sentence) else { return XCTFail("Expected unique match") }
        XCTAssertEqual(moved.location, 3)
        guard case .ambiguous = excerpt.locate(in: sentence + "\n" + sentence) else { return XCTFail("Unexpected match") }
        guard case .missing = excerpt.locate(in: "原文已经改写") else { return XCTFail("Missing quote") }
        XCTAssertFalse(excerpt.markdown(annotation: "批注", includeSource: false).contains("起点.md"))
    }

    func testExistingTextCardsRemainReadable() throws {
        let old = Data(#"{"path":"text:one","caption":"原有的文字卡"}"#.utf8)
        let card = try JSONDecoder().decode(InspirationBoard.Card.self, from: old)
        XCTAssertNil(card.excerpt)
        XCTAssertEqual(card.caption, "原有的文字卡")
    }
}
