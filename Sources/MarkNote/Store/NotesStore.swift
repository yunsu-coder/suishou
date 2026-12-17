import Foundation
import Darwin
import AppKit
import Observation
import UniformTypeIdentifiers
import CryptoKit
import ImageIO

/// 图片引用内联的正则（相对路径 → data URL，避开 WebKit file 权限）
private enum ImgInline {
    /// 路径允许含空格：老笔记里「文件名带空格又没编码」的引用也要能被识别并解析
    /// （`[^)\s]+` 会直接漏掉这类引用 → 预览里图片显示不出来）。
    static let re: NSRegularExpression? = try? .init(pattern: #"(!\[[^\]]*\]\()(?!data:|file:|https?:)([^)]+)(\))"#)
    static let maxSize = 5 * 1024 * 1024
}

/// 文件数据层 —— 本机 JSON 直存：
///   <notesDir>/<id>.json            文件本体
///   <notesDir>/.versions/<id>/<ts>.json   保存前快照（最多 10 份）
///   <notesDir>/.categories.json    分类
/// 目录即库：文件本体 + 快照 + 点文件全在目录内，可整体复制/备份/迁移。
@MainActor
@Observable
final class NotesStore {
    struct CollectedBatch {
        let id = UUID()
        let root: URL
        let paths: Set<String>
    }
    struct ExcerptJump {
        let id = UUID()
        let noteID: String
        let range: NSRange
        let revision: Int
    }
    var excerptJump: ExcerptJump?
    var pendingAssetBatch: CollectedBatch?
    private(set) var assetLibrary = AssetLibrary()


    // MARK: - 状态

    private(set) var index: [NoteIndexItem] = []
    private(set) var categories: [NoteCategory] = []
    var selectedNoteID: String?
    /// 多选（⇧/⌘+点击、⇧+方向键原生扩展）；count==1 时由视图打开文件
    var selectedNoteIDs: Set<String> = []
    var searchQuery = ""
    /// "" = 全部；"=none" = 未分类
    var categoryFilter = ""
    var dirty = false
    var lastSavedAt: Date?
    /// 轻提示（非模态；读取失败等不打断操作）
    private(set) var hintMessage: String?
    /// 外部冲突：打开的文件被其他应用（另一实例/Finder 等）修改（C-04）
    private(set) var externalConflict = false
    /// 冲突已提示但用户「稍后处理」：自动保存暂停，退出/切换时另存副本兜底
    private(set) var conflictHandled = false

    private(set) var notesDir: URL {
        didSet {
            pendingAssetBatch = nil
            excerptJump = nil
            assetLibrary = AssetLibrary(root: notesDir)
            PluginManager.shared.scan(workspaceDir: notesDir)
            UserDefaults.standard.set(notesDir.path, forKey: Self.kDirKey)
            rememberWorkspace(notesDir.path)
            externalConflict = false
            conflictHandled = false
            loadedExternalFingerprint = nil
            reloadIndex()
            startWatch()
        }
    }

    /// 当前编辑中的文本（编辑器是唯一写入口）
    var workingText = ""
    var currentTitle = ""

    /// 图片注册表幂等缓存：上一次 prepare 的 md（同文直返；invalidate 后重扫）
    @ObservationIgnored
    private var preparedMD: String?

    /// 图片相关状态变化时作废幂等缓存（远程下载完成 / 外部 FS 变更）
    private func invalidatePreparedImages() {
        preparedMD = nil
    }

    /// 当前工作台路径的 UserDefaults 键（设置页/测试需要读写）
    static let kDirKey = "notesDirURL"
    @ObservationIgnored
    private var autosaveTask: Task<Void, Never>?
    @ObservationIgnored
    private var watchSource: DispatchSourceFileSystemObject?
    @ObservationIgnored
    private var reloadWorkItem: DispatchWorkItem?
    @ObservationIgnored
    private let ioQueue = DispatchQueue(label: "marknote.io", qos: .userInitiated)
    @ObservationIgnored
    private var lastSyncedPluginThemeID: String?

    // MARK: - 初始化

    init() {
        let path = UserDefaults.standard.string(forKey: NotesStore.kDirKey)
        let def = Self.defaultNotesDir()
        notesDir = path.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? def
        prepareDirectory(def)
        assetLibrary = AssetLibrary(root: notesDir)
        PluginManager.shared.scan(workspaceDir: notesDir)
        // 多工作台历史载入
        if let data = UserDefaults.standard.data(forKey: Self.rootsKey),
           let saved = try? JSONDecoder().decode([String].self, from: data) {
            workspaceRoots = saved
        }
        rememberWorkspace(notesDir.path)
        reloadIndex()
        loadCategories()
        restoreNavigationLists()
        restoreTabs()
        registerActiveThemeFonts()
        loadThemeFonts()
        lastSyncedPluginThemeID = PluginManager.shared.enabledTheme()?.id
        startWatch()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.flush()
        }
        // 兜底：窗口激活时刷新索引（FS watch 尚未覆盖的跨应用改动）
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reloadIndex()
        }
        // 插件启停 / 切换工作台后若当前激活主题变更，同步注册字体并递增 themeVersion
        NotificationCenter.default.addObserver(forName: PluginManager.changedNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let nextID = PluginManager.shared.enabledTheme()?.id
            guard nextID != self.lastSyncedPluginThemeID else { return }
            self.lastSyncedPluginThemeID = nextID
            self.registerActiveThemeFonts()
            self.loadThemeFonts()
            self.themeVersion += 1
        }
    }

    static func defaultNotesDir() -> URL {
        // 工作台 = 桌面上的本地文件夹（VSCode 工作区语义）
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return desktop.appendingPathComponent("origin", isDirectory: true)
    }

    private func prepareDirectory(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(".categories.json").path) {
            try? Data("[]".utf8).write(to: dir.appendingPathComponent(".categories.json"))
        }
        if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(".versions").path) {
            try? FileManager.default.createDirectory(at: dir.appendingPathComponent(".versions"), withIntermediateDirectories: true)
        }
    }

    // MARK: - 工具

    nonisolated static func isoNow() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }

    nonisolated static func randomHex(_ bytes: Int) -> String {
        var buf = [UInt8](repeating: 0, count: bytes)
        for i in 0..<bytes { buf[i] = UInt8.random(in: 0...255) }
        return buf.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func newID() -> String { randomHex(8) }

    nonisolated static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }

    func parseTime(_ iso: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: iso) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso)
    }

    /// id = 工作台相对路径（含扩展名）
    func noteURL(_ id: String) -> URL { notesDir.appendingPathComponent(id) }

    // MARK: - 导入守卫（修复：MP4 拖入被按文本导入 → .md 化 + 崩溃）

    /// 可按文本导入的扩展名（其余走原始文件放置）
    /// 拖入可按文本导入的扩展名 = 全部可编辑文本类型
    static let importableTextExts: Set<String> = Workspace.textExtensions
    private static let maxTextImportBytes = 8 * 1024 * 1024

    /// 二进制嗅探：超大文件 / 前 2KB 含 NUL → 非文本
    private func isTextFile(_ url: URL) -> Bool {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > Self.maxTextImportBytes {
            return false
        }
        if let handle = try? FileHandle(forReadingFrom: url) {
            let head = (try? handle.read(upToCount: 2048)) ?? Data()
            try? handle.close()
            if head.contains(0) { return false }
        }
        return true
    }

    /// 拖拽统一入口：文本 → 导入治理；其他（MP4/PDF/图片…）→ 原始文件放入目标文件夹
    @discardableResult
    func importDroppedFile(from url: URL, into cat: String?) -> String? {
        let ext = url.pathExtension.lowercased()
        if ext.isEmpty || !Self.importableTextExts.contains(ext) {
            // docx / pdf / xlsx 等办公格式：走 Markdown 转换导入，而不是当原始素材塞进 source/
            if DocImport.handles(ext) { return importNote(from: url, category: cat) }
            return importRawFile(url, into: cat ?? "")
        }
        return importNote(from: url, category: cat)
    }

    /// 原始文件放入工作台文件夹（外部=复制不动原件；工作台内=移动，Finder 语义）；
    /// 保留原文件名与扩展名（同名自动加序号）。返回相对 id，失败 nil。
    @discardableResult
    func importRawFile(_ url: URL, into cat: String) -> String? {
        let folder = cat.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let target = folder.isEmpty ? notesDir : notesDir.appendingPathComponent(folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let name = Workspace.uniqueName(in: target, fileName: url.lastPathComponent)
        let dst = target.appendingPathComponent(name)
        let inside = url.standardizedFileURL.path.hasPrefix(notesDir.standardizedFileURL.path + "/")
        do {
            if inside {
                try? FileManager.default.moveItem(at: url, to: dst)
            } else {
                try? FileManager.default.copyItem(at: url, to: dst)
            }
        } catch {}
        guard FileManager.default.fileExists(atPath: dst.path) else { return nil }
        reloadIndex()
        return Workspace.relativeID(dst, root: notesDir)
    }

    // MARK: - 索引 / 列表

    /// 后台读目录建立索引（所有 IO 走串行队列，主线程只收结果）。
    /// 竞态保护：每次请求携带令牌，主线程回调仅应用"最新一次"请求的结果
    /// （否则 init 期排队的过期快照会在 openNote 之后到达，误删打开状态——README 期病）。
    @ObservationIgnored
    private var reloadToken = 0

    func reloadIndex() {
        reloadToken += 1
        let token = reloadToken
        let dir = notesDir
        invalidatePreparedImages() // 外部 FS 变更 → 图片 mtime 可能变化，作废幂等缓存
        // 排序固定按更新时间（排序模块已按产品决策移除）
        // C-04：捕获当前已加载文件 id（后台扫描时同步指纹，主线程比对冲突）
        let loadedID = loadedNoteID
        let fingerprint = loadedExternalFingerprint
        let cached = fullTextCache
        let metadata = scanMeta
        ioQueue.async { [weak self] in
            guard let self else { return }
            PerfLog.bump("索引刷新次数")
            let perfT0 = CFAbsoluteTimeGetCurrent()
            defer { PerfLog.record("索引刷新", (CFAbsoluteTimeGetCurrent() - perfT0) * 1000) }
            var items: [NoteIndexItem] = []
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                DispatchQueue.main.async {
                    guard token == self.reloadToken else { return }
                    self.index = []
                }
                return
            }
            // 工作台：遍历全部文件；媒体/二进制绝不整读（仅文本类进全文缓存，≤512KB）——
            // 文件指纹（mtime + size）没变就只 stat、不重读预览/全文，避免"每次保存 → 全库重读"
            var loadedDiskFingerprint: String? = nil
            let textExts = Workspace.textExtensions
            var nextCache: [String: Data] = [:]
            var nextMeta: [String: (m: TimeInterval, s: UInt64, preview: String)] = [:]
            for f in Workspace.walk(dir) {
                let attrs = try? FileManager.default.attributesOfItem(atPath: f.path)
                let created = (attrs?[.creationDate] as? Date).map(Self.iso) ?? Self.isoNow()
                let updated = (attrs?[.modificationDate] as? Date).map(Self.iso) ?? Self.isoNow()
                let ext = f.pathExtension.lowercased()
                let isText = ext.isEmpty || textExts.contains(ext)   // 无扩展名 = 文本笔记（不再强制 .md）
                let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                let id = Workspace.relativeID(f, root: dir)
                let prev = metadata[f.path]
                let unchanged = prev.map { $0.m == mtime && $0.s == size } ?? false
                var preview = ""
                if isText {
                    if let prev, unchanged {
                        preview = prev.preview   // 文件没变 → 不重读
                    } else {
                        var previewData = Data()
                        if let handle = try? FileHandle(forReadingFrom: f) {
                            previewData = (try? handle.read(upToCount: 2000)) ?? Data()
                            try? handle.close()
                        }
                        // lossy 解码：2KB 字节截断可能切断多字节字符，绝不产生空摘要
                        preview = String(String(decoding: previewData, as: UTF8.self).prefix(80))
                    }
                }
                nextMeta[f.path] = (mtime, size, preview)
                items.append(NoteIndexItem(id: id,
                                           title: Workspace.title(for: f),
                                           preview: preview,
                                           created: created,
                                           updated: updated, category: Workspace.folderLabel(for: f, root: dir)))
                // 全文缓存：仅文本类且 ≤512KB（工作台媒体库绝不进内存）；指纹没变且已有缓存 → 不重读
                if isText, size <= 512 * 1024 {
                    nextCache[id] = (unchanged ? cached[id] : nil) ?? (try? Data(contentsOf: f))
                }
                // C-04：已加载文件的磁盘指纹（外部改动比对）—— 仅算当前文件
                if let lID = loadedID, id == lID {
                    loadedDiskFingerprint = Self.md5hex((try? Data(contentsOf: f)) ?? Data())
                }
            }
            // 排序：更新时间 / 创建时间 / 手动（notes/.order.json 持久化）
            items.sort(by: { (self.parseTime($0.updated) ?? .distantPast) > (self.parseTime($1.updated) ?? .distantPast) })
            DispatchQueue.main.async {
                guard token == self.reloadToken else { return } // 过期请求丢弃
                self.scanMeta = nextMeta
                self.fullTextCache = nextCache
                self.loadCategories() // 与索引一起刷新（含外部修改）
                if let sel = self.loadedNoteID, !self.dirty,
                   !items.contains(where: { $0.id == sel }),
                   !FileManager.default.fileExists(atPath: self.noteURL(sel).path) {
                    // 当前文件已被外部删除：退出编辑
                    self.selectedNoteID = nil
                    self.loadedNoteID = nil
                    self.workingText = ""
                    self.externalConflict = false
                    self.conflictHandled = false
                    self.loadedExternalFingerprint = nil
                }
                self.index = items
                guard loadedID == self.loadedNoteID, fingerprint == self.loadedExternalFingerprint else { return }
                self.detectExternalConflict(diskFingerprint: loadedDiskFingerprint)
            }
        }
    }

    /// 全文检索缓存：id → 原始数据（刷新索引时更新；用于正文搜索）
    @ObservationIgnored
    private var fullTextCache: [String: Data] = [:]

    /// 索引扫描的"文件指纹"缓存：path → (mtime, size, 预览文本)。
    /// 文件没变就不重读预览/全文 —— 每次刷新只 stat，不再把全库重读一遍（扫描时使用不可变快照）。
    @ObservationIgnored
    private var scanMeta: [String: (m: TimeInterval, s: UInt64, preview: String)] = [:]

    /// 统一排序（按更新时间降序；排序模块已移除，固定时间序）
    private func sortedByMode(_ items: [NoteIndexItem]) -> [NoteIndexItem] {
        items.sorted(by: { (parseTime($0.updated) ?? .distantPast) > (parseTime($1.updated) ?? .distantPast) })
    }

    /// 写操作后同步索引（重名拦截与测试/列表即时可见性依赖它）
    private func syncInsertIndex(_ note: Note) {
        var items = index.filter { $0.id != note.id }
        items.append(NoteIndexItem(id: note.id, title: note.title,
                                   preview: String(note.content.prefix(80)),
                                   created: note.created, updated: note.updated,
                                   category: note.category))
        index = sortedByMode(items)
    }

    func loadCategories() {
        maybeOfferSourceSetup()
        loadManualOrderIfNeeded()
        // 工作台语义：文件夹 = 分类（通用递归目录树；source/ 与普通目录同等）
        var out: [NoteCategory] = []
        func walkDir(_ dir: URL) {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
            for u in items where !u.lastPathComponent.hasPrefix(".") {
                guard let values = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), values.isDirectory == true, values.isSymbolicLink != true
                else { continue }
                out.append(NoteCategory(id: Workspace.relativeID(u, root: notesDir),
                                        name: u.lastPathComponent,
                                        color: Self.stableColor(u.lastPathComponent)))
                walkDir(u)
            }
        }
        walkDir(notesDir)
        categories = out
    }

    /// 文件夹名 → 稳定配色（哈希取色板）
    private static func stableColor(_ name: String) -> String {
        let palette = ["#6d8bff", "#e0a44c", "#5aa66e", "#c96aa8", "#63a3c4", "#c47b4a", "#9a7fd0", "#b8b06a"]
        var h = 0
        for b in name.utf8 { h = (h &* 31 &+ Int(b)) & 0xffff }
        return palette[h % palette.count]
    }

    // MARK: - 文件级 IO（同步、串行队列）

    /// 文件级读取（工作台语义：笔记 = 纯文本文件，任意格式皆可）
    private func readNote(_ id: String) -> Note? {
        let url = noteURL(id)
        guard let content = TextDecoding.string(contentsOf: url) else { return nil }
        return Note(id: id, title: Workspace.title(for: url),
                    content: content, category: Workspace.folderLabel(for: url, root: notesDir))
    }

    /// 读取 + 指纹一次完成（同一份数据算 MD5 —— openNote 不再"先读内容、再读一遍算指纹"）
    private func readNoteWithFingerprint(_ id: String) -> (note: Note, fingerprint: String?)? {
        let url = noteURL(id)
        guard let data = try? Data(contentsOf: url),
              let content = TextDecoding.string(from: data) else { return nil }
        let note = Note(id: id, title: Workspace.title(for: url),
                        content: content, category: Workspace.folderLabel(for: url, root: notesDir))
        return (note, Self.md5hex(data))
    }

    private(set) var saveError: String?

    private func writeText(_ text: String, to id: String, creating: Bool = false) -> Bool {
        let url = noteURL(id)
        do {
            try ioQueue.sync {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !creating { try snapshotNote(id) }
                try Data(text.utf8).write(to: url, options: creating ? .withoutOverwriting : .atomic)
            }
            return true
        } catch {
            let message = _L("写入失败：", "Write failed: ") + url.lastPathComponent + " · " + error.localizedDescription
            if !creating && id == loadedNoteID { saveError = message }
            showHint(message)
            return false
        }
    }

    private func snapshotNote(_ id: String, draft: String? = nil) throws {
        let src = noteURL(id)
        let fm = FileManager.default
        guard draft != nil || fm.fileExists(atPath: src.path) else { return }
        let safeID = id.replacingOccurrences(of: "/", with: "__")
        let verDir = notesDir.appendingPathComponent(".versions/\(safeID)", isDirectory: true)
        try fm.createDirectory(at: verDir, withIntermediateDirectories: true)
        let latest = (try fm.contentsOfDirectory(atPath: verDir.path))
            .compactMap { Int(($0 as NSString).deletingPathExtension) }.max() ?? 0
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let ts = max(now, latest < Int.max ? latest + 1 : now)
        let dest = verDir.appendingPathComponent("\(ts).md")
        if let draft {
            try Data(draft.utf8).write(to: dest, options: .withoutOverwriting)
        } else {
            try fm.copyItem(at: src, to: dest)
        }
        pruneVersions(verDir)
    }

    /// 快照目录只保留最近 10 份
    private func pruneVersions(_ verDir: URL) {
        let vers = (try? FileManager.default.contentsOfDirectory(at: verDir, includingPropertiesForKeys: nil)) ?? []
        var versFiles = vers.filter { $0.pathExtension == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        while versFiles.count > 10, let oldest = versFiles.first {
            try? FileManager.default.removeItem(at: oldest)
            versFiles.removeFirst()
        }
    }

    // MARK: - 读取 / 保存

    /// 已装载内容的文件（与"选中态"分离 —— 修复点击列表无法切换的致命 bug：
    /// List(selection:) 先写 selectedNoteID，onChange→openNote 时旧 guard
    /// 因 id==selectedNoteID 恒等而被永远拦截）
    private(set) var loadedNoteID: String?

    // MARK: - 浏览器式标签页（打开即建 tab；点击上方切换；⌘W 关闭）

    private(set) var openTabs: [String] = []
    private(set) var closedTabs: [String] = []

    private(set) var favoriteNoteIDs: [String] = []
    private(set) var recentNoteIDs: [String] = []

    private var navigationKey: String { "navigation." + notesDir.standardizedFileURL.path }

    private func restoreNavigationLists() {
        let defaults = UserDefaults.standard
        favoriteNoteIDs = defaults.stringArray(forKey: navigationKey + ".favorites") ?? []
        recentNoteIDs = defaults.stringArray(forKey: navigationKey + ".recent") ?? []
    }

    func isFavorite(_ id: String) -> Bool { favoriteNoteIDs.contains(id) }

    func toggleFavorite(_ id: String) {
        if isFavorite(id) {
            favoriteNoteIDs.removeAll { $0 == id }
        } else {
            guard validRelativePath(id), FileManager.default.fileExists(atPath: noteURL(id).path) else { return }
            favoriteNoteIDs.insert(id, at: 0)
        }
        persistNavigationLists()
    }

    func indexedNotes(inOrder ids: [String]) -> [NoteIndexItem] {
        let byID = Dictionary(index.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    private func recordOpen(_ id: String) {
        guard recentNoteIDs.first != id else { return }
        recentNoteIDs.removeAll { $0 == id }
        recentNoteIDs.insert(id, at: 0)
        if recentNoteIDs.count > 40 { recentNoteIDs.removeLast(recentNoteIDs.count - 40) }
        persistNavigationLists()
    }

    private func persistNavigationLists() {
        UserDefaults.standard.set(favoriteNoteIDs, forKey: navigationKey + ".favorites")
        UserDefaults.standard.set(recentNoteIDs, forKey: navigationKey + ".recent")
    }

    private var tabsKey: String { "openTabs." + notesDir.standardizedFileURL.path }

    private func restoreTabs() {
        closedTabs = (UserDefaults.standard.stringArray(forKey: tabsKey + ".closed") ?? [])
            .filter { validRelativePath($0) && FileManager.default.fileExists(atPath: noteURL($0).path) }
        // 启动时异步索引还没返回，直接验证已打开的少量文件。
        guard let data = UserDefaults.standard.data(forKey: tabsKey),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return }
        var seen = Set<String>()
        openTabs = ids.filter { id in
            var directory: ObjCBool = false
            let ext = (id as NSString).pathExtension.lowercased()
            return validRelativePath(id) && (ext.isEmpty || Workspace.textExtensions.contains(ext)) &&
                seen.insert(id).inserted &&
                FileManager.default.fileExists(atPath: noteURL(id).path, isDirectory: &directory) &&
                !directory.boolValue
        }
        let previous = UserDefaults.standard.string(forKey: tabsKey + ".active")
        if let id = previous.flatMap({ openTabs.contains($0) ? $0 : nil }) ?? openTabs.last {
            openNote(id)
        }
    }

    // MARK: - 树行投影（UI 供 NSTableView 使用）

    /// 文件夹树行序列：文件夹行（可折叠）+ 其内文件 + 根文件；搜索时平铺
    // MARK: - 手动排序（拖拽排序，持久化 `.order.json`）

    /// 手动顺序（扁平 id 列表；只影响目录内的相对顺序）
    private var manualOrder: [String] = []
    @ObservationIgnored private var manualOrderRoot: String?

    private func loadManualOrderIfNeeded() {
        guard manualOrderRoot != notesDir.path else { return }
        manualOrderRoot = notesDir.path
        let url = notesDir.appendingPathComponent(".order.json")
        if let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = obj["order"] as? [String] {
            var seen = Set<String>()
            manualOrder = list.filter { seen.insert($0).inserted }
        } else {
            manualOrder = []
        }
    }

    private func persistManualOrder() {
        let url = notesDir.appendingPathComponent(".order.json")
        let payload: [String: Any] = ["order": manualOrder]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 拖拽排序：把 ids 插到 targetID 之前（跨文件夹先移动过去）；持久化到 `.order.json`
    func reorderNotes(_ ids: [String], before targetID: String) {
        loadManualOrderIfNeeded()
        guard !ids.isEmpty, !ids.contains(targetID) else { return }
        let targetFolder = (targetID as NSString).deletingLastPathComponent
        var seen = Set<String>()
        var moving: [String] = []
        for id in ids where seen.insert(id).inserted {
            if (id as NSString).deletingLastPathComponent == targetFolder {
                moving.append(id)
            } else if let moved = moveFile(id, into: targetFolder) {
                moving.append(moved)
            }
        }
        guard !moving.isEmpty else { return }
        let movingSet = Set(moving)
        let timeSorted = index.map(\.id)
        let present = Set(timeSorted)
        let known = manualOrder.filter { present.contains($0) }
        let knownSet = Set(known)
        var list = timeSorted.filter { !knownSet.contains($0) } + known
        list.removeAll { movingSet.contains($0) }
        guard let at = list.firstIndex(of: targetID) else { return }
        list.insert(contentsOf: moving, at: at)
        manualOrder = list
        persistManualOrder()
    }

    func treeRows(openFolders folded: Set<String>) -> [TreeRow] {
        // 搜索态：平铺命中（标题优先已由 filteredIndex 保证）
        if !searchQuery.isEmpty {
            return filteredIndex.map { .note($0, level: 0) }
        }
        // 工作台语义：通用递归目录树（source/ 及嵌套资源目录与普通文件夹同等渲染）
        var out: [TreeRow] = []
        let folders = Dictionary(grouping: categories) { ($0.id as NSString).deletingLastPathComponent }
        func children(of id: String) -> [NoteCategory] {
            (folders[id] ?? []).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        let itemsByFolder = Dictionary(grouping: filteredIndex, by: { $0.category })

        let rank = Dictionary(uniqueKeysWithValues: manualOrder.enumerated().map { ($0.element, $0.offset) })
        func directChildren(_ folder: String) -> [NoteIndexItem] {
            let items = itemsByFolder[folder] ?? []
            let filtered = items.filter {
                let rest = folder.isEmpty
                    ? $0.id
                    : ($0.id.hasPrefix(folder + "/") ? String($0.id.dropFirst(folder.count + 1)) : $0.id)
                return !rest.contains("/")
            }
            // 手动排序（拖拽）：已记录的按记录顺序；未记录的新文件排最前（保持时间序）
            return filtered.enumerated().sorted { a, b in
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
        func addFolder(_ cat: NoteCategory, level: Int) {
            let isOpen = !folded.contains(cat.id)
            out.append(.folder(cat, count: itemsByFolder[cat.id]?.count ?? 0, isOpen: isOpen, level: level))
            guard isOpen else { return }
            for child in children(of: cat.id) { addFolder(child, level: level + 1) }
            for item in directChildren(cat.id) { out.append(.note(item, level: level + 1)) }
        }
        for top in children(of: "") { addFolder(top, level: 0) }
        for it in directChildren("") { out.append(.note(it, level: 0)) }
        return out
    }

    private func persistTabs() {
        if let data = try? JSONEncoder().encode(openTabs) {
            UserDefaults.standard.set(data, forKey: tabsKey)
            UserDefaults.standard.set(loadedNoteID, forKey: tabsKey + ".active")
            UserDefaults.standard.set(closedTabs, forKey: tabsKey + ".closed")
        }
    }

    func closeTab(_ id: String) {
        guard let i = openTabs.firstIndex(of: id) else { return }
        if loadedNoteID == id && !flush() { return }
        openTabs.remove(at: i)
        rememberClosedTab(id)
        if loadedNoteID == id {
            let neighbor = openTabs.isEmpty ? nil : openTabs[min(max(i - 1, 0), openTabs.count - 1)]
            if let neighbor {
                openNote(neighbor)
            }
            if loadedNoteID == id {
                lastSavedAt = nil
                setConflictResolved(fingerprint: nil)
                loadedNoteID = nil
                selectedNoteID = nil
                selectedNoteIDs = []
                workingText = ""
                currentTitle = ""
                previewMedium = nil
                dirty = false
            }
        }
        persistTabs()
    }

    private func rememberClosedTab(_ id: String) {
        closedTabs.removeAll { $0 == id }
        closedTabs.insert(id, at: 0)
        if closedTabs.count > 20 { closedTabs.removeLast(closedTabs.count - 20) }
    }

    func reopenClosedTab() {
        closedTabs.removeAll { id in
            openTabs.contains(id) || !FileManager.default.fileExists(atPath: noteURL(id).path)
        }
        if let id = closedTabs.first { openNote(id) }
        persistTabs()
    }

    func closeOtherTabs(keeping id: String) {
        guard openTabs.contains(id) else { return }
        if loadedNoteID != id || previewMedium != nil { openNote(id) }
        guard loadedNoteID == id, previewMedium == nil else { return }
        for sibling in openTabs.reversed() where sibling != id {
            rememberClosedTab(sibling)
        }
        openTabs = [id]
        persistTabs()
    }

    func selectAdjacentTab(_ direction: Int) {
        guard !openTabs.isEmpty else { return }
        guard let id = loadedNoteID, let index = openTabs.firstIndex(of: id) else {
            openNote(direction < 0 ? openTabs[openTabs.count - 1] : openTabs[0])
            return
        }
        let offset = direction < 0 ? -1 : 1
        openNote(openTabs[(index + offset + openTabs.count) % openTabs.count])
    }

    /// Tab 标题：当前装载的直接用内存标题（改名即时），其余从索引取
    /// 被拖拽中的文件 id（瞬态；DropDelegate 读取）
    private(set) var draggingNoteID: String?
    func beginDrag(_ id: String) { draggingNoteID = id }
    /// 拖到文件夹行 → 移动分类
    func moveNoteFlat(_ id: String, to catID: String) {
        assignCategory(id, catID)
        endDrag()
    }

    func endDrag() { draggingNoteID = nil }



    func tabTitle(_ id: String) -> String {
        if id == loadedNoteID {
            return currentTitle.isEmpty ? _L("无标题", "Untitled") : currentTitle
        }
        return index.first { $0.id == id }?.title ?? Workspace.title(for: noteURL(id))
    }

    func closeCurrentTab() {
        if previewMedium != nil {
            previewMedium = nil
            selectedNoteIDs = Set([loadedNoteID].compactMap { $0 })
            return
        }
        if let id = loadedNoteID { closeTab(id) }
    }
    /// 文档内容版本号：每次"程序性换文档"（打开/恢复/导入）递增。
    /// 编辑器据此区分"主动切换"（store→视图）与"用户输入领先"（视图→store 回填，禁止反写）。
    @ObservationIgnored
    private(set) var documentRevision = 1
    /// 打开文件的磁盘指纹（MD5(文件数据)），外部改动检测基准（C-04）
    @ObservationIgnored
    private var loadedExternalFingerprint: String?

    /// 预览面板直接展示的媒体（单击树中的图片/视频 → 内嵌查看；不用系统默认程序）
    enum PreviewMedium: Equatable {
        case image(URL)
        case video(URL)
    }
    private(set) var previewMedium: PreviewMedium?

    var previewID: String? {
        switch previewMedium {
        case .image(let url), .video(let url): return Workspace.relativeID(url, root: notesDir)
        case nil: return nil
        }
    }

    // MARK: - 从模板新建（见 Models/NoteTemplate.swift）

    /// 待填空的字段计划：按笔记 id 暂存，编辑器装载完就取走（Tab 在字段间跳）
    private var pendingFill: (noteID: String, plan: TemplateFillPlan)?

    func consumePendingFill(for noteID: String) -> TemplateFillPlan? {
        guard let pending = pendingFill, pending.noteID == noteID else { return nil }
        pendingFill = nil
        return pending.plan
    }

    /// 用模板正文新建一篇笔记：写文件 → 刷新索引 → 打开 → 登记填空计划
    /// - Returns: 新笔记的相对 id（失败 nil）
    @discardableResult
    func createNoteFromTemplate(_ template: NoteTemplate, context: TemplateContext,
                                selection: String? = nil, filename: String? = nil) -> String? {
        guard flush() else { return nil }
        let folder = (template.folder ?? "").trimmed
        guard folder.isEmpty || validRelativePath(folder) else { return nil }
        var context = context
        context.folder = folder.isEmpty ? nil : folder
        context.selection = selection ?? context.selection
        let expansion = NoteTemplateEngine.expand(template, context: context)
        let requestedName = (filename ?? "").trimmed
        let overrideName = requestedName.isEmpty ? "" : Self.noteStem(requestedName)
        let suggestedName = overrideName.isEmpty ? NoteTemplateEngine.fileName(template, context: context) : overrideName
        let stem = suggestedName.isEmpty ? _L("无标题", "Untitled") : suggestedName
        let directory = folder.isEmpty ? notesDir : noteURL(folder)
        let name = Workspace.uniqueName(in: directory, fileName: "\(stem).md")
        let id = folder.isEmpty ? name : folder + "/" + name
        guard writeText(expansion.text, to: id, creating: true) else { return nil }
        if expansion.hasFields || expansion.cursor != nil {
            pendingFill = (id, TemplateFillPlan(expansion: expansion))
        }
        reloadIndex()
        openNote(id)
        return id
    }

    func openNote(_ id: String) {
        // 文件管理器语义：文本类文件在 app 内编辑；图片/视频 → 预览面板直接展示；其余 → 系统默认程序
        let ext = (id as NSString).pathExtension.lowercased()
        let textual = Workspace.textExtensions
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg"]
        let videoExts: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi"]
        if imageExts.contains(ext) || videoExts.contains(ext) {
            guard FileManager.default.fileExists(atPath: noteURL(id).path), flush() else { return }
            selectedNoteIDs = [id]
            previewMedium = imageExts.contains(ext) ? .image(noteURL(id)) : .video(noteURL(id))
            recordOpen(id)
            return
        }
        if !textual.contains(ext) && !ext.isEmpty {
            // 有扩展名但不属于文本类（图片/视频走前面；其余交给系统）
            if NSWorkspace.shared.open(noteURL(id)) { recordOpen(id) }
            return
        }
        previewMedium = nil
        // 无扩展名（用户按「不自动补全 .md」创建）→ 按文本编辑
        if loadedNoteID == id {
            currentTitle = Workspace.title(for: noteURL(id))
            recordOpen(id)
            // 标签状态曾经失步时，重新点同一文件也要能自愈（不能只靠“已装载”直接返回）。
            selectedNoteID = id
            selectedNoteIDs = [id]
            if !openTabs.contains(id) {
                openTabs.append(id)
                persistTabs()
            }
            return
        }
        guard flush() else {
            selectedNoteID = loadedNoteID
            selectedNoteIDs = Set([loadedNoteID].compactMap { $0 })
            return
        }
        let perfT0 = CFAbsoluteTimeGetCurrent()
        guard let (note, diskFingerprint) = ioQueue.sync(execute: { readNoteWithFingerprint(id) }) else {
            // 轻提示（不阻塞）；自愈：清选中 + 手动序幽灵 + 刷新列表
            showHint(_L("读取失败：文件不存在（可能已被删除）", "Failed to read: the file does not exist (it may have been deleted)"))
            selectedNoteIDs.remove(id)
            selectedNoteID = loadedNoteID

            reloadIndex()
            return
        }
        loadedNoteID = id
        closedTabs.removeAll { $0 == id }
        recordOpen(id)
        selectedNoteID = id // 与列表状态汇合（幂等）
        selectedNoteIDs = [id]
        if !openTabs.contains(id) { openTabs.append(id) }
        persistTabs()
        workingText = note.content
        currentTitle = note.title
        lastSavedAt = nil
        saveError = nil
        dirty = false
        documentRevision += 1
        // C-04：记录磁盘指纹供外部改动检测（读取时顺手算好，不重复读文件）；换文档即清冲突
        loadedExternalFingerprint = diskFingerprint
        externalConflict = false
        conflictHandled = false
        // 注意：不再重排列表 —— 打开文件不改变用户排序
        PerfLog.record("打开文件", (CFAbsoluteTimeGetCurrent() - perfT0) * 1000)
    }

    // SwiftUI 转场期间旧编辑器可能仍收到输入法或撤销回调。
    func acceptEdit(_ text: String, noteID: String?, revision: Int) {
        guard let noteID, loadedNoteID == noteID, revision == documentRevision,
              text != workingText else { return }
        textChanged(text)
    }

    /// 编辑器内容变化入口（NSTextView onTextChange 回调用）
    func textChanged(_ text: String) {
        workingText = text
        markDirty()
    }

    private func markDirty() {
        dirty = true
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.saveCurrent()
        }
    }

    /// 立即保存当前文件（自动保存 500ms 防抖、切换文件、退出前调用）
    func saveCurrent() {
        guard let id = loadedNoteID else { return }
        // C-04：外部冲突未处理时禁止自动落盘（避免覆盖外部修改）
        if externalConflict || conflictHandled {
            return
        }
        var title = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty && workingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 全新空文件：延迟到首次有内容再落地
            if !FileManager.default.fileExists(atPath: noteURL(id).path) { return }
        }
        // 同名判定按「完整文件名（含扩展名）」：1.cpp 与 1.md 是两份不同文件，
        // 不能因为去掉扩展名后都叫「1」就拒绝保存 —— 实测它会把 1.cpp 的保存整个挡掉。
        let fileName = (id as NSString).lastPathComponent
        if let item = index.first(where: { $0.id == id }),
           index.contains(where: { other in
               other.id != id
                   && other.category == item.category
                   && (other.id as NSString).lastPathComponent
                        .caseInsensitiveCompare(fileName) == .orderedSame
           }) {
            currentTitle = item.title
            showHint(_L("该文件夹下已存在同名文件（标题已还原）", "A file with the same name already exists in this folder (title has been reverted)"))
            return
        }
        guard writeText(workingText, to: id) else { return }
        saveError = nil
        dirty = false
        lastSavedAt = Date()
        // C-04：自身写入后刷新指纹（否则 FS watch 回流会被误判为外部冲突）
        loadedExternalFingerprint = Self.md5hex(Data(workingText.utf8))
        updateIndexAfterSave(id)  // 性能：增量更新当前条目（不再全工作台重扫；FS watch 仍兜底异步全量）
    }

    /// 保存后索引增量更新：只重读本条（摘录 2KB + 属性），库再大每次保存也不再全目录 walk
    private func updateIndexAfterSave(_ id: String) {
        let url = noteURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { reloadIndex(); return }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        var preview = ""
        if let handle = try? FileHandle(forReadingFrom: url) {
            let data = (try? handle.read(upToCount: 2000)) ?? Data()
            try? handle.close()
            preview = String(String(decoding: data, as: UTF8.self).prefix(80))
        }
        let item = NoteIndexItem(id: id, title: Workspace.title(for: url), preview: preview,
                                 created: (attrs?[.creationDate] as? Date).map(Self.iso) ?? Self.isoNow(),
                                 updated: (attrs?[.modificationDate] as? Date).map(Self.iso) ?? Self.isoNow(),
                                 category: Workspace.folderLabel(for: url, root: notesDir))
        index.removeAll { $0.id == id }
        index.append(item)
        index.sort(by: { (parseTime($0.updated) ?? .distantPast) > (parseTime($1.updated) ?? .distantPast) })
        // 全文缓存同步（≤512KB 文本）
        fullTextCache[id] = workingText.utf8.count <= 512 * 1024 ? Data(workingText.utf8) : nil
        scanMeta[url.path] = nil
    }

    /// 用户显式保存（⌘S/菜单）：冲突时提醒并打开处理入口
    func saveNow() {
        if externalConflict || conflictHandled {
            showHint(_L("文件已被外部修改：请先处理冲突（自动保存已暂停）", "File was modified externally: please resolve the conflict first (autosave is paused)"))
            reopenConflictPrompt()
            return
        }
        guard dirty else { return }
        autosaveTask?.cancel()
        autosaveTask = nil
        saveCurrent()
    }

    /// 强制落盘（切换目录/退出前）
    @discardableResult
    func flush() -> Bool {
        autosaveTask?.cancel()
        autosaveTask = nil
        if dirty {
            if externalConflict || conflictHandled {
                // C-04：不覆盖外部版本 —— 当前内容另存为新文件，绝不静默丢失
                saveConflictCopy()
            } else {
                saveCurrent()
            }
        }
        // 同步等待写盘完成，避免旧内容覆盖新目录
        ioQueue.sync {}
        return !dirty
    }

    /// 冲突期间的兜底落盘：当前内容另存为新文件（标题加后缀）
    private func saveConflictCopy() {
        guard let id = loadedNoteID else { return }
        let url = noteURL(id)
        let dir = url.deletingLastPathComponent()
        let title = url.deletingPathExtension().lastPathComponent + _L("（冲突副本）", " (Conflict Copy)")
        let name = Workspace.uniqueName(in: dir, fileName: title + (url.pathExtension.isEmpty ? "" : "." + url.pathExtension))
        let copyID = Workspace.relativeID(dir.appendingPathComponent(name), root: notesDir)
        guard writeText(workingText, to: copyID, creating: true) else { return }
        reloadIndex()
        conflictHandled = false
        dirty = false
        showHint(_L("检测到外部修改：当前内容已另存为「\(name)」", "External change detected: current content has been saved as \"\(name)\""))
    }

    // MARK: - 导入

    /// 弹出面板批量导入 .md/.txt 文件
    func showImportPanel() {
        flush()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        let mdType = UTType(filenameExtension: "md") ?? .plainText
        panel.allowedContentTypes = [mdType, .plainText]
        panel.message = _L("选择要导入的 Markdown / 文本文件（每个文件成为一篇文件）", "Choose Markdown / text files to import (each file becomes a note)")
        if panel.runModal() == .OK {
            var last: String?
            for url in panel.urls {
                last = importNote(from: url)
            }
            if let last { openNote(last) }
        }
    }

    /// 把外部 .md/.txt 文件导入为新文件（带回格式治理）；返回文件 id
    @discardableResult
    func importNote(from url: URL) -> String? {
        importNote(from: url, category: nil)
    }

    /// 带目标分类的导入（category = 分类 id 或 nil=根目录）
    @discardableResult
    func importNote(from url: URL, category cat: String?) -> String? {
        let sourceExt = url.pathExtension.lowercased()
        // 办公 / 富文本 / 表格（doc/docx/rtf/odt/pdf/csv/tsv/xlsx）→ 先转 Markdown，
        // 再走与 .md 完全相同的导入管线（标题提升 / 换行治理 / 重名序号全复用）
        if DocImport.handles(sourceExt) {
            guard let md = DocImport.markdown(from: url) else { return nil }
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("marknote-import-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let tmp = dir.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".md")
            guard (try? md.write(to: tmp, atomically: true, encoding: .utf8)) != nil else { return nil }
            return importNote(from: tmp, category: cat)
        }
        // 修复：MP4/PDF/图片等二进制绝不按文本导入（.md 化 + 解码崩溃）
        let ext = url.pathExtension.lowercased()
        guard (ext.isEmpty || Self.importableTextExts.contains(ext)), isTextFile(url) else { return nil }
        // 编码：UTF-8 → 系统探测（GB18030/Big5/UTF-16…）→ 候选表；不再"失败就 Latin-1"
        var content = TextDecoding.string(contentsOf: url) ?? ""
        // 1) BOM 剥离（用户常见的 Windows/编辑器头部乱码）
        if content.hasPrefix("\u{FEFF}") { content.removeFirst() }
        // 2) 换行规整 CRLF/CR → LF（导入前 VSCode/Windows 写法普遍）
        content = content.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        // 3) YAML front matter：解析 title，并整体移除
        var title = url.deletingPathExtension().lastPathComponent.isEmpty
            ? _L("导入文件", "Imported File") : url.deletingPathExtension().lastPathComponent
        if content.hasPrefix("---\n") {
            let bodyStart = content.index(content.startIndex, offsetBy: 4)
            if let close = content[bodyStart...].range(of: "\n---") {
                let fm = String(content[bodyStart..<close.lowerBound])
                for line in fm.split(separator: "\n") where line.hasPrefix("title:") {
                    let t = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    let cleaned = t.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                    if !cleaned.isEmpty { title = cleaned }
                }
                content = String(content[close.upperBound...])
                if content.hasPrefix("\n") { content.removeFirst() }
            }
        }
        // 4) 正文首行 `# 标题` → 提升为文件标题并移除（避免导入后标题重复）
        let firstLine = String(content.split(separator: "\n", maxSplits: 1).first ?? "")
        if firstLine.hasPrefix("# ") {
            let t = String(firstLine.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { title = t }
            let rest = content.dropFirst(firstLine.count)
            content = rest.hasPrefix("\n") ? String(rest.dropFirst()) : String(rest)
        }
        // 同目录同名导入自动加序号（磁盘实查：索引异步刷新有滞后，去重必须同步成立）
        // 保留原扩展名（c/cpp/js/… 不再被强行写成 .md）
        let base = title
        let catID = cat ?? ""
        let srcExt = url.pathExtension.lowercased()
        let writeExt = srcExt.isEmpty ? "" : "." + srcExt
        var n = 2
        func targetExists(_ t: String) -> Bool {
            let id = catID.isEmpty ? (t + writeExt) : (catID + "/" + t + writeExt)
            return FileManager.default.fileExists(atPath: notesDir.appendingPathComponent(id).path)
        }
        while targetExists(title) {
            title = "\(base) \(n)"; n += 1
        }
        let id = catID.isEmpty ? (title + writeExt) : (catID + "/" + title + writeExt)
        ioQueue.sync {
            let url = noteURL(id)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? content.write(to: url, atomically: true, encoding: .utf8)
        }
        reloadIndex()
        return id
    }

    // MARK: - 导入增强（批量 / 指定文件夹 / 递归文件夹）

    /// 批量导入一批文件到指定分类（nil=根目录）；返回成功数量
    @discardableResult
    func importFiles(urls: [URL], category: String?) -> Int {
        var count = 0
        for url in urls {
            if url.hasDirectoryPath {
                count += importFolder(url)   // 面板里也能选文件夹
            } else if importNote(from: url, category: category) != nil {
                count += 1
            }
        }
        return count
    }

    /// 递归导入文件夹：直接文件归"文件夹名"分类（同名复用）；
    /// 子文件夹各自成为分类（取其文件夹名）并递归其内容
    @discardableResult
    func importFolder(_ root: URL) -> Int {
        // 文件夹导入 → 在工作台内建目录树（子目录=分类），文件按类型落位（md→同树、其余→source/<type>）
        let fm = FileManager.default
        var count = 0
        func walk(_ dir: URL, relFolder: String) {
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for e in entries {
                if e.hasDirectoryPath {
                    let sub = relFolder.isEmpty ? e.lastPathComponent : (relFolder + "/" + e.lastPathComponent)
                    walk(e, relFolder: sub)
                } else {
                    let ext = e.pathExtension.lowercased()
                    if ["md", "markdown", "txt"].contains(ext) || DocImport.handles(ext) {
                        if importNote(from: e, category: relFolder.isEmpty ? nil : relFolder) != nil { count += 1 }
                    } else {
                        count += importResourceFile(e) ? 1 : 0
                    }
                }
            }
        }
        walk(root, relFolder: "")
        return count
    }

    /// 任意资源文件拷入工作台 source/<type>/（唯一命名），返回是否成功
    private func importResourceFile(_ src: URL) -> Bool {
        let dir = Workspace.ensureSourceDir(notesDir, ext: src.pathExtension)
        let dest = dir.appendingPathComponent(Workspace.uniqueName(in: dir, fileName: src.lastPathComponent))
        do {
            try FileManager.default.copyItem(at: src, to: dest)
            return true
        } catch {
            return false
        }
    }

    // MARK: - 资源库（source/<type> 自动归类）

    /// 图片目录：工作台/source/image/
    func imagesDir(_ noteID: String) -> URL {
        notesDir.appendingPathComponent("source/image", isDirectory: true)
    }

    /// 保存图片数据 → 返回 markdown 可引用的短文件名。
    /// 图片实际存到 `source/image/`；引用只写文件名，由 resolvedImageURL(for:) 在渲染时解析。
    @discardableResult
    func saveImage(_ data: Data, ext: String, noteID: String, preferredName: String? = nil) -> String? {
        // 图站常把真实图片塞进 9999×9999 空白画布；入库时只裁异常画布，
        // 普通图片保持原字节完全不动。
        let normalized = ImageContentCropper.normalizedData(data, ext: ext)
        let payload = normalized?.data ?? data
        let outputExt = normalized?.ext ?? ext
        let dir = Workspace.ensureSourceDir(notesDir, ext: outputExt)
        let baseName: String
        if let preferredName, !preferredName.isEmpty {
            let last = (preferredName as NSString).lastPathComponent
            // 有来源文件名 → 统一「日期-描述」命名（与外部拖入 / 附件面板一致）
            baseName = Self.materialBaseName(originalName: last)
        } else {
            baseName = "img-\(Self.randomHex(3))"
        }
        let name = Workspace.uniqueName(in: dir, fileName: "\(baseName).\(outputExt)")
        do {
            try payload.write(to: dir.appendingPathComponent(name), options: .atomic)
            // 返回**未编码**的短相对路径；编码统一由 AssetSyntax.reference 处理（避免二次编码）
            return "img/\(name)"
        } catch {
            return nil
        }
    }

    /// 当前文件的附件图片列表（按时间倒序）
    func images(for noteID: String) -> [URL] {
        let dir = imagesDir(noteID)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        let exts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"]
        return files.filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { a, b in
                let ta = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let tb = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return ta > tb
            }
    }

    func deleteImage(_ url: URL, noteID: String) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - 通用文件附件（attachments/<noteId>/）

    func attachmentsDir(_ noteID: String) -> URL {
        noteID.isEmpty
            ? notesDir.appendingPathComponent("source", isDirectory: true)
            : Workspace.ensureSourceDir(notesDir, ext: noteID)
    }

    /// 保存任意文件附件；自动按扩展名归类到 source/<type>/
    @discardableResult
    func saveAttachment(_ data: Data, fileName: String, noteID: String,
                        modified: Date = Date()) -> String? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let type = Workspace.sourceFolder(for: ext)
        let dir = Workspace.ensureSourceDir(notesDir, ext: ext)
        let base = Self.materialBaseName(originalName: fileName, modified: modified)
        let stored = ext.isEmpty ? base : "\(base).\(ext)"
        let name = Workspace.uniqueName(in: dir, fileName: stored)
        do {
            try data.write(to: dir.appendingPathComponent(name), options: .atomic)
            return "source/\(type)/\(name)"
        } catch {
            return nil
        }
    }

    /// 外部文件入库（Finder 拖入等）：**直接复制**进当前工作台 `source/<type>/`，
    /// 命名「日期-描述」（日期取来源文件修改时间）；返回相对路径（图片映射为 `img/…` 短前缀）。
    /// 不读入内存（大视频友好）、不覆盖同名文件。
    @discardableResult
    func ingestAsset(from url: URL) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        let ext = url.pathExtension
        let type = Workspace.sourceFolder(for: ext)
        let dir = Workspace.ensureSourceDir(notesDir, ext: ext)
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate) ?? Date()
        let base = Self.materialBaseName(originalName: url.lastPathComponent, modified: modified)
        let stored = ext.isEmpty ? base : "\(base).\(ext.lowercased())"
        let name = Workspace.uniqueName(in: dir, fileName: stored)
        do {
            try FileManager.default.copyItem(at: url, to: dir.appendingPathComponent(name))
            let rel = "source/\(type)/\(name)"
            return type == "image" ? rel.replacingOccurrences(of: "source/image/", with: "img/") : rel
        } catch {
            return nil
        }
    }

    // MARK: - 采集器：远程素材下载

    /// 采集下载：从远程 URL 取图片 → 入当前工作台素材库（「日期-描述」命名）。
    /// 图站防盗链规则五花八门，因此按 `imageDownloadReferers` 逐个 Referer 重试；
    /// 全失败时返回**人话原因**（HTTP 403 / 不是图片 / 太小 / 写盘失败）。
    func downloadCollectedImage(from url: URL, preferredName: String,
                                referer: URL?) async -> CollectDownloadResult {
        var lastReason = "下载失败"
        for attempt in Self.imageDownloadReferers(page: referer) {
            var req = URLRequest(url: url)
            req.timeoutInterval = 30
            req.setValue(Self.collectorUA, forHTTPHeaderField: "User-Agent")
            if let attempt { req.setValue(attempt, forHTTPHeaderField: "Referer") }
            switch await Self.fetchImageData(req, url: url, referer: referer) {
            case .failure(let why):
                lastReason = why
                continue                       // 换个 Referer 再试（多数失败只是防盗链）
            case .success(let data, let ext):
                guard let rel = saveImage(data, ext: ext, noteID: "", preferredName: preferredName) else {
                    return .failed("写入素材库失败")
                }
                return .saved(rel)
            }
        }
        return .failed(lastReason)
    }

    /// 采集下载（画质择优版）：按 sources 顺序尝试（原图 → Bing 大缓存 → 兜底），
    /// 谁先达到「长边 ≥ 1000px」就收；都没达到就取下载成功里最大的那张。
    /// 低分辨率会返回 note 如实说明（宁可有账，也别默默收一张糊图）。
    func downloadCollectedImageBest(sources: [URL], preferredName: String, referer: URL?,
                                    minLongSide: Int? = nil)
        async -> (result: CollectDownloadResult, pixel: CGSize?, note: String?) {
        var best: (data: Data, ext: String, pixel: CGSize)?
        var lastReason = "下载失败"
        var seen = Set<String>()
        // 「够大」的判定线：至少 1000px；用户设了分辨率底线就按底线的像素走（精确执行，不打折）
        let acceptThreshold = CGFloat(max(1000, minLongSide ?? 0))
        for src in sources where seen.insert(src.absoluteString).inserted {
            var gotSmall = false
            for attempt in Self.imageDownloadReferers(page: referer) {
                var req = URLRequest(url: src)
                req.timeoutInterval = 30
                req.setValue(Self.collectorUA, forHTTPHeaderField: "User-Agent")
                if let attempt { req.setValue(attempt, forHTTPHeaderField: "Referer") }
                switch await Self.fetchImageData(req, url: src, referer: referer) {
                case .failure(let why):
                    lastReason = why
                    continue
                case .success(let data, let ext):
                    let px = Self.imagePixelSize(data) ?? .zero
                    let longSide = max(px.width, px.height)
                    if best == nil || longSide > max(best!.pixel.width, best!.pixel.height) {
                        best = (data, ext, px)
                    }
                    if longSide >= acceptThreshold {
                        guard let rel = saveImage(data, ext: ext, noteID: "", preferredName: preferredName) else {
                            return (.failed("写入素材库失败"), nil, nil)
                        }
                        return (.saved(rel), px, nil)
                    }
                    gotSmall = true
                }
                if gotSmall { break }   // 这张能下但偏小：换下一档更大来源试试
            }
        }
        if let best {
            let px = best.pixel
            let longSide = Int(max(px.width, px.height))
            if let minR = minLongSide, longSide < minR {
                return (.failed(_L("分辨率不达标：实取 \(Int(px.width))×\(Int(px.height))，低于要求的长边 ≥\(minR)px（这条跳过）",
                                   "Below required resolution: got \(Int(px.width))×\(Int(px.height)) < ≥\(minR)px — skipped")), px, nil)
            }
            guard let rel = saveImage(best.data, ext: best.ext, noteID: "", preferredName: preferredName) else {
                return (.failed("写入素材库失败"), nil, nil)
            }
            let note = longSide > 0 && longSide < 640
                ? _L("\(preferredName)：这已经是站上最大的一档，只有 \(Int(px.width))×\(Int(px.height))（源头本身就不大）",
                     "\(preferredName): largest available is only \(Int(px.width))×\(Int(px.height))")
                : nil
            return (.saved(rel), px, note)
        }
        return (.failed(lastReason), nil, nil)
    }

    /// 图片字节的像素尺寸（ImageIO 读文件头，不解整图）
    nonisolated static func imagePixelSize(_ data: Data) -> CGSize? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as NSDictionary?,
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    /// 图片下载的 Referer 尝试序列：来源页 → 站点根 → 不带 Referer。
    /// （B 站只认站点页；微博等要根域；还有站点带 Referer 反而 403 —— 都试一遍最省事。）
    nonisolated static func imageDownloadReferers(page: URL?) -> [String?] {
        var list: [String?] = []
        if let page {
            list.append(page.absoluteString)
            if let scheme = page.scheme, let host = page.host {
                let root = "\(scheme)://\(host)/"
                if root != page.absoluteString { list.append(root) }
            }
        }
        list.append(nil)
        return list
    }

    private enum ImageFetch {
        case success(Data, String)
        case failure(String)
    }

    /// 单次图片请求 + 校验（错误页 / HTML / 占位图一律不当作图片）
    private nonisolated static func fetchImageData(_ request: URLRequest, url: URL,
                                                   referer: URL?) async -> ImageFetch {
        var req = request
        // 站点账号：登录过的站点（微博/小红书/花瓣…）带上 cookie，才拿得到原图
        if let cookie = CollectAccounts.requestCookie(for: url, referer: referer), !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        guard let (data, resp) = try? await CollectorNet.session.data(for: req) else {
            return .failure("连不上 / 超时")   // 过小多半是错误页/占位图
        }
        guard let http = resp as? HTTPURLResponse else { return .failure("响应异常") }
        guard http.statusCode == 200 else {
            let hint = http.statusCode == 403 ? "（站点防盗链）" : ""
            return .failure("HTTP \(http.statusCode)\(hint)")
        }
        guard data.count >= 2_048 else { return .failure("只有 \(data.count) 字节（疑似占位图）") }
        let mime = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        guard Self.isProbablyImage(data: data, mime: mime) else {
            return .failure(mime.isEmpty ? "不是图片（疑似网页错误页）" : "不是图片（\(mime)）")
        }
        // 扩展名优先按**字节**判定（Content-Type/URL 后缀都可能是 jpg，实际却是 WebP/AVIF）
        let ext = Self.sniffedImageFormat(data) ?? Self.imageExt(mime: mime, url: http.url ?? url)
        return .success(data, ext)
    }

    /// 采集下载：视频直链 → 入当前工作台 `source/mp4`（命名沿用「日期-描述」）。
    /// 边下边写盘（几百 MB 也不占内存）并向界面汇报进度；上限 300MB；
    /// 太小的多半是错误页/占位，直接丢弃；失败时给人话原因（界面要如实显示）。
    /// `onProgress` 在后台线程回调（界面侧自行切主线程）。
    func downloadCollectedVideo(from url: URL, preferredName: String, referer: URL?,
                                onProgress: ((DownloadProgressSample) -> Void)? = nil
    ) async -> CollectDownloadResult {
        var req = URLRequest(url: url)
        req.timeoutInterval = 90
        req.setValue(Self.collectorUA, forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }
        // 站点账号：直链常带防盗链 + 与账号权限绑定（B 站高清、微博原图…），下载也要带 cookie
        if let cookie = CollectAccounts.requestCookie(for: url, referer: referer), !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        // 临时文件名**必须带上用户看得懂的名字**：入库命名直接取自这个文件名（「日期-描述」）。
        // 用 UUID 当文件名的话，库里就会出现「09-14-collect-98C1…」这种没法认的名字。
        let safeName = Self.materialStem(preferredName)
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("collect-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let part = tmpDir.appendingPathComponent("\(safeName).part")
        let file: DownloadedFile
        do {
            file = try await ProgressDownload.run(req, to: part,
                                                  maxBytes: Int64(Self.maxCollectedVideoBytes),
                                                  onProgress: { onProgress?($0) })
        } catch let failure as ProgressDownload.Failure {
            return .failed(failure.errorDescription ?? "下载失败")
        } catch {
            return .failed("下载失败：\(error.localizedDescription)")
        }
        guard file.bytes >= 64 * 1024 else {
            return .failed("只有 \(DownloadProgressSample.sizeText(file.bytes))（疑似错误页）")
        }
        // 扩展名：先嗅探字节（ftyp / webm 头），再退回 Content-Type 与 URL 后缀
        let ext = Self.sniffedVideoFormat(url: part)
            ?? Self.videoExt(mime: file.mime, url: file.responseURL ?? url)
        let named = tmpDir.appendingPathComponent("\(safeName).\(ext)")
        try? FileManager.default.moveItem(at: part, to: named)
        // 走统一的素材入库（复制进 source/mp4 + 唯一命名），源临时文件随后删掉
        if case .assetStored(let rel) = handleExternalDrop(named, category: nil) { return .saved(rel) }
        return .failed("写入素材库失败")
    }

    static let maxCollectedVideoBytes = 300 * 1024 * 1024

    /// 视频字节嗅探：mp4/mov 的 `ftyp`、webm/mkv 的 EBML 头（防「直链后缀骗人」）。
    nonisolated static func sniffedVideoFormat(url: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 16), head.count >= 8 else { return nil }
        if head.range(of: Data("ftyp".utf8)) != nil {
            return url.pathExtension.lowercased() == "mov" ? "mov" : "mp4"
        }
        if head.prefix(4) == Data([0x1A, 0x45, 0xDF, 0xA3]) {
            return url.pathExtension.lowercased() == "mkv" ? "mkv" : "webm"
        }
        return nil
    }

    nonisolated static func videoExt(mime: String, url: URL) -> String {
        if mime.contains("webm") { return "webm" }
        if mime.contains("quicktime") { return "mov" }
        if mime.contains("matroska") { return "mkv" }
        if mime.contains("mp4") { return "mp4" }
        let e = url.pathExtension.lowercased()
        let known: Set<String> = ["mp4", "m4v", "mov", "webm", "mkv", "avi"]
        return known.contains(e) ? e : "mp4"
    }

    /// 采集下载用的浏览器 UA（图站/视频站都会看）
    nonisolated static let collectorUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    /// Content-Type / URL 后缀 → 扩展名（默认 jpg）
    nonisolated static func imageExt(mime: String, url: URL) -> String {
        if mime.contains("png") { return "png" }
        if mime.contains("gif") { return "gif" }
        if mime.contains("webp") { return "webp" }
        if mime.contains("avif") { return "avif" }
        if mime.contains("heic") || mime.contains("heif") { return "heic" }
        let urlExt = url.pathExtension.lowercased()
        let known: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "avif", "heic", "bmp", "tiff"]
        if known.contains(urlExt) { return urlExt == "jpeg" ? "jpg" : urlExt }
        return "jpg"
    }

    // MARK: - 采集：文章 / 小说 → Markdown 笔记

    /// 采集的正文（文章 / 小说）→ 工作台里的 .md 笔记（文件名 = 标题，重名自动加序号）。
    /// `folder` 有值时放进同名文件夹（小说「一章一文件」用）。返回写进工作台的相对路径。
    @discardableResult
    func saveCollectedMarkdown(_ body: String, title: String, folder: String? = nil) -> String? {
        let folderRaw = (folder ?? "").trimmed
        let folderName = folderRaw.isEmpty ? nil : Self.noteStem(folderRaw)
        let dir = folderName.map { notesDir.appendingPathComponent($0, isDirectory: true) } ?? notesDir
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let name = Workspace.uniqueName(in: dir, fileName: "\(Self.noteStem(title)).md")
            try body.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
            reloadIndex()
            return folderName.map { "\($0)/\(name)" } ?? name
        } catch {
            return nil
        }
    }

    /// 笔记文件名：汉字 / 字母 / 数字照留，常见标点保留（笔记名不参与 Markdown 引用，不必压成「-」）
    nonisolated static func noteStem(_ raw: String) -> String {
        // 冒号在 macOS 文件名里会被 Finder 显示成「/」，一并压掉
        let keep = CharacterSet(charactersIn: "-_·—~!！?？.,，;；'\"《》()（）[]【】 ")
        var s = ""
        for ch in raw {
            if ch.isLetter || ch.isNumber || keep.contains(ch.unicodeScalars.first!) {
                s.append(ch)
            } else {
                s.append("-")
            }
        }
        // 「第一部: 测试」→ 冒号压成「-」后会留下「- 」，并成空格（别在名字里留个孤零零的连字符）
        s = s.replacingOccurrences(of: #"-+\s+"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+-+"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"-{2,}"#, with: "-", options: .regularExpression)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "-_.· "))
        if s.count > 80 {
            s = String(s.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: "-_.· "))
        }
        return s.isEmpty ? _L("采集笔记", "collected") : s
    }

    /// 采集的视频 → 在工作台根维护一份「视频收藏.md」清单（标题 / 时长 / 链接 / 封面本地引用）。
    /// 不下载视频文件本体（平台直链多不可得）；封面图由调用方先行入库。
    @discardableResult
    func appendVideoFavorite(title: String, pageURL: URL, duration: String?,
                             coverRel: String?, localRel: String? = nil) -> Bool {
        let fileURL = notesDir.appendingPathComponent("视频收藏.md")
        let clean = title.replacingOccurrences(of: "|", with: "｜")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        let dur = (duration?.isEmpty == false) ? "（\(duration!)）" : ""
        let cover = coverRel.map { " · ![封面](\($0))" } ?? ""
        let local = localRel.map { " · 本地：`\($0)`" } ?? ""
        let line = "- [\(clean)](\(pageURL.absoluteString))\(dur)\(cover)\(local)\n"
        do {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                try "# 视频收藏\n\n> 由「素材采集」收录；点击标题跳转原站。\n\n".write(to: fileURL, atomically: true, encoding: .utf8)
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
            reloadIndex()
            return true
        } catch {
            return false
        }
    }

    /// 外部拖入的统一结果：笔记导入 / 素材入库 / 失败。
    enum ExternalDropResult: Equatable {
        case noteImported
        case assetStored(rel: String)
        case failed
    }

    /// 外部拖入的统一入口（窗口任意区域）：
    /// · 文本 / 笔记类（md / txt / 代码）→ 导入为笔记（沿用既有导入治理）
    /// · 其余文件（图片 / 视频 / 音频 / PDF / 压缩包…）→ **素材入库**（source/ + 「日期-描述」命名）
    @discardableResult
    func handleExternalDrop(_ url: URL, category: String?) -> ExternalDropResult {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return .failed }
        let ext = url.pathExtension.lowercased()
        if isDir.boolValue {
            return importFolder(url) > 0 ? .noteImported : .failed
        }
        if !ext.isEmpty, Self.importableTextExts.contains(ext) {
            return importDroppedFile(from: url, into: category) != nil ? .noteImported : .failed
        }
        if let rel = ingestAsset(from: url) {
            return .assetStored(rel: rel)
        }
        return .failed
    }

    /// 素材删除 → 移到废纸篓（可恢复，符合「每一步可撤销」）；返回是否成功。
    @discardableResult
    func trashAsset(_ url: URL) -> Bool {
        var resulting: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
            // 删除后引用计数缓存失效（下次扫描自然刷新）
            invalidatePreparedImages()
            return true
        } catch {
            return false
        }
    }

    /// 素材入库命名「日期-描述」（不含扩展名）：
    /// 日期取来源文件修改时间（MM-dd）；描述取原文件名主体，清洗非法字符与时间戳噪声。
    nonisolated static func materialBaseName(originalName: String, modified: Date = Date()) -> String {
        // 先取 lastPathComponent 防路径注入，再去扩展名
        let last = (originalName as NSString).lastPathComponent
        let stem = materialStem((last as NSString).deletingPathExtension)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "MM-dd"
        return "\(df.string(from: modified))-\(stem)"
    }

    /// 描述清洗：去掉路径分隔符与控制字符、时间戳样式的长数字段，压缩重复分隔符。
    nonisolated static func materialStem(_ raw: String) -> String {
        // 文件名要能安全地写进 Markdown 引用：空格、括号、引号、全角竖线等一律压成「-」，
        // 只保留字母 / 数字 / 汉字 / emoji / - _ .（否则「日期-描述」里带空格，引用必坏）
        var s = ""
        for ch in raw {
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "." {
                s.append(ch)
            } else if let scalar = ch.unicodeScalars.first, scalar.value >= 0x1F000 {
                s.append(ch)          // emoji 保留（不影响引用解析）
            } else {
                s.append("-")
            }
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
        // 10 位以上连续数字多为时间戳/随机 ID；整段删掉后若还有可读内容才采纳
        let noStamp = s.replacingOccurrences(of: #"\d{10,}"#, with: "", options: .regularExpression)
        if !noStamp.trimmingCharacters(in: CharacterSet(charactersIn: "-_. ")).isEmpty { s = noStamp }
        s = s.replacingOccurrences(of: #"[-_\s]{2,}"#, with: "-", options: .regularExpression)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
        return s.isEmpty ? "asset" : s
    }

    struct AttachmentItem: Identifiable, Equatable {
        var id: String { url.path }
        let url: URL
        let name: String
        let size: Int
        let isImage: Bool
        let mtime: Date
    }

    /// 当前文件全部附件：图片（images/ 兼容旧库）+ 文件（attachments/）
    func listAttachments(for noteID: String) -> [AttachmentItem] {
        // 工作台语义：附件面板 = 全工作台资源库扫描（source/<type>/ 全部资源，按修改时间倒序）
        Self.scanAssets(in: notesDir)
    }

    /// 扫描某个工作台的 source/<type>/ 资源（只读；按修改时间倒序）。
    static func scanAssets(in root: URL) -> [AttachmentItem] {
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"]
        var out: [AttachmentItem] = []
        let src = root.appendingPathComponent("source", isDirectory: true)
        guard let typeDirs = try? FileManager.default.contentsOfDirectory(
            at: src, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        for dir in typeDirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) {
                for url in files {
                    let s = (try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])) ?? URLResourceValues()
                    out.append(AttachmentItem(url: url, name: url.lastPathComponent,
                                              size: s.fileSize ?? 0,
                                              isImage: imageExts.contains(url.pathExtension.lowercased()),
                                              mtime: s.contentModificationDate ?? .distantPast))
                }
            }
        }
        return out.sorted { $0.mtime > $1.mtime }
    }

    /// 其他工作台（历史记录里的、非当前、且目录仍存在）。
    var otherWorkspaces: [String] {
        workspaceRoots.filter { $0 != notesDir.path }
            .filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// 从其他工作台导入素材：**复制**进当前工作台 source/<type>/，同名自动加序号；原库只读。
    /// 返回（成功数，失败数）。
    @discardableResult
    func importAssets(from urls: [URL], didImport: ((String) -> Void)? = nil) -> (ok: Int, failed: Int) {
        var ok = 0, failed = 0
        for src in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: src.path, isDirectory: &isDir), !isDir.boolValue else {
                failed += 1; continue
            }
            let dir = Workspace.ensureSourceDir(notesDir, ext: src.pathExtension)
            let name = Workspace.uniqueName(in: dir, fileName: src.lastPathComponent)
            do {
                try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent(name))
                let folder = dir.lastPathComponent
                didImport?((folder == "image" ? "img/" : "source/\(folder)/") + name)
                ok += 1
            } catch {
                failed += 1
            }
        }
        return (ok, failed)
    }

    func deleteAttachment(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// 素材引用计数：扫描**当前工作台**已缓存的笔记正文，统计每个资源文件名被多少篇笔记提到。
    /// 只读缓存（不额外扫盘）；返回文件名 → 引用篇数。
    func assetReferenceCounts(verifyOnDisk: Bool = false) -> [String: Int] {
        var counts: [String: Int] = [:]
        let normalizedNames = Set(assetNames).map { ($0, Self.normalizedMaterialName($0)) }
        guard !normalizedNames.isEmpty else { return counts }

        func countReferences(in body: String) {
            guard !body.isEmpty else { return }
            let normalized = Self.normalizedMaterialName(body)
            for (name, matchingName) in normalizedNames where !matchingName.isEmpty {
                if body.contains(name) || normalized.contains(matchingName) {
                    counts[name, default: 0] += 1
                }
            }
        }

        if verifyOnDisk {
            // 清理前取实时内容，包含超过全文缓存上限的长笔记。
            for url in Workspace.walk(notesDir) {
                let ext = url.pathExtension.lowercased()
                guard ext.isEmpty || Workspace.isEditorText(ext) else { continue }
                let id = Workspace.relativeID(url, root: notesDir)
                if id == loadedNoteID { continue }
                if let body = TextDecoding.string(contentsOf: url) { countReferences(in: body) }
            }
        } else {
            for (id, data) in fullTextCache where id != loadedNoteID {
                if let body = String(data: data, encoding: .utf8) { countReferences(in: body) }
            }
        }
        if loadedNoteID != nil { countReferences(in: workingText) }
        return counts
    }

    /// 当前工作台 source/ 下的资源文件名（供引用计数用；惰性、不缓存到磁盘）。
    var assetNames: [String] {
        listAttachments(for: "").map(\.name)
    }

    /// 笔记待办统计（卡片墙筛选用）：`open` = 未勾选数，`total` = 任务总数。
    /// 只读全文缓存，不额外扫盘；不是任务列表的笔记不入表。
    struct TodoStat: Equatable {
        let open: Int
        let total: Int
    }

    func todoStats() -> [String: TodoStat] {
        var out: [String: TodoStat] = [:]
        guard let re = try? NSRegularExpression(pattern: #"^[ \t]*[-*+][ \t]+\[([ xX])\][ \t]"#,
                                                options: [.anchorsMatchLines]) else { return out }
        for (id, data) in fullTextCache {
            guard let text = String(data: data, encoding: .utf8), text.contains("[") else { continue }
            let ns = text as NSString
            let ms = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard !ms.isEmpty else { continue }
            var open = 0
            for m in ms where ns.substring(with: m.range(at: 1)) == " " { open += 1 }
            out[id] = TodoStat(open: open, total: ms.count)
        }
        return out
    }

    // MARK: - 新建 / 删除 / 重命名

    /// 新建文件（空名）→ 根目录“无标题.md”，随后内联命名（VSCode）
    /// 同名已存在时自动加序号（无标题 (1).md…）——绝不覆盖已有文件
    func createNote() {
        guard flush() else { return }
        let createdID = Workspace.uniqueName(in: notesDir, fileName: _L("无标题", "Untitled") + ".md")
        guard writeText("", to: createdID, creating: true) else { return }
        reloadIndex()
        openNote(createdID)
    }

    /// 指定标题与目录新建（文件夹内新建）；同目录同名文件存在 → 拒绝（返回 false）
    @discardableResult
    func createNote(title: String, category: String) -> Bool {
        // 不再自动补全 .md 后缀：文件即笔记，文件名 = 输入原样（只有用户显式输入才带扩展名）
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = _L("无标题", "Untitled") }
        name = name.replacingOccurrences(of: "/", with: "-")   // 防路径越级
        let dir = category.isEmpty ? notesDir : notesDir.appendingPathComponent(category, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) else {
            return false
        }
        guard flush() else { return false }
        let id = category.isEmpty ? name : (category + "/" + name)
        guard writeText("", to: id, creating: true) else { return false }
        reloadIndex()
        openNote(id)
        return true
    }

    /// 同目录下是否存在同名文件（排除 exemptID）
    func hasDuplicateTitle(_ title: String, category: String, excluding exemptID: String? = nil) -> Bool {
        index.contains {
            $0.category == category && $0.title == title && $0.id != exemptID
        }
    }

    func renameCurrentTo(_ title: String) {
        currentTitle = title
        if let sel = loadedNoteID, let i = index.firstIndex(where: { $0.id == sel }) {
            index[i].title = title
        }
        markDirty()
    }

    /// 目录和文件移动使用同一套路径映射，避免下一次保存重建旧路径。
    private func remapFile(_ old: String, to dest: URL) {
        let newID = Workspace.relativeID(dest, root: notesDir)
        func remap(_ id: String) -> String {
            if id == old { return newID }
            return id.hasPrefix(old + "/") ? newID + String(id.dropFirst(old.count)) : id
        }
        remapBoardExcerpts(remap)
        if let previewID, remap(previewID) != previewID {
            let url = noteURL(remap(previewID))
            switch previewMedium {
            case .image: previewMedium = .image(url)
            case .video: previewMedium = .video(url)
            case nil: break
            }
        }
        if let loaded = loadedNoteID, remap(loaded) != loaded {
            loadedNoteID = remap(loaded)
            currentTitle = Workspace.title(for: noteURL(remap(loaded)))
        }
        selectedNoteID = selectedNoteID.map(remap)
        selectedNoteIDs = Set(selectedNoteIDs.map(remap))
        categoryFilter = remap(categoryFilter)
        openTabs = openTabs.map(remap)
        func remappedList(_ ids: [String]) -> [String] {
            var seen = Set<String>()
            return ids.map(remap).filter { seen.insert($0).inserted }
        }
        closedTabs = remappedList(closedTabs)
        favoriteNoteIDs = remappedList(favoriteNoteIDs)
        recentNoteIDs = remappedList(recentNoteIDs)
        persistNavigationLists()
        persistTabs()
        var seen = Set<String>()
        let order = manualOrder.map(remap).filter { seen.insert($0).inserted }
        if order != manualOrder { manualOrder = order; persistManualOrder() }
        index = index.compactMap { item in
            let id = remap(item.id)
            if id == item.id { return id == newID ? nil : item }
            fullTextCache[id] = fullTextCache.removeValue(forKey: item.id)
            return NoteIndexItem(id: id, title: Workspace.title(for: noteURL(id)), preview: item.preview,
                                 created: item.created, updated: item.updated,
                                 category: (id as NSString).deletingLastPathComponent)
        }
    }

    /// 重命名文件，同目录同名时保留原文件。
    @discardableResult
    func renameNote(_ id: String, to title: String) -> Bool {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !title.contains("/"), title != ".", title != ".." else { return false }
        let ext = noteURL(id).pathExtension
        let newName = ext.isEmpty ? title : title + "." + ext
        let dest = noteURL(id).deletingLastPathComponent().appendingPathComponent(newName)
        guard dest.path != noteURL(id).path, !FileManager.default.fileExists(atPath: dest.path) else { return false }
        do {
            try FileManager.default.moveItem(at: noteURL(id), to: dest)
        } catch {
            return false
        }
        remapFile(id, to: dest)
        reloadIndex()
        return true
    }

    @discardableResult
    func deleteNote(_ id: String) -> Bool {
        deleteNotes(ids: [id]) > 0
    }

    /// 删除当前选择集（多选优先，兜底当前打开文件）
    @discardableResult
    func deleteSelection() -> Int {
        var ids = Array(selectedNoteIDs)
        if ids.isEmpty, let cur = previewID ?? selectedNoteID { ids = [cur] }

        return deleteNotes(ids: ids)
    }

    /// 批量删除 → 全部进回收站；删除后自动选中列表下一个文件（无则清空选择）；
    /// 删除集留档供"撤销"一键恢复
    @discardableResult
    func deleteNotes(ids: [String]) -> Int {
        guard flush() else { return 0 }
        guard !ids.isEmpty else { return 0 }
        let before = filteredIndex
        let fm = FileManager.default
        var deleted = Set<String>()
        var recoverable: [DeletedPath] = []
        for id in ids where !deleted.contains(id) && validRelativePath(id) {
            let url = noteURL(id)
            do {
                var result: NSURL?
                try fm.trashItem(at: url, resultingItemURL: &result)
                deleted.insert(id)
                if let result { recoverable.append(DeletedPath(original: url, trashed: result as URL)) }
            } catch {
                showHint(_L("无法移入废纸篓：", "Cannot move to Trash: ") + url.lastPathComponent)
            }
        }
        guard !deleted.isEmpty else { return 0 }
        lastDeleted = recoverable
        if !lastDeleted.isEmpty { beginUndoToast() } else { showUndoToast = false }
        func removed(_ id: String) -> Bool {
            if deleted.contains(id) { return true }
            var folder = (id as NSString).deletingLastPathComponent
            while !folder.isEmpty && folder != "/" {
                if deleted.contains(folder) { return true }
                folder = (folder as NSString).deletingLastPathComponent
            }
            return false
        }
        let activeRemoved = loadedNoteID.map(removed) ?? false
        let selectionRemoved = selectedNoteIDs.contains(where: removed)
        selectedNoteIDs = selectedNoteIDs.filter { !removed($0) }
        if activeRemoved {
            loadedNoteID = nil
            selectedNoteID = nil
            workingText = ""
            currentTitle = ""
            lastSavedAt = nil
            setConflictResolved(fingerprint: nil)
            documentRevision &+= 1
        }
        if let previewMedium {
            switch previewMedium {
            case .image(let url), .video(let url):
                if removed(Workspace.relativeID(url, root: notesDir)) {
                    self.previewMedium = nil
                    currentTitle = loadedNoteID.map { Workspace.title(for: noteURL($0)) } ?? ""
                }
            }
        }
        openTabs.removeAll(where: removed)
        closedTabs.removeAll(where: removed)
        favoriteNoteIDs.removeAll(where: removed)
        recentNoteIDs.removeAll(where: removed)
        persistNavigationLists()
        persistTabs()
        if (activeRemoved || selectionRemoved), selectedNoteIDs.isEmpty,
           let first = before.firstIndex(where: { removed($0.id) }) {
            let next = before[first...].first { !removed($0.id) } ?? before[..<first].last { !removed($0.id) }
            if let next { selectedNoteIDs = [next.id] }
        }
        index.removeAll { removed($0.id) }
        fullTextCache = fullTextCache.filter { !removed($0.key) }
        reloadIndex()
        return deleted.count
    }

    private func validRelativePath(_ path: String) -> Bool {
        !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    private struct DeletedPath {
        let original: URL
        let trashed: URL
    }

    // MARK: - 删除撤销（浮动条）

    @ObservationIgnored
    private var lastDeleted: [DeletedPath] = []
    private(set) var showUndoToast = false
    @ObservationIgnored
    private var undoTimer: Task<Void, Never>?

    private func beginUndoToast() {
        showUndoToast = true
        undoTimer?.cancel()
        undoTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.showUndoToast = false
        }
    }

    /// 仅恢复本应用最近一次删除的项目，不覆盖删除后新建的同名文件。
    func undoDelete() {
        guard !lastDeleted.isEmpty else { return }
        let fm = FileManager.default
        var failed: [DeletedPath] = []
        var renamed = false
        for item in lastDeleted {
            let dir = item.original.deletingLastPathComponent()
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let name = Workspace.uniqueName(in: dir, fileName: item.original.lastPathComponent)
                try fm.moveItem(at: item.trashed, to: dir.appendingPathComponent(name))
                renamed = renamed || name != item.original.lastPathComponent
            } catch { failed.append(item) }
        }
        lastDeleted = failed
        undoTimer?.cancel()
        showUndoToast = false
        if !failed.isEmpty {
            showHint(_L("部分项目未能恢复，请在系统废纸篓中查看", "Some items could not be restored. Check Trash."))
        } else if renamed {
            showHint(_L("已恢复，同名项目已自动编号", "Restored with unique names"))
        } else {
            showHint(_L("已恢复", "Restored"))
        }
        loadCategories()
        reloadIndex()
    }

    // MARK: - 回收站（工作机制已按产品决策移除；签名保留，均为空转）

    struct TrashItem: Identifiable {
        var id: String { storedName }
        let storedName: String
        let noteID: String
        let title: String
        let deletedAt: Date
    }

    func listTrash() -> [TrashItem] { [] }

    @discardableResult
    func restoreTrash(_ item: TrashItem) -> Bool { false }

    func purgeTrash(_ item: TrashItem) {}

    func emptyTrash() {}

    // MARK: - 索引过滤 / 选择 / 目录（文件夹）操作

    /// 搜索过滤：标题命中优先，其次正文命中（工作台语义：全文检索缓存 = 文件内容）
    var filteredIndex: [NoteIndexItem] {
        var items = index
        if categoryFilter == "=none" {
            items = items.filter { $0.category.isEmpty }
        } else if !categoryFilter.isEmpty {
            items = items.filter { $0.category == categoryFilter }
        }
        let words = searchQuery.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return items }
        var titleHits: [NoteIndexItem] = []
        var contentHits: [NoteIndexItem] = []
        for item in items {
            let title = item.title.lowercased()
            if words.allSatisfy({ title.contains($0) }) {
                titleHits.append(item)
                continue
            }
            let path = item.id.lowercased()
            let remaining = words.filter { !path.contains($0) && !title.contains($0) }
            if remaining.isEmpty { contentHits.append(item); continue }
            let body = item.id == loadedNoteID ? workingText :
                (fullTextCache[item.id].flatMap { String(data: $0, encoding: .utf8) } ?? item.preview)
            let content = body.lowercased()
            if remaining.allSatisfy({ content.contains($0) }) { contentHits.append(item) }
        }
        return titleHits + contentHits
    }

    // MARK: - AI 本地知识库检索

    /// 为 AI 回答检索当前工作台的资料：标题权重更高，返回最多 `limit` 条（含片段）。
    /// 工作台语义：只看当前工作台（index / fullTextCache 均按工作台构建）。
    func aiKnowledgeHits(for query: String, limit: Int = 4) -> [(id: String, title: String, snippet: String)] {
        let terms = Self.searchTerms(query)
        guard !terms.isEmpty else { return [] }
        var scored: [(item: NoteIndexItem, score: Int, snippet: String)] = []
        for item in index {
            let text = fullTextCache[item.id].flatMap { String(data: $0, encoding: .utf8) } ?? item.preview
            let lower = text.lowercased()
            let titleLower = item.title.lowercased()
            var score = 0
            for t in terms {
                if titleLower.contains(t) { score += 4 }
                score += min(lower.components(separatedBy: t).count - 1, 6)
            }
            guard score > 0 else { continue }
            scored.append((item, score, Self.snippet(in: text, terms: terms)))
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.item.updated > $1.item.updated }
            .prefix(limit)
            .map { (id: $0.item.id, title: $0.item.title, snippet: $0.snippet) }
    }

    /// 查询切片：ASCII 词（≥2）+ 中文 2-gram（去重保序）
    private static func searchTerms(_ query: String) -> [String] {
        var terms: [String] = []
        var ascii = ""
        var cjk = ""
        func flushASCII() {
            defer { ascii = "" }
            if ascii.count >= 2 { terms.append(ascii.lowercased()) }
        }
        func flushCJK() {
            defer { cjk = "" }
            let chars = Array(cjk)
            guard chars.count >= 2 else { return }
            if chars.count <= 4 { terms.append(cjk) }
            for i in 0..<(chars.count - 1) { terms.append(String(chars[i...(i + 1)])) }
        }
        for ch in query {
            if ch.isASCII, ch.isLetter || ch.isNumber {
                ascii.append(ch)
                flushCJK()
            } else if ch.unicodeScalars.allSatisfy({ (0x4E00...0x9FFF).contains($0.value) }) {
                cjk.append(ch)
                flushASCII()
            } else {
                flushASCII()
                flushCJK()
            }
        }
        flushASCII()
        flushCJK()
        var seen = Set<String>()
        return terms.filter { seen.insert($0).inserted }
    }

    /// 命中片段：第一个命中位置前后各取一段，压平换行
    private static func snippet(in text: String, terms: [String], padding: Int = 90) -> String {
        var best: String.Index?
        for t in terms {
            if let r = text.range(of: t, options: .caseInsensitive) {
                if best == nil || r.lowerBound < best! { best = r.lowerBound }
            }
        }
        guard let idx = best else {
            return String(text.prefix(220)).replacingOccurrences(of: "\n", with: " ")
        }
        let start = text.index(idx, offsetBy: -padding, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(idx, offsetBy: padding * 2, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
    }

    func moveSelection(_ delta: Int) {
        let items = filteredIndex
        guard !items.isEmpty else { return }
        let cur = previewID ?? selectedNoteID
        let idx = cur.flatMap { c in items.firstIndex(where: { $0.id == c }) } ?? (delta > 0 ? -1 : items.count)
        let next = min(max(0, idx + delta), items.count - 1)
        openNote(items[next].id)
    }

    var selectedNote: NoteIndexItem? {
        index.first { $0.id == selectedNoteID }
    }

    /// 新建文件夹 = 工作台真实目录（同名拒绝）
    func createCategory(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard validRelativePath(n) else { return false }
        let dir = notesDir.appendingPathComponent(n, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: dir.path) else { return false }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch { return false }
        loadCategories()
        reloadIndex()
        return true
    }

    /// 移除空文件夹（不含 source 与点目录）
    func removeEmptyCategories() {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: notesDir, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for u in items where !u.lastPathComponent.hasPrefix(".")
            && u.lastPathComponent != "source" {
            if let contents = try? FileManager.default.contentsOfDirectory(atPath: u.path), contents.isEmpty {
                try? FileManager.default.removeItem(at: u)
            }
        }
        loadCategories()
        reloadIndex()
    }

    /// 重命名文件夹 = 物理改名（同层同名拒绝；更新索引 id 前缀）
    func renameCategory(_ id: String, to name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validRelativePath(id), validRelativePath(n), !n.contains("/") else { return false }
        let src = noteURL(id)
        let dest = src.deletingLastPathComponent().appendingPathComponent(n, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: dest.path) else { return false }
        do { try FileManager.default.moveItem(at: src, to: dest) }
        catch { return false }
        remapFile(id, to: dest)
        reloadIndex()
        loadCategories()
        return true
    }

    /// 保留内容移到根目录。rmdir 只允许删除空目录，即使并发写入也不会递归误删。
    func deleteCategory(_ id: String) {
        guard validRelativePath(id), flush() else { return }
        let dir = noteURL(id)
        guard (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false else { return }
        let fm = FileManager.default
        defer { reloadIndex(); loadCategories() }
        do {
            let children = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            var renamed = false
            for child in children {
                let name = Workspace.uniqueName(in: notesDir, fileName: child.lastPathComponent)
                let dest = notesDir.appendingPathComponent(name)
                try fm.moveItem(at: child, to: dest)
                remapFile(id + "/" + child.lastPathComponent, to: dest)
                renamed = renamed || name != child.lastPathComponent
            }
            guard Darwin.rmdir(dir.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            if categoryFilter == id { categoryFilter = "" }
            if renamed { showHint(_L("已移到根目录，同名项目已自动编号", "Moved to root with unique names")) }
        } catch {
            showHint(_L("移动未完成，未移动的内容仍在原目录", "Move incomplete. Remaining items are in the original folder."))
        }
    }

    func deleteCategoryWithContents(_ id: String) {
        guard deleteNotes(ids: [id]) == 1 else { return }
        if categoryFilter == id || categoryFilter.hasPrefix(id + "/") { categoryFilter = "" }
        loadCategories()
    }

    /// 文件夹里有多少文件（删除确认框里显示用）
    func noteCount(inCategory id: String) -> Int {
        index.filter { $0.category == id }.count
    }

    /// 移动文件到指定目录（物理移动；id 重映射）
    @discardableResult
    func assignCategory(_ noteID: String, _ catID: String) -> Bool {
        moveFile(noteID, into: catID) != nil
    }

    private func moveFile(_ id: String, into folder: String) -> String? {
        guard validRelativePath(id), folder.isEmpty || validRelativePath(folder) else { return nil }
        let src = noteURL(id)
        guard FileManager.default.fileExists(atPath: src.path) else { return nil }
        if (id as NSString).deletingLastPathComponent == folder { return id }
        let dir = folder.isEmpty ? notesDir : noteURL(folder)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let name = Workspace.uniqueName(in: dir, fileName: src.lastPathComponent)
            let dest = dir.appendingPathComponent(name)
            try FileManager.default.moveItem(at: src, to: dest)
            remapFile(id, to: dest)
            reloadIndex()
            return Workspace.relativeID(dest, root: notesDir)
        } catch {
            showHint(_L("移动失败：", "Move failed: ") + error.localizedDescription)
            return nil
        }
    }

    // MARK: - 外部修改冲突保护（C-04）

    enum ConflictResolution: Sendable {
        /// 重新载入外部版本（当前内容先写入历史快照）
        case reload
        /// 保留我的内容（外部版本先写入历史快照，再覆盖写盘）
        case keepMine
        /// 稍后处理：自动保存暂停，退出/切换时另存副本
        case later
    }

    /// 当前磁盘指纹（MD5(文件数据)）；文件缺失返回 nil
    private func currentFileFingerprint(_ id: String) -> String? {
        guard let data = try? Data(contentsOf: noteURL(id)) else { return nil }
        return Self.md5hex(data)
    }

    nonisolated static func md5hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// reloadIndex 收尾调用：对比已打开文件的磁盘指纹，外部改写 → 首次弹提示
    private func detectExternalConflict(diskFingerprint: String?) {
        guard let id = loadedNoteID else { return }
        guard let disk = diskFingerprint,
              let known = loadedExternalFingerprint,
              known != disk else { return }
        // 自己这份没有未保存改动 → 直接静默载入磁盘版本。
        // 否则「外部工具/另一处写了一下文件」会把编辑器永久卡在冲突态（自动保存停摆）。
        if !dirty {
            if let (note, fingerprint) = ioQueue.sync(execute: { readNoteWithFingerprint(id) }) {
                loadedExternalFingerprint = fingerprint
                workingText = note.content
                currentTitle = Workspace.title(for: noteURL(id))
                documentRevision &+= 1
                showHint(_L("文件在外部被修改，已自动载入磁盘版本",
                            "File changed on disk — reloaded automatically"))
            }
            return
        }
        // 有未保存改动 → 以编辑器内容为准（外部版本先写历史快照），不弹任何冲突框：
        // 用户要求"不要提示框"，而且编辑器里的内容是用户当下正在写的东西。
        resolveExternalConflict(.keepMine)
    }

    /// 用户选择后的处理入口（三选）
    func resolveExternalConflict(_ choice: ConflictResolution) {
        guard let id = loadedNoteID else {
            externalConflict = false
            conflictHandled = false
            return
        }
        switch choice {
        case .reload:
            guard let (note, fingerprint) = ioQueue.sync(execute: { readNoteWithFingerprint(id) }) else {
                showHint(_L("无法读取外部版本，已保留当前编辑", "Cannot read the external version. Edits kept."))
                return
            }
            do {
                if dirty { try ioQueue.sync { try snapshotNote(id, draft: workingText) } }
            } catch {
                showHint(_L("无法备份草稿，已取消重新载入", "Draft backup failed. Reload cancelled."))
                return
            }
            autosaveTask?.cancel()
            workingText = note.content
            currentTitle = note.title
            documentRevision &+= 1
            dirty = false
            saveError = nil
            setConflictResolved(fingerprint: fingerprint)
            reloadIndex()
        case .keepMine:
            // 外部版本先进快照，我的内容写盘（外部内容在版本中可找回）
            guard writeText(workingText, to: id) else { return }
            autosaveTask?.cancel()
            saveError = nil
            dirty = false
            lastSavedAt = Date()
            setConflictResolved(fingerprint: currentFileFingerprint(id))
            reloadIndex()
        case .later:
            conflictHandled = true
            showHint(_L("文件已被外部修改：自动保存已暂停，请处理冲突或另存副本", "File was modified externally: autosave is paused. Please resolve the conflict or save a copy."))
        }
        externalConflict = false
    }

    /// 重新打开冲突处理弹窗（状态栏入口）
    func reopenConflictPrompt() {
        guard loadedNoteID != nil else { return }
        externalConflict = true
    }

    private func setConflictResolved(fingerprint: String?) {
        loadedExternalFingerprint = fingerprint
        externalConflict = false
        conflictHandled = false
    }

    /// AI 文件代理：写入后同步（打开中的文件 → 即时上屏；否则刷新索引）
    func agentDidWriteFile(_ id: String) {
        guard id == loadedNoteID else {
            reloadIndex()
            return
        }
        if let note = ioQueue.sync(execute: { readNote(id) }) {
            workingText = note.content
            currentTitle = note.title
            dirty = false
            documentRevision += 1
        }
        loadedExternalFingerprint = currentFileFingerprint(id)
        reloadIndex()
    }

    /// AI 文件代理：当前文件被改名/移动 → 编辑器切换到新路径
    func reopenAs(_ id: String) {
        guard loadedNoteID != nil else { return }
        closeTab(loadedNoteID ?? "")
        openNote(id)
    }
    // MARK: - 历史版本

    struct VersionInfo: Identifiable {
        var id: String { ts }
        let ts: String
        let updated: String
        let size: Int
    }

    func listVersions(_ noteID: String) -> [VersionInfo] {
        let safeID = noteID.replacingOccurrences(of: "/", with: "__")
        let dir = notesDir.appendingPathComponent(".versions/\(safeID)", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "md" }.compactMap { f in
            let ts = f.deletingPathExtension().lastPathComponent
            let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return VersionInfo(ts: ts, updated: ts, size: size)
        }.sorted { $0.ts > $1.ts }
    }

    func versionNote(_ noteID: String, _ ts: String) -> Note? {
        let safeID = noteID.replacingOccurrences(of: "/", with: "__")
        let url = notesDir.appendingPathComponent(".versions/\(safeID)/\(ts).md")
        guard let content = TextDecoding.string(contentsOf: url) else { return nil }
        return Note(id: noteID, title: Workspace.title(for: noteURL(noteID)), content: content)
    }

    @discardableResult
    func restoreVersion(_ noteID: String, _ ts: String) -> Bool {
        guard let v = versionNote(noteID, ts), flush(), writeText(v.content, to: noteID) else { return false }
        if loadedNoteID == noteID {
            workingText = v.content
            currentTitle = v.title
            dirty = false
            saveError = nil
            lastSavedAt = Date()
            documentRevision &+= 1
            setConflictResolved(fingerprint: Self.md5hex(Data(v.content.utf8)))
        }
        reloadIndex()
        return true
    }

    // MARK: - 预览图片内联

    /// 预览前把文件目录内的相对路径图片转成 data URL。
    /// WebKit 的 file:// 授权只覆盖 bundle（loadFileURL allowingReadAccessTo 范围），
    /// 跨目录读取 file:// 图片会被拦截 —— 内联一次到位且离线可用。
    private let maxInlineSize = 5 * 1024 * 1024

    /// dataURL 缓存：key=相对路径，mtime 未变则复用 —— 避免打字时每 180ms 重读大图。
    /// LRU 上限 24 张（防无界驻留 → Web Content 内存）。
    @ObservationIgnored
    private var imageInlineCache: [String: (mtime: Date?, dataURL: String)] = [:]
    @ObservationIgnored
    private var imageLRUOrder: [String] = []
    /// 巨幅旧素材的派生裁剪在后台完成；避免主线程首次预览时解码 9999×9999 原图。
    @ObservationIgnored
    private var pendingLocalImagePreparation: Set<String> = []
    @ObservationIgnored
    private var checkedLocalImagePreparation: Set<String> = []

    func inlinePreviewImages(_ md: String) -> String {
        guard let re = ImgInline.re, md.contains("](") else { return md }
        let ns = md as NSString
        let matches = re.matches(in: md, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return md }
        var result = md
        for m in matches.reversed() {
            let src = ns.substring(with: m.range(at: 2))
            if let dl = cachedDataURL(for: src) {
                replaceImages(src: src, dataURL: dl, result: &result)
            }
        }
        // 远程图（http/https）：命中缓存即替换，未命中的则后台下载
        return inlineRemoteImages(result)
    }

    /// 本地图片 → dataURL（mtime 缓存 + 重采样 + LRU 24）
    func cachedDataURL(for src: String) -> String? {
        cachedDataURL(for: src, allowAsyncPreparation: true)
    }

    private func cachedDataURL(for src: String, allowAsyncPreparation: Bool) -> String? {
        guard let sourceURL = resolvedImageURL(for: src) else { return nil }
        let preparedURL = ImageContentCropper.preparedURLIfCached(for: sourceURL)
        if preparedURL == nil, ImageContentCropper.mightNeedPreparation(for: sourceURL) {
            let preparationKey = localImagePreparationKey(for: sourceURL)
            if !checkedLocalImagePreparation.contains(preparationKey) {
                if allowAsyncPreparation {
                    scheduleLocalImagePreparation(for: src, sourceURL: sourceURL, key: preparationKey)
                    return nil
                }
            }
        }
        let url = preparedURL ?? sourceURL
        let mtime = try? sourceURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let hit = imageInlineCache[src], hit.mtime == mtime { return hit.dataURL }
        if mtime == nil && !FileManager.default.fileExists(atPath: url.path) { return nil }
        guard let data = try? Data(contentsOf: url), data.count < maxInlineSize,
              // 现存素材也可能是「WebP 字节 + .jpg 名字」：按字节定 MIME，
              // 否则 WebView 会拿 jpeg 解码 WebP → 图裂/显示不全
              let mime = Self.sniffedMime(data, fallbackPath: src) else { return nil }
        let payload = Self.balancedImageData(data, mime: mime)
        let dataURL = "data:\(mime);base64,\(payload.base64EncodedString())"
        imageInlineCache[src] = (mtime, dataURL)
        imageLRUOrder.append(src)
        while imageLRUOrder.count > 24 { imageInlineCache.removeValue(forKey: imageLRUOrder.removeFirst()) }
        return dataURL
    }

    private func localImagePreparationKey(for url: URL) -> String {
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate?.timeIntervalSince1970) ?? 0
        return "\(url.path)|\(mtime)"
    }

    private func scheduleLocalImagePreparation(for src: String, sourceURL: URL, key: String) {
        guard pendingLocalImagePreparation.insert(key).inserted else { return }
        Task { [weak self] in
            _ = await ImageContentCropper.preparedURL(for: sourceURL)
            guard let self else { return }
            self.pendingLocalImagePreparation.remove(key)
            self.checkedLocalImagePreparation.insert(key)
            self.imageInlineCache.removeValue(forKey: src)
            self.preparedMD = nil
            guard let dataURL = self.cachedDataURL(for: src, allowAsyncPreparation: false),
                  self.imageRegistry[src] != dataURL else { return }
            self.imageRegistry[src] = dataURL
            self.imageRegistryVersion += 1
        }
    }

    /// 解析 Markdown 图片引用：
    /// - 绝对路径 / file:// → 原路径
    /// - 工作台相对路径 → notesDir 下
    /// - 仅文件名 / img/... / source/img/... → 依次在 source/image、source/img、images 中查找
    func resolvedImageURL(for src: String) -> URL? {
        let decoded = (src.removingPercentEncoding ?? src)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decoded.isEmpty else { return nil }

        if decoded.hasPrefix("file://"), let url = URL(string: decoded), url.isFileURL {
            return url
        }
        if decoded.hasPrefix("/") {
            return URL(fileURLWithPath: decoded)
        }

        var relative = decoded
        if relative.hasPrefix("img/") {
            relative = "source/image/" + relative.dropFirst(4)
        } else if relative.hasPrefix("source/img/") {
            relative = "source/image/" + relative.dropFirst("source/img/".count)
        }
        let direct = notesDir.appendingPathComponent(relative)
        if FileManager.default.fileExists(atPath: direct.path) { return direct }

        let fileName = (decoded as NSString).lastPathComponent
        guard !fileName.isEmpty else { return nil }
        for dirName in ["source/image", "source/img", "images"] {
            let dir = notesDir.appendingPathComponent(dirName, isDirectory: true)
            let candidate = dir.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            // 旧笔记容错：文件名里的空格/全角符号/编码差异（如「｜ vs |」「(2) vs %282%29」）
            // 会让精确查找失败 —— 归一化后唯一命中就直接用，老引用不用改文本也能显示。
            if let fuzzy = Self.fuzzyImageMatch(fileName: fileName, in: dir) { return fuzzy }
        }
        return nil
    }

    /// 归一化文件名：百分号解码 + 全角/半角折叠 + 去掉空格与常见分隔符/括号差异 + 小写
    nonisolated static func normalizedMaterialName(_ name: String) -> String {
        var t = name.removingPercentEncoding ?? name
        t = t.folding(options: [.widthInsensitive, .caseInsensitive], locale: nil)
        t = t.replacingOccurrences(of: #"[\s\-_()\[\]{}「」『』【】'\"“”‘’]+"#,
                                   with: "", options: .regularExpression)
        return t.lowercased()
    }

    /// 在目录里找与目标文件名「归一化后相同」的文件；多个命中时取名字最短的
    nonisolated static func fuzzyImageMatch(fileName: String, in dir: URL) -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
        let target = normalizedMaterialName(fileName)
        guard !target.isEmpty else { return nil }
        let hits = files.filter { normalizedMaterialName($0.lastPathComponent) == target }
        return hits.min { $0.lastPathComponent.count < $1.lastPathComponent.count }
    }

    /// Markdown 链接目标只转义会截断解析的字符；中文文件名保持可读。
    nonisolated static func markdownImageReference(_ fileName: String) -> String {
        fileName
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: " ", with: "%20")
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
            .replacingOccurrences(of: "#", with: "%23")
    }

    // MARK: - 图片注册表（渲染性能：文本不内联，data URL 只随版本增量下发一次）

    /// 注册表：相对路径 → dataURL（本地图 + 已缓存远程图）
    @ObservationIgnored
    private(set) var imageRegistry: [String: String] = [:]
    /// 注册表版本：变化时 PreviewView 增量下发新条目（每帧渲染只传 markdown 原文）
    private(set) var imageRegistryVersion = 0

    // MARK: - 主题字体（随主题包加载，无用户字体库）

    /// 字体注册表：家族名 → data URL（预览 @font-face；WebContent 进程读不到宿主注册的字体）
    private(set) var fontRegistry: [String: String] = [:]
    /// 注册表版本：变化时 PreviewView 增量下发（同图片注册表机制）
    private(set) var fontRegistryVersion = 0

    /// 当前主题字体：注册 + 重建 data URL 注册表。
    func loadThemeFonts() {
        var reg: [String: String] = [:]
        // 插件主题自带字体：进程注册 + 推送 WebContent（预览 @font-face）。
        if let theme = PluginManager.shared.enabledTheme() {
            for f in [theme.uiFont, theme.codeFont, theme.displayFont].compactMap({ $0 }) {
                let url = URL(fileURLWithPath: f.file)
                ThemeFonts.register(url)
                if let dataURL = ThemeFonts.dataURL(for: url) { reg[f.family] = dataURL }
            }
        }
        if reg != fontRegistry {
            fontRegistry = reg
            fontRegistryVersion += 1
        }
    }

    /// 当前插件主题声明的字体注册到进程（编辑器 NSFont 解析需要）。
    private func registerActiveThemeFonts() {
        guard let theme = PluginManager.shared.enabledTheme() else { return }
        for f in [theme.uiFont, theme.codeFont, theme.displayFont].compactMap({ $0 }) {
            ThemeFonts.register(URL(fileURLWithPath: f.file))
        }
    }

    /// 收集当前 md 的图像到注册表；未缓存远程图触发下载。不改动文本。
    @discardableResult
    func prepareImageRegistry(_ md: String) -> Int {
        // 幂等短路（纯收益）：previewPane 每次 body 求值都调本方法 —— 同一 md 直接返回，
        // 省下整串图片正则扫描 + 每张图的磁盘 stat。所有会影响图片状态的路径都会
        // 显式 `invalidatePreparedImages()`（远程下载完成 / FS 外部变更），行为零差异。
        if preparedMD == md { return imageRegistryVersion }
        guard let re = ImgInline.re, md.contains("](") else { return imageRegistryVersion }
        preparedMD = md
        let ns = md as NSString
        let matches = re.matches(in: md, range: NSRange(location: 0, length: ns.length))
        var changed = false
        for m in matches {
            var src = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            // Markdown 可选 title（path "标题"）→ 只保留路径部分；路径里的普通空格保留（老笔记）
            if let r = src.range(of: #"\s+["“'‘]"#, options: .regularExpression) {
                src = String(src[src.startIndex..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            guard src.hasSuffix(".png") || src.hasSuffix(".jpg") || src.hasSuffix(".jpeg")
                || src.hasSuffix(".gif") || src.hasSuffix(".webp") || src.hasSuffix(".heic") || src.hasSuffix(".bmp")
                || src.hasSuffix(".tiff") || src.hasSuffix(".tif") else { continue } // 媒体/文档交给 JS 处理
            if let dl = cachedDataURL(for: src) {
                if imageRegistry[src] != dl { imageRegistry[src] = dl; changed = true }
            }
        }
        // 远程
        if let re2 = try? NSRegularExpression(pattern: #"!\[[^\]]*\]\((https?://[^)\s]+)\)"#) {
            let ms = re2.matches(in: md, range: NSRange(location: 0, length: ns.length))
            var pending: [String] = []
            for m in ms {
                let u = ns.substring(with: m.range(at: 1))
                if let dl = remoteDataURL(for: u) {
                    if imageRegistry[u] != dl { imageRegistry[u] = dl; changed = true }
                } else {
                    pending.append(u)
                }
            }
            scheduleRemoteDownloads(pending)
        }
        if changed {
            imageRegistryVersion += 1
        }
        return imageRegistryVersion
    }

    /// 图片瘦身：宽 >1600px 时重采样到 1600（非透明转 JPEG q0.8；透明保 PNG）。
    /// 编码走 CGImageDestination；三级回退（缩略编码 → 原图编码 → 原始数据），任何环境都返回有效图像字节。
    nonisolated static func balancedImageData(_ data: Data, mime: String) -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return data }
        let maxW = 1600
        let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let width = (info?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let alpha = (info?[kCGImagePropertyHasAlpha] as? Bool) ?? false

        if width > maxW {
            let opts = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxW,
            ] as CFDictionary
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts),
               let encoded = encodeCG(cg, jpeg: !alpha) {
                return encoded
            }
        } else if data.count > 2_500_000, !alpha {
            if let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
               let encoded = encodeCG(cg, jpeg: true) {
                return encoded
            }
        }
        // 末级：原图不允许回退丢失 → 返回原始字节
        if data.count > 0, CGImageSourceCreateImageAtIndex(src, 0, nil) != nil {
            return data
        }
        return data
    }

    /// CGImage → JPEG/PNG（CoreGraphics Destination；失败返回 nil 由调用方回退）
    nonisolated static func encodeCG(_ cg: CGImage, jpeg: Bool) -> Data? {
        let out = NSMutableData()
        let type = jpeg ? UTType.jpeg : UTType.png
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        let props: [CFString: Any] = jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.8] : [:]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out.length > 0 ? out as Data : nil
    }

    private func replaceImages(src: String, dataURL: String, result: inout String) {
        // 引用形如 ![...](src)，把 src 整体替换为 dataURL（双引号形式也在覆盖范围）。
        // title="img:<src>" 保留原始相对路径：预览点击 → JS 读 title 回传宿主打开原图（C-06）。
        result = result.replacingOccurrences(
            of: "](\(src))", with: "](\(dataURL) \"img:\(src)\")",
            options: .literal)
    }

    // MARK: - 远程图片（http(s) 引用：下载 → dataURL 缓存 → 版本号触发重渲染）

    @ObservationIgnored
    private var remoteURLData: [String: String] = [:]
    @ObservationIgnored
    private var remoteLRUOrder: [String] = []
    private(set) var imageCacheVersion = 0
    @ObservationIgnored
    private let remoteQueue = DispatchQueue(label: "marknote.remote", qos: .utility)
    private let remoteMax = 32

    private var remoteCacheDir: URL {
        notesDir.appendingPathComponent("assets/.cache", isDirectory: true)
    }

    /// 内联时对远程图：有缓存直接替换；否则发起后台下载（下载完成 → 版本号+1 → 预览自动重渲染）
    func inlineRemoteImages(_ md: String) -> String {
        guard let re = try? NSRegularExpression(pattern: #"!\[[^\]]*\]\((https?://[^)\s]+)\)"#) else { return md }
        let ns = md as NSString
        let matches = re.matches(in: md, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return md }
        var result = md
        var pending: [String] = []
        for m in matches.reversed() {
            let urlStr = ns.substring(with: m.range(at: 1))
            if let dl = remoteDataURL(for: urlStr) {
                result = result.replacingOccurrences(of: "](\(urlStr))", with: "](\(dl) \"img:\(urlStr)\")", options: .literal)
                pending.append(urlStr)
            }
        }
        scheduleRemoteDownloads(pending)
        return result
    }

    private func remoteDataURL(for urlString: String) -> String? {
        if let hit = remoteURLData[urlString] { return hit }
        let file = remoteCacheDir.appendingPathComponent(Self.md5name(urlString))
        guard let data = try? Data(contentsOf: file), data.count <= 8 * 1024 * 1024 else { return nil }
        let mime = Self.mimeType(for: urlString) ?? "image/png"
        let payload = Self.balancedImageData(data, mime: mime)
        let dl = "data:\(mime);base64,\(payload.base64EncodedString())"
        remoteURLData[urlString] = dl
        remoteLRUOrder.append(urlString)
        while remoteLRUOrder.count > 16 { remoteURLData.removeValue(forKey: remoteLRUOrder.removeFirst()) }
        return dl
    }

    private func scheduleRemoteDownloads(_ urls: [String]) {
        guard !urls.isEmpty else { return }
        var newOnes: [String] = []
        for u in urls.prefix(remoteMax) where remoteURLData[u] == nil {
            if !FileManager.default.fileExists(atPath: remoteCacheDir.appendingPathComponent(Self.md5name(u)).path) {
                newOnes.append(u)
            }
        }
        guard !newOnes.isEmpty else { return }
        remoteQueue.async { [weak self] in
            guard let self else { return }
            let semaphore = DispatchSemaphore(value: 4)
            for u in newOnes {
                semaphore.wait()
                guard let url = URL(string: u) else {
                    semaphore.signal()
                    continue
                }
                URLSession.shared.dataTask(with: url) { data, response, _ in
                    defer { semaphore.signal() }
                    guard let data, data.count <= 8 * 1024 * 1024,
                          let status = response as? HTTPURLResponse, status.statusCode == 200 else { return }
                    let mime = Self.mimeType(for: u) ?? "image/png"
                    let dl = "data:\(mime);base64,\(data.base64EncodedString())"
                    self.ioQueue.sync {
                        try? FileManager.default.createDirectory(at: self.remoteCacheDir, withIntermediateDirectories: true)
                        try? data.write(to: self.remoteCacheDir.appendingPathComponent(Self.md5name(u)), options: .atomic)
                    }
                    // 主线程登记并触发预览重渲染（本轮渲染将替换为 dataURL）；
                    // LRU：远程图最多驻留 16 张（>16 张时新图不被内联，避免无界增长）
                    DispatchQueue.main.async {
                        let payload = NotesStore.balancedImageData(data, mime: mime)
                        let slimURL = "data:\(mime);base64,\(payload.base64EncodedString())"
                        self.remoteURLData[u] = slimURL
                        self.imageCacheVersion += 1
                        self.invalidatePreparedImages() // 远程图就绪 → 下次 prepare 需重扫入库
                    }
                }.resume()
            }
        }
    }

    /// 远程图磁盘缓存文件（预览点击 remote 图 → 本端放大走缓存文件）
    func remoteCachedFileURL(for urlString: String) -> URL? {
        let f = remoteCacheDir.appendingPathComponent(Self.md5name(urlString))
        return FileManager.default.fileExists(atPath: f.path) ? f : nil
    }

    nonisolated static func md5name(_ s: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".img"
    }

    nonisolated static func mimeType(for path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
                "gif": "image/gif", "webp": "image/webp", "heic": "image/heic",
                "bmp": "image/bmp", "tiff": "image/tiff", "tif": "image/tiff"][ext]
    }

    /// 从**字节**判断图片格式（扩展名 / Content-Type 都可能骗人：
    /// 公开图站常返回 WebP / AVIF，却挂着 .jpg 名字或 application/octet-stream）。
    nonisolated static func sniffedImageFormat(_ data: Data) -> String? {
        func has(_ bytes: [UInt8], at offset: Int = 0) -> Bool {
            guard data.count >= offset + bytes.count else { return false }
            let start = data.index(data.startIndex, offsetBy: offset)
            let end = data.index(start, offsetBy: bytes.count)
            return Array(data[start..<end]) == bytes
        }
        if has([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        if has([0xFF, 0xD8, 0xFF]) { return "jpg" }
        if has([0x47, 0x49, 0x46, 0x38]) { return "gif" }
        if has([0x52, 0x49, 0x46, 0x46]) && has([0x57, 0x45, 0x42, 0x50], at: 8) { return "webp" }
        if has([0x42, 0x4D]) { return "bmp" }
        if has([0x49, 0x49, 0x2A, 0x00]) || has([0x4D, 0x4D, 0x00, 0x2A]) { return "tiff" }
        if has([0x66, 0x74, 0x79, 0x70], at: 4) {          // ISO-BMFF：avif / heic / heif
            guard data.count >= 12 else { return nil }
            let start = data.index(data.startIndex, offsetBy: 8)
            let end = data.index(start, offsetBy: 4)
            let brand = String(decoding: data[start..<end], as: UTF8.self).lowercased()
            if brand.hasPrefix("avif") || brand.hasPrefix("avis") { return "avif" }
            if brand.hasPrefix("heic") || brand.hasPrefix("heix") || brand.hasPrefix("mif1") { return "heic" }
        }
        return nil
    }

    /// 字节嗅探失败再按扩展名兜底
    nonisolated static func sniffedMime(_ data: Data, fallbackPath: String? = nil) -> String? {
        if let f = sniffedImageFormat(data) {
            return ["png": "image/png", "jpg": "image/jpeg", "gif": "image/gif",
                    "webp": "image/webp", "avif": "image/avif", "heic": "image/heic",
                    "bmp": "image/bmp", "tiff": "image/tiff"][f]
        }
        return fallbackPath.flatMap { mimeType(for: $0) }
    }

    /// 采集下载的字节是不是图片：字节认出来（可靠）或 Content-Type 明说是图片（可信度次之）。
    /// HTML 错误页 / 防盗链提示页一律拒绝 —— 存下来只会变成一张坏图。
    nonisolated static func isProbablyImage(data: Data, mime: String) -> Bool {
        if sniffedImageFormat(data) != nil { return true }
        if mime.hasPrefix("image/") { return true }
        // 文本开头（HTML/JSON）几乎可以断定不是图片
        if let head = String(data: data.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           head.hasPrefix("<!doctype") || head.hasPrefix("<html") || head.hasPrefix("{") || head.hasPrefix("<") {
            return false
        }
        return false
    }

    // MARK: - 轻提示（非模态：任意点击/自动消失）
    // hintMessage 声明在顶部状态区；此处仅 token/计时。

    @ObservationIgnored
    private(set) var hintToken = 0
    @ObservationIgnored
    private var hintTask: Task<Void, Never>?

    func showHint(_ text: String) {
        showStatus(text)
    }

    /// 非模态反馈，点击消息或等待 3.5 秒关闭。
    func showStatus(_ text: String) {
        hintMessage = text
        hintToken += 1
        hintTask?.cancel()
        hintTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.hintMessage = nil
        }
    }

    func hideHint() {
        hintTask?.cancel()
        hintMessage = nil
    }

    // MARK: - 主题

    /// 主题变更计数器：UserDefaults 不触发 SwiftUI，view 读它感知主题切换
    private(set) var themeVersion = 0

    /// 切换主题：持久化 + themeVersion 递增（ContentView 以 .id 整体重建，深浅/色调生效）
    func setTheme(_ t: Theme) {
        UserDefaults.standard.set(t.rawValue, forKey: "theme")
        // 内置主题与插件主题是同一个“全局主题”选择：选内置主题即退出插件主题。
        PluginManager.shared.setTheme("")
        themeVersion += 1
    }

    /// 选择插件主题：与晨曦/夜航者共用同一全局外观链路。
    func setPluginTheme(_ id: String) {
        PluginManager.shared.setTheme(id)
        lastSyncedPluginThemeID = PluginManager.shared.enabledTheme()?.id
        registerActiveThemeFonts()
        loadThemeFonts()
    }

    /// 统一主题选择入口：内置与插件主题同级，选择任一项都会替换当前全局主题。
    func selectThemeOption(_ id: String) {
        if id.hasPrefix("plugin:") {
            setPluginTheme(String(id.dropFirst("plugin:".count)))
        } else if id.hasPrefix("builtin:"),
                  let theme = Theme(rawValue: String(id.dropFirst("builtin:".count))) {
            setTheme(theme)
        }
    }

    // MARK: - 多工作台（历史目录列表：切换/移除）

    /// 历史工作台目录（首项 = 最近一次；自动去重）
    private(set) var workspaceRoots: [String] = []

    private static let rootsKey = "workspaceRoots"

    /// 记入历史（去重、置顶、持久化）
    private func rememberWorkspace(_ path: String) {
        workspaceRoots.removeAll { $0 == path }
        workspaceRoots.insert(path, at: 0)
        if workspaceRoots.count > 8 { workspaceRoots = Array(workspaceRoots.prefix(8)) }
        if let data = try? JSONEncoder().encode(workspaceRoots) {
            UserDefaults.standard.set(data, forKey: Self.rootsKey)
        }
    }

    /// 切换到历史工作台（不存在的目录自动剔除）
    func switchWorkspace(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else {
            workspaceRoots.removeAll { $0 == path }
            showHint(_L("工作台目录不存在：\(path)", "Workspace directory does not exist: \(path)"))
            return
        }
        guard path != notesDir.path, flush() else { return }
        undoTimer?.cancel()
        showUndoToast = false
        lastDeleted = []
        persistTabs()
        loadedNoteID = nil
        selectedNoteID = nil
        selectedNoteIDs = []
        openTabs = []
        previewMedium = nil
        workingText = ""
        currentTitle = ""
        searchQuery = ""
        categoryFilter = ""
        lastSavedAt = nil
        saveError = nil
        index = []
        fullTextCache = [:]
        scanMeta = [:]
        documentRevision &+= 1
        pendingFill = nil
        notesDir = URL(fileURLWithPath: path, isDirectory: true)
        PluginManager.shared.scan(workspaceDir: notesDir)
        restoreNavigationLists()
        restoreTabs()
        loadCategories()
        showHint(_L("已切换工作台", "Workspace switched"))
    }

    /// 从历史移除（当前在使用中的目录不允许移除）
    func removeWorkspace(_ path: String) {
        guard path != notesDir.path else { return }
        workspaceRoots.removeAll { $0 == path }
        if let data = try? JSONEncoder().encode(workspaceRoots) {
            UserDefaults.standard.set(data, forKey: Self.rootsKey)
        }
    }

    // MARK: - 目录选择

    /// 弹出面板切换文件目录（工作台语义：历史目录记忆 + 可多工作台）
    // MARK: - 工作台 source 子库初始化（切换 / 新建时按需创建）

    /// 切换/新建工作台后，若还没有 source/ 目录 → 弹出子库勾选（UI 层呈现；每个目录只问一次）
    var pendingSourceSetup = false
    @ObservationIgnored private var sourcePromptedRoot: String?

    /// 可勾选的 source 子库（按素材类型归类；与 Workspace.ensureSourceDir 的命名一致）
    static let sourceSubLibs: [(id: String, title: String)] = [
        ("image", "图片 img"), ("mp4", "视频 mp4"), ("mp3", "音频 mp3"),
        ("pdf", "PDF"), ("chm", "CHM"), ("excel", "Excel"), ("csv", "CSV")
    ]

    func maybeOfferSourceSetup() {
        guard sourcePromptedRoot != notesDir.path else { return }
        let src = notesDir.appendingPathComponent("source", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: src.path) else { return }
        sourcePromptedRoot = notesDir.path
        pendingSourceSetup = true
    }

    func confirmSourceSetup(_ selected: [String]) {
        for name in selected {
            try? FileManager.default.createDirectory(
                at: notesDir.appendingPathComponent("source/\(name)", isDirectory: true),
                withIntermediateDirectories: true)
        }
        pendingSourceSetup = false
        loadCategories()
    }

    func dismissSourceSetup() { pendingSourceSetup = false }

    func chooseNotesDirectory() {
        flush()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = _L("选择文件目录（可以直接选 start 项目的 notes 目录）", "Choose a folder for your files (you can directly select the notes directory of the start project)")
        panel.directoryURL = notesDir
        if panel.runModal() == .OK, let url = panel.url {
            switchWorkspace(url.path)
        }
    }

    // MARK: - 外部文件变更监听（start 端或 Finder 修改同一目录时即时刷新）

    /// 每 60s 心率校验 watch 是否仍有效（fd 失效时重链）
    @ObservationIgnored
    private var watchHeartbeat: Timer?

    private func startWatch() {
        watchSource?.cancel()
        // 心跳：watch fd 失效时（目录被整体移动等）每 60s 兜底重链
        watchHeartbeat?.invalidate()
        watchHeartbeat = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self, let src = self.watchSource else {
                DispatchQueue.main.async { self?.reloadIndex() }
                return
            }
            if src.isCancelled {
                DispatchQueue.main.async {
                    self.startWatch()
                    self.reloadIndex()
                }
            }
        }
        let fd = open(notesDir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete], queue: ioQueue)
        src.setEventHandler { [weak self] in
            self?.reloadWorkItem?.cancel()
            let item = DispatchWorkItem { self?.reloadIndex() }
            self?.reloadWorkItem = item
            self?.ioQueue.asyncAfter(deadline: .now() + 0.5, execute: item)
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        watchSource = src
    }
}

extension NotesStore {
    private var boardsFile: URL { notesDir.appendingPathComponent(".inspiration-boards.json") }

    func captureExcerpt(_ selection: NSRange, body: String) {
        guard let noteID = loadedNoteID, body == workingText,
              let excerpt = BoardExcerpt(noteID: noteID, body: body, selection: selection) else {
            showHint(_L("请先选中一段正文", "Select text to capture"))
            return
        }
        do {
            var value = try BoardCollection.load(boardsFile)
            let i = value.index
            let name = value.boards[i].name
            if value.boards[i].cards.contains(where: { $0.excerpt == excerpt }) {
                showHint(_L("这段摘录已在「\(name)」", "Already in “\(name)”"))
                return
            }
            var card = InspirationBoard.Card.text()
            card.excerpt = excerpt
            value.boards[i].cards.append(card)
            try JSONEncoder().encode(value).write(to: boardsFile, options: .atomic)
            showHint(_L("已摘录到「\(name)」", "Captured in “\(name)”"))
        } catch {
            showHint(_L("摘录保存失败，原笔记未改动", "Could not save excerpt. Note unchanged."))
        }
    }

    private func remapBoardExcerpts(_ remap: (String) -> String) {
        guard FileManager.default.fileExists(atPath: boardsFile.path) else { return }
        do {
            var value = try BoardCollection.load(boardsFile)
            var changed = false
            for i in value.boards.indices {
                for j in value.boards[i].cards.indices {
                    guard let old = value.boards[i].cards[j].excerpt?.noteID else { continue }
                    let next = remap(old)
                    if next != old {
                        value.boards[i].cards[j].excerpt?.noteID = next
                        changed = true
                    }
                }
            }
            if changed { try JSONEncoder().encode(value).write(to: boardsFile, options: .atomic) }
        } catch { showHint(_L("灵感板中的摘录路径未更新", "Could not update excerpt paths")) }
    }

    func returnToExcerpt(_ excerpt: BoardExcerpt) -> Bool {
        let id = excerpt.noteID
        let url = noteURL(id)
        let root = notesDir.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard validRelativePath(id), Workspace.isEditorText(url.pathExtension),
              AssetSyntax.kind(forExt: url.pathExtension) != .image,
              url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root),
              FileManager.default.fileExists(atPath: url.path) else { return false }
        openNote(id)
        guard loadedNoteID == id, previewMedium == nil else { return false }
        excerptJump = nil
        switch excerpt.locate(in: workingText) {
        case .found(let range):
            excerptJump = ExcerptJump(noteID: id, range: range, revision: documentRevision)
        case .ambiguous:
            showHint(_L("有多处相同文字，已打开笔记，未自动定位", "Multiple matches. Opened note without selecting text."))
        case .missing:
            showHint(_L("原文已变化，灵感板仍保留摘录", "Text changed. The board retains your excerpt."))
        }
        return true
    }
}
