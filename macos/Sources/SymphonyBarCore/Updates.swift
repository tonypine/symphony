import Foundation

/// Sends an HTTP request; `URLSessionUpdateTransport` in the app, a stub in tests.
public protocol UpdateTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Sends update checks with a session that keeps no HTTP cache, so `ETag` handling stays with `UpdateChecker`.
public struct URLSessionUpdateTransport: UpdateTransport {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// The running app's build, compared with a release's `version.json` `build`.
public struct AppBuild: Equatable {
    /// `CFBundleVersion`, 0 when it is missing or not a number.
    public var build: Int
    /// True for a build without the embedded Symphony binary, such as a local `make` build.
    public var isDevelopment: Bool
    /// `CFBundleShortVersionString`, for example `0.0.1.42`; nil when it is missing.
    public var version: String?

    public init(build: Int, isDevelopment: Bool, version: String? = nil) {
        self.build = build
        self.isDevelopment = isDevelopment
        self.version = version
    }

    /// Reads the build from an Info.plist dictionary; releases embed Symphony at `Contents/Resources/symphony`.
    public init(infoDictionary: [String: Any]?, hasEmbeddedSymphony: Bool) {
        let build = (infoDictionary?["CFBundleVersion"] as? String)?.trimmingWhitespace()
        let version = (infoDictionary?["CFBundleShortVersionString"] as? String)?.trimmingWhitespace()
        self.init(
            build: build.flatMap { Int($0) } ?? 0,
            isDevelopment: !hasEmbeddedSymphony,
            version: version?.isEmpty == false ? version : nil
        )
    }
}

/// A published release whose assets the app can update from.
public struct Release: Equatable {
    /// For example `0.0.1.42`.
    public var version: String
    public var build: Int
    /// The release body, as written by `scripts/release/package.sh`.
    public var notes: String
    public var pageURL: URL
    /// Number of changes since the previous release, when known.
    public var changes: Int?
    /// Where to download the app from, nil when the release doesn't list it.
    public var assets: ReleaseAssets?
    /// The settings keys its build rewrites by itself; none from a release that didn't list them.
    public var settingsMigrations: [ReleaseSettingsMigration]

    public init(
        version: String,
        build: Int,
        notes: String,
        pageURL: URL,
        changes: Int?,
        assets: ReleaseAssets? = nil,
        settingsMigrations: [ReleaseSettingsMigration] = []
    ) {
        self.version = version
        self.build = build
        self.notes = notes
        self.pageURL = pageURL
        self.changes = changes
        self.assets = assets
        self.settingsMigrations = settingsMigrations
    }
}

/// The download URLs of a release's zipped app and the files that check it.
public struct ReleaseAssets: Equatable {
    /// For example `Symphony-0.0.1.42.zip`.
    public var zipName: String
    public var zip: URL
    /// The `.sha256` file.
    public var checksum: URL
    /// The `.minisig` file, nil when the release wasn't signed with minisign.
    public var signature: URL?

    public init(zipName: String, zip: URL, checksum: URL, signature: URL?) {
        self.zipName = zipName
        self.zip = zip
        self.checksum = checksum
        self.signature = signature
    }
}

/// The outcome of one update check.
public enum UpdateCheckResult: Equatable {
    /// The latest release, or the one Symphony reported, is newer than the running build.
    case available(Release)
    /// The running build is the latest release, or newer.
    case upToDate(Release)
    /// The check failed; the message says why, for a check started by hand. `retryAt` is when GitHub lifts the
    /// rate limit the check hit, nil for any other failure.
    case failed(String, retryAt: Date? = nil)
}

/// Checks GitHub for a newer Symphony release: the latest one, or the one Symphony reported, by its tag. GitHub may
/// serve the previous release as the latest for a minute after a new one is published; a release's own URL has no
/// older answer to serve. Unauthenticated, so every request counts against GitHub's
/// `hourlyRateLimit` for this Mac's address, shared with every other unauthenticated tool on it. That includes a
/// 304 Not Modified to `If-None-Match`, which only saves downloading the unchanged release.
public final class UpdateChecker {
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/tonypine/symphony/releases/latest")!
    /// A release's URL is this one with its tag appended.
    public static let releaseTagsURL = URL(string: "https://api.github.com/repos/tonypine/symphony/releases/tags")!
    /// GitHub's limit on unauthenticated API requests from one address, per hour.
    public static let hourlyRateLimit = 60
    /// The longest GitHub's rate limit lasts: the limit resets at most an hour after it is reached.
    public static let rateLimitWindow: TimeInterval = 60 * 60
    /// How often the app checks in the background outside Automatically when released.
    public static let interval: TimeInterval = 6 * 60 * 60
    public static let timeout: TimeInterval = 30
    /// Name of the release asset that holds the version and build.
    public static let versionAsset = "version.json"

    private let transport: UpdateTransport
    private let url: URL
    private let releaseTagsURL: URL?
    private let userAgent: String
    private let now: () -> Date
    /// For each URL asked, its last response's `ETag` and the release it described, reused on 304 Not Modified.
    private var cached: [URL: (etag: String, release: Release)] = [:]

    /// `url` answers with the latest release. Without a `releaseTagsURL`, as with a local update feed, which has no
    /// other URL, a reported release is asked for at `url` too.
    public init(
        transport: UpdateTransport = URLSessionUpdateTransport(),
        url: URL = UpdateChecker.latestReleaseURL,
        releaseTagsURL: URL? = UpdateChecker.releaseTagsURL,
        userAgent: String = "Symphony-macOS",
        now: @escaping () -> Date = Date.init
    ) {
        self.transport = transport
        self.url = url
        self.releaseTagsURL = releaseTagsURL
        self.userAgent = userAgent
        self.now = now
    }

    /// How often the app checks in the background in `mode`: every `releaseCheckMinutes`, moved into
    /// `AppSettings.releaseCheckMinutesRange`, in Automatically when released, every `interval` otherwise.
    public static func interval(for mode: UpdateMode, releaseCheckMinutes: Int) -> TimeInterval {
        guard mode == .onRelease else { return interval }
        return TimeInterval(AppSettings.clampedReleaseCheckMinutes(releaseCheckMinutes) * 60)
    }

    /// What a failed check's message starts with, before the reason.
    public static let failurePrefix = "Couldn't check for updates: "

    /// The reason in a failed check's message, without `failurePrefix`.
    public static func failureReason(_ message: String) -> String {
        message.hasPrefix(failurePrefix) ? String(message.dropFirst(failurePrefix.count)) : message
    }

    /// Fetches the latest release, or the `reported` one by its tag, and compares its build with `current`. A
    /// reported release that GitHub doesn't have, or whose build isn't newer, is a failed check, never up to date:
    /// it doesn't say which release is the latest. The background timer then asks for the latest.
    public func check(current: AppBuild, reported: ReportedRelease? = nil) async -> UpdateCheckResult {
        let tag = releaseTagsURL == nil ? nil : reported?.tag
        switch await fetchRelease(tag: tag) {
        case let .success(release):
            if release.build > current.build { return .available(release) }
            guard let tag else { return .upToDate(release) }
            let reason = "\(tag), which Symphony reported, is build \(release.build), not newer than this app's \(current.build)"
            return .failed(Self.failurePrefix + reason)
        case let .failure(failure):
            return .failed(failure.message, retryAt: failure.retryAt)
        }
    }

    /// The request for the latest release, or the one with `tag`, with its URL's last `ETag` when there is one.
    public func releaseRequest(tag: String? = nil) -> URLRequest {
        let url = releaseURL(tag: tag)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let etag = cached[url]?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        return request
    }

    private func releaseURL(tag: String?) -> URL {
        guard let tag, let releaseTagsURL else { return url }
        return releaseTagsURL.appendingPathComponent(tag)
    }

    /// The latest release, or the one with `tag`.
    private func fetchRelease(tag askedTag: String?) async -> Result<Release, CheckFailure> {
        let url = releaseURL(tag: askedTag)
        guard let (data, response) = try? await transport.send(releaseRequest(tag: askedTag)) else {
            return .failure(.init("couldn't reach GitHub"))
        }
        switch response.statusCode {
        case 200:
            break
        case 304:
            if let release = cached[url]?.release { return .success(release) }
            return .failure(.init("GitHub answered 304 Not Modified to a first request"))
        case 403, 429:
            return .failure(.init("GitHub's rate limit is reached; try again later", retryAt: rateLimitReset(response)))
        case 404:
            return .failure(.init(
                askedTag.map { "GitHub has no release \($0), which Symphony reported" } ?? "no Symphony release is published yet"
            ))
        default:
            return .failure(.init("GitHub answered with HTTP \(response.statusCode)"))
        }

        guard let payload = try? JSONDecoder().decode(ReleasePayload.self, from: data),
            let pageURL = URL(string: payload.htmlUrl)
        else { return .failure(.init("GitHub's \(askedTag.map { "release \($0)" } ?? "latest release") couldn't be read")) }
        let assets = Dictionary(payload.assets.map { ($0.name, $0.browserDownloadUrl) }) { first, _ in first }
        let tag = payload.tagName
        let releaseName = askedTag == nil ? "the latest release (\(tag))" : "the release Symphony reported (\(tag))"

        guard let versionURL = assets[Self.versionAsset].flatMap(URL.init(string:)) else {
            return .failure(.init("\(releaseName) has no \(Self.versionAsset)"))
        }
        guard let (versionData, versionResponse) = try? await transport.send(assetRequest(versionURL)) else {
            return .failure(.init("couldn't download \(Self.versionAsset) for \(tag)"))
        }
        guard versionResponse.statusCode == 200,
            let info = try? JSONDecoder().decode(VersionInfo.self, from: versionData)
        else { return .failure(.init("\(Self.versionAsset) for \(tag) couldn't be read")) }
        guard let zip = info.zip, let zipURL = assets[zip].flatMap(URL.init(string:)),
            let checksumURL = assets["\(zip).sha256"].flatMap(URL.init(string:))
        else {
            return .failure(.init("\(releaseName) has no app to download"))
        }
        let signatureURL = info.minisig.flatMap { assets[$0] }.flatMap(URL.init(string:))

        let notes = payload.body ?? ""
        let release = Release(
            version: info.version,
            build: info.build,
            notes: notes,
            pageURL: pageURL,
            changes: Self.changeCount(notes: notes) ?? info.changes,
            assets: ReleaseAssets(zipName: zip, zip: zipURL, checksum: checksumURL, signature: signatureURL),
            settingsMigrations: info.settingsMigrations ?? []
        )
        if let etag = response.value(forHTTPHeaderField: "ETag") {
            cached[url] = (etag, release)
        }
        return .success(release)
    }

    /// When GitHub lifts the rate limit a 403 or 429 reports: `Retry-After` seconds from now, else the
    /// `X-RateLimit-Reset` time, kept within `rateLimitWindow` from now. Without either, `rateLimitWindow` from now.
    private func rateLimitReset(_ response: HTTPURLResponse) -> Date {
        let now = now()
        let latest = now.addingTimeInterval(Self.rateLimitWindow)
        func seconds(_ header: String) -> TimeInterval? {
            response.value(forHTTPHeaderField: header).flatMap { TimeInterval($0.trimmingWhitespace()) }
        }
        if let retryAfter = seconds("Retry-After") {
            return min(now.addingTimeInterval(max(retryAfter, 0)), latest)
        }
        if let reset = seconds("X-RateLimit-Reset") {
            return min(max(Date(timeIntervalSince1970: reset), now), latest)
        }
        return latest
    }

    private func assetRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// The change count from the notes' first line, for example 12 from "12 changes since v0.0.1.41:".
    public static func changeCount(notes: String) -> Int? {
        let firstLine = notes.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let words = firstLine.trimmingWhitespace().split(separator: " ", maxSplits: 2)
        guard words.count >= 2, let count = Int(words[0]) else { return nil }
        let unit = words[1].trimmingCharacters(in: .punctuationCharacters)
        return unit == "change" || unit == "changes" ? count : nil
    }

    private struct CheckFailure: Error {
        let message: String
        let retryAt: Date?

        init(_ reason: String, retryAt: Date? = nil) {
            message = UpdateChecker.failurePrefix + reason
            self.retryAt = retryAt
        }
    }

    private struct ReleasePayload: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadUrl: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadUrl = "browser_download_url"
            }
        }

        let tagName: String
        let htmlUrl: String
        let body: String?
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlUrl = "html_url"
            case body
            case assets
        }
    }

    private struct VersionInfo: Decodable {
        let version: String
        let build: Int
        let zip: String?
        let minisig: String?
        let changes: Int?
        let settingsMigrations: [ReleaseSettingsMigration]?

        enum CodingKeys: String, CodingKey {
            case version, build, zip, minisig, changes
            case settingsMigrations = "settings_migrations"
        }
    }
}

/// Menu text for updates.
public enum UpdateMenu {
    public static let checkTitle = "Check for Updates…"
    public static let checkingTitle = "Checking for Updates…"
    public static let releaseNotesTitle = "Release Notes…"
    public static let openReleasePageTitle = "Open Release Page"
    public static let installingTitle = "Updating Symphony…"
    /// Shown while an update waits for agent runs, in place of the restart's items.
    public static let updateNowTitle = "Update Now Anyway"
    public static let cancelUpdateTitle = "Cancel Update"

    /// The menu's cancel item: Cancel Update while an update restarts Symphony, downloads, or waits ready for its
    /// moment (TP-1590), as its action calls the update off; Cancel Restart otherwise.
    public static func cancelTitle(restartIsUpdate: Bool, downloading: Bool, ready: Bool) -> String {
        restartIsUpdate || downloading || ready ? cancelUpdateTitle : StatusMenu.cancelRestartTitle
    }
    public static let failedTitle = "Symphony wasn't updated"

    /// For example "Update to v0.0.1.42".
    public static func installTitle(_ release: Release) -> String {
        "Update to v\(release.version)"
    }

    /// The line under the update items while the release downloads and is checked.
    public static func preparingLine(_ release: Release) -> String {
        "Updating: downloading and verifying v\(release.version)…"
    }

    /// While an update waits for agent runs, for example "Updating to v0.0.1.42: waiting for 2 agent runs…", with
    /// " (35 min)" once the wait is past the restart timeout and Update Now Anyway shows.
    public static func waitingLine(version: String, activeRuns: Int, minutes: Int?) -> String {
        let runs = activeRuns == 1 ? "1 agent run" : "\(activeRuns) agent runs"
        return "Updating to v\(version): waiting for \(runs)…" + (minutes.map { " (\($0) min)" } ?? "")
    }

    /// What an update Symphony has ready waits for while dispatch goes on (TP-1590).
    public static let readyWaitLine = "Installs at the first moment no agent run is active"

    /// Under the update items while Symphony has `version` ready and keeps dispatching (TP-1590).
    public static func readyLine(version: String) -> String {
        "v\(version) is ready: it installs at the first moment no agent run is active."
    }

    /// Under a release whose on-release update Cancel Update called off (S2e).
    public static let cancelledLine = "You cancelled this update. It waits for you; a newer release installs by itself."

    /// The confirmation before an update, which says what will happen to agent runs.
    public static func confirmation(
        _ release: Release,
        symphonyRunning: Bool,
        migrating: [ReleaseSettingsMigration] = []
    ) -> String {
        let settings = settingsChangeWords(migrating).map { " It \($0) in your file, done for you." } ?? ""
        let swap = "Symphony downloads and verifies v\(release.version), checks your settings with it, then relaunches "
            + "as the new version. The current version is kept as Symphony (previous).app." + settings
        guard symphonyRunning else { return swap }
        return swap + " Dispatch is paused first, and the update waits for active agent runs to finish."
    }

    /// Under an available release that will change your settings file, for example "Update to v0.0.1.700 available; it
    /// renames one setting in your file, done for you". Nil when it changes nothing there.
    public static func migrationLine(_ release: Release, migrating: [ReleaseSettingsMigration]) -> String? {
        settingsChangeWords(migrating).map { "Update to v\(release.version) available; it \($0) in your file, done for you" }
    }

    /// "renames one setting", "changes 2 settings": a removal is a change, not a rename.
    private static func settingsChangeWords(_ migrating: [ReleaseSettingsMigration]) -> String? {
        guard !migrating.isEmpty else { return nil }
        let verb = migrating.allSatisfy { $0.to != nil } ? "renames" : "changes"
        return "\(verb) \(migrating.count == 1 ? "one setting" : "\(migrating.count) settings")"
    }

    /// Why a release isn't offered, and what Retry will do. Nil for one you skipped yourself.
    public static func skippedLine(_ skipped: SkippedRelease) -> String? {
        let version = "v\(skipped.version)"
        switch skipped.reason {
        case .skipped:
            return nil
        case .refused:
            let retry = retryTitle(version: skipped.version)
            guard let spot = skipped.detail.flatMap(ConfigCheck.unreadable) else {
                guard let detail = skipped.detail else {
                    return "\(version) can't read your settings and can't migrate them; edit the file, then choose \(retry)."
                }
                return "\(version) can't read your settings and can't migrate them: \(ConfigCheck.reasonFirst(detail)) "
                    + "This version keeps running; edit the file, then choose \(retry)."
            }
            return "\(version) can't read \(spot) in your settings; edit it, then choose \(retry)."
        case .rolledBack:
            guard let detail = skipped.detail else { return "\(version) was rolled back; Retry installs it again" }
            if let key = ConfigCheck.refusedKey(detail) { return "\(version) can't read `\(key)` in your settings; Retry migrates it" }
            return "\(version) was rolled back: \(detail). Retry installs it again"
        }
    }

    /// Shown after a relaunch that is still the old build: the helper put the old app back.
    public static func rolledBackMessage(_ pending: PendingUpdate, logPath: String) -> String {
        "The update to v\(pending.version) couldn't replace the app, so this version was put back. See \(logPath)."
    }

    /// The install item for a release an update rolled back, for example "Retry v0.0.1.43".
    public static func retryTitle(_ release: Release) -> String {
        retryTitle(version: release.version)
    }

    static func retryTitle(version: String) -> String {
        "Retry v\(version)"
    }

    /// Shown by the build a health check put back: which version was rolled back and why. Choosing it opens that
    /// version's notes.
    public static func rolledBackLine(_ record: RollbackRecord) -> String {
        "v\(record.version) was rolled back: \(record.reason)"
    }

    /// Above the rolled-back version's notes: what failed, and where the steps to roll back by hand are.
    public static func rolledBackNotesMessage(_ record: RollbackRecord) -> String {
        "\(rolledBackLine(record)). To roll back by hand, or to keep the app from installing a version again, "
            + "choose \(rollbackStepsTitle)."
    }

    /// The notes window's button after a rollback, which opens `rollbackStepsURL`.
    public static let rollbackStepsTitle = "Open Rollback Steps"
    /// The README's Rollback section.
    public static let rollbackStepsURL = URL(
        string: "https://github.com/tonypine/symphony/blob/main/macos/README.md#rollback"
    )!

    /// After an update passed its health check, for example "Updated to v0.0.1.43 (12 changes)". Choosing it opens
    /// that version's notes.
    public static func updatedLine(_ update: LastUpdate) -> String {
        ([ "Updated to v\(update.version)" + changesSuffix(update.details.changes) ] + update.settingsChanges).joined(separator: "; ")
    }

    /// Shown when a version failed its health check but wasn't rolled back, with how to do it by hand.
    public static func rollbackFailedLine(version: String, reason: String, problem: RollbackProblem) -> String {
        "v\(version) failed its check (\(reason)) and couldn't be rolled back: \(problem.detail). \(problem.manualSteps)"
    }

    /// Records the available release's build as skipped.
    public static let skipTitle = "Skip This Version"

    /// For example "Update available: v0.0.1.42 (12 changes)", labelled for a development build.
    public static func availableTitle(_ release: Release, current: AppBuild) -> String {
        releaseTitle("Update available", release, current: current)
    }

    /// For example "Update skipped: v0.0.1.42 (12 changes)", for a release you skipped or an update rolled back.
    public static func skippedTitle(_ release: Release, reason: SkippedRelease.Reason, current: AppBuild) -> String {
        switch reason {
        case .skipped:
            return releaseTitle("Update skipped", release, current: current)
        case .rolledBack:
            return releaseTitle("Update rolled back", release, current: current)
        case .refused:
            return releaseTitle("Update refused", release, current: current)
        }
    }

    private static func releaseTitle(_ prefix: String, _ release: Release, current: AppBuild) -> String {
        var title = "\(prefix): v\(release.version)" + changesSuffix(release.changes)
        if current.isDevelopment { title += " · development build" }
        return title
    }

    /// " (12 changes)", " (1 change)", or nothing when the count is unknown.
    static func changesSuffix(_ changes: Int?) -> String {
        changes.map { " (\(changeCount($0)))" } ?? ""
    }

    /// "12 changes" or "1 change".
    static func changeCount(_ changes: Int) -> String {
        changes == 1 ? "1 change" : "\(changes) changes"
    }

    /// The line under Check for Updates after a check started by hand, nil when there's none to show.
    public static func manualResultLine(_ result: UpdateCheckResult) -> String? {
        switch result {
        case .available:
            return nil
        case let .upToDate(release):
            return "Symphony is up to date (v\(release.version))"
        case let .failed(message, _):
            return message
        }
    }

    /// Title of the Release Notes window, for example "Symphony 0.0.1.42".
    public static func releaseNotesHeading(_ release: Release) -> String {
        "Symphony \(release.version)"
    }
}
