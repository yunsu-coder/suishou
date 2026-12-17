import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 插件管理 —— 左侧筛选列表 + 右侧详情/快捷动作/质量诊断/文档预览
/// 由顶部工具栏 🧩 / 设置页 / 命令面板唤起。
struct PluginMarketView: View {
    @Environment(NotesStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var packages: [PluginPackage] = []
    @State private var selectedID: String?
    @State private var inspections: [String: PluginInspection] = [:]
    @State private var readmeText: String?
    @State private var readmeExpanded = false

    @State private var query = ""
    @State private var statusFilter: StatusFilter = .all
    @State private var kindFilter: PluginKind? = nil

    @State private var banner: StatusBanner?
    @State private var uninstallTarget: PluginPackage?
    @State private var pendingOverwrite: PendingOverwrite?
    @State private var showMarketCatalog = false
    @State private var marketItems: [PluginPackage] = []
    @State private var droppingPackage = false

    private enum StatusFilter: String, CaseIterable {
        case all, enabled

        var label: String {
            switch self {
            case .all: return _L("全部", "All")
            case .enabled: return _L("已启用", "Enabled")
            }
        }
    }

    private struct StatusBanner: Equatable {
        let message: String
        let isError: Bool
    }

    private struct PendingOverwrite: Identifiable {
        let id = UUID()
        let source: URL
        let destination: URL
        let name: String
    }

    private var availableKinds: [PluginKind] {
        let present = Set(packages.map(\.kind))
        return PluginKind.allCases.filter { present.contains($0) }
    }

    private var visiblePackages: [PluginPackage] {
        let term = query.trimmed
        return packages.filter { pkg in
            let matchesStatus = (statusFilter == .all || pkg.enabled)
            let matchesKind = (kindFilter == nil || pkg.kind == kindFilter)
            let matchesTerm = term.isEmpty || [
                pkg.displayName, pkg.kind.displayName, pkg.displayDesc, pkg.author, pkg.id,
            ].contains { $0.localizedStandardContains(term) }
            return matchesStatus && matchesKind && matchesTerm
        }
    }

    private var selected: PluginPackage? {
        packages.first { $0.id == selectedID }
    }

    private var activeThemeID: String? {
        PluginManager.shared.enabledTheme()?.id
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if packages.isEmpty {
                emptyHint
            } else {
                HSplitView {
                    listPane
                        .frame(minWidth: 300, idealWidth: 340)
                    detailPane
                        .frame(minWidth: 420, idealWidth: 520)
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: 820, idealWidth: 860, minHeight: 560, idealHeight: 600)
        .overlay { dropOverlay }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $droppingPackage) { providers in
            handlePackageDrop(providers)
        }
        .confirmationDialog(_L("将插件移入废纸篓？", "Move plugin to Trash?"),
                            isPresented: Binding(get: { uninstallTarget != nil },
                                                 set: { if !$0 { uninstallTarget = nil } }),
                            presenting: uninstallTarget) { package in
            Button(_L("移入废纸篓", "Move to Trash"), role: .destructive) { uninstall(package) }
        } message: { package in
            Text(package.displayName)
        }
        .alert(_L("插件已安装", "Plugin Already Installed"),
               isPresented: Binding(get: { pendingOverwrite != nil },
                                    set: { if !$0 { pendingOverwrite = nil } }),
               presenting: pendingOverwrite) { item in
            Button(_L("替换并更新", "Replace & Update"), role: .destructive) {
                install(from: item.source, into: item.destination, replaceExisting: true)
            }
            Button(_L("取消", "Cancel"), role: .cancel) {}
        } message: { item in
            Text(_L("「\(item.name)」已存在。是否将其移入废纸篓并替换为新版本？",
                    "\"\(item.name)\" already exists. Move the existing package to Trash and replace it?"))
        }
        .sheet(isPresented: $showMarketCatalog) {
            MarketCatalogSheet(
                marketItems: marketItems,
                installedPackages: packages,
                onInstall: { pkg in
                    install(from: pkg.dir, into: PluginManager.globalPluginDirectory,
                            replaceExisting: packages.contains(where: { $0.id == pkg.id }),
                            autoEnable: true)
                }
            )
            .environment(store)
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: PluginManager.changedNotification)) { _ in reload() }
        .onChange(of: selectedID) { _, _ in refreshSelectedDetails() }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 10) {
            ThemeIcon(name: "shippingbox", fallback: "shippingbox", size: 17)
                .foregroundStyle(appAppearance.accent)
            Text(_LL("插件管理", "Plugins"))
                .font(.headline)
            Text(countLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(.quaternary.opacity(0.6), in: Capsule())
            Spacer()
            if !marketItems.isEmpty {
                Button {
                    marketItems = PluginManager.shared.marketPackages()
                    showMarketCatalog = true
                } label: {
                    Label(_L("官方插件库", "Built-in Market"), systemImage: "square.grid.2x2")
                }
                .buttonStyle(.bordered).controlSize(.small)
                .help(_L("浏览并一键安装仓库内置的主题与模板包", "Browse and install bundled themes and templates"))
            }
            Button {
                PluginManager.shared.scan(workspaceDir: store.notesDir)
                showBanner(_L("已重新扫描插件目录", "Rescanned plugin directories"), isError: false)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered).controlSize(.small)
            .help(_L("重新扫描插件目录", "Rescan plugin directories"))
            Button(_LL("关闭", "Close")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var countLabel: String {
        if visiblePackages.count != packages.count {
            return _L("显示 \(visiblePackages.count) / \(packages.count)", "\(visiblePackages.count) / \(packages.count)")
        }
        return _L("\(packages.count) 个插件", "\(packages.count) plugins")
    }

    // MARK: - 左：搜索、分类筛选与列表

    private var listPane: some View {
        VStack(spacing: 0) {
            VStack(spacing: 9) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    TextField(_L("搜索插件名称、简介或作者", "Search name, summary, or author"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .help(_L("清空搜索", "Clear search"))
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))

                Picker(_L("筛选", "Filter"), selection: $statusFilter) {
                    ForEach(StatusFilter.allCases, id: \.self) { f in
                        Text(f.label).tag(f)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                if availableKinds.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            kindChip(nil, title: _L("全部类型", "All Types"))
                            ForEach(availableKinds, id: \.self) { kind in
                                kindChip(kind, title: kind.displayName)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                }
            }
            .padding(12)

            Divider()

            if visiblePackages.isEmpty {
                ContentUnavailableView {
                    Label(_L("没有匹配的插件", "No Matching Plugins"), systemImage: "magnifyingglass")
                } description: {
                    Text(_L("尝试更换关键词，或清空分类与启用状态筛选。", "Try another search or clear the active filters."))
                } actions: {
                    if !query.isEmpty || statusFilter != .all || kindFilter != nil {
                        Button(_L("重置筛选", "Reset Filters")) {
                            query = ""
                            statusFilter = .all
                            kindFilter = nil
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                    }
                }
            } else {
                List(selection: $selectedID) {
                    ForEach(visiblePackages) { pkg in
                        PluginPackageRow(
                            pkg: pkg,
                            inspection: inspections[pkg.id],
                            activeThemeID: activeThemeID
                        )
                        .tag(pkg.id)
                    }
                }
                .listStyle(.inset)
            }
        }
        .onChange(of: visiblePackages.map(\.id), initial: true) { _, ids in
            if !ids.contains(selectedID ?? "") { selectedID = ids.first }
        }
    }

    private func kindChip(_ kind: PluginKind?, title: String) -> some View {
        let on = kindFilter == kind
        return Button {
            withAnimation(AppMotion.micro(reduceMotion)) { kindFilter = kind }
        } label: {
            Text(title)
                .font(.caption.weight(on ? .semibold : .regular))
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(on ? appAppearance.accent.opacity(0.16) : Color.secondary.opacity(0.10),
                            in: Capsule())
                .foregroundStyle(on ? appAppearance.accent : .secondary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 右：详情栏

    private var detailPane: some View {
        Group {
            if let pkg = selected {
                detail(pkg)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "hand.point.up.left")
                        .font(.system(size: 30))
                        .foregroundStyle(.tertiary)
                    Text(_LL("选择一个插件查看详情", "Select a plugin for details"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func detail(_ pkg: PluginPackage) -> some View {
        let info = inspections[pkg.id] ?? PluginManager.shared.inspect(pkg)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                detailHeader(pkg)

                if !pkg.displayDesc.trimmed.isEmpty {
                    Text(pkg.displayDesc)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                actionBar(pkg, info: info)

                qualitySection(pkg, info: info)

                if pkg.kind == .theme, !info.themeSummaries.isEmpty {
                    themeSpecsSection(info.themeSummaries)
                }

                contentsSection(pkg, info: info)

                if !pkg.displayFeatures.isEmpty {
                    featuresSection(pkg)
                }

                if let readme = readmeText, !readme.isEmpty {
                    readmeSection(readme)
                }

                metadataSection(pkg)

                managementBar(pkg)
            }
            .padding(18)
        }
    }

    private func detailHeader(_ pkg: PluginPackage) -> some View {
        HStack(spacing: 12) {
            PluginIconBadge(pkg: pkg, size: 56)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(pkg.displayName)
                        .font(.title3.weight(.semibold))
                    Text(pkg.isGlobal ? _L("全局", "Global") : _L("工作台", "Workspace"))
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Text("v\(pkg.version)")
                    Text("·")
                    Text(pkg.kind.displayName)
                    if !pkg.author.isEmpty {
                        Text("·")
                        Text(pkg.author)
                    }
                }
                .font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
        }
    }

    private func actionBar(_ pkg: PluginPackage, info: PluginInspection) -> some View {
        HStack(spacing: 8) {
            Button {
                switch PluginManager.shared.toggle(pkg.id) {
                case .blockedLastTheme:
                    showBanner(_L("至少保留一个主题包兜底，无法关闭。", "At least one theme package must stay enabled."), isError: true)
                case .ok:
                    showBanner(pkg.enabled
                               ? _L("已停用「\(pkg.displayName)」", "Disabled \"\(pkg.displayName)\"")
                               : _L("已启用「\(pkg.displayName)」", "Enabled \"\(pkg.displayName)\""),
                               isError: false)
                }
                reload()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: pkg.enabled ? "checkmark.square.fill" : "square")
                    Text(pkg.enabled ? _LL("停用插件", "Disable Plugin") : _LL("启用插件", "Enable Plugin"))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(pkg.enabled ? appAppearance.accent : Color.gray)
            .controlSize(.regular)

            primaryQuickAction(pkg, info: info)
        }
    }

    @ViewBuilder
    private func primaryQuickAction(_ pkg: PluginPackage, info: PluginInspection) -> some View {
        switch pkg.kind {
        case .theme:
            if let firstTheme = info.themeSummaries.first, info.issues.isEmpty {
                let anyActive = info.themeSummaries.contains(where: \.isActive)
                if anyActive {
                    Label(_L("正在使用", "Active"), systemImage: "checkmark.seal.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(appAppearance.accent)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(appAppearance.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                } else {
                    Button {
                        applyTheme(pkg, themeID: firstTheme.fullThemeID, themeName: firstTheme.name)
                    } label: {
                        Label(_L("设为当前主题", "Apply Theme"), systemImage: "paintpalette")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
            }
        case .views:
            if let view = info.viewSummaries.first, info.issues.isEmpty {
                Button {
                    openViewPlugin(pkg, viewType: view.type)
                } label: {
                    Label(_L("打开\(view.displayName)", "Open \(view.displayName)"), systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }
        case .templates:
            if !info.templateSummaries.isEmpty, info.issues.isEmpty {
                Button {
                    openTemplates(pkg)
                } label: {
                    Label(_L("从模板新建…", "New from Template…"), systemImage: "doc.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func qualitySection(_ pkg: PluginPackage, info: PluginInspection) -> some View {
        if !info.issues.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Label(_L("未通过检查（共 \(info.issues.count) 项）", "Failed validation (\(info.issues.count))"),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                ForEach(info.issues, id: \.self) { issue in
                    Text("• " + issue)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        } else if pkg.kind == .theme || pkg.kind == .views || pkg.kind == .templates {
            let label = pkg.kind == .theme
                ? _L("已通过主题质量门槛", "Passed theme quality gate")
                : (pkg.kind == .views
                   ? _L("已通过视图隔离与配置检查", "Passed view isolation & schema check")
                   : _L("已通过模板变量与字段检查", "Passed template validation"))
            Label(label, systemImage: "checkmark.seal.fill")
                .font(.caption)
                .foregroundStyle(appAppearance.accent)
        }
    }

    private func themeSpecsSection(_ summaries: [PluginInspection.ThemeSummary]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(_LL("主题详情", "Theme Details"))
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(summaries) { t in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(PluginCSS.color(from: t.swatchHex).map { Color(nsColor: $0) } ?? appAppearance.accent)
                            .frame(width: 12, height: 12)
                            .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 1))
                        Text(t.name).font(.callout.weight(.medium))
                        Text(t.swatchHex).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                        Spacer()
                        if t.glass > 0 {
                            Text(_L("毛玻璃 \(Int(t.glass * 100))%", "Glass \(Int(t.glass * 100))%"))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if let exp = t.experience, !exp.isEmpty {
                            Text(exp)
                                .font(.caption2)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(appAppearance.accent.opacity(0.12), in: Capsule())
                                .foregroundStyle(appAppearance.accent)
                        }
                    }
                    if !t.fonts.isEmpty {
                        Text(_L("字体：", "Fonts: ") + t.fonts.joined(separator: " · "))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        if t.hasEasterEgg {
                            Label(_L("专属彩蛋", "Easter Egg"), systemImage: "sparkles")
                        }
                        if t.motionEffects > 0 {
                            Label(_L("\(t.motionEffects) 项动效", "\(t.motionEffects) motion effects"), systemImage: "wand.and.stars")
                        }
                    }
                    .font(.caption2).foregroundStyle(.tertiary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    @ViewBuilder
    private func contentsSection(_ pkg: PluginPackage, info: PluginInspection) -> some View {
        if !info.viewSummaries.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(_LL("包含视图", "Included Views"))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(info.viewSummaries) { v in
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.grid.2x2")
                            .font(.caption).foregroundStyle(PluginPackage.tint(for: .views))
                        Text(v.displayName).font(.caption.weight(.medium))
                        Text("· \(v.type.displayName)")
                            .font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Text(placementLabel(v.placement))
                            .font(.caption2)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary.opacity(0.5), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } else if !info.templateSummaries.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(_LL("包含模板", "Included Templates"))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(info.templateSummaries) { t in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(t.name).font(.caption.weight(.medium))
                            Text(t.category)
                                .font(.caption2)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(.quaternary.opacity(0.5), in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                        if !t.desc.isEmpty {
                            Text(t.desc).font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } else if !info.itemLabels.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(_LL("包含内容", "Package Contents"))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(info.itemLabels.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func featuresSection(_ pkg: PluginPackage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(_LL("基础功能", "Features"))
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(pkg.displayFeatures, id: \.self) { f in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "checkmark.circle")
                        .font(.caption).foregroundStyle(PluginPackage.tint(for: pkg.kind)).padding(.top, 1)
                    Text(f).font(.caption).foregroundStyle(.primary)
                }
            }
        }
    }

    private func readmeSection(_ readme: String) -> some View {
        DisclosureGroup(isExpanded: $readmeExpanded) {
            Text(verbatim: readme)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, 4)
        } label: {
            Text(_LL("使用说明 (README)", "Documentation (README)"))
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
    }

    private func metadataSection(_ pkg: PluginPackage) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(_LL("安装位置", "Location")).font(.caption2).foregroundStyle(.tertiary)
                Text(pkg.isGlobal ? _L("全局插件库", "Global") : _L("当前工作台 (.plugins)", "Workspace (.plugins)"))
                    .font(.caption)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(_LL("最低版本", "Min App")).font(.caption2).foregroundStyle(.tertiary)
                Text(pkg.minAppVersion.isEmpty ? "-" : pkg.minAppVersion).font(.caption)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(_LL("包目录", "Folder")).font(.caption2).foregroundStyle(.tertiary)
                Text(pkg.dir.lastPathComponent).font(.caption).lineLimit(1)
                    .help(pkg.dir.path)
            }
        }
    }

    private func managementBar(_ pkg: PluginPackage) -> some View {
        HStack(spacing: 8) {
            Button(_LL("在 Finder 中显示", "Reveal in Finder")) {
                PluginManager.reveal(pkg.dir)
            }
            .buttonStyle(.bordered).controlSize(.small)
            Button(_LL("卸载…", "Uninstall…"), role: .destructive) {
                uninstallTarget = pkg
            }
            .buttonStyle(.bordered).controlSize(.small)
            Spacer()
        }
    }

    private var emptyHint: some View {
        VStack(spacing: 12) {
            ThemeIcon(name: "shippingbox", fallback: "shippingbox", size: 36)
                .foregroundStyle(.tertiary)
            Text(_LL("暂无插件", "No plugins")).font(.title3).foregroundStyle(.secondary)
            Text(_LL("将插件包文件夹拖入此窗口，或用下方「导入包…」添加含 manifest.json 的本地包。",
                     "Drop a plugin package folder here, or use Import below to add one with manifest.json."))
                .font(.caption).foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if !marketItems.isEmpty {
                Button {
                    marketItems = PluginManager.shared.marketPackages()
                    showMarketCatalog = true
                } label: {
                    Label(_L("浏览内置插件库…", "Browse Built-in Market…"), systemImage: "square.grid.2x2")
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let banner {
                HStack(spacing: 6) {
                    Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.caption)
                    Text(banner.message)
                        .font(.caption)
                        .lineLimit(1)
                    Button { self.banner = nil } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(banner.isError ? Color.orange : appAppearance.accent)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background((banner.isError ? Color.orange : appAppearance.accent).opacity(0.12), in: Capsule())
            }
            Spacer()
            Button(_LL("刷新预览", "Reload Preview")) {
                NotificationCenter.default.post(name: .renderForceRefresh, object: nil)
                showBanner(_L("已触发预览刷新", "Preview reloaded"), isError: false)
            }
            .buttonStyle(.bordered).controlSize(.small)
            .help(_L("启用/禁用后立即重新渲染预览", "Re-render preview after toggles"))

            Menu(_LL("打开目录", "Open Dir")) {
                Button(_LL("全局插件目录", "Global Plugins Folder")) {
                    let d = PluginManager.globalPluginDirectory
                    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                    PluginManager.reveal(d)
                }
                Button(_LL("当前工作台 .plugins 目录", "Workspace .plugins Folder")) {
                    let d = store.notesDir.appendingPathComponent(".plugins", isDirectory: true)
                    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                    PluginManager.reveal(d)
                }
            }
            .controlSize(.small)

            Menu {
                Button(_LL("导入到全局插件目录…", "Import to Global Plugins…")) {
                    pickAndImport(toWorkspace: false)
                }
                Button(_LL("导入到当前工作台 (.plugins)…", "Import to Current Workspace (.plugins)…")) {
                    pickAndImport(toWorkspace: true)
                }
            } label: {
                Text(_LL("导入包…", "Import…"))
            } primaryAction: {
                pickAndImport(toWorkspace: false)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    @ViewBuilder
    private var dropOverlay: some View {
        if droppingPackage {
            RoundedRectangle(cornerRadius: 12)
                .stroke(appAppearance.accent, lineWidth: 2)
                .padding(6)
                .background(appAppearance.accent.opacity(0.06))
                .overlay {
                    Label(_L("松开导入插件包到全局目录", "Drop plugin folder to install globally"),
                          systemImage: "square.and.arrow.down")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(appAppearance.accent)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                }
                .allowsHitTesting(false)
        }
    }

    // MARK: - 动作

    private func reload() {
        packages = PluginManager.shared.allPackages()
        marketItems = PluginManager.shared.marketPackages()
        var nextInspections: [String: PluginInspection] = [:]
        for pkg in packages {
            if pkg.id == selectedID || !pkg.enabled {
                nextInspections[pkg.id] = PluginManager.shared.inspect(pkg)
            } else {
                // 已启用的包可轻量复用 PluginManager 的检查状态
                nextInspections[pkg.id] = PluginManager.shared.inspect(pkg)
            }
        }
        inspections = nextInspections
        if let sel = selectedID, !packages.contains(where: { $0.id == sel }) {
            selectedID = visiblePackages.first?.id
        }
        refreshSelectedDetails()
    }

    private func refreshSelectedDetails() {
        guard let pkg = selected else {
            readmeText = nil
            return
        }
        if inspections[pkg.id] == nil {
            inspections[pkg.id] = PluginManager.shared.inspect(pkg)
        }
        readmeText = pkg.loadReadme()
        readmeExpanded = false
    }

    private func applyTheme(_ pkg: PluginPackage, themeID: String, themeName: String) {
        if !pkg.enabled {
            PluginManager.shared.setEnabled(pkg.id, enabled: true)
        }
        store.setPluginTheme(themeID)
        reload()
        showBanner(_L("已应用主题「\(themeName)」", "Applied theme \"\(themeName)\""), isError: false)
    }

    private func openViewPlugin(_ pkg: PluginPackage, viewType: PluginViewType) {
        if !pkg.enabled {
            PluginManager.shared.setEnabled(pkg.id, enabled: true)
        }
        let needsSheetDelay = (viewType == .collector || viewType == .flowchart || viewType == .inspiration)
        dismiss()
        let delay = needsSheetDelay ? 0.14 : 0.02
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            NotificationCenter.default.post(name: .openPluginViewRequested, object: viewType.rawValue)
        }
    }

    private func openTemplates(_ pkg: PluginPackage) {
        if !pkg.enabled {
            PluginManager.shared.setEnabled(pkg.id, enabled: true)
        }
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            NotificationCenter.default.post(name: .openTemplatePickerRequested, object: nil)
        }
    }

    private func uninstall(_ pkg: PluginPackage) {
        do {
            try FileManager.default.trashItem(at: pkg.dir, resultingItemURL: nil)
        } catch {
            showBanner(_L("卸载失败：", "Could not uninstall: ") + error.localizedDescription, isError: true)
            return
        }
        UserDefaults.standard.removeObject(forKey: "pluginEnabled.\(pkg.id)")
        if selectedID == pkg.id { selectedID = nil }
        PluginManager.shared.scan(workspaceDir: store.notesDir)
        showBanner(_L("已移入废纸篓：\(pkg.displayName)", "Moved to Trash: \(pkg.displayName)"), isError: false)
    }

    private func pickAndImport(toWorkspace: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = _L("选择包含 manifest.json 的插件包目录", "Choose a package folder with manifest.json")
        guard panel.runModal() == .OK, let srcDir = panel.url else { return }
        let dest = toWorkspace
            ? store.notesDir.appendingPathComponent(".plugins", isDirectory: true)
            : PluginManager.globalPluginDirectory
        install(from: srcDir, into: dest, replaceExisting: false)
    }

    private func handlePackageDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            p.loadObject(ofClass: NSURL.self) { obj, _ in
                guard let url = obj as? URL else { return }
                DispatchQueue.main.async {
                    guard url.hasDirectoryPath else {
                        showBanner(_L("请拖入包含 manifest.json 的插件文件夹", "Drop a plugin folder containing manifest.json"), isError: true)
                        return
                    }
                    install(from: url, into: PluginManager.globalPluginDirectory, replaceExisting: false)
                }
            }
            accepted = true
        }
        return accepted
    }

    private func install(from srcDir: URL, into dest: URL, replaceExisting: Bool, autoEnable: Bool = false) {
        let wsPlugins = store.notesDir.appendingPathComponent(".plugins", isDirectory: true)
        do {
            let installed = try PluginManager.installPackage(
                from: srcDir,
                into: dest,
                workspacePlugins: wsPlugins,
                replaceExisting: replaceExisting
            )
            if autoEnable {
                UserDefaults.standard.set(true, forKey: "pluginEnabled.\(installed.id)")
            }
            PluginManager.shared.scan(workspaceDir: store.notesDir)
            kindFilter = nil
            statusFilter = .all
            query = ""
            selectedID = installed.id
            reload()
            let label = AppLanguage.isEnglish ? (installed.nameEn ?? installed.name) : installed.name
            showBanner(_L("已安装：\(label)", "Installed: \(label)"), isError: false)
        } catch PluginManager.ImportFailure.duplicate(let name) where !replaceExisting {
            pendingOverwrite = PendingOverwrite(source: srcDir, destination: dest, name: name)
        } catch {
            showBanner(_L("导入失败：", "Import failed: ") + error.localizedDescription, isError: true)
        }
    }

    private func showBanner(_ message: String, isError: Bool) {
        withAnimation(AppMotion.micro(reduceMotion)) {
            banner = StatusBanner(message: message, isError: isError)
        }
    }

    private func placementLabel(_ p: PluginViewPlacement) -> String {
        switch p {
        case .main: return _L("主视图", "Main Area")
        case .panel: return _L("停靠面板", "Docked Panel")
        case .sheet: return _L("独立弹窗", "Modal Sheet")
        }
    }
}

// MARK: - 列表行 & 图标徽章 & 内置市场

private struct PluginPackageRow: View {
    let pkg: PluginPackage
    let inspection: PluginInspection?
    let activeThemeID: String?

    private var hasActiveTheme: Bool {
        guard pkg.kind == .theme, let activeThemeID else { return false }
        return inspection?.themeSummaries.contains(where: { $0.fullThemeID == activeThemeID }) ?? false
    }

    private var hasIssues: Bool {
        !(inspection?.issues.isEmpty ?? true)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            PluginIconBadge(pkg: pkg, size: 34)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(pkg.displayName)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    if hasActiveTheme {
                        Text(_L("使用中", "Active"))
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(appAppearance.accent.opacity(0.16), in: Capsule())
                            .foregroundStyle(appAppearance.accent)
                    }
                    Spacer(minLength: 4)
                    if hasIssues {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .help(_L("存在校验警告", "Has validation warnings"))
                    } else if pkg.enabled {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .accessibilityLabel(_L("已启用", "Enabled"))
                    }
                }
                HStack(spacing: 5) {
                    if let swatch = inspection?.themeSummaries.first?.swatchHex,
                       let color = PluginCSS.color(from: swatch) {
                        Circle()
                            .fill(Color(nsColor: color))
                            .frame(width: 8, height: 8)
                    }
                    Text(pkg.kind.displayName)
                    Text("v\(pkg.version)")
                    if !pkg.isGlobal {
                        Text("· " + _L("工作台", "Workspace"))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                if !pkg.displayDesc.trimmed.isEmpty {
                    Text(pkg.displayDesc)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 5)
    }
}

private struct PluginIconBadge: View {
    let pkg: PluginPackage
    let size: CGFloat

    var body: some View {
        if let url = pkg.iconURL, let img = NSImage(contentsOf: url) {
            Image(nsImage: img).resizable().scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.22)
                    .fill(PluginPackage.tint(for: pkg.kind).opacity(0.16))
                    .frame(width: size, height: size)
                Image(systemName: pkg.iconSymbol)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(PluginPackage.tint(for: pkg.kind))
            }
        }
    }
}

private struct MarketCatalogSheet: View {
    @Environment(\.dismiss) private var dismiss
    let marketItems: [PluginPackage]
    let installedPackages: [PluginPackage]
    let onInstall: (PluginPackage) -> Void

    @State private var query = ""

    private var filtered: [PluginPackage] {
        let term = query.trimmed
        guard !term.isEmpty else { return marketItems }
        return marketItems.filter {
            [$0.displayName, $0.kind.displayName, $0.displayDesc].contains { $0.localizedStandardContains(term) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "square.grid.2x2")
                    .foregroundStyle(appAppearance.accent)
                Text(_LL("随手官方插件库", "MarkNote Built-in Market"))
                    .font(.headline)
                Spacer()
                Button(_LL("完成", "Done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()

            TextField(_L("搜索主题与模板包", "Search themes and templates"), text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 14).padding(.vertical, 10)

            List(filtered) { pkg in
                let installed = installedPackages.first { $0.id == pkg.id }
                HStack(spacing: 12) {
                    PluginIconBadge(pkg: pkg, size: 38)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(pkg.displayName).font(.callout.weight(.semibold))
                            Text(pkg.kind.displayName)
                                .font(.caption2)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(PluginPackage.tint(for: pkg.kind).opacity(0.14), in: Capsule())
                                .foregroundStyle(PluginPackage.tint(for: pkg.kind))
                            Text("v\(pkg.version)").font(.caption2).foregroundStyle(.tertiary)
                        }
                        if !pkg.displayDesc.trimmed.isEmpty {
                            Text(pkg.displayDesc)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    if let installed {
                        if installed.version == pkg.version {
                            HStack(spacing: 6) {
                                Text(installed.enabled ? _L("已启用", "Enabled") : _L("已安装", "Installed"))
                                    .font(.caption).foregroundStyle(.secondary)
                                Button(_L("重装", "Reinstall")) { onInstall(pkg) }
                                    .buttonStyle(.bordered).controlSize(.small)
                            }
                        } else {
                            Button(_L("更新到 v\(pkg.version)", "Update to v\(pkg.version)")) {
                                onInstall(pkg)
                            }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                        }
                    } else {
                        Button(_L("安装并启用", "Install & Enable")) {
                            onInstall(pkg)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
        }
        .frame(width: 640, height: 480)
    }
}
