import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Render the same fixed-size SwiftUI composition for the preview, clipboard and PNG.
struct BoardPosterView: View {
    struct Photo: Identifiable {
        let item: NotesStore.AttachmentItem
        let caption: String
        var id: String { item.id }
    }

    let photos: [Photo]
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String>
    @State private var title: String
    @State private var subtitle = ""
    @State private var series = "INSPIRATION"
    @State private var dark = false
    @State private var fill = true
    @State private var showCaptions = false
    @State private var images: [String: NSImage] = [:]
    @State private var failed: Set<String> = []
    @State private var message: String?
    @State private var retry = 0

    init(title: String, photos: [Photo]) {
        self.photos = photos
        _selected = State(initialValue: Set(photos.prefix(9).map(\.id)))
        _title = State(initialValue: title)
        _dark = State(initialValue: appAppearance.dark)
    }

    private var chosen: [Photo] { photos.filter { selected.contains($0.id) } }
    private var ready: Bool { !selected.isEmpty && selected.allSatisfy { images[$0] != nil } }
    private var accent: Color { appAppearance.accent }

    var body: some View {
        HStack(spacing: 0) {
            GeometryReader { geo in
                let scale = max(0.1, min((geo.size.width - 36) / 640, (geo.size.height - 36) / 800))
                poster.shadow(color: .black.opacity(0.16), radius: 14, y: 5)
                    .scaleEffect(scale).position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .background(accent.opacity(0.07))
            Divider()
            controls.frame(width: 270).padding(18)
        }
        .frame(minWidth: 764, idealWidth: 850, minHeight: 530, idealHeight: 640)
        .background(Color(nsColor: appAppearance.editorBackground))
        .task(id: LoadRequest(selection: selected, retry: retry)) {
            message = nil
            failed = []
            images = images.filter { selected.contains($0.key) }
            for photo in chosen where images[photo.id] == nil {
                guard !Task.isCancelled else { return }
                let image = await AssetThumbnail.image(for: photo.item.url, maxPixel: 1600)
                guard !Task.isCancelled else { return }
                if let image { images[photo.id] = image }
                else { failed.insert(photo.id) }
            }
        }
    }

    private struct LoadRequest: Equatable {
        let selection: Set<String>
        let retry: Int
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(_L("灵感拼图", "Collage"), systemImage: "square.grid.3x3.fill")
                    .font(.headline).foregroundStyle(accent)
                Spacer()
                Button(_L("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                TextField(_L("系列", "Series"), text: $series)
                Button { series = "" } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.plain).help(_L("清除系列名", "Hide series name"))
            }
            TextField(_L("标题", "Title"), text: $title)
            TextField(_L("副标题（选填）", "Optional subtitle"), text: $subtitle)
            Picker(_L("底色", "Paper"), selection: $dark) {
                Text(_L("晨光", "Light")).tag(false)
                Text(_L("星夜", "Dark")).tag(true)
            }.pickerStyle(.segmented)
            Picker(_L("构图", "Framing"), selection: $fill) {
                Text(_L("铺满裁切", "Fill")).tag(true)
                Text(_L("完整保留", "Fit")).tag(false)
            }.pickerStyle(.segmented)
            Toggle(_L("附上卡片短注", "Show captions"), isOn: $showCaptions)
            Divider()
            HStack {
                Text(_L("按板上顺序排版", "In board order")).font(.caption)
                Spacer()
                Text("\(selected.count) / 9").font(.caption.monospacedDigit())
                Button(_L("清空", "Clear")) { selected = [] }.controlSize(.small)
            }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(photos) { photo in
                        let active = selected.contains(photo.id)
                        Button {
                            if active { selected.remove(photo.id) }
                            else if selected.count < 9 { selected.insert(photo.id) }
                        } label: {
                            AssetThumbView(item: photo.item, symbol: "photo")
                                .frame(width: 58, height: 58).background(accent.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(active ? accent : .clear, lineWidth: 2))
                                .overlay(alignment: .topTrailing) {
                                    if active {
                                        Image(systemName: failed.contains(photo.id) ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                                            .symbolRenderingMode(.palette).foregroundStyle(.white, failed.contains(photo.id) ? .orange : accent)
                                            .padding(3)
                                    }
                                }
                        }.buttonStyle(.plain).help(photo.item.name).disabled(!active && selected.count >= 9)
                    }
                }
            }
            if !failed.isEmpty {
                Button(_L("部分图片未能加载，点此重试", "Retry missing photos")) { retry += 1 }
                    .buttonStyle(.plain).foregroundStyle(.orange)
            } else if let message {
                Text(message).font(.caption).lineLimit(2)
            } else {
                Text(_L("1280 × 1600 · 仅导出画面中的内容", "1280 × 1600 · Only visible content is exported"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(_L("复制图片", "Copy image")) { output(copy: true) }
                Spacer()
                Button(_L("保存 PNG…", "Save PNG…")) { output(copy: false) }
                    .buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
            }.disabled(!ready)
        }
    }

    private var ink: Color { dark ? Color(white: 0.97) : Color(red: 0.12, green: 0.13, blue: 0.21) }

    /// The last row is always filled. A three- or five-photo layout has a wide leading row.
    private var rows: [[Photo]] {
        let layouts = [[], [1], [1,1], [1,2], [2,2], [2,3], [3,3], [2,2,3], [2,3,3], [3,3,3]]
        let list = chosen
        var start = 0
        return layouts[list.count].map { count in
            defer { start += count }
            return Array(list[start..<(start + count)])
        }
    }

    private var poster: some View {
        let lines = rows
        let area: CGFloat = subtitle.trimmed.isEmpty ? 636 : 612
        let height = (area - 10 * CGFloat(max(0, lines.count - 1))) / CGFloat(max(1, lines.count))
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(accent)
                Text(series).tracking(3).lineLimit(1).fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Rectangle().fill(ink.opacity(0.22)).frame(height: 1)
                Text(String(format: "%02d", selected.count)).monospacedDigit()
            }.font(.system(size: 13, weight: .bold, design: .rounded)).frame(height: 20)
            Text(title).font(.system(size: 36, weight: .bold, design: .rounded)).lineLimit(1)
                .minimumScaleFactor(0.55).frame(height: 56)
            if !subtitle.trimmed.isEmpty {
                Text(subtitle).font(.system(size: 16, weight: .medium)).foregroundStyle(ink.opacity(0.72))
                    .lineLimit(1).frame(height: 24)
            }
            Spacer().frame(height: 16)
            VStack(spacing: 10) {
                ForEach(lines.indices, id: \.self) { row in
                    let columns = lines[row].count
                    let width = (576 - 10 * CGFloat(columns - 1)) / CGFloat(columns)
                    HStack(spacing: 10) {
                        ForEach(lines[row]) { photo in
                            cell(photo, width: width, height: height)
                        }
                    }
                }
            }.frame(width: 576, height: area)
        }
        .foregroundStyle(ink).frame(width: 576, height: 728).frame(width: 640, height: 800)
        .background(dark ? Color(red: 0.075, green: 0.08, blue: 0.145) : Color(red: 1, green: 0.99, blue: 0.97))
        .overlay(alignment: .topTrailing) {
            Circle().fill(accent.opacity(0.075)).frame(width: 240, height: 240).offset(x: 80, y: -142)
        }.clipped()
    }

    private func cell(_ photo: Photo, width: CGFloat, height: CGFloat) -> some View {
        let captioned = showCaptions && !photo.caption.trimmed.isEmpty
        return VStack(spacing: 0) {
            ZStack {
                ink.opacity(0.06)
                if let image = images[photo.id] {
                    Image(nsImage: image).resizable().interpolation(.high)
                        .aspectRatio(contentMode: fill ? .fill : .fit)
                        .frame(width: width, height: height - (captioned ? 34 : 0)).clipped()
                } else { Image(systemName: "photo").font(.title) }
            }.frame(width: width, height: height - (captioned ? 34 : 0))
            if captioned {
                Text(photo.caption).lineLimit(1).font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 8).frame(width: width, height: 34, alignment: .leading)
                    .background(ink.opacity(0.075))
            }
        }.frame(width: width, height: height).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @MainActor private func output(copy: Bool) {
        guard ready else { return }
        let renderer = ImageRenderer(content: poster)
        renderer.scale = 2
        renderer.isOpaque = true
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            message = _L("无法生成拼图", "Unable to render collage")
            return
        }
        if copy {
            let pb = NSPasteboard.general
            pb.clearContents()
            message = pb.setData(png, forType: .png) ? _L("已复制图片", "Image copied") : _L("复制失败", "Copy failed")
        } else {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = NotesStore.noteStem(title) + ".png"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                try png.write(to: url, options: .atomic)
                message = _L("已保存到 \(url.lastPathComponent)", "Saved \(url.lastPathComponent)")
            } catch { message = error.localizedDescription }
        }
    }
}
