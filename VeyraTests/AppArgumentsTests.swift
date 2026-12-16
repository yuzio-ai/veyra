import XCTest

final class AppArgumentsTests: XCTestCase {
    func testParsedModePreservesLaunchAndIsolationOptions() throws {
        let options = try XCTUnwrap(AppArguments(["--preview-menu", "multiple", "--show-menu",
            "--exercise-menu-to", "/tmp/check", "--preview-appearance", "dark-increased",
            "--preview-reduce-transparency", "--exit-after-menu-checks", "-AppleLocale", "en_US"]))
        XCTAssertEqual(options.mode, .menu(.multiple))
        XCTAssertEqual(options.exercise?.path, "/tmp/check")
        XCTAssertEqual(options.appearance, .darkIncreased)
        XCTAssertTrue(options.reduceTransparency && options.showMenu && options.exitAfterChecks)
        XCTAssertFalse(options.allowsShortcut)
        XCTAssertTrue(try XCTUnwrap(AppArguments(["--show-menu"])).allowsShortcut)
        XCTAssertFalse(try XCTUnwrap(AppArguments(["--show-panel"])).allowsShortcut)
        XCTAssertFalse(try XCTUnwrap(AppArguments(["--capture-menu-to", "/tmp/snapshot"])).allowsShortcut)
        let diagnostic = try XCTUnwrap(AppArguments(["--diagnose", "--network"]))
        XCTAssertEqual(diagnostic.mode, .diagnose)
        XCTAssertTrue(diagnostic.network)
    }

    func testNormalLaunchAndFoundationOptionsRemainAvailable() {
        XCTAssertNotNil(AppArguments([]))
        XCTAssertNotNil(AppArguments(["-psn_0_12345"]))
        XCTAssertNotNil(AppArguments(["--diagnose", "--network", "-codexHome", "/tmp/fixture",
                                         "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]))
        XCTAssertNotNil(AppArguments(["--preview-menu", "multiple", "--show-menu",
                                         "--exercise-menu-to", "/tmp/fixture", "--preview-lease", "fixture-token"]))
    }

    func testUnknownCommandsAndIncompleteOptionsFailBeforeAppStartup() {
        for arguments in [["--unknown-command", "PRIVATE_VALUE"], ["--render-previews"],
                          ["--preview-lease", "--diagnose"], ["--preview-menu", ""],
                          ["-codexHome"], ["unexpected-value"],
                          ["--energy-benchmark", "--diagnose"], ["--energy-benchmark", "--show-panel"]] {
            XCTAssertNil(AppArguments(arguments))
        }
    }
    func testRemovedUnknownAndDuplicatePreviewValuesAreRejected() {
        for arguments in [
            ["--preview-menu", "custom-model"], ["--preview-menu", "dsh-only"],
            ["--preview-menu", "dsh-idle"], ["--preview-menu", "dsh-unknown"], ["--preview-menu", "dsh-error"],
            ["--render-previews", "/tmp/fixture", "--preview-dsh-only"], ["--preview-menu", "unknown-scenario"],
            ["--preview-menu", "single", "--preview-appearance", "purple"],
            ["--preview-menu", "single", "--preview-menu", "multiple"]
        ] {
            XCTAssertNil(AppArguments(arguments), String(describing: arguments))
        }
    }

    func testPreviewModifiersRequireTheirFixtureMode() {
        for arguments in [
            ["--preview-settings-only"], ["--preview-dsh-only"], ["--exercise-settings"],
            ["--exercise-settings-only"], ["--preview-appearance", "dark"],
            ["--preview-reduce-transparency"], ["--exercise-menu-to", "/tmp/fixture"],
            ["--exit-after-menu-checks"], ["--network"],
            ["--diagnose", "--preview-menu", "single"],
            ["--render-previews", "/tmp/fixture", "--preview-menu", "single"]
        ] {
            XCTAssertNil(AppArguments(arguments), String(describing: arguments))
        }
    }

    func testValidPreviewAndSmokeTestModesRemainSupported() {
        for arguments in [
            ["--render-previews", "/tmp/fixture", "--exercise-settings"],
            ["--render-previews", "/tmp/fixture", "--preview-settings-only"],
            ["--preview-menu", "tasks-only", "--preview-appearance", "dark-increased", "--show-menu",
             "--exercise-menu-to", "/tmp/fixture", "--exit-after-menu-checks"],
            ["--preview-focus-host", "/tmp/fixture", "--preview-lease", UUID().uuidString],
            ["--show-panel"], ["--capture-menu-to", "/tmp/fixture/menu.png"]
        ] {
            XCTAssertNotNil(AppArguments(arguments), String(describing: arguments))
        }
    }

}
