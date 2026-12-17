import Foundation
import AppKit

/// 插件管理器：扫描（工作台 .plugins/ + 全局目录）→ 校验 manifest → 按启用集合并进注册表。
/// 全部数据驱动，不执行任何代码；坏包跳过。线程安全（锁）。
final class PluginManager {
    static let shared = PluginManager()
    static let changedNotification = Notification.Name("pluginsChanged")

    enum ToggleOutcome {
        case ok
        case blockedLastTheme
    }

    static var globalPluginDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MarkNote/plugins", isDirectory: true)
    }

    enum ImportFailure: LocalizedError {
        case invalidManifest
        case invalidEntry
        case duplicate(String)

        var errorDescription: String? {
            switch self {
            case .invalidManifest:
                return _L("插件清单缺失或格式有误。", "The package manifest is missing or invalid.")
            case .invalidEntry:
                return _L("插件入口缺失、格式有误或不在包目录内。", "The entry file is missing, invalid, or outside the package.")
            case .duplicate(let name):
                return _L("已安装同名插件或目录：", "A plugin or folder already exists: ") + name
            }
        }
    }

    @discardableResult
    static func installPackage(from source: URL, into destination: URL,
                               workspacePlugins: URL? = nil,
                               replaceExisting: Bool = false) throws -> PluginManifest {
        let fm = FileManager.default
        let manifest = try readManifest(in: source)
        try validateImportEntry(manifest, in: source)
        let resolvedSource = source.resolvingSymlinksInPath().standardizedFileURL
        let resolvedDest = destination.resolvingSymlinksInPath().standardizedFileURL
        if let ws = workspacePlugins?.resolvingSymlinksInPath().standardizedFileURL, ws != resolvedDest {
            let candidates = (try? fm.contentsOfDirectory(at: ws, includingPropertiesForKeys: nil,
                                                          options: .skipsHiddenFiles)) ?? []
            if candidates.contains(where: { (try? readManifest(in: $0).id) == manifest.id }) {
                throw ImportFailure.duplicate(manifest.name)
            }
        }
        let existing = (try? fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil,
                                                    options: .skipsHiddenFiles)) ?? []
        let conflictingID = existing.filter { (try? readManifest(in: $0).id) == manifest.id }
        guard conflictingID.count <= 1 else { throw ImportFailure.duplicate(manifest.name) }
        let target = conflictingID.first ?? destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        let resolvedTarget = target.resolvingSymlinksInPath().standardizedFileURL
        if resolvedSource == resolvedTarget {
            return manifest
        }
        let hasFolderConflict = fm.fileExists(atPath: target.path)
        if hasFolderConflict, !replaceExisting || conflictingID.isEmpty {
            throw ImportFailure.duplicate(target.lastPathComponent)
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let staging = destination.appendingPathComponent(".import-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: source, to: staging)
        let copied = try readManifest(in: staging)
        guard copied.id == manifest.id else { throw ImportFailure.invalidManifest }
        try validateImportEntry(copied, in: staging)
        if hasFolderConflict {
            let backup = destination.appendingPathComponent(".previous-" + UUID().uuidString)
            try fm.moveItem(at: target, to: backup)
            do {
                try fm.moveItem(at: staging, to: target)
            } catch {
                try fm.moveItem(at: backup, to: target)
                throw error
            }
            try? fm.trashItem(at: backup, resultingItemURL: nil)
        } else {
            try fm.moveItem(at: staging, to: target)
        }
        return copied
    }

    private static func readManifest(in directory: URL) throws -> PluginManifest {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(PluginManifest.self, from: data),
              !manifest.id.trimmed.isEmpty, !manifest.name.trimmed.isEmpty else {
            throw ImportFailure.invalidManifest
        }
        return manifest
    }

    private static func entryURL(_ manifest: PluginManifest, in directory: URL) -> URL? {
        guard !manifest.main.isEmpty, !manifest.main.hasPrefix("/") else { return nil }
        let root = directory.resolvingSymlinksInPath().standardizedFileURL
        let url = directory.appendingPathComponent(manifest.main).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root.path + "/"),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return url
    }

    private static func validateImportEntry(_ manifest: PluginManifest, in directory: URL) throws {
        guard let url = entryURL(manifest, in: directory), let data = try? Data(contentsOf: url), !data.isEmpty else {
            throw ImportFailure.invalidEntry
        }
        let decoder = JSONDecoder()
        switch manifest.kind {
        case .render:
            guard let text = String(data: data, encoding: .utf8), !text.trimmed.isEmpty else {
                throw ImportFailure.invalidEntry
            }
        case .experts:
            guard (try? decoder.decode([ExpertSpec].self, from: data)) != nil else { throw ImportFailure.invalidEntry }
        case .filetypes:
            guard (try? decoder.decode([String: FileTypeOverride].self, from: data)) != nil else { throw ImportFailure.invalidEntry }
        case .snippets:
            guard (try? decoder.decode([SnippetSpec].self, from: data)) != nil else { throw ImportFailure.invalidEntry }
        case .templates:
            guard (try? decoder.decode([TemplateSpec].self, from: data)) != nil else { throw ImportFailure.invalidEntry }
        case .theme:
            guard (try? decoder.decode([ThemeSpec].self, from: data)) != nil else { throw ImportFailure.invalidEntry }
        case .views:
            guard (try? decoder.decode([ViewSpec].self, from: data)) != nil else { throw ImportFailure.invalidEntry }
        case .commands:
            guard (try? decoder.decode([CommandSpec].self, from: data)) != nil else { throw ImportFailure.invalidEntry }
        }
    }

    private let lock = NSLock()
    private var packagesByID: [String: PluginPackage] = [:]
    private(set) var data = PluginData()

    func scan(workspaceDir: URL?) {
        lock.lock()
        var found: [String: PluginPackage] = [:]
        var roots: [(URL, Bool)] = [
            (Self.globalPluginDirectory, true),
        ]
        if let ws = workspaceDir {
            roots.append((ws.appendingPathComponent(".plugins", isDirectory: true), false))
        }
        for (root, isGlobal) in roots {
            guard let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { continue }
            for dir in entries where dir.hasDirectoryPath {
                if let pkg = loadPackage(at: dir, isGlobal: isGlobal) {
                    found[pkg.id] = pkg
                }
            }
        }
        packagesByID = found
        rebuildData()
        lock.unlock()
        // 通知必须在释放锁之后发送：观察者会回调 allThemes()/allPackages() 再次取锁。
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }

    private func loadPackage(at dir: URL, isGlobal: Bool) -> PluginPackage? {
        guard let manifest = try? Self.readManifest(in: dir),
              Self.entryURL(manifest, in: dir) != nil else { return nil }
        let enabled = UserDefaults.standard.bool(forKey: "pluginEnabled.\(manifest.id)")
        var pkg = PluginPackage.placeholder(id: manifest.id, name: manifest.name,
                                            version: manifest.version, kind: manifest.kind,
                                            desc: manifest.desc ?? "",
                                            features: manifest.features ?? [],
                                            author: manifest.author ?? "",
                                            minAppVersion: manifest.minAppVersion ?? "",
                                            iconSymbol: manifest.icon ?? PluginPackage.defaultIcon(for: manifest.kind),
                                            dir: dir,
                                            isGlobal: isGlobal, enabled: enabled,
                                            nameEn: manifest.nameEn, descEn: manifest.descEn,
                                            featuresEn: manifest.featuresEn,
                                            readmeFile: manifest.readme)
        pkg.mainFile = manifest.main
        return pkg
    }

    private func rebuildData() {
        ensureThemeFallbackEnabled()
        var d = PluginData()
        for pkg in packagesByID.values.sorted(by: { $0.id < $1.id }) where pkg.enabled {
            apply(pkg, into: &d)
        }
        // 用户可见主题只来自插件：当前选中缺失/失效时自动落到第一个合格主题。
        if d.themes.isEmpty, let standard = MauveDusk.theme { d.themes.append(standard) }
        if !d.themes.isEmpty {
            let current = UserDefaults.standard.string(forKey: "pluginThemeID") ?? ""
            if !d.themes.contains(where: { $0.id == current }) {
                UserDefaults.standard.set(d.themes[0].id, forKey: "pluginThemeID")
            }
        }
        data = d
    }

    /// 至少启用一个主题包：全部关闭时自动启用兜底（墨纸优先），绝不回退到内置主题。
    private func ensureThemeFallbackEnabled() {
        let themes = packagesByID.values.filter { $0.kind == .theme }
        guard !themes.isEmpty, !themes.contains(where: { $0.enabled }) else { return }
        let preferred = ["theme-sumi-paper", "theme-bubble-pop"]
        let chosen = preferred.compactMap { id in themes.first { $0.id == id } }.first
            ?? themes.sorted { $0.id < $1.id }.first
        guard let chosen else { return }
        packagesByID[chosen.id]?.enabled = true
        UserDefaults.standard.set(true, forKey: "pluginEnabled.\(chosen.id)")
    }

    private func apply(_ pkg: PluginPackage, into d: inout PluginData) {
        switch pkg.kind {
        case .experts:
            guard let items = try? JSONDecoder().decode([ExpertSpec].self, from: Data(contentsOf: pkg.mainURL)) else { return }
            d.experts.append(contentsOf: items.map {
                let e = $0.toExpert()
                return AIExpert(id: e.id, name: e.name, icon: e.icon,
                                desc: Self.normalizeText(e.desc),
                                system: Self.normalizeText(e.system))
            })
        case .filetypes:
            guard let items = try? JSONDecoder().decode([String: FileTypeOverride].self, from: Data(contentsOf: pkg.mainURL)) else { return }
            for (ext, o) in items { d.fileOverrides[ext.lowercased()] = o }
        case .snippets:
            guard let items = try? JSONDecoder().decode([SnippetSpec].self, from: Data(contentsOf: pkg.mainURL)) else { return }
            d.snippets.append(contentsOf: items.map {
                PluginSnippet(id: "sn-\(pkg.id)-\($0.id ?? UUID().uuidString)",
                              name: $0.name, language: $0.language ?? "all",
                              text: Self.normalizeText($0.text),
                              textEn: $0.textEn.map { Self.normalizeText($0) })
            })
        case .templates:
            let parsed = Self.parseTemplates(in: pkg)
            d.templateIssues[pkg.id, default: []].append(contentsOf: parsed.issues)
            d.templates.append(contentsOf: parsed.templates)
        case .theme:
            let parsed = Self.parseThemes(in: pkg)
            d.themeIssues[pkg.id, default: []].append(contentsOf: parsed.issues)
            d.themes.append(contentsOf: parsed.themes)
        case .views:
            let parsed = Self.parseViews(in: pkg)
            d.viewIssues[pkg.id, default: []].append(contentsOf: parsed.issues)
            d.views.append(contentsOf: parsed.views)
        case .render:
            guard let js = try? String(contentsOf: pkg.mainURL, encoding: .utf8), !js.isEmpty else { return }
            d.renderPlugins.append(RenderPlugin(id: pkg.id, js: js))
        case .commands:
            guard let items = try? JSONDecoder().decode([CommandSpec].self, from: Data(contentsOf: pkg.mainURL)) else { return }
            d.commands.append(contentsOf: items.map {
                PluginCommand(id: "cmd-\(pkg.id)-\($0.id)", name: $0.name,
                              icon: $0.icon ?? "command",
                              category: $0.category ?? _L("插件", "Plugins"), actionID: $0.action)
            })
        }
    }

    /// 容错：把 JSON 解码后残留的字面转义（作者误写成 \n 而非换行）归一化为真实换行/制表符。
    /// 正确写法在 JSON 源文件就是 \n（一个反斜杠），解码后已是真实换行，此函数为零变化；只有误写 \\n（两个反斜杠）的旧包会被修正。
    static func normalizeText(_ s: String) -> String {
        s.replacingOccurrences(of: "\\n", with: "\n")
         .replacingOccurrences(of: "\\t", with: "\t")
         .replacingOccurrences(of: "\\r\\n", with: "\r\n")
    }

    // MARK: - 查询

    func allPackages() -> [PluginPackage] {
        lock.lock(); defer { lock.unlock() }
        return packagesByID.values.sorted { $0.name < $1.name }
    }

    @discardableResult
    func toggle(_ id: String) -> ToggleOutcome {
        lock.lock()
        guard let pkg = packagesByID[id] else {
            lock.unlock()
            return .ok
        }
        return setEnabledLocked(id, enabled: !pkg.enabled)
    }

    @discardableResult
    func setEnabled(_ id: String, enabled: Bool) -> ToggleOutcome {
        lock.lock()
        guard let pkg = packagesByID[id] else {
            lock.unlock()
            return .ok
        }
        if pkg.enabled == enabled {
            lock.unlock()
            return .ok
        }
        return setEnabledLocked(id, enabled: enabled)
    }

    private func setEnabledLocked(_ id: String, enabled: Bool) -> ToggleOutcome {
        guard let pkg = packagesByID[id] else {
            lock.unlock()
            return .ok
        }
        if !enabled, pkg.kind == .theme,
           packagesByID.values.filter({ $0.kind == .theme && $0.enabled }).count <= 1 {
            lock.unlock()
            return .blockedLastTheme
        }
        UserDefaults.standard.set(enabled, forKey: "pluginEnabled.\(id)")
        packagesByID[id]?.enabled = enabled
        rebuildData()
        lock.unlock()
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
        return .ok
    }

    func installedPackage(id: String) -> PluginPackage? {
        lock.lock(); defer { lock.unlock() }
        return packagesByID[id]
    }

    /// 定位本地插件市场目录（开发模式或从本地仓库构建的包内 build-info）
    static func defaultMarketDirectory() -> URL? {
        var candidates: [URL] = []
        if let repo = AppUpdater.buildInfo()?.repoPath {
            candidates.append(URL(fileURLWithPath: repo, isDirectory: true).appendingPathComponent("plugins-market", isDirectory: true))
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("plugins-market", isDirectory: true))
        for dir in candidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
                return dir
            }
        }
        return nil
    }

    /// 读取本地内置插件库里的全部有效包（供一键安装/更新）
    func marketPackages(in directory: URL? = PluginManager.defaultMarketDirectory()) -> [PluginPackage] {
        guard let directory,
              let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                         options: .skipsHiddenFiles) else {
            return []
        }
        return entries
            .filter { $0.hasDirectoryPath }
            .compactMap { loadPackage(at: $0, isGlobal: true) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// 对单个插件包做静态内容解析与质量检查（无论当前是否启用）
    func inspect(_ pkg: PluginPackage) -> PluginInspection {
        var result = PluginInspection()
        let activeThemeID = enabledTheme()?.id
        switch pkg.kind {
        case .theme:
            let parsed = Self.parseThemes(in: pkg)
            result.issues = parsed.issues
            result.themeSummaries = parsed.specs.map { t in
                let fullID = "plugin-\(pkg.id)-\(t.id)"
                let fonts = [t.uiFont?.family, t.displayFont?.family, t.codeFont?.family].compactMap { $0 }
                let motionEffects = t.motion.map { m in
                    [m.ambientBubbles, m.ambientPixels, m.ambientInk, m.ambientPollen, m.scanlines, m.iconBounce, m.tabSpring]
                        .filter { $0 == true }.count
                } ?? 0
                return PluginInspection.ThemeSummary(
                    id: t.id,
                    fullThemeID: fullID,
                    name: t.name,
                    desc: t.desc ?? "",
                    swatchHex: t.swatchHex ?? "#7c9eff",
                    fonts: fonts,
                    glass: max(0, min(1, t.glass ?? 0)),
                    experience: t.experience,
                    hasEasterEgg: t.easterEgg != nil,
                    motionEffects: motionEffects,
                    isActive: activeThemeID == fullID
                )
            }
        case .views:
            let parsed = Self.parseViews(in: pkg)
            result.issues = parsed.issues
            result.viewSummaries = parsed.views.map {
                PluginInspection.ViewSummary(id: $0.id, displayName: $0.displayName,
                                             type: $0.type, scope: $0.scope, placement: $0.placement)
            }
        case .templates:
            let parsed = Self.parseTemplates(in: pkg)
            result.issues = parsed.issues
            result.templateSummaries = parsed.templates.map {
                PluginInspection.TemplateSummary(id: $0.id, name: $0.displayName,
                                                 category: $0.category, desc: $0.displayDesc)
            }
        case .experts:
            if let data = try? Data(contentsOf: pkg.mainURL),
               let items = try? JSONDecoder().decode([ExpertSpec].self, from: data) {
                result.itemLabels = items.map(\.name)
            } else {
                result.issues = [_L("专家配置无法解析。", "Expert configuration could not be parsed.")]
            }
        case .snippets:
            if let data = try? Data(contentsOf: pkg.mainURL),
               let items = try? JSONDecoder().decode([SnippetSpec].self, from: data) {
                result.itemLabels = items.map(\.name)
            } else {
                result.issues = [_L("片段配置无法解析。", "Snippet configuration could not be parsed.")]
            }
        case .commands:
            if let data = try? Data(contentsOf: pkg.mainURL),
               let items = try? JSONDecoder().decode([CommandSpec].self, from: data) {
                result.itemLabels = items.map(\.name)
            } else {
                result.issues = [_L("命令配置无法解析。", "Command configuration could not be parsed.")]
            }
        case .filetypes:
            if let data = try? Data(contentsOf: pkg.mainURL),
               let items = try? JSONDecoder().decode([String: FileTypeOverride].self, from: data) {
                result.itemLabels = items.keys.sorted().map { ".\($0)" }
            } else {
                result.issues = [_L("文件类型配置无法解析。", "File type configuration could not be parsed.")]
            }
        case .render:
            if let js = try? String(contentsOf: pkg.mainURL, encoding: .utf8), !js.trimmed.isEmpty {
                let lines = js.split(separator: "\n", omittingEmptySubsequences: false).count
                result.itemLabels = [_L("\(pkg.mainFile)（\(lines) 行）", "\(pkg.mainFile) (\(lines) lines)")]
            } else {
                result.issues = [_L("渲染脚本为空或无法读取。", "Render script is empty or unreadable.")]
            }
        }
        return result
    }

    private static func parseTemplates(in pkg: PluginPackage) -> (templates: [NoteTemplate], issues: [String]) {
        guard let data = try? Data(contentsOf: pkg.mainURL),
              let items = try? JSONDecoder().decode([TemplateSpec].self, from: data) else {
            return ([], [_L("模板配置无法解析。", "Template configuration could not be parsed.")])
        }
        var templates: [NoteTemplate] = []
        var issues: [String] = []
        for (index, t) in items.enumerated() {
            let body = normalizeText(t.body)
            let unknown = NoteTemplateEngine.variables(in: body)
                .subtracting(NoteTemplateEngine.knownVariables)
            if !unknown.isEmpty {
                issues.append("\(t.name)：未知变量 \(unknown.sorted().joined(separator: "、"))")
                continue
            }
            if let rule = t.fileName, rule.contains("<#") {
                issues.append("\(t.name)：文件名规则里不能放字段（<#…#>），只允许变量")
                continue
            }
            if body.filter({ $0 == "<" }).count != body.filter({ $0 == ">" }).count
                || body.contains("#:") {
                issues.append("\(t.name)：字段写法不对，应为 <#名字:默认值#>（默认值可省略）")
                continue
            }
            if NoteTemplateEngine.variables(in: body).isEmpty
                && !body.contains("<#") && t.fileName == nil {
                issues.append("\(t.name)：既没有变量也没有字段（模板至少要有一处动态内容）")
                continue
            }
            templates.append(NoteTemplate(id: "tpl-\(pkg.id)-\(t.id ?? "index-\(index)")",
                                          name: t.name,
                                          nameEn: t.nameEn,
                                          icon: t.icon ?? "doc.badge.plus",
                                          category: t.category ?? _L("常用", "Common"),
                                          desc: t.desc ?? "",
                                          descEn: t.descEn,
                                          body: body,
                                          bodyEn: t.bodyEn.map { normalizeText($0) },
                                          fileName: t.fileName,
                                          folder: t.folder))
        }
        return (templates, issues)
    }

    private static func parseThemes(in pkg: PluginPackage) -> (themes: [PluginTheme], specs: [ThemeSpec], issues: [String]) {
        guard let data = try? Data(contentsOf: pkg.mainURL),
              let items = try? JSONDecoder().decode([ThemeSpec].self, from: data) else {
            return ([], [], [_L("主题配置无法解析。", "Theme configuration could not be parsed.")])
        }
        func asset(_ rel: String) -> String {
            pkg.dir.appendingPathComponent(rel).path
        }
        var themes: [PluginTheme] = []
        var issues: [String] = []
        for t in items {
            let uiFont = t.uiFont.map {
                ThemeFontAsset(file: asset($0.file), family: $0.family, size: $0.size)
            }
            let codeFont = t.codeFont.map {
                ThemeFontAsset(file: asset($0.file), family: $0.family, size: $0.size)
            }
            let displayFont = t.displayFont.map {
                ThemeFontAsset(file: asset($0.file), family: $0.family, size: $0.size)
            }
            let icons = (t.icons ?? [:]).mapValues(asset)
            let egg = t.easterEgg.map {
                ThemeEasterEgg(trigger: $0.trigger ?? "icon-click",
                               clicks: max(1, $0.clicks ?? 5),
                               symbols: ($0.symbols?.isEmpty == false) ? $0.symbols! : ["✨"],
                               message: $0.message)
            }
            let motion = t.motion.map {
                ThemeMotion(
                    ambientBubbles: $0.ambientBubbles ?? false,
                    ambientPixels: $0.ambientPixels ?? false,
                    ambientInk: $0.ambientInk ?? false,
                    ambientPollen: $0.ambientPollen ?? false,
                    scanlines: $0.scanlines ?? false,
                    iconBounce: $0.iconBounce ?? false,
                    tabSpring: $0.tabSpring ?? false,
                    duration: Double(max(120, min(600, $0.durationMs ?? 280))) / 1000,
                    respectReduceMotion: $0.respectReduceMotion ?? true
                )
            }
            let itemIssues = ThemeQuality.audit(t, packageDir: pkg.dir, mainFileName: pkg.mainFile)
            guard itemIssues.isEmpty else {
                issues.append(contentsOf: itemIssues.map { "\(t.name)：\($0)" })
                continue
            }
            themes.append(PluginTheme(id: "plugin-\(pkg.id)-\(t.id)", name: t.name,
                                      desc: t.desc ?? "",
                                      cssFile: pkg.dir.appendingPathComponent(t.cssFile).path,
                                      swatchHex: t.swatchHex ?? "#7c9eff",
                                      dir: pkg.dir.path,
                                      uiFont: uiFont,
                                      codeFont: codeFont,
                                      displayFont: displayFont,
                                      icons: icons,
                                      easterEgg: egg,
                                      motion: motion,
                                      glass: max(0, min(1, t.glass ?? 0)),
                                      experience: t.experience))
        }
        return (themes, items, issues)
    }

    private static func parseViews(in pkg: PluginPackage) -> (views: [PluginView], issues: [String]) {
        guard let data = try? Data(contentsOf: pkg.mainURL),
              let items = try? JSONDecoder().decode([ViewSpec].self, from: data),
              !items.isEmpty else {
            return ([], [_L("视图配置为空或格式有误。", "View configuration is empty or invalid.")])
        }
        var views: [PluginView] = []
        var issues: [String] = []
        var viewIDs = Set<String>()
        for v in items {
            guard !v.id.trimmed.isEmpty, !v.name.trimmed.isEmpty, viewIDs.insert(v.id).inserted else {
                issues.append(_L("视图名称缺失，或视图 ID 为空或重复。", "A view name is missing, or its ID is empty or duplicated."))
                continue
            }
            guard let type = PluginViewType(rawValue: v.type) else {
                issues.append("\(v.name)：未知视图类型 \(v.type)（只支持 noteCards / assetGrid / collector / inspiration / flowchart / terminal）")
                continue
            }
            guard let scope = PluginViewScope(rawValue: v.scope) else {
                issues.append("\(v.name)：作用域必须是 workspace 或 global")
                continue
            }
            guard let placement = PluginViewPlacement(rawValue: v.placement) else {
                issues.append("\(v.name)：placement 必须是 main、panel 或 sheet")
                continue
            }
            if type == .inspiration && (scope != .workspace || placement != .sheet) {
                issues.append("\(v.name)：灵感板必须使用 workspace 作用域与 sheet 布局")
                continue
            }
            if (type == .noteCards || type == .assetGrid || type == .collector || type == .flowchart),
               scope != .workspace {
                let why = type == .noteCards ? "卡片墙读取笔记内容"
                    : (type == .assetGrid ? "素材网格读取工作台资源"
                       : (type == .collector ? "素材采集写入当前工作台的素材库"
                          : "流程图读写当前工作台的 source/flowchart"))
                issues.append("\(v.name)：\(why)，作用域必须是 workspace")
                continue
            }
            if type == .flowchart, placement == .panel {
                issues.append("\(v.name)：流程图必须 placement = sheet（或旧声明 main）")
                continue
            }
            views.append(PluginView(id: "view-\(pkg.id)-\(v.id)", name: v.name, nameEn: v.nameEn,
                                    type: type, scope: scope, placement: placement,
                                    options: v.options ?? .default, dir: pkg.dir.path))
        }
        return (views, issues)
    }

    func fileOverride(for ext: String) -> FileTypeOverride? {
        lock.lock(); defer { lock.unlock() }
        return data.fileOverrides[ext.lowercased()]
    }

    func allExperts() -> [AIExpert] {
        lock.lock(); defer { lock.unlock() }
        return data.experts
    }

    func allSnippets() -> [PluginSnippet] {
        lock.lock(); defer { lock.unlock() }
        return data.snippets
    }

    func allTemplates() -> [NoteTemplate] {
        lock.lock(); defer { lock.unlock() }
        return data.templates
    }

    /// 模板包未通过质量门槛的原因（空 = 通过）
    func templateIssues(for packageID: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return data.templateIssues[packageID] ?? []
    }

    func allThemes() -> [PluginTheme] {
        lock.lock(); defer { lock.unlock() }
        return data.themes
    }

    /// 某主题包未通过质量审计的原因（空 = 全部通过）。
    func themeIssues(for packageID: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return data.themeIssues[packageID] ?? []
    }

    func allRenderPlugins() -> [RenderPlugin] {
        lock.lock(); defer { lock.unlock() }
        return data.renderPlugins
    }

    func allCommands() -> [PluginCommand] {
        lock.lock(); defer { lock.unlock() }
        return data.commands
    }

    /// 已启用包提供的全部视图。
    func allViews() -> [PluginView] {
        lock.lock(); defer { lock.unlock() }
        return data.views
    }

    /// 某视图包未通过的原因（空 = 通过）。
    func viewIssues(for packageID: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return data.viewIssues[packageID] ?? []
    }

    /// 主区域视图（placement = main）；多个时取第一个。
    func mainAreaView(type: PluginViewType) -> PluginView? {
        lock.lock(); defer { lock.unlock() }
        return data.views.first { $0.type == type && $0.placement == .main }
    }

    func enabledTheme() -> PluginTheme? {
        lock.lock(); defer { lock.unlock() }
        let id = UserDefaults.standard.string(forKey: "pluginThemeID")
        return data.themes.first { $0.id == id }
    }

    func setTheme(_ id: String) {
        UserDefaults.standard.set(id, forKey: "pluginThemeID")
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }

    static func reveal(_ dir: URL) { NSWorkspace.shared.open(dir) }

    // MARK: - Specs

    struct ExpertSpec: Codable {
        let id: String
        let name: String
        let icon: String?
        let desc: String?
        let system: String
        func toExpert() -> AIExpert {
            AIExpert(id: id, name: name, icon: icon ?? "person.crop.circle",
                     desc: desc ?? "", system: system)
        }
    }

    struct SnippetSpec: Codable {
        let id: String?
        let name: String
        let language: String?
        let text: String
        let textEn: String?
    }

    /// 模板包（kind = templates）里的单条模板声明
    struct TemplateSpec: Codable {
        var id: String?
        var name: String
        var nameEn: String?
        var icon: String?
        var category: String?
        var desc: String?
        var descEn: String?
        var body: String
        var bodyEn: String?
        var fileName: String?
        var folder: String?
    }

    struct CommandSpec: Codable {
        let id: String
        let name: String
        let icon: String?
        let category: String?
        let action: String
    }

}

struct PluginData {
    var experts: [AIExpert] = []
    var fileOverrides: [String: FileTypeOverride] = [:]
    var snippets: [PluginSnippet] = []
    var templates: [NoteTemplate] = []
    var templateIssues: [String: [String]] = [:]
    var themes: [PluginTheme] = []
    /// 主题包 → 质量审计未通过原因（面板可展示，帮助作者补齐）
    var themeIssues: [String: [String]] = [:]
    var renderPlugins: [RenderPlugin] = []
    var commands: [PluginCommand] = []
    /// 视图插件（声明式视图：卡片墙 / 素材网格）
    var views: [PluginView] = []
    /// 视图包 → 未通过原因（面板可展示）
    var viewIssues: [String: [String]] = [:]
}
