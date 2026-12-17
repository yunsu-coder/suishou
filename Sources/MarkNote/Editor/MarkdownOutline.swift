import Foundation

struct MarkdownOutlineEntry: Identifiable, Equatable {
    let level: Int
    let title: String
    let range: NSRange

    var id: Int { range.location }

    static func entries(in source: String) -> [Self] {
        let text = source as NSString
        var entries: [Self] = []
        var fence: (marker: Character, length: Int)?
        var offset = 0
        while offset < text.length {
            let range = text.lineRange(for: NSRange(location: offset, length: 0))
            let line = text.substring(with: range).trimmingCharacters(in: .newlines)
            offset = NSMaxRange(range)
            let leading = line.prefix(while: { $0 == " " }).count
            guard leading <= 3 else { continue }
            let content = line.dropFirst(leading)
            if let marker = content.first, marker == "`" || marker == "~" {
                let length = content.prefix(while: { $0 == marker }).count
                let suffix = content.dropFirst(length)
                if let open = fence {
                    if marker == open.marker, length >= open.length,
                       suffix.allSatisfy({ $0 == " " || $0 == "\t" }) { fence = nil }
                } else if length >= 3, marker == "~" || !suffix.contains("`") {
                    fence = (marker, length)
                }
                continue
            }
            guard fence == nil else { continue }
            let level = content.prefix(while: { $0 == "#" }).count
            let remainder = content.dropFirst(level)
            guard (1...6).contains(level), let separator = remainder.first,
                  separator == " " || separator == "\t" else { continue }
            let heading = remainder.trimmingCharacters(in: .whitespaces)
            let trailing = heading.reversed().prefix(while: { $0 == "#" }).count
            let prefix = heading.dropLast(trailing)
            let title = trailing > 0 && prefix.last?.isWhitespace == true
                ? prefix.trimmingCharacters(in: .whitespaces) : heading
            guard !title.isEmpty else { continue }
            entries.append(Self(level: level, title: title, range: range))
        }
        return entries
    }
}
