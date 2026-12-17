import SwiftUI
import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// 素材多选规则（纯函数，便于单测）：
/// 普通点击 = 单选；⌘ 点击 = 切换该项；⇧ 点击 = 选中与锚点之间的区间（连续 ⇧ 可继续扩）。
enum AssetSelection {
    static func apply(current: Set<String>, clicked: String, ordered: [String],
                      anchor: String?, command: Bool, shift: Bool) -> (selection: Set<String>, anchor: String) {
        if shift, let anchor,
           let a = ordered.firstIndex(of: anchor), let b = ordered.firstIndex(of: clicked) {
            let range = a <= b ? a...b : b...a
            return (Set(ordered[range]), anchor)
        }
        if command {
            var next = current
            if next.contains(clicked) { next.remove(clicked) } else { next.insert(clicked) }
            return (next, clicked)
        }
        return ([clicked], clicked)
    }
}

/// 素材网格 —— 视图插件 `assetGrid` 的内置渲染器（侧栏面板）。
///
/// 规则（docs/05-内置插件库.md · 插件隔离规则）：
/// · 只读**当前工作台** `source/` 下的资源；不扫描别的工作台；
/// · 引用计数只算当前工作台；不做批量改名；不删文件（删除仍走原有删除入口）；
/// · 主题适配：颜色与字体全部取主题变量。
struct AssetGridView: View {
    let spec: PluginView
    var receivesCollectorBatches = false
    @State private var batchIDs: Set<String>?
    @State private var batchTitle = ""
    @State private var batchScrollID = UUID()
    @State private var paths: [String: String] = [:]
    @State private var onlyFavorites = false
    @State private var tagFilter: String?
    @State private var editingTagKeys: [String] = []
    @State private var boardRequest: BoardRequest?
    @State private var requestedFromDetails: BoardRequest?
    @State private var detailsItem: NotesStore.AttachmentItem?
    @State private var browsedItem: NotesStore.AttachmentItem?
    @State private var cleanupMode = false
    @State private var protectedBoardPaths = Set<String>()
    @AppStorage("assetGridLargeTiles") private var largeTiles = false

    @Environment(NotesStore.self) private var store
    @State private var items: [NotesStore.AttachmentItem] = []
    @State private var refCounts: [String: Int] = [:]
    @State private var query = ""
    @State private var kindFilter: AssetSyntax.Kind?
    @State private var confirmTrash = false
    @AppStorage("editorMode") private var editorMode = EditorMode.split.rawValue
    @AppStorage("editorModeCode") private var codeMode = EditorMode.editor.rawValue
    /// 搜索框默认收起（⌘F 唤出，Esc 收起）——顶部只留一行筛选，看图的沉浸感优先
    @State private var showSearch = false
    @FocusState private var searchFocused: Bool
    @FocusState private var gridFocused: Bool
    /// 指针是否在素材面板上：⌘F 只有在这里才抢（否则留给编辑器查找）
    @State private var hoveringPanel = false
    @State private var searchKeyMonitor: Any?
    @State private var selected: NotesStore.AttachmentItem?
    /// 上方面板的大图（QuickLook 异步生成，避免在 body 里同步解码）
    /// 右侧「原图」：更大尺寸的 QuickLook 结果（4096 已覆盖任何屏幕的 1:1 查看）
    @State private var originalImage: NSImage?
    @State private var originalFit = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotionGrid
    /// 多选（批量删除用）：存 url.path
    @State private var selectedIDs: Set<String> = []
    /// ⇧ 区间选择的锚点
    @State private var selectionAnchor: String?
    @State private var showImport = false
    @State private var showCollector = false
    @State private var collectorLinks = ""
    /// 导入后的轻提示（几秒后自动消失）
    @State private var toast: String?
    /// 待确认删除的素材（可单个、可批量；确认后再移入废纸篓）
    @State private var pendingTrash: [NotesStore.AttachmentItem] = []
    /// 大图 / 播放预览
    @State private var previewItem: NotesStore.AttachmentItem?
    /// 手动排序（拖拽排序）：id 顺序，持久化到工作台 `.asset-order.json`
    @State private var assetOrder: [String] = []
    @State private var draggingAssetID: String?
    @State private var dropTargetID: String?
    static let reorderUTType = UTType(exportedAs: "com.gzhysu.marknote.asset-order")

    private func record(_ item: NotesStore.AttachmentItem) -> AssetLibrary.Entry? {
        store.assetLibrary.entries[relativePath(item)]
    }

    private var filtered: [NotesStore.AttachmentItem] {
        let q = query.trimmed
        return items.filter { item in
            if let batchIDs, !batchIDs.contains(item.id) { return false }
            if let kindFilter, AssetSyntax.kind(forExt: item.url.pathExtension) != kindFilter { return false }
            let info = record(item)
            if onlyFavorites && info?.favorite != true { return false }
            if let tagFilter, info?.tags.contains(tagFilter) != true { return false }
            return q.isEmpty || item.name.localizedStandardContains(q)
                || info?.tags.contains(where: { $0.localizedStandardContains(q) }) == true
                || info?.source?.title.localizedStandardContains(q) == true
                || info?.source?.page?.host?.localizedStandardContains(q) == true
        }
    }

    private var tags: [String] {
        Set(items.flatMap { record($0)?.tags ?? [] }).sorted()
    }

    private func favorite(_ group: [NotesStore.AttachmentItem]) {
        let value = !group.allSatisfy { record($0)?.favorite == true }
        if store.assetLibrary.update(group.map(relativePath), change: { _, info in info.favorite = value }) {
            toast = value ? _L("已收藏 \(group.count) 项", "Added \(group.count) favorites")
                          : _L("已取消收藏 \(group.count) 项", "Removed \(group.count) favorites")
            reconcileSelection()
        }
    }

    private func resetFilters() {
        query = ""
        kindFilter = nil
        tagFilter = nil
        onlyFavorites = false
        showSearch = false
        reconcileSelection()
    }

    private var canInsert: Bool {
        guard let id = store.loadedNoteID, store.previewMedium == nil else { return false }
        return (EditorView.isCodeNote(id) ? codeMode : editorMode) != EditorMode.preview.rawValue
    }

    var body: some View {
        panel
            .sheet(item: $boardRequest) { request in
                InspirationBoardView(initialPaths: request.paths, targetBoard: request.targetBoard,
                                     targetCard: request.targetCard).environment(store)
            }
            .sheet(item: $detailsItem, onDismiss: {
                if let requestedFromDetails {
                    boardRequest = requestedFromDetails
                    self.requestedFromDetails = nil
                }
            }) { item in
                AssetDetailsSheet(item: item, path: relativePath(item), onCount: { count in
                    refCounts[item.name] = count
                }, onOpenBoard: { id in
                    requestedFromDetails = BoardRequest(paths: [], targetBoard: id, targetCard: relativePath(item))
                }).environment(store)
            }
            .sheet(isPresented: Binding(get: { !editingTagKeys.isEmpty }, set: { if !$0 { editingTagKeys = [] } })) {
                AssetTagsSheet(keys: editingTagKeys).environment(store)
            }
            .sheet(item: $previewItem, onDismiss: finishBrowsing) { item in
                gallery(item)
            }
            .onChange(of: store.assetLibrary.entries) { _, _ in
                if let tagFilter, !tags.contains(tagFilter) { self.tagFilter = nil }
                reconcileSelection()
            }
            .onChange(of: onlyFavorites) { _, _ in reconcileSelection() }
            .onChange(of: tagFilter) { _, _ in reconcileSelection() }
    }

    private func gallery(_ item: NotesStore.AttachmentItem) -> some View {
        let media = ordered(filtered).filter {
            let kind = AssetSyntax.kind(forExt: $0.url.pathExtension)
            return kind == .image || kind == .video
        }
        return AssetGallery(items: media, initial: item, path: relativePath,
                            onBrowse: { browsedItem = $0 }, toggleFavorite: { favorite([$0]) })
            .environment(store)
    }

    private func finishBrowsing() {
        defer { browsedItem = nil }
        guard let item = browsedItem, selectedIDs.count <= 1, filtered.contains(where: { $0.id == item.id }) else { return }
        selected = item
        selectionAnchor = item.id
        selectedIDs = [item.id]
    }

    private var panel: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if filtered.isEmpty {
                emptyState
            } else {
                // 参考用户的设计稿：左侧浏览器（工具条 / 平铺大预览 / 胶片条 / 信息操作条），
                // 右侧一整列专门看原图。面板太窄（例如挂在侧栏里）自动退回单列。
                GeometryReader { geo in
                    let wide = geo.size.width >= 760 && geo.size.height >= 210
                    let hasImage = selected.map { AssetSyntax.kind(forExt: $0.url.pathExtension) == .image } ?? false
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            tileGrid
                                .focusable()
                                .focusEffectDisabled()
                                .focused($gridFocused)
                                .onKeyPress(.space) {
                                    guard gridFocused, let selected else { return .ignored }
                                    openPreview(selected)
                                    return .handled
                                }
                            if let sel = selected {
                                Divider()
                                footer(sel)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        if wide, hasImage, selected != nil {
                            Divider()
                            originalPane
                                .frame(minWidth: 300, idealWidth: 380)
                                .transition(AppMotion.panelTransition(reduceMotionGrid, edge: .trailing))
                        }
                    }
                    .animation(AppMotion.panel(reduceMotionGrid), value: selected?.id)
                }
            }
        }
        .background(Color(nsColor: appAppearance.editorBackground))
        .onHover { hoveringPanel = $0 }
        .onAppear {
            reload()
            receiveBatch()
            // ⌘F：指针在素材面板上时唤出搜索（否则放行，交给编辑器的查找替换）
            if searchKeyMonitor == nil {
                searchKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard event.modifierFlags.contains(.command),
                          event.modifierFlags.intersection([.shift, .option, .control]).isEmpty,
                          event.charactersIgnoringModifiers?.lowercased() == "f" else { return event }
                    guard hoveringPanel else { return event }
                    showSearch = true
                    searchFocused = true
                    return nil
                }
            }
        }
        .onDisappear {
            if let m = searchKeyMonitor { NSEvent.removeMonitor(m) }
            searchKeyMonitor = nil
        }
        .onChange(of: query) { _, _ in reconcileSelection() }
        .onChange(of: kindFilter) { _, _ in reconcileSelection() }
        .onChange(of: store.pendingAssetBatch?.id) { _, _ in receiveBatch() }
        .onChange(of: store.notesDir) { _, _ in
            batchIDs = nil
            resetFilters()
            browsedItem = nil
            boardRequest = nil
            requestedFromDetails = nil
            detailsItem = nil
            editingTagKeys = []
            clearSelection()
            pendingTrash = []
            confirmTrash = false
            previewItem = nil
            reload()
        }
        .confirmationDialog(_L("将素材移入废纸篓？", "Move assets to Trash?"),
                            isPresented: $confirmTrash, titleVisibility: .visible) {
            Button(_L("移入废纸篓", "Move to Trash"), role: .destructive) { trashPending() }
        } message: {
            Text(batchDeleteWarning(pendingTrash))
        }
        .onReceive(NotificationCenter.default.publisher(for: PluginManager.changedNotification)) { _ in
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .assetsChanged)) { _ in
            reload()
        }
        .sheet(isPresented: $showImport) {
            AssetImportSheet { urls in
                importLocal(urls)
            }
            .environment(store)
        }
        .sheet(isPresented: $showCollector) {
            CollectorView(initialStage: collectorLinks.isEmpty ? .input : .links,
                          initialLinks: collectorLinks, revealAssets: { showBatch($0) })
                .environment(store)
        }
    }

    // MARK: - 顶部：**单行**工具条（标题/搜索/筛选/选中操作压成一行，把高度让给图）

    private struct RecentBatch: Identifiable {
        let id: UUID
        var date: Date
        var paths: Set<String>
        var title: String {
            date.formatted(.dateTime.month().day().hour().minute()) + " · " + String(paths.count)
        }
    }

    private var recentBatches: [RecentBatch] {
        var batches: [UUID: RecentBatch] = [:]
        for item in items {
            guard let source = record(item)?.source, let id = source.batchID else { continue }
            batches[id, default: RecentBatch(id: id, date: source.saved, paths: [])].paths.insert(relativePath(item))
        }
        return Array(batches.values.sorted { $0.date > $1.date }.prefix(10))
    }

    private var libraryFilters: some View {
        Group {
            Button { onlyFavorites.toggle() } label: {
                Image(systemName: onlyFavorites ? "star.fill" : "star")
                    .foregroundStyle(onlyFavorites ? Color.orange : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(onlyFavorites ? _L("显示全部收藏状态", "Show all") : _L("只看收藏", "Favorites only"))
            Menu {
                Toggle(_L("大缩略图", "Large thumbnails"), isOn: $largeTiles)
                Divider()
                Button(_L("全部类型", "All Types")) { kindFilter = nil }
                Button(_L("图片", "Images")) { kindFilter = .image }
                Button(_L("视频", "Videos")) { kindFilter = .video }
                Button(_L("音频", "Audio")) { kindFilter = .audio }
                Button(_L("文件", "Files")) { kindFilter = .file }
                if !recentBatches.isEmpty {
                    Menu(_L("最近采集", "Recent collections")) {
                        ForEach(recentBatches) { batch in
                            Button(batch.title) { showBatch(batch.paths, title: batch.title) }
                        }
                    }
                }
                if !tags.isEmpty {
                    Divider()
                    Menu(_L("标签", "Tags")) {
                        Button(_L("全部标签", "All tags")) { tagFilter = nil }
                        ForEach(tags, id: \.self) { tag in
                            Button(tag) { tagFilter = tag }
                        }
                    }
                }
                Divider()
                Button(_L("清除筛选", "Reset filters")) { resetFilters() }
            } label: {
                Image(systemName: kindFilter == nil && tagFilter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(_L("类型、标签和缩略图大小", "Type, tags and thumbnail size"))
        }
    }

    private struct BoardRequest: Identifiable {
        let id = UUID()
        let paths: [String]
        var targetBoard: UUID?
        var targetCard: String?
    }

    private var boardEnabled: Bool {
        PluginManager.shared.allViews().contains { $0.type == .inspiration }
    }

    private func sendToBoard(_ group: [NotesStore.AttachmentItem]) {
        boardRequest = BoardRequest(paths: group.map(relativePath))
    }

    private var selectionMenu: some View {
        Menu {
            Button(_L("全选可见项", "Select visible")) {
                selectedIDs = Set(filtered.map(\.id))
                selected = ordered(filtered).first
                selectionAnchor = selected?.id
            }
            if !selectedIDs.isEmpty {
                Button(_L("取消选择", "Clear selection")) { clearSelection() }
                Divider()
                if boardEnabled {
                    Button(_L("加入灵感板…", "Add to board…")) { sendToBoard(selectedItems) }
                }
                Button(favoriteTitle(selectedItems)) { favorite(selectedItems) }
                Button(_L("编辑选中项标签", "Edit tags")) { editingTagKeys = selectedItems.map(relativePath) }
                Button(_L("删除选中", "Delete selected"), role: .destructive) { requestTrash(selectedItems) }
            }
            if !unreferencedInList().isEmpty {
                Divider()
                Button(_L("清理未引用项（保留收藏和灵感板）", "Clean unused files (keep favorites and boards)"), role: .destructive) {
                    requestTrash(filtered, onlyUnreferenced: true)
                }
            }
        } label: {
            Text(selectedIDs.count > 1
                 ? _L("已选 \(selectedIDs.count)", "\(selectedIDs.count) selected")
                 : "\(filtered.count) / \(items.count)")
                .font(.caption.monospacedDigit())
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(_L("选择、批量整理与清理", "Selection, tagging and cleanup"))
        .disabled(filtered.isEmpty)
    }

    private func favoriteTitle(_ group: [NotesStore.AttachmentItem]) -> String {
        group.allSatisfy { record($0)?.favorite == true }
            ? _L("取消收藏", "Remove from favorites") : _L("加入收藏", "Add to favorites")
    }

    @ViewBuilder private var filterSummary: some View {
        if onlyFavorites || tagFilter != nil || kindFilter != nil {
            HStack(spacing: 6) {
                if onlyFavorites { Text(_L("收藏", "Favorites")).foregroundStyle(.orange) }
                if let kindFilter {
                    switch kindFilter {
                    case .image: Text(_L("图片", "Images"))
                    case .video: Text(_L("视频", "Video"))
                    case .audio: Text(_L("音频", "Audio"))
                    case .file: Text(_L("文件", "Files"))
                    }
                }
                if let tagFilter { Text("#" + tagFilter).lineLimit(1) }
                Button { resetFilters() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).help(_L("清除筛选", "Reset filters"))
            }
            .font(.caption.weight(.medium)).foregroundStyle(appAppearance.accent)
        }
        if let error = store.assetLibrary.errorMessage {
            Text(_L("素材信息读写失败", "Asset metadata unavailable"))
                .font(.caption).foregroundStyle(.orange).help(error)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            if batchIDs != nil {
                HStack {
                    Label(batchTitle, systemImage: "sparkles").lineLimit(1)
                    Spacer()
                    Button(_L("全选本批可见项", "Select visible")) {
                        selectedIDs = Set(filtered.map(\.id))
                        selected = ordered(filtered).first
                        selectionAnchor = selected?.id
                    }.disabled(filtered.isEmpty)
                    Button(_L("显示全部", "Show all")) {
                        batchIDs = nil
                        resetFilters()
                    }
                }
                .font(.caption.weight(.medium))
                .controlSize(.small)
                .padding(6)
                .background(appAppearance.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack(spacing: 8) {
                // 搜索：默认收起，⌘F 唤出（Escape 收起）；右边留一个小放大镜按钮手动开
                if showSearch {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        TextField(_L("名称、标签、来源", "Name, tag, source"), text: $query)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .focused($searchFocused)
                            .onSubmit { searchFocused = false }
                            .onKeyPress(.escape) {
                                query = ""
                                showSearch = false
                                searchFocused = false
                                return .handled
                            }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(minWidth: 64, maxWidth: 260)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: appAppearance.surface ?? appAppearance.editorBackground)))
                    .transition(.opacity)
                } else {
                    Button {
                        showSearch = true
                        searchFocused = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .help(_L("搜索素材（⌘F）", "Search assets (⌘F)"))
                }

                libraryFilters
                selectionMenu
                Spacer(minLength: 0)
                Menu {
                    Button(_L("从 Finder 选择文件…", "Choose files…")) { chooseLocalAssets() }
                    Button(_L("粘贴截图、文件或链接", "Paste screenshot, files or links")) { importPasteboard() }
                    if spec.options.allowImport == true, !store.otherWorkspaces.isEmpty {
                        Button(_L("从其他工作台导入…", "Import from another workspace…")) { showImport = true }
                    }
                } label: {
                    Label(_L("导入", "Import"), systemImage: "plus")
                } primaryAction: { chooseLocalAssets() }
                .controlSize(.small)
                .fixedSize()
                .help(_L("导入文件，或从菜单粘贴剪贴板内容", "Import files or paste from the menu"))

                if boardEnabled {
                    Button { sendToBoard(selectedItems) } label: {
                        Image(systemName: "rectangle.3.group.fill").foregroundStyle(appAppearance.accent)
                    }
                    .buttonStyle(.plain)
                    .help(_L("打开灵感板，带入选中项", "Open board with selection"))
                }
                // 采集 / 跨工作台导入（有才显示）
                if PluginManager.shared.allViews().contains(where: { $0.type == .collector }) {
                    Button { collectorLinks = ""; showCollector = true } label: {
                        Image(systemName: "sparkle.magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 22, height: 20)
                            .background(RoundedRectangle(cornerRadius: 6).fill(appAppearance.accent.opacity(0.14)))
                            .foregroundStyle(appAppearance.accent)
                    }
                    .buttonStyle(.plain)
                    .help(_L("采集素材", "Collect assets"))
                }
            }
            .font(.system(size: 10))

            filterSummary
            if let toast {
                Text(toast)
                    .task(id: toast) {
                        try? await Task.sleep(for: .seconds(3))
                        if !Task.isCancelled { self.toast = nil }
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(appAppearance.accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)     // 素材面板在编辑区，红绿灯在侧栏那一列 → 不需要 26pt 避让
        .padding(.bottom, 6)
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 7)
                    .fill(on ? appAppearance.accent.opacity(0.18) : Color.clear))
                .foregroundStyle(on ? appAppearance.accent : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 上：预览区（剪映式：选中什么就在这里看什么）

    /// 左栏主区：**瀑布流平铺** —— 每张图按原始宽高比定高、依次放进"当前最矮的列"，
    /// 竖图完整不变形、大小图都能铺满；右上角那个"单张大预览 + 大片黑边"的块按用户要求去掉了。
    private var tileGrid: some View {
        GeometryReader { geo in
            ScrollView {
                let spacing: CGFloat = 10
                let pad: CGFloat = 10
                let gridW = max(160, geo.size.width - pad * 2)
                let columns = max(1, Int((gridW + spacing) / ((largeTiles ? 178 : 116) + spacing)))
                let colW = (gridW - spacing * CGFloat(columns - 1)) / CGFloat(columns)
                let buckets = waterfallColumns(ordered(filtered), columns: columns, columnWidth: colW, spacing: spacing)
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(0..<columns, id: \.self) { i in
                        LazyVStack(spacing: spacing) {
                            ForEach(buckets[i]) { item in
                                gridTile(item, width: colW)
                            }
                        }
                    }
                }
                .padding(pad)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(batchScrollID)
            .background(LinearGradient(colors: [appAppearance.accent.opacity(0.045), .clear],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 瀑布流列分配：保持列表顺序，每次放进当前最矮的列
    private func waterfallColumns(_ list: [NotesStore.AttachmentItem], columns: Int,
                                  columnWidth: CGFloat, spacing: CGFloat) -> [[NotesStore.AttachmentItem]] {
        let n = max(1, columns)
        var buckets = [[NotesStore.AttachmentItem]](repeating: [], count: n)
        var heights = [CGFloat](repeating: 0, count: n)
        for item in list {
            let i = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            buckets[i].append(item)
            heights[i] += tileHeight(item, width: columnWidth) + spacing
        }
        return buckets
    }

    /// 瓦片高度：图片按原始宽高比（竖图完整展示；极端长图封顶 3.2 倍列宽）
    private func tileHeight(_ item: NotesStore.AttachmentItem, width: CGFloat) -> CGFloat {
        max(56, min(width / tileAspect(item), width * 3.2))
    }

    private func tileAspect(_ item: NotesStore.AttachmentItem) -> CGFloat {
        switch AssetSyntax.kind(forExt: item.url.pathExtension) {
        case .image:
            return Self.imageAspect(item.url) ?? 4.0 / 3.0
        case .video:
            return 16.0 / 9.0
        default:
            return 4.0 / 3.0
        }
    }

    /// 只读图片文件头拿像素宽高（不整图解码；和 Finder 列视图一样快），结果缓存
    private static let aspectCache = NSCache<NSString, NSNumber>()
    private static func imageAspect(_ url: URL) -> CGFloat? {
        let key = url.path as NSString
        if let hit = aspectCache.object(forKey: key) { return CGFloat(truncating: hit) }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as NSDictionary?,
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        let aspect = CGFloat(w / h)
        aspectCache.setObject(NSNumber(value: Double(aspect)), forKey: key)
        return aspect
    }

    private func gridTile(_ item: NotesStore.AttachmentItem, width: CGFloat) -> some View {
        let isSel = selectedIDs.contains(item.id)
        let tileH = tileHeight(item, width: width)
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let active = isSel || dropTargetID == item.id
        return AssetThumbView(item: item, symbol: Self.symbol(for: item.url.pathExtension))
            .frame(width: width, height: tileH)
            .background(LinearGradient(colors: [appAppearance.accent.opacity(0.12), appAppearance.accent.opacity(0.035)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(shape)
            .overlay(shape.strokeBorder(active ? appAppearance.accent : Color.primary.opacity(0.09), lineWidth: active ? 2 : 1))
            .shadow(color: active ? appAppearance.accent.opacity(0.24) : .black.opacity(0.06), radius: active ? 5 : 2, y: 2)
        .animation(AppMotion.item(reduceMotionGrid), value: isSel)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { selectedIDs = [item.id]; selectionAnchor = item.id; selected = item; openPreview(item) }
        .onTapGesture { select(item) }
        .onDrag {
            draggingAssetID = item.id
            let provider = NSItemProvider(object: AssetSyntax.reference(name: item.name, path: relativePath(item)) as NSString)
            // 额外载荷：拖到另一张素材上 = 排序（拖到编辑器仍按文本引用处理）
            provider.registerDataRepresentation(forTypeIdentifier: Self.reorderUTType.identifier,
                                                visibility: .ownProcess) { completion in
                completion(Data(item.id.utf8), nil)
                return nil
            }
            return provider
        }
        .onDrop(of: [Self.reorderUTType], isTargeted: Binding(
            get: { dropTargetID == item.id },
            set: { targeting in
                if targeting { dropTargetID = item.id }
                else if dropTargetID == item.id { dropTargetID = nil }
            })) { providers in
            handleReorderDrop(onto: item, providers: providers)
        }
        .modifier(AssetTileActions(item: item, selected: isSel, favorite: record(item)?.favorite == true, accent: appAppearance.accent,
                                   preview: { openPreview(item) }, copy: { copyRefs([item]) }))
        .contextMenu { tileMenu(item) }
        .help("\(item.name) · \(Self.sizeLabel(item.size))")
    }

    /// 右侧：原图查看 —— 默认**整张适应显示（不加滚动条）**；只有切到 100% 才按原始像素滚动。
    private var originalPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(_L("预览", "Preview"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                if let img = originalImage {
                    let px = img.cgImage(forProposedRect: nil, context: nil, hints: nil)
                        .map { "\($0.width)×\($0.height)" } ?? ""
                    Text(px)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button(originalFit ? _L("100%", "100%") : _L("适应", "Fit")) {
                    originalFit.toggle()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(appAppearance.accent)
                if let item = selected {
                    Button {
                        openPreview(item)
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                    .help(_L("打开完整预览（可 1:1 缩放）", "Open full preview (zoomable)"))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            Divider()
            ZStack {
                Color(nsColor: appAppearance.surface ?? appAppearance.editorBackground)
                if let img = originalImage
                    ?? selected.flatMap({ AssetThumbnail.cached(for: $0.url, maxPixel: 512) }),
                   let item = selected {
                    Group {
                        if originalFit {
                            // 适应：整张图全部可见，不加滚动条
                            Image(nsImage: img)
                                .resizable()
                                .interpolation(.high)
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .padding(8)
                        } else {
                            // 100%：这时才滚动，看原始像素
                            ScrollView([.horizontal, .vertical]) {
                                Image(nsImage: img)
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: img.size.width, height: img.size.height)
                            }
                        }
                    }
                    .id("\(item.id)-\(originalFit)")
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "photo")
                            .font(.system(size: 22))
                            .foregroundStyle(.tertiary)
                        Text(_L("选一张图看原图", "Pick an image to inspect"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .background(Color(nsColor: appAppearance.surface ?? appAppearance.editorBackground))
        .task(id: selected?.id) {
            guard let item = selected, AssetSyntax.kind(forExt: item.url.pathExtension) == .image else {
                originalImage = nil
                return
            }
            originalFit = true
            originalImage = nil
            let image = await AssetThumbnail.image(for: item.url, maxPixel: 4096)
            guard !Task.isCancelled, selected?.id == item.id else { return }
            originalImage = image
        }
    }

    private func previewPlaceholder(_ item: NotesStore.AttachmentItem, symbol: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 30))
                .foregroundStyle(.tertiary)
            Text(item.name)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(_L("这个类型没有内嵌预览，用下面的「插入 / 复制 / Finder」处理",
                    "No inline preview for this type — use the buttons below"))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
    }

    // MARK: - 下：横向素材条（剪映式胶片条）

    private func stripTile(_ item: NotesStore.AttachmentItem) -> some View {
        let isSel = selectedIDs.contains(item.id)
        return VStack(spacing: 3) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: appAppearance.surface ?? appAppearance.editorBackground))
                AssetThumbView(item: item, symbol: Self.symbol(for: item.url.pathExtension))
                if isSel, selectedIDs.count > 1 {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(appAppearance.accent)
                        .padding(2)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            }
            .frame(width: 68, height: 62)
            .overlay(RoundedRectangle(cornerRadius: 6)
                .stroke(isSel ? appAppearance.accent : Color(nsColor: appAppearance.editorForeground.withAlphaComponent(0.12)),
                        lineWidth: isSel ? 2 : 1))
            Text(item.name)
                .font(.system(size: 9))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 68)
                .foregroundStyle(isSel ? Color.primary : Color.secondary)
        }
        .animation(AppMotion.item(reduceMotionGrid), value: isSel)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { selectedIDs = [item.id]; selectionAnchor = item.id; selected = item; openPreview(item) }
        .onTapGesture { select(item) }
        .onDrag {
            NSItemProvider(object: AssetSyntax.reference(name: item.name, path: relativePath(item)) as NSString)
        }
        .contextMenu { tileMenu(item) }
        .help("\(item.name) · \(Self.sizeLabel(item.size))")
    }


    /// 打开大图预览：图片/视频 → 预览窗口；其它类型 → 在 Finder 中显示
    private func openPreview(_ item: NotesStore.AttachmentItem) {
        let kind = AssetSyntax.kind(forExt: item.url.pathExtension)
        guard kind == .image || kind == .video else {
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
            return
        }
        previewItem = item
    }


    /// 选中一个素材（⌘/⇧ 多选）
    private func select(_ item: NotesStore.AttachmentItem) {
        gridFocused = true
        let mods = NSEvent.modifierFlags
        let result = AssetSelection.apply(current: selectedIDs, clicked: item.id,
                                          ordered: ordered(filtered).map(\.id), anchor: selectionAnchor,
                                          command: mods.contains(.command),
                                          shift: mods.contains(.shift))
        selectedIDs = result.selection
        selectionAnchor = result.anchor
        selected = result.selection.contains(item.id) ? item : filtered.first { selectedIDs.contains($0.id) }
    }

    @ViewBuilder
    private func tileMenu(_ item: NotesStore.AttachmentItem) -> some View {
        let k = AssetSyntax.kind(forExt: item.url.pathExtension)
        if k == .image || k == .video {
            Button(k == .video ? _L("播放", "Play") : _L("预览大图", "Preview")) { openPreview(item) }
        }
        if boardEnabled {
            Button(_L("加入灵感板…", "Add to board…")) {
                sendToBoard(selectedIDs.contains(item.id) ? selectedItems : [item])
            }
        }
        Button(favoriteTitle([item])) { favorite([item]) }
        Button(_L("编辑标签", "Edit tags")) { editingTagKeys = [relativePath(item)] }
        Button(_L("来源与引用", "Source and mentions")) { detailsItem = item }
        if selectedIDs.count > 1 && selectedIDs.contains(item.id) {
            Divider()
            Button(_L("批量编辑标签", "Tag selected")) { editingTagKeys = selectedItems.map(relativePath) }
            Button(_L("插入选中项", "Insert Selected")) { insertSelection() }.disabled(!canInsert)
            Button(_L("复制选中项引用", "Copy Selected References")) { copyRefs(selectedItems) }
            Divider()
        }
        Button(_L("插入到光标处", "Insert")) { insert(item) }.disabled(!canInsert)
        Button(_L("复制引用", "Copy Reference")) { copyRefs([item]) }
        Divider()
        Button(_L("在 Finder 中显示", "Reveal in Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        }
    }

    fileprivate final class PosterInfo: NSObject, @unchecked Sendable {
        let image: NSImage
        let duration: String?
        init(image: NSImage, duration: String?) {
            self.image = image
            self.duration = duration
            super.init()
        }
    }

    /// 首帧缓存：滚出/滚回视口不重复解码（按文件路径缓存，仅内存）。
    private static let posterCache = NSCache<NSString, PosterInfo>()

    /// 首帧（0.3s，避开片头黑帧）+ 时长文案；失败返回 nil（回退为类型图标）。
    fileprivate static func poster(for url: URL) async -> PosterInfo? {
        let key = url.path as NSString
        if let hit = posterCache.object(forKey: key) { return hit }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: 360)
        let time = CMTime(seconds: 0.3, preferredTimescale: 600)
        let cg: CGImage? = await withCheckedContinuation { cont in
            generator.generateCGImageAsynchronously(for: time) { image, _, _ in
                cont.resume(returning: image)
            }
        }
        guard let cg else { return nil }
        var label: String?
        if let d = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(d)
            if secs.isFinite, secs > 0 { label = durationLabel(secs) }
        }
        let info = PosterInfo(image: NSImage(cgImage: cg, size: .zero), duration: label)
        posterCache.setObject(info, forKey: key)
        return info
    }

    /// 秒 → 「3:05」/「1:02:03」
    static func durationLabel(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    // MARK: - 底部：选中素材的操作

    private func footer(_ item: NotesStore.AttachmentItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            itemSummary(item)
            ViewThatFits(in: .horizontal) {
                itemActions(item).fixedSize()
                itemActions(item).labelStyle(.iconOnly)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func itemSummary(_ item: NotesStore.AttachmentItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(item.url.pathExtension.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(appAppearance.accent)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(appAppearance.accent.opacity(0.12), in: Capsule())
                Text(item.name)
                    .font(.system(size: 11, weight: .semibold))
                    .truncationMode(.middle)
                    .help(relativePath(item))
                Spacer(minLength: 0)
                Button { favorite([item]) } label: {
                    Image(systemName: record(item)?.favorite == true ? "star.fill" : "star")
                        .foregroundStyle(record(item)?.favorite == true ? Color.orange : Color.secondary)
                }.buttonStyle(.plain).help(favoriteTitle([item]))
                Button { editingTagKeys = [relativePath(item)] } label: {
                    Image(systemName: record(item)?.tags.isEmpty == false ? "tag.fill" : "tag")
                }.buttonStyle(.plain).help(record(item)?.tags.joined(separator: " · ") ?? _L("编辑标签", "Edit tags"))
                Button { detailsItem = item } label: {
                    Label("\(refCounts[item.name] ?? 0)", systemImage: "link")
                        .foregroundStyle(appAppearance.accent)
                }.buttonStyle(.plain).help(_L("来源与引用 · 点击检查完整笔记库", "Source and mentions · Check all notes"))
                Text(Self.sizeLabel(item.size))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    private func itemActions(_ item: NotesStore.AttachmentItem) -> some View {
            HStack(spacing: 8) {
                let kind = AssetSyntax.kind(forExt: item.url.pathExtension)
                if kind == .image || kind == .video {
                    Button {
                        previewItem = item
                    } label: {
                        Label(kind == .video ? _L("播放", "Play") : _L("预览", "Preview"),
                              systemImage: kind == .video ? "play.circle" : "plus.magnifyingglass")
                    }
                    .controlSize(.small)
                }
                Button {
                    if selectedIDs.count > 1 { insertSelection() } else { insert(item) }
                } label: {
                    Label(selectedIDs.count > 1 ? _L("插入 \(selectedIDs.count) 项", "Insert \(selectedIDs.count)") : _L("插入", "Insert"),
                          systemImage: "arrow.down.to.line")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canInsert)
                .help(canInsert ? _L("插入到光标处", "Insert at cursor") : _L("打开笔记的编辑区后可插入", "Open a note in editing mode to insert"))
                Button {
                    copyRefs(selectedIDs.count > 1 ? selectedItems : [item])
                } label: {
                    Label(selectedIDs.count > 1 ? _L("批量复制", "Copy All") : _L("复制引用", "Copy"), systemImage: "doc.on.doc")
                }
                .controlSize(.small)
                .help(_L("复制引用", "Copy references"))
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                } label: {
                    Image(systemName: "folder")
                }
                .controlSize(.small)
                .help(_L("在 Finder 中显示", "Reveal in Finder"))
                Button {
                    requestTrash(selectedIDs.count > 1 ? selectedItems : [item])
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
                .help(_L("删除所选素材（移到废纸篓）", "Move selection to Trash"))
            }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 26))
                .foregroundStyle(.tertiary)
            Text(items.isEmpty
                 ? _L("这个工作台还没有素材。把图片拖进笔记窗口就会自动进来。",
                      "No assets yet — drop an image into the window and it lands here.")
                 : _L("没有符合条件的素材", "Nothing matches"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
            if !items.isEmpty {
                Button(_L("显示全部素材", "Show all assets")) {
                    batchIDs = nil
                    resetFilters()
                }.controlSize(.small)
            } else {
                Button(_L("从本机导入", "Import from Mac")) { chooseLocalAssets() }
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 行为

    private func receiveBatch() {
        guard receivesCollectorBatches, let batch = store.pendingAssetBatch else { return }
        store.pendingAssetBatch = nil
        if batch.root == store.notesDir { showBatch(batch.paths) }
    }

    private func showBatch(_ paths: Set<String>, title: String? = nil) {
        batchTitle = title ?? _L("本次采集", "Collected batch")
        batchScrollID = UUID()
        resetFilters()
        clearSelection()
        reload()
        batchIDs = Set(items.filter { paths.contains(relativePath($0)) }.map(\.id))
        clearSelection()
        reconcileSelection()
    }

    private func reload() {
        loadAssetOrder()
        items = store.listAttachments(for: "")
        paths = Dictionary(uniqueKeysWithValues: items.map { ($0.id, resolvedPath($0)) })
        refCounts = store.assetReferenceCounts()
        reconcileSelection()
    }

    private func reconcileSelection() {
        let pool = ordered(filtered)
        let visible = Set(pool.map(\.id))
        selectedIDs.formIntersection(visible)
        if let anchor = selectionAnchor, !visible.contains(anchor) { selectionAnchor = nil }
        if let id = selected?.id, let item = pool.first(where: { $0.id == id && selectedIDs.contains(id) }) {
            selected = item
            return
        }
        let pick = pool.first { selectedIDs.contains($0.id) } ?? pool.first
        selected = pick
        if let pick, selectedIDs.isEmpty {
            selectedIDs = [pick.id]
            selectionAnchor = pick.id
        }
    }

    private func chooseLocalAssets() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { importLocal(panel.urls) }
    }

    private func importPasteboard() {
        let pasteboard = NSPasteboard.general
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                            options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            importLocal(urls)
            return
        }
        if let (data, ext) = MarkdownTextView.extractBitmap(pasteboard) {
            if let key = store.saveImage(data, ext: ext ?? "png", noteID: "", preferredName: _L("剪贴板", "Clipboard")) {
                showBatch([key], title: _L("剪贴板", "Clipboard"))
                NotificationCenter.default.post(name: .assetsChanged, object: nil)
                toast = _L("已保存剪贴板图片", "Clipboard image saved")
            } else {
                toast = _L("图片保存失败", "Could not save image")
            }
            return
        }
        if let text = pasteboard.string(forType: .string), !CollectorLinkImport.parseLinks(text).urls.isEmpty {
            guard PluginManager.shared.allViews().contains(where: { $0.type == .collector }) else {
                toast = _L("导入链接需要启用素材采集插件", "Enable Asset Collector to import links")
                return
            }
            collectorLinks = text
            showCollector = true
            return
        }
        toast = _L("剪贴板中没有图片、文件或有效链接", "No image, file or valid link on clipboard")
    }

    private func importLocal(_ urls: [URL]) {
        var imported = Set<String>()
        let result = store.importAssets(from: urls) { imported.insert($0) }
        if !imported.isEmpty {
            showBatch(imported, title: _L("本次导入", "Imported files"))
            NotificationCenter.default.post(name: .assetsChanged, object: nil)
        }
        toast = result.failed == 0
            ? _L("已导入 \(result.ok) 个素材", "Imported \(result.ok) assets")
            : _L("导入 \(result.ok) 个，失败 \(result.failed) 个", "Imported \(result.ok), failed \(result.failed)")
    }

    /// 图相对当前工作台的路径（`source/image/x.png` → `img/x.png`，与短引用约定一致）。
    private func relativePath(_ item: NotesStore.AttachmentItem) -> String {
        paths[item.id] ?? resolvedPath(item)
    }

    private func resolvedPath(_ item: NotesStore.AttachmentItem) -> String {
        let root = store.notesDir.resolvingSymlinksInPath().standardizedFileURL
        let file = item.url.resolvingSymlinksInPath().standardizedFileURL
        let prefix = root.path + "/"
        let relative = file.path.hasPrefix(prefix) ? String(file.path.dropFirst(prefix.count)) : item.name
        if relative.hasPrefix("source/image/") {
            return "img/" + String(relative.dropFirst("source/image/".count))
        }
        return relative
    }

    /// 插入短引用：交给编辑器在光标处插入（通知解耦，编辑器不在时自动忽略）。
    private func insert(_ item: NotesStore.AttachmentItem) {
        guard canInsert else { return }
        NotificationCenter.default.post(name: .insertTextAtCursor,
                                        object: AssetSyntax.reference(name: item.name, path: relativePath(item)),
                                        userInfo: ["forceOwnLine": true])
    }

    /// 批量插入：按列表顺序把选中的素材一次插到光标处（每行一个引用；块级引用补尾换行）
    private func insertSelection() {
        guard canInsert else { return }
        let picks = selectedItems
        guard !picks.isEmpty else { return }
        let refs = picks.map { AssetSyntax.reference(name: $0.name, path: relativePath($0)) }
        var text = refs.joined(separator: "\n")
        if let last = refs.last,
           last.hasPrefix("<video") || last.hasPrefix("<audio") || last.hasPrefix("@[") {
            text += "\n"
        }
        NotificationCenter.default.post(name: .insertTextAtCursor, object: text, userInfo: ["forceOwnLine": true])
    }

    // MARK: - 拖动排序

    /// 按手动顺序排列：已记录的按记录顺序；未记录的新素材排在最前（保持列表原序）
    private func ordered(_ list: [NotesStore.AttachmentItem]) -> [NotesStore.AttachmentItem] {
        guard !assetOrder.isEmpty else { return list }
        let rank = Dictionary(assetOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        return list.enumerated().sorted { a, b in
            let ra = rank[a.element.id]
            let rb = rank[b.element.id]
            switch (ra, rb) {
            case let (ra?, rb?): return ra < rb
            case (nil, _?): return true
            case (_?, nil): return false
            default: return a.offset < b.offset
            }
        }.map { $0.element }
    }

    private func handleReorderDrop(onto target: NotesStore.AttachmentItem, providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(Self.reorderUTType.identifier) }) else {
            return false
        }
        provider.loadDataRepresentation(forTypeIdentifier: Self.reorderUTType.identifier) { data, _ in
            guard let data, let id = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { moveAsset(id, before: target.id) }
        }
        return true
    }

    /// 把素材拖到目标素材之前（列表顺序 + `.asset-order.json` 持久化）
    private func moveAsset(_ id: String, before targetID: String) {
        guard id != targetID else { return }
        var list = ordered(items).map(\.id)
        guard let from = list.firstIndex(of: id) else { return }
        list.remove(at: from)
        guard let to = list.firstIndex(of: targetID) else { return }
        list.insert(id, at: to)
        assetOrder = list
        persistAssetOrder()
    }

    private func persistAssetOrder() {
        let url = store.notesDir.appendingPathComponent(".asset-order.json")
        let payload: [String: Any] = ["order": assetOrder]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func loadAssetOrder() {
        assetOrder = []
        let url = store.notesDir.appendingPathComponent(".asset-order.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["order"] as? [String] else {
            return
        }
        assetOrder = list
    }

    private var selectedItems: [NotesStore.AttachmentItem] {
        ordered(filtered).filter { selectedIDs.contains($0.id) }
    }

    private func copyRefs(_ items: [NotesStore.AttachmentItem]) {
        guard !items.isEmpty else { return }
        let text = items.map { AssetSyntax.reference(name: $0.name, path: relativePath($0)) }.joined(separator: "\n")
        let board = NSPasteboard.general
        board.clearContents()
        toast = board.setString(text, forType: .string)
            ? _L("已复制 \(items.count) 条引用", "Copied \(items.count) references")
            : _L("复制失败，请重试", "Copy failed. Try again.")
    }

    /// 当前列表里「未被引用」的素材（清理用）
    private func unreferencedInList() -> [NotesStore.AttachmentItem] {
        filtered.filter { (refCounts[$0.name] ?? 0) == 0 && record($0)?.favorite != true }
    }

    private func clearSelection() {
        selectedIDs = []
        selectionAnchor = nil
        selected = nil
    }

    private func checkBoards() -> Bool {
        let file = store.notesDir.appendingPathComponent(".inspiration-boards.json")
        do {
            let value = try BoardCollection.load(file)
            protectedBoardPaths = Set(value.boards.flatMap { $0.cards.filter { !$0.isText }.map(\.path) })
            return true
        } catch {
            toast = _L("灵感板无法读取，已暂停删除。", "Unable to read boards. Deletion paused.")
            return false
        }
    }

    private func protectedFromCleanup(_ item: NotesStore.AttachmentItem) -> Bool {
        (refCounts[item.name] ?? 0) > 0 || record(item)?.favorite == true || protectedBoardPaths.contains(relativePath(item))
    }

    private func requestTrash(_ list: [NotesStore.AttachmentItem], onlyUnreferenced: Bool = false) {
        guard checkBoards() else { return }
        if onlyUnreferenced && store.assetLibrary.errorMessage != nil {
            toast = _L("请先确认收藏信息可读取，清理已暂停。", "Cleanup paused until favorites are available.")
            return
        }
        refCounts = store.assetReferenceCounts(verifyOnDisk: true)
        cleanupMode = onlyUnreferenced
        pendingTrash = onlyUnreferenced ? list.filter { !protectedFromCleanup($0) } : list
        guard !pendingTrash.isEmpty else {
            toast = _L("没有可清理的素材，收藏、灵感板与笔记引用均已保留。", "No eligible assets. Favorites and referenced files are kept.")
            return
        }
        confirmTrash = true
    }

    /// 删除确认文案：引用计数提示（被 N 篇笔记引用 → 引用会失效）+ 可恢复说明。
    private func batchDeleteWarning(_ list: [NotesStore.AttachmentItem]) -> String {
        let boardCount = list.filter { protectedBoardPaths.contains(relativePath($0)) }.count
        let favorites = list.filter { record($0)?.favorite == true }.count
        var recover = _L("文件会移到废纸篓。", "Files move to Trash.")
        if boardCount > 0 {
            recover += _L("其中 \(boardCount) 项正在灵感板中使用，删除会导致卡片缺少文件。", " \(boardCount) item(s) will be missing from boards.")
        }
        if favorites > 0 {
            recover += _L("含 \(favorites) 项收藏。", " Includes \(favorites) favorite(s).")
        }
        if list.contains(where: { record($0) != nil }) {
            recover += _L("从废纸篓恢复文件不会恢复标签、收藏或来源。", "Restoring files does not restore tags, favorites or sources.")
        }
        let referenced = list.filter { (refCounts[$0.name] ?? 0) > 0 }.count
        if list.count == 1, let item = list.first {
            let refs = refCounts[item.name] ?? 0
            if refs > 0 {
                return _L("该素材被 \(refs) 篇笔记引用，删除后这些引用会失效。" + recover,
                          "Referenced by \(refs) note(s); those references will break. " + recover)
            }
            return _L("未被任何笔记引用。" + recover, "Not referenced by any note. " + recover)
        }
        if referenced > 0 {
            return _L("共 \(list.count) 个素材，其中 \(referenced) 个被笔记引用，删除后这些引用会失效。" + recover,
                      "\(list.count) assets, \(referenced) referenced by notes; those references will break. " + recover)
        }
        return _L("共 \(list.count) 个素材，都没有被笔记引用。" + recover,
                  "\(list.count) assets, none referenced by notes. " + recover)
    }

    /// 批量删除 → 逐个移到废纸篓（可恢复）；刷新网格与选中态。
    private func trashPending() {
        var list = pendingTrash
        if cleanupMode {
            guard checkBoards(), store.assetLibrary.errorMessage == nil else { pendingTrash = []; return }
            refCounts = store.assetReferenceCounts(verifyOnDisk: true)
            list.removeAll(where: protectedFromCleanup)
        }
        pendingTrash = []
        guard !list.isEmpty else { return }
        var failed = 0
        var removed: [String] = []
        for item in list {
            if store.trashAsset(item.url) { removed.append(relativePath(item)) }
            else { failed += 1 }
        }
        let tracked = removed.filter { store.assetLibrary.entries[$0] != nil }
        if !tracked.isEmpty { store.assetLibrary.update(tracked) { _, entry in entry = .init() } }
        clearSelection()
        NotificationCenter.default.post(name: .assetsChanged, object: nil)
        let okCount = list.count - failed
        if failed == 0 {
            toast = _L("已移到废纸篓 \(okCount) 个", "\(okCount) moved to Trash")
        } else {
            toast = _L("已移到废纸篓 \(okCount) 个，失败 \(failed) 个",
                       "\(okCount) moved, \(failed) failed")
        }
    }

    static func title(_ fileName: String) -> String {
        (fileName as NSString).deletingPathExtension
    }

    static func sizeLabel(_ bytes: Int) -> String {
        if bytes > 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / 1024 / 1024) }
        if bytes > 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
        return "\(bytes) B"
    }

    static func symbol(for ext: String) -> String {
        switch ext.lowercased() {
        case "pdf": return "doc.richtext"
        case "mp4", "mov", "m4v", "webm", "mkv": return "film"
        case "mp3", "m4a", "wav", "flac", "aac", "ogg": return "waveform"
        case "zip", "rar", "7z", "gz", "tar": return "archivebox"
        default: return "doc"
        }
    }
}

/// 单个素材的缩略图单元：图片直接读；视频异步取首帧 + 时长角标；其余显示类型图标。
/// 缩略图状态放在子视图内部 —— 加载完成只刷新自己，**不触发整个网格重建**
/// （网格重建发生在拖拽会话开始时会让拖拽携带错误的素材引用）。
struct AssetThumbView: View {
    let item: NotesStore.AttachmentItem
    let symbol: String
    @State private var poster: AssetGridView.PosterInfo?
    /// 图片缩略图：后台降采样（不再在主线程全量解码原图）
    @State private var thumbImage: NSImage?

    private var kind: AssetSyntax.Kind { AssetSyntax.kind(forExt: item.url.pathExtension) }

    var body: some View {
        ZStack {
            if let img = thumbImage {
                thumb(img)
            } else if kind == .video, let poster {
                thumb(poster.image)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 20))
                    .foregroundStyle(.tertiary)
            }
            if kind == .video {
                HStack(spacing: 3) {
                    Image(systemName: "play.fill").font(.system(size: 7))
                    if let d = poster?.duration {
                        Text(d).font(.system(size: 8, weight: .medium))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.58)))
                .padding(4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .task(id: item.url) {
            // 缩略图：交给系统 QuickLook（图片 / 视频 / PDF / Office / 文本都能出图）；
            // 出不来再退回视频首帧或类型图标
            if thumbImage == nil {
                thumbImage = await AssetThumbnail.image(for: item.url, maxPixel: 512)
            }
            if kind == .video, poster == nil {
                poster = await AssetGridView.poster(for: item.url)
            }
        }
    }

    private func thumb(_ img: NSImage) -> some View {
        Image(nsImage: img)
            .resizable()
            .interpolation(.high)          // 降采样后的图再缩放也不发糊
            .antialiased(true)
            // 完整显示整张图（不裁切）——缩略图被裁掉一半时很像"图坏了"
            .aspectRatio(contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// Hover state stays local so moving the pointer does not rebuild the waterfall.
private struct AssetTileActions: ViewModifier {
    let item: NotesStore.AttachmentItem
    let selected: Bool
    let favorite: Bool
    let accent: Color
    let preview: () -> Void
    let copy: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let kind = AssetSyntax.kind(forExt: item.url.pathExtension)
        let media = kind == .image || kind == .video
        content
            .overlay(alignment: .bottom) {
                if hovering || !media {
                    Text(item.name)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.bottom, 6).padding(.top, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .top, endPoint: .bottom))
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 3) {
                    if favorite {
                        Image(systemName: "star.fill").font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.yellow).padding(3)
                            .background(.black.opacity(0.58), in: Circle())
                    }
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 16, weight: .bold))
                            .symbolRenderingMode(.palette).foregroundStyle(.white, accent)
                            .background(.white, in: Circle())
                    }
                }.padding(5).allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                if hovering {
                    HStack(spacing: 0) {
                        Button(action: preview) {
                            Image(systemName: media ? "arrow.up.left.and.arrow.down.right" : "folder")
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .help(media ? _L("预览", "Preview") : _L("在 Finder 中显示", "Reveal in Finder"))
                        Button(action: copy) {
                            Image(systemName: "link").frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .help(_L("复制引用", "Copy Reference"))
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .buttonStyle(.plain).foregroundStyle(.white)
                    .background(.black.opacity(0.65), in: Capsule()).padding(5)
                }
            }
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
    }
}
