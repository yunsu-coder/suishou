import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import MarkNote

final class ImageContentCropperTests: XCTestCase {

    func testContentBoundsUsesVisualContentInsteadOfHugeCanvas() throws {
        let image = try XCTUnwrap(makeCanvas(width: 600, height: 500,
                                             content: CGRect(x: 20, y: 30, width: 120, height: 80)))
        let bounds = try XCTUnwrap(ImageContentCropper.contentBounds(in: image,
                                                                    width: image.width,
                                                                    height: image.height))
        XCTAssertEqual(bounds.minX, 20, accuracy: 1)
        XCTAssertEqual(bounds.minY, 390, accuracy: 1, "CGContext 内容位于左下坐标系 y=390")
        XCTAssertEqual(bounds.width, 120, accuracy: 2)
        XCTAssertEqual(bounds.height, 80, accuracy: 2)
        XCTAssertTrue(ImageContentCropper.isPathological(bounds: bounds,
                                                         in: CGSize(width: 600, height: 500)))
    }

    func testAbnormalCanvasIsCroppedWhenSaved() throws {
        let image = try XCTUnwrap(makeCanvas(width: 800, height: 700,
                                             content: CGRect(x: 50, y: 40, width: 180, height: 140)))
        let data = try XCTUnwrap(encodeJPEG(image))
        let result = try XCTUnwrap(ImageContentCropper.normalizedData(data, ext: "jpg",
                                                                      minimumSourceSide: 500))
        XCTAssertEqual(result.pixelSize.width, 180, accuracy: 2)
        XCTAssertEqual(result.pixelSize.height, 140, accuracy: 2)
        XCTAssertLessThan(result.data.count, data.count, "裁掉巨幅空白后文件应变小")
        XCTAssertTrue(try isMostlyRed(result.data), "裁切坐标不能镜像到画布另一侧")
    }

    func testNormalImageIsLeftUntouched() throws {
        let image = try XCTUnwrap(makeCanvas(width: 640, height: 480,
                                             content: CGRect(x: 40, y: 40, width: 560, height: 400)))
        let data = try XCTUnwrap(encodeJPEG(image))
        XCTAssertNil(ImageContentCropper.normalizedData(data, ext: "jpg", minimumSourceSide: 500))
    }

    func testPreparedURLCropsLegacyAssetAndIsReusedFromCache() async throws {
        let image = try XCTUnwrap(makeCanvas(width: 800, height: 700,
                                             content: CGRect(x: 50, y: 40, width: 180, height: 140)))
        let data = try XCTUnwrap(encodeJPEG(image))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("marknote-crop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("legacy.jpg")
        try data.write(to: source)
        defer { try? FileManager.default.removeItem(at: dir) }

        let prepared = await ImageContentCropper.preparedURL(for: source, minimumSourceSide: 500)
        defer { try? FileManager.default.removeItem(at: prepared) }
        XCTAssertNotEqual(prepared.standardizedFileURL, source.standardizedFileURL)

        let cached = try XCTUnwrap(ImageContentCropper.preparedURLIfCached(
            for: source, minimumSourceSide: 500))
        XCTAssertEqual(cached.standardizedFileURL, prepared.standardizedFileURL)

        let croppedSource = try XCTUnwrap(CGImageSourceCreateWithURL(cached as CFURL, nil))
        let cropped = try XCTUnwrap(CGImageSourceCreateImageAtIndex(croppedSource, 0, nil))
        XCTAssertEqual(cropped.width, 180, accuracy: 2)
        XCTAssertEqual(cropped.height, 140, accuracy: 2)
    }

    private func makeCanvas(width: Int, height: Int, content: CGRect) -> CGImage? {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(NSColor.systemRed.cgColor)
        // CGContext 为左下原点；换算成画面左上角的测试坐标。
        ctx.fill(CGRect(x: content.minX, y: CGFloat(height) - content.maxY,
                        width: content.width, height: content.height))
        return ctx.makeImage()
    }

    private func encodeJPEG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    private func isMostlyRed(_ data: Data) throws -> Bool {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixel = [UInt8](repeating: 0, count: 4)
        let ctx = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1,
                                          bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel[0] > 180 && pixel[1] < 100 && pixel[2] < 100
    }
}
