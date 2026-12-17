import AppKit
import CoreImage
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// 图站“巨幅白边画布”修复。
///
/// 部分站点会把真正约 480px 的图片嵌进 9999×9999 的纯色/透明画布，文件头尺寸因此达标，
/// 但素材库里只剩正中心一个小点。这里用缩略图找非背景内容边界，再让 Core Image 只渲染
/// 真正的内容区域；原文件不改，派生预览写入应用缓存。
enum ImageContentCropper {

    struct Result {
        let data: Data
        let ext: String
        let pixelSize: CGSize
    }

    /// 只处理明显异常的巨幅画布，避免误裁普通留白摄影/设计稿。
    static let minimumCanvasSide: CGFloat = 5_000

    private static let renderQueue = DispatchQueue(
        label: "com.gzhysu.marknote.asset-crop", qos: .userInitiated)

    /// 给 QuickLook/大图预览使用的派生文件。普通图片直接返回原 URL。
    static func preparedURL(for url: URL,
                            minimumSourceSide: CGFloat = minimumCanvasSide) async -> URL {
        await withCheckedContinuation { continuation in
            renderQueue.async {
                continuation.resume(returning: preparedURLSync(
                    url, minimumSourceSide: minimumSourceSide))
            }
        }
    }

    /// 素材库/预览首次请求可能已经生成过派生文件；先查缓存，避免重复扫描巨图。
    static func preparedURLIfCached(for url: URL,
                                    minimumSourceSide: CGFloat = minimumCanvasSide) -> URL? {
        guard mightNeedPreparation(for: url, minimumSourceSide: minimumSourceSide) else { return nil }
        let destination = cacheDestination(for: url)
        return FileManager.default.fileExists(atPath: destination.path) ? destination : nil
    }

    /// 只看图片头尺寸，不扫描像素。用于决定是否把裁剪工作放到后台。
    static func mightNeedPreparation(for url: URL,
                                     minimumSourceSide: CGFloat = minimumCanvasSide) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let original = pixelSize(of: source) else { return false }
        return max(original.width, original.height) >= minimumSourceSide
    }

    /// 下载/粘贴入库前原地裁掉异常画布；普通图返回 nil，保持原字节不动。
    static func normalizedData(_ data: Data, ext: String,
                               minimumSourceSide: CGFloat = minimumCanvasSide) -> Result? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let original = pixelSize(of: source),
              max(original.width, original.height) >= minimumSourceSide,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1_600,
              ] as CFDictionary),
              let bounds = contentBounds(in: thumbnail, width: thumbnail.width, height: thumbnail.height),
              isPathological(bounds: bounds, in: CGSize(width: thumbnail.width, height: thumbnail.height)) else {
            return nil
        }

        let destinationExt = normalizedExtension(for: ext)
        guard let ci = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let extent = ci.extent
        let sx = extent.width / CGFloat(thumbnail.width)
        let sy = extent.height / CGFloat(thumbnail.height)
        // 位图扫描与 Core Image 都使用左下角原点。
        let crop = CGRect(
            x: extent.minX + bounds.minX * sx,
            y: extent.minY + bounds.minY * sy,
            width: max(1, bounds.width * sx),
            height: max(1, bounds.height * sy)
        ).integral.intersection(extent)
        guard crop.width > 8, crop.height > 8 else { return nil }
        let shifted = ci.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        guard let rendered = render(shifted, opaque: !hasAlpha(data: data, ext: ext)),
              let encoded = encode(rendered, ext: destinationExt) else { return nil }
        return Result(data: encoded,
                      ext: destinationExt,
                      pixelSize: CGSize(width: rendered.width, height: rendered.height))
    }

    // MARK: - 派生缓存

    private static func preparedURLSync(_ url: URL,
                                        minimumSourceSide: CGFloat) -> URL {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let original = pixelSize(of: source),
              max(original.width, original.height) >= minimumSourceSide else { return url }
        let destination = cacheDestination(for: url)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }

        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1_600,
              ] as CFDictionary),
              let bounds = contentBounds(in: thumbnail, width: thumbnail.width, height: thumbnail.height),
              isPathological(bounds: bounds, in: CGSize(width: thumbnail.width, height: thumbnail.height)) else {
            return url
        }

        let ext = normalizedExtension(for: url.pathExtension)
        try? FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        guard let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return url }
        let extent = ci.extent
        let sx = extent.width / CGFloat(thumbnail.width)
        let sy = extent.height / CGFloat(thumbnail.height)
        let crop = CGRect(
            x: extent.minX + bounds.minX * sx,
            y: extent.minY + bounds.minY * sy,
            width: max(1, bounds.width * sx),
            height: max(1, bounds.height * sy)
        ).integral.intersection(extent)
        guard crop.width > 8, crop.height > 8 else { return url }
        let shifted = ci.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        guard let rendered = render(shifted, opaque: true),
              let data = encode(rendered, ext: ext),
              (try? data.write(to: destination, options: .atomic)) != nil else { return url }
        return destination
    }

    private static func cacheDestination(for url: URL) -> URL {
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate?.timeIntervalSince1970) ?? 0
        let digest = SHA256.hash(data: Data("\(url.path)|\(mtime)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let ext = normalizedExtension(for: url.pathExtension)
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MarkNote/asset-crops", isDirectory: true)
            .appendingPathComponent("\(digest).\(ext)")
    }

    // MARK: - 内容边界

    /// 返回左下角坐标系中的非背景区域。背景取四角样本；四角本身不一致时不冒险裁切。
    static func contentBounds(in image: CGImage, width: Int, height: Int) -> CGRect? {
        guard width > 2, height > 2 else { return nil }
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        guard let ctx = CGContext(data: &pixels, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // 统一到 Core Graphics 位图坐标后扫描。
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int, Int) {
            let i = y * bytesPerRow + x * bytesPerPixel
            return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]), Int(pixels[i + 3]))
        }
        let samples = [pixel(1, 1), pixel(width - 2, 1),
                       pixel(1, height - 2), pixel(width - 2, height - 2)]
        let bg = samples[0]
        let uniformCorners = samples.dropFirst().allSatisfy { c in
            abs(c.0 - bg.0) <= 12 && abs(c.1 - bg.1) <= 12 &&
            abs(c.2 - bg.2) <= 12 && abs(c.3 - bg.3) <= 12
        }
        guard uniformCorners else { return nil }

        let tolerance = 18
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = y * bytesPerRow
            for x in 0..<width {
                let i = row + x * bytesPerPixel
                let a = Int(pixels[i + 3])
                let differs = bg.3 == 0
                    ? a > 12
                    : (abs(Int(pixels[i]) - bg.0) > tolerance ||
                       abs(Int(pixels[i + 1]) - bg.1) > tolerance ||
                       abs(Int(pixels[i + 2]) - bg.2) > tolerance ||
                       abs(a - bg.3) > tolerance)
                if differs {
                    minX = min(minX, x); minY = min(minY, y)
                    maxX = max(maxX, x); maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    static func isPathological(bounds: CGRect, in size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        let coverage = bounds.width * bounds.height / (size.width * size.height)
        return coverage < 0.30 ||
            bounds.width / size.width < 0.36 ||
            bounds.height / size.height < 0.36
    }

    // MARK: - 编码

    private static func render(_ image: CIImage, opaque: Bool) -> CGImage? {
        let context = CIContext(options: [
            .cacheIntermediates: false,
            .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        ])
        let colorSpace = CGColorSpace(name: opaque ? CGColorSpace.sRGB : CGColorSpace.sRGB)
        return context.createCGImage(image, from: image.extent,
                                     format: opaque ? .RGBA8 : .RGBA8,
                                     colorSpace: colorSpace)
    }

    private static func encode(_ image: CGImage, ext: String) -> Data? {
        let type: UTType = ext == "png" ? .png : (ext == "tiff" ? .tiff : .jpeg)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, type.identifier as CFString, 1, nil) else { return nil }
        let props: CFDictionary? = type == .jpeg
            ? [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
            : nil
        CGImageDestinationAddImage(destination, image, props)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func normalizedExtension(for ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg", "png", "tiff", "tif": return ext.lowercased() == "jpeg" ? "jpg" : ext.lowercased()
        default: return "png"
        }
    }

    private static func pixelSize(of source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?,
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    private static func hasAlpha(data: Data, ext: String) -> Bool {
        ["png", "tiff", "tif", "webp", "heic"].contains(ext.lowercased())
    }
}
