import XCTest

/// Every design-system component takes its name (`componentName`, `.named(_:)` to give another, `NamedComponent`) and
/// sets it as its accessibility identifier without changing its accessibility structure, so a UI adapter finds each one
/// by its test id and the elements end-to-end tests and QA already query stay as they are:
/// - a component that is already one element takes the name on that element: `componentElement(named:)`, or, when QA
///   names the element per instance (`queue-row-TP-1`), `qaName(componentName)` with that name as its default;
/// - only a layout of several elements becomes a group for it: `componentGroup(named:)`.
/// A component with no element of its own takes no name, and is listed below with the reason.
///
/// The guard reads the components' sources (a hosted SwiftUI view builds no accessibility tree in `swift test`, so
/// the tree itself is the end-to-end tests'): a component that sets no name, or groups a view that is already an element,
/// or names a plain stack as one element, is listed by name.
final class DesignSystemIdentifierTests: XCTestCase {
    /// The components with no element of their own to name.
    static let unnamed: [String: String] = [
        "HairlineDivider": "hidden from accessibility",
        "QueueElbow": "hidden from accessibility",
        "QueueEpicChevron": "hidden from accessibility",
        "SwitchFace": "hidden from accessibility; the switch around it is the element",
        "BarGlass": "a background with no element",
        "WindowBarPage": "a layout of the window bar over the page, which name themselves",
        "PageContainer": "the page's padding around a page, which names itself",
        "ListCardFace": "the face drawn inside ListCard's button, which is the element",
        "MenuControlFace": "the face drawn inside a menu control's button, which is the element",
        "SegmentedFace": "the face drawn inside SegmentedControl, which is the element",
        "ReorderHandleFace": "the face drawn inside a reorder handle, which is the element",
        "TextArea": "a hidden sizing text with the editor drawn over it, which is the element",
        "DirectorToggle": "its element is the SettingsRow it draws, named by the row",
        "ConversationFact": "a switch over components that name themselves",
        "FoldBody": "its element is its caller's content",
        "SettingsLine": "its element is its caller's content",
        "SlotCard": "its element is named by its slot (SlotDropTarget.cardIdentifier)",
        "SlotStripLine": "its element is named by its slot (SlotDropTarget.lineIdentifier)",
    ]

    func testEveryDesignSystemComponentSetsItsNameAsItsIdentifier() throws {
        let components = try Self.components()
        XCTAssertGreaterThan(components.count, 50, "the guard read too few components")
        let unnamed = components.filter { Self.unnamed[$0.name] == nil && Self.naming($0) == nil }.map { "\($0.file): \($0.name)" }
        XCTAssertEqual(unnamed, [], "these DesignSystem components set no accessibility identifier from their componentName")
        let stale = Set(Self.unnamed.keys).subtracting(components.map(\.name))
        XCTAssertEqual(stale, [], "listed as unnamed, but no such component")
        let namedAnyway = components.filter { Self.unnamed[$0.name] != nil && Self.naming($0) != nil }.map(\.name)
        XCTAssertEqual(namedAnyway, [], "listed as unnamed, but they set a name")
    }

    func testNoComponentChangesTheAccessibilityStructureItIsNamedOn() throws {
        let misnamed = try Self.components().compactMap { component -> String? in
            guard let naming = Self.naming(component), let problem = Self.structureProblem(component, naming) else { return nil }
            return "\(component.file): \(component.name) \(problem)"
        }
        XCTAssertEqual(misnamed, [])
    }

    /// The elements end-to-end tests and QA query keep their identifiers, and the switch stays one toggle element.
    func testTheRowsAndTheSwitchKeepTheirElements() throws {
        let components = Dictionary(try Self.components().map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for (name, identifier) in [
            ("QueueRow", "self.componentName = Self.accessibilityIdentifier(row.identifier)"),
            ("DoneRow", "self.componentName = Self.accessibilityIdentifier(row.identifier)"),
            ("SettingsRow", "self.componentName = QAElementNames.settingsRow(label)"),
        ] {
            let component = try XCTUnwrap(components[name])
            XCTAssertEqual(Self.naming(component), .qaName, name)
            XCTAssertTrue(component.body.contains(identifier), "\(name)'s name is its element's QA name by default")
            XCTAssertEqual(component.body.components(separatedBy: ".qaName(").count - 1, 1, "\(name)'s element has one name")
        }
        let toggle = try XCTUnwrap(components["DirectorSwitch"])
        XCTAssertEqual(Self.naming(toggle), .element)
        XCTAssertTrue(Self.outermost(toggle).contains { $0.hasPrefix(".accessibilityAddTraits(.isToggle)") })
    }

    func testAComponentWithoutItsIdentifierOrWithTheWrongOneIsListed() {
        let source = """
        public struct Badge: View {
            public var componentName = "badge"
            public var body: some View { Text("1") }
        }
        public struct Pill: View {
            public var componentName = "pill"
            public var body: some View { componentBody.componentGroup(named: componentName) }
            @ViewBuilder private var componentBody: some View {
                HStack {
                    Text("2")
                    Text("3")
                }
                .padding()
            }
        }
        extension Pill: NamedComponent {}
        public struct Chip: View {
            public var componentName = "chip"
            public var body: some View { componentBody.componentGroup(named: componentName) }
            @ViewBuilder private var componentBody: some View {
                HStack { Text("4") }
                    .accessibilityElement(children: .combine)
            }
        }
        extension Chip: NamedComponent {}
        public struct Bar: View {
            public var componentName = "bar"
            public var body: some View { componentBody.componentElement(named: componentName) }
            @ViewBuilder private var componentBody: some View {
                VStack { Text("5") }
            }
        }
        extension Bar: NamedComponent {}
        """
        let components = Self.components(in: source, file: "Badge.swift")
        XCTAssertEqual(components.map(\.name), ["Badge", "Pill", "Chip", "Bar"])
        XCTAssertEqual(components.map(Self.naming), [nil, .group, .group, .element])
        XCTAssertEqual(components.map { component in Self.naming(component).flatMap { Self.structureProblem(component, $0) } }, [
            nil, nil, "groups a view that is already an element", "names a plain stack as one element",
        ])
    }

    // MARK: - Reading the sources

    struct Component {
        let file: String
        let name: String
        let body: String
        /// The whole file, where the component's `NamedComponent` conformance is.
        let source: String
    }

    enum Naming: Equatable {
        case group, element, qaName
    }

    /// How the component sets its name as its identifier, nil when it does not.
    static func naming(_ component: Component) -> Naming? {
        guard component.body.contains("public var componentName"),
              component.source.contains("extension \(component.name): NamedComponent {}") else { return nil }
        if component.body.contains("var body: some View { componentBody.componentGroup(named: componentName) }") { return .group }
        if component.body.contains("var body: some View { componentBody.componentElement(named: componentName) }") { return .element }
        if component.body.contains(".qaName(componentName)") { return .qaName }
        return nil
    }

    /// Why naming the component this way changes its accessibility structure, nil when it does not.
    static func structureProblem(_ component: Component, _ naming: Naming) -> String? {
        let modifiers = outermost(component)
        let isElement = modifiers.contains { $0.hasPrefix(".accessibilityElement(") || $0.hasPrefix(".qaName(") }
            || modifiers.contains(".accessibilityHidden(true)")
        let root = rootLine(component)
        switch naming {
        case .group where isElement || root.hasPrefix("Button("):
            return "groups a view that is already an element"
        case .element where !isElement && ["VStack", "HStack", "ZStack"].contains { root.hasPrefix($0) }:
            return "names a plain stack as one element"
        default:
            return nil
        }
    }

    /// The lines of the component's drawn view (its `componentBody`, or its `body`).
    static func viewLines(_ component: Component) -> [String] {
        let lines = component.body.components(separatedBy: "\n")
        let opening = lines.firstIndex { $0.contains("private var componentBody: some View {") }
            ?? lines.firstIndex { $0.contains("var body: some View {") } ?? 0
        let indent = lines[opening].prefix { $0 == " " }.count
        let closing = lines[(opening + 1)...].firstIndex { $0.prefix { $0 == " " }.count == indent && $0.trimmed == "}" }
            ?? lines.count
        return Array(lines[(opening + 1)..<closing])
    }

    /// The modifiers on the outermost view: after its closing brace at its own indent (`VStack { … }` then `.padding()`),
    /// or chained one indent in (`Text("a")` then `    .padding()`).
    static func outermost(_ component: Component) -> [String] {
        let lines = viewLines(component)
        guard let root = rootIndex(lines) else { return [] }
        let indent = lines[root].prefix { $0 == " " }.count
        let modifierIndent = lines[root].hasSuffix("{") ? indent : indent + 4
        return lines[(root + 1)...]
            .filter { $0.trimmed.hasPrefix(".") && $0.prefix { $0 == " " }.count == modifierIndent }
            .map(\.trimmed)
    }

    /// The first line of the outermost view, past its `let`s.
    static func rootLine(_ component: Component) -> String {
        let lines = viewLines(component)
        guard let root = rootIndex(lines) else { return "" }
        let line = lines[root].trimmed
        return line.hasPrefix("return ") ? String(line.dropFirst("return ".count)) : line
    }

    static func rootIndex(_ lines: [String]) -> Int? {
        lines.firstIndex {
            let line = $0.trimmed
            return !line.isEmpty && !line.hasPrefix("let ") && !line.hasPrefix("//") && !line.hasPrefix(".") && !line.hasPrefix(")")
        }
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

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespaces) }
}
