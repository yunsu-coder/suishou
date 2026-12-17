import SwiftUI

/// A snapshot keeps navigation stable even when a favorite is removed mid-preview.
struct AssetGallery: View {
    typealias Item = NotesStore.AttachmentItem
    @State private var items: [Item]
    let path: (Item) -> String
    let onBrowse: (Item) -> Void
    let toggleFavorite: (Item) -> Void
    @Environment(NotesStore.self) private var store
    @State private var index: Int

    init(items: [Item], initial: Item, path: @escaping (Item) -> String,
         onBrowse: @escaping (Item) -> Void, toggleFavorite: @escaping (Item) -> Void) {
        _items = State(initialValue: items.isEmpty ? [initial] : items)
        self.path = path
        self.onBrowse = onBrowse
        self.toggleFavorite = toggleFavorite
        _index = State(initialValue: items.firstIndex(where: { $0.id == initial.id }) ?? 0)
    }

    var body: some View {
        let item = items[index]
        let image = AssetSyntax.kind(forExt: item.url.pathExtension) == .image
        let key = path(item)
        let entry = store.assetLibrary.entries[key]
        MediaPreviewSheet(title: item.name, subtitle: key,
                          imageURL: image ? item.url : nil, videoURL: image ? nil : item.url,
                          pageURL: entry?.source?.page,
                          extra: AnyView(controls(item, favorite: entry?.favorite == true)))
            .id(item.id)
    }

    private func controls(_ item: Item, favorite: Bool) -> some View {
        HStack(spacing: 8) {
            Button { toggleFavorite(item) } label: {
                Image(systemName: favorite ? "star.fill" : "star")
                    .foregroundStyle(favorite ? Color.orange : Color.secondary)
            }
            .help(_L("切换收藏 (F)", "Toggle favorite (F)"))
            .keyboardShortcut("f", modifiers: [])
            Divider().frame(height: 14)
            Button { step(-1) } label: { Image(systemName: "chevron.left") }
                .keyboardShortcut(.leftArrow, modifiers: []).disabled(index == 0)
            Text("\(index + 1) / \(items.count)").font(.caption.monospacedDigit())
            Button { step(1) } label: { Image(systemName: "chevron.right") }
                .keyboardShortcut(.rightArrow, modifiers: []).disabled(index == items.count - 1)
        }.controlSize(.small)
    }

    private func step(_ delta: Int) {
        guard items.indices.contains(index + delta) else { return }
        index += delta
        onBrowse(items[index])
    }
}

struct AssetTagsSheet: View {
    let keys: [String]
    @Environment(NotesStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var added: Set<String> = []
    @State private var removed: Set<String> = []

    private var newTags: Set<String> {
        let fields = input.components(separatedBy: CharacterSet(charactersIn: ",，、;；\n"))
        return added.union(fields.map { $0.trimmed }.filter { !$0.isEmpty })
    }

    var body: some View {
        let records = store.assetLibrary.entries
        let allTags = Set(records.values.flatMap(\.tags)).union(added).sorted()
        VStack(alignment: .leading, spacing: 14) {
            Label(_L("整理标签 · \(keys.count) 项", "Tags · \(keys.count) items"), systemImage: "tag.fill")
                .font(.headline).foregroundStyle(appAppearance.accent)
            TextField(_L("添加标签，用逗号分隔", "Add tags, separated by commas"), text: $input)
                .textFieldStyle(.roundedBorder)
            if !allTags.isEmpty {
                Text(_L("勾选应用到全部，减号表示仅部分素材拥有。", "Check to apply to all. A dash indicates a partial selection."))
                    .foregroundStyle(.secondary).font(.caption)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112))], alignment: .leading, spacing: 8) {
                        ForEach(allTags, id: \.self) { tag in
                            let count = keys.filter { records[$0]?.tags.contains(tag) == true }.count
                            let checked = added.contains(tag) || (!removed.contains(tag) && count == keys.count)
                            let partial = !checked && !removed.contains(tag) && count > 0
                            Button {
                                if checked {
                                    added.remove(tag)
                                    removed.insert(tag)
                                } else {
                                    removed.remove(tag)
                                    added.insert(tag)
                                }
                            } label: {
                                Label(tag, systemImage: checked ? "checkmark.circle.fill" : (partial ? "minus.circle" : "circle"))
                                    .lineLimit(1).padding(6)
                                    .foregroundStyle(checked ? appAppearance.accent : Color.primary)
                            }
                            .buttonStyle(.plain).help(tag)
                        }
                    }
                }.frame(maxHeight: 180)
            }
            if let error = store.assetLibrary.errorMessage {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(_L("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(_L("保存", "Save")) {
                    let additions = newTags
                    if store.assetLibrary.update(keys, change: { _, entry in
                        entry.tags = Set(entry.tags).subtracting(removed).union(additions).sorted()
                    }) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newTags.isEmpty && removed.isEmpty)
            }
        }
        .padding(20).frame(width: 420)
    }
}

struct AssetDetailsSheet: View {
    let item: NotesStore.AttachmentItem
    let path: String
    let onCount: (Int) -> Void
    let onOpenBoard: (UUID) -> Void
    @Environment(NotesStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    private struct Hit: Identifiable, Sendable {
        let id: String
        let excerpt: String
    }
    @State private var hits: [Hit]?
    @State private var unreadable = 0
    @State private var boards: [InspirationBoard] = []

    var body: some View {
        let entry = store.assetLibrary.entries[path]
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "info.circle.fill").foregroundStyle(appAppearance.accent)
                Text(item.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(_L("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if let tags = entry?.tags, !tags.isEmpty {
                Text(tags.map { "#" + $0 }.joined(separator: "   "))
                    .font(.callout).foregroundStyle(appAppearance.accent).lineLimit(3)
            }
            if let source = entry?.source {
                VStack(alignment: .leading, spacing: 5) {
                    Text(source.title).lineLimit(2).textSelection(.enabled)
                    HStack {
                        Text(source.saved.formatted(date: .abbreviated, time: .shortened))
                        Spacer()
                        if let page = source.page, ["http","https"].contains(page.scheme?.lowercased() ?? "") {
                            Link(destination: page) {
                                Label(page.host ?? _L("打开来源", "Open source"), systemImage: "arrow.up.right.square")
                            }.help(page.absoluteString)
                        }
                    }.font(.caption)
                }
                .padding(10)
                .background(appAppearance.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            }
            Divider()
            if !boards.isEmpty {
                if PluginManager.shared.allViews().contains(where: { $0.type == .inspiration }) {
                    Menu {
                        ForEach(boards) { board in
                            Button(board.name) { onOpenBoard(board.id); dismiss() }
                        }
                    } label: {
                        Label(_L("在灵感板中查看 · \(boards.count)", "Open in board · \(boards.count)"),
                              systemImage: "rectangle.3.group.fill")
                    }
                    .fixedSize().controlSize(.small)
                } else {
                    Text(boards.map(\.name).joined(separator: " · ")).font(.caption).lineLimit(2)
                }
            }
            if let hits {
                Label(_L("提及此素材 · \(hits.count) 篇", "Mentions · \(hits.count)"), systemImage: "link")
                    .font(.subheadline.weight(.semibold))
                Text(_L("按文件名匹配，包含当前草稿和纯文字提及。", "Filename matches include the current draft and plain text."))
                    .font(.caption).foregroundStyle(.secondary)
                if unreadable > 0 {
                    Text(_L("\(unreadable) 个文件无法读取", "\(unreadable) unreadable files")).font(.caption).foregroundStyle(.orange)
                }
                if hits.isEmpty {
                    Text(_L("没有找到提及这份素材的笔记", "No mentions found"))
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 70)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(hits) { hit in
                                Button {
                                    dismiss()
                                    if store.loadedNoteID != hit.id || store.previewMedium != nil { store.openNote(hit.id) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Label(hit.id, systemImage: "doc.text").lineLimit(1).truncationMode(.middle)
                                        Text(hit.excerpt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    .padding(9).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain).help(hit.id)
                            }
                        }
                    }.frame(maxHeight: 240)
                }
            } else {
                ProgressView(_L("正在检查笔记…", "Checking notes…")).frame(maxWidth: .infinity, minHeight: 80)
            }
        }
        .padding(18).frame(width: 450)
        .task(id: item.id) {
            let root = store.notesDir
            if let collection = try? BoardCollection.load(root.appendingPathComponent(".inspiration-boards.json")) {
                boards = collection.boards.filter { board in board.cards.contains { $0.path == path } }
            }
            let result = await Self.lookup(root: root, name: item.name, draftID: store.loadedNoteID, draft: store.workingText)
            guard !Task.isCancelled, root == store.notesDir else { return }
            hits = result.0
            unreadable = result.1
            if unreadable == 0 { onCount(result.0.count) }
        }
    }

    private nonisolated static func lookup(root: URL, name: String, draftID: String?, draft: String) async -> ([Hit], Int) {
        let target = NotesStore.normalizedMaterialName(name)
        var matches: [Hit] = []
        var skipped = 0
        func inspect(_ text: String, id: String) {
            guard !target.isEmpty, text.contains(name) || NotesStore.normalizedMaterialName(text).contains(target) else { return }
            let decoded = text.removingPercentEncoding ?? text
            let index = decoded.range(of: name, options: [.caseInsensitive, .widthInsensitive])?.lowerBound ?? decoded.startIndex
            let start = decoded.index(index, offsetBy: -34, limitedBy: decoded.startIndex) ?? decoded.startIndex
            let excerpt = decoded[start...].prefix(126).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            matches.append(Hit(id: id, excerpt: excerpt))
        }
        if let draftID { inspect(draft, id: draftID) }
        for url in Workspace.walk(root) {
            if Task.isCancelled { break }
            guard Workspace.isEditorText(url.pathExtension) else { continue }
            let id = Workspace.relativeID(url, root: root)
            if id == draftID { continue }
            guard let body = TextDecoding.string(contentsOf: url) else { skipped += 1; continue }
            inspect(body, id: id)
        }
        return (matches, skipped)
    }
}
