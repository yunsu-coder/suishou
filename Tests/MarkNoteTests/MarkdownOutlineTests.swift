import XCTest
@testable import MarkNote

final class MarkdownOutlineTests: XCTestCase {
    func testHeadingsSkipCodeAndRetainDistinctUTF16Positions() {
        let note = "✨ 开场\r\n# 同名\r\n````swift\r\n# 示例文本\r\n```\r\n# 仍在代码里\r\n````\r\n  ## 同名 ##\r\n    # 缩进代码\r\n###标题缺少空格"
        let entries = MarkdownOutlineEntry.entries(in: note)

        XCTAssertEqual(entries.map(\.title), ["同名", "同名"])
        XCTAssertEqual(entries.map(\.level), [1, 2])
        XCTAssertEqual(entries.map { (note as NSString).substring(with: $0.range) },
                       ["# 同名\r\n", "  ## 同名 ##\r\n"])
        XCTAssertNotEqual(entries.first?.id, entries.last?.id)
    }

    func testTildeFenceAndLiteralTrailingHash() {
        let note = "~~~\n## Code\n~~~~\n# C#\n###### 最深标题"
        XCTAssertEqual(MarkdownOutlineEntry.entries(in: note).map(\.title), ["C#", "最深标题"])
    }
}
