import SwiftUI
import AppKit
import AVKit
import UniformTypeIdentifiers

/// 视图模式：仅编辑 / 分屏 / 仅预览
enum EditorMode: String, CaseIterable {
    case editor, split, preview
}

/// 分屏编辑器：标题 + [源码编辑器 | 实时预览] + 状态栏
struct EditorView: View {
    @Environment(NotesStore.self) private var store
    @Binding var showVersions: Bool
    @State private var textViewRef: NSTextView?
    @State private var currentLine = 1
    @State private var currentColumn = 0
    @State private var zoomImage: ZoomTarget?
    // VS Code 式查找/替换（⌘F / ⇧⌘F）
    @State private var showFind = false
    @State private var findQuery = ""
    @State private var findReplace = ""
    @State private var showFindReplace = false
    @State private var findCount = 0
    @State private var findCurrent = 0
    @FocusState private var findFocused: Bool
    @AppStorage("editorMode") private var mode = EditorMode.split.rawValue
    /// 代码文件单独一份视图偏好：写代码不需要预览，默认「仅编辑」（Markdown/散文沿用 mode）
    @AppStorage("editorModeCode") private var codeMode = EditorMode.editor.rawValue
    /// 阅读专注态（ContentView 注入）：隐藏 tab 栏/状态栏，只留预览
    var readerFocus: Bool = false

    /// 代码文件判定：Markdown 与纯文本（txt/log/rst）算散文，其余可编辑文本都算代码
    static func isCodeNote(_ id: String?) -> Bool {
        let ext = (id as NSString?)?.pathExtension.lowercased() ?? ""
        guard !ext.isEmpty, Workspace.isEditorText(ext), !MarkdownEditorView.isMarkdownExt(ext) else { return false }
        return !["txt", "log", "rst"].contains(ext)
    }

    private var isCodeNote: Bool { Self.isCodeNote(store.loadedNoteID ?? store.selectedNoteID) }
    /// 当前文件对应的模式偏好键值
    private var modeRaw: String { isCodeNote ? codeMode : mode }

    /// 实际生效的视图模式：阅读专注态下强制「仅预览」（不改用户偏好，退出即还原）
    private var effectiveMode: EditorMode {
        readerFocus ? .preview : (EditorMode(rawValue: modeRaw) ?? (isCodeNote ? .editor : .split))
    }
    // 字体/字号/缩放直接用 @AppStorage（与设置窗口同键）：UserDefaults 变更即时触发本视图重渲
    // （store.editorFontSize 这类经 store 计算的属性不追踪 UserDefaults —— 设置窗口改完主窗口不动）
    @AppStorage("editorFontSize") private var editorFontSize = 13.0
    @AppStorage("previewFontScale") private var previewFontScale = 1.0
    @AppStorage("previewImageCaptions") private var previewImageCaptions = true
    @AppStorage("editorSpellCheck") private var editorSpellCheck = true
    @AppStorage("cxxIntelEnabled") private var cxxIntel = true
    /// clangd 诊断（当前文件；状态栏徽标 + 跳转用）
    @State private var clangdDiags: [ClangdClient.Diagnostic] = []
    @State private var showDiagList = false

    struct ZoomTarget: Identifiable {
        let url: URL
        var id: String { url.path }
    }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 终端面板开关（侧栏图标 / 视图菜单共用同一个 key）
    @AppStorage("terminalPanelOpen") private var terminalOpen = false
    /// 素材上方面板：从工作区上方直接挑素材插入，侧栏继续留在文件树
    @AppStorage("assetTopPanelOpen") private var assetPanelOpen = false
    /// 编辑｜预览分栏比例（拖拽手柄调整；拖动期同样走内存草稿）
    @AppStorage("editorSplitRatio") private var splitRatioStored = 0.5
    @State private var splitRatioDraft: Double?

    /// 终端视图插件是否就位（未启用时 ⌘J 与面板都不出现）
    private var hasTerminalView: Bool {
        PluginManager.shared.allViews().contains { $0.type == .terminal }
    }

    /// 素材面板（上方）：插件就位且开着时才占地方
    private var hasAssetView: Bool {
        PluginManager.shared.allViews().contains { $0.type == .assetGrid }
    }

    /// 素材面板（高度可拖）；拖动草稿收在 AssetTopPanel 内，逐帧不重渲编辑器 / 预览
    @ViewBuilder
    private var assetTopPanel: some View {
        if let spec = PluginManager.shared.allViews().first(where: { $0.type == .assetGrid }) {
            AssetTopPanel(spec: spec)
                .environment(store)
        }
    }

    var body: some View {
        // 以"真正装载"或"媒体查看"为显示条件：单击仅选中不闪空编辑器；装载后显示
        Group {
        if store.loadedNoteID == nil && store.previewMedium == nil {
            // 没打开文件时也能用终端（VS Code：面板与有没有打开文件无关）
            VStack(spacing: 0) {
                if assetPanelOpen, hasAssetView, !readerFocus {
                    assetTopPanel
                        .transition(AppMotion.panelTransition(reduceMotion, edge: .top))
                    SeamGlow(edge: .top)
                }
                EmptyStateView()
                    .frame(minWidth: 520)
                if terminalOpen, hasTerminalView, !readerFocus {
                    SeamGlow(edge: .bottom)
                    TerminalPanel { terminalOpen = false }
                        .transition(AppMotion.panelTransition(reduceMotion, edge: .bottom))
                }
            }
            .animation(AppMotion.panel(reduceMotion), value: assetPanelOpen)
            .animation(AppMotion.panel(reduceMotion), value: terminalOpen)
        } else {
            VStack(spacing: 0) {
                if assetPanelOpen, hasAssetView, !readerFocus {
                    assetTopPanel
                        .transition(AppMotion.panelTransition(reduceMotion, edge: .top))
                    SeamGlow(edge: .top)
                }
                if !readerFocus { header }
                // 冲突横幅：选过「稍后处理」之后也一直挂着，避免"忘了处理 = 一直在丢改动"
                if store.conflictHandled || store.externalConflict {
                    conflictBanner
                        .transition(AppMotion.panelTransition(reduceMotion, edge: .top))
                }
                Group {
                    switch effectiveMode {
                    case .editor:
                        editorPane
                            // 动画① 触发点：过渡挂分支视图本身；compositingGroup 离屏栅格化防卡
                            .compositingGroup()
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 8)),
                                removal: .opacity
                            ))
                    case .preview:
                        previewPane
                            .compositingGroup()
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 8)),
                                removal: .opacity
                            ))
                    case .split:
                        splitPanes
                        .compositingGroup()
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .offset(y: 8)),
                            removal: .opacity
                        ))
                    }
                }
                .layoutPriority(1)
                .animation(AppMotion.content(reduceMotion), value: effectiveMode)
                // 光标聚光：只覆盖编辑/预览区，纯装饰不挡鼠标
                .overlay { SpotlightOverlay() }
                // 素材拖放兜底：文本视图只吃"落在正文上"的拖拽，落到预览区/代码预览区就没了。
                // 这里在整块编辑区兜一层：只要是"素材引用"形态的文本，就插到当前光标处。
                // （落在编辑器正文上的拖拽仍由 MarkdownTextView 处理，那一层更靠内、优先级更高，
                //   不会重复插入。）
                .onDrop(of: [UTType.utf8PlainText, UTType.plainText], isTargeted: nil) { providers in
                    dropAssetReference(providers)
                }
                // 内置终端面板（视图插件 view-terminal 启用时才存在；⌘J 开关）
                if terminalOpen, hasTerminalView, !readerFocus {
                    SeamGlow(edge: .bottom)
                    TerminalPanel { terminalOpen = false }
                        .transition(AppMotion.panelTransition(reduceMotion, edge: .bottom))
                }
                if !readerFocus { statusBar }
            }
            .animation(AppMotion.panel(reduceMotion), value: terminalOpen)
            .animation(AppMotion.panel(reduceMotion), value: assetPanelOpen)
            // 动画② 触发点（笔记切换 6pt + fade 0.12s）：整块内容随 loadedNoteID 换档（防卡：轻量） 
            .id("doc-\(store.loadedNoteID ?? "none")")
            .compositingGroup()
            .transition(AppMotion.contentTransition(reduceMotion))
            .animation(AppMotion.content(reduceMotion), value: store.loadedNoteID)
            // 「插入」菜单 → 光标处插入 Markdown 语法
            .onReceive(NotificationCenter.default.publisher(for: .insertMarkdown)) { note in
                if let kind = note.object as? InsertKind {
                    insertMarkdown(kind)
                }
            }
            // ⌘F / ⇧⌘F 查找替换（VS Code 浮条）
            .onReceive(NotificationCenter.default.publisher(for: .findReplaceRequested)) { note in
                showFind = true
                showFindReplace = (note.object as? String) == "replace"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { findFocused = true }
            }
            // 编辑器内 ⌘⌫/⌘⌦ → 删除选中文件（进回收站）
            .onReceive(NotificationCenter.default.publisher(for: .deleteNoteRequested)) { _ in
                _ = store.deleteSelection()
            }
            // 命令面板转发：附件面板 / 版本历史
            .onReceive(NotificationCenter.default.publisher(for: .requestVersions)) { _ in
                showVersions = true
            }
            .onReceive(NotificationCenter.default.publisher(for: ClangdClient.diagnosticsChanged)) { _ in
                refreshClangdDiagnostics()
            }
            .onChange(of: store.loadedNoteID) { _, _ in
                refreshClangdDiagnostics()
            }
            .onChange(of: cxxIntel) { _, on in
                if !on {
                    ClangdClient.shared.shutdown()
                    clangdDiags = []
                } else if let id = store.loadedNoteID, ClangdClient.handles((id as NSString).pathExtension) {
                    ClangdClient.shared.activate(root: store.notesDir)
                    ClangdClient.shared.sync(path: store.noteURL(id).path,
                                             text: store.workingText, openIfNeeded: true)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .insertTextAtCursor)) { note in
                guard let text = note.object as? String, let tv = textViewRef else { return }
                let sel = tv.selectedRange()
                // 块级素材引用（视频/音频/附件卡）独占整行，避免与相邻内容挤在一行
                tv.insertText(MarkdownTextView.blockAligned(text, in: tv.string, at: sel.location),
                             replacementRange: sel)
                tv.window?.makeFirstResponder(tv)
            }
            // 仅"真正装载了文件"才聚焦编辑器（双击打开后；单击多选时焦点留在列表 → ⇧/⌘ 可用）
            .onChange(of: store.loadedNoteID) { _, newID in
                guard let newID else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    if store.loadedNoteID == newID {
                        textViewRef?.window?.makeFirstResponder(textViewRef)
                        // 从模板新建的笔记：装好后直接进「填空模式」（Tab 在字段间跳）
                        if let plan = store.consumePendingFill(for: newID) {
                            (textViewRef as? MarkdownTextView)?.startFill(plan)
                        }
                    }
                }
            }
            // C-04：外部修改冲突 —— 三选处理（不可点击遮罩关闭，避免误判）
            .sheet(isPresented: Binding(
                get: { store.externalConflict },
                set: { _ in }
            )) {
                ExternalConflictView()
                    .environment(store)
                    .interactiveDismissDisabled()
            }
            .sheet(isPresented: $showVersions) {
                if let id = store.selectedNoteID {
                    VersionsView(noteID: id)
                        .environment(store)
                }
            }
            // AI：选中文本快捷操作（快捷键 / 命令面板 / 右键菜单）/ 插入结果
            .onReceive(NotificationCenter.default.publisher(for: .aiQuickActionRequested)) { note in
                if let action = note.object as? AIQuickAction {
                    runQuickAction(action)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .aiInsertResult)) { note in
                if let text = note.object as? String {
                    insertAIText(text)
                }
            }
            .sheet(item: $zoomImage) { target in
                ImageZoomView(url: target.url)
            }
        }
        }

    }

    // MARK: - 标题

    /// 外部修改冲突的常驻横幅（比一闪而过的提示靠谱：没处理就一直提醒）
    private var conflictBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(_LL("文件在外部被修改，自动保存已暂停", "File changed outside — autosave is paused"))
                .font(.caption)
            Spacer(minLength: 8)
            Button(_LL("保留我的内容", "Keep Mine")) {
                store.resolveExternalConflict(.keepMine)
            }
            .controlSize(.small)
            Button(_LL("载入磁盘版本", "Load Disk Version")) {
                store.resolveExternalConflict(.reload)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.14))
    }

    private var header: some View {
        HStack(spacing: 8) {
            // 侧栏显隐按钮（最左侧；⌘B 等效）
            Button {
                NotificationCenter.default.post(name: .toggleSidebarRequested, object: nil)
            } label: {
                ThemeIcon(name: "sidebar.left", fallback: "sidebar.left", size: 14)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(_LL("显示 / 隐藏资源管理器（⌘B）", "Show / Hide Explorer (⌘B)"))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(store.openTabs, id: \.self) { id in
                        tabItem(id)
                            .transition(AppMotion.itemTransition(reduceMotion))
                    }
                }
                .padding(.vertical, 2)
                .animation(AppMotion.item(reduceMotion), value: store.openTabs)
            }
            .scrollClipDisabled()
            if canRunLoadedFile {
                Spacer(minLength: 8)
                Button {
                    runCurrentFileFromToolbar()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(appAppearance.accent)
                        .frame(width: 24, height: 24)
                        .background(appAppearance.accent.opacity(0.13), in: Circle())
                }
                .buttonStyle(.plain)
                .help(_L("运行当前文件（在终端里执行，跑的是最新落盘内容）", "Run current file (in terminal; runs the latest saved content)"))
                .transition(AppMotion.itemTransition(reduceMotion))
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 26)
        .padding(.bottom, 4)
        .background(.bar)
        .background {
            if let surface = appAppearance.surface {
                Color(nsColor: surface)
            }
        }
        .overlay(alignment: .bottom) { Divider() }
    }

    /// 单个 Tab：标题按钮（点击切换）+ 关闭按钮；当前 Tab 高亮
    private func tabItem(_ id: String) -> some View {
        let active = store.loadedNoteID == id
        let ext = (id as NSString).pathExtension
        return HStack(spacing: 5) {
            // 文件类型：主题专属语言图标（与文件树同一套），没有就 SF Symbol + 语言色
            FileTypeIcon(ext: ext, size: 13)
            Button {
                store.openNote(id)
            } label: {
                Text(store.tabTitle(id))
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 140)
                    .foregroundStyle(active ? Color.primary : Color.secondary)
            }
            .buttonStyle(.plain)

            if let label = FileTypeStyle.extensionLabel(for: id) {
                Text(label)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(active ? Color.secondary : Color.secondary.opacity(0.6))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color(nsColor: .quaternaryLabelColor).opacity(0.28), in: Capsule())
            }

            Button {
                store.closeTab(id)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(2)
                    .background(Color(nsColor: .quaternaryLabelColor).opacity(0.25), in: Circle())
            }
            .buttonStyle(.plain)
            .help(_LL("关闭标签页 (⌘W)", "Close Tab (⌘W)"))
        }
        .padding(.leading, 8).padding(.trailing, 5)
        .padding(.vertical, 3)
        .background(active ? appAppearance.accent.opacity(0.14) : Color.clear, in: Capsule())
        .animation(tabSpring, value: active)
    }

    // MARK: - 左：源码编辑器 / 右：预览

    /// 编辑｜预览 自绘分栏：系统 `HSplitView` 的细线太细难抓，换成公用拖拽手柄（比例可记忆）。
    private var splitPanes: some View {
        GeometryReader { geo in
            let handleW: CGFloat = 12
            let minPane: CGFloat = 320
            let available = max(1, geo.size.width - handleW)
            let ratio = min(0.92, max(0.08, splitRatioDraft ?? splitRatioStored))
            let clampable = available > minPane * 2
            let editorW = clampable
                ? min(max(minPane, available * ratio), available - minPane)
                : available * ratio
            HStack(spacing: 0) {
                editorPane
                    .frame(width: editorW)
                PanelResizeHandle(value: Binding(
                        get: { editorW },
                        set: { w in
                            guard clampable, available > 0 else { return }
                            withAnimation(AppMotion.liveResize(reduceMotion)) {
                                splitRatioDraft = min(max(w, minPane), available - minPane) / available
                            }
                        }),
                    minValue: minPane,
                    maxValue: max(minPane, available - minPane),
                    defaultValue: available / 2,
                    axis: .horizontal,
                    onCommit: {
                        if let d = splitRatioDraft { splitRatioStored = d; splitRatioDraft = nil }
                    },
                    help: _L("拖动调整编辑/预览比例，双击回到对半",
                             "Drag to resize editor/preview, double-click to reset"))
                previewPane
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var editorPane: some View {
        MarkdownEditorView(
            text: store.workingText,
            // 字体家族由主题决定；字号仍由用户滑杆控制。
            fontSize: CGFloat(editorFontSize),
            fontFamily: (appAppearance.pluginExperience == "letterpress" && !isCodeNote)
                ? "songti"
                : (appAppearance.codeFontFamily ?? "mono"),
            onChange: { new in store.textChanged(new) },
            onLineChange: { line, col in
                currentLine = line
                currentColumn = col
            },
            onImage: { data, ext in
                guard let id = store.selectedNoteID else { return nil }
                guard let rel = store.saveImage(data, ext: ext, noteID: id) else { return nil }
                NotificationCenter.default.post(name: .assetsChanged, object: nil)
                return rel
            },
            onAttachment: { data, name in
                guard let id = store.selectedNoteID else { return nil }
                guard let rel = store.saveAttachment(data, fileName: name, noteID: id) else { return nil }
                NotificationCenter.default.post(name: .assetsChanged, object: nil)
                return rel
            },
            onFileURL: { url in
                // Finder 拖入/粘贴文件：复制入库（命名「日期-描述」）→ 素材面板同步刷新
                guard store.selectedNoteID != nil, let rel = store.ingestAsset(from: url) else { return nil }
                NotificationCenter.default.post(name: .assetsChanged, object: nil)
                return rel
            },
            fileExtension: Self.editorExtension(for: store.selectedNoteID),
            revision: store.documentRevision,
            fileURL: store.loadedNoteID.map { store.noteURL($0) },
            workspaceRoot: store.notesDir,
            spellCheck: editorSpellCheck,
            textViewRef: $textViewRef
        )
        .overlay(alignment: .topTrailing) {
            if store.dirty {
                Text("●")
                    .foregroundStyle(.tertiary)
                    .padding(8)
                    .help("有未保存修改")
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(AppMotion.micro(reduceMotion), value: store.dirty)
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil) { providers in
            importFromDrop(providers)
        }
    }

    private var previewPane: some View {
        switch store.previewMedium {
        case .image(let url):
            return AnyView(ImageZoomView(url: url))
        case .video(let url):
            return AnyView(InlineVideoView(url: url))
        case nil:
            break
        }
        _ = store.prepareImageRegistry(store.workingText)
        return AnyView(PreviewView(
            liveText: store.workingText,
            renderMode: renderMode,
            basePath: basePath,
            fontScale: previewFontScale,
            dark: effectiveDark,
            resetToken: store.selectedNoteID ?? "",
            theme: currentTheme.dataTheme,
            onOpenImage: { raw in
                if let url = store.resolvedImageURL(for: raw) {
                    zoomImage = ZoomTarget(url: url)
                } else if let url = URL(string: raw), url.isFileURL {
                    zoomImage = ZoomTarget(url: url)
                } else if let url = URL(string: raw), let scheme = url.scheme, scheme != "file" {
                    if let cached = store.remoteCachedFileURL(for: raw) {
                        zoomImage = ZoomTarget(url: cached)
                    } else {
                        NSWorkspace.shared.open(url)
                    }
                } else if raw.hasPrefix("data:") {
                    // 防御：万一还有把 data URL 当路径传来的情况，别去调系统打开（会弹错误）
                    store.showHint(_L("这张图是内联渲染的，已无法定位原文件", "This image is inlined; original file not found"))
                } else {
                    store.showHint(_L("找不到这张图（可能已被移动或删除）：\(raw)",
                                      "Image not found (moved or deleted?): \(raw)"))
                }
            },
            showImageCaptions: previewImageCaptions,
            onOpenFile: { url in
                NSWorkspace.shared.open(url)
            },
            headingTarget: nil,
            imageCacheVersion: store.imageCacheVersion,
            imageRegistry: store.imageRegistry,
            imageRegistryVersion: store.imageRegistryVersion,
            fontRegistry: store.fontRegistry,
            fontRegistryVersion: store.fontRegistryVersion,
            glass: appAppearance.glass,
            previewFont: previewFontFamily,
            workspaceRoot: store.notesDir
        ))
    }


    /// 兜底拖放：把"素材引用"文本插到光标处；不是素材引用就放行（返回 false）
    private func dropAssetReference(_ providers: [NSItemProvider]) -> Bool {
        guard let p = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return false }
        var handled = false
        let sem = DispatchSemaphore(value: 0)
        p.loadObject(ofClass: NSString.self) { obj, _ in
            if let text = obj as? String, MarkdownTextView.isAssetReference(text) {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .insertTextAtCursor, object: text)
                }
                handled = true
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2)   // 拖放回调必须在返回前给出答案
        return handled
    }

    /// 图片相对路径解析基准 = 文件目录（相对于笔记库根）
    private var basePath: String {
        var pct = store.notesDir.standardizedFileURL.absoluteString
        if !pct.hasSuffix("/") { pct += "/" }
        return pct
    }

    /// 渲染模式：md=Markdown；其他扩展名=纯代码高亮
    private var renderMode: String {
        let ext = (store.selectedNoteID as NSString?)?.pathExtension.lowercased() ?? ""
        return (ext.isEmpty || ["md", "markdown", "mdown", "txt"].contains(ext)) ? "md" : "code"
    }

    /// 编辑器着色用的扩展名：无扩展名按 markdown 处理（与 renderMode 保持一致）
    static func editorExtension(for noteID: String?) -> String {
        let ext = (noteID as NSString?)?.pathExtension.lowercased() ?? ""
        return ext.isEmpty ? "md" : ext
    }

    /// 状态栏语言标签：文件类型一眼可见（Markdown / Python / C++ / JSON…）
    static func languageLabel(for noteID: String) -> String {
        let ext = (noteID as NSString).pathExtension.lowercased()
        if ext.isEmpty || MarkdownEditorView.isMarkdownExt(ext) { return "Markdown" }
        guard Workspace.isEditorText(ext) else { return "Text" }
        let lang = CodeLanguage.of(ext: ext)
        return lang == .plain ? "Text" : lang.displayName
    }

    /// 预览字体完全由主题提供；非主题主题回退系统字体。
    private var previewFontFamily: String {
        if let family = appAppearance.uiFontFamily, !family.isEmpty {
            return "'\(family)', -apple-system, sans-serif"
        }
        return ""
    }

    /// 主题标签动效：未声明或开启“减少动态效果”时为 nil（零动画开销）。
    private var tabSpring: Animation? {
        guard appAppearance.motion?.tabSpring == true else { return nil }
        if reduceMotion && (appAppearance.motion?.respectReduceMotion ?? true) { return nil }
        return .spring(response: appAppearance.motion?.duration ?? 0.28, dampingFraction: 0.78)
    }

    /// 预览深色：跟随全局外观（插件主题可强制反转深浅，与预览实际底色一致）
    private var effectiveDark: Bool {
        appAppearance.dark
    }

    private func insertMarkdown(_ kind: InsertKind) {
        guard let tv = textViewRef, let window = tv.window else { return }
        window.makeFirstResponder(tv)
        let sel = tv.selectedRange()
        let selected = (tv.string as NSString).substring(with: sel)
        let snippet: String
        switch kind {
        case .link:
            let label = selected.isEmpty ? _L("链接文字", "Link text") : selected
            snippet = "[\(label)](https://)"
        case .code:
            snippet = "`" + (selected.isEmpty ? "code" : selected) + "`"
        case .codeBlock:
            snippet = "```\n" + (selected.isEmpty ? "code" : selected) + "\n```"
        case .math:
            snippet = "$$" + (selected.isEmpty ? _L("公式", "Formula") : selected) + "$$"
        case .table:
            snippet = _L("| 列1 | 列2 | 列3 |\n| --- | --- | --- |\n| 　 | 　 | 　 |", "| Col 1 | Col 2 | Col 3 |\n| --- | --- | --- |\n| 　 | 　 | 　 |")
        case .attachment:
            // 附件面板：图片/任意文件通吃，自动分类存储
            let panel = NSOpenPanel()
            panel.message = _L("选择要插入的图片或文件（可多选）", "Choose an image or file to insert (multiple selection allowed)")
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [] // 不限制：图片/PDF/文本/压缩包均可
            guard panel.runModal() == .OK, store.selectedNoteID != nil else {
                window.makeFirstResponder(tv)
                return
            }
            var inserted = 0
            for url in panel.urls {
                // 统一入库（复制文件、命名「日期-描述」）→ 按素材类型插入正确语法
                guard let rel = store.ingestAsset(from: url) else { continue }
                let ref = AssetSyntax.reference(name: url.lastPathComponent, path: rel)
                let loc = tv.selectedRange().location
                var text = MarkdownTextView.blockAligned(ref, in: tv.string, at: loc)
                // 面板里通常一次插多个：行内图片补一个换行，保持「一项一行」的观感
                if !AssetSyntax.isBlockReference(ref), !text.hasSuffix("\n") { text += "\n" }
                tv.insertText(text, replacementRange: tv.selectedRange())
                inserted += 1
            }
            if inserted > 0 { NotificationCenter.default.post(name: .assetsChanged, object: nil) }
            if inserted == 0 {
                let alert = NSAlert(error: NSError(domain: "MarkNote", code: -1,
                                                   userInfo: [NSLocalizedDescriptionKey: _L("附件保存失败，请检查文件是否可读", "Failed to save attachment. Check that the file is readable")]))
                alert.runModal()
            }
            window.makeFirstResponder(tv)
            return
        }
        tv.insertText(snippet, replacementRange: sel)
        // 插入后光标落位：无选中时预选「占位词」（打字即替换，不用删除操作）；
        // 有选中时（包裹模式）：代码块光标落在包裹内容末尾，继续写代码不打断
        switch kind {
        case .codeBlock:
            if selected.isEmpty {
                tv.setSelectedRange(NSRange(location: sel.location + 4, length: 4)) // 预选 code
            } else {
                tv.setSelectedRange(NSRange(location: sel.location + 4 + (selected as NSString).length, length: 0))
            }
        case .code:
            if selected.isEmpty { tv.setSelectedRange(NSRange(location: sel.location + 1, length: 4)) } // 预选 code
        case .math:
            if selected.isEmpty { tv.setSelectedRange(NSRange(location: sel.location + 2, length: (_L("公式", "Formula") as NSString).length)) } // 预选 公式
        case .link:
            if selected.isEmpty { tv.setSelectedRange(NSRange(location: sel.location + 1, length: (_L("链接文字", "Link text") as NSString).length)) } // 预选 链接文字
        default:
            break
        }
        window.makeFirstResponder(tv)
    }

    /// AI 快捷操作：翻译 / 改写 / 润色（替换选区，走撤销栈）
    private func runQuickAction(_ action: AIQuickAction) {
        guard FeatureModules.isEnabled(FeatureModules.aiQuickActions) else {
            store.showHint(_L("AI 快捷操作已在设置中关闭", "AI quick actions are disabled in Settings"))
            return
        }
        guard let tv = textViewRef else { return }
        let sel = tv.selectedRange()
        guard sel.length > 0 else {
            store.showHint(_L("请先选中文本，再执行 AI \(action.title)", "Select text first, then run AI \(action.title)"))
            return
        }
        let selected = (tv.string as NSString).substring(with: sel)
        store.showHint(_L("AI \(action.title) 中…", "AI \(action.title) in progress…"))
        Task {
            do {
                let result = try await LLM.complete(system: action.systemPrompt,
                                                    user: selected,
                                                    temperature: action.temperature)
                guard !result.isEmpty else {
                    store.showHint(_L("AI 返回为空，请重试", "AI returned an empty result, please retry"))
                    return
                }
                tv.insertText(result, replacementRange: sel)
                store.showHint(_L("AI \(action.title) 完成（替换选中内容，可 ⌘Z 撤销）", "AI \(action.title) done (replaced selection, press ⌘Z to undo)"))
            } catch {
                store.showHint(_L("AI \(action.title) 失败：\(error.localizedDescription)", "AI \(action.title) failed: \(error.localizedDescription)"))
            }
        }
    }

    /// 把 AI 面板的回答插入当前光标处
    private func insertAIText(_ text: String) {
        guard let tv = textViewRef else { return }
        tv.window?.makeFirstResponder(tv)
        tv.insertText(text, replacementRange: tv.selectedRange())
    }

    /// 拖拽 .md/.txt 文件到编辑器 → 导入为新文件
    private func importFromDrop(_ providers: [NSItemProvider]) -> Bool {
        var ok = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                p.loadObject(ofClass: NSURL.self) { obj, _ in
                    if let url = obj as? URL {
                        DispatchQueue.main.async {
                            let category = store.index.first { $0.id == store.selectedNoteID }?.category ?? nil
                            // 文本 → 导入为笔记；其余（图片/视频/PDF…）→ 素材入库，并插入引用到光标处
                            switch store.handleExternalDrop(url, category: category) {
                            case .assetStored(let rel):
                                NotificationCenter.default.post(
                                    name: .insertTextAtCursor,
                                    object: AssetSyntax.reference(name: url.lastPathComponent, path: rel))
                                NotificationCenter.default.post(name: .assetsChanged, object: nil)
                            case .noteImported:
                                break
                            case .failed:
                                store.showHint(_L("无法导入：\(url.lastPathComponent)", "Cannot import: \(url.lastPathComponent)"))
                            }
                        }
                    }
                }
                ok = true
            }
        }
        return ok
    }

    // MARK: - 状态栏

    // MARK: - clangd 诊断呈现

    private func refreshClangdDiagnostics() {
        guard let id = store.loadedNoteID,
              ClangdClient.handles((id as NSString).pathExtension) else {
            clangdDiags = []
            return
        }
        clangdDiags = ClangdClient.shared.diagnostics(forPath: store.noteURL(id).path)
    }

    private func jumpToDiagnostic(_ d: ClangdClient.Diagnostic) {
        guard let tv = textViewRef else { return }
        tv.setSelectedRange(d.range)
        tv.scrollRangeToVisible(d.range)
        tv.window?.makeFirstResponder(tv)
    }

    private var diagPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(_L("问题（\(clangdDiags.count)）", "Problems (\(clangdDiags.count))"))
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(clangdDiags.enumerated()), id: \.offset) { _, d in
                        Button {
                            jumpToDiagnostic(d)
                            showDiagList = false
                        } label: {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: d.severity == 1 ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(d.severity == 1 ? .red : .orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(d.message)
                                        .font(.system(size: 11))
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(_L("第 \(d.line) 行", "Line \(d.line)"))
                                        .font(.system(size: 10))
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 280)
        }
        .frame(width: 360)
    }

    /// 右上角 ▶ 是否出现（可运行类型的代码文件）
    private var canRunLoadedFile: Bool {
        guard let id = store.loadedNoteID ?? store.selectedNoteID else { return false }
        return RunCommand.canRun(ext: (id as NSString).pathExtension)
    }

    /// 右上角 ▶：打开终端面板并运行当前文件（与终端工具条同一套行为）
    private func runCurrentFileFromToolbar() {
        terminalOpen = true
        RunCoordinator.runCurrentFile(store: store,
                                      term: TerminalStore.shared,
                                      theme: TerminalTheme.current(fontFamily: appAppearance.codeFontFamily))
    }

    private var statusBar: some View {
        HStack(spacing: 14) {
            if let id = store.loadedNoteID {
                Text("LF · \(Self.languageLabel(for: id))")
                    .foregroundStyle(.tertiary)
                    .contentTransition(.opacity)
                    .animation(AppMotion.micro(reduceMotion), value: id)
            }
            if store.selectedNoteID != nil {
                Text(_L("\(store.workingText.count) 字符", "\(store.workingText.count) characters"))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(AppMotion.micro(reduceMotion), value: store.workingText.count)
                Text(_L("行 \(currentLine) · 列 \(currentColumn + 1)", "Line \(currentLine) · Col \(currentColumn + 1)"))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(AppMotion.micro(reduceMotion), value: currentLine * 10_000 + currentColumn)
                Text(_L("共 \(store.workingText.split(separator: "\n").count + 1) 行", "\(store.workingText.split(separator: "\n").count + 1) lines total"))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(AppMotion.micro(reduceMotion), value: store.workingText.split(separator: "\n").count)
            }
            if !clangdDiags.isEmpty {
                Button {
                    showDiagList = true
                } label: {
                    Text(_L("问题 \(clangdDiags.count)", "\(clangdDiags.count) problems"))
                        .monospacedDigit()
                        .foregroundStyle(clangdDiags.contains(where: { $0.severity == 1 }) ? .red : .orange)
                        .contentTransition(.numericText())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showDiagList, arrowEdge: .bottom) { diagPopover }
                .help(_L("clangd 检出的错误 / 警告；点击查看并跳转",
                         "Errors/warnings from clangd; click to view & jump"))
            }
            Spacer()
            saveState
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(.bar)
        .background {
            if let surface = appAppearance.surface {
                Color(nsColor: surface)
            }
        }
        .overlay(alignment: .top) { Divider() }
        .animation(AppMotion.micro(reduceMotion), value: store.dirty)
    }

    @ViewBuilder
    private var saveState: some View {
        if store.conflictHandled {
            Button {
                store.reopenConflictPrompt()
            } label: {
                Text(_LL("⚠ 外部已修改：处理", "⚠ Externally modified: Handle"))
            }
            .buttonStyle(.link)
            .foregroundStyle(.orange)
            Divider().frame(height: 10)
        }
        if store.dirty {
            Text(_LL("● 未保存", "● Unsaved")).foregroundStyle(.orange)
                .transition(.opacity)
        } else if appAppearance.pluginExperience == "letterpress" {
            HStack(spacing: 5) {
                LetterpressSeal()
                    .frame(width: 15, height: 15)
                    .scaleEffect(stampVisible ? 1 : 1.35)
                    .opacity(stampVisible ? 1 : 0)
                Text(store.lastSavedAt.map {
                    _L("落印 \($0.formatted(date: .omitted, time: .shortened))",
                       "Sealed \($0.formatted(date: .omitted, time: .shortened))")
                } ?? _L("落印", "Sealed"))
                    .monospacedDigit()
            }
            .onAppear { stampVisible = true }
            .onChange(of: store.lastSavedAt) { _, _ in
                // 活字工坊：每次保存盖一次朱砂印（0.28s 落印；减少动态时直接出现）
                if reduceMotion { stampVisible = true; return }
                stampVisible = false
                withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) { stampVisible = true }
            }
        } else if let t = store.lastSavedAt {
            HStack(spacing: 4) {
                AnimatedCheckmark(progress: drawn ? 1.0 : 0.0)
                    .frame(width: 13, height: 13)
                    .glowPulse(trigger: store.lastSavedAt, color: appAppearance.accent)
                Text(_L("已保存 \(t.formatted(date: .omitted, time: .shortened))", "Saved \(t.formatted(date: .omitted, time: .shortened))"))
            }
            .onChange(of: store.lastSavedAt) { _, _ in
                // 每次保存：对勾重新描线（easeInOutCubic 0.3s）
                drawn = false
                withAnimation(.easeInOut(duration: 0.3)) { drawn = true }
            }
        } else {
            Text(_LL("已保存", "Saved"))
                .transition(.opacity)
        }
        Button(_LL("版本", "Versions")) { showVersions = true }
            .buttonStyle(.link)
            .font(.caption)
            .disabled(store.selectedNoteID == nil)
    }

    @State private var drawn = true
    /// 活字工坊：落印动画状态
    @State private var stampVisible = true
}

/// 对勾描线（trim 动画；S 级动画 ③ 保存反馈）
struct AnimatedCheckmark: View {
    var progress: CGFloat

    var body: some View {
        Shape()
            .trim(from: 0, to: progress)
            .stroke(Color.green.opacity(0.9), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
    }

    struct Shape: SwiftUI.Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: rect.minX, y: rect.midY))
            p.addQuadCurve(to: CGPoint(x: rect.width * 0.42, y: rect.height * 0.78),
                           control: CGPoint(x: rect.minX + 3, y: rect.midY + 4))
            p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + 1),
                           control: CGPoint(x: rect.width * 0.62, y: rect.maxY * 0.95))
            return p
        }
    }
}

/// 活字工坊：朱砂落印（保存反馈）
struct LetterpressSeal: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .strokeBorder(Color(nsColor: appAppearance.accentNS).opacity(0.85), lineWidth: 1.1)
            Text("印")
                .font(.custom("Songti SC", size: 8.5).weight(.semibold))
                .foregroundStyle(Color(nsColor: appAppearance.accentNS).opacity(0.9))
        }
        .rotationEffect(.degrees(-4))
        .help(_L("保存落印", "Sealed on save"))
    }
}


/// 预览面板内直接查看图片（单击树中图片文件 → 软缩放 + 双击弹大图）
private struct InlineImageViewer: View {
    let url: URL
    @State private var zoomed = false

    var body: some View {
        if let img = NSImage(contentsOf: url) {
            ScrollView([.horizontal, .vertical], showsIndicators: true) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(minWidth: 320)
                    .padding(20)
            }
            .onTapGesture(count: 2) {
                zoomed = true
            }
            .sheet(isPresented: $zoomed) {
                ImageZoomView(url: url)
            }
        } else {
            Text(_L("图片加载失败：\(url.lastPathComponent)", "Failed to load image: \(url.lastPathComponent)"))
                .foregroundStyle(.secondary)
                .padding()
        }
    }
}

/// 预览面板内嵌视频播放器（单击树中视频文件 → 直接可播）
/// 注意：SwiftUI VideoPlayer 在 macOS 上不稳定（click mp4 即崩：type metadata fatal）——
/// 必须走 AppKit 正统 AVPlayerView（NSViewRepresentable）。
private struct InlineVideoView: View {
    let url: URL

    var body: some View {
        ZStack {
            Color.black.opacity(0.9).ignoresSafeArea()
            AVPlayerBox(url: url)
                .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// AppKit AVPlayerView 封装（macOS 稳定的本地播放器；自动播放、内置控件）
private struct AVPlayerBox: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .inline
        v.player = AVPlayer(url: url)
        v.player?.play()
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ v: AVPlayerView, coordinator: ()) {
        v.player?.pause()
        v.player = nil
    }
}

/// C-04：外部修改冲突提示（三选；由 NotesStore.resolveExternalConflict 落盘决策）
struct ExternalConflictView: View {
    @Environment(NotesStore.self) private var store

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(_LL("文件已被外部修改", "File was modified externally"))
                    .font(.headline)
                Spacer()
            }
            .padding(16)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text(_LL("正在编辑的文件在磁盘上已被其他应用修改（另外的应用 / 另一实例 / Finder）。为避免覆盖，自动保存已暂停。", "The file you are editing has been modified on disk by another app (another app / another instance / Finder). To avoid overwriting, auto-save has been paused."))
                Text(_LL("如何处理已有内容？", "How to handle the existing content?"))
                    .fontWeight(.medium)
                Text(_LL("「重新载入」会把你的当前改动写入历史版本；「保留我的内容」会把外部版本写入历史版本后覆盖。", "'Reload' will write your current changes to version history; 'Keep My Content' will write the external version to history and then overwrite."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            Divider()
            HStack {
                Button(_LL("稍后处理", "Later")) { store.resolveExternalConflict(.later) }
                Spacer()
                Button(_LL("保留我的内容", "Keep My Content")) { store.resolveExternalConflict(.keepMine) }
                    .buttonStyle(.bordered)
                Button(_LL("重新载入外部版本", "Reload External Version")) { store.resolveExternalConflict(.reload) }
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 500, height: 240)
    }
}
