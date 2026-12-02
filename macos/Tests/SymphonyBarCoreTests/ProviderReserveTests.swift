import XCTest
@testable import SymphonyBarCore

/// "Stop new runs at" on Factory › Providers (TP-1535) writes `execution.providers.<provider>.reserve`, one line, and
/// leaves the rest of symphony.yml as it is.
final class ProviderReserveTests: XCTestCase {
    private let config = """
        # Symphony operator config.
        execution:
          # How runs are executed.
          providers:
            anthropic:
              reserve: 0.9  # leave room for my own sessions
          usage_limit:
            auto_pause: true

        """

    // MARK: Reading

    func testReadsTheReserveAsAWholePercent() throws {
        XCTAssertEqual(try ProviderReserve.value(of: "anthropic", in: config), 90)
        XCTAssertNil(try ProviderReserve.value(of: "anthropic", in: ""))
        XCTAssertNil(try ProviderReserve.value(of: "anthropic", in: "execution:\n  providers:\n    anthropic:\n      reserve: null\n"))
        XCTAssertEqual(try ProviderReserve.value(of: "anthropic", in: "execution:\n  providers:\n    anthropic:\n      reserve: 1\n"), 100)
    }

    func testAValueThatIsNoShareIsRefusedNamingTheKey() {
        XCTAssertThrowsError(try ProviderReserve.value(of: "anthropic", in: "execution:\n  providers:\n    anthropic:\n      reserve: high\n")) {
            XCTAssertEqual($0 as? ProviderReserveError, .unreadable(key: "execution.providers.anthropic.reserve", value: "high"))
        }
        XCTAssertThrowsError(try ProviderReserve.value(of: "anthropic", in: "execution:\n  providers:\n    anthropic:\n      reserve: 1.5\n"))
        XCTAssertThrowsError(try ProviderReserve.value(of: "anthropic", in: "execution:\n  providers: {anthropic: {reserve: 0.9}}\n")) {
            guard case .notABlock = $0 as? ProviderReserveError else { return XCTFail("\($0)") }
        }
    }

    // MARK: Writing

    func testSetsTheReserveOnItsOwnLineKeepingItsComment() throws {
        let lowered = try ProviderReserve.setting(80, of: "anthropic", in: config)
        XCTAssertEqual(lowered, config.replacingOccurrences(of: "reserve: 0.9 ", with: "reserve: 0.8 "))
        let finer = try ProviderReserve.setting(85, of: "anthropic", in: config)
        XCTAssertEqual(try ProviderReserve.value(of: "anthropic", in: finer), 85)
        XCTAssertTrue(finer.contains("reserve: 0.85") && finer.contains("# leave room for my own sessions"))
        let none = try ProviderReserve.setting(nil, of: "anthropic", in: config)
        XCTAssertNil(try ProviderReserve.value(of: "anthropic", in: none))
        XCTAssertTrue(none.contains("reserve: null"))
    }

    func testInsertsTheProvidersSectionWhenMissing() throws {
        let yaml = "# top\nexecution:\n  usage_limit:\n    auto_pause: true\n"
        let set = try ProviderReserve.setting(90, of: "anthropic", in: yaml)
        XCTAssertEqual(try ProviderReserve.value(of: "anthropic", in: set), 90)
        XCTAssertTrue(set.hasPrefix("# top\nexecution:\n"))
        XCTAssertTrue(set.contains("    auto_pause: true"))
    }

    func testAProviderWhoseUsageSymphonyCantReadTakesNoReserve() {
        XCTAssertTrue(ProviderReserve.takesReserve("anthropic"))
        XCTAssertTrue(ProviderReserve.takesReserve("opencode-go"))
        XCTAssertFalse(ProviderReserve.takesReserve("openai"))
        XCTAssertFalse(ProviderReserve.takesReserve("openrouter"))
        XCTAssertThrowsError(try ProviderReserve.setting(80, of: "openai", in: config)) {
            XCTAssertEqual($0 as? ProviderReserveError, .notReadable("openai"))
            XCTAssertEqual($0.localizedDescription, "Symphony can't read OpenAI's usage, so it takes no reserve.")
        }
    }

    func testSharesAreWrittenAsYAMLReadsThem() {
        XCTAssertEqual(ProviderReserve.share(90), "0.9")
        XCTAssertEqual(ProviderReserve.share(85), "0.85")
        XCTAssertEqual(ProviderReserve.share(5), "0.05")
        XCTAssertEqual(ProviderReserve.share(100), "1")
        XCTAssertEqual(ProviderReserve.share(0), "0.01")
        XCTAssertEqual(ProviderReserve.percent(0.845), 85)
    }

    func testErrorsSayWhatToDo() {
        XCTAssertEqual(
            ProviderReserveError.notABlock("providers").localizedDescription,
            "`providers:` in symphony.yml is not an indented block. Change the reserve by hand."
        )
        XCTAssertEqual(
            ProviderReserveError.unreadable(key: "execution.providers.anthropic.reserve", value: "high").localizedDescription,
            "`execution.providers.anthropic.reserve: high` in symphony.yml is not a share from 0 to 1. Change it by hand."
        )
    }

    // MARK: The file

    /// The Director lowers "Stop new runs at" to 80 %: symphony.yml holds it under Anthropic, comments untouched.
    func testFileWriteRunsTheCheckOnTheNewTextFirst() async throws {
        let url = try writeConfig()
        let file = SymphonyConfigFile(path: url.path)
        var checked: String?

        let result = try await file.writeProviderReserve(80, of: "anthropic") { path in
            checked = try? String(contentsOfFile: path, encoding: .utf8)
            return .passed
        }

        XCTAssertEqual(result, .passed)
        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(checked, written)
        XCTAssertEqual(written, config.replacingOccurrences(of: "reserve: 0.9 ", with: "reserve: 0.8 "))
        XCTAssertEqual(try file.readProviderReserve(of: "anthropic"), 80)
    }

    /// The Director picks 80 % for OpenCode Go (TP-1642): symphony.yml gains `execution.providers.opencode-go.reserve`
    /// beside Anthropic's, which stays as it was.
    func testFileWriteSetsOpenCodeGosReserveBesideAnthropics() async throws {
        let url = try writeConfig()
        let file = SymphonyConfigFile(path: url.path)

        let result = try await file.writeProviderReserve(80, of: "opencode-go") { _ in .passed }

        XCTAssertEqual(result, .passed)
        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(try ConfigSetting.value(at: ["execution", "providers", "opencode-go", "reserve"], of: written), "0.8")
        XCTAssertEqual(try file.readProviderReserve(of: "opencode-go"), 80)
        XCTAssertEqual(try file.readProviderReserve(of: "anthropic"), 90)
        XCTAssertTrue(written.contains("reserve: 0.9  # leave room for my own sessions"))
    }

    func testFileWriteLeavesTheFileWhenTheCheckFails() async throws {
        let url = try writeConfig()

        let result = try await SymphonyConfigFile(path: url.path).writeProviderReserve(80, of: "anthropic") { _ in
            .failed("`execution.providers.anthropic.reserve` must be a share above 0 and at most 1")
        }

        XCTAssertEqual(result, .failed("`execution.providers.anthropic.reserve` must be a share above 0 and at most 1"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), config)
    }

    // MARK: Saving a choice (TP-1719)

    /// With no symphony.yml named, a choice goes to the connected Symphony, and the page keeps it once Symphony took it.
    func testSaveWithNoFileSendsTheReserveToSymphony() async {
        var sent: [ControlAction] = []
        let outcome = await ProviderReserveSave.save(95, of: "anthropic", file: nil, checkingWith: { _ in
            XCTFail("no file, no check")
            return .passed
        }) { action in
            sent.append(action)
            return .done
        }

        XCTAssertEqual(outcome, .saved(95))
        XCTAssertEqual(sent, [.providerReserve("anthropic", name: "Anthropic", percent: 95)])
    }

    /// With no symphony.yml named, a save Symphony refuses or can't make says why; the choice is never dropped.
    func testSaveWithNoFileSaysWhySymphonyRefused() async {
        let reason = "Couldn't stop new runs on Anthropic at 95 %: Symphony couldn't change execution.providers.anthropic.reserve (HTTP 502)"
        let refused = await ProviderReserveSave.save(95, of: "anthropic", file: nil, checkingWith: { _ in .passed }) { _ in .failed(reason) }
        XCTAssertEqual(refused, .refused(reason))
        XCTAssertEqual(ProvidersPage.reserveRefusedTitle, "Could not save the reserve")

        // Through the fixtures' transport, as QA's server: Symphony takes it, and the request log holds the percent.
        let directory = uniqueTemporaryDirectory("provider-reserve-fixtures")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let fixtures = APIFixtures(directory: directory, requestLog: directory.appendingPathComponent(APIFixtures.requestLogFileName))
        let saved = await ProviderReserveSave.save(nil, of: "anthropic", file: nil, checkingWith: { _ in .passed }) { action in
            let request = ControlAPI.request(action, base: APIFixtures.baseURL, token: APIFixtures.token)
            let (data, response) = fixtures.answer(request)
            return ControlAPI.result(action, statusCode: response.statusCode, data: data)
        }
        XCTAssertEqual(saved, .saved(nil))
        XCTAssertEqual(fixtures.postedMoves(), ["reserve"])
    }

    /// With a symphony.yml named, the choice is written there once the check passes, as before, and nothing is sent.
    func testSaveWithAFileWritesItAfterTheCheck() async throws {
        let url = try writeConfig()
        let send: (ControlAction) async -> ControlResult = { action in
            XCTFail("a named file is written, not sent: \(action)")
            return .done
        }

        let saved = await ProviderReserveSave.save(95, of: "anthropic", file: SymphonyConfigFile(path: url.path), checkingWith: { _ in .passed }, send: send)
        XCTAssertEqual(saved, .saved(95))
        XCTAssertEqual(try SymphonyConfigFile(path: url.path).readProviderReserve(of: "anthropic"), 95)

        let refused = await ProviderReserveSave.save(80, of: "anthropic", file: SymphonyConfigFile(path: url.path), checkingWith: { _ in .failed("bad share") }, send: send)
        XCTAssertEqual(refused, .refused("bad share"))
        XCTAssertEqual(try SymphonyConfigFile(path: url.path).readProviderReserve(of: "anthropic"), 95)

        let unwritable = await ProviderReserveSave.save(80, of: "openai", file: SymphonyConfigFile(path: url.path), checkingWith: { _ in .passed }, send: send)
        XCTAssertEqual(unwritable, .refused(ProviderReserveError.notReadable("openai").localizedDescription))
    }

    // MARK: Helpers

    private func writeConfig() throws -> URL {
        let directory = uniqueTemporaryDirectory("provider-reserve")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("symphony.yml")
        try config.write(to: url, atomically: false, encoding: .utf8)
        return url
    }
}
