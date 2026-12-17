import Foundation
import XCTest
@testable import MarkNote

final class PluginImportTests: XCTestCase {
    private func package(in root: URL, named name: String, id: String, main: String = "views.json") throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = ["id": id, "name": name, "version": "1", "kind": "views", "main": main]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("[]".utf8).write(to: folder.appendingPathComponent("views.json"))
        return folder
    }

    func testDuplicateIDAndFolderKeepOriginalPackage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = root.appendingPathComponent("installed")
        let original = try package(in: root.appendingPathComponent("original"), named: "Example", id: "demo")
        let sameID = try package(in: root, named: "Another Name", id: "demo")
        let sameFolder = try package(in: root, named: "Example", id: "different")
        XCTAssertEqual(try PluginManager.installPackage(from: original, into: installed).id, "demo")
        XCTAssertThrowsError(try PluginManager.installPackage(from: sameID, into: installed))
        XCTAssertThrowsError(try PluginManager.installPackage(from: sameFolder, into: installed))
        XCTAssertThrowsError(try PluginManager.installPackage(from: sameFolder, into: installed, replaceExisting: true))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installed.path), ["Example"])
        let payload = try Data(contentsOf: installed.appendingPathComponent("Example/manifest.json"))
        XCTAssertEqual(try JSONDecoder().decode(PluginManifest.self, from: payload).id, "demo")
    }

    func testInvalidPayloadAndMissingEntryDoNotLeavePartialInstall() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = root.appendingPathComponent("installed")
        let missing = try package(in: root, named: "Missing", id: "missing", main: "missing.json")
        let malformed = try package(in: root, named: "Malformed", id: "malformed")
        try Data("{".utf8).write(to: malformed.appendingPathComponent("views.json"))
        XCTAssertThrowsError(try PluginManager.installPackage(from: missing, into: installed))
        XCTAssertThrowsError(try PluginManager.installPackage(from: malformed, into: installed))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.path))
    }
}
