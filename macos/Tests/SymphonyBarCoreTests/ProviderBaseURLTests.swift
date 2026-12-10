import XCTest
@testable import SymphonyBarCore

final class ProviderBaseURLTests: XCTestCase {
    func testAnEndpointIsSetQuotedReadBackAndClearedToNull() throws {
        let yaml = "execution:\n  providers:\n    anthropic:\n      reserve: 0.9 # stop here\n"

        let set = try ProviderBaseURL.setting(" https://llm-gateway.example.com/ ", of: "anthropic", in: yaml)
        XCTAssertTrue(set.contains("reserve: 0.9 # stop here"))
        XCTAssertTrue(set.contains(#"base_url: "https://llm-gateway.example.com""#))
        XCTAssertEqual(try ProviderBaseURL.value(of: "anthropic", in: set), "https://llm-gateway.example.com")

        let cleared = try ProviderBaseURL.setting(nil, of: "anthropic", in: set)
        XCTAssertTrue(cleared.contains("base_url: null"))
        XCTAssertNil(try ProviderBaseURL.value(of: "anthropic", in: cleared))
        XCTAssertNil(try ProviderBaseURL.value(of: "anthropic", in: yaml))
        XCTAssertEqual(try ProviderBaseURL.value(of: "anthropic", in: "execution:\n  providers:\n    anthropic:\n      base_url: http://h:1\n"), "http://h:1")
    }

    func testOnlyAnHTTPAddressOnAnthropicIsTaken() throws {
        XCTAssertNil(try ProviderBaseURL.normalized("  "))
        XCTAssertEqual(try ProviderBaseURL.normalized("http://127.0.0.1:8099//"), "http://127.0.0.1:8099")
        for bad in ["ftp://example.com", "example.com", "http://"] {
            XCTAssertThrowsError(try ProviderBaseURL.normalized(bad)) { error in
                XCTAssertEqual(error as? ProviderBaseURLError, .notAnAddress(bad))
            }
        }
        XCTAssertThrowsError(try ProviderBaseURL.setting("https://example.com", of: "openrouter", in: "")) { error in
            XCTAssertEqual(error.localizedDescription, "OpenRouter's endpoint is Symphony's own; only Anthropic's can be set.")
        }
        XCTAssertThrowsError(try ProviderBaseURL.setting("https://example.com", of: "anthropic", in: "execution: {providers: {}}\n")) { error in
            XCTAssertEqual(error as? ProviderBaseURLError, .notABlock("execution"))
        }
    }

    func testSaveWithNoFileSendsTheEndpointToSymphony() async {
        var sent: [ControlAction] = []
        let outcome = await ProviderBaseURLSave.save("http://127.0.0.1:8099/", of: "anthropic", file: nil, checkingWith: { _ in
            XCTFail("no file, no check")
            return .passed
        }) { action in
            sent.append(action)
            return .done
        }
        XCTAssertEqual(outcome, .saved("http://127.0.0.1:8099"))
        XCTAssertEqual(sent, [.providerBaseURL("anthropic", name: "Anthropic", url: "http://127.0.0.1:8099")])

        let refused = await ProviderBaseURLSave.save("", of: "anthropic", file: nil, checkingWith: { _ in .passed }) { _ in .failed("no") }
        XCTAssertEqual(refused, .refused("no"))

        let notAnAddress = await ProviderBaseURLSave.save("gateway", of: "anthropic", file: nil, checkingWith: { _ in .passed }) { _ in
            XCTFail("an address that is not one is never sent")
            return .done
        }
        XCTAssertEqual(notAnAddress, .refused(ProviderBaseURLError.notAnAddress("gateway").localizedDescription))
    }

    func testSaveWithAFileWritesItOnceTheCheckPasses() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("provider-base-url-\(UUID().uuidString).yml")
        try "tracker:\n  kind: memory\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = SymphonyConfigFile(path: url.path)

        let failed = await ProviderBaseURLSave.save("https://a.example.com", of: "anthropic", file: file, checkingWith: { _ in .failed("bad") }) { _ in .done }
        XCTAssertEqual(failed, .refused("bad"))
        XCTAssertNil(try file.readProviderBaseURL(of: "anthropic"))

        let saved = await ProviderBaseURLSave.save("https://a.example.com", of: "anthropic", file: file, checkingWith: { _ in .passed }) { _ in .done }
        XCTAssertEqual(saved, .saved("https://a.example.com"))
        XCTAssertEqual(try file.readProviderBaseURL(of: "anthropic"), "https://a.example.com")

        let inline = FileManager.default.temporaryDirectory.appendingPathComponent("provider-base-url-inline-\(UUID().uuidString).yml")
        try "execution: {providers: {}}\n".write(to: inline, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: inline) }
        let refused = await ProviderBaseURLSave.save("https://a.example.com", of: "anthropic", file: SymphonyConfigFile(path: inline.path), checkingWith: { _ in .passed }) { _ in .done }
        XCTAssertEqual(refused, .refused(ProviderBaseURLError.notABlock("execution").localizedDescription))
    }

    func testTheProvidersPageShowsAnthropicsEndpointAndSaveOnlyWhileItDiffers() {
        let anthropic = StateSnapshot.Provider(id: "anthropic", name: "Anthropic", baseURL: "https://gw.example.com")
        let openai = StateSnapshot.Provider(id: "openai", name: "OpenAI")
        let page = ProvidersPage(providers: [anthropic, openai])

        XCTAssertEqual(page.detail("anthropic")?.endpoint, .init(text: "https://gw.example.com", canSave: false, saving: false))
        XCTAssertNil(page.detail("openai")?.endpoint)

        let typed = ProvidersPage(providers: [anthropic], endpointDrafts: ["anthropic": "http://127.0.0.1:8099"])
        XCTAssertEqual(typed.detail("anthropic")?.endpoint, .init(text: "http://127.0.0.1:8099", canSave: true, saving: false))

        let saving = ProvidersPage(providers: [anthropic], endpointDrafts: ["anthropic": "x"], savingEndpoint: "anthropic")
        XCTAssertEqual(saving.detail("anthropic")?.endpoint, .init(text: "x", canSave: false, saving: true))

        let saved = ProvidersPage(providers: [anthropic], savedEndpoints: ["anthropic": String?.none])
        XCTAssertEqual(saved.detail("anthropic")?.endpoint?.text, "")
        XCTAssertEqual(ProvidersPage.settledEndpoints(["anthropic": String?.none], providers: [anthropic]), ["anthropic": String?.none])
        XCTAssertEqual(ProvidersPage.settledEndpoints(["anthropic": .some("https://gw.example.com")], providers: [anthropic]), [:])
        XCTAssertEqual(ProvidersPage.settledEndpoints(["gone": String?.none], providers: [anthropic]), ["gone": String?.none])
    }
}
