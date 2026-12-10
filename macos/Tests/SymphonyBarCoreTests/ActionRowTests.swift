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
        XCTAssertEqual(passed, ActionRow(actor: .symphony, icon: "testtube.2", phrase: "Ran the tests", outcome: "3 passed, 1 failed", detail: .items(["test x"])))
        XCTAssertEqual(passed.text, "Ran the tests · 3 passed, 1 failed")

        let failed = RunAction(
            call: call("mcp__symphony__github_get_pull_request", phrase: "Read the pull request", icon: "arrow.triangle.pull", symphony: true),
            result: TranscriptLine(kind: .result, text: #"{"error":{"code":"{:gh_failed, …}"}}"#, failed: true, reason: "A GitHub command failed.")
        ).row
        XCTAssertTrue(failed.failed)
        XCTAssertEqual(failed.detail, .none, "a Symphony tool's raw error never shows")
        XCTAssertEqual(failed.text, "Read the pull request · A GitHub command failed")
    }

    func testAnAgentToolReadsFromItsPhraseAndUnfoldsWhatCameBack() {
        let row = RunAction(
            call: call("Bash", phrase: "Check the runtimes"),
            result: TranscriptLine(kind: .result, text: "Exit code 1\nmix not found", failed: true, reason: "mix not found")
        ).row
        XCTAssertEqual(row, ActionRow(actor: .agent, icon: "terminal", phrase: "Check the runtimes", outcome: "mix not found", failed: true, detail: .output("mix not found")))
        XCTAssertEqual(row.text, "Check the runtimes · mix not found")

        // An exit code alone is no outcome, and never shows again in what came back.
        let silent = RunAction(
            call: call("Bash", phrase: "Ran make"),
            result: TranscriptLine(kind: .result, text: "Exit code 2", failed: true, reason: "Exited with code 2.")
        ).row
        XCTAssertNil(silent.outcome)
        XCTAssertEqual(silent.detail, .none)
        XCTAssertEqual(silent.text, "Ran make")

        // A write, an edit or a read that went through has its phrase alone; a search shows what it found.
        let edit = RunAction(call: call("Edit", phrase: "Edited a.ex · +1 −0"), result: TranscriptLine(kind: .result, text: "The file has been updated.")).row
        XCTAssertEqual(edit.detail, .none)
        XCTAssertFalse(edit.detail.isEmpty == false)
        let grep = RunAction(call: call("Grep", phrase: "Searched for “x”"), result: TranscriptLine(kind: .result, text: "lib/a.ex")).row
        XCTAssertEqual(grep.detail, .output("lib/a.ex"))
        XCTAssertEqual(RunAction(call: call("Bash", phrase: "Ran x")).row.detail, .none)
    }

    func testALineSavedBeforeRowsReadsWithoutItsToolsName() {
        let old = RunAction(call: TranscriptLine(kind: .tool, text: "Bash: mix test", tool: "Bash"), result: TranscriptLine(kind: .result, text: "boom", failed: true)).row
        XCTAssertEqual(old.phrase, "mix test")
        XCTAssertNil(old.outcome)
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
        XCTAssertEqual(rows[0].detail, .items(["a.ex", "b.ex"]))
        XCTAssertEqual(rows[1].detail, .items(["“x”", "“y”", "“z”"]))
        XCTAssertEqual(ActionRow.dropping("Read ", from: "Edited x"), "Edited x")
        XCTAssertEqual(ActionRow.rows([]), [])
    }

    /// The logs view and the folded gist read the same phrases as the action rows.
    func testTheLogsAndTheGistReadTheRegistrysPhrases() {
        var call = TranscriptLine(kind: .tool, text: "mcp__symphony__run_tests: {}", tool: "mcp__symphony__run_tests")
        XCTAssertNil(call.phrased)
        XCTAssertEqual(call.actionIcon, "circle.dotted")
        call.phrase = "Ran the tests"
        call.icon = "testtube.2"
        call.symphony = true
        XCTAssertEqual(call.phrased, "Ran the tests")
        XCTAssertEqual(call.actionIcon, "testtube.2")
        XCTAssertEqual(TranscriptLine(kind: .result, text: "{}", summary: "12 passed").phrased, "12 passed")
        XCTAssertEqual(TranscriptLine(kind: .result, text: "Exit code 1", failed: true, reason: "Exited with code 1.").phrased, nil)
        XCTAssertEqual(TranscriptLine(kind: .result, text: "Exit code 1\nmix not found", failed: true, reason: "mix not found").phrased, "mix not found")
        XCTAssertNil(TranscriptLine(kind: .say, text: "Hi").phrased)
        XCTAssertTrue(SessionReader.Line(id: "a", line: call).expands, "unfolds to the line as saved")

        let bash = TranscriptLine(kind: .tool, text: "Bash: ls", tool: "Bash")
        let gist = ActionGist([RunAction(call: call), RunAction(call: call), RunAction(call: bash), RunAction(call: TranscriptLine(kind: .tool, text: "x", tool: "mcp__other__thing"))])
        XCTAssertEqual(gist.text, "ran the tests ×2, ran 1 command, thing")
    }
}
