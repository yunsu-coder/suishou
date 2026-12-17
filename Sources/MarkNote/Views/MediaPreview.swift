import AppKit
import AVKit
import SwiftUI

/// AppKit AVPlayerView 封装（SwiftUI VideoPlayer 在 macOS 上不稳，这版是应用里验证过的做法）。
struct MediaPlayerBox: NSViewRepresentable {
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

/// 通用媒体预览弹窗：图片可缩放（适应窗口 / 100% / 滑杆），视频可直接播放。
/// 采集候选（远程）与素材库（本地文件）共用。
struct MediaPreviewSheet: View {
    let title: String
    var subtitle: String?
    /// 图片地址（图片本身；视频候选传封面）
    var imageURL: URL?
    /// 可直接播放的视频地址（本地文件或直链 mp4/webm）
    var videoURL: URL?
    /// 原始页面（打开原图 / 看来源）
    var pageURL: URL?
    /// 视频没有直链时，是否尝试从页面解析出可播放地址（采集候选用）
    var resolvePlayableFromPage: Bool = false
    /// 额外操作按钮（例如采集里的「选中/取消」）
    var extra: AnyView?

    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1
    @State private var followsWindow = true
    @State private var magnificationStart: CGFloat?
    @State private var finishedLoading = false
    @State private var attempt = 0
    @State private var natural: CGSize?
    @State private var loaded: NSImage?
    @State private var fitScale: CGFloat = 1
    @State private var resolvingPlayable = false
    @State private var resolvedPlayable: URL?
    /// 取到本地的预览播片（B 站直链要带 Referer，系统播放器不带 → 先下临时文件再播）
    @State private var temporaryPlayback: URL?
    @State private var preparingPlayback = false
    /// 本地化下载进度（nil = 总长未知 → 流动条）
    @State private var playbackSample: DownloadProgressSample?
    @State private var resolvedQuality: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: 880, minHeight: 620)
        .background(Color(nsColor: appAppearance.editorBackground))
        .task(id: attempt) {
            finishedLoading = false
            await loadImage()
            guard !Task.isCancelled else { return }
            await resolvePlayableIfNeeded()
            guard !Task.isCancelled else { return }
            await prepareLocalPlayback()
            if !Task.isCancelled { finishedLoading = true }
        }
        .onDisappear {
            if let temporaryPlayback {
                try? FileManager.default.removeItem(at: temporaryPlayback)
                self.temporaryPlayback = nil
            }
        }
    }

    /// 视频候选只给页面地址时：抓页面找直链（og:video / JSON-LD / <video src>）
    private func resolvePlayableIfNeeded() async {
        guard resolvePlayableFromPage, videoURL == nil, let pageURL else { return }
        resolvingPlayable = true
        if let r = await CollectorVideoResolver.resolve(pageURL: pageURL) {
            resolvedPlayable = r.url
            resolvedQuality = r.quality
        }
        resolvingPlayable = false
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if let resolvedQuality, videoURL == nil {
                Text(resolvedQuality)
                    .font(.system(size: 10).monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(appAppearance.accent.opacity(0.16)))
                    .foregroundStyle(appAppearance.accent)
            }
            if videoURL != nil {
                Text(_L("可直接播放", "Playable"))
                    .font(.system(size: 10))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(appAppearance.accent.opacity(0.16)))
                    .foregroundStyle(appAppearance.accent)
            }
            if let natural {
                Text("\(Int(natural.width))×\(Int(natural.height))")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            if let extra { extra }
            if let pageURL {
                Button(_L("打开来源", "Open source")) {
                    NSWorkspace.shared.open(pageURL)
                }
                .controlSize(.small)
            }
            Button(_L("关闭", "Close")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// 能播就播：优先用「带请求头下好的本地副本」，本地方案失败再退回直链
    private func prepareLocalPlayback() async {
        guard let direct = videoURL ?? resolvedPlayable else { return }
        // The player can read originals directly. Only a downloaded preview belongs to us.
        guard !direct.isFileURL, !Task.isCancelled else { return }
        preparingPlayback = true
        playbackSample = nil
        // 下载回调在后台线程 → 切回主线程刷进度条
        let downloaded = await CollectorVideoResolver.downloadForPreview(direct, referer: pageURL) { s in
            Task { @MainActor in playbackSample = s }
        }
        if Task.isCancelled {
            if let downloaded { try? FileManager.default.removeItem(at: downloaded) }
            return
        }
        temporaryPlayback = downloaded
        preparingPlayback = false
    }

    @ViewBuilder
    private var content: some View {
        if let local = temporaryPlayback {
            MediaPlayerBox(url: local)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.92))
        } else if preparingPlayback {
            VStack(spacing: 12) {
                ThemeProgressBar(value: playbackSample?.fraction,
                                 label: _L("正在准备播放", "Preparing playback"),
                                 detail: playbackSample?.bytesText,
                                 height: 6)
                    .frame(width: 280)
                Text(_L("B 站等站点的直链要先本地化才能播（带防盗链请求头下载中）…",
                        "Direct links (Bilibili etc.) must be cached locally before playback…"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let playable = videoURL ?? resolvedPlayable {
            MediaPlayerBox(url: playable)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.92))
        } else if resolvingPlayable {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(_L("正在解析可播放地址…", "Resolving playable source…"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if resolvePlayableFromPage, let loaded {
            // 解析不到直链：给高清封面 + 一句实话（这类站点不提供直链，只能去原站看）
            VStack(spacing: 0) {
                ZStack {
                    Color.black.opacity(0.92)
                    Image(nsImage: loaded)
                        .resizable()
                        .scaledToFit()
                        .padding(10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(_L("这个站点没能解析出可下载的直链（B 站/抖音会优先走平台接口；仍失败时只能去原站播放）；此处显示高清封面。",
                            "No downloadable direct URL could be resolved — open the source to watch; showing the cover."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let pageURL {
                        Button(_L("去原站播放", "Open source")) { NSWorkspace.shared.open(pageURL) }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
        } else if let loaded {
            ZStack {
                Color(nsColor: appAppearance.editorBackground)
                GeometryReader { geo in
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: loaded)
                            .resizable()
                            .frame(width: (natural?.width ?? loaded.size.width) * zoom,
                                   height: (natural?.height ?? loaded.size.height) * zoom)
                            .padding(12)
                            .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                if followsWindow { setZoom(1) } else { fitWindow() }
                            }
                    }
                    .simultaneousGesture(MagnifyGesture()
                        .onChanged { value in
                            if magnificationStart == nil { magnificationStart = zoom }
                            setZoom((magnificationStart ?? zoom) * value.magnification)
                        }
                        .onEnded { _ in magnificationStart = nil })
                    .onAppear {
                        fitScale = fit(for: geo.size)
                        fitWindow()
                    }
                    .onChange(of: geo.size) { _, size in
                        fitScale = fit(for: size)
                        // 还没手动缩放过 → 一直保持「适应窗口」
                        if followsWindow { zoom = fitScale }
                    }
                }
            }
            Divider()
            zoomBar
        } else if finishedLoading {
            VStack(spacing: 12) {
                Image(systemName: "photo.badge.exclamationmark").font(.largeTitle)
                Text(_L("无法载入预览", "Preview unavailable")).font(.headline)
                HStack {
                    Button(_L("重试", "Retry")) { attempt += 1 }
                    if let imageURL, imageURL.isFileURL {
                        Button(_L("在 Finder 中显示", "Reveal in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([imageURL])
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(_L("正在加载…", "Loading…"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func setZoom(_ value: CGFloat) {
        followsWindow = false
        zoom = min(8, max(min(fitScale, 0.05), value))
    }

    private func fitWindow() {
        followsWindow = true
        zoom = fitScale
    }

    private var zoomBar: some View {
        HStack(spacing: 10) {
            Button { setZoom(zoom / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(.plain).keyboardShortcut("-", modifiers: .command)
            Slider(value: Binding(get: { Double(zoom) },
                                  set: { setZoom(CGFloat($0)) }), in: Double(min(0.05, fitScale, zoom))...8)
                .frame(width: 200)
            Button { setZoom(zoom * 1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(.plain).keyboardShortcut("=", modifiers: .command)
            Text("\(Int((zoom * 100).rounded()))%")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 46, alignment: .trailing)
            Button(_L("适应窗口", "Fit")) { fitWindow() }
                .controlSize(.small)
            Button("100%") { setZoom(1) }
                .controlSize(.small)
            Spacer()
            Text(_L("双击切换适应与 100% · 双指缩放", "Double-click to fit or view at 100% · Pinch to zoom"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func fit(for size: CGSize) -> CGFloat {
        guard let natural, natural.width > 1, natural.height > 1 else { return 1 }
        return max(0.001, min(8, (size.width - 28) / natural.width, (size.height - 28) / natural.height))
    }

    private func loadImage() async {
        guard let imageURL else { return }
        if imageURL.isFileURL {
            guard let img = await AssetThumbnail.image(for: imageURL, maxPixel: 4096) else { return }
            loaded = img
            natural = img.pixelSize ?? img.size
            return
        }
        // 远程（采集候选）：走 URLSession，失败时退回缩略图
        var req = URLRequest(url: imageURL)
        req.timeoutInterval = 25
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                     + "(KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let img = NSImage(data: data) else { return }
        loaded = img
        natural = img.pixelSize ?? img.size
    }
}

extension NSImage {
    /// 真实像素尺寸（NSImage.size 可能被 DPI 缩放）
    var pixelSize: CGSize? {
        guard let rep = representations.first else { return nil }
        return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
    }
}
