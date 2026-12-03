import AppKit
import SwiftUI
import XCTest
@testable import SymphonyBarCore
@testable import SymphonyBarUI

/// The Repos page's Infrastructure section (SY-9), drawn: the live state's Services row keeps each service whole on
/// one line, from the laptop's narrow content to the desktop's wide one (QA found Work/er and Postgr/es broken).
@MainActor
final class RepoInfrastructureViewTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app", isDirectory: true)

    private static func data(_ name: String) throws -> Data {
        let own = fixtures.appendingPathComponent("repos-infrastructure/api/v1/infrastructure/\(name).json")
        let base = fixtures.appendingPathComponent("_base/api/v1/infrastructure/\(name).json")
        return try Data(contentsOf: FileManager.default.fileExists(atPath: own.path) ? own : base)
    }

    /// mayor-profile's production services, as the fixture QA walks reports them.
    private func health() throws -> [RepoInfrastructure.ServiceHealth] {
        let section = RepoInfrastructure(
            providers: try XCTUnwrap(InfrastructureProviders.decode(Self.data("providers"))),
            hosts: try XCTUnwrap(InfrastructureHosts.decode(Self.data("hosts"))),
            environments: try XCTUnwrap(InfrastructureEnvironments.decode(Self.data("environments"))),
            now: ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")!
        )
        let featured = try XCTUnwrap(section.featured("mayor-profile"))
        let health = section.health(featured)
        XCTAssertEqual(health.count, InfrastructureCatalogue.allCases.count)
        return health
    }

    private func fittingSize(_ view: some View) -> CGSize {
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    func testEachServiceChipIsWholeOnOneLine() throws {
        let height = DesignTokens.RepoInfrastructure.serviceHeight
        for service in try health() {
            let named = fittingSize(InfrastructureServiceChip(service: service))
            let bare = fittingSize(InfrastructureServiceChip(service: service, named: false))
            XCTAssertEqual(Double(named.height), height, accuracy: 0.5, service.service.title)
            XCTAssertEqual(Double(bare.height), height, accuracy: 0.5, service.service.title)
            XCTAssertGreaterThan(named.width, bare.width, "\(service.service.title) draws its name")
        }
    }

    /// From a laptop's narrow content (the 1440 pt window beside the sidebar and the repositories) to a desktop's
    /// wide one, the Services row is one line of whole chips, never wider than the width it gets.
    func testTheServicesRowStaysOneLineAtTheLaptopAndDesktopWidths() throws {
        let health = try health()
        let rowTokens = DesignTokens.SettingsRow.self
        let oneLine = DesignTokens.RepoInfrastructure.serviceHeight + 2 * rowTokens.verticalPadding
        let named = fittingSize(HStack(spacing: DesignTokens.RepoInfrastructure.servicesGap) {
            ForEach(health) { InfrastructureServiceChip(service: $0) }
        }).width
        for width in stride(from: 360.0, through: 1200.0, by: 40.0) {
            let row = SettingsRow("Services", labelMinWidth: DesignTokens.RepoInfrastructure.servicesLabelWidth) {
                InfrastructureServicesLine(health: health)
            }
            let size = fittingSize(row.frame(width: width))
            XCTAssertLessThanOrEqual(Double(size.height), oneLine + 1, "one line at \(width) pt")
            XCTAssertLessThanOrEqual(Double(size.width), width + 0.5, "no wider than \(width) pt")
            let line = fittingSize(InfrastructureServicesLine(health: health).frame(width: width))
            XCTAssertEqual(Double(line.height), DesignTokens.RepoInfrastructure.serviceHeight, accuracy: 0.5, "whole chips at \(width) pt")
        }
        XCTAssertLessThan(Double(named), 600, "the names fit the laptop's content")
    }

    /// The Situation line after a Save (c13): who saved it and when are drawn whole, from a laptop's narrow content
    /// to a desktop's wide one; where the line is too narrow for the buttons beside it, they go under it.
    func testTheHeadLineAfterSaveKeepsWhoSavedItAndWhenAtTheLaptopAndDesktopWidths() {
        let saved = RepoInfrastructure.Situation(
            status: .you, word: "Revision 1 saved", cause: "production on br-se1-a · not applied yet", age: "by admin · 0 s ago",
            live: false
        )
        let whole = fittingSize(InfrastructureSituationLine(situation: saved).fixedSize())
        XCTAssertLessThan(Double(whole.width), 520, "the whole line fits the laptop's content")
        let control = DesignTokens.ReposPage.rowControl.height
        for width in stride(from: 360.0, through: 1200.0, by: 40.0) {
            let head = InfrastructureHeadLine(situation: saved, editable: nil, actions: .none)
            let size = fittingSize(head.frame(width: width))
            XCTAssertLessThanOrEqual(Double(size.width), width + 0.5, "no wider than \(width) pt")
            XCTAssertLessThanOrEqual(Double(size.height), 2 * control + DesignTokens.Space.s3 + 1, "at most two lines at \(width) pt")
            if width >= 520 {
                let line = fittingSize(InfrastructureSituationLine(situation: saved).frame(width: width))
                XCTAssertEqual(Double(line.height), Double(whole.height), accuracy: 0.5, "one line at \(width) pt")
            }
        }
        // Too narrow for all of it, the place is cut short and who and when stay whole.
        let narrow = fittingSize(InfrastructureSituationLine(situation: saved).frame(width: 300))
        XCTAssertEqual(Double(narrow.height), Double(whole.height), accuracy: 0.5)
        XCTAssertGreaterThan(Double(whole.width), 300 + 1)
    }

    /// An environment's line keeps its host, its revision and its state whole at a laptop's content width (QA saw
    /// windows-vm · o… and staging….com.br).
    func testAnEnvironmentLineKeepsItsCellsWholeAtTheLaptopWidth() {
        let row = RepoInfrastructure.EnvironmentRow(
            id: "env_staging", name: "staging", status: .done, live: true, domain: "staging.mayor.com.br", host: "windows-vm · owned",
            revision: "r2", state: "Live · 4 h ago", tryAgain: false
        )
        let ideal = fittingSize(InfrastructureEnvironmentLine(row: row).fixedSize())
        XCTAssertLessThan(Double(ideal.width), 520, "the whole line fits the laptop's content")
        for width in stride(from: 520.0, through: 1200.0, by: 40.0) {
            let size = fittingSize(InfrastructureEnvironmentLine(row: row).frame(width: width))
            XCTAssertEqual(Double(size.height), Double(ideal.height), accuracy: 0.5, "one line at \(width) pt")
            XCTAssertLessThanOrEqual(Double(size.width), width + 0.5, "no wider than \(width) pt")
        }
    }
}
