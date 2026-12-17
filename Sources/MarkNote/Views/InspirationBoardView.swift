import SwiftUI
import AppKit

/// The board keeps references, never copies originals unless the user exports.
struct InspirationBoardView: View {
    typealias Item = NotesStore.AttachmentItem
    var initialPaths: [String] = []
    var targetBoard: UUID?
    var targetCard: String?
    var onPublish: (() -> Void)? = nil
    @Environment(NotesStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mainViewKind") private var mainViewKind = "editor"
    @State private var collection = BoardCollection()
    @State private var lastSaved: BoardCollection?
    @State private var file: URL?
    @State private var pending: [String] = []
    @State private var inventory: [String: Item] = [:]
    @State private var orderedKeys: [String] = []
    @State private var query = ""
    @State private var favorites = false
    @State private var includeInfo = true
    @State private var saveTask: Task<Void, Never>?
    @State private var exportTask: Task<Void, Never>?
    @State private var completed = 0
    @State private var target: String?
    @State private var scrollTarget: String?
    @State private var dragToken = UUID().uuidString
    @FocusState private var editingCard: String?
    @State private var errorText: String?
    @State private var feedback: String?
    @State private var confirmRemove = false
    @State private var preview: Item?
    @State private var showPoster = false
    @State private var undoBoard: BoardCollection?
    @State private var readFailure: String?
    @State private var exporting = false
    @State private var afterRemoval: BoardCollection?
    @State private var discard = false
    @State private var confirmDiscard = false

    private var board: InspirationBoard { collection.boards[collection.index] }
    private var accent: Color { appAppearance.accent }
    private var picked: Set<String> { Set(board.cards.map(\.path)) }
    private var missing: Int { board.cards.filter { !$0.isText && inventory[$0.path] == nil }.count }
    private var hasContent: Bool {
        board.cards.contains { !$0.isText || $0.excerpt != nil || !$0.caption.trimmed.isEmpty }
    }

    private var available: [String] {
        let term = query.trimmed
        return orderedKeys.filter { key in
            let entry = store.assetLibrary.entries[key]
            if favorites && entry?.favorite != true { return false }
            return term.isEmpty || (inventory[key]?.name.localizedStandardContains(term) ?? false)
                || entry?.tags.contains(where: { $0.localizedStandardContains(term) }) == true
                || entry?.source?.title.localizedStandardContains(term) == true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let readFailure {
                ContentUnavailableView(_L("灵感板读取失败", "Could not read boards"),
                                       systemImage: "exclamationmark.triangle", description: Text(readFailure))
            } else {
                HStack(spacing: 0) {
                    library.frame(width: 280)
                    Divider()
                    editor
                }
                .disabled(exporting)
                Divider()
                bottomBar
            }
        }
        .frame(minWidth: 800, idealWidth: 930, minHeight: 520, idealHeight: 640)
        .background(Color(nsColor: appAppearance.editorBackground))
        .interactiveDismissDisabled(exporting || collection != lastSaved && lastSaved != nil)
        .onAppear {
            guard file == nil else { return }
            let url = store.notesDir.appendingPathComponent(".inspiration-boards.json")
            file = url
            do {
                let value = try BoardCollection.load(url)
                collection = value
                lastSaved = value
                if let targetBoard, value.boards.contains(where: { $0.id == targetBoard }) {
                    collection.active = targetBoard
                    scrollTarget = targetCard
                }
                reload()
                pending = initialPaths.filter { inventory[$0] != nil }
            } catch { readFailure = error.localizedDescription }
        }
        .task(id: feedback) {
            guard feedback != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { feedback = nil }
        }
        .onChange(of: collection) { _, _ in
            guard lastSaved != nil, collection != lastSaved else { return }
            if let afterRemoval, afterRemoval != collection {
                undoBoard = nil
                self.afterRemoval = nil
            }
            saveTask?.cancel()
            saveTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                if !Task.isCancelled { save() }
            }
        }
        .onChange(of: store.notesDir) { _, _ in exportTask?.cancel(); save(); dismiss() }
        .onReceive(NotificationCenter.default.publisher(for: .assetsChanged)) { _ in reload() }
        .onDisappear { saveTask?.cancel(); exportTask?.cancel(); save() }
        .sheet(isPresented: $showPoster) {
            BoardPosterView(title: board.name, photos: photos)
        }
        .sheet(item: $preview) { item in
            let kind = AssetSyntax.kind(forExt: item.url.pathExtension)
            MediaPreviewSheet(title: item.name, imageURL: kind == .image ? item.url : nil,
                              videoURL: kind == .video ? item.url : nil)
        }
        .confirmationDialog(_L("移除「\(board.name)」？", "Remove “\(board.name)”?"),
                            isPresented: $confirmRemove, titleVisibility: .visible) {
            Button(_L("移除灵感板", "Remove board"), role: .destructive) {
                undoBoard = collection
                var next = collection
                next.boards.remove(at: next.index)
                if let first = next.boards.first { next.active = first.id } else { next = BoardCollection() }
                collection = next
                afterRemoval = next
            }
        } message: {
            Text(_L("仅移除编排和构思。原文件和已生成的笔记会保留。", "Originals and published notes will be kept."))
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.3.group.fill").font(.title2).foregroundStyle(accent)
            Text(_L("灵感板", "Boards")).font(.headline)
            if readFailure == nil {
                Menu {
                    ForEach(collection.boards) { option in
                        Button {
                            collection.active = option.id
                            undoBoard = nil
                        } label: {
                            Label(option.name + " · " + String(option.cards.count),
                                  systemImage: option.id == board.id ? "checkmark" : "rectangle.stack")
                        }
                    }
                    Divider()
                    Button(_L("新建灵感板", "New board")) { createBoard() }
                    Button(_L("复制当前板", "Duplicate board")) {
                        let original = board
                        var copy = InspirationBoard(title: original.name + _L(" 副本", " copy"))
                        copy.cards = original.cards
                        copy.summary = original.summary
                        collection.boards.append(copy)
                        collection.active = copy.id
                    }
                    Button(_L("移除当前板…", "Remove board…"), role: .destructive) { confirmRemove = true }
                } label: { Text(board.name).lineLimit(1) }
                .frame(maxWidth: 220).disabled(exporting)
                Button { createBoard() } label: { Image(systemName: "plus") }
                    .help(_L("新建灵感板", "New board")).disabled(exporting)
                if undoBoard != nil {
                    Button(_L("撤销移除", "Undo removal")) {
                        if let undoBoard { collection = undoBoard }
                        undoBoard = nil
                    }.disabled(exporting)
                }
            }
            Spacer()
            if lastSaved != nil {
                Text(collection == lastSaved ? _L("已保存", "Saved") : _L("未保存", "Unsaved"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if errorText != nil && collection != lastSaved {
                Button(_L("放弃更改…", "Discard changes…")) { confirmDiscard = true }
                    .disabled(exporting)
                    .confirmationDialog(_L("放弃本窗口中未保存的更改？", "Discard unsaved changes?"), isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button(_L("放弃并关闭", "Discard and close"), role: .destructive) {
                            discard = true
                            saveTask?.cancel()
                            dismiss()
                        }
                    }
            }
            Button(_L("完成", "Done")) { if save() { dismiss() } }
                .keyboardShortcut(.cancelAction).disabled(exporting)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var library: some View {
        let keys = available
        let used = picked
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(_L("工作台素材", "Workspace")).font(.headline)
                Text("\(keys.count)").foregroundStyle(.secondary).font(.caption.monospacedDigit())
                Spacer()
                Button { favorites.toggle() } label: {
                    Image(systemName: favorites ? "star.fill" : "star").foregroundStyle(favorites ? Color.orange : Color.secondary)
                }.help(_L("只看收藏", "Favorites only"))
                Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help(_L("刷新素材", "Refresh library"))
            }.buttonStyle(.plain)
            TextField(_L("搜索名称、标签、标题", "Search names, tags or titles"), text: $query)
                .textFieldStyle(.roundedBorder)
            if !pending.isEmpty {
                HStack {
                    Button(_L("加入选中的 \(pending.count) 项", "Add \(pending.count) selected")) {
                        add(pending)
                        pending = []
                    }.buttonStyle(.borderedProminent)
                    Spacer()
                    Button { pending = [] } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
                .padding(8).background(accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
            }
            if keys.isEmpty {
                Text(_L("暂无可用素材。可以先在素材网格导入。", "No matching assets. Import files from the grid."))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        ForEach(keys, id: \.self) { key in
                            if let item = inventory[key] {
                                libraryTile(item, key: key, included: used.contains(key))
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(LinearGradient(colors: [accent.opacity(0.09), accent.opacity(0.02)], startPoint: .topLeading, endPoint: .bottom))
    }

    private func libraryTile(_ item: Item, key: String, included: Bool) -> some View {
        Button { add([key]) } label: {
            VStack(alignment: .leading, spacing: 4) {
                thumbnail(item, width: 116, height: 82)
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: included ? "checkmark.circle.fill" : "plus.circle.fill")
                            .font(.title3).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, included ? accent : .black.opacity(0.55)).padding(5)
                    }
                Text(item.name).font(.caption).lineLimit(1).truncationMode(.middle).frame(width: 114, alignment: .leading)
            }
        }.buttonStyle(.plain).disabled(included).help(item.name)
    }

    private func thumbnail(_ item: Item, width: CGFloat, height: CGFloat) -> some View {
        AssetThumbView(item: item, symbol: AssetGridView.symbol(for: item.url.pathExtension))
            .frame(width: width, height: height)
            .background(accent.opacity(0.075))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var editor: some View {
        let current = board.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField(_L("给这组灵感起个名字", "Board name"), text: boardText(\.title, id: current))
                    .textFieldStyle(.plain).font(.system(size: 22, weight: .bold, design: .rounded))
                Button { addText(after: board.cards.last?.id) } label: {
                    Label(_L("文字卡", "Text card"), systemImage: "text.badge.plus")
                }
                .help(_L("新增 Markdown 文字卡", "New Markdown text card"))
            }
            TextField(_L("写下创作方向、场景氛围或这组素材的用途…", "Describe the mood or purpose…"),
                      text: boardText(\.summary, id: current), axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...4).font(.callout)
            Divider()
            if board.cards.isEmpty {
                ContentUnavailableView(_L("从左侧挑一份素材", "Choose an asset on the left"), systemImage: "square.stack.3d.up",
                    description: Text(_L("排好顺序，写下构思，就能生成一篇笔记。", "Arrange cards and add captions, then publish a note.")))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(Array(board.cards.enumerated()), id: \.element.id) { index, card in
                                row(card, index: index).id(card.id)
                            }
                        }.padding(.vertical, 2)
                    }
                    .onChange(of: scrollTarget, initial: true) { _, next in
                        if let next {
                            proxy.scrollTo(next, anchor: .center)
                            scrollTarget = nil
                        }
                    }
                }.id(board.id)
            }
            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled)
            } else if let feedback {
                Text(feedback).font(.caption).foregroundStyle(accent)
            }
        }.padding(18)
    }

    private func row(_ card: InspirationBoard.Card, index: Int) -> some View {
        let item = inventory[card.path]
        let info = store.assetLibrary.entries[card.path]
        return HStack(spacing: 12) {
            VStack(spacing: 8) {
                Button { move(index, to: index - 1) } label: { Image(systemName: "chevron.up") }.disabled(index == 0)
                Text(String(format: "%02d", index + 1)).font(.caption.monospacedDigit()).foregroundStyle(accent)
                    .padding(.horizontal, 4).contentShape(Rectangle())
                    .draggable(dragToken + card.id)
                    .help(_L("拖动序号调整顺序", "Drag the number to reorder"))
                Button { move(index, to: index + 1) } label: { Image(systemName: "chevron.down") }.disabled(index + 1 == board.cards.count)
            }.buttonStyle(.plain)
            if let excerpt = card.excerpt {
                excerptCard(card, excerpt: excerpt)
            } else if card.isText {
                textCard(card)
            } else {
            if let item {
                Button {
                    let kind = AssetSyntax.kind(forExt: item.url.pathExtension)
                    if kind == .image || kind == .video { preview = item }
                    else { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                } label: { thumbnail(item, width: 102, height: 82) }
                .buttonStyle(.plain).help(item.name)
            } else {
                Label(_L("文件缺失", "Missing"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).frame(width: 102, height: 82)
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(info?.source?.title.nonemptyBoardText ?? item?.name ?? card.path)
                        .font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        .help(card.path)
                    Spacer()
                    Button { remove(card.path) } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help(_L("从板上移除，保留文件", "Remove card, keep original"))
                }
                TextField(_L("记一下打动你的细节…", "What caught your eye?"), text: caption(card.path, boardID: board.id), axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...5)
                if let info, !info.tags.isEmpty || info.source?.page?.host != nil {
                    Text((info.tags.map { "#" + $0 } + [info.source?.page?.host].compactMap { $0 }).joined(separator: "  ·  "))
                        .lineLimit(1).font(.caption).foregroundStyle(accent)
                }
            }
            }
        }
        .padding(10).background(accent.opacity(card.isText ? 0.10 : 0.054), in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(accent.opacity(target == card.id ? 0.9 : 0.13)))
        .dropDestination(for: String.self) { values, _ in
            guard let token = values.first, token.hasPrefix(dragToken) else { return false }
            let id = String(token.dropFirst(dragToken.count))
            guard let from = board.cards.firstIndex(where: { $0.id == id }),
                  let to = board.cards.firstIndex(where: { $0.id == card.id }), from != to else { return false }
            var cards = board.cards
            let moved = cards.remove(at: from)
            cards.insert(moved, at: to)
            let current = collection.index
            collection.boards[current].cards = cards
            return true
        } isTargeted: { over in
            if over { target = card.id } else if target == card.id { target = nil }
        }
        .contextMenu {
            Button(_L("在下方插入文字卡", "Insert text below")) { addText(after: card.id) }
            Button(_L("移到最前", "Move to top")) { reposition(card.id, first: true) }
            Button(_L("移到最后", "Move to bottom")) { reposition(card.id, first: false) }
            Divider()
            Button(_L("移出灵感板", "Remove from board"), role: .destructive) { remove(card.id) }
        }
    }

    private func excerptCard(_ card: InspirationBoard.Card, excerpt: BoardExcerpt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(excerpt.noteID, systemImage: "text.quote")
                    .lineLimit(1).truncationMode(.middle).help(excerpt.noteID)
                    .font(.caption.weight(.medium)).foregroundStyle(accent)
                Spacer()
                Button(_L("回到原文", "Go to source")) {
                    guard save() else { return }
                    guard store.returnToExcerpt(excerpt) else {
                        errorText = _L("暂时无法打开来源笔记，摘录仍保留在板中。", "Source unavailable. Your excerpt remains on the board.")
                        return
                    }
                    mainViewKind = "editor"
                    onPublish?()
                    dismiss()
                }
                .controlSize(.small)
                Button { remove(card.id) } label: { Image(systemName: "xmark.circle") }.buttonStyle(.plain)
            }
            Text(excerpt.quote).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Capsule().fill(accent.opacity(0.55)).frame(width: 3) }
            TextField(_L("写下你的批注…", "Add a comment…"), text: caption(card.id, boardID: board.id), axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...6)
        }
    }

    private func textCard(_ card: InspirationBoard.Card) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(_L("文字 · Markdown", "Text · Markdown"), systemImage: "text.alignleft")
                    .font(.caption.weight(.semibold)).foregroundStyle(accent)
                Spacer()
                Button { remove(card.id) } label: { Image(systemName: "xmark.circle") }.buttonStyle(.plain)
            }
            TextField(_L("写对白、场景说明，或用 ## 写小标题…", "Add text or a ## heading…"),
                      text: caption(card.id, boardID: board.id), axis: .vertical)
                .textFieldStyle(.plain).lineLimit(2...8)
                .focused($editingCard, equals: card.id)
                .onAppear { if card.caption.isEmpty { editingCard = card.id } }
        }
    }

    private func addText(after id: String?) {
        let next = InspirationBoard.Card.text()
        let position = board.cards.firstIndex { $0.id == id }.map { $0 + 1 } ?? board.cards.count
        let current = collection.index
        collection.boards[current].cards.insert(next, at: position)
        scrollTarget = next.id
    }

    private func reposition(_ id: String, first: Bool) {
        guard let index = board.cards.firstIndex(where: { $0.id == id }) else { return }
        var cards = board.cards
        let item = cards.remove(at: index)
        cards.insert(item, at: first ? 0 : cards.count)
        let current = collection.index
        collection.boards[current].cards = cards
        scrollTarget = id
    }

    private func boardText(_ key: WritableKeyPath<InspirationBoard, String>, id: UUID) -> Binding<String> {
        Binding {
            collection.boards.first { $0.id == id }?[keyPath: key] ?? ""
        } set: { value in
            if let index = collection.boards.firstIndex(where: { $0.id == id }) {
                collection.boards[index][keyPath: key] = value
            }
        }
    }

    private func caption(_ path: String, boardID: UUID) -> Binding<String> {
        Binding {
            collection.boards.first { $0.id == boardID }?.cards.first { $0.path == path }?.caption ?? ""
        } set: { text in
            guard let b = collection.boards.firstIndex(where: { $0.id == boardID }),
                  let i = collection.boards[b].cards.firstIndex(where: { $0.path == path }) else { return }
            collection.boards[b].cards[i].caption = text
        }
    }

    private var photos: [BoardPosterView.Photo] {
        board.cards.compactMap { card in
            guard let item = inventory[card.path], AssetSyntax.kind(forExt: item.url.pathExtension) == .image else { return nil }
            return BoardPosterView.Photo(item: item, caption: card.caption)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Text(_L("\(board.cards.count) 项", "\(board.cards.count) items")).font(.callout.monospacedDigit())
            if exporting {
                ProgressView(value: Double(completed), total: Double(max(1, board.cards.count)))
                Text("\(completed) / \(board.cards.count)").font(.caption.monospacedDigit())
                Button(_L("停止", "Stop")) { exportTask?.cancel() }
            } else {
                if missing > 0 {
                    Text(_L("\(missing) 个文件缺失，请恢复或移除", "\(missing) missing. Restore or remove them."))
                        .foregroundStyle(.orange).font(.caption)
                }
                Spacer()
                if !photos.isEmpty {
                    Button { showPoster = true } label: {
                        Label(_L("拼图", "Collage"), systemImage: "square.grid.3x3.fill")
                    }
                }
                Toggle(_L("附标签和来源", "Tags and sources"), isOn: $includeInfo).font(.callout)
                Group {
                    Button(_L("复制 Markdown", "Copy Markdown")) { copyMarkdown() }
                    Button(_L("导出原件…", "Export…")) { exportFolder() }
                    Button(_L("生成笔记", "Create note")) { publish() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                }.disabled(!hasContent || missing > 0)
            }
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func createBoard() {
        undoBoard = nil
        collection.create()
    }

    private func add(_ paths: [String]) {
        let index = collection.index
        let count = collection.boards[index].append(paths.filter { inventory[$0] != nil })
        if count > 0 { scrollTarget = board.cards.last?.id }
        feedback = count == 0 ? _L("已在当前板中", "Already on this board") : _L("已加入 \(count) 项", "Added \(count)")
    }

    private func remove(_ path: String) {
        undoBoard = collection
        let index = collection.index
        collection.boards[index].cards.removeAll { $0.path == path }
        afterRemoval = collection
    }

    private func move(_ index: Int, to destination: Int) {
        guard board.cards.indices.contains(index), board.cards.indices.contains(destination) else { return }
        let current = collection.index
        collection.boards[current].cards.swapAt(index, destination)
    }

    private func reload() {
        let files = store.listAttachments(for: "")
        var items = [String: Item]()
        var keys = [String]()
        for item in files {
            let folder = item.url.deletingLastPathComponent().lastPathComponent
            let key = (folder == "image" ? "img/" : "source/\(folder)/") + item.name
            if items[key] == nil {
                keys.append(key)
                items[key] = item
            }
        }
        inventory = items
        orderedKeys = keys
    }

    @discardableResult private func save() -> Bool {
        guard !discard, let file, let lastSaved, collection != lastSaved else { return true }
        do {
            if FileManager.default.fileExists(atPath: file.path), try BoardCollection.load(file) != lastSaved {
                errorText = _L("灵感板已在其他窗口更改。请先复制 Markdown 保存你的改动。", "Board changed elsewhere. Copy Markdown before closing.")
                return false
            }
            try JSONEncoder().encode(collection).write(to: file, options: .atomic)
            self.lastSaved = collection
            errorText = nil
            return true
        } catch { errorText = error.localizedDescription; return false }
    }

    private func publication() -> BoardPublication? {
        reload()
        guard missing == 0, hasContent else { return nil }
        let assets: [BoardPublication.Asset] = board.cards.compactMap { card in
            if card.isText {
                let text = card.excerpt?.markdown(annotation: card.caption, includeSource: includeInfo) ?? card.caption
                return BoardPublication.Asset(url: nil, path: card.id, title: "", tags: [], page: nil, caption: text)
            }
            guard let item = inventory[card.path] else { return nil }
            let info = store.assetLibrary.entries[card.path]
            let title = (includeInfo ? info?.source?.title.nonemptyBoardText : nil) ?? AssetSyntax.title(item.name)
            return BoardPublication.Asset(url: item.url, path: card.path, title: title,
                                          tags: info?.tags ?? [], page: info?.source?.page, caption: card.caption)
        }
        return BoardPublication(title: board.name, summary: board.summary, assets: assets, includeInfo: includeInfo)
    }

    private func copyMarkdown() {
        guard let value = publication() else { return }
        let board = NSPasteboard.general
        board.clearContents()
        feedback = board.setString(value.markdown(), forType: .string)
            ? _L("已复制 Markdown", "Markdown copied") : _L("无法复制", "Copy failed")
    }

    private func publish() {
        guard let value = publication(), save() else { return }
        guard store.flush(), let id = store.saveCollectedMarkdown(value.markdown(), title: value.title) else {
            errorText = _L("笔记写入失败，灵感板已保留。", "Could not write note. The board is saved.")
            return
        }
        mainViewKind = "editor"
        store.openNote(id)
        onPublish?()
        NotificationCenter.default.post(name: .assetsChanged, object: nil)
        store.showHint(_L("已生成 \(id)", "Created \(id)"))
        dismiss()
    }

    private func exportFolder() {
        guard let value = publication() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = _L("选择保存位置，将新建一个文件夹，包含原件和 index.md。", "A new folder will contain originals and index.md.")
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        completed = 0
        exporting = true
        exportTask = Task { @MainActor in
            defer { exporting = false; exportTask = nil }
            do {
                let url = try await value.export(to: destination) { count in
                    await MainActor.run { completed = count }
                }
                feedback = _L("已导出 \(value.assets.count) 项", "Exported \(value.assets.count) items")
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch is CancellationError {
                feedback = _L("已停止导出", "Export stopped")
            } catch { errorText = error.localizedDescription }
        }
    }
}

private extension String {
    var nonemptyBoardText: String? { trimmed.isEmpty ? nil : trimmed }
}
