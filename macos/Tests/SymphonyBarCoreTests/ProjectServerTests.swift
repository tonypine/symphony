import XCTest
@testable import SymphonyBarCore

final class ProjectServerTests: XCTestCase {
    private let config = """
        # Symphony operator config.
        verification:
          enabled: true
          dev_server:
            build_cmd: scripts/qa-server-build.sh
            start_cmd: "scripts/qa-server-start.sh"  # the hub
            health_check_url: "http://127.0.0.1:${SYMPHONY_VERIFICATION_PORT}/api/v1/state"
            health_timeout_ms: 600_000
            stop_signal: INT
            stop_timeout_ms: 0  # stops at once
        workspaces:
          root: ~/work

        """

    private let configServer = ProjectServerSettings(
        buildCmd: "scripts/qa-server-build.sh",
        startCmd: "scripts/qa-server-start.sh",
        healthCheckURL: "http://127.0.0.1:${SYMPHONY_VERIFICATION_PORT}/api/v1/state",
        healthTimeoutMs: 600_000,
        stopSignal: .int,
        stopTimeoutMs: 0
    )

    // MARK: Reading

    func testReadsTheSettings() throws {
        XCTAssertEqual(try ProjectServerSettings.values(in: config), configServer)
    }

    func testMissingEmptyAndNullKeysReadAsSymphonysDefaults() throws {
        let defaults = ProjectServerSettings()
        XCTAssertNil(defaults.buildCmd)
        XCTAssertEqual(defaults.startCmd, "")
        XCTAssertEqual(defaults.healthCheckURL, "")
        XCTAssertEqual(defaults.healthTimeoutMs, 30_000)
        XCTAssertEqual(defaults.stopSignal, .term)
        XCTAssertEqual(defaults.stopTimeoutMs, 10_000)
        for yaml in [
            "",
            "verification:\n  enabled: true\n",
            "verification: {}\n",
            "verification:\n  dev_server: ~\n",
            "verification:\n  dev_server:\n    build_cmd: null\n    health_timeout_ms: ~\n    stop_signal:\n",
        ] {
            XCTAssertEqual(try ProjectServerSettings.values(in: yaml), defaults, yaml)
        }
    }

    func testReadsEverySignal() throws {
        for signal in ProjectServerStopSignal.allCases {
            let yaml = "verification:\n  dev_server:\n    stop_signal: \"\(signal.rawValue)\"\n"
            XCTAssertEqual(try ProjectServerSettings.values(in: yaml).stopSignal, signal)
        }
    }

    func testRefusesValuesItCannotRead() {
        for (yaml, expected) in [
            ("verification:\n  dev_server:\n    stop_signal: TERMINATE\n", SettingsYAMLError.unreadable(key: "dev_server.stop_signal", value: "TERMINATE")),
            ("verification:\n  dev_server:\n    health_timeout_ms: 0\n", .unreadable(key: "dev_server.health_timeout_ms", value: "0")),
            ("verification:\n  dev_server:\n    stop_timeout_ms: -1\n", .unreadable(key: "dev_server.stop_timeout_ms", value: "-1")),
            ("verification:\n  dev_server: {start_cmd: x}\n", .notABlock("dev_server")),
        ] {
            XCTAssertThrowsError(try ProjectServerSettings.values(in: yaml), yaml) { error in
                XCTAssertEqual(error as? SettingsYAMLError, expected, yaml)
            }
        }
    }

    // MARK: Writing

    func testWritesNothingWhenNothingChanged() throws {
        XCTAssertEqual(try ProjectServerSettings.updating(config, from: configServer, to: configServer), config)
    }

    func testChangesOnlyTheSettingsThatDiffer() throws {
        var new = configServer
        new.buildCmd = nil
        new.startCmd = "make serve"
        new.stopSignal = .kill
        let updated = try ProjectServerSettings.updating(config, from: configServer, to: new)
        XCTAssertEqual(updated, """
            # Symphony operator config.
            verification:
              enabled: true
              dev_server:
                build_cmd: null
                start_cmd: "make serve"  # the hub
                health_check_url: "http://127.0.0.1:${SYMPHONY_VERIFICATION_PORT}/api/v1/state"
                health_timeout_ms: 600_000
                stop_signal: KILL
                stop_timeout_ms: 0  # stops at once
            workspaces:
              root: ~/work

            """)
        XCTAssertEqual(try ProjectServerSettings.values(in: updated), new)
    }

    func testInsertsTheSettingsInOrderAndTheSectionsAboveThem() throws {
        let new = ProjectServerSettings(
            buildCmd: "make", startCmd: "make serve", healthCheckURL: "http://127.0.0.1:8090/", healthTimeoutMs: 1_000,
            stopSignal: .hup, stopTimeoutMs: 500
        )
        XCTAssertEqual(
            try ProjectServerSettings.updating("", from: ProjectServerSettings(), to: new),
            """
            verification:
              dev_server:
                build_cmd: "make"
                start_cmd: "make serve"
                health_check_url: "http://127.0.0.1:8090/"
                health_timeout_ms: 1000
                stop_signal: HUP
                stop_timeout_ms: 500

            """
        )
        for yaml in ["workspaces:\n  root: ~/work\n", "verification: {}\n", "verification:\n  enabled: true\n  dev_server: ~\n"] {
            let updated = try ProjectServerSettings.updating(yaml, from: ProjectServerSettings(), to: new)
            XCTAssertEqual(try ProjectServerSettings.values(in: updated), new, updated)
        }
        XCTAssertThrowsError(try ProjectServerSettings.updating("verification: {enabled: true}\n", from: ProjectServerSettings(), to: new)) { error in
            XCTAssertEqual(error as? SettingsYAMLError, .notABlock("verification"))
        }
    }

    func testTrimmedTrimsTheTextAndTakesABlankBuildAsNone() {
        let server = ProjectServerSettings(buildCmd: "  ", startCmd: " make serve ", healthCheckURL: " http://x/ ")
        XCTAssertEqual(server.trimmed(), ProjectServerSettings(buildCmd: nil, startCmd: "make serve", healthCheckURL: "http://x/"))
    }

    // MARK: File

    func testWritesTheFileOnlyWhenTheCheckPasses() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("symphony.yml").path
        try config.write(toFile: path, atomically: true, encoding: .utf8)
        let file = SymphonyConfigFile(path: path)

        XCTAssertEqual(try file.readProjectServer(), configServer)
        var new = configServer
        new.startCmd = "bin/server"

        let failed = try await file.writeProjectServer(new, from: configServer) { _ in .failed("nope") }
        XCTAssertEqual(failed, .failed("nope"))
        XCTAssertEqual(try file.readProjectServer(), configServer)

        let passed = try await file.writeProjectServer(new, from: configServer) { _ in .passed }
        XCTAssertEqual(passed, .passed)
        XCTAssertEqual(try file.readProjectServer(), new)
    }

    func testReadsEscapedDoubleQuotedValues() throws {
        XCTAssertEqual(try SettingsYAML.scalar("\"say \\\"hi\\\"\\\\ \\/ \\n\\t\"", key: "a"), "say \"hi\"\\ / \n\t")
        for value in ["\"open", "\"\\q\""] {
            XCTAssertThrowsError(try SettingsYAML.scalar(value, key: "a")) { error in
                XCTAssertEqual(error as? SettingsYAMLError, .unreadable(key: "a", value: value))
            }
        }
    }

    func testAnErrorSaysWhatToChangeByHand() {
        XCTAssertEqual(
            SettingsYAMLError.notABlock("verification").errorDescription,
            "`verification:` in symphony.yml is not an indented block. Change its settings by hand."
        )
        XCTAssertEqual(
            SettingsYAMLError.unreadable(key: "stop_timeout_ms", value: "soon").errorDescription,
            "`stop_timeout_ms: soon` in symphony.yml can't be read here. Change it by hand."
        )
    }

    /// The Settings page's QA fixture holds the project's server, run on Symphony's host.
    func testTheSettingsQAFixtureHoldsTheProjectServer() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/director-app/settings-project-server/config/symphony.yml")
        let server = try ProjectServerSettings.values(in: String(contentsOf: url, encoding: .utf8))
        XCTAssertEqual(server, ProjectServerSettings(
            buildCmd: "scripts/qa-server-build.sh",
            startCmd: "scripts/qa-server-start.sh",
            healthCheckURL: "http://127.0.0.1:${SYMPHONY_VERIFICATION_PORT}/api/v1/state",
            healthTimeoutMs: 600_000
        ))
    }
}
