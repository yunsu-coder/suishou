import XCTest
@testable import MarkNote

/// 视图插件（声明式）：解码、注册、隔离门槛。
final class ViewPluginTests: XCTestCase {

    @MainActor
    func testAssetCleanupChecksDraftAndUncachedNotes() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = root.appendingPathComponent("source/img", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try Data().write(to: assets.appendingPathComponent("draft.jpg"))
        try Data().write(to: assets.appendingPathComponent("large.jpg"))
        let largeNote = root.appendingPathComponent("large.md")
        let text = String(repeating: "x", count: 520 * 1024) + "\n![large](source/img/large.jpg)"
        try text.write(to: largeNote, atomically: true, encoding: .utf8)
        XCTAssertTrue(store.createNote(title: "draft.md", category: ""))
        store.textChanged("![draft](source/img/draft.jpg)")

        let counts = store.assetReferenceCounts(verifyOnDisk: true)
        XCTAssertEqual(counts["draft.jpg"], 1)
        XCTAssertEqual(counts["large.jpg"], 1)
    }

    @MainActor
    private func makePackage(_ viewsJSON: String, manifestID: String = "view-test") throws -> (PluginManager, URL) {
        let (_, temp) = try TestEnv.makeStore()
        let dir = temp.appendingPathComponent(".plugins/\(manifestID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        { "id": "\(manifestID)", "name": "测试视图", "version": "1.0.0", "kind": "views", "main": "views.json" }
        """.write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try viewsJSON.write(to: dir.appendingPathComponent("views.json"), atomically: true, encoding: .utf8)
        UserDefaults.standard.set(true, forKey: "pluginEnabled.\(manifestID)")
        let pm = PluginManager.shared
        pm.scan(workspaceDir: temp)
        return (pm, temp)
    }

    /// 合法的卡片墙声明：注册成功，且带出 scope / placement / options。
    @MainActor
    func testNoteCardsViewRegisters() throws {
        let (pm, id) = try makePackage("""
        [ { "id": "cards", "name": "卡片墙", "type": "noteCards", "scope": "workspace",
            "placement": "main", "options": { "previewLines": 6, "actions": ["open","star"] } } ]
        """)
        defer {
            UserDefaults.standard.removeObject(forKey: "pluginEnabled.view-test")
            _ = id
        }
        let views = pm.allViews().filter { $0.type == .noteCards }
        XCTAssertEqual(views.count, 1, "卡片墙应注册为一个视图")
        let v = try XCTUnwrap(views.first)
        XCTAssertEqual(v.scope, .workspace)
        XCTAssertEqual(v.placement, .main)
        XCTAssertEqual(v.previewLines, 6)
        XCTAssertTrue(pm.viewIssues(for: "view-test").isEmpty)
        XCTAssertNotNil(pm.mainAreaView(type: .noteCards), "主区域视图应可被查询到")
    }

    /// 隔离门槛：读笔记内容的卡片墙声明成 global 必须被拦截（不进列表）。
    @MainActor
    func testNoteCardsRejectsGlobalScope() throws {
        let (pm, _) = try makePackage("""
        [ { "id": "cards", "name": "越权卡片墙", "type": "noteCards", "scope": "global", "placement": "main" } ]
        """, manifestID: "view-bad-scope")
        defer { UserDefaults.standard.removeObject(forKey: "pluginEnabled.view-bad-scope") }
        XCTAssertTrue(pm.allViews().filter { $0.name == "越权卡片墙" }.isEmpty)
        XCTAssertTrue(pm.viewIssues(for: "view-bad-scope").contains { $0.contains("workspace") },
                      "应给出「必须 workspace」的原因")
    }

    /// 未知视图类型 / 未知 placement 一律拒绝（插件不能自定义渲染器）。
    @MainActor
    func testUnknownTypeAndPlacementRejected() throws {
        let (pm, _) = try makePackage("""
        [ { "id": "a", "name": "未知类型", "type": "customHTML", "scope": "workspace", "placement": "main" },
          { "id": "b", "name": "未知位置", "type": "assetGrid", "scope": "workspace", "placement": "floating" } ]
        """, manifestID: "view-bad-type")
        defer { UserDefaults.standard.removeObject(forKey: "pluginEnabled.view-bad-type") }
        XCTAssertTrue(pm.allViews().filter { $0.dir.contains("view-bad-type") }.isEmpty)
        let issues = pm.viewIssues(for: "view-bad-type")
        XCTAssertTrue(issues.contains { $0.contains("未知视图类型") })
        XCTAssertTrue(issues.contains { $0.contains("placement") })
    }

    /// 卡片墙只收笔记：素材文件（png/pdf/zip…）不进卡片；预览去掉 Markdown 标记。
    @MainActor
    func testCardsOnlyIncludeNotesAndPlainPreview() {
        XCTAssertTrue(NoteCardsView.isNoteFile("随手.md"))
        XCTAssertTrue(NoteCardsView.isNoteFile("source/周记.txt"))
        XCTAssertTrue(NoteCardsView.isNoteFile("无扩展名笔记"))
        XCTAssertFalse(NoteCardsView.isNoteFile("source/image/img-1.png"))
        XCTAssertFalse(NoteCardsView.isNoteFile("source/pdf/文档.pdf"))
        XCTAssertFalse(NoteCardsView.isNoteFile("source/mp4/录屏.mp4"))

        XCTAssertEqual(NoteCardsView.folderLabel("source/image"), "image")
        XCTAssertEqual(NoteCardsView.folderLabel(""), "根目录")

        XCTAssertEqual(NoteCardsView.plainText("**粗体**与`代码`"), "粗体与代码")
        XCTAssertEqual(NoteCardsView.plainText("- [ ] 待办事项"), "待办事项")
        XCTAssertEqual(NoteCardsView.plainText("==高光==文本"), "高光文本")
    }

    /// 素材网格：注册为 panel 视图；同样受「必须 workspace」的隔离门槛约束。
    @MainActor
    func testAssetGridRegistersAndRejectsGlobal() throws {
        let (pm, _) = try makePackage("""
        [ { "id": "assets", "name": "素材网格", "type": "assetGrid", "scope": "workspace",
            "placement": "panel", "options": { "dirs": ["source"], "showRefCount": true } } ]
        """, manifestID: "view-asset-ok")
        defer { UserDefaults.standard.removeObject(forKey: "pluginEnabled.view-asset-ok") }
        let assets = pm.allViews().filter { $0.type == .assetGrid }
        XCTAssertEqual(assets.count, 1)
        XCTAssertEqual(assets.first?.placement, .panel)
        XCTAssertEqual(assets.first?.options.dirs, ["source"])

        let (pm2, _) = try makePackage("""
        [ { "id": "assets", "name": "越权素材", "type": "assetGrid", "scope": "global", "placement": "panel" } ]
        """, manifestID: "view-asset-bad")
        defer { UserDefaults.standard.removeObject(forKey: "pluginEnabled.view-asset-bad") }
        XCTAssertTrue(pm2.allViews().filter { $0.name == "越权素材" }.isEmpty)
        XCTAssertTrue(pm2.viewIssues(for: "view-asset-bad").contains { $0.contains("workspace") })
    }

    /// 素材面板的小工具函数：标题去扩展名、大小格式化、类型图标。
    func testAssetHelpers() {
        XCTAssertEqual(AssetGridView.title("09-11-手绘线稿.png"), "09-11-手绘线稿")
        XCTAssertEqual(AssetGridView.sizeLabel(2048), "2 KB")
        XCTAssertEqual(AssetGridView.sizeLabel(3 * 1024 * 1024), "3.0 MB")
        XCTAssertEqual(AssetGridView.symbol(for: "pdf"), "doc.richtext")
        XCTAssertEqual(AssetGridView.symbol(for: "mp4"), "film")
        XCTAssertEqual(AssetGridView.symbol(for: "zip"), "archivebox")
    }

    /// 插入 / 复制 / 拖拽三处共用同一套引用写法（拖进编辑器后长得和手动插入完全一致）。
    func testAssetReferenceSyntaxMatchesAssetKind() {
        // 图片 → 行内图片
        XCTAssertEqual(AssetSyntax.reference(name: "09-11-手绘线稿.png", path: "img/09-11-手绘线稿.png"),
                       "![09-11-手绘线稿](img/09-11-手绘线稿.png)")
        // 视频 / 音频 → 内嵌播放器（不再伪装成图片）
        XCTAssertEqual(AssetSyntax.reference(name: "v.mp4", path: "source/mp4/v.mp4"),
                       "<video src=\"source/mp4/v.mp4\" controls></video>")
        XCTAssertEqual(AssetSyntax.reference(name: "录屏 09-12.mov", path: "source/mp4/录屏 09-12.mov"),
                       "<video src=\"source/mp4/录屏%2009-12.mov\" controls></video>")
        XCTAssertEqual(AssetSyntax.reference(name: "bgm.mp3", path: "source/audio/bgm.mp3"),
                       "<audio src=\"source/audio/bgm.mp3\" controls></audio>")
        // 其他文件 → 附件卡；含空格/括号的路径做编码，避免破坏语法
        XCTAssertEqual(AssetSyntax.reference(name: "1 (1).pdf", path: "source/pdf/1 (1).pdf"),
                       "@[1 (1)](source/pdf/1%20%281%29.pdf)")
        // 百分号文件名 → %25（且不二次编码）
        XCTAssertEqual(AssetSyntax.reference(name: "100%.png", path: "img/100%.png"),
                       "![100%](img/100%25.png)")
    }

    /// 素材类型判定 + 视频时长文案。
    func testAssetKindAndDurationLabel() {
        XCTAssertEqual(AssetSyntax.kind(forExt: "PNG"), .image)
        XCTAssertEqual(AssetSyntax.kind(forExt: "mov"), .video)
        XCTAssertEqual(AssetSyntax.kind(forExt: "mp4"), .video)
        XCTAssertEqual(AssetSyntax.kind(forExt: "mp3"), .audio)
        XCTAssertEqual(AssetSyntax.kind(forExt: "pdf"), .file)
        XCTAssertEqual(AssetSyntax.kind(forExt: "zip"), .file)
        XCTAssertEqual(AssetGridView.durationLabel(65), "1:05")
        XCTAssertEqual(AssetGridView.durationLabel(3723), "1:02:03")
    }

    /// 素材入库命名「日期-描述」：日期取来源修改时间；时间戳样式的长数字噪声剔除。
    func testMaterialNamingDateAndDescription() {
        var comps = DateComponents()
        comps.year = 2026; comps.month = 9; comps.day = 2
        let sep2 = Calendar(identifier: .gregorian).date(from: comps)!
        XCTAssertEqual(NotesStore.materialBaseName(originalName: "3.png", modified: sep2), "09-02-3")
        XCTAssertEqual(NotesStore.materialBaseName(originalName: "录屏 2026-08-08 18.08.12.mov", modified: sep2),
                       "09-02-录屏-2026-08-08-18.08.12", "空格压成 -，文件名可安全写进 Markdown 引用")
        XCTAssertEqual(NotesStore.materialBaseName(originalName: "1787423369627-95bdc4.png", modified: sep2),
                       "09-02-95bdc4", "时间戳样式长数字剔除后仍有描述")
        XCTAssertEqual(NotesStore.materialBaseName(originalName: "1787423369627.png", modified: sep2),
                       "09-02-1787423369627", "剔除后为空则保留原名，避免变成无意义名")
        XCTAssertEqual(NotesStore.materialBaseName(originalName: "", modified: sep2), "09-02-asset",
                       "无描述 → 兜底 asset")
        XCTAssertEqual(NotesStore.materialBaseName(originalName: "a/b:c.png", modified: sep2), "09-02-b-c",
                       "路径部分被丢弃，非法分隔符替换为 -")
    }

    /// 外部拖入分派：文本 → 导入为笔记；图片/视频 → 素材入库（source/ 下「日期-描述」命名）。
    @MainActor
    func testExternalDropRoutesTextToNotesAndMediaToAssets() throws {
        let (store, dir) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 文本 → 笔记导入
        let md = dir.appendingPathComponent("外稿.md")
        try "# 外稿\n".write(to: md, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.handleExternalDrop(md, category: nil), .noteImported)

        // 图片 → 素材入库（img/ 短引用 + source/image 落盘）
        let png = dir.appendingPathComponent("图 片.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: png)
        guard case .assetStored(let rel) = store.handleExternalDrop(png, category: nil) else {
            return XCTFail("图片应入库为素材")
        }
        XCTAssertTrue(rel.hasPrefix("img/"), "图片走 img/ 短引用，实际：\(rel)")
        XCTAssertTrue(rel.contains("-图-片"), "命名应带日期前缀与描述（空格压成 -），实际：\(rel)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("source/image").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: md.path), "笔记导入不得删除源文件")

        // 源文件仍在原处（复制语义，不是移动）
        XCTAssertTrue(FileManager.default.fileExists(atPath: png.path), "素材入库为复制，源文件保持不动")
    }

    /// 素材删除：文件移到废纸篓（可恢复）；不存在路径返回 false。
    @MainActor
    func testTrashAssetMovesToTrashAndMissingFails() throws {
        let (store, dir) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("待删.png")
        try Data([1, 2, 3]).write(to: src)
        XCTAssertTrue(store.trashAsset(src))
        XCTAssertFalse(FileManager.default.fileExists(atPath: src.path), "原路径应消失（已移入废纸篓）")
        XCTAssertFalse(store.trashAsset(src), "已不存在的文件返回 false")
    }

    /// 批量清理：一次把多个素材移入废纸篓（未被引用的那批），剩下的不受影响
    @MainActor
    func testBatchTrashUnreferencedAssets() throws {
        let (store, dir) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let imageDir = dir.appendingPathComponent("source/image", isDirectory: true)
        try FileManager.default.createDirectory(at: imageDir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for i in 1...4 {
            let u = imageDir.appendingPathComponent("09-13-批量-\(i).png")
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: u)
            urls.append(u)
        }
        // 让第 2 个「被引用」：笔记里写它的引用
        _ = store.createNote(title: "批量删除测试", category: "")
        store.textChanged("![图](img/09-13-批量-2.png)")
        store.saveCurrent()
        store.reloadIndex()
        TestEnv.pump()
        let counts = store.assetReferenceCounts()
        let unreferenced = urls.filter { (counts[$0.lastPathComponent] ?? 0) == 0 }
        XCTAssertEqual(unreferenced.count, 3, "4 个里应有 3 个未被引用：\(counts)")
        var failed = 0
        for u in unreferenced where !store.trashAsset(u) { failed += 1 }
        XCTAssertEqual(failed, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[1].path), "被引用的那个不该删")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[2].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[3].path))
    }

    /// 卡片墙待办统计：未勾选 / 总数按笔记聚合；无任务的笔记不入表。
    @MainActor
    func testTodoStats() throws {
        let (store, dir) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("test"), withIntermediateDirectories: true)
        try "# A\n- [ ] 待办一\n- [x] 已完成\n- [ ] 待办二\n"
            .write(to: dir.appendingPathComponent("test/A.md"), atomically: true, encoding: .utf8)
        try "# B\n没有任务清单\n".write(to: dir.appendingPathComponent("B.md"), atomically: true, encoding: .utf8)
        store.reloadIndex()
        TestEnv.pump()
        let stats = store.todoStats()
        XCTAssertEqual(stats["test/A.md"]?.open, 2, "两条未勾选")
        XCTAssertEqual(stats["test/A.md"]?.total, 3, "含已完成共三条")
        XCTAssertNil(stats["B.md"], "没有任务列表的笔记不入表")
    }

    /// 预览镜像指纹：覆盖同名资源（目录 mtime 不变）也必须被侦测到 ——
    /// 否则改了 preview.css/js 后，工作台 `.preview/` 镜像会长期停留在旧资源。
    func testPreviewMirrorFingerprintDetectsOverwrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mn-fp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("preview.js")
        try "abc".write(to: file, atomically: true, encoding: .utf8)
        let fp1 = PreviewView.resourcesFingerprint(dir)
        XCTAssertEqual(fp1, PreviewView.resourcesFingerprint(dir), "同内容指纹稳定")
        // 覆盖同名文件（条目不变，仅大小/时间变）→ 指纹必须变化
        try "abcd".write(to: file, atomically: true, encoding: .utf8)
        let fp2 = PreviewView.resourcesFingerprint(dir)
        XCTAssertNotEqual(fp1, fp2, "覆盖同名文件后指纹必须变化")
        XCTAssertTrue(fp2.contains("preview.js"), "指纹包含文件条目")
    }

    /// 跨工作台导入：复制进当前工作台、原库只读、同名加序号（隔离规则第 2 条）。
    @MainActor
    func testCrossWorkspaceImportCopiesAndNeverTouchesSource() throws {
        // 两个工作台：source（源）/ dest（当前）
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("mn-import-\(UUID().uuidString)")
        let srcRoot = base.appendingPathComponent("note")
        let dstRoot = base.appendingPathComponent("origin")
        defer { try? fm.removeItem(at: base) }

        let srcImg = srcRoot.appendingPathComponent("source/image")
        try fm.createDirectory(at: srcImg, withIntermediateDirectories: true)
        try "PNGDATA".write(to: srcImg.appendingPathComponent("封面.png"), atomically: true, encoding: .utf8)
        let srcPDF = srcRoot.appendingPathComponent("source/pdf")
        try fm.createDirectory(at: srcPDF, withIntermediateDirectories: true)
        try "PDF".write(to: srcPDF.appendingPathComponent("字段表.pdf"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: dstRoot, withIntermediateDirectories: true)

        // 扫描源工作台（只读）
        let found = NotesStore.scanAssets(in: srcRoot)
        XCTAssertEqual(found.count, 2, "应扫到两个素材")
        XCTAssertTrue(found.contains { $0.isImage && $0.name == "封面.png" })

        // 目标目录预置同名文件 → 导入必须加序号而不是覆盖
        let destImgDir = dstRoot.appendingPathComponent("source/image")
        try fm.createDirectory(at: destImgDir, withIntermediateDirectories: true)
        try "EXISTING".write(to: destImgDir.appendingPathComponent("封面.png"), atomically: true, encoding: .utf8)

        let previous = UserDefaults.standard.string(forKey: NotesStore.kDirKey)
        UserDefaults.standard.set(dstRoot.path, forKey: NotesStore.kDirKey)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: NotesStore.kDirKey) }
            else { UserDefaults.standard.removeObject(forKey: NotesStore.kDirKey) }
        }
        let store = NotesStore()
        let result = store.importAssets(from: found.map(\.url))
        XCTAssertEqual(result.ok, 2, "两个素材都该导入成功")
        XCTAssertEqual(result.failed, 0)

        // 目标工作台：新文件存在、且没有覆盖已有同名文件
        let destNames = try fm.contentsOfDirectory(atPath: destImgDir.path).sorted()
        XCTAssertTrue(destNames.contains("封面.png"))
        XCTAssertTrue(destNames.contains("封面 (1).png"), "同名应自动加序号，实际：\(destNames)")
        let preserved = try String(contentsOf: destImgDir.appendingPathComponent("封面.png"), encoding: .utf8)
        XCTAssertEqual(preserved, "EXISTING", "已有文件绝不能被覆盖")
        XCTAssertTrue(fm.fileExists(atPath: dstRoot.appendingPathComponent("source/pdf/字段表.pdf").path))

        // 源工作台只读：文件一个不少、内容不变
        let srcNames = try fm.contentsOfDirectory(atPath: srcImg.path).sorted()
        XCTAssertEqual(srcNames, ["封面.png"])
        XCTAssertEqual(try String(contentsOf: srcImg.appendingPathComponent("封面.png"), encoding: .utf8), "PNGDATA")
    }
}

/// 素材多选规则（批量删除的基础）
final class AssetSelectionTests: XCTestCase {
    private let ordered = ["a", "b", "c", "d", "e"]

    func testPlainClickSelectsSingle() {
        let r = AssetSelection.apply(current: ["a", "b"], clicked: "c", ordered: ordered,
                                     anchor: "a", command: false, shift: false)
        XCTAssertEqual(r.selection, ["c"])
        XCTAssertEqual(r.anchor, "c")
    }

    func testCommandClickToggles() {
        var r = AssetSelection.apply(current: ["a"], clicked: "c", ordered: ordered,
                                     anchor: "a", command: true, shift: false)
        XCTAssertEqual(r.selection, ["a", "c"], "⌘ 点击加选")
        r = AssetSelection.apply(current: r.selection, clicked: "a", ordered: ordered,
                                 anchor: r.anchor, command: true, shift: false)
        XCTAssertEqual(r.selection, ["c"], "⌘ 再点取消该项")
    }

    func testShiftClickSelectsRange() {
        let forward = AssetSelection.apply(current: ["a"], clicked: "d", ordered: ordered,
                                           anchor: "a", command: false, shift: true)
        XCTAssertEqual(forward.selection, ["a", "b", "c", "d"], "⇧ 向后选区间")
        let backward = AssetSelection.apply(current: ["e"], clicked: "b", ordered: ordered,
                                            anchor: "e", command: false, shift: true)
        XCTAssertEqual(backward.selection, ["b", "c", "d", "e"], "⇧ 向前选区间")
    }

    func testShiftWithoutAnchorFallsBackToSingle() {
        let r = AssetSelection.apply(current: ["a"], clicked: "c", ordered: ordered,
                                     anchor: nil, command: false, shift: true)
        XCTAssertEqual(r.selection, ["c"])
    }
}
