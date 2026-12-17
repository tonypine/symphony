import Foundation

/// What a QA launch asks the running app to open, through a file (`open.json` in the QA root), so a place of the app
/// opens without a restart and without finding the way by clicking: `{"id", "page", "ticket", "pull_request", "tab",
/// "item", "sheet"}`, each but the id optional. The app opens it through the code a click uses and answers in
/// `open.json.shown`: `{"id", "shown": true}` once its window shows it, or `{"id", "not_found": why}`.
///
/// The fields are the element report's state fields (`QAElementReport.State`), so what was asked is read back there.
/// Only QA mode reads it (`QAMode.openRequestFile`).
public struct QAOpenRequest: Decodable, Equatable, Sendable {
    public var id: Int
    /// A page by its name or title (`settings`); for a ticket or a pull request, the page it opens over.
    public var page: String?
    public var ticket: String?
    /// `<repo key>#<number>`.
    public var pullRequest: String?
    /// A section of Settings, or Shipped's Learnings.
    public var tab: String?
    /// What the page has selected: a repo's key, a provider's id, an initiative's ticket identifier.
    public var item: String?
    public var sheet: String?

    enum CodingKeys: String, CodingKey {
        case id, page, ticket, tab, item, sheet
        case pullRequest = "pull_request"
    }

    public init(
        id: Int, page: String? = nil, ticket: String? = nil, pullRequest: String? = nil, tab: String? = nil, item: String? = nil,
        sheet: String? = nil
    ) {
        self.id = id
        self.page = page
        self.ticket = ticket
        self.pullRequest = pullRequest
        self.tab = tab
        self.item = item
        self.sheet = sheet
    }

    /// A sheet or a drawer a request opens, by the name the report has it under.
    public enum Sheet: String, CaseIterable, Equatable, Sendable {
        case inbox, pause
        case addRepo = "add-repo"

        /// The page it opens over when the request names none.
        var page: SymphonyView { self == .addRepo ? .repos : .overview }
    }

    /// One thing the window does, as a click does it.
    public enum Step: Equatable {
        case page(SymphonyView)
        case ticket(String)
        case pullRequest(PullRequestPlace)
        case settingsSection(SettingsSection)
        case shippedTab(Shipped.Tab)
        case initiative(String)
        case provider(String)
        case repo(String)
        case sheet(Sheet)
    }

    /// A request the app can't follow, with what it can.
    public struct Refusal: Error, Equatable {
        public let why: String

        public init(why: String) { self.why = why }
    }

    /// The steps that open what was asked, in order.
    public func steps() throws -> [Step] {
        guard [page, ticket, pullRequest, sheet].contains(where: { $0 != nil }) else {
            throw Refusal(why: "the request names no page, ticket, pull_request or sheet")
        }
        let sheet = try self.sheet.map { name in
            try Sheet(rawValue: name) ?? { throw Refusal(why: "no sheet is named \(name): \(Self.list(Sheet.allCases.map(\.rawValue)))") }()
        }
        // A ticket and a pull request open over Tickets, as from its list.
        let under = ticket == nil && pullRequest == nil ? sheet?.page ?? .overview : .tickets
        let page = try self.page.map(Self.view(named:)) ?? under
        var steps: [Step] = [.page(page)]
        if let tab { try steps.append(Self.tab(tab, of: page)) }
        if let item { try steps.append(Self.item(item, of: page)) }
        if let ticket { steps.append(.ticket(ticket)) }
        if let pullRequest { try steps.append(.pullRequest(Self.place(pullRequest))) }
        if let sheet { steps.append(.sheet(sheet)) }
        return steps
    }

    /// Whether the window's state is what was asked: each field the request names is as it says.
    public func isShown(in state: QAElementReport.State) -> Bool {
        let wanted: [(String?, String?)] = [
            (page.flatMap { SymphonyView.named($0)?.rawValue }, state.page), (ticket, state.ticket), (pullRequest, state.pullRequest),
            (tab, state.tab), (item, state.item), (sheet, state.sheet),
        ]
        return wanted.allSatisfy { asked, shown in asked == nil || asked == shown }
    }

    private static func view(named name: String) throws -> SymphonyView {
        // The Inbox is Home's drawer, a sheet here.
        let views = SymphonyView.allCases.filter { $0 != .inbox }
        guard let view = SymphonyView.named(name), views.contains(view) else {
            throw Refusal(why: "no page is named \(name): \(list(views.map(\.rawValue)))")
        }
        return view
    }

    private static func tab(_ name: String, of page: SymphonyView) throws -> Step {
        switch page {
        case .settings:
            guard let section = SettingsSection(rawValue: name) else {
                throw Refusal(why: "Settings has no section \(name): \(list(SettingsSection.allCases.map(\.rawValue)))")
            }
            return .settingsSection(section)
        case .shipped:
            guard let tab = Shipped.Tab(rawValue: name) else {
                throw Refusal(why: "Shipped has no tab \(name): \(list(Shipped.Tab.allCases.map(\.rawValue)))")
            }
            return .shippedTab(tab)
        default:
            throw Refusal(why: "\(page.rawValue) has no tab: settings and shipped have")
        }
    }

    private static func item(_ name: String, of page: SymphonyView) throws -> Step {
        switch page {
        case .initiatives: .initiative(name)
        case .providers: .provider(name)
        case .repos: .repo(name)
        default: throw Refusal(why: "\(page.rawValue) selects no item: initiatives, providers and repos do")
        }
    }

    private static func place(_ name: String) throws -> PullRequestPlace {
        let parts = name.split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, let number = Int(parts[1]) else {
            throw Refusal(why: "pull_request is \(name), not <repo key>#<number>")
        }
        return PullRequestPlace(repoKey: String(parts[0]), number: number)
    }

    private static func list(_ names: [String]) -> String { names.joined(separator: ", ") }
}

/// The app's answer to a request, in `<file>.shown`. `id` is the request's.
public struct QAOpenAnswer: Encodable, Equatable, Sendable {
    public var id: Int
    public var shown: Bool?
    public var notFound: String?
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case id, shown, error
        case notFound = "not_found"
    }

    public init(id: Int, shown: Bool? = nil, notFound: String? = nil, error: String? = nil) {
        self.id = id
        self.shown = shown
        self.notFound = notFound
        self.error = error
    }
}

/// Follows the request file: takes each request, which leaves the file gone, hands it over and writes its answer beside
/// it. So no request is taken twice, by a window opened again or by the app started again.
@MainActor
public final class QAOpenRequestFollower {
    private let file: URL
    private let open: (QAOpenRequest) -> Void
    private var changes: DispatchSourceFileSystemObject?
    private var last: Int?

    public init(file: URL, open: @escaping (QAOpenRequest) -> Void) {
        self.file = file
        self.open = open
    }

    /// Watches the file's folder, made when missing: a file replaced whole is another file.
    public func start() throws {
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = Darwin.open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let changes = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        changes.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.read() } }
        changes.setCancelHandler { close(descriptor) }
        changes.resume()
        self.changes = changes
        read()
    }

    public func stop() {
        changes?.cancel()
        changes = nil
    }

    /// Takes the file's request, when one is there. Moved away before it is read, so one that replaces it meanwhile is
    /// not lost.
    func read() {
        let taken = file.path + ".taken"
        guard rename(file.path, taken) == 0 else { return }
        guard let data = FileManager.default.contents(atPath: taken), let request = try? JSONDecoder().decode(QAOpenRequest.self, from: data) else {
            NSLog("QA's open request in \(taken) can't be read")
            return
        }
        last = request.id
        open(request)
    }

    /// Writes the answer; one to a request that was asked again since is nobody's.
    public func answer(_ answer: QAOpenAnswer) throws {
        guard answer.id == last else { return }
        try JSONEncoder().encode(answer).write(to: URL(fileURLWithPath: file.path + ".shown"), options: .atomic)
    }
}
