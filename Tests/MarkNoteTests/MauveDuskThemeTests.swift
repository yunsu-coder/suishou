import XCTest
@testable import MarkNote

final class MauveDuskThemeTests: XCTestCase {
    func testBundledThemeHasArtworkAndConsistentEditorColors() throws {
        let theme = try XCTUnwrap(MauveDusk.theme)
        let css = try String(contentsOfFile: theme.cssFile, encoding: .utf8)
        let parsed = PluginCSS.parse(css)
        for variant in ["dawn", "night"] {
            let vars = PluginCSS.vars(parsed, variant: variant, dark: variant == "night")
            XCTAssertEqual(vars["--bg"], "#FFFCF8")
            XCTAssertEqual(vars["--accent"], theme.swatchHex)
            XCTAssertNotNil(PluginCSS.color(from: vars["--md-h1"]))
        }
        XCTAssertNotNil(MauveDusk.artwork)
    }

    @MainActor
    func testDefaultsToBundledThemeWithNoInstalledThemes() throws {
        let (store, root) = try TestEnv.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        PluginManager.shared.scan(workspaceDir: store.notesDir)
        let packages = PluginManager.shared.allPackages()
        if packages.contains(where: { $0.kind == .theme }) {
            throw XCTSkip("This machine has an installed third-party theme")
        }
        XCTAssertEqual(PluginManager.shared.allThemes().map(\.id), [MauveDusk.id])
        XCTAssertEqual(PluginManager.shared.enabledTheme()?.id, MauveDusk.id)
    }
}
