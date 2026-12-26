import AppKit
import SymphonyBarCore
import XCTest
@testable import SymphonyBarUI

/// The chip text view, laid out and drawn without a window.
final class ChipTextViewTests: XCTestCase {
    private let font = NSFont.systemFont(ofSize: 13)

    // MARK: - Size

    func testItsHeightForAWidthIsTextKitsOwnLayoutAtThreeWidths() throws {
        let view = try storyView()
        for width in [120.0, 360.0, 1200.0] {
            let reference = textKitHeight(of: view.attributedText(), width: width)
            XCTAssertEqual(view.height(forWidth: width), reference, "at \(width) pt")
        }
        XCTAssertGreaterThan(view.height(forWidth: 120), view.height(forWidth: 360))
        XCTAssertGreaterThan(view.height(forWidth: 360), view.height(forWidth: 1200))
    }

    func testItTakesTheWidthOfItsLongestLineAsATextDoes() throws {
        let view = try storyView()
        let oneLine = view.fittingSize(width: nil)
        XCTAssertEqual(oneLine.height, view.height(forWidth: 100_000))
        XCTAssertEqual(view.fittingSize(width: 10_000), oneLine)
        let wrapped = view.fittingSize(width: 300)
        XCTAssertLessThanOrEqual(wrapped.width, 300)
        XCTAssertGreaterThan(wrapped.width, 250)
        XCTAssertEqual(wrapped.height, view.height(forWidth: 300))
        XCTAssertEqual(view.height(forWidth: wrapped.width), wrapped.height, "the same lines at the width it takes")
    }

    func testItsBaselineIsTextKitsFirstLine() {
        let body = ChipTextView.baseline(of: font)
        XCTAssertEqual(body.ascent, font.ascender, accuracy: 1.5)
        XCTAssertEqual(body.ascent + body.descent, textKitHeight(of: NSAttributedString(string: "Ag", attributes: [.font: font]), width: 500), accuracy: 0.5)
        let large = ChipTextView.baseline(of: .systemFont(ofSize: 16, weight: .semibold))
        XCTAssertGreaterThan(large.ascent, body.ascent)
        XCTAssertEqual(ChipTextView.baseline(of: font).ascent, body.ascent, "kept for the font")
    }

    func testItReflowsWhenItsWidthChanges() throws {
        let view = try storyView()
        view.setFrameSize(CGSize(width: 1200, height: 40))
        let wide = try XCTUnwrap(view.chipRects(0).first)
        view.setFrameSize(CGSize(width: 140, height: 200))
        let narrow = try XCTUnwrap(view.chipRects(view.content.mentions.count - 1).first)
        XCTAssertEqual(view.textContainer?.size.width, 140)
        XCTAssertEqual(wide.minY, 0)
        XCTAssertGreaterThan(narrow.minY, 0, "the last chip moved down a line")
        // Measuring another width leaves the view's own layout alone.
        _ = view.height(forWidth: 900)
        XCTAssertEqual(view.textContainer?.size.width, 140)
    }

    func testItKeepsALayoutPerWidthSwiftUIAndVoiceOverAskFor() throws {
        let view = try storyView()
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let container = try XCTUnwrap(view.textContainer)
        for width in [nil, 600, 0, 600] as [CGFloat?] { _ = view.fittingSize(width: width) }
        XCTAssertEqual(view.measuredCount, 3, "one per width")
        _ = view.chipAccessibilityElements[0].accessibilityFrameInParentSpace()
        XCTAssertEqual(view.measuredCount, 3, "VoiceOver reads the view's width from the same layout")
        for width in [100.0, 200, 300, 400, 500] { _ = view.height(forWidth: width) }
        XCTAssertEqual(view.measuredCount, ChipTextView.measuredWidths)
        // The same frame again leaves the view's own layout alone.
        let size = container.size
        view.setFrameSize(view.frame.size)
        XCTAssertTrue(view.textContainer === container)
        XCTAssertEqual(container.size, size)
    }

    // MARK: - Chips

    func testEveryMentionInTheDecisionIsAChipThatNeverSplitsAcrossLines() throws {
        let item = try decision()
        let action = try XCTUnwrap(item.review.action)
        let texts = [action.question ?? ""] + action.whyParagraphs + [action.ifUnanswered ?? ""]
            + action.options.flatMap { [$0.label, $0.effect ?? ""] + $0.tradeoffs.map(\.text) } + [action.recommendationReason ?? ""]
        var chips = 0
        for text in texts {
            let view = ChipTextView(content: ChipTextContent(text, references: item.references), style: ChipTextStyle(font: font))
            XCTAssertFalse(view.content.mentions.contains(where: \.isMissing), text)
            // The review at 1200 pt beside the list, and a narrow pane.
            for width in [1200.0 - 340, 400] {
                view.setFrameSize(CGSize(width: width, height: view.height(forWidth: width)))
                for index in view.content.mentions.indices {
                    XCTAssertEqual(view.chipRects(index).count, 1, "\(view.content.mentions[index].key) splits at \(width) pt in: \(text)")
                }
            }
            chips += view.content.mentions.count
        }
        XCTAssertEqual(chips, 26)
    }

    func testAPointInAChipIsThatChipAndAPointInPlainTextIsNone() throws {
        let view = try storyView()
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        for index in view.content.mentions.indices {
            let rect = try XCTUnwrap(view.chipRects(index).first)
            XCTAssertEqual(view.chipIndex(at: CGPoint(x: rect.midX, y: rect.midY)), index)
            XCTAssertEqual(view.chipIndex(at: CGPoint(x: rect.minX + 1, y: rect.minY + 1)), index)
        }
        XCTAssertNil(view.chipIndex(at: CGPoint(x: 2, y: 4)), "\"Code\" at the start")
        XCTAssertNil(view.chipIndex(at: CGPoint(x: 590, y: 400)))
    }

    func testAChipsTintSitsInTheRoomTheKerningMakesNotOverTheWordsAroundIt() throws {
        // TextKit's segments and caret offsets put half of the kerning before "#" on "#", which drew the tint and the
        // pull request symbol over "sent".
        let font = NSFont.systemFont(ofSize: 13)
        let view = ChipTextView(
            content: ChipTextContent("Code Review sent #448 back twice.", references: try decision().references),
            style: ChipTextStyle(font: font)
        )
        view.setFrameSize(CGSize(width: 300, height: view.height(forWidth: 300)))
        let chip = try XCTUnwrap(view.chipRects(0).first)
        let manager = try XCTUnwrap(view.textLayoutManager)
        let contentManager = try XCTUnwrap(manager.textContentManager)
        var caret: [Int: CGFloat] = [:]
        manager.enumerateTextLayoutFragments(from: contentManager.documentRange.location, options: []) { fragment in
            let line = fragment.textLineFragments[0]
            for index in [16, 22] { caret[index] = fragment.layoutFragmentFrame.minX + line.locationForCharacter(at: index).x }
            return false
        }
        let space = NSAttributedString(string: " ", attributes: [.font: font]).size().width
        let origin = view.textContainerOrigin.x
        // The no-break space at 16 follows "sent", and "b" at 22 a space: neither boundary carries kerning.
        XCTAssertEqual(chip.minX, try XCTUnwrap(caret[16]) + space + origin, accuracy: 0.5, "the space before the chip stays clear")
        XCTAssertEqual(chip.maxX, try XCTUnwrap(caret[22]) - space + origin, accuracy: 0.5, "the chip ends where the space after it starts")
    }

    func testAChipKeepsItsCharactersAndRoomForItsTint() throws {
        let view = try storyView()
        let text = view.attributedText()
        XCTAssertEqual(text.length, (view.content.source as NSString).length)
        let pullRequest = view.content.mentions[0]
        XCTAssertEqual(text.attributedSubstring(from: pullRequest.range).string, "#448")
        XCTAssertEqual(text.attribute(ChipTextView.chipAttribute, at: pullRequest.range.location, effectiveRange: nil) as? Int, 0)
        // The space before it doesn't break, and holds the tint's padding and the pull request symbol.
        let before = pullRequest.range.location - 1
        XCTAssertEqual((text.string as NSString).character(at: before), 0xA0)
        XCTAssertEqual(text.attribute(.kern, at: before, effectiveRange: nil) as? CGFloat, view.leadingRoom(for: pullRequest))
        XCTAssertGreaterThan(view.leadingRoom(for: pullRequest), DesignTokens.Chip.padding)
        XCTAssertEqual(text.attribute(.kern, at: NSMaxRange(pullRequest.range) - 1, effectiveRange: nil) as? CGFloat, DesignTokens.Chip.padding)
        XCTAssertNil(text.attribute(.underlineStyle, at: pullRequest.range.location, effectiveRange: nil))
    }

    func testATicketsShortNameShowsAsOneChipThatReadsWhole() throws {
        let item = try decision()
        let view = ChipTextView(content: ChipTextContent(try XCTUnwrap(item.review.action?.question), references: item.references), style: ChipTextStyle(font: font))
        let chip = view.content.mentions[1]
        XCTAssertEqual(view.attributedText().attributedSubstring(from: chip.range).string, "TP-891\u{A0}·\u{A0}Remove\u{A0}the\u{A0}retired\u{A0}review\u{A0}states")
        XCTAssertEqual(view.copiedText(for: chip.range), "TP-891 (Remove the retired review states)")
    }

    func testAChipAtTheStartIsIndentedByItsRoom() throws {
        let view = ChipTextView(content: ChipTextContent("#448 is open.", references: try decision().references), style: ChipTextStyle(font: font))
        let paragraph = try XCTUnwrap(view.attributedText().attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(paragraph.firstLineHeadIndent, view.leadingRoom(for: view.content.mentions[0]))
        view.setFrameSize(CGSize(width: 300, height: 20))
        XCTAssertEqual(try XCTUnwrap(view.chipRects(0).first).minX, 0, accuracy: 0.5)
    }

    func testAMissingMentionHasADottedUnderlineAndNoTintRoom() throws {
        let view = ChipTextView(content: ChipTextContent("Ask TP-999 first.", references: [:]), style: ChipTextStyle(font: font))
        let mention = try XCTUnwrap(view.content.mentions.first)
        XCTAssertTrue(mention.isMissing)
        let text = view.attributedText()
        XCTAssertEqual(text.attribute(.underlineStyle, at: mention.range.location, effectiveRange: nil) as? Int, NSUnderlineStyle.single.union(.patternDot).rawValue)
        XCTAssertNil(text.attribute(.kern, at: mention.range.location - 1, effectiveRange: nil))
        XCTAssertEqual((text.string as NSString).character(at: mention.range.location - 1), 0x20)
        XCTAssertEqual(view.leadingRoom(for: mention), 0)

        let popover = PopoverSpy()
        view.popover = popover
        view.setFrameSize(CGSize(width: 300, height: 20))
        view.showDetails(0)
        XCTAssertEqual(popover.shown.map(\.mention.key), ["TP-999"])
        XCTAssertEqual(ReferencePopover(popover.shown[0].mention).content, .missing("Symphony can't see TP-999."))
    }

    func testABoldLeadComesBeforeTheText() throws {
        let item = try decision()
        let content = ChipTextContent(try XCTUnwrap(item.review.action?.ifUnanswered), references: item.references, lead: "If you don't answer:")
        XCTAssertTrue(content.source.hasPrefix("If you don't answer: TP-892 stays in Rework"))
        XCTAssertEqual(content.mentions.first?.range.location, 21)
        let view = ChipTextView(content: content, style: ChipTextStyle(font: font))
        let lead = try XCTUnwrap(view.attributedText().attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(lead.fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertEqual(view.copiedText(for: NSRange(location: 0, length: 27)), "If you don't answer: TP-892")
    }

    // MARK: - Copy and selection

    func testCopyingASelectionAcrossAChipGivesThePlainSentenceWithTheIdentifier() throws {
        let view = try storyView()
        let source = view.content.source as NSString
        let sentence = source.range(of: "Code Review sent #448 back twice.")
        XCTAssertEqual(view.copiedText(for: sentence), "Code Review sent #448 back twice.")
        // A selection that ends inside a chip takes it whole.
        XCTAssertEqual(view.copiedText(for: NSRange(location: 0, length: 19)), "Code Review sent #448")

        view.setSelectedRange(NSRange(location: 12, length: 7))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 12, length: 9))
        XCTAssertEqual(view.copiedSelection, "sent #448")
        XCTAssertEqual(view.writablePasteboardTypes, [.string])
        // An agent's sandbox has no pasteboard server; where there is one, the copy lands on it.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ChipTextViewTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.string], owner: nil)
        if pasteboard.setString("probe", forType: .string) {
            XCTAssertTrue(view.writeSelection(to: pasteboard, types: view.writablePasteboardTypes))
            XCTAssertEqual(pasteboard.string(forType: .string), "sent #448")
        }

        view.setSelectedRange(NSRange(location: 3, length: 0))
        XCTAssertNil(view.copiedSelection)
        XCTAssertFalse(view.writeSelection(to: pasteboard, types: [.string]))
    }

    // MARK: - QA mode's cursor report (TP-1678)

    /// c1: over the text the view records the I-beam AppKit sets, over a chip the pointing hand it sets itself, for the
    /// named element it is in; text that can't be selected records none.
    @MainActor
    func testInQAModeTheTextRecordsTheIBeamAndThePointingHandOverAChip() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("chip-cursor-\(UUID().uuidString).json")
        let recorder = QACursorRecorder(
            writer: QACursorReportWriter(file: file), pid: 1,
            locate: { _ in .init(shown: .init(x: 0, y: 0, w: 600, h: 100), window: 1) },
            pointer: { .init(x: 5, y: 5) }, windowAt: { _ in nil }, appCursor: { nil }
        )
        QACursorRecorder.use(recorder)
        defer { QACursorRecorder.use(nil) }
        let view = try storyView()
        view.hoverDelay = 100
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        view.qaElement = "decision-1"
        XCTAssertEqual(recorder.report().cursor, .iBeam)
        XCTAssertEqual(recorder.report().element, "decision-1")

        let rect = try XCTUnwrap(view.chipRects(0).first)
        view.pointerMoved(to: CGPoint(x: rect.midX, y: rect.midY))
        XCTAssertEqual(recorder.report().cursor, .pointingHand)
        XCTAssertEqual(recorder.report().element, "decision-1")
        view.pointerMoved(to: nil)
        XCTAssertEqual(recorder.report().cursor, .iBeam)

        let still = ChipTextView(content: ChipTextContent("Plain words.", references: [:]), style: ChipTextStyle(font: font, selectable: false))
        XCTAssertNil(still.cursorKind)
        withExtendedLifetime(view) {}
    }

    // MARK: - Popover, click and keyboard

    func testHoverOpensThePopoverAfterTheDelayAndLeavingTellsIt() throws {
        let view = try storyView()
        let popover = PopoverSpy()
        view.popover = popover
        view.hoverDelay = 0.05
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let rect = try XCTUnwrap(view.chipRects(0).first)

        view.pointerMoved(to: CGPoint(x: rect.midX, y: rect.midY))
        XCTAssertEqual(view.hoveredChip, 0)
        XCTAssertTrue(popover.shown.isEmpty, "not before the delay")
        let opened = expectation(description: "the popover opens")
        popover.onShow = { opened.fulfill() }
        wait(for: [opened], timeout: 2)
        XCTAssertEqual(popover.shown.first?.mention.key, "#448")
        XCTAssertEqual(popover.shown.first?.hover, true)
        XCTAssertEqual(popover.shown.first?.rect, rect)
        XCTAssertEqual(view.popoverChip, 0)

        view.pointerMoved(to: CGPoint(x: 2, y: 4))
        XCTAssertNil(view.hoveredChip)
        XCTAssertEqual(popover.leftChip, 1)
        view.popoverClosed()
        XCTAssertNil(view.popoverChip)
    }

    func testMovingOffAChipBeforeTheDelayOpensNothing() throws {
        let view = try storyView()
        let popover = PopoverSpy()
        view.popover = popover
        view.hoverDelay = 0.05
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let rect = try XCTUnwrap(view.chipRects(0).first)
        view.pointerMoved(to: CGPoint(x: rect.midX, y: rect.midY))
        view.pointerMoved(to: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(popover.shown.isEmpty)
    }

    func testUnderASheetItDrawsNothingAndHoverOpensNothing() throws {
        let view = try storyView()
        let popover = PopoverSpy()
        view.popover = popover
        view.hoverDelay = 0.05
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let rect = try XCTUnwrap(view.chipRects(0).first)
        view.pointerMoved(to: CGPoint(x: rect.midX, y: rect.midY))
        XCTAssertEqual(view.hoveredChip, 0)

        view.drawsText = false
        XCTAssertEqual(view.alphaValue, 0)
        XCTAssertNil(view.hoveredChip, "the sheet takes the pointer off the chip")
        XCTAssertEqual(popover.leftChip, 1)
        view.pointerMoved(to: CGPoint(x: rect.midX, y: rect.midY))
        XCTAssertNil(view.hoveredChip)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(popover.shown.isEmpty)
        XCTAssertTrue(view.isAccessibilityElement(), "assistive apps still read it")
        let links = view.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityElement } ?? []
        XCTAssertTrue(links.elementsEqual(view.chipAccessibilityElements, by: ===), "and its chips")

        view.drawsText = true
        XCTAssertEqual(view.alphaValue, 1)
        view.pointerMoved(to: CGPoint(x: rect.midX, y: rect.midY))
        XCTAssertEqual(view.hoveredChip, 0)
    }

    func testMovingFromOneChipToTheNextKeepsTheNextPopoverOpen() throws {
        let view = try storyView()
        view.hoverDelay = 0.05
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let popover = ChipPopover(content: { _ in
            let controller = NSViewController()
            controller.view = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 80))
            return controller
        }, makePopover: { LateClosingPopover() })
        view.popover = popover
        let first = try XCTUnwrap(view.chipRects(0).first)
        let second = try XCTUnwrap(view.chipRects(1).first)

        view.pointerMoved(to: CGPoint(x: first.midX, y: first.midY))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(popover.isShown)
        XCTAssertEqual(view.popoverChip, 0)

        view.pointerMoved(to: CGPoint(x: second.midX, y: second.midY))
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(popover.isShown, "the first popover's late close leaves the second open")
        XCTAssertEqual(view.popoverChip, 1)

        // A close from a popover that is no longer the open one changes nothing.
        popover.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: NSPopover()))
        XCTAssertTrue(popover.isShown)
        XCTAssertEqual(view.popoverChip, 1)

        popover.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertFalse(popover.isShown)
        XCTAssertNil(view.popoverChip)
    }

    func testAPopoverMovingToAnotherParagraphUnlightsTheChipItLeaves() throws {
        let first = try storyView()
        let second = try storyView()
        let popover = ChipPopover(content: { _ in
            let controller = NSViewController()
            controller.view = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 80))
            return controller
        }, makePopover: { LateClosingPopover() })
        for view in [first, second] {
            view.popover = popover
            view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        }

        first.showDetails(0, hover: true)
        XCTAssertEqual(first.popoverChip, 0)
        second.showDetails(1, hover: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertNil(first.popoverChip, "the paragraph the popover left")
        XCTAssertEqual(second.popoverChip, 1)
        XCTAssertTrue(popover.isShown)
    }

    func testTabMovesBetweenChipsSpaceShowsAndReturnOpens() throws {
        let view = try storyView()
        let popover = PopoverSpy()
        var opened: [String] = []
        view.popover = popover
        view.openMention = { opened.append($0.key) }
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        XCTAssertTrue(view.canBecomeKeyView)

        XCTAssertFalse(view.handle(.space), "no chip has the keyboard yet")
        XCTAssertTrue(view.handle(.tab))
        XCTAssertEqual(view.focusedChip, 0)
        XCTAssertTrue(view.handle(.tab))
        XCTAssertEqual(view.focusedChip, 1)
        XCTAssertTrue(view.handle(.space))
        XCTAssertEqual(popover.shown.map(\.mention.key), ["TP-880"])
        XCTAssertEqual(popover.shown.first?.hover, false)
        XCTAssertTrue(view.handle(.escape))
        XCTAssertEqual(popover.closed, 1)
        XCTAssertTrue(view.handle(.enter))
        XCTAssertEqual(opened, ["TP-880"])
        XCTAssertTrue(view.handle(.backtab))
        XCTAssertEqual(view.focusedChip, 0)
        XCTAssertTrue(view.handle(.backtab))
        XCTAssertNil(view.focusedChip, "out of the paragraph")
        XCTAssertFalse(view.handle(.enter))
        XCTAssertTrue(view.handle(.backtab))
        XCTAssertEqual(view.focusedChip, view.content.mentions.count - 1, "Shift-Tab enters at the last chip")
        view.popoverClosed()
        XCTAssertFalse(view.handle(.escape))
    }

    func testCommandClickAndCommandReturnOpenAChipDirectly() throws {
        let view = try storyView()
        var opened: [String] = []
        var direct: [String] = []
        view.openMention = { opened.append($0.key) }
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let chip = try XCTUnwrap(view.chipRects(0).first)
        let point = CGPoint(x: chip.midX, y: chip.midY)

        XCTAssertTrue(view.handle(.tab))
        XCTAssertTrue(view.handle(.commandEnter))
        XCTAssertEqual(opened, ["#448"], "nothing set for ⌘: it opens as a click does")

        view.openMentionDirectly = { direct.append($0.key) }
        view.mouseDown(with: try mouse(.leftMouseDown, at: point, in: view, modifiers: .command))
        view.mouseUp(with: try mouse(.leftMouseUp, at: point, in: view, modifiers: .command))
        view.mouseDown(with: try mouse(.leftMouseDown, at: point, in: view))
        view.mouseUp(with: try mouse(.leftMouseUp, at: point, in: view))
        XCTAssertTrue(view.handle(.commandEnter))
        XCTAssertTrue(view.handle(.enter))
        XCTAssertEqual(direct, ["#448", "#448"], "⌘-click and ⌘Return")
        XCTAssertEqual(opened, ["#448", "#448", "#448"], "a click and Return")

        view.keyDown(with: try key(36, modifiers: .command))
        XCTAssertEqual(direct.count, 3, "⌘Return as a key press")
        XCTAssertFalse(view.performKeyEquivalent(with: try key(36, modifiers: .command)), "not the window's first responder")
    }

    func testTabFromTheParagraphBeforeEntersAtItsFirstChipAndShiftTabAtItsLast() throws {
        let view = try storyView()
        view.enterChips(forward: true)
        XCTAssertEqual(view.focusedChip, 0)
        view.enterChips(forward: false)
        XCTAssertEqual(view.focusedChip, 0, "a chip with the keyboard keeps it")
        view.handle(.backtab)
        view.enterChips(forward: false)
        XCTAssertEqual(view.focusedChip, view.content.mentions.count - 1)
        let plain = ChipTextView(content: ChipTextContent("No mentions.", references: [:]), style: ChipTextStyle(font: font))
        plain.enterChips(forward: true)
        XCTAssertNil(plain.focusedChip)
    }

    /// TP-1177: after Tab and Shift-Tab through a paragraph, every chip the keyboard had visited kept its ring.
    func testOnlyTheChipWithTheKeyboardHasAFocusRing() throws {
        let view = try storyView()
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let ring = view.focusRing
        let ringed = { () -> Int? in
            guard !ring.isHidden else { return nil }
            return view.content.mentions.indices.first { view.chipRects($0).first == ring.frame }
        }
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.subviews.first === ring, "under the text, as the tint is")
        XCTAssertNil(ringed(), "no chip has the keyboard yet")

        view.handle(.tab)
        XCTAssertEqual(ringed(), 0)
        view.handle(.tab)
        XCTAssertEqual(ringed(), 1, "the ring moves to the next chip and leaves the first")
        view.handle(.backtab)
        XCTAssertEqual(ringed(), 0, "Shift-Tab takes it back")
        view.handle(.backtab)
        XCTAssertNil(ringed(), "Shift-Tab out of the paragraph")
        view.enterChips(forward: false)
        XCTAssertEqual(ringed(), view.content.mentions.count - 1)
        XCTAssertTrue(view.resignFirstResponder())
        XCTAssertNil(ringed(), "the keyboard went elsewhere, to the Sidebar")

        view.handle(.tab)
        view.setFrameSize(CGSize(width: 240, height: view.height(forWidth: 240)))
        XCTAssertEqual(ringed(), 0, "the ring follows its chip when the text reflows")
        view.update(content: ChipTextContent("Unblocks TP-893.", references: try decision().references), style: view.style)
        XCTAssertNil(ringed(), "new chips, none with the keyboard")
    }

    /// TP-1177: the ring was cut to two brackets at the sides of "Unblocks TP-893," that sat on the comma.
    func testTheFocusRingIsDrawnWholeInTheRoomAroundItsChip() throws {
        let view = ChipTextView(content: ChipTextContent("Unblocks TP-893, then TP-880", references: try decision().references), style: ChipTextStyle(font: font))
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        for index in view.content.mentions.indices {
            view.handle(.tab)
            let ring = view.focusRing.frame
            XCTAssertEqual(ring, try XCTUnwrap(view.chipRects(index).first), "on the chip's tint, in the room the kerning makes")
            XCTAssertTrue(view.bounds.contains(ring), "inside the paragraph, which cuts off what is drawn outside it")
        }

        // Drawn, the tint's edge carries the ring on the focused chip only.
        let edge = { (bitmap: NSBitmapImageRep, index: Int) throws -> CGFloat in
            let chip = try XCTUnwrap(view.chipRects(index).first)
            return try XCTUnwrap(bitmap.colorAt(x: Int(chip.minX * 2) + 1, y: Int(chip.midY * 2))).alphaComponent
        }
        view.handle(.backtab)
        let focused = try draw(view)
        XCTAssertGreaterThan(try edge(focused, 0), 0.3, "the ring on TP-893")
        XCTAssertLessThan(try edge(focused, 1), 0.3, "TP-880 left by Shift-Tab: its tint alone")
        view.handle(.backtab)
        let left = try draw(view)
        XCTAssertLessThan(try edge(left, 0), 0.3, "the keyboard left the paragraph: no ring")
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(focused)
        try write(image, "chip-focus-ring")
    }

    func testAChipTheKeyboardMovesToScrollsIntoViewWithItsFocusRing() throws {
        let view = try storyView()
        let popover = PopoverSpy()
        view.popover = popover
        // The paragraph below the fold of a 1400×900 review, as in TP-892's Where this ticket sits.
        let (scroll, documentHeight) = try belowTheFold(view, at: 1009)
        let clip = scroll.contentView
        let last = view.content.mentions.count - 1
        let visible = { (index: Int) throws -> Bool in
            let ring = try XCTUnwrap(view.chipRects(index).first).insetBy(dx: -3, dy: -3)
            return clip.documentVisibleRect.contains(view.convert(ring, to: scroll.documentView))
        }
        XCTAssertFalse(try visible(0), "below the fold to start with")

        XCTAssertTrue(view.handle(.tab))
        XCTAssertTrue(try visible(0), "Tab into the paragraph")
        clip.scroll(to: .zero)
        XCTAssertTrue(view.handle(.tab))
        XCTAssertTrue(try visible(1), "Tab to the next chip")
        clip.scroll(to: .zero)
        XCTAssertTrue(view.handle(.backtab))
        XCTAssertTrue(try visible(0), "Shift-Tab back")
        view.handle(.backtab)
        clip.scroll(to: .zero)
        view.enterChips(forward: false)
        XCTAssertTrue(try visible(last), "Shift-Tab into the paragraph from the one after")

        clip.scroll(to: CGPoint(x: 0, y: documentHeight - clip.bounds.height))
        XCTAssertTrue(view.handle(.space))
        XCTAssertTrue(try visible(last), "Space shows the popover of a chip in view")
        let anchor = try XCTUnwrap(popover.shown.last?.rect)
        XCTAssertTrue(clip.documentVisibleRect.contains(view.convert(anchor, to: scroll.documentView)), "anchored on screen")

        clip.scroll(to: .zero)
        view.showDetails(0)
        XCTAssertTrue(try visible(0), "VoiceOver's Show Details")
    }

    func testAChipAlreadyInViewDoesNotScrollTheReview() throws {
        let view = try storyView()
        let (scroll, _) = try belowTheFold(view, at: 20)
        XCTAssertTrue(view.handle(.tab))
        XCTAssertTrue(view.handle(.tab))
        XCTAssertEqual(scroll.contentView.bounds.origin, .zero)
    }

    /// TP-1171's QA: the review's SwiftUI scroll view put an AppKit-only scroll back at its next layout, so the first
    /// chip reached from the write-in went off screen again. In a review, the scroll goes through the review.
    func testInAReviewAChipScrollsThroughTheReviewAndItsClipViewTheSameDistance() throws {
        let view = try storyView()
        let popover = PopoverSpy()
        view.popover = popover
        let (scroll, _) = try belowTheFold(view, at: 1009)
        let clip = scroll.contentView
        var scrolled: [CGFloat] = []
        view.scrollReview = { scrolled.append($0) }
        let ring = { (index: Int) throws -> CGRect in
            view.convert(try XCTUnwrap(view.chipRects(index).first).insetBy(dx: -3, dy: -3), to: clip)
        }

        let below = try ring(0).maxY - clip.bounds.maxY
        XCTAssertTrue(view.handle(.tab))
        XCTAssertEqual(scrolled, [below], "Tab into the paragraph: the least distance, the ring at the bottom")
        XCTAssertEqual(clip.bounds.minY, below, "the clip view moves the same distance at once")
        XCTAssertEqual(try ring(0).maxY, clip.bounds.maxY, accuracy: 0.01)

        let past = CGPoint(x: 0, y: view.frame.maxY + 10)
        clip.scroll(to: past)
        let above = try ring(1).minY - past.y
        XCTAssertLessThan(above, 0)
        XCTAssertTrue(view.handle(.tab))
        XCTAssertEqual(try XCTUnwrap(scrolled.last), above, accuracy: 0.01, "a chip above the review scrolls it up")
        XCTAssertEqual(try ring(1).minY, clip.bounds.minY, accuracy: 0.01, "to the ring's top")

        // Under a toolbar, the review's top inset is kept clear.
        clip.automaticallyAdjustsContentInsets = false
        clip.contentInsets = NSEdgeInsets(top: 52, left: 0, bottom: 0, right: 0)
        clip.scroll(to: past)
        XCTAssertTrue(view.handle(.backtab))
        XCTAssertEqual(try ring(0).minY, clip.bounds.minY + 52, accuracy: 0.01, "Shift-Tab back, below the inset")

        let count = scrolled.count
        XCTAssertTrue(view.handle(.tab))
        XCTAssertEqual(scrolled.count, count, "a chip in view scrolls nothing")

        clip.scroll(to: .zero)
        XCTAssertTrue(view.handle(.space))
        XCTAssertEqual(scrolled.count, count + 1, "Space scrolls the chip in first")
        let anchor = try XCTUnwrap(popover.shown.last?.rect)
        XCTAssertTrue(clip.bounds.contains(view.convert(anchor, to: clip)), "and anchors the popover on screen")
    }

    func testTheLeastDistanceThatShowsAChip() {
        let visible = CGRect(x: 0, y: 100, width: 600, height: 300)
        let chip = { (y: CGFloat, height: CGFloat) in CGRect(x: 20, y: y, width: 80, height: height) }
        XCTAssertEqual(ChipTextView.distance(showing: chip(200, 22), in: visible), 0, "in view")
        XCTAssertEqual(ChipTextView.distance(showing: chip(500, 22), in: visible), 122, "below: its bottom at the bottom")
        XCTAssertEqual(ChipTextView.distance(showing: chip(390, 22), in: visible), 12, "half below")
        XCTAssertEqual(ChipTextView.distance(showing: chip(40, 22), in: visible), -60, "above: its top at the top")
        XCTAssertEqual(ChipTextView.distance(showing: chip(500, 400), in: visible), 400, "taller: its top at the top")
    }

    func testAChipsMenuCopiesAndOpensItsLink() throws {
        let view = try storyView()
        var opened: [URL] = []
        view.openURL = { opened.append($0) }
        let menu = try XCTUnwrap(view.chipMenu(0))
        XCTAssertEqual(menu.items.map(\.title), ["Copy Link", "Open on GitHub"])
        XCTAssertEqual(try XCTUnwrap(view.chipMenu(1)).items.map(\.title), ["Copy Link", "Open in Linear"])
        let open = menu.items[1]
        _ = (open.target as? NSObject)?.perform(open.action, with: open)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/tonypine/symphony/pull/448"])
        XCTAssertNil(ChipTextView(content: ChipTextContent("TP-999", references: [:]), style: ChipTextStyle(font: font)).chipMenu(0))
    }

    func testAClickOutsideAChipGoesThroughAControlsText() throws {
        let item = try decision()
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 100))
        let view = ChipTextView(content: ChipTextContent("Leave them to TP-891", references: item.references), style: ChipTextStyle(font: font, selectable: false))
        host.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 600, height: view.height(forWidth: 600))
        XCTAssertFalse(view.isSelectable)
        XCTAssertTrue(view.acceptsFirstResponder, "its chip still takes the keyboard")
        let rect = try XCTUnwrap(view.chipRects(0).first)
        XCTAssertNil(view.hitTest(CGPoint(x: 5, y: rect.midY)))
        XCTAssertTrue(view.hitTest(CGPoint(x: rect.midX, y: rect.midY)) === view)

        let plain = ChipTextView(content: ChipTextContent("No mentions.", references: [:]), style: ChipTextStyle(font: font, selectable: false))
        XCTAssertFalse(plain.acceptsFirstResponder)
        XCTAssertFalse(plain.canBecomeKeyView)
        // The control reads for its text, so VoiceOver finds neither the text nor its chips.
        XCTAssertFalse(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityChildren()?.count, 0)
    }

    func testNewTextReplacesTheChipsAndTheSameTextChangesNothing() throws {
        let view = try storyView()
        let style = view.style
        view.update(content: view.content, style: style)
        XCTAssertEqual(view.chipAccessibilityElements.count, 3)
        view.update(content: ChipTextContent("Just TP-1.", references: [:]), style: style)
        XCTAssertEqual(view.string, "Just TP-1.")
        XCTAssertEqual(view.chipAccessibilityElements.map { $0.accessibilityLabel() }, ["TP-1, Symphony can't see it"])
        view.update(content: view.content, style: ChipTextStyle(font: font, color: .secondaryLabelColor, selectable: false))
        XCTAssertFalse(view.isSelectable)
    }

    // MARK: - Accessibility

    func testEachChipIsALinkVoiceOverCanOpenAndShowDetailsOf() throws {
        let item = try decision()
        let view = ChipTextView(content: ChipTextContent(try XCTUnwrap(item.review.action?.question), references: item.references), style: ChipTextStyle(font: font))
        let popover = PopoverSpy()
        var opened: [String] = []
        view.popover = popover
        view.openMention = { opened.append($0.key) }
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))

        let links = view.chipAccessibilityElements
        XCTAssertEqual(links.map { $0.accessibilityRole() }, Array(repeating: .link, count: 4))
        XCTAssertEqual(links.map { $0.accessibilityLabel() }, [
            "TP-892, Retire two old review steps, Rework",
            "TP-891, Remove the retired review states, Code Review",
            "TP-892, Retire two old review steps, Rework",
            "TP-891, Remove the retired review states and the version switch from the code, Code Review",
        ])
        XCTAssertTrue(links.allSatisfy { $0.accessibilityHelp() == "Shows details" })
        XCTAssertEqual(links[1].accessibilityURL()?.absoluteString, "https://linear.app/tonypine/issue/TP-891")
        // Reading the children lays nothing out; each link's frame is the chip's, worked out when asked for.
        XCTAssertTrue(view.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityElement }.elementsEqual(links, by: ===) ?? false)
        XCTAssertEqual(links[1].accessibilityFrameInParentSpace(), view.chipRects(1).first)
        XCTAssertEqual(links[1].accessibilityFrame(), NSAccessibility.screenRect(fromView: view, rect: try XCTUnwrap(view.chipRects(1).first)))
        view.setFrameSize(CGSize(width: 300, height: view.height(forWidth: 300)))
        XCTAssertEqual(links[1].accessibilityFrameInParentSpace(), view.chipRects(1).first, "it follows a new width")
        XCTAssertTrue(links[1].accessibilityParent() as AnyObject === view)
        XCTAssertTrue(view.accessibilityChildren()?.contains { $0 as AnyObject === links[1] } ?? false)
        XCTAssertTrue(links[1].isAccessibilityElement())

        let showDetails = try XCTUnwrap(links[1].accessibilityCustomActions()?.first)
        XCTAssertEqual(showDetails.name, "Show Details")
        XCTAssertTrue(showDetails.handler?() ?? false)
        XCTAssertEqual(popover.shown.map(\.mention.key), ["TP-891"])
        XCTAssertEqual(popover.shown.first?.hover, false)
        XCTAssertTrue(links[0].accessibilityPerformShowAlternateUI())
        XCTAssertEqual(popover.shown.map(\.mention.key), ["TP-891", "TP-892"])
        XCTAssertTrue(links[1].accessibilityPerformPress())
        XCTAssertEqual(opened, ["TP-891"])
        XCTAssertFalse(links[1].isAccessibilityFocused())
        view.handle(.tab)
        XCTAssertTrue(links[0].isAccessibilityFocused())
    }

    // MARK: - Snapshots

    func testItDrawsItselfIntoAnImageWithoutAWindow() throws {
        let view = try storyView()
        for width in [860.0, 320] {
            view.setFrameSize(CGSize(width: width, height: view.height(forWidth: width)))
            let image = view.image(width: width)
            XCTAssertEqual(image.size, CGSize(width: width, height: view.height(forWidth: width)))
            let bitmap = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
            XCTAssertEqual(bitmap.pixelsWide, Int(width * 2))
            // The first chip's tint is drawn behind "#448".
            let rect = try XCTUnwrap(view.chipRects(0).first)
            let pixel = try XCTUnwrap(bitmap.colorAt(x: Int(rect.minX * 2) + 2, y: Int(rect.midY * 2)))
            XCTAssertGreaterThan(pixel.alphaComponent, 0.05, "tinted at \(width) pt")
            try write(image, "chip-text-\(Int(width))")
        }
    }

    func testItDrawsTheImageOnceUntilWhatItShowsChanges() throws {
        let view = try storyView()
        view.appearance = NSAppearance(named: .aqua)
        let image = view.image(width: 320)
        XCTAssertTrue(view.image(width: 320) === image, "the same width draws nothing again")
        let wider = view.image(width: 860)
        XCTAssertFalse(wider === image)
        view.appearance = NSAppearance(named: .darkAqua)
        let dark = view.image(width: 860)
        XCTAssertFalse(dark === wider, "a new appearance")
        XCTAssertTrue(view.image(width: 860) === dark)
        XCTAssertFalse(view.image(width: 860, scale: 1) === dark, "a new scale")
        view.update(content: ChipTextContent("Ask TP-891 first.", references: try decision().references), style: view.style)
        let text = view.image(width: 860, scale: 1)
        XCTAssertNotEqual(text.size.height, 0)
        XCTAssertTrue(view.image(width: 860, scale: 1) === text)
        view.handle(.tab)
        XCTAssertTrue(view.image(width: 860, scale: 1) === text, "the focus ring isn't the text's")
        view.showDetails(0)
        XCTAssertFalse(view.image(width: 860, scale: 1) === text, "a chip's look changed")
    }

    func testTheImageSourceKeepsOneTextViewUpToDate() throws {
        let item = try decision()
        let source = ChipTextImageSource()
        let style = ChipTextStyle(font: font)
        let view = source.view(content: ChipTextContent("Ask TP-891 first.", references: item.references), style: style, appearance: .aqua)
        XCTAssertEqual(view.appearance?.name, .aqua)
        let image = view.image(width: 320)
        XCTAssertTrue(source.view(content: view.content, style: style, appearance: .aqua) === view)
        XCTAssertTrue(view.image(width: 320) === image, "drawing it again draws nothing")
        let changed = ChipTextContent("Leave them to TP-891.", references: item.references)
        XCTAssertTrue(source.view(content: changed, style: style, appearance: .darkAqua) === view)
        XCTAssertEqual(view.content, changed)
        XCTAssertEqual(view.appearance?.name, .darkAqua)
        XCTAssertFalse(view.image(width: 320) === image)
    }

    // MARK: - File locations (TP-1386)

    func testAFileLocationIsALinkAndATicketInsideItIsNoChip() throws {
        let item = try decision()
        let catalog = "/Users/me/symphony-workspaces/symphony/TP-891/index.html"
        let content = ChipTextContent("Open \(catalog) for TP-891.", references: item.references)
        XCTAssertEqual(content.fileLocations.map(\.url.path), [catalog])
        XCTAssertEqual(content.mentions.map(\.key), ["TP-891"], "only the mention outside the path")
        XCTAssertEqual(content.mentions.first?.range.location, ("Open \(catalog) for " as NSString).length)

        let view = ChipTextView(content: content, style: ChipTextStyle(font: font))
        let text = view.attributedText()
        let range = try XCTUnwrap(content.fileLocations.first?.range)
        XCTAssertEqual(text.attribute(.link, at: range.location, effectiveRange: nil) as? URL, URL(fileURLWithPath: catalog))
        XCTAssertEqual(text.attribute(ChipTextView.fileLocationAttribute, at: NSMaxRange(range) - 1, effectiveRange: nil) as? Int, 0)
        XCTAssertNil(text.attribute(.link, at: NSMaxRange(range), effectiveRange: nil), "the full stop is no part of it")
    }

    func testAClickOnAFileLocationOpensIt() throws {
        let catalog = "/Users/me/symphony-workspaces/symphony/TP-1382/index.html"
        let view = ChipTextView(content: try XCTUnwrap(ChipTextContent.chips("The catalog: \(catalog)", references: [:])), style: ChipTextStyle(font: font))
        XCTAssertEqual(view.content.mentions, [], "no references: no chips, only the link")
        var opened: [FileLocation] = []
        view.openFileLocation = { opened.append($0) }
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let link = try XCTUnwrap(view.fileLocationRects(0).first)
        let point = CGPoint(x: link.midX, y: link.midY)
        XCTAssertEqual(view.fileLocationIndex(at: point), 0)
        XCTAssertNil(view.fileLocationIndex(at: CGPoint(x: 2, y: link.midY)))
        XCTAssertNil(view.fileLocationRects(1).first)

        view.mouseDown(with: try mouse(.leftMouseDown, at: point, in: view))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: point, in: view))
        view.mouseUp(with: try mouse(.leftMouseUp, at: point, in: view))
        XCTAssertEqual(opened.map(\.url.path), [catalog])
        XCTAssertEqual(opened.first?.opening, .browser)

        view.mouseDown(with: try mouse(.leftMouseDown, at: point, in: view))
        view.mouseUp(with: try mouse(.leftMouseUp, at: CGPoint(x: 2, y: link.midY), in: view))
        XCTAssertEqual(opened.count, 1, "released off the link")

        view.clicked(onLink: URL(fileURLWithPath: catalog), at: view.content.fileLocations[0].range.location)
        XCTAssertEqual(opened.count, 2, "TextKit's own link click")

        XCTAssertNil(ChipTextContent.chips("No location here.", references: [:]))
    }

    func testAFileLocationInAControlsTextTakesTheClick() throws {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 100))
        let content = try XCTUnwrap(ChipTextContent.chips("You open /tmp/catalog/index.html and approve.", references: [:]))
        let view = ChipTextView(content: content, style: ChipTextStyle(font: font, selectable: false))
        host.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 600, height: view.height(forWidth: 600))
        let link = try XCTUnwrap(view.fileLocationRects(0).first)
        XCTAssertNil(view.hitTest(CGPoint(x: 2, y: link.midY)))
        XCTAssertTrue(view.hitTest(CGPoint(x: link.midX, y: link.midY)) === view)
    }

    // MARK: - The caller's links (TP-1462)

    func testACallersLinkSitsInTheTextAfterTheLeadAndOneOutsideTheTextIsDropped() throws {
        let text = "TP-891 shipped. Nothing else happened."
        let first = NSRange(location: 0, length: 15)
        let content = ChipTextContent(text, references: [:], lead: "Report:", links: [
            ChipTextLink(range: first, id: "0"), ChipTextLink(range: NSRange(location: 30, length: 40), id: "far"),
            ChipTextLink(range: NSRange(location: 3, length: 0), id: "empty"),
        ])
        XCTAssertEqual(content.links, [ChipTextLink(range: NSRange(location: 8, length: 15), id: "0")])
        XCTAssertNotNil(ChipTextContent.chips(text, references: [:], links: [ChipTextLink(range: first, id: "0")]), "a link alone is drawn")
        XCTAssertEqual(ChipTextView.ranges(NSRange(location: 0, length: 20), outside: [NSRange(location: 5, length: 3), NSRange(location: 30, length: 2)]), [
            NSRange(location: 0, length: 5), NSRange(location: 8, length: 12),
        ])
        XCTAssertEqual(ChipTextView.ranges(NSRange(location: 4, length: 4), outside: [NSRange(location: 0, length: 10)]), [])
    }

    func testACallersLinkIsUnderlinedTextAndAChipInsideItKeepsItsOwnLook() throws {
        let item = try decision()
        let text = "TP-891 is in review. Leave it."
        let content = ChipTextContent(text, references: item.references, links: [ChipTextLink(range: NSRange(location: 0, length: 20), id: "0")])
        let view = ChipTextView(content: content, style: ChipTextStyle(font: font))
        let attributed = view.attributedText()
        let chip = try XCTUnwrap(content.mentions.first?.range)
        XCTAssertNil(attributed.attribute(ChipTextView.textLinkAttribute, at: chip.location, effectiveRange: nil), "the chip is no part of the link's look")
        XCTAssertEqual(attributed.attribute(ChipTextView.textLinkAttribute, at: NSMaxRange(chip) + 2, effectiveRange: nil) as? Int, 0)
        XCTAssertNotNil(attributed.attribute(.underlineStyle, at: NSMaxRange(chip) + 2, effectiveRange: nil))
        XCTAssertNil(attributed.attribute(.link, at: NSMaxRange(chip) + 2, effectiveRange: nil), "no TextKit link: the view opens it")
        XCTAssertNil(attributed.attribute(ChipTextView.textLinkAttribute, at: 25, effectiveRange: nil), "after the link")
    }

    func testAClickOnACallersLinkOpensItAndThePointerOnItLightsItAndTellsTheCaller() throws {
        let text = "Everything shipped tonight. Two tickets wait on CI."
        let content = try XCTUnwrap(ChipTextContent.chips(text, references: [:], links: [ChipTextLink(range: NSRange(location: 28, length: 23), id: "1")]))
        let view = ChipTextView(content: content, style: ChipTextStyle(font: font))
        var opened: [String] = []
        var hovered: [String?] = []
        view.openTextLink = { opened.append($0.id) }
        let told = expectation(description: "hover told twice")
        told.expectedFulfillmentCount = 2
        told.assertForOverFulfill = false
        view.hoverTextLink = { hovered.append($0?.id); told.fulfill() }
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let link = try XCTUnwrap(view.linkRects(0).first)
        let point = CGPoint(x: link.midX, y: link.midY)
        let outside = CGPoint(x: 2, y: link.midY)
        XCTAssertEqual(view.linkIndex(at: point), 0)
        XCTAssertNil(view.linkIndex(at: outside))
        XCTAssertEqual(view.linkRects(3), [])

        view.mouseMoved(with: try mouse(.mouseMoved, at: point, in: view))
        XCTAssertEqual(view.hoveredLink, 0)
        XCTAssertEqual(view.textStorage?.attribute(.foregroundColor, at: 30, effectiveRange: nil) as? NSColor, NSColor.linkColor)
        view.mouseExited(with: try exited(at: outside, in: view))
        XCTAssertNil(view.hoveredLink)
        // The two calls come on the main queue's next turns: the wait ends with them, so its limit is only for a runner that stalls.
        wait(for: [told], timeout: 30)
        XCTAssertEqual(hovered, ["1", nil])

        view.mouseDown(with: try mouse(.leftMouseDown, at: point, in: view))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: point, in: view))
        view.mouseUp(with: try mouse(.leftMouseUp, at: point, in: view))
        XCTAssertEqual(opened, ["1"])
        view.mouseDown(with: try mouse(.leftMouseDown, at: point, in: view))
        view.mouseUp(with: try mouse(.leftMouseUp, at: outside, in: view))
        XCTAssertEqual(opened, ["1"], "released off the link")

        // In a control's text the link takes the click; the text around it doesn't.
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 100))
        let control = ChipTextView(content: content, style: ChipTextStyle(font: font, selectable: false))
        host.addSubview(control)
        control.frame = CGRect(x: 0, y: 0, width: 600, height: control.height(forWidth: 600))
        XCTAssertNil(control.hitTest(outside))
        XCTAssertTrue(control.hitTest(point) === control)

        // New links forget the one under the pointer.
        view.mouseMoved(with: try mouse(.mouseMoved, at: point, in: view))
        view.update(content: ChipTextContent(text, references: [:]), style: ChipTextStyle(font: font))
        XCTAssertNil(view.hoveredLink)
    }

    /// TP-1462: under a sheet no link is lit, and once the sheet ends the pointer lights a link again.
    func testUnderASheetNoLinkIsLitAndAfterItThePointerLightsOneAgain() throws {
        let text = "Everything shipped tonight. Two tickets wait on CI."
        let content = try XCTUnwrap(ChipTextContent.chips(text, references: [:], links: [ChipTextLink(range: NSRange(location: 28, length: 23), id: "1")]))
        let view = ChipTextView(content: content, style: ChipTextStyle(font: font))
        view.setFrameSize(CGSize(width: 600, height: view.height(forWidth: 600)))
        let link = try XCTUnwrap(view.linkRects(0).first)
        let point = CGPoint(x: link.midX, y: link.midY)
        view.mouseMoved(with: try mouse(.mouseMoved, at: point, in: view))
        XCTAssertEqual(view.hoveredLink, 0)

        view.drawsText = false
        XCTAssertNil(view.hoveredLink, "the sheet takes the pointer off the link")
        view.mouseMoved(with: try mouse(.mouseMoved, at: point, in: view))
        XCTAssertNil(view.hoveredLink)
        XCTAssertNil(view.pointerLocation, "out of a window the pointer is nowhere in it")

        view.drawsText = true
        view.mouseMoved(with: try mouse(.mouseMoved, at: point, in: view))
        XCTAssertEqual(view.hoveredLink, 0)
    }

    // MARK: - Helpers

    /// The What happened paragraph about #448, TP-880 and TP-891, at the body size.
    private func mouse(_ type: NSEvent.EventType, at point: CGPoint, in view: NSView, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    private func exited(at point: CGPoint, in view: NSView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseExited, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ))
    }

    private func key(_ code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code
        ))
    }

    /// The paragraph 600 pt wide at `y` in a review 1,400 pt tall, scrolled in a window-less scroll view 300 pt tall.
    private func belowTheFold(_ view: ChipTextView, at y: CGFloat) throws -> (NSScrollView, CGFloat) {
        let documentHeight: CGFloat = 1400
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 640, height: 300))
        let document = FlippedView(frame: CGRect(x: 0, y: 0, width: 640, height: documentHeight))
        scroll.documentView = document
        view.frame = CGRect(x: 20, y: y, width: 600, height: view.height(forWidth: 600))
        document.addSubview(view)
        XCTAssertEqual(scroll.contentView.bounds.origin, .zero)
        return (scroll, documentHeight)
    }

    private func storyView() throws -> ChipTextView {
        let item = try decision()
        let action = try XCTUnwrap(item.review.action)
        return ChipTextView(content: ChipTextContent(action.whyParagraphs.joined(separator: " "), references: item.references), style: ChipTextStyle(font: font))
    }

    /// The view as it draws itself in a window, its subviews with it, at 2×.
    private func draw(_ view: NSView) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func textKitHeight(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        let storage = NSTextContentStorage()
        let manager = NSTextLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.textContainer = container
        storage.addTextLayoutManager(manager)
        storage.attributedString = text
        manager.ensureLayout(for: manager.documentRange)
        return ceil(manager.usageBoundsForTextContainer.height)
    }

    private func decision() throws -> InboxItem {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/director-app/inbox-decision/api/v1/inbox.json")
        return try XCTUnwrap(InboxPayload.decode(Data(contentsOf: url))?.items.first { $0.identifier == "TP-892" })
    }

    /// Keeps a rendering for the record when `CHIP_TEXT_SNAPSHOTS` names a folder.
    private func write(_ image: NSImage, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["CHIP_TEXT_SNAPSHOTS"],
            let bitmap = image.representations.first as? NSBitmapImageRep,
            let png = bitmap.representation(using: .png, properties: [:])
        else { return }
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}

/// A review's content, top-down like SwiftUI's.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Records what the view asks of its popover.
/// A popover that opens without a window and, like an animated `NSPopover`, tells its delegate it closed on a
/// later turn of the run loop.
private final class LateClosingPopover: NSPopover {
    private var open = false

    override var isShown: Bool { open }

    override func show(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge) {
        open = true
    }

    override func close() {
        guard open else { return }
        DispatchQueue.main.async {
            self.open = false
            self.delegate?.popoverDidClose?(Notification(name: NSPopover.didCloseNotification, object: self))
        }
    }
}

private final class PopoverSpy: ChipPopoverPresenting {
    var shown: [(mention: Mention, rect: CGRect, hover: Bool)] = []
    var leftChip = 0
    var closed = 0
    var onShow: () -> Void = {}

    func show(_ mention: Mention, relativeTo rect: CGRect, of view: NSView, hover: Bool) {
        shown.append((mention, rect, hover))
        onShow()
    }

    func pointerLeftChip() { leftChip += 1 }
    func close() { closed += 1 }
}
