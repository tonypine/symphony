import XCTest
@testable import SymphonyBarCore

final class MacAppQAPlaybookTests: XCTestCase {
    private let config = """
        # Symphony operator config.
        auto_review:
          playbooks:
            macos_app:
              build: make -C macos app
              app: macos/build/App.app
              window_width_pixels: 1_440  # the laptop
              appearance: 'light'
            web:
              enabled: false

        workspaces:
          root: ~/work

        """

    private let configPlaybook = MacAppQAPlaybook(windowWidthInPixels: 1440, appearance: "light")

    // MARK: Reading

    func testReadsTheSettings() throws {
        XCTAssertEqual(try MacAppQAPlaybook.values(in: config), configPlaybook)
    }

    func testMissingEmptyAndNullKeysReadAsSymphonysDefaults() throws {
        let defaults = MacAppQAPlaybook(projectServer: ProjectServerSettings(), windowWidthInPixels: 5120, windowHeightInPixels: 2880, appearance: "dark")
        XCTAssertEqual(MacAppQAPlaybook(), defaults)
        for yaml in [
            "",
            "auto_review:\n  playbooks: {}\n",
            "auto_review:\n  playbooks:\n    macos_app:\n      build: make\n",
            "auto_review:\n  playbooks:\n    macos_app: ~\n",
            "auto_review:\n  playbooks:\n    macos_app:\n      window_width_pixels: ~\n      appearance: null\n",
        ] {
            XCTAssertEqual(try MacAppQAPlaybook.values(in: yaml), defaults, yaml)
        }
    }

    func testRefusesValuesItCannotRead() {
        for (yaml, expected) in [
            ("auto_review:\n  playbooks: {macos_app: {}}\n", MacAppQAPlaybookError.notABlock("playbooks")),
            ("auto_review:\n  playbooks:\n    macos_app:\n      window_height_pixels: soon\n", .unreadable(key: "window_height_pixels", value: "soon")),
            ("auto_review:\n  playbooks:\n    macos_app:\n      appearance: \"open\n", .unreadable(key: "appearance", value: "\"open")),
            ("auto_review:\n  playbooks:\n    macos_app:\n      appearance: \"\\q\"\n", .unreadable(key: "appearance", value: "\"\\q\"")),
        ] {
            XCTAssertThrowsError(try MacAppQAPlaybook.values(in: yaml), yaml) { error in
                XCTAssertEqual(error as? MacAppQAPlaybookError, expected, yaml)
            }
        }
        XCTAssertEqual(
            MacAppQAPlaybookError.notABlock("playbooks").errorDescription,
            "`playbooks:` in symphony.yml is not an indented block. Change the macOS app QA settings by hand."
        )
        XCTAssertEqual(
            MacAppQAPlaybookError.unreadable(key: "window_height_pixels", value: "soon").errorDescription,
            "`window_height_pixels: soon` in symphony.yml can't be read here. Change it by hand."
        )
    }

    func testReadsEscapedDoubleQuotedValues() throws {
        XCTAssertEqual(try MacAppQAPlaybook.scalar("\"say \\\"hi\\\"\\\\ \\/ \\n\\t\"", key: "a"), "say \"hi\"\\ / \n\t")
    }

    // MARK: Writing

    func testChangesOnlyTheSettingsThatDiffer() throws {
        var new = configPlaybook
        new.windowWidthInPixels = 1280
        new.windowHeightInPixels = 800
        let updated = try MacAppQAPlaybook.updating(config, from: configPlaybook, to: new)

        XCTAssertEqual(updated, """
            # Symphony operator config.
            auto_review:
              playbooks:
                macos_app:
                  window_height_pixels: 800
                  build: make -C macos app
                  app: macos/build/App.app
                  window_width_pixels: 1280  # the laptop
                  appearance: 'light'
                web:
                  enabled: false

            workspaces:
              root: ~/work

            """)
        XCTAssertEqual(try MacAppQAPlaybook.values(in: updated), new)
        XCTAssertEqual(try MacAppQAPlaybook.updating(config, from: configPlaybook, to: configPlaybook), config)
    }

    func testReadsAndWritesTheQATarget() throws {
        let defaults = MacAppQAPlaybook()
        XCTAssertEqual([defaults.windowWidthInPixels, defaults.windowHeightInPixels], [5120, 2880])
        XCTAssertEqual(defaults.appearance, "dark")
        let yaml = "auto_review:\n  playbooks:\n    macos_app:\n      window_width_pixels: 1_440\n      window_height_pixels: ~\n      appearance: null\n"
        let read = try MacAppQAPlaybook.values(in: yaml)
        XCTAssertEqual(read, MacAppQAPlaybook(windowWidthInPixels: 1440))

        var new = read
        new.windowHeightInPixels = 900
        new.appearance = "light"
        let updated = try MacAppQAPlaybook.updating(yaml, from: read, to: new)
        XCTAssertEqual(
            updated,
            "auto_review:\n  playbooks:\n    macos_app:\n      window_width_pixels: 1_440\n      window_height_pixels: 900\n      appearance: light\n"
        )
        XCTAssertEqual(try MacAppQAPlaybook.values(in: updated), new)
        XCTAssertEqual(
            try MacAppQAPlaybook.updating("", from: MacAppQAPlaybook(), to: MacAppQAPlaybook(windowWidthInPixels: 1280, appearance: "light")),
            "auto_review:\n  playbooks:\n    macos_app:\n      window_width_pixels: 1280\n      appearance: light\n"
        )
        for (value, appearance) in [("light", "light"), ("dark", "dark"), ("\"light\"", "light"), ("'dark'", "dark")] {
            let quoted = "auto_review:\n  playbooks:\n    macos_app:\n      appearance: \(value)\n"
            XCTAssertEqual(try MacAppQAPlaybook.values(in: quoted).appearance, appearance, value)
        }
        for (yaml, expected) in [
            ("auto_review:\n  playbooks:\n    macos_app:\n      window_width_pixels: big\n", MacAppQAPlaybookError.unreadable(key: "window_width_pixels", value: "big")),
            ("auto_review:\n  playbooks:\n    macos_app:\n      appearance: dim\n", .unreadable(key: "appearance", value: "dim")),
            ("auto_review:\n  playbooks:\n    macos_app:\n      appearance: Dark\n", .unreadable(key: "appearance", value: "Dark")),
        ] {
            XCTAssertThrowsError(try MacAppQAPlaybook.values(in: yaml), yaml) { error in
                XCTAssertEqual(error as? MacAppQAPlaybookError, expected, yaml)
            }
        }
    }

    func testInsertsTheSettingsAndTheSectionsAboveThem() throws {
        let new = MacAppQAPlaybook(windowWidthInPixels: 1280, appearance: "light")
        for yaml in ["workspaces:\n  root: ~/work\n", "auto_review:\n  playbooks: {}\n", "auto_review:\n  playbooks:\n    macos_app: ~\n"] {
            let updated = try MacAppQAPlaybook.updating(yaml, from: MacAppQAPlaybook(), to: new)
            XCTAssertEqual(try MacAppQAPlaybook.values(in: updated), new, updated)
        }
    }

    func testRefusesToWriteUnderAnInlineSection() {
        let new = MacAppQAPlaybook(windowWidthInPixels: 1280)
        XCTAssertThrowsError(try MacAppQAPlaybook.updating("auto_review: {playbooks: {}}\n", from: MacAppQAPlaybook(), to: new)) { error in
            XCTAssertEqual(error as? MacAppQAPlaybookError, .notABlock("auto_review"))
        }
    }

    func testTrimmedTrimsTheProjectServer() {
        var playbook = MacAppQAPlaybook()
        playbook.projectServer.startCmd = "  bin/server  "
        XCTAssertEqual(playbook.trimmed().projectServer, playbook.projectServer.trimmed())
    }

    // MARK: File

    func testWritesTheFileOnlyWhenTheCheckPasses() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("symphony.yml").path
        try config.write(toFile: path, atomically: true, encoding: .utf8)
        let file = SymphonyConfigFile(path: path)

        XCTAssertEqual(try file.readMacAppQAPlaybook(), configPlaybook)
        var new = configPlaybook
        new.windowHeightInPixels = 900
        new.projectServer.startCmd = "bin/server"

        let failed = try await file.writeMacAppQAPlaybook(new, from: configPlaybook) { _ in .failed("nope") }
        XCTAssertEqual(failed, .failed("nope"))
        XCTAssertEqual(try file.readMacAppQAPlaybook(), configPlaybook)

        let passed = try await file.writeMacAppQAPlaybook(new, from: configPlaybook) { _ in .passed }
        XCTAssertEqual(passed, .passed)
        XCTAssertEqual(try file.readMacAppQAPlaybook(), new)
    }
}
