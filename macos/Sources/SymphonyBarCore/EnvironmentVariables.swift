import Foundation

// The variables an environment's services are given, as its page answers them (`EnvironmentDetail`): the secrets a
// person sets, and those Symphony fills in. A secret's value is written and never read back.

public struct EnvironmentVariables: Equatable {
    /// A secret a person sets, once for the environment.
    public struct SetByPerson: Equatable, Identifiable {
        public var id: String { name }
        public var name: String
        /// The services that read it.
        public var services: [String]
        /// The fewest characters it can have.
        public var minLength: Int
        /// When it was last set, nil when nobody has.
        public var setAt: Date?
        /// The services that serve now and read it: setting it starts them again.
        public var restarts: [String]
        /// They are being started again with it.
        public var restarting: Bool

        public init(name: String, services: [String], minLength: Int = 1, setAt: Date? = nil, restarts: [String] = [], restarting: Bool = false) {
            self.name = name
            self.services = services
            self.minLength = minLength
            self.setAt = setAt
            self.restarts = restarts
            self.restarting = restarting
        }
    }

    /// One Symphony fills in: a secret's value is not told, and one of an address is nil while the web app has none.
    public struct Given: Equatable {
        public var name: String
        public var services: [String]
        public var value: String?
        public var secret: Bool
        /// `address`, `manifest`, or the data service it is of.
        public var from: String

        public init(name: String, services: [String], value: String? = nil, secret: Bool = false, from: String) {
            self.name = name
            self.services = services
            self.value = value
            self.secret = secret
            self.from = from
        }
    }

    public var setByPerson: [SetByPerson]
    public var given: [Given]

    public init(setByPerson: [SetByPerson] = [], given: [Given] = []) {
        self.setByPerson = setByPerson
        self.given = given
    }

    struct Payload: Decodable {
        struct SetByPerson: Decodable {
            let name: String
            let services: [String]?
            let minLength: Int?
            let setAt: String?
            let restarts: [String]?
            let restarting: Bool?
        }

        struct Given: Decodable {
            let name: String
            let services: [String]?
            let value: String?
            let secret: Bool?
            let from: String?
        }

        let setByPerson: [SetByPerson]?
        let given: [Given]?

        var variables: EnvironmentVariables {
            EnvironmentVariables(
                setByPerson: (setByPerson ?? []).map {
                    .init(
                        name: $0.name, services: $0.services ?? [], minLength: $0.minLength ?? 1, setAt: $0.setAt.flatMap(SymphonyState.parseDate),
                        restarts: $0.restarts ?? [], restarting: $0.restarting ?? false
                    )
                },
                given: (given ?? []).map { .init(name: $0.name, services: $0.services ?? [], value: $0.value, secret: $0.secret ?? false, from: $0.from ?? "") }
            )
        }
    }
}

/// A value being typed or generated for a variable.
public struct EnvironmentVariableDraft: Equatable {
    public private(set) var value = ""
    /// It was generated and copied, and is shown as it is.
    public private(set) var generated = false
    public var saving = false
    /// Why Symphony did not take it.
    public var problem: String?

    public init(value: String = "", generated: Bool = false, saving: Bool = false, problem: String? = nil) {
        self.value = value
        self.generated = generated
        self.saving = saving
        self.problem = problem
    }

    public mutating func write(_ value: String) {
        guard value != self.value else { return }
        self = EnvironmentVariableDraft(value: value)
    }

    /// What is saved: a pasted value often ends with a line break.
    public var saved: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Why it can't be saved yet; nil when it can.
    public func offReason(minLength: Int) -> String? {
        if saving { return "Saving…" }
        guard saved.count < max(1, minLength) else { return nil }
        return minLength > 1 ? "At least \(minLength) characters" : "No value"
    }

    /// The characters of a generated value: letters and digits, which every file, shell and form takes as they are.
    static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
    /// 32 of them are 190 bits.
    static let generatedLength = 32

    /// A random value of at least `minLength` characters, from the system's secure generator.
    public static func generate(minLength: Int) -> EnvironmentVariableDraft {
        var system = SystemRandomNumberGenerator()
        let value = (0..<max(generatedLength, minLength)).map { _ in alphabet.randomElement(using: &system)! }
        return EnvironmentVariableDraft(value: String(value), generated: true)
    }
}

/// The sheet that gives a variable that is set another value.
public struct EnvironmentVariableSheet: Equatable, Identifiable {
    public var id: String { "\(environmentID)/\(name)" }
    public let environmentID: String
    public let name: String
    public let minLength: Int
    /// The services that start again with it.
    public let restarts: [String]
    public var draft = EnvironmentVariableDraft()

    public init(environmentID: String, variable: EnvironmentVariables.SetByPerson, draft: EnvironmentVariableDraft = EnvironmentVariableDraft()) {
        self.environmentID = environmentID
        name = variable.name
        minLength = variable.minLength
        restarts = variable.restarts
        self.draft = draft
    }

    public var title: String { "Replace \(name)" }

    /// "Save and Restart api"; "Save" when nothing that serves reads it.
    public var confirmTitle: String { restarts.isEmpty ? "Save" : "Save and Restart \(RepoInfrastructure.and(restarts))" }
}
