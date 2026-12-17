import SwiftUI

/// 快速打开支持按标题、路径搜索及按收藏或最近打开筛选。
struct QuickOpenView: View {
    @Environment(NotesStore.self) private var store
    @Binding var isPresented: Bool
    private enum Scope: Hashable { case all, recent, favorites }

    @AppStorage("mainViewKind") private var mainViewKind = "editor"
    @State private var query = ""
    @State private var scope = Scope.all
    @State private var selection = 0
    @FocusState private var inputFocused: Bool

    private var items: [NoteIndexItem] {
        let source: [NoteIndexItem]
        switch scope {
        case .favorites:
            source = store.indexedNotes(inOrder: store.favoriteNoteIDs)
        case .recent:
            source = store.indexedNotes(inOrder: store.recentNoteIDs)
        case .all:
            let recent = store.indexedNotes(inOrder: store.recentNoteIDs)
            let ids = Set(recent.map(\.id))
            source = recent + store.index.filter { !ids.contains($0.id) }
        }
        return Self.matches(source, query: query)
    }

    static func matches(_ index: [NoteIndexItem], query: String) -> [NoteIndexItem] {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = words.first else { return index }
        var exact = [NoteIndexItem](), prefix = [NoteIndexItem](), other = [NoteIndexItem]()
        for item in index {
            let path = item.id.lowercased()
            let title = item.title.lowercased()
            guard words.allSatisfy({ path.contains($0) || title.contains($0) }) else { continue }
            if title == first || path == first { exact.append(item) }
            else if title.hasPrefix(first) { prefix.append(item) }
            else { other.append(item) }
        }
        return exact + prefix + other
    }

    var body: some View {
        let results = items
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ThemeIcon(name: "magnifyingglass", fallback: "magnifyingglass", size: 16)
                    .foregroundStyle(.tertiary)
                TextField(_LL("快速打开文件（标题 / 文件夹）", "Quick Open File (Title / Folder)"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($inputFocused)
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.return) { open(); return .handled }
                    .onKeyPress(.escape) { isPresented = false; return .handled }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Picker(_L("文件范围", "File Scope"), selection: $scope) {
                Text(_L("全部", "All")).tag(Scope.all)
                Text(_L("最近打开", "Recent")).tag(Scope.recent)
                Text(_L("收藏", "Favorites")).tag(Scope.favorites)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            if results.isEmpty {
                Text(emptyMessage)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(24)
            } else {
                ScrollViewReader { proxy in
                List(selection: Binding<Int>(get: { selection }, set: { selection = $0 })) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                        QuickOpenRow(
                            item: item,
                            folder: item.category,
                            active: item.id == store.loadedNoteID,
                            isSelected: index == selection,
                            favorite: store.isFavorite(item.id),
                            open: { open(item.id) }
                        )
                        .tag(index)
                        .id(index)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .frame(maxHeight: 340)
                .onChange(of: selection) { _, row in proxy.scrollTo(row) }
                .onChange(of: query) { _, _ in proxy.scrollTo(0, anchor: .top) }
                .onChange(of: scope) { _, _ in proxy.scrollTo(0, anchor: .top) }
                }
            }
        }
        .frame(width: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(Color(nsColor: .separatorColor), lineWidth: 1))
        .shadow(color: .black.opacity(0.22), radius: 14, y: 4)
        .onChange(of: query) { _, _ in selection = 0 }
        .onChange(of: scope) { _, _ in
            selection = 0
            inputFocused = true
        }
        .onChange(of: results.count) { _, count in
            selection = min(selection, max(0, count - 1))
        }
        .onAppear { inputFocused = true }
    }

    private var emptyMessage: String {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch scope {
            case .favorites: return _L("在文件或标签上右键添加收藏", "Right-click a file or tab to add it to Favorites")
            case .recent: return _L("打开过的笔记会出现在这里", "Opened notes will appear here")
            case .all: break
            }
        }
        return _L("没有匹配文件", "No matching files")
    }

    private func move(_ d: Int) {
        let items = self.items
        guard !items.isEmpty else { return }
        selection = (selection + d + items.count) % items.count
    }

    private func open() {
        let items = self.items
        guard items.indices.contains(selection) else { return }
        open(items[selection].id)
    }

    private func open(_ id: String) {
        mainViewKind = "editor"
        store.openNote(id)
        isPresented = false
    }
}

/// 快速打开行（拆出以缓解类型检查）
private struct QuickOpenRow: View {
    let item: NoteIndexItem
    let folder: String
    let active: Bool
    let isSelected: Bool
    let favorite: Bool
    let open: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: Workspace.fileSymbol(for: (item.id as NSString).pathExtension))
                .font(.system(size: 12))
                .foregroundStyle(active ? appAppearance.accent : Color.secondary)
            Text((item.id as NSString).lastPathComponent)
                .font(.system(size: 13))
                .lineLimit(1)
            if favorite { Image(systemName: "star.fill").font(.caption2).foregroundStyle(appAppearance.accent) }
            Spacer()
            if !folder.isEmpty {
                Text(folder).lineLimit(1).truncationMode(.middle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .background(isSelected ? appAppearance.accent.opacity(0.14) : Color.clear)
    }
}
