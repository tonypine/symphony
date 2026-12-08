import XCTest

/// Every design-system component takes its name (`componentName`, its kind by default, `.named(_:)` to give another,
/// `NamedComponent`) and sets it as its accessibility identifier (`componentIdentifier(componentName)`), so a UI
/// adapter finds each one by its test id in the accessibility tree. The guard reads the components' sources: a public
/// view in `SymphonyBarUI/DesignSystem/` that does not is listed by name.
final class DesignSystemIdentifierTests: XCTestCase {
    func testEveryDesignSystemComponentSetsItsNameAsItsIdentifier() throws {
        let components = try Self.components()
        XCTAssertGreaterThan(components.count, 50, "the guard read too few components")
        let unnamed = components.filter { !Self.setsItsIdentifier($0) }.map { "\($0.file): \($0.name)" }
        XCTAssertEqual(unnamed, [], "these DesignSystem components set no accessibility identifier from their componentName")
    }

    func testAComponentWithoutItsIdentifierIsListed() {
        let source = """
        public struct Badge: View {
            public var componentName = "badge"
            public var body: some View { Text("1") }
        }
        public struct Pill: View {
            public var componentName = "pill"
            public var body: some View { pillBody.componentIdentifier(componentName) }
            @ViewBuilder private var pillBody: some View { Text("2") }
        }
        extension Pill: NamedComponent {}
        """
        let components = Self.components(in: source, file: "Badge.swift")
        XCTAssertEqual(components.map(\.name), ["Badge", "Pill"])
        XCTAssertEqual(components.map(Self.setsItsIdentifier), [false, true])
    }

    // MARK: - Reading the sources

    struct Component {
        let file: String
        let name: String
        let body: String
        /// The whole file, where the component's `NamedComponent` conformance is.
        let source: String
    }

    static func setsItsIdentifier(_ component: Component) -> Bool {
        component.body.contains("var componentName") && component.body.contains(".componentIdentifier(componentName)")
            && component.source.contains("extension \(component.name): NamedComponent {}")
    }

    static func components() throws -> [Component] {
        let folder = macos.appendingPathComponent("Sources/SymphonyBarUI/DesignSystem")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }.sorted()
        return try files.flatMap { file in
            components(in: try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8), file: file)
        }
    }

    /// Each `public struct <Name>…: View {` at the top level, with its text up to its closing brace.
    static func components(in source: String, file: String) -> [Component] {
        let lines = source.components(separatedBy: "\n")
        var found: [Component] = []
        for (index, line) in lines.enumerated() where line.hasPrefix("public struct ") && line.hasSuffix(": View {") {
            let declared = line.dropFirst("public struct ".count)
            let name = String(declared.prefix { $0.isLetter || $0.isNumber })
            var depth = 0
            var body: [String] = []
            for next in lines[index...] {
                body.append(next)
                depth += next.filter { $0 == "{" }.count - next.filter { $0 == "}" }.count
                if depth == 0 { break }
            }
            found.append(Component(file: file, name: name, body: body.joined(separator: "\n"), source: source))
        }
        return found
    }

    static var macos: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}
