import XCTest
@testable import SymphonyBarCore

final class QAModeTests: XCTestCase {
    private var root: URL!
    private let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)

    override func setUp() {
        root = uniqueTemporaryDirectory("qa-mode")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func qaStores(_ environment: [String: String] = [:]) -> AppStores {
        AppStores(environment: environment.merging([QAMode.environmentKey: root.path]) { $1 }, home: home)
    }

    /// Every file under the QA root, relative to it.
    private func filesUnderRoot() throws -> [String] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path))
        return enumerator.compactMap { $0 as? String }.filter { name in
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDirectory)
            return !isDirectory.boolValue
        }.sorted()
    }

    // MARK: - Detection

    func testQAModeIsOffWithoutTheVariable() {
        XCTAssertNil(QAMode.detect(environment: [:]))
        XCTAssertNil(QAMode.detect(environment: [QAMode.environmentKey: " \n"]))
    }

    func testQAModeReadsTheTrimmedDirectoryAndExpandsTilde() {
        XCTAssertEqual(
            QAMode.detect(environment: [QAMode.environmentKey: " /tmp/qa/../qa-run \n"])?.root.path,
            "/tmp/qa-run"
        )
        XCTAssertEqual(
            QAMode.detect(environment: [QAMode.environmentKey: "~/qa"])?.root.path,
            (NSHomeDirectory() as NSString).appendingPathComponent("qa")
        )
    }

    func testAPIFixturesAreReadOnlyInQAMode() {
        let outside = AppStores(environment: [QAMode.apiFixturesKey: "/tmp/fixtures"], home: home)
        XCTAssertNil(outside.apiFixtures)
        XCTAssertNil(outside.apiToken)
        XCTAssertEqual(outside.apiFallback, SymphonyState.defaultBaseURL)

        XCTAssertNil(qaStores().apiFixtures)
        XCTAssertNil(qaStores([QAMode.apiFixturesKey: " "]).apiFixtures)

        let stores = qaStores([QAMode.apiFixturesKey: " /tmp/fixtures/../director-app \n"])
        XCTAssertEqual(stores.apiFixtures?.directory.path, "/tmp/director-app")
        XCTAssertEqual(stores.apiFixtures?.requestLog, root.appendingPathComponent("api-requests.jsonl"))
        XCTAssertEqual(stores.apiFallback, APIFixtures.baseURL)
        XCTAssertEqual(stores.apiToken, APIFixtures.token)
        // The control URL fallback stays unset in QA mode: the fixtures' made-up URL takes its place.
        XCTAssertNil(stores.controlURLFallback)
    }

    func testTheReposPageReadsTheFixturesSymphonyYmlCopiedUnderTheQARootWhenSettingsNamesNone() throws {
        let fixture = uniqueTemporaryDirectory("qa-mode-fixture")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let outside = AppStores(environment: [QAMode.apiFixturesKey: fixture.path], home: home)
        XCTAssertEqual(outside.reposConfigPath(saved: " "), "", "a normal launch reads only the saved path")
        XCTAssertEqual(qaStores().reposConfigPath(saved: ""), "", "no fixtures, no config")
        let stores = qaStores([QAMode.apiFixturesKey: fixture.path])
        XCTAssertNil(stores.apiFixtures?.configFile)
        XCTAssertEqual(stores.reposConfigPath(saved: ""), "", "fixtures without a config carry none")

        let source = fixture.appendingPathComponent(APIFixtures.configFilePath)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "repositories: []\n".write(to: source, atomically: true, encoding: .utf8)
        XCTAssertEqual(stores.apiFixtures?.configFile?.path, source.path)
        XCTAssertEqual(stores.reposConfigPath(saved: " /Users/me/symphony.yml "), "/Users/me/symphony.yml", "Settings' path wins")

        let copy = root.appendingPathComponent(QAMode.fixtureConfigFileName)
        XCTAssertEqual(stores.reposConfigPath(saved: ""), copy.path)
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "repositories: []\n")
        // An edit changes the copy, which the next read keeps: the fixtures stay as committed.
        try "repositories: [edited]\n".write(to: copy, atomically: true, encoding: .utf8)
        XCTAssertEqual(stores.reposConfigPath(saved: ""), copy.path)
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "repositories: [edited]\n")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "repositories: []\n")
    }

    func testQAModeReadsALiveControlURLAndTokenOnlyTogether() {
        let live = [QAMode.controlURLKey: " http://127.0.0.1:4000/ \n", QAMode.controlTokenKey: " qa-token\n"]
        XCTAssertEqual(
            qaStores(live).qaMode?.liveControl,
            QAMode.LiveControl(url: URL(string: "http://127.0.0.1:4000")!, token: "qa-token")
        )
        XCTAssertNil(qaStores([QAMode.controlURLKey: "http://127.0.0.1:4000"]).liveControl)
        XCTAssertNil(qaStores([QAMode.controlTokenKey: "qa-token"]).liveControl)
        XCTAssertNil(qaStores([QAMode.controlURLKey: "http://127.0.0.1:4000", QAMode.controlTokenKey: " "]).liveControl)
        // Only the QA host's own server: a remote URL would send the token off the Mac.
        XCTAssertNil(qaStores([QAMode.controlURLKey: "https://symphony.example.com", QAMode.controlTokenKey: "qa-token"]).liveControl)
        XCTAssertNil(qaStores([QAMode.controlURLKey: "file:///tmp", QAMode.controlTokenKey: "qa-token"]).liveControl)
    }

    func testTheTicketToOpenAtLaunchIsReadTrimmedOnlyInQAMode() {
        XCTAssertNil(AppStores(environment: [QAMode.openTicketKey: "TP-9001"], home: home).qaMode)
        XCTAssertNil(qaStores().qaMode?.openTicket)
        XCTAssertNil(qaStores([QAMode.openTicketKey: " \n"]).qaMode?.openTicket)
        XCTAssertEqual(qaStores([QAMode.openTicketKey: " TP-9001\n"]).qaMode?.openTicket, "TP-9001")
    }

    func testThePageToOpenAtLaunchIsReadOnlyInQAModeAndOnlyByItsName() {
        XCTAssertNil(AppStores(environment: [QAMode.openViewKey: "audit"], home: home).qaMode)
        XCTAssertNil(qaStores().qaMode?.openView)
        XCTAssertNil(qaStores([QAMode.openViewKey: "nowhere"]).qaMode?.openView)
        XCTAssertEqual(qaStores([QAMode.openViewKey: " audit\n"]).qaMode?.openView, .audit)
    }

    // TP-1664 c5: QA's `qa_launch_app` `page` opens the window on any of its pages, by name or by title.
    func testEveryPageOfTheWindowOpensAtLaunchByItsNameOrItsTitle() {
        for view in SymphonyView.allCases {
            let opening: QAMode.Opening = view == .inbox ? .inbox : .page(view)
            for name in [view.rawValue, view.title, view.title.uppercased(), " \(view.title.lowercased())\n"] {
                let qaMode = qaStores([QAMode.openViewKey: name]).qaMode
                XCTAssertEqual(qaMode?.openView, view, name)
                XCTAssertEqual(qaMode?.openings, [opening], name)
            }
        }
        XCTAssertEqual(SymphonyView.named("home"), .overview)
        XCTAssertNil(SymphonyView.named("Home page"))
    }

    func testTheWindowOpensOnThePageThenTheTicketsPageOverIt() {
        let both: [QAMode.Opening] = [.page(.tickets), .ticket("TP-9001")]
        XCTAssertEqual(qaStores().qaMode?.openings, [QAMode.Opening]())
        XCTAssertEqual(qaStores([QAMode.openTicketKey: "TP-9001", QAMode.openViewKey: "Tickets"]).qaMode?.openings, both)
        XCTAssertEqual(
            qaStores([QAMode.openTicketKey: "TP-9001", QAMode.openViewKey: "Journal"]).qaMode?.openings,
            [.page(.journal), .ticket("TP-9001")]
        )
    }

    // SY-3 c1: a launch that opens a ticket opens it over Tickets, as a person does from the Tickets list, never over
    // the page the window happened to be on (Settings at a first launch).
    func testALaunchThatOpensATicketOpensItOverTickets() {
        XCTAssertEqual(qaStores([QAMode.openTicketKey: "TP-9001"]).qaMode?.openings, [.page(.tickets), .ticket("TP-9001")])
    }

    func testALiveControlURLIsIgnoredOutsideQAMode() {
        let stores = AppStores(
            environment: [QAMode.controlURLKey: "http://127.0.0.1:4000", QAMode.controlTokenKey: "qa-token"],
            home: home
        )
        XCTAssertNil(stores.liveControl)
        XCTAssertEqual(stores.apiFallback, SymphonyState.defaultBaseURL)
        XCTAssertNil(stores.apiToken)
    }

    func testQAModeTalksToTheLiveControlURLInsteadOfTheFixtures() {
        let stores = qaStores([
            QAMode.apiFixturesKey: "/tmp/director-app",
            QAMode.controlURLKey: "http://127.0.0.1:4000",
            QAMode.controlTokenKey: "qa-token",
        ])
        XCTAssertEqual(stores.liveControl?.url, URL(string: "http://127.0.0.1:4000"))
        XCTAssertNil(stores.apiFixtures)
        XCTAssertNil(stores.qaMode?.apiFixtures)
        XCTAssertEqual(stores.apiFallback, URL(string: "http://127.0.0.1:4000"))
        XCTAssertEqual(stores.apiToken, "qa-token")
        // Its requests are logged under the QA root, as the fixtures log them.
        XCTAssertEqual(stores.liveRequestLog, root.appendingPathComponent("api-requests.jsonl"))
        // The webhook secret is the live Symphony's state root's to hand off, not a fixture's.
        let stateRoot = root.appendingPathComponent("state", isDirectory: true)
        XCTAssertEqual(stores.webhookSecretHandOff(stateRoot: stateRoot), WebhookSecret.handOffFile(stateRoot: stateRoot))
        // The QA root still rules the rest.
        XCTAssertEqual((stores.secrets as? FileSecretStore)?.file, stores.qaMode?.secretsFile)
        XCTAssertEqual(stores.logDirectory, stores.qaMode?.logDirectory)

        // The same build without the URL reads the fixtures.
        let fixtures = qaStores([QAMode.apiFixturesKey: "/tmp/director-app", QAMode.controlTokenKey: "qa-token"])
        XCTAssertNil(fixtures.liveControl)
        XCTAssertEqual(fixtures.apiFixtures?.directory.path, "/tmp/director-app")
        XCTAssertEqual(fixtures.apiFallback, APIFixtures.baseURL)
        XCTAssertEqual(fixtures.apiToken, APIFixtures.token)
        XCTAssertNil(fixtures.liveRequestLog)
    }

    func testQAModeReadsScriptedAndTheUpdateURL() {
        let plain = QAMode.detect(environment: [QAMode.environmentKey: "/tmp/qa"])
        XCTAssertEqual(plain?.scripted, false)
        XCTAssertNil(plain?.updateURL)

        let scripted = QAMode.detect(environment: [
            QAMode.environmentKey: "/tmp/qa",
            QAMode.scriptedKey: " 1 ",
            QAMode.updateURLKey: " http://127.0.0.1:8123/releases/latest\n",
        ])
        XCTAssertEqual(scripted?.scripted, true)
        XCTAssertEqual(scripted?.updateURL?.absoluteString, "http://127.0.0.1:8123/releases/latest")

        let ignored = QAMode.detect(environment: [
            QAMode.environmentKey: "/tmp/qa",
            QAMode.scriptedKey: "yes",
            QAMode.updateURLKey: "file:///tmp/latest.json",
        ])
        XCTAssertEqual(ignored?.scripted, false)
        XCTAssertNil(ignored?.updateURL)
    }

    func testQAModeReadsAPositiveUpdateCheckIntervalInSeconds() {
        func interval(_ value: String) -> TimeInterval? {
            QAMode.detect(environment: [QAMode.environmentKey: "/tmp/qa", QAMode.updateCheckIntervalKey: value])?
                .updateCheckInterval
        }

        XCTAssertNil(QAMode.detect(environment: [QAMode.environmentKey: "/tmp/qa"])?.updateCheckInterval)
        XCTAssertEqual(interval(" 30\n"), 30)
        XCTAssertEqual(interval("1"), 1)
        for ignored in ["0", "-5", "2.5", "soon", ""] {
            XCTAssertNil(interval(ignored), ignored)
        }
    }

    func testQAModeReadsOnlyALoopbackOpenRouterStub() {
        func stub(_ value: String) -> String? {
            QAMode.detect(environment: [QAMode.environmentKey: "/tmp/qa", QAMode.openRouterURLKey: value])?
                .openRouterURL?.absoluteString
        }

        XCTAssertNil(QAMode.detect(environment: [QAMode.environmentKey: "/tmp/qa"])?.openRouterURL)
        XCTAssertEqual(stub(" http://127.0.0.1:4100/api/ \n"), "http://127.0.0.1:4100/api")
        XCTAssertEqual(stub("https://localhost:4100/api"), "https://localhost:4100/api")
        XCTAssertEqual(stub("http://[::1]:4100/api"), "http://[::1]:4100/api")
        // Any other host, scheme or a URL with credentials would take the key off this Mac.
        XCTAssertNil(stub("https://openrouter.example.com/api"))
        XCTAssertNil(stub("http://10.0.0.5:4100/api"))
        XCTAssertNil(stub("http://127.0.0.1.example.com/api"))
        XCTAssertNil(stub("http://user:pass@127.0.0.1:4100/api"))
        XCTAssertNil(stub("http://127.0.0.1:4100/api?next=https://evil.example"))
        XCTAssertNil(stub("file:///tmp/api"))
        XCTAssertNil(stub(""))
    }

    func testQAModeReadsALoopbackLinearStubAndAnOpenPanelFolder() {
        func qa(_ extra: [String: String]) -> QAMode? {
            QAMode.detect(environment: [QAMode.environmentKey: "/tmp/qa"].merging(extra) { $1 })
        }

        XCTAssertNil(qa([:])?.linearURL)
        XCTAssertNil(qa([:])?.openPanelDirectory)
        XCTAssertEqual(qa([QAMode.linearURLKey: "http://localhost:4101/graphql"])?.linearURL?.absoluteString, "http://localhost:4101/graphql")
        // Only a stub on this Mac: the sheet sends the Linear key with every query.
        XCTAssertNil(qa([QAMode.linearURLKey: "https://api.linear.app/graphql"])?.linearURL)
        XCTAssertEqual(qa([QAMode.openPanelDirectoryKey: " /tmp/qa/checkouts/widgets/ \n"])?.openPanelDirectory?.path, "/tmp/qa/checkouts/widgets")
        XCTAssertNil(qa([QAMode.openPanelDirectoryKey: "checkouts/widgets"])?.openPanelDirectory)
        XCTAssertNil(qa([QAMode.openPanelDirectoryKey: ""])?.openPanelDirectory)
    }

    func testQAModeReadsTheAppearanceToLaunchIn() {
        func appearance(_ value: String?) -> QAMode.Appearance? {
            let extra = value.map { [QAMode.appearanceKey: $0] } ?? [:]
            return QAMode.detect(environment: [QAMode.environmentKey: "/tmp/qa"].merging(extra) { $1 })?.appearance
        }

        XCTAssertEqual(appearance("dark"), .dark)
        XCTAssertEqual(appearance(" light\n"), .light)
        // Anything else, and no variable, follows the Mac's appearance.
        XCTAssertNil(appearance("Dark"))
        XCTAssertNil(appearance("sepia"))
        XCTAssertNil(appearance(""))
        XCTAssertNil(appearance(nil))
        // Outside QA mode there is no QA appearance at all.
        XCTAssertNil(QAMode.detect(environment: [QAMode.appearanceKey: "dark"]))
    }

    func testQAModeAsksTheLinearStubWhenGivenOne() {
        XCTAssertEqual(AppStores(environment: [:], home: home).linearEndpoint, LinearClient.endpoint)
        XCTAssertEqual(
            AppStores(environment: [QAMode.linearURLKey: "http://localhost:4101/graphql"], home: home).linearEndpoint,
            LinearClient.endpoint
        )
        XCTAssertEqual(qaStores().linearEndpoint, LinearClient.endpoint)
        XCTAssertEqual(qaStores([QAMode.linearURLKey: "http://localhost:4101/graphql"]).linearEndpoint.absoluteString, "http://localhost:4101/graphql")
    }

    func testQAPathsAreUnderTheRoot() {
        let qa = QAMode(root: URL(fileURLWithPath: "/tmp/qa", isDirectory: true))

        XCTAssertEqual(qa.settingsFile.path, "/tmp/qa/settings.plist")
        XCTAssertEqual(qa.secretsFile.path, "/tmp/qa/secrets.json")
        XCTAssertEqual(qa.logDirectory.path, "/tmp/qa/logs")
        XCTAssertEqual(qa.symphonyLogsRoot.path, "/tmp/qa/symphony-logs")
        XCTAssertEqual(qa.updateCacheDirectory.path, "/tmp/qa/updates")
        XCTAssertEqual(qa.stateRoot.path, "/tmp/qa/state")
        XCTAssertEqual(qa.commandsFolder.path, "/tmp/qa/commands")
        XCTAssertEqual(qa.statusFile.path, "/tmp/qa/status.json")
    }

    // MARK: - Store selection

    func testWithoutQAModeTheAppUsesUserDefaultsTheSecretsFileAndMacOSLoginItems() {
        let stores = AppStores(environment: ["HOME": "/Users/me"], home: home)

        XCTAssertFalse(stores.isQAMode)
        XCTAssertTrue(stores.defaults as AnyObject === UserDefaults.standard)
        let secrets = stores.secrets as? MigratingSecretStore
        XCTAssertEqual(secrets?.file.file.path, "/Users/me/Library/Application Support/symphony/release/secrets.json")
        XCTAssertEqual((secrets?.keychain as? KeychainSecretStore)?.service, KeychainSecretStore.defaultService)
        XCTAssertTrue(stores.loginItem is MainAppLoginItem)
        XCTAssertEqual(stores.logDirectory, ChildLog.defaultDirectory(home: home))
        XCTAssertNil(stores.updateCacheDirectory)
        XCTAssertEqual(stores.updateURL, UpdateChecker.latestReleaseURL)
        XCTAssertNil(stores.updateCheckInterval)
        XCTAssertEqual(stores.controlURLFallback, SymphonyState.defaultBaseURL)
        XCTAssertEqual(stores.environment, ["HOME": "/Users/me"])
        XCTAssertEqual(stores.updateHelperEnvironment, ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        XCTAssertEqual(stores.openRouterBaseURL, OpenRouterClient.baseURL)
        XCTAssertEqual(stores.openCodeGoBaseURL, OpenCodeGoClient.baseURL)
    }

    func testANormalLaunchAlwaysTalksToOpenRouterWhateverTheEnvironmentSays() {
        let stores = AppStores(
            environment: [QAMode.openRouterURLKey: "http://127.0.0.1:4100/api", QAMode.environmentKey: " "],
            home: home
        )

        XCTAssertFalse(stores.isQAMode)
        XCTAssertEqual(stores.openRouterBaseURL.absoluteString, "https://openrouter.ai/api/v1/")
    }

    func testQAModeTalksToTheOpenRouterStubWhenGivenOne() {
        XCTAssertEqual(qaStores().openRouterBaseURL, OpenRouterClient.baseURL)
        XCTAssertEqual(qaStores([QAMode.openRouterURLKey: "https://openrouter.ai/api"]).openRouterBaseURL, OpenRouterClient.baseURL)

        let stores = qaStores([QAMode.openRouterURLKey: "http://127.0.0.1:4100/api"])
        XCTAssertEqual(stores.openRouterBaseURL.absoluteString, "http://127.0.0.1:4100/api/v1/")
        // The stub answers OpenCode Go's models list too, so QA tests both providers' keys with no real one.
        XCTAssertEqual(stores.openCodeGoBaseURL.absoluteString, "http://127.0.0.1:4100/api/opencode-go/v1/")
        XCTAssertEqual(qaStores().openCodeGoBaseURL, OpenCodeGoClient.baseURL)
        // The Symphony the app runs gets the URL too, and reads it only in QA mode.
        XCTAssertEqual(stores.environment[QAMode.openRouterURLKey], "http://127.0.0.1:4100/api")
    }

    func testQAModeUsesFilesUnderTheRoot() {
        let stores = qaStores()

        XCTAssertTrue(stores.isQAMode)
        XCTAssertEqual((stores.defaults as? PropertyListFileStore)?.file, stores.qaMode?.settingsFile)
        XCTAssertEqual((stores.secrets as? FileSecretStore)?.file, stores.qaMode?.secretsFile)
        XCTAssertTrue(stores.loginItem is FileLoginItem)
        XCTAssertEqual(stores.logDirectory, stores.qaMode?.logDirectory)
        XCTAssertEqual(stores.updateCacheDirectory, stores.qaMode?.updateCacheDirectory)
        // Never the Symphony a normal launch runs on the default port.
        XCTAssertNil(stores.controlURLFallback)
        XCTAssertEqual(stores.updateURL, UpdateChecker.latestReleaseURL)
        XCTAssertEqual(
            qaStores([QAMode.updateURLKey: "http://127.0.0.1:8123/releases/latest"]).updateURL.absoluteString,
            "http://127.0.0.1:8123/releases/latest"
        )
        XCTAssertNil(stores.updateCheckInterval)
        XCTAssertEqual(qaStores([QAMode.updateCheckIntervalKey: "30"]).updateCheckInterval, 30)
        // A normal launch never reads the override.
        XCTAssertNil(AppStores(environment: [QAMode.updateCheckIntervalKey: "30"], home: home).updateCheckInterval)
    }

    func testQAModeKeepsSymphonysLogsUnderTheRootUnlessSet() {
        let path = root.standardizedFileURL.path
        let environment = qaStores(["PATH": "/opt/bin"]).environment
        XCTAssertEqual(environment[QAMode.symphonyLogsRootKey], path + "/symphony-logs")

        let given = qaStores([QAMode.symphonyLogsRootKey: "/srv/logs"])
        XCTAssertEqual(given.environment[QAMode.symphonyLogsRootKey], "/srv/logs")
        XCTAssertEqual(qaStores([QAMode.symphonyLogsRootKey: " "]).environment[QAMode.symphonyLogsRootKey], path + "/symphony-logs")
    }

    func testTheUpdateHelperGetsTheQAEnvironment() {
        // So the app it relaunches is in QA mode too, with the same folders.
        let helper = qaStores(["PATH": "/opt/bin:/usr/bin", "HOME": "/Users/me"]).updateHelperEnvironment
        XCTAssertEqual(helper[QAMode.environmentKey], root.path)
        XCTAssertEqual(helper["PATH"], "/opt/bin:/usr/bin")
        XCTAssertEqual(helper[QAMode.symphonyLogsRootKey], root.standardizedFileURL.path + "/symphony-logs")
        XCTAssertEqual(qaStores().updateHelperEnvironment["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")
    }

    func testQAModePointsSymphonyStateAtTheRootUnlessSet() {
        XCTAssertEqual(qaStores().environment[StateRoot.environmentKey], root.standardizedFileURL.path + "/state")
        XCTAssertEqual(
            qaStores([StateRoot.environmentKey: " "]).environment[StateRoot.environmentKey],
            root.standardizedFileURL.path + "/state"
        )
        XCTAssertEqual(
            qaStores([StateRoot.environmentKey: "/srv/state"]).environment[StateRoot.environmentKey],
            "/srv/state"
        )
        XCTAssertEqual(
            StateRoot.locate(environment: qaStores().environment, home: home).path,
            root.standardizedFileURL.path + "/state"
        )
    }

    func testSavingSettingsInQAModeWritesOnlyUnderTheRoot() throws {
        let stores = qaStores()
        let store = stores.settingsStore()
        let settings = AppSettings(
            checkoutPath: "/src/symphony",
            configPath: "/src/symphony/symphony.yml",
            stopTimeoutSeconds: 45,
            startOnLaunch: true,
            developmentMode: true
        )
        let secrets = SecretSettings(
            linearAPIKey: "lin_api_QA",
            extraEnvironment: [EnvironmentVariable(name: "GITHUB_TOKEN", value: "ghp_QA")]
        )

        store.saveSettings(settings)
        try store.saveSecrets(secrets)
        try stores.loginItem.register()

        XCTAssertEqual(try filesUnderRoot(), ["secrets.json", "settings.plist"])
        // A fresh store reads back what was saved.
        let reloaded = qaStores().settingsStore()
        XCTAssertEqual(reloaded.loadSettings(), settings)
        XCTAssertEqual(try reloaded.loadSecrets(), secrets)
        XCTAssertEqual(qaStores().loginItem.status, .enabled)
    }

    // MARK: - PropertyListFileStore

    func testPropertyListFileStoreRoundTripsAndRemovesValues() {
        let store = PropertyListFileStore(file: root.appendingPathComponent("nested/settings.plist"))

        XCTAssertNil(store.object(forKey: "configPath"))
        store.set("/a/symphony.yml", forKey: "configPath")
        store.set(30, forKey: "stopTimeoutSeconds")
        store.set(true, forKey: "startOnLaunch")
        store.set(["toBuild": 2] as [String: Any], forKey: "pendingUpdate")

        let other = PropertyListFileStore(file: store.file)
        XCTAssertEqual(other.object(forKey: "configPath") as? String, "/a/symphony.yml")
        XCTAssertEqual(other.object(forKey: "stopTimeoutSeconds") as? Int, 30)
        XCTAssertEqual(other.object(forKey: "startOnLaunch") as? Bool, true)
        XCTAssertEqual((other.object(forKey: "pendingUpdate") as? [String: Any])?["toBuild"] as? Int, 2)

        other.set(nil, forKey: "configPath")
        XCTAssertNil(store.object(forKey: "configPath"))
        XCTAssertEqual(store.object(forKey: "stopTimeoutSeconds") as? Int, 30)
    }

    func testPropertyListFileStoreTreatsAnUnreadableFileAsEmpty() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("settings.plist")
        try Data("not a plist".utf8).write(to: file)

        let store = PropertyListFileStore(file: file)
        XCTAssertNil(store.object(forKey: "configPath"))
        store.set("/b", forKey: "configPath")
        XCTAssertEqual(store.object(forKey: "configPath") as? String, "/b")
    }

    func testPendingUpdateSurvivesInTheQASettingsFile() {
        let pending = PendingUpdate(
            fromBuild: 1,
            toBuild: 2,
            version: "0.0.1.2",
            startSymphony: true,
            resumeDispatch: false
        )
        PendingUpdateStore(defaults: qaStores().defaults).save(pending)

        XCTAssertEqual(PendingUpdateStore(defaults: qaStores().defaults).take(), pending)
        XCTAssertNil(PendingUpdateStore(defaults: qaStores().defaults).take())
    }

    // MARK: - FileSecretStore

    func testFileSecretStoreRoundTripsAndKeepsTheFilePrivate() throws {
        let store = FileSecretStore(file: root.appendingPathComponent("secrets.json"))

        XCTAssertEqual(try store.accounts(), [])
        XCTAssertNil(try store.value(forAccount: "LINEAR_API_KEY"))

        try store.setValue("lin_api_1", forAccount: "LINEAR_API_KEY")
        try store.setValue("x", forAccount: "B_VAR")
        try store.setValue("y", forAccount: "A_VAR")
        try store.setValue("lin_api_2", forAccount: "LINEAR_API_KEY")

        XCTAssertEqual(try store.accounts(), ["A_VAR", "B_VAR", "LINEAR_API_KEY"])
        XCTAssertEqual(try store.value(forAccount: "LINEAR_API_KEY"), "lin_api_2")

        try store.removeValue(forAccount: "B_VAR")
        try store.removeValue(forAccount: "MISSING")
        XCTAssertEqual(try store.accounts(), ["A_VAR", "LINEAR_API_KEY"])

        let attributes = try FileManager.default.attributesOfItem(atPath: store.file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try filesUnderRoot(), ["secrets.json"])
    }

    func testFileSecretStoreReportsAnUnreadableFile() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileSecretStore(file: root.appendingPathComponent("secrets.json"))
        try Data("[]".utf8).write(to: store.file)

        XCTAssertThrowsError(try store.accounts())
        XCTAssertThrowsError(try store.setValue("v", forAccount: "A"))
    }

    func testFileSecretStoreReportsAFailedWrite() throws {
        // The parent "directory" is a file, so neither the folder nor the secrets file can be created.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let store = FileSecretStore(file: blocker.appendingPathComponent("secrets.json"))

        XCTAssertThrowsError(try store.setValue("v", forAccount: "A"))
    }

    // MARK: - FileLoginItem

    func testFileLoginItemFollowsRegisterAndUnregister() throws {
        let defaults = MemoryKeyValueStore()
        let item = FileLoginItem(defaults: defaults)

        XCTAssertEqual(item.status, .notRegistered)
        try LoginItem.apply(true, to: item)
        XCTAssertEqual(item.status, .enabled)
        XCTAssertEqual(defaults.values[FileLoginItem.key] as? Bool, true)
        try LoginItem.apply(false, to: item)
        XCTAssertEqual(item.status, .notRegistered)
    }

    // MARK: - Embedded Symphony

    func testQAModeStartsTheEmbeddedSymphonyWithItsFoldersUnderTheRoot() throws {
        let files = StubFileChecker(files: ["/app/symphony"])
        let launch = try ChildLaunchBuilder.build(
            settings: AppSettings(configPath: "/qa/symphony.yml", developmentMode: false),
            secrets: SecretSettings(linearAPIKey: "lin_api_QA"),
            baseEnvironment: qaStores().environment,
            embeddedSymphonyPath: "/app/symphony",
            files: files
        )

        let path = root.standardizedFileURL.path
        XCTAssertEqual(launch.executable, "/app/symphony")
        XCTAssertEqual(launch.environment[StateRoot.environmentKey], path + "/state")
        XCTAssertEqual(launch.environment[QAMode.symphonyLogsRootKey], path + "/symphony-logs")
    }
}
