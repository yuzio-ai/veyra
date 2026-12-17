import XCTest

final class AppArgumentsTests: XCTestCase {
    func testNormalLaunchAndFoundationOptionsRemainAvailable() throws {
        for arguments in [
            [],
            ["-psn_0_12345"],
            ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"],
            ["-codexHome", "/tmp/fixture"]
        ] {
            let parsed = try XCTUnwrap(AppArguments(arguments), String(describing: arguments))
            XCTAssertEqual(parsed.mode, .normal)
        }
    }

    #if DEBUG
    func testDiagnoseModeSupportsOptionalNetworkAndFoundationOptions() throws {
        let local = try XCTUnwrap(AppArguments(["--diagnose"]))
        XCTAssertEqual(local.mode, .diagnose)
        XCTAssertFalse(local.network)

        let network = try XCTUnwrap(AppArguments([
            "--diagnose", "--network", "-codexHome", "/tmp/fixture",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]))
        XCTAssertEqual(network.mode, .diagnose)
        XCTAssertTrue(network.network)

        XCTAssertNil(AppArguments(["--network"]))
        XCTAssertNil(AppArguments(["--diagnose", "--diagnose"]))
    }
    #endif

    func testRetiredAndUnknownCommandsFailBeforeAppStartup() {
        for arguments in [
            ["--unknown-command", "PRIVATE_VALUE"],
            ["--render-previews", "/tmp/fixture"],
            ["--preview-menu", "single"],
            ["--preview-focus-host", "/tmp/fixture", "--preview-lease", UUID().uuidString],
            ["--preview-lease", "fixture-token"],
            ["--show-menu"],
            ["--show-panel"],
            ["--capture-menu-to", "/tmp/snapshot"],
            ["--exercise-menu-to", "/tmp/fixture"],
            ["--preview-settings-only"],
            ["--exercise-settings"],
            ["-codexHome"],
            ["unexpected-value"],
            ["--energy-benchmark", "--diagnose"],
            ["--energy-benchmark", "--show-panel"]
        ] {
            XCTAssertNil(AppArguments(arguments), String(describing: arguments))
        }
    }
}
