# MarkNote (随手) · Native Markdown notes for macOS

![随手 MarkNote · Local-first Markdown notes](docs/showcase/social.jpg)

[简体中文](README.md) · **English** · [Download for Mac](https://github.com/yunsu-coder/suishou/releases/latest) · [See a real example](docs/showcase/README.md) · [Issues](https://github.com/yunsu-coder/suishou/issues)

Open a folder of Markdown files and start writing. MarkNote pairs a native editor with an offline preview. Collect passages and visual references on an inspiration board, add your own comments, then turn the board into a new Markdown note or a shareable collage.

![MarkNote on macOS with the file browser, Markdown source and rendered preview side by side](docs/showcase/editor.jpg)

**macOS 14+** · **SwiftUI and AppKit** · **Local files** · **Optional AI**

## Get started

[Download v2.2.0 for Apple silicon](https://github.com/yunsu-coder/suishou/releases/download/v2.2.0/MarkNote-2.2.0-arm64.dmg) · macOS 14+. Drag MarkNote into Applications. The app includes inspiration boards, excerpts and collage export. It is ad-hoc signed and has not been notarized by Apple.

With Git, Xcode and the Swift toolchain installed, run the following commands.

```bash
git clone https://github.com/yunsu-coder/suishou.git
cd suishou
./scripts/build-app.sh --preview
open "build/随手优化版.app"
```

Press **⌘⇧O** to choose a workspace folder. Open your current Markdown collection or start with an empty folder and press **⌘N**. To try the board workflow, open the puzzle-piece menu, choose **Manage Plugins** and enable **Inspiration Boards**, **Asset Grid** and **Asset Collector**.

To update a clean checkout, run `git pull --ff-only` and repeat the preview build. Quit the previous app before opening the new build. On builds that offer **⌥⌘R**, the in-app updater checks the local checkout, including uncommitted source changes. Fetch changes from GitHub separately.

## From reading to writing

<img align="right" src="docs/showcase/board-export.jpg" width="220" alt="A Letter at Dusk, a collage exported by MarkNote">

1. **Capture a passage.** Choose a board, return to the editor, select text and press **⌘⇧E**. Your annotation stays separate from the quoted words. Jump back to the original when you need context.
2. **Collect references.** Import local files, paste screenshots or review web links. The collector shows candidates before you save them. Some sites require login or restrict downloads.
3. **Organize a scene.** Filter by tags or favorites and send a selection to the board. Drag card numbers to reorder them. Insert Markdown text cards between images.
4. **Publish.** Generate a note, copy Markdown or export a portable folder with `index.md` and the original files in `assets/`. For a visual summary, arrange up to nine images in a 1280 × 1600 PNG.

<br clear="right">

[See the exported collage and corresponding Markdown](docs/showcase/README.md)

## Editor and tools

- Switch between editing, split view and preview. Use the heading outline for longer documents and focus mode for reading.
- Render tables, tasks, footnotes, callouts, math with KaTeX, diagrams with Mermaid and highlighted code blocks offline.
- Browse notes on a card wall, draw flowcharts, use templates or open a terminal backed by [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm).
- Configure your own API key in Settings for AI assistance. Check what you send to the provider and its pricing. Local writing, preview and boards work without AI.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘N` / `⌘S` | New file / Save |
| `⌘P` | Quick open |
| `⌘⇧P` or `⌃⇧P` | Command palette |
| `⌘⇧O` | Switch workspace |
| `⌘1` / `⌘2` / `⌘3` | Edit / Split / Preview |
| `⌘F` / `⌘⇧F` | Find / Replace |
| `⌘⇧R` | Reading focus |
| `⌘⇧M` | Asset panel |
| `⌘⇧E` | Capture selection in the active board |
| `⌘↩` | Create a note from a board |
| `⌘J` | Terminal |
| `⌥⌘A` | AI panel |

In the asset grid, select an image and press **Space** to preview it. Use the arrow keys to browse, **F** to toggle a favorite and **Esc** to close.

## Backups and portability

Back up the entire workspace, including hidden files. Notes are plain files. The `source/` folder holds originals, `.asset-library.json` stores tags, favorites and source metadata, `.asset-order.json` stores custom ordering, and `.inspiration-boards.json` holds board layouts, annotations and captured passages. Deleting a source note does not remove its copied excerpts.

Moving files in Finder can break references. The app resolves `img/` to `source/image/`. Use **Export Originals** when sharing a board with other Markdown tools. Review source information and private content before sharing.

## Development and feedback

Use `swift run` for development. The [app source](Sources/MarkNote/), [plugin library](plugins-market/), [tests](Tests/MarkNoteTests/) and [build script](scripts/build-app.sh) are in this repository. Running the build script without `--preview` installs the regular app and registers Markdown file associations.

[Report a problem](https://github.com/yunsu-coder/suishou/issues/new) with the macOS version, app version or commit, steps to reproduce and expected behavior. Remove personal notes and credentials from examples. If MarkNote helps you write, a star or a link to the [example](docs/showcase/README.md) helps other writers find it.
