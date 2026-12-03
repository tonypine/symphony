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
}
