import AppKit
import SwiftUI
import SymphonyBarCore
import XCTest
@testable import SymphonyBarUI

/// MA-7's run 14 as the ticket page draws it, from `Tests/Fixtures/run-blocks`: a long run (37 steps, three passes of
/// the step list after two refused pushes) and the same run working again after its question was answered. With
/// `RUN_BLOCK_SNAPSHOTS` naming a folder, each is kept there as a PNG beside a panel standing for the page's right
/// column, for the record of a change to how a run reads; without it, nothing is written.
@MainActor
final class RunBlockSnapshotTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/run-blocks")

    private func run(_ events: String, issue: String? = nil, reference: String) throws -> RunGroupModel {
        let history = try XCTUnwrap(TicketEventsPayload.decode(Data(contentsOf: Self.fixtures.appendingPathComponent(events))))
        let runNow = try issue.map { try XCTUnwrap(RunNow.decode(issue: Data(contentsOf: Self.fixtures.appendingPathComponent($0)))) }
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: reference))
        return try XCTUnwrap(RunGroupModel.groups(history, runNow: runNow, reference: date).last)
    }

    /// The run in a 640 pt timeline column, unfolded, beside a 220 pt panel, as the ticket page lays them out.
    private func page(_ run: RunGroupModel) -> some View {
        HStack(alignment: .top, spacing: 0) {
            RunGroup(run: run, transcripts: StepTranscripts(get: { _ in .unreachable }), unfolded: true, unfoldedSteps: ["code", "code#2"])
                .frame(width: 640, alignment: .topLeading)
            Rectangle()
                .fill(Color.gray.opacity(0.18))
                .frame(width: 220)
                .overlay(alignment: .topLeading) { Text("Decisions").font(.headline).padding(12) }
        }
        .padding(12)
        .background(Color.white)
        .environment(\.colorScheme, .light)
        .transaction { $0.disablesAnimations = true }
    }

    private func write(_ view: some View, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["RUN_BLOCK_SNAPSHOTS"] else { throw XCTSkip("RUN_BLOCK_SNAPSHOTS names no folder") }
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    func testTheLongRun() throws {
        try write(page(run("long.json", reference: "2026-12-09T21:50:00Z")), "long")
    }

    func testTheRunWorkingAgainAfterItsQuestion() throws {
        try write(page(run("resumed.json", issue: "resumed-issue.json", reference: "2026-12-09T21:44:47Z")), "resumed")
    }

    func testTheRunWorkingAgainAsTheBootsFalseEndShowedIt() throws {
        try write(page(run("resumed-before.json", reference: "2026-12-09T21:44:47Z")), "resumed-false-end")
    }
}
