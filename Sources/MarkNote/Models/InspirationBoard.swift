import Foundation

struct InspirationBoard: Identifiable, Codable, Equatable {
    struct Card: Codable, Equatable, Identifiable {
        let path: String
        var caption = ""
        var excerpt: BoardExcerpt?
        var id: String { path }
        var isText: Bool { path.hasPrefix("text:") }
        static func text(_ body: String = "") -> Card {
            Card(path: "text:" + UUID().uuidString, caption: body)
        }
    }

    let id: UUID
    var title: String
    var summary = ""
    var cards: [Card] = []

    init(title: String) {
        id = UUID()
        self.title = title
    }

    var name: String { title.trimmed.isEmpty ? _L("未命名灵感板", "Untitled board") : title.trimmed }

    @discardableResult mutating func append(_ paths: [String]) -> Int {
        var seen = Set(cards.map(\.path))
        let before = cards.count
        for path in paths where seen.insert(path).inserted { cards.append(Card(path: path)) }
        return cards.count - before
    }
}

struct BoardCollection: Codable, Equatable {
    var boards: [InspirationBoard]
    var active: UUID

    init() {
        let first = InspirationBoard(title: _L("我的灵感", "My inspiration"))
        boards = [first]
        active = first.id
    }

    var index: Int { boards.firstIndex { $0.id == active } ?? 0 }

    mutating func create() {
        let board = InspirationBoard(title: _L("灵感板 \(boards.count + 1)", "Board \(boards.count + 1)"))
        boards.append(board)
        active = board.id
    }

    static func load(_ url: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return .init() }
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard !value.boards.isEmpty, Set(value.boards.map(\.id)).count == value.boards.count,
              value.boards.allSatisfy({ Set($0.cards.map(\.path)).count == $0.cards.count }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}

/// Publishing works on a snapshot of the workspace inventory. Board paths never grant file access.
struct BoardPublication: Sendable {
    struct Asset: Sendable {
        let url: URL?
        let path: String
        let title: String
        let tags: [String]
        let page: URL?
        let caption: String
    }

    let title: String
    let summary: String
    let assets: [Asset]
    let includeInfo: Bool

    private func plain(_ text: String) -> String {
        let special = CharacterSet(charactersIn: "\\[]*_<>#`|")
        return text.split(whereSeparator: \.isNewline).joined(separator: " ").unicodeScalars.map {
            (special.contains($0) ? "\\" : "") + String($0)
        }.joined()
    }

    func markdown(exportedPaths: [String: String] = [:]) -> String {
        var blocks = ["# " + plain(title)]
        if !summary.trimmed.isEmpty { blocks.append(summary.trimmed) }
        var number = 0
        for asset in assets {
            if asset.url == nil {
                if !asset.caption.trimmed.isEmpty { blocks.append(asset.caption.trimmed) }
                continue
            }
            number += 1
            let path = exportedPaths[asset.path] ?? asset.path
            let name = (path as NSString).lastPathComponent
            blocks.append("## \(number). " + plain(asset.title))
            let ref = AssetSyntax.reference(name: name, path: path)
            if !exportedPaths.isEmpty, AssetSyntax.kind(forExt: (name as NSString).pathExtension) == .file {
                blocks.append("[\(plain(name))](\(AssetSyntax.escapePath(path)))")
            } else {
                blocks.append(ref)
            }
            if !asset.caption.trimmed.isEmpty { blocks.append(asset.caption.trimmed) }
            if includeInfo {
                var meta = asset.tags.map { "#" + plain($0) }
                if let page = asset.page, ["http","https"].contains(page.scheme?.lowercased() ?? "") {
                    let href = page.absoluteString.replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
                    meta.append("[\(plain(page.host ?? _L("来源", "Source")))](\(href))")
                }
                if !meta.isEmpty { blocks.append("> " + meta.joined(separator: " · ")) }
            }
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    func export(to parent: URL, progress: @Sendable (Int) async -> Void) async throws -> URL {
        let fm = FileManager.default
        let staging = parent.appendingPathComponent(".inspiration-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            let media = staging.appendingPathComponent("assets", isDirectory: true)
            try fm.createDirectory(at: media, withIntermediateDirectories: false)
            var paths = [String: String]()
            for (i, asset) in assets.enumerated() {
                try Task.checkCancellation()
                guard let original = asset.url else {
                    await progress(i + 1)
                    continue
                }
                let values = try original.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
                let name = Workspace.uniqueName(in: media, fileName: original.lastPathComponent)
                try fm.copyItem(at: original, to: media.appendingPathComponent(name))
                paths[asset.path] = "assets/" + name
                await progress(i + 1)
            }
            try Task.checkCancellation()
            try markdown(exportedPaths: paths).write(to: staging.appendingPathComponent("index.md"), atomically: true, encoding: .utf8)
            let folder = Workspace.uniqueName(in: parent, fileName: NotesStore.noteStem(title))
            let result = parent.appendingPathComponent(folder, isDirectory: true)
            try fm.moveItem(at: staging, to: result)
            return result
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }
}
