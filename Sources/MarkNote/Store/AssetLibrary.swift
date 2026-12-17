import Foundation
import Observation

/// Keys follow the same relative path convention as the editor and collector.
@MainActor @Observable
final class AssetLibrary {
    struct Source: Codable, Equatable {
        let title: String
        let page: URL?
        let saved: Date
        let batchID: UUID?

        init(_ candidate: CollectCandidate, batchID: UUID) {
            self.batchID = batchID
            title = String(candidate.title.prefix(240))
            saved = Date()
            // Keep the human-facing page only. Do not persist signed download URLs.
            if let url = candidate.pageURL, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
               ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host != nil {
                parts.user = nil
                parts.password = nil
                parts.fragment = nil
                let ids = parts.queryItems?.filter { ["v", "id", "p", "aid", "bvid"].contains($0.name) } ?? []
                parts.queryItems = ids.isEmpty ? nil : ids
                page = parts.url
            } else { page = nil }
        }
    }

    struct Entry: Codable, Equatable {
        var favorite = false
        var tags: [String] = []
        var source: Source?
    }

    private let file: URL?
    private(set) var entries: [String: Entry] = [:]
    var errorMessage: String?

    init(root: URL? = nil) {
        file = root?.appendingPathComponent(".asset-library.json")
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do { entries = try Self.read(file) }
        catch { errorMessage = error.localizedDescription }
    }

    private static func read(_ url: URL) throws -> [String: Entry] {
        try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: url))
    }

    @discardableResult
    func update(_ paths: [String], change: (String, inout Entry) -> Void) -> Bool {
        guard let file, !paths.isEmpty else { return false }
        do {
            // Re-read before edits to preserve changes from other windows and refuse malformed files.
            var next = FileManager.default.fileExists(atPath: file.path) ? try Self.read(file) : [:]
            for key in paths {
                var entry = next[key] ?? Entry()
                change(key, &entry)
                next[key] = entry == Entry() ? nil : entry
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(next).write(to: file, options: .atomic)
            entries = next
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
