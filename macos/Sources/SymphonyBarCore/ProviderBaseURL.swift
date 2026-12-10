import Foundation

/// Why a provider's endpoint can't be read or changed by editing one line.
public enum ProviderBaseURLError: LocalizedError, Equatable {
    /// A section above the key holds an inline value (for example `providers: {anthropic: {base_url: …}}`).
    case notABlock(String)
    /// The address is not an `http://` or `https://` one with a host.
    case notAnAddress(String)
    /// Only Anthropic's endpoint can be set: the others are Symphony's own.
    case notSettable(String)

    public var errorDescription: String? {
        switch self {
        case .notABlock(let key):
            return "`\(key):` in symphony.yml is not an indented block. Change the endpoint by hand."
        case .notAnAddress(let text):
            return "“\(text)” is not an endpoint: use an http:// or https:// address, or leave it empty for Claude's own."
        case .notSettable(let provider):
            return "\(RunsPage.providerTitle(provider))'s endpoint is Symphony's own; only Anthropic's can be set."
        }
    }
}

/// The endpoint claude reaches a provider at: `execution.providers.<provider>.base_url` in the text of a `symphony.yml`,
/// set as `ANTHROPIC_BASE_URL` in its runs (on this Mac and on hosts), or none for Claude's own. Only Anthropic takes one.
/// Only the endpoint's line is rewritten, or inserted with the sections above it when missing.
public enum ProviderBaseURL {
    /// The providers whose endpoint a person sets.
    public static let settable: Set<String> = ["anthropic"]

    static func path(_ provider: String) -> [String] { ["execution", "providers", provider, "base_url"] }

    /// Whether `provider` takes an endpoint.
    public static func takesBaseURL(_ provider: String) -> Bool { settable.contains(provider) }

    /// `text` as the endpoint Symphony keeps: trimmed, without a trailing slash; nil when empty. Throws when it is not an
    /// `http://` or `https://` address with a host.
    public static func normalized(_ text: String) throws -> String? {
        var url = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url.removeLast() }
        if url.isEmpty { return nil }
        guard let parts = URLComponents(string: url), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty
        else { throw ProviderBaseURLError.notAnAddress(text) }
        return url
    }

    /// The endpoint of `provider` in `yaml`, nil when it has none.
    public static func value(of provider: String, in yaml: String) throws -> String? {
        let value = try blockSection { try ConfigSetting.value(at: path(provider), of: yaml) }
        guard var value, !TokenLimits.nullValues.contains(value) else { return nil }
        if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" {
            value = String(value.dropFirst().dropLast())
        }
        return value.isEmpty ? nil : value
    }

    /// The same text with the endpoint of `provider` set to `url` (quoted), or to `null` for Claude's own.
    public static func setting(_ url: String?, of provider: String, in yaml: String) throws -> String {
        guard takesBaseURL(provider) else { throw ProviderBaseURLError.notSettable(provider) }
        let value = try url.flatMap(normalized).map(quoted) ?? "null"
        return try blockSection { try ConfigSetting.setting(at: path(provider), to: value, in: yaml) }
    }

    /// `url` as a double-quoted YAML scalar.
    static func quoted(_ url: String) -> String {
        "\"" + url.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func blockSection<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch MaxConcurrentAgentsError.notABlock(let key) {
            throw ProviderBaseURLError.notABlock(key)
        }
    }
}

extension SymphonyConfigFile {
    public func readProviderBaseURL(of provider: String) throws -> String? {
        try ProviderBaseURL.value(of: provider, in: read())
    }

    /// Sets the endpoint of `provider` to `url` (nil for Claude's own), once `check` passes on the result.
    public func writeProviderBaseURL(
        _ url: String?,
        of provider: String,
        checkingWith check: (String) async -> ConfigCheckResult
    ) async throws -> ConfigCheckResult {
        try await rewrite({ try ProviderBaseURL.setting(url, of: provider, in: $0) }, checkingWith: check)
    }
}

/// Where a save of "Model endpoint" ended: saved, or refused with why. A refused save changes nothing.
public enum ProviderBaseURLSave: Equatable {
    /// The endpoint is saved (nil: Claude's own); the page shows it until Symphony's state says the same.
    case saved(String?)
    /// The endpoint was not saved, and why.
    case refused(String)

    /// Saves the endpoint of `provider` as `text` (empty for Claude's own). With a `file` (the symphony.yml named in
    /// Settings) it is written there once `check` passes; with none it goes to the connected Symphony, which writes its
    /// own symphony.yml (`ControlAction.providerBaseURL`) through `send`.
    public static func save(
        _ text: String,
        of provider: String,
        file: SymphonyConfigFile?,
        checkingWith check: (String) async -> ConfigCheckResult,
        send: (ControlAction) async -> ControlResult
    ) async -> ProviderBaseURLSave {
        let url: String?
        do {
            url = try ProviderBaseURL.normalized(text)
        } catch {
            return .refused(error.localizedDescription)
        }
        guard let file else {
            let action = ControlAction.providerBaseURL(provider, name: RunsPage.providerTitle(provider), url: url)
            if case let .failed(message) = await send(action) { return .refused(message) }
            return .saved(url)
        }
        do {
            switch try await file.writeProviderBaseURL(url, of: provider, checkingWith: check) {
            case .passed: return .saved(url)
            case .failed(let message): return .refused(message)
            }
        } catch {
            return .refused(error.localizedDescription)
        }
    }
}
