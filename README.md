# 随手 MarkNote · macOS 原生 Markdown 笔记

![随手 MarkNote · Local-first Markdown notes](docs/showcase/social.jpg)

**简体中文** · [English](README.en.md) · [下载 macOS 版](https://github.com/yunsu-coder/suishou/releases/latest) · [查看示例](docs/showcase/README.md) · [反馈问题](https://github.com/yunsu-coder/suishou/issues)

随手把一个普通文件夹变成写作工作台。打开已有的 Markdown 笔记，在左边写、右边预览。读到一句好文字，按 **⌘⇧E** 摘到灵感板，和参考图、批注排在一起，再生成一篇新笔记。

*Local-first Markdown editor for macOS, built with SwiftUI and AppKit. Collect excerpts, arrange visual references and publish plain Markdown files.*

![随手的分屏编辑界面，左侧是文件夹，中间是 Markdown 源码，右侧是离线渲染的预览](docs/showcase/editor.jpg)

**macOS 14+** · **普通文件存储** · **离线预览** · **按需启用 AI**

[快速开始](#快速开始) · [从素材到笔记](#从素材到笔记) · [插件](#插件) · [快捷键](#快捷键) · [备份与迁移](#备份与迁移) · [开发说明](#开发说明)

## 快速开始

| 你想做什么 | 从这里开始 |
| --- | --- |
| 直接安装 | [下载 v2.2.0 DMG](https://github.com/yunsu-coder/suishou/releases/download/v2.2.0/MarkNote-2.2.0-arm64.dmg) · Apple 芯片 · macOS 14+ · 临时签名，未经 Apple 公证 |
| 使用灵感板、原文摘录和拼图 | v2.2.0 已内置这些功能。将随手拖入「应用程序」，打开笔记后从拼图菜单开始 |
| 先看看实际效果 | 浏览[《黄昏来信》图文示例](docs/showcase/README.md)，无需安装 |

### 从源码运行

准备好 Git、Xcode 和 Swift 工具链。首次下载项目时运行以下命令。

```bash
git clone https://github.com/yunsu-coder/suishou.git
cd suishou
./scripts/build-app.sh --preview
open "build/随手优化版.app"
```

打开应用后，按 `⌘⇧O` 选择工作台。可以直接选择已有的 Markdown 文件夹，也可以从空文件夹开始，按 `⌘N` 新建第一篇笔记。要体验摘录和拼图，先在顶部拼图菜单的「管理插件」中安装并启用「灵感板」。

### 日常更新

在仓库目录中运行 `git pull --ff-only` 获取最新提交，然后重新执行 `./scripts/build-app.sh --preview`。若有本地修改，请先妥善保存。退出旧版后再启动新应用。

<details>
<summary>本机快捷更新、其他运行方式与日志</summary>

如果构建脚本提示已安装到 `~/Applications/随手优化版.app`，可以将这份应用固定到 Dock。支持 **⌥⌘R** 的版本可从应用菜单检查本地更新，保存笔记后重启或重新构建。该功能读取本地源码，包含未提交的改动，不会自动拉取 GitHub。没有快捷键时请使用上方的手动更新步骤。

- `swift run` 适合开发调试，无需打包。
- `./scripts/build-app.sh` 构建普通版「随手.app」，部署到 `~/Applications`，有写入权限时也会部署到 `/Applications`，并注册 Markdown 文件关联。
- 应用内更新失败时，可查看 `~/Library/Logs/随手-更新.log`。

</details>

## 从素材到笔记

<img align="right" src="docs/showcase/board-export.jpg" alt="灵感板实际导出的星夜风格图文拼图" width="220">

例如，想为小说整理一组「雨夜车站」的场景参考，可以这样做。

1. **收集素材。** 打开顶部拼图菜单，选择「素材采集」。每行粘贴一个网址，检查有效链接后抓取，勾选想保存的内容。已有本地图片时，打开「素材网格」的导入菜单，选择文件或粘贴截图。
2. **筛选和标记。** 采集完成后点「查看本批」。用 `⌘` 单击多选，点数量菜单批量添加「车站」「夜景」等标签。以后可以按文件名、标签、来源标题或站点搜索，也可以从筛选菜单找回最近 10 批采集。
3. **编排灵感板。** 把选中的素材带到「灵感板」，选择或新建一块板，再确认加入。拖动卡片序号调整顺序，给图片写短注，右键在两张图之间插入文字卡。
4. **摘录原文。** 选好目标板后点「完成」。回到笔记编辑区，选中一段文字，按 **`⌘⇧E`** 或右键选择「摘录到当前灵感板」。摘录和批注分别保存，点击「回到原文」可以重新定位。
5. **生成笔记或分享。** 在灵感板底部选择输出方式。生成的 Markdown 是一篇独立笔记，后续修改灵感板不会覆盖它。

<br clear="right">

| 输出方式 | 得到的内容 |
| --- | --- |
| 生成笔记 | 工作台内的新 Markdown 文件，引用已有素材，重名时自动加序号 |
| 复制 Markdown | 带工作台相对路径的正文，可粘贴到其他笔记 |
| 导出原件 | 独立文件夹，内含 `index.md` 和 `assets/`，适合整组迁移 |
| 灵感拼图 | 选择 1 至 9 张图片，调整标题、底色、裁切和短注，复制图片或保存为 1280 × 1600 PNG |

摘录保留选中时的原文。来源笔记改写后，如果找不到原句或无法区分重复内容，应用会打开笔记并提示。导出前可关闭「附标签和来源」，隐藏附加的来源信息。

## 插件

从顶部拼图菜单进入 **管理插件**，在本地插件库安装并启用需要的工具。按 `⌘⇧P` 可以搜索已启用的插件。若菜单里找不到下列入口，先检查对应插件是否已启用。

| 工具 | 用途 |
| --- | --- |
| [素材采集](plugins-market/view-collector/) | 从链接、网页或搜索候选中选择内容，图片和可下载的视频存入素材库，文章和小说可保存为 Markdown |
| [素材网格](plugins-market/view-asset-grid/README.md) | 瀑布流浏览、连续预览、收藏、标签、批量插入、查找引用和跨工作台复制 |
| [灵感板](plugins-market/view-inspiration/README.md) | 混排图片、视频、附件、摘录和文字卡，生成笔记与拼图 |
| [卡片墙](plugins-market/view-note-cards/) | 按日期浏览笔记，筛选加星内容和待办事项 |
| [流程图](plugins-market/view-flowchart/) | 拖动图形、连线和分组，调整样式并导出 PNG |
| [终端](plugins-market/view-terminal/) | 在工作台内运行命令，支持拆分终端 |
| 笔记模板 | 从[课程笔记](plugins-market/template-class/)、[日记](plugins-market/template-journal/)或[待办清单](plugins-market/template-todo/)开始写作 |

插件包通过 `manifest.json` 和数据文件声明功能，界面由应用渲染。工作台插件位于 `.plugins/<id>/`，全局插件位于 `~/Library/Application Support/MarkNote/plugins/<id>/`。

## 写作与阅读

- **编辑与预览**　切换仅编辑、分屏和仅预览三种模式。通过标题大纲定位章节，按 `⌘⇧R` 进入专注阅读，按 `Esc` 退出。
- **界面与主题**　随应用提供「暮紫」主题和欢迎插画。没有可用的插件主题时使用暮紫。支持简体中文、英文和跟随系统语言。
- **Markdown**　支持任务列表、表格、脚注、高亮、上下标、下划线、多级编号、Callout、KaTeX 公式和 Mermaid 图表。预览资源随应用提供，可离线渲染。
- **代码文件**　按文件类型显示语法高亮和行号。支持 Swift、C/C++、Python、JavaScript、TypeScript、Go、Rust、HTML、CSS、JSON、YAML 等常用语言。可在设置里调整括号匹配、当前行高亮和代码智能等选项。
- **AI 助手**　在「设置 → 模型服务」中配置自己的 API Key，按 `⌥⌘A` 打开问答面板。支持通过 `@文件名` 引用工作台文件、整理对话和辅助写作。

本地写作、浏览和灵感板不需要 AI。联网采集需要访问目标站点，部分内容需要登录或受站点限制。使用 AI 时，请留意发送给模型服务的内容及服务商费用。

## 快捷键

| 快捷键 | 功能 |
| --- | --- |
| `⌘N` / `⌘S` | 新建文件 / 立即保存 |
| `⌘P` | 按名称快速打开文件 |
| `⌘⇧P` / `⌃⇧P` | 打开命令面板 |
| `⌘⇧I` / `⌘⇧O` | 导入文件 / 切换工作台 |
| `⌘1` / `⌘2` / `⌘3` | 仅编辑 / 分屏 / 仅预览 |
| `⌘F` / `⌘⇧F` | 查找 / 替换 |
| `⌘⇧R` | 切换专注阅读 |
| `⌘B` / `⌘W` | 切换文件栏 / 关闭当前标签 |
| `⌥⌘↑` / `⌥⌘↓` | 上一篇 / 下一篇 |
| `⌥⌘⌫` | 将选中文件移到废纸篓 |
| `⌘⇧M` | 切换素材面板 |
| `⌘⇧E` | 将编辑区选中的文字摘录到当前灵感板 |
| `⌘J` | 切换终端面板 |
| `⌥⌘A` | 切换 AI 面板 |
| `⌘,` | 打开设置 |
| `⌥⌘R` | 检查本地更新（仅支持该快捷键的构建） |

**素材网格**　指针位于网格时按 `⌘F` 搜索素材。选中图片后按空格预览，左右方向键翻页，`F` 切换收藏，双击切换适应窗口与 100%，`Esc` 关闭预览。

**灵感板**　按 `⌘↩` 生成笔记。在拼图编辑器中按 `⌘S` 保存 PNG。

## 备份与迁移

**请备份整个工作台文件夹，包括隐藏文件。** 只复制 Markdown 会遗漏素材、灵感板和标签。工作台内常见的文件如下。

| 路径 | 内容 |
| --- | --- |
| `*.md`、`*.txt` 等 | 普通文本笔记，可直接使用其他编辑器打开 |
| `source/` | 按类型存放的图片、视频、音频和附件原件 |
| `.asset-library.json` | 收藏、标签、采集来源和批次信息 |
| `.asset-order.json` | 素材手动排序 |
| `.inspiration-boards.json` | 灵感板、卡片顺序、摘录、批注及素材引用 |
| `.plugins/` | 此工作台单独安装的插件 |

- 图片短引用 `![说明](img/文件名.png)` 对应 `source/image/`。其他文件可用 `@[文件名](相对路径)` 显示为附件卡。要在其他工具中使用灵感板内容，建议选择「导出原件」，并保留整个导出目录。
- 素材详情按文件名查找笔记提及，可能包含纯文字提及或同名文件。清理未引用素材会跳过收藏和已保存的灵感板素材。手动删除原件仍会影响引用，从废纸篓恢复文件也不会恢复已删除的标签、收藏和来源。
- 从 Finder 改名或移动文件可能导致引用失效。删除来源笔记不会删除灵感板上已经保存的摘录。
- 全局插件、应用偏好和模型服务配置独立于工作台。分享工作台前，请检查隐藏文件中的摘录和来源信息。

## 开发说明

项目采用 Swift Package Manager，界面使用 SwiftUI 和 AppKit。编辑器基于 `NSTextView`，预览使用 `WKWebView` 和本地渲染资源。终端依赖 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)（MIT），源码随仓库提供。

| 目录 | 内容 |
| --- | --- |
| [Sources/MarkNote](Sources/MarkNote/) | 应用入口、菜单和功能模块 |
| [Editor](Sources/MarkNote/Editor/) | 原生编辑器、语法高亮和大纲 |
| [Models](Sources/MarkNote/Models/) | 素材、采集、灵感板、模板及主题模型 |
| [Store](Sources/MarkNote/Store/) | 工作台、笔记存储、插件管理和本地更新 |
| [Views](Sources/MarkNote/Views/) | 编辑、预览、设置和插件界面 |
| [Resources](Sources/MarkNote/Resources/) | 预览脚本、样式、插画和离线依赖 |
| [plugins-market](plugins-market/) | 本地插件库 |
| [Tests/MarkNoteTests](Tests/MarkNoteTests/) | 测试用例 |
| [scripts/build-app.sh](scripts/build-app.sh) | 构建、打包、签名和本地安装 |

## 反馈与参与

遇到问题时，可以先[搜索已有讨论](https://github.com/yunsu-coder/suishou/issues)，再[提交 Issue](https://github.com/yunsu-coder/suishou/issues/new)。请附上 macOS 版本、应用版本或提交号、复现步骤和预期结果。分享示例前请移除私人笔记、API Key 和登录信息。

如果随手帮到了你，欢迎点亮 **Star**，或把[图文示例](docs/showcase/README.md)分享给同样喜欢用 Markdown 写作的朋友。
