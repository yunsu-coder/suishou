import Foundation
import CryptoKit

/// Keep the selected words, not the surrounding paragraphs. A fingerprint disambiguates repeated phrases.
struct BoardExcerpt: Codable, Equatable {
    var noteID: String
    let quote: String
    let offset: Int
    let line: Int
    private let fingerprint: Data

    init?(noteID: String, body: String, selection: NSRange) {
        guard selection.length > 0, let range = Range(selection, in: body) else { return nil }
        let content = String(body[range])
        guard !content.trimmed.isEmpty else { return nil }
        self.noteID = noteID
        quote = content
        offset = selection.location
        line = 1 + body[..<range.lowerBound].lazy.filter(\.isNewline).count
        fingerprint = Self.context(body as NSString, selection)
    }

    private static func context(_ body: NSString, _ range: NSRange) -> Data {
        let start = max(0, range.location - 32)
        let end = min(body.length, NSMaxRange(range) + 32)
        let left = body.substring(with: NSRange(location: start, length: range.location - start))
        let right = body.substring(with: NSRange(location: NSMaxRange(range), length: end - NSMaxRange(range)))
        return Data(SHA256.hash(data: Data((left + "\u{0}" + right).utf8)))
    }

    enum Match {
        case found(NSRange), ambiguous, missing
    }

    func locate(in body: String) -> Match {
        guard !quote.isEmpty else { return .missing }
        let source = body as NSString
        var start = 0
        var first: NSRange?
        var contextual: NSRange?
        var repeated = false
        while start < source.length {
            let hit = source.range(of: quote, options: .literal, range: NSRange(location: start, length: source.length - start))
            guard hit.location != NSNotFound, hit.length > 0 else { break }
            if first == nil { first = hit } else { repeated = true }
            if Self.context(source, hit) == fingerprint {
                if contextual != nil { return .ambiguous }
                contextual = hit
            }
            start = hit.location + 1
        }
        if let contextual { return .found(contextual) }
        guard let first else { return .missing }
        return repeated ? .ambiguous : .found(first)
    }

    func markdown(annotation: String, includeSource: Bool) -> String {
        let lines = quote.components(separatedBy: .newlines).map { "> " + $0 }
        var blocks = [lines.joined(separator: "\n")]
        if includeSource {
            let name = noteID.replacingOccurrences(of: "`", with: "ˋ")
            blocks.append(_L("摘自 `\(name)` · 摘录时第 \(line) 行", "From `\(name)` · line \(line) at capture"))
        }
        if !annotation.trimmed.isEmpty { blocks.append(annotation.trimmed) }
        return blocks.joined(separator: "\n\n")
    }
}
