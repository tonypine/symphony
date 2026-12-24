import Foundation

/// What runs on Symphony's VMs and what waits for them, as `GET /api/v1/infrastructure/runs` answers (the engine's
/// `SymphonyElixir.Infrastructure.RunRecords`): the Runs tab of the Infrastructure page.
public struct InfrastructureRuns: Equatable {
    public static let path = "api/v1/infrastructure/runs"

    /// One step of a run: its time so far (nil before it started), its usual time, and where it is.
    public struct Step: Equatable, Decodable {
        public enum State: String, Decodable { case done, now, next }

        public let title: String
        public let seconds: Int?
        public let usualSeconds: Int?
        public let state: State
        public let slow: Bool

        public init(title: String, seconds: Int?, usualSeconds: Int?, state: State, slow: Bool = false) {
            self.title = title
            self.seconds = seconds
            self.usualSeconds = usualSeconds
            self.state = state
            self.slow = slow
        }
    }

    /// A process Symphony runs on a VM: a ticket's run, a pull request's, or a GitHub job.
    public struct Run: Equatable, Identifiable, Decodable {
        public let id: String
        /// `symphony` or `github`.
        public let by: String
        public let name: String
        public let what: String
        public let title: String?
        public let repository: String?
        public let hostId: String
        public let vm: String?
        public let step: String
        public let stepSeconds: Int
        public let usualSeconds: Int?
        public let slow: Bool
        public let totalSeconds: Int
        public let steps: [Step]
        public let issueId: String?
        public let url: String?
        /// A GitHub job a Mac runs in the job VM of its repository (`vm`, its name in tart): no agent of Symphony's is in it,
        /// so it has no Shell or Watch. Nil from a Symphony older than job VMs.
        public let jobVm: Bool?
        /// The system of the VM it is in (`HostSystem`); nil while the engine does not know it.
        public let system: String?

        public init(
            id: String, by: String, name: String, what: String, title: String?, repository: String?, hostId: String, vm: String?,
            step: String, stepSeconds: Int, usualSeconds: Int?, slow: Bool, totalSeconds: Int, steps: [Step], issueId: String? = nil,
            url: String? = nil, jobVm: Bool? = nil, system: String? = nil
        ) {
            self.id = id
            self.by = by
            self.name = name
            self.what = what
            self.title = title
            self.repository = repository
            self.hostId = hostId
            self.vm = vm
            self.step = step
            self.stepSeconds = stepSeconds
            self.usualSeconds = usualSeconds
            self.slow = slow
            self.totalSeconds = totalSeconds
            self.steps = steps
            self.issueId = issueId
            self.url = url
            self.jobVm = jobVm
            self.system = system
        }

        /// It runs where a Shell opens: on a VM with Symphony's agent in it.
        public var hasShell: Bool { jobVm != true }

        /// It shows a screen to watch: a QA pass's.
        public var isWatchable: Bool { what == "QA" && hasShell }

        public var isGitHub: Bool { by == InfrastructureRuns.Filter.github.rawValue }
    }

    /// A ticket or a GitHub job waiting for a VM: why, behind whom, for how long.
    public struct Waiting: Equatable, Identifiable, Decodable {
        public let id: String
        public let by: String
        public let name: String
        public let what: String
        public let title: String?
        public let why: String
        public let behind: String?
        public let waitingSeconds: Int

        public init(id: String, by: String, name: String, what: String, title: String?, why: String, behind: String?, waitingSeconds: Int) {
            self.id = id
            self.by = by
            self.name = name
            self.what = what
            self.title = title
            self.why = why
            self.behind = behind
            self.waitingSeconds = waitingSeconds
        }
    }

    /// Which runs the tab shows: every one, Symphony's, or GitHub's.
    public enum Filter: String, CaseIterable {
        case all, symphony, github

        public var title: String {
            switch self {
            case .all: "All"
            case .symphony: "Symphony"
            case .github: "GitHub"
            }
        }
    }

    public let running: [Run]
    public let waiting: [Waiting]

    public init(running: [Run], waiting: [Waiting]) {
        self.running = running
        self.waiting = waiting
    }

    private struct Payload: Decodable {
        let running: [Run]
        let waiting: [Waiting]
    }

    /// The runs in a payload, nil when it isn't one.
    public static func decode(_ data: Data) -> InfrastructureRuns? {
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data) else { return nil }
        return InfrastructureRuns(running: payload.running, waiting: payload.waiting)
    }

    /// What `filter` keeps of the runs and of the waiting list.
    public func filtered(_ filter: Filter) -> InfrastructureRuns {
        guard filter != .all else { return self }
        return InfrastructureRuns(running: running.filter { $0.by == filter.rawValue }, waiting: waiting.filter { $0.by == filter.rawValue })
    }

    /// A time as the tab shows it, `m:ss`, or `h:mm:ss` past an hour.
    public static func clock(_ seconds: Int) -> String {
        let seconds = max(seconds, 0)
        let hours = seconds / 3600, minutes = seconds / 60 % 60, rest = seconds % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    // MARK: Words

    public static let tabTitle = "Runs"
    public static let machinesTabTitle = "Machines"
    public static let runningTitle = "Running"
    public static let waitingTitle = "Waiting"
    public static let vmsTitle = "VMs"
    public static let stepsTitle = "Steps"
    public static let runColumn = "Run"
    public static let forColumn = "For"
    public static let stepColumn = "Step"
    public static let vmColumn = "VM"
    public static let onItColumn = "On it"
    public static let usuallyColumn = "Usually"
    public static let totalColumn = "Total"
    public static let waitsForColumn = "Waits for"
    public static let behindColumn = "Behind"
    public static let waitingColumn = "Waiting"
    public static let nameColumn = "Name"
    public static let symphonyRunsColumn = "Symphony runs"
    public static let githubJobsColumn = "GitHub jobs"
    public static let stateColumn = "State"
    public static let backTitle = "Runs"
    public static let watchTitle = "Watch"
    public static let shellTitle = "Shell"
    public static let openTicketTitle = "Open Ticket"
    public static let openOnGitHubTitle = "Open on GitHub"
    public static let slowWord = "Slow"
    public static let workingWord = "Working"
    public static let repositoryLabel = "Repository"
    public static let nothingRuns = "Nothing runs on the VMs."

    /// "usually 1:15", or nothing when it has no usual time yet.
    public static func usually(_ seconds: Int?) -> String { seconds.map { "usually \(clock($0))" } ?? "" }

    /// The run's title in its page's head: "SY-12 QA".
    public static func heading(_ run: Run) -> String { "\(run.name) \(run.what)" }
}
