import Foundation

// The Repos page's Infrastructure section: the repository's environments, each on a card, and of the one that is open
// its versions, its variables, what its services use, and a deploy, a rollback or a removal while it runs. This file says what each row and line says, so it is
// tested without a window; `RepoInfrastructureModel` reads and writes it.

/// The section's last read, put in words.
public struct RepoInfrastructure: Equatable {
    public let environments: InfrastructureEnvironments
    public let hosts: InfrastructureHosts
    public let now: Date
    public let calendar: Calendar

    public init(environments: InfrastructureEnvironments, hosts: InfrastructureHosts, now: Date, calendar: Calendar = .current) {
        self.environments = environments
        self.hosts = hosts
        self.now = now
        self.calendar = calendar
    }

    public static let addTitle = "Add an Environment…"
    public static let noEnvironmentTitle = "No environment"
    public static let attentionTitle = "Needs attention"
    public static let editTitle = "Edit…"
    public static let removeTitle = "Remove…"
    public static let askingGitHubReason = "GitHub is being asked"
    public static let deployTitle = "Deploy…"
    public static let rollBackTitle = "Roll Back…"
    public static let tryAgainTitle = "Try Again"
    public static let endUndoTitle = "End as Not Undone"
    public static let removingReason = "It is being removed"
    public static let deployingReason = "A deploy is running"
    public static let movingReason = "It is moving"
    public static let notDeployedTitle = "Not deployed"
    public static let noVariablesTitle = "No variables"
    public static let setByPersonTitle = "Set by you"
    public static let givenTitle = "Set by Symphony"
    public static let generateTitle = "Generate"
    public static let replaceTitle = "Replace…"

    /// The repository's environments, oldest first.
    public func environments(of repository: String) -> [InfrastructureEnvironment] {
        environments.environments.filter { $0.repositoryID == repository }
    }

    public func environment(_ id: String?) -> InfrastructureEnvironment? { environments.environments.first { $0.id == id } }

    /// How the environment's host is named; its id while the host is not read.
    public func hostLabel(_ environment: InfrastructureEnvironment) -> HostLabel? {
        environment.hostID.map { id in hosts.hosts.first { $0.id == id }.map(hosts.label) ?? HostLabel(id) }
    }

    // MARK: The environments

    /// An environment's card, and the head of its page.
    public struct EnvironmentCard: Equatable, Identifiable {
        /// What serves: a version and where it stands, or why there is none.
        public enum Serving: Equatable {
            case version(hash: String, behind: Int?)
            case word(String)
        }

        public let id: String
        public let name: String
        public let status: DesignTokens.Status
        public let hostnames: [String]
        /// What runs on it, what stopped or what is not right, in a few words; nil when nothing is to be said.
        public struct Flag: Equatable {
            public let status: DesignTokens.Status
            public let text: String
        }

        /// Its addresses answer, so they can be opened.
        public let opens: Bool
        public let host: HostLabel?
        public let serving: Serving
        /// Why it can't be edited or removed now; nil when it can.
        public let editReason: String?
        public let removeReason: String?
        /// Whether there is another host it can be moved to now.
        public let movable: Bool
        public let flag: Flag?
        /// The secrets nobody has set.
        public let missingVariables: Int
        /// What serves, each with its health; none before the first deploy.
        public let services: [ServiceRow]
        /// What its services use together.
        public let cpu: ServiceRow.Usage?
        public let memory: ServiceRow.Usage?
    }

    public func cards(_ repository: String) -> [EnvironmentCard] { environments(of: repository).map(card) }

    public func card(_ environment: InfrastructureEnvironment) -> EnvironmentCard {
        let removing = environment.removal?.state == .running
        let services = serviceRows(environment.services, of: environment)
        return EnvironmentCard(
            id: environment.id, name: environment.name, status: status(environment), hostnames: environment.hostnames,
            opens: environment.serves && environment.removal == nil, host: hostLabel(environment), serving: serving(environment),
            editReason: environment.removal != nil ? Self.removingReason : environment.runningMove != nil ? Self.movingReason : nil,
            removeReason: removing ? Self.removingReason : environment.runningMove != nil ? Self.movingReason
                : environment.busy ? Self.deployingReason : removalSilence(environment),
            movable: !moveTargets(environment).isEmpty, flag: flag(environment), missingVariables: environment.missingVariables.count,
            services: services, cpu: total(of: environment, \.cpu, cpuUsage), memory: total(of: environment, \.memory) { usage, silent in
                let limits = environment.services.compactMap(\.memoryLimitMB)
                return memoryUsage(usage, silent: silent) { "\(MemoryText.limit(Int($0.rounded()))) of \(MemoryText.limit(limits.reduce(0, +)))" }
            }
        )
    }

    /// The services' usages as one: what they use at the same time, added up. Nil while none has told any.
    private func total(
        of environment: InfrastructureEnvironment, _ measure: KeyPath<EnvironmentService, ServiceUsage?>, _ words: (ServiceUsage, _ silent: Bool) -> ServiceRow.Usage
    ) -> ServiceRow.Usage? {
        guard environment.serves else { return nil }
        let usages = environment.services.compactMap { $0[keyPath: measure] }
        guard !usages.isEmpty else { return nil }
        return words(ServiceUsage.total(usages), environment.hostSilent)
    }

    /// What is said on the card of an environment: what runs or stopped first, then what is wrong, a secret nobody has
    /// set, and what else needs attention.
    private func flag(_ environment: InfrastructureEnvironment) -> EnvironmentCard.Flag? {
        if let removal = environment.removal { return removal.state == .running ? .init(status: .working, text: "Removing") : .init(status: .problem, text: "Not removed") }
        switch environment.adoption {
        case .running?: return .init(status: .working, text: "Taking over")
        case .failed?: return .init(status: .problem, text: "Not taken over")
        case nil: break
        }
        if let move = environment.runningMove { return .init(status: .working, text: "Moving to \(move.to)") }
        if environment.busy { return .init(status: .working, text: "Deploying\(environment.deploy?.hash.map { " \($0)" } ?? "")") }
        if environment.failedMove != nil { return .init(status: .problem, text: "Not moved") }
        if environment.status == "failed" { return .init(status: .problem, text: "Deploy failed") }
        let attention = attention(environment)
        if let problem = attention.first(where: { $0.status == .problem }) { return .init(status: .problem, text: problem.sentence) }
        let missing = environment.missingVariables.count
        if missing > 0 { return .init(status: .you, text: "\(missing) variable\(missing == 1 ? "" : "s") missing") }
        return attention.first.map { .init(status: $0.status, text: $0.sentence) }
    }

    /// "1 version behind", "3 versions behind", "Latest".
    public static func standing(_ behind: Int) -> String {
        behind == 0 ? "Latest" : "\(behind) version\(behind == 1 ? "" : "s") behind"
    }

    private func status(_ environment: InfrastructureEnvironment) -> DesignTokens.Status {
        if let removal = environment.removal { return removal.state == .running ? .working : .problem }
        if environment.busy { return .working }
        if environment.status == "failed" { return .problem }
        guard environment.serves else { return .idle }
        if environment.addressUnanswered || !environment.unwell.isEmpty { return .problem }
        return environment.hostSilent ? .you : .done
    }

    private func serving(_ environment: InfrastructureEnvironment) -> EnvironmentCard.Serving {
        if let removal = environment.removal { return .word(removal.state == .running ? "Removing" : "Not removed") }
        if environment.runningMove?.saving == false { return .word("Down for maintenance") }
        if let live = environment.live {
            return live.hash.map { .version(hash: $0, behind: environment.versionsBehind) } ?? .word("Put up by hand")
        }
        guard environment.busy else { return .word(Self.notDeployedTitle) }
        return .word(environment.adoption == .running ? "Taking over" : "Deploying")
    }

    // MARK: What needs attention

    /// Something that is not right though nothing runs.
    public struct Attention: Equatable {
        public let status: DesignTokens.Status
        public let sentence: String
        /// What a command printed about it.
        public var output: String?
        /// It is the old copy a move left, which a person may have removed.
        public var removesOldCopy = false
    }

    public func attention(_ environment: InfrastructureEnvironment) -> [Attention] {
        guard environment.removal == nil, !environment.busy else { return [] }
        var attention: [Attention] = []
        if environment.adoption == .failed {
            attention.append(Attention(status: .problem, sentence: "The site put up by hand was not taken over"))
            if let cause = environment.cause { attention.append(Attention(status: .problem, sentence: cause)) }
        } else if environment.status != "failed", let cause = environment.cause {
            attention.append(Attention(status: .problem, sentence: cause, output: environment.deploy?.output))
        }
        if environment.hostSilent { attention.append(Attention(status: .you, sentence: silence(environment))) }
        if let move = environment.move {
            switch move.oldCopy {
            case .kept?: attention.append(Attention(status: .you, sentence: "The old copy of the data is still on \(move.from)", removesOldCopy: true))
            case .removing?: attention.append(Attention(status: .working, sentence: "Removing the old copy of the data from \(move.from)"))
            case .removed?, nil: break
            }
        }
        guard environment.serves else { return attention }
        if environment.addressUnanswered, environment.cause == nil {
            attention.append(Attention(status: .problem, sentence: "\(Self.and(environment.hostnames)) \(environment.hostnames.count > 1 ? "do" : "does") not answer from outside"))
        }
        if !environment.hostSilent {
            attention += environment.unwell.map { Attention(status: .problem, sentence: "\($0) is \(environment.health[$0] ?? "not healthy")") }
        }
        if environment.changesWaiting { attention.append(Attention(status: .you, sentence: "Saved changes are not deployed")) }
        return attention
    }

    /// "apps has not answered since 14:02 UTC": Symphony's words, which it refuses a deploy there with.
    private func silence(_ environment: InfrastructureEnvironment) -> String {
        environment.hostSilence ?? "\(hostLabel(environment)?.phrase ?? "Its host") has not answered"
    }

    private func lastReport(_ environment: InfrastructureEnvironment) -> Date? { hosts.hosts.first { $0.id == environment.hostID }?.lastReportedAt }

    /// Why nothing can be deployed on its host now: Symphony refuses it in the same words.
    public func deployOffReason(_ environment: InfrastructureEnvironment) -> String? { environment.hostSilent ? silence(environment) : nil }

    /// Why it can't be removed now; one that never ran has nothing on its host.
    private func removalSilence(_ environment: InfrastructureEnvironment) -> String? {
        environment.live != nil || environment.deploy != nil ? deployOffReason(environment) : nil
    }

    /// "Symphony has not answered since 14:02": a deploy it was asked for then may have started.
    public func unansweredSentence(since asked: Date) -> String { "Symphony has not answered since \(moment(asked))" }

    /// "The newest commit was last read at 14:02: GitHub did not answer".
    public func unreadSentence(_ unread: InfrastructureDeployPlan.Unread) -> String {
        "The newest commit \(unread.fetchedAt.map { "was last read at \(moment($0))" } ?? "couldn't be read"): \(unread.error)"
    }

    // MARK: A deploy, a rollback or a removal

    public struct Progress: Equatable {
        /// What its button does: once it stopped halfway, or to stop a move.
        public enum Retry: Equatable {
            case deployAgain, removeAgain, endUndo, stopMove
        }

        public let title: String
        public let steps: [InfrastructureEnvironment.Step]
        public let retry: Retry?
        public let cause: String?
        public let output: String?
        /// Why its button is off.
        public var retryOffReason: String?
    }

    /// What runs on `environment`, or stopped halfway; nil when nothing did.
    public func progress(_ environment: InfrastructureEnvironment, detail: EnvironmentDetail?) -> Progress? {
        if let removal = environment.removal {
            let failed = removal.state == .failed
            return Progress(
                title: "\(failed ? "Could not remove" : "Removing") \(environment.name)", steps: removal.steps, retry: failed ? .removeAgain : nil,
                cause: removal.cause, output: nil, retryOffReason: removalSilence(environment)
            )
        }
        guard environment.adoption == nil else { return nil }
        if let move = environment.runningMove {
            return Progress(title: move.title, steps: move.steps, retry: move.canStop ? .stopMove : nil, cause: nil, output: nil)
        }
        if let move = environment.failedMove {
            return Progress(title: move.title, steps: move.steps, retry: nil, cause: environment.cause, output: environment.deploy?.output)
        }
        let version = environment.deploy?.hash.map { " \($0)" } ?? ""
        if environment.status == "failed" {
            let failed = environment.deploy?.state == "failed"
            return Progress(
                title: "Could not deploy\(version)", steps: environment.steps, retry: failed ? .deployAgain : nil, cause: environment.cause,
                output: failed ? environment.deploy?.output : nil, retryOffReason: deployOffReason(environment)
            )
        }
        guard environment.busy else { return nil }
        let back = detail?.versions.contains { $0.state == .rollingBack } ?? false
        // The host is late with its undo: why, and a way to end it.
        let late = environment.undoLate
        return Progress(
            title: "\(back ? "Rolling back to" : "Deploying")\(version)", steps: environment.steps, retry: late ? .endUndo : nil,
            cause: late ? environment.cause : nil, output: nil
        )
    }

    // MARK: The versions

    public struct VersionRow: Equatable, Identifiable {
        /// What is said of it: with a glyph and its colour, as a plain word, or as a quiet one.
        public enum Standing: Equatable {
            case state(DesignTokens.Status, String)
            /// The one check of its build that failed, named as GitHub does.
            case failed(String)
            case word(String)
            case quiet(String)
            /// The registry or GitHub is being asked.
            case reading
        }

        public var id: String { commit }
        public let commit: String
        public let hash: String
        public let title: String
        public let merged: String
        public let migrations: [String]
        public let standing: Standing
        /// When its build failed, or for how long it has run: "2 h ago", "for 12 min".
        public var since: String?
        /// The standing in full, with the exact time.
        public var explanation: String?
        /// The run at GitHub.
        public var url: URL?
        /// Where it stands as VoiceOver says it: in full.
        public var spoken: String {
            if let explanation { return explanation }
            return switch standing {
            case let .state(_, word), let .word(word), let .quiet(word): word
            case let .failed(check): "\(check) failed"
            case .reading: "Reading"
            }
        }
        public let action: EnvironmentVersion.Action?
        /// What failed of its build can be run again.
        public var reruns = false
        /// Why its build was not run again when that was last asked.
        public var refusal: String?
    }

    /// The versions, newest first. `rerunProblems` says why a build could not be asked for again, by commit.
    public func versionRows(
        _ detail: EnvironmentDetail, of environment: InfrastructureEnvironment, rerunProblems: [String: String] = [:]
    ) -> [VersionRow] {
        let latest = latestOffer(environment, detail: detail)?.commit
        return detail.versions.map { version in
            // The one Deploy Latest is for has its button over the list.
            let offered = !environment.busy && environment.removal == nil && version.state != .live && version.commit != latest
            var row = VersionRow(
                commit: version.commit, hash: EnvironmentVersion.shortHash(version.commit), title: version.title, merged: day(version.committedAt),
                migrations: version.migrations, standing: standing(version, in: environment), action: offered ? version.action : nil
            )
            guard let build = version.build else { return row }
            row.url = build.url
            row.reruns = version.rerun
            switch version.status {
            case .building:
                row.since = build.startedAt.map { "for \(Overview.duration(Int(now.timeIntervalSince($0))))" }
                row.explanation = build.startedAt.map { "\(build.workflow ?? "Its build") started at \(moment($0))" }
            case .buildFailed, .buildCancelled:
                let ended = version.status == .buildFailed ? "\(build.checks.isEmpty ? Self.failedCheck(build) : Self.and(build.checks)) failed" : "\(build.workflow ?? "Its build") was cancelled"
                row.since = build.finishedAt.map(ago)
                row.explanation = build.finishedAt.map { "\(ended) at \(moment($0))" } ?? ended
                row.refusal = rerunProblems[version.commit] ?? build.refusal
            case .notPublished:
                row.since = build.finishedAt.map(ago)
                row.explanation = build.finishedAt.map { "\(build.workflow ?? "Its build") passed at \(moment($0)) and published no image" }
            default: break
            }
            return row
        }
    }

    private func standing(_ version: EnvironmentVersion, in environment: InfrastructureEnvironment) -> VersionRow.Standing {
        switch version.status {
        // As it last was: what a silent host serves now is not known.
        case .live: environment.hostSilent ? .quiet(lastReport(environment).map { "Live at \(moment($0))" } ?? "Live") : .state(.done, "Live")
        case .deploying: .state(.working, "Deploying")
        case .rollingBack: .state(.working, "Rolling back")
        case .deployFailed: .state(.problem, "Deploy failed")
        case .published: version.ran ? .quiet("Ran before") : .word("Ready")
        case .building: .state(.working, "Building")
        case .buildFailed:
            if let checks = version.build?.checks, checks.count > 1 {
                .state(.problem, "\(checks.count) checks failed")
            } else {
                .failed(version.build.map(Self.failedCheck) ?? "Build")
            }
        case .buildCancelled: .quiet("\(version.build?.workflow ?? "Build") cancelled")
        case .notPublished: .quiet(Self.noImage(of: version.unpublished) ?? "\(version.build?.workflow ?? "Build") published no image")
        case .neverBuilt: .quiet("No build")
        case .nothingToDeploy: .quiet("Nothing to deploy")
        case .reading: .reading
        case .unknown: .quiet("Not known")
        }
    }

    /// What failed first, as GitHub names it: the check, or the workflow when no check did.
    private static func failedCheck(_ build: EnvironmentVersion.Build) -> String { build.checks.first ?? build.workflow ?? "Build" }

    /// "just now", "2 h 5 min ago".
    private func ago(_ date: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        return seconds < 60 ? "just now" : "\(Overview.duration(seconds)) ago"
    }

    /// Of a version that ran here, the services switched on since that it never had an image of: "No image of admin".
    static func noImage(of services: [String]) -> String? {
        services.isEmpty ? nil : "No image of \(and(services))"
    }

    /// "Deploy Latest c749c2d…": the version it deploys is named, since a newer one may not be built.
    public static func deployLatestTitle(_ commit: String) -> String { "Deploy Latest \(EnvironmentVersion.shortHash(commit))…" }

    /// The newest version that can be deployed, and whether deploying it is the thing to do next: none while one runs,
    /// nor after it failed, when Try Again does it, nor before its versions (`detail`) are read. With saved changes to apply it is
    /// offered though it is live.
    public func latestOffer(_ environment: InfrastructureEnvironment, detail: EnvironmentDetail?) -> (commit: String, primary: Bool)? {
        guard detail != nil, let latest = environment.deployableCommit, !environment.busy, environment.removal == nil else { return nil }
        let failed = environment.status == "failed" && environment.failedMove == nil ? environment.deploy?.commit : nil
        guard failed != latest, environment.live?.commit != latest || environment.changesWaiting else { return nil }
        return (latest, failed == nil)
    }

    /// "Today", "Yesterday", "Dec 10", "Dec 10, 2025" in another year.
    public func day(_ date: Date?) -> String {
        guard let date else { return "" }
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return Self.formatted(date, sameYear ? "MMM d" : "MMM d, yyyy", calendar)
    }

    /// The time of `date`, with its day when it was not today: "14:02", "14:02 yesterday", "14:02 on Dec 15".
    func moment(_ date: Date) -> String {
        let time = Self.formatted(date, "HH:mm", calendar)
        return switch day(date) {
        case "Today": time
        case "Yesterday": "\(time) yesterday"
        case let day: "\(time) on \(day)"
        }
    }

    private static func formatted(_ date: Date, _ format: String, _ calendar: Calendar) -> String { formatter(format, calendar).string(from: date) }

    private static func formatter(_ format: String, _ calendar: Calendar) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = format
        return formatter
    }

    // MARK: The services

    public struct ServiceRow: Equatable, Identifiable {
        /// What it uses: the line of the day that ends at `lineEnd`, up to `top`, and the words beside it and over it.
        public struct Usage: Equatable {
            public let usage: ServiceUsage
            public let top: Double
            public let lineEnd: Date
            /// Whether the line is as wide as the time since the first reading, for a VM that lives less than the day.
            public var lineSinceFirst = false
            /// Nil while its host is silent.
            public let nowText: String?
            public let highestText: String
            public let peakHelp: String
            /// Each reading of the line, for the one under the pointer.
            public var readings: [Reading] = []

            public var line: [(x: Double, y: Double)] { usage.line(upTo: lineEnd, top: top, sinceFirst: lineSinceFirst) }

            /// The reading nearest to `x`, from 0 at the left of the line to 1 at its right.
            public func reading(at x: Double) -> Reading? { readings.min { abs($0.x - x) < abs($1.x - x) } }
        }

        /// A point of a line with its words: "14%" at "09:00".
        public struct Reading: Equatable {
            public let x: Double
            public let y: Double
            public let value: String
            public let time: String
        }


        public var id: String { name }
        public let name: String
        public let status: DesignTokens.Status
        public let health: String?
        public let cpu: Usage?
        public let memory: Usage?
        public let storage: String?
    }

    /// A light day on a fast host is still seen: the CPU lines go up to this share of the host at least.
    static let leastCPUTop: Double = 16
    /// The room over the highest value of a line.
    static let headroom: Double = 1.1

    /// The services of an environment that serves, as its page or the list of environments has them.
    public func serviceRows(_ services: [EnvironmentService], of environment: InfrastructureEnvironment) -> [ServiceRow] {
        guard environment.serves else { return [] }
        return services.map { service in
            let health = environment.hostSilent ? nil : service.health
            let status: DesignTokens.Status = switch health {
            case "healthy"?, "running"?: .done
            case "starting"?: .working
            case nil, "paused"?: .idle
            default: .problem
            }
            return ServiceRow(
                name: service.name, status: status, health: health, cpu: service.cpu.map { cpuUsage($0, silent: environment.hostSilent) },
                memory: service.memory.map { usage in
                    memoryUsage(usage, silent: environment.hostSilent) { MemoryText.used($0, of: service.memoryLimitMB) }
                },
                storage: service.storageMB.map { MemoryText.stored($0, of: service.storageLimitMB) }
            )
        }
    }

    private func cpuUsage(_ usage: ServiceUsage, silent: Bool) -> ServiceRow.Usage {
        row(usage, top: max(Self.leastCPUTop, usage.highest * Self.headroom), nowText: silent ? nil : usage.now.map(percent), words: percent)
    }

    private func memoryUsage(_ usage: ServiceUsage, silent: Bool, now: (Double) -> String) -> ServiceRow.Usage {
        row(usage, top: usage.highest * Self.headroom, nowText: silent ? nil : usage.now.map(now)) { MemoryText.limit(Int($0.rounded())) }
    }

    private func row(_ usage: ServiceUsage, top: Double, nowText: String?, words: (Double) -> String) -> ServiceRow.Usage {
        let formatter = Self.formatter("HH:mm", calendar)
        let readings = usage.points.compactMap { point in
            ServiceUsage(now: nil, highest: 0, points: [point]).line(upTo: now, top: top).first.map {
                ServiceRow.Reading(x: $0.x, y: $0.y, value: words(point.value), time: formatter.string(from: point.at))
            }
        }
        return ServiceRow.Usage(
            usage: usage, top: top, lineEnd: now, nowText: nowText, highestText: words(usage.highest), peakHelp: peak(usage, words(usage.highest)), readings: readings
        )
    }

    private func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    /// "Highest 14%, at 09:00".
    private func peak(_ usage: ServiceUsage, _ highest: String) -> String {
        "Highest \(highest)" + (usage.highestAt.map { ", at \(Self.formatted($0, "HH:mm", calendar))" } ?? "")
    }

    /// "postgres", "postgres and redis", "a, b and c".
    static func and(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
    }

    // MARK: The variables

    /// A secret a person sets.
    public struct SetVariableRow: Equatable, Identifiable {
        public var id: String { variable.name }
        public let variable: EnvironmentVariables.SetByPerson
        /// "api, worker".
        public let services: String
        /// The day it was set, nil when nobody has.
        public let set: String?
    }

    public func setVariableRows(_ detail: EnvironmentDetail) -> [SetVariableRow] {
        detail.variables.setByPerson.map { SetVariableRow(variable: $0, services: $0.services.joined(separator: ", "), set: $0.setAt.map(day)) }
    }

    /// One Symphony fills in.
    public struct GivenVariableRow: Equatable {
        public enum Value: Equatable {
            case shown(String), secret, none
        }

        public let name: String
        public let value: Value
        public let services: String
        /// "Address", "Manifest", or the data service's own name.
        public let from: String
    }

    public static func givenVariableRows(_ detail: EnvironmentDetail) -> [GivenVariableRow] {
        detail.variables.given.map { given in
            let from = switch given.from {
            case "address": "Address"
            case "manifest": "Manifest"
            default: given.from
            }
            return GivenVariableRow(
                name: given.name, value: given.secret ? .secret : given.value.map { .shown($0) } ?? .none, services: given.services.joined(separator: ", "), from: from
            )
        }
    }
}

/// The parts of an environment's page.
public enum EnvironmentTab: String, CaseIterable, Equatable {
    case releases, variables, metrics

    public var title: String {
        switch self {
        case .releases: "Releases"
        case .variables: "Variables"
        case .metrics: "Metrics"
        }
    }

    /// While the environment is read for the first time.
    public var readingTitle: String { "Reading the \(title.lowercased())…" }

    public var symbol: String {
        switch self {
        case .releases: "shippingbox"
        case .variables: "key"
        case .metrics: "chart.line.uptrend.xyaxis"
        }
    }

    /// Where an environment opens: on its variables while one is missing and nothing runs or stopped on it.
    static func first(of environment: InfrastructureEnvironment) -> EnvironmentTab {
        let quiet = !environment.busy && environment.status != "failed" && environment.removal == nil
        return quiet && !environment.missingVariables.isEmpty ? .variables : .releases
    }
}
