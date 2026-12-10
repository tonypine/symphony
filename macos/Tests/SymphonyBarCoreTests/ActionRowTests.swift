@testable import SymphonyBarCore
import XCTest

/// A tool call as its one-line row: Symphony's tools in their own look, the agent's from their phrase, a failure as
/// the same line with why, and the raw answer only where a person may unfold it.
final class ActionRowTests: XCTestCase {
    private func call(_ tool: String, phrase: String? = nil, icon: String? = nil, symphony: Bool = false) -> TranscriptLine {
        TranscriptLine(kind: .tool, text: tool + ": x", tool: tool, phrase: phrase, icon: icon, symphony: symphony)
    }

    func testTheLinesFieldsDecode() throws {
        let data = Data(#"""
        {"kind":"tool","text":"mcp__symphony__run_tests: {}","tool":"mcp__symphony__run_tests","phrase":"Ran the tests","icon":"testtube.2","symphony":true}
        {"kind":"result","text":"{}","summary":"3 passed, 1 failed","details":["test x"]}
        {"kind":"result","text":"Exit code 1","failed":true,"reason":"Exited with code 1."}
        {"kind":"tool","text":"Bash: ls"}
        """#.utf8)
        let lines = TranscriptLine.lines(data)
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0].phrase, "Ran the tests")
        XCTAssertEqual(lines[0].icon, "testtube.2")
        XCTAssertTrue(lines[0].symphony)
        XCTAssertEqual(lines[1].summary, "3 passed, 1 failed")
        XCTAssertEqual(lines[1].details, ["test x"])
        XCTAssertEqual(lines[2].reason, "Exited with code 1.")
        XCTAssertFalse(lines[3].symphony)
        XCTAssertNil(lines[3].phrase)
        XCTAssertEqual(lines[3].details, [])
    }

    func testASymphonyToolReadsAsSymphonyAndNeverShowsItsRawAnswer() {
        let passed = RunAction(
            call: call("mcp__symphony__run_tests", phrase: "Ran the tests", icon: "testtube.2", symphony: true),
            result: TranscriptLine(kind: .result, text: #"{"passed":3,"failed":1}"#, summary: "3 passed, 1 failed", details: ["test x"])
        ).row
        XCTAssertEqual(passed, ActionRow(actor: .symphony, icon: "testtube.2", phrase: "Ran the tests", outcome: "3 passed, 1 failed", detail: "test x"))
        XCTAssertEqual(passed.text, "Ran the tests · 3 passed, 1 failed")

        let failed = RunAction(
            call: call("mcp__symphony__github_get_pull_request", phrase: "Read the pull request", icon: "arrow.triangle.pull", symphony: true),
            result: TranscriptLine(kind: .result, text: #"{"error":{"code":"{:gh_failed, …}"}}"#, failed: true, reason: "A GitHub command failed.")
        ).row
        XCTAssertTrue(failed.failed)
        XCTAssertEqual(failed.detail, "", "a Symphony tool's raw error never shows")
        XCTAssertEqual(failed.text, "Read the pull request · A GitHub command failed")
    }

    func testAnAgentToolReadsFromItsPhraseAndUnfoldsWhatCameBack() {
        let row = RunAction(
            call: call("Bash", phrase: "Check the runtimes"),
            result: TranscriptLine(kind: .result, text: "Exit code 1\nmix not found", failed: true, reason: "Exited with code 1.")
        ).row
        XCTAssertEqual(row, ActionRow(actor: .agent, icon: "terminal", phrase: "Check the runtimes", outcome: "Exited with code 1.", failed: true, detail: "Exit code 1\nmix not found"))
        XCTAssertEqual(row.text, "Check the runtimes · Exited with code 1")
    }

    func testALineSavedBeforeRowsReadsWithoutItsToolsName() {
        let old = RunAction(call: TranscriptLine(kind: .tool, text: "Bash: mix test", tool: "Bash"), result: TranscriptLine(kind: .result, text: "boom", failed: true)).row
        XCTAssertEqual(old.phrase, "mix test")
        XCTAssertEqual(old.outcome, ActionRow.failedWords)
        XCTAssertEqual(RunAction(call: TranscriptLine(kind: .tool, text: "Odd", tool: "Odd")).row.phrase, ActionRow.unknownPhrase)
        XCTAssertEqual(RunAction(result: TranscriptLine(kind: .result, text: "x")).row.phrase, ActionRow.unknownPhrase)
        XCTAssertEqual(ActionRow.icon(of: "Edit"), "pencil")
        XCTAssertEqual(ActionRow.icon(of: "Write"), "pencil")
        XCTAssertEqual(ActionRow.icon(of: "Read"), "doc.text")
        XCTAssertEqual(ActionRow.icon(of: "Grep"), "magnifyingglass")
        XCTAssertEqual(ActionRow.icon(of: nil), "circle.dotted")
        XCTAssertEqual(ActionRow.clause("Done..."), "Done...")
    }

    func testReadsAndSearchesSideBySideAreOneRow() {
        let read = { (file: String) in RunAction(call: self.call("Read", phrase: "Read " + file), result: TranscriptLine(kind: .result, text: "x")) }
        let grep = { (pattern: String) in RunAction(call: self.call("Grep", phrase: "Searched for “\(pattern)”"), result: TranscriptLine(kind: .result, text: "x")) }
        let edit = RunAction(call: call("Edit", phrase: "Edited a.ex · +1 −0"), result: TranscriptLine(kind: .result, text: "ok"))
        let failedRead = RunAction(call: call("Read", phrase: "Read gone.ex"), result: TranscriptLine(kind: .result, text: "missing", failed: true))

        let rows = ActionRow.rows([read("a.ex"), read("b.ex"), grep("x"), grep("y"), grep("z"), edit, read("c.ex"), failedRead])
        XCTAssertEqual(rows.map(\.phrase), ["Read 2 files", "Searched 3 times", "Edited a.ex · +1 −0", "Read c.ex", "Read gone.ex"])
        XCTAssertEqual(rows[0].detail, "Read a.ex\nRead b.ex")
        XCTAssertEqual(ActionRow.rows([]), [])
    }
}
