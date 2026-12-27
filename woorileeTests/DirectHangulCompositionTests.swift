// Tests for direct (unmarked) Hangul composition in non-realtime mode.
//     Copyright (C) 2026 Seungjin Lee.

import AppKit
import XCTest
@testable import woorilee

@MainActor
final class DirectHangulCompositionTests: XCTestCase {
    private final class Clock {
        var uptime: TimeInterval = 100
    }

    @MainActor
    private struct Harness {
        let clock: Clock
        let client: FakeIMKTextInput
        let session: InputSession
        let engine: InputCompositionEngine

        /// Mirrors InputController.handleTextInput's direct branch.
        @discardableResult
        func type(_ char: Character) -> Bool {
            engine.abandonDirectCompositionIfStale()
            let selected = client.selectedRange()
            guard session.process(char) else { return false }
            engine.applyDirectHangulUpdate(initialSelection: selected)
            return true
        }

        /// Mirrors InputController.handleBackspace's direct branch (true = handled by IME).
        func backspace() -> Bool {
            engine.abandonDirectCompositionIfStale()
            guard session.isDirectComposing else { return false }
            if session.backspace(), !session.preeditText.isEmpty {
                engine.applyDirectHangulUpdate(initialSelection: client.selectedRange())
                return true
            }
            session.resetHangulState()
            session.clearDirectPreeditRange()
            return false
        }
    }

    private func makeHarness(
        selected: NSRange = NSRange(location: 5, length: 0),
        autoAdvance: Bool = true
    ) -> Harness {
        let client = FakeIMKTextInput()
        client.stubbedSelectedRange = selected
        client.autoAdvanceSelectionOnInsert = autoAdvance
        let session = InputSession()
        let clock = Clock()
        var engine = InputCompositionEngine(
            client: client,
            session: session,
            analyzeRealtimeClause: { _, _, _ in RealtimeClauseAnalysis(segments: [], clauseContentFeatures: []) },
            analyzeManualClause: { _, _ in [] },
            flushRealtimeUsageEvents: { _ in },
            updateComposition: {},
            debugLog: { _ in }
        )
        engine.currentUptime = { clock.uptime }
        return Harness(clock: clock, client: client, session: session, engine: engine)
    }

    func testPreeditGrowsInPlaceWithoutMarkedText() {
        let h = makeHarness()
        h.type("g") // ㅎ
        h.type("k") // 하
        h.type("s") // 한

        XCTAssertEqual(h.client.insertCalls.map(\.text), ["ㅎ", "하", "한"])
        XCTAssertEqual(h.client.insertCalls[0].replacementRange, NSRange(location: 5, length: 0))
        XCTAssertEqual(h.client.insertCalls[1].replacementRange, NSRange(location: 5, length: 1))
        XCTAssertEqual(h.client.insertCalls[2].replacementRange, NSRange(location: 5, length: 1))
        XCTAssertTrue(h.client.markCalls.isEmpty)
        XCTAssertEqual(h.session.directPreeditRange, NSRange(location: 5, length: 1))
        XCTAssertTrue(h.session.isDirectComposing)
    }

    func testSyllableRolloverInsertsCommittedAndPreeditInOneCall() {
        let h = makeHarness()
        for c in "gks" { h.type(c) } // 한
        h.type("k") // ㄴ moves to the next syllable: 하 committed, 나 preedit

        XCTAssertEqual(h.client.insertCalls.last?.text, "하나")
        XCTAssertEqual(h.client.insertCalls.last?.replacementRange, NSRange(location: 5, length: 1))
        XCTAssertEqual(h.session.directPreeditRange, NSRange(location: 6, length: 1))
        XCTAssertEqual(h.client.stubbedSelectedRange, NSRange(location: 7, length: 0))
        XCTAssertTrue(h.client.markCalls.isEmpty)
    }

    func testHangulSequenceWritesGeulWithoutMarkedText() {
        let h = makeHarness()
        for c in "gksrmf" { h.type(c) } // 한글
        XCTAssertEqual(h.client.insertCalls.map(\.text), ["ㅎ", "하", "한", "한ㄱ", "그", "글"])
        XCTAssertEqual(h.client.insertCalls[3].replacementRange, NSRange(location: 5, length: 1))
        XCTAssertEqual(h.session.directPreeditRange, NSRange(location: 6, length: 1))
        XCTAssertTrue(h.client.markCalls.isEmpty)
    }

    func testRolloverWithCommittedSyllableShiftsPreeditRange() {
        let h = makeHarness()
        for c in "gks" { h.type(c) } // 한 (range 5,1)
        h.type("r") // ㄱ attached as jongseong? 한ㄱ is invalid -> committed 한, preedit ㄱ
        XCTAssertEqual(h.session.directPreeditRange, NSRange(location: 6, length: 1))
        XCTAssertEqual(h.client.stubbedSelectedRange, NSRange(location: 7, length: 0))
    }

    func testCommitResetsWithoutInserting() {
        let h = makeHarness()
        h.type("g")
        h.type("k")
        let insertCount = h.client.insertCalls.count

        h.engine.commitCurrentComposition()

        XCTAssertEqual(h.client.insertCalls.count, insertCount)
        XCTAssertTrue(h.client.markCalls.isEmpty)
        XCTAssertFalse(h.session.isDirectComposing)
        XCTAssertEqual(h.session.preeditText, "")
    }

    func testStaleCursorAbandonsAndStartsFreshAtNewSelection() {
        let h = makeHarness()
        h.type("g")
        h.type("k") // 하 at 5..6
        h.client.stubbedSelectedRange = NSRange(location: 2, length: 0) // user clicked elsewhere

        h.type("s") // ㄴ

        XCTAssertEqual(h.client.insertCalls.last?.text, "ㄴ")
        XCTAssertEqual(h.client.insertCalls.last?.replacementRange, NSRange(location: 2, length: 0))
        XCTAssertEqual(h.session.directPreeditRange, NSRange(location: 2, length: 1))
    }

    func testDocumentContentMismatchAbandons() {
        let h = makeHarness()
        h.type("g")
        h.type("k")
        h.client.attributedSubstringHandler = { _ in NSAttributedString(string: "X") }

        h.engine.abandonDirectCompositionIfStale()

        XCTAssertFalse(h.session.isDirectComposing)
        XCTAssertEqual(h.session.preeditText, "")
    }

    /// 빠른 입력에서 '감'이 'ㄱ마'가 되던 회귀: 호스트가 ㄱ을 쓰기 전의 캐럿을 돌려준다.
    func testLaggingCaretKeepsComposing() {
        let h = makeHarness(autoAdvance: false)
        h.type("r")
        h.clock.uptime += 0.03
        h.type("k")
        h.client.stubbedSelectedRange = NSRange(location: 6, length: 0) // 호스트가 따라잡음
        h.clock.uptime += 0.03
        h.type("a")

        XCTAssertEqual(h.client.insertCalls.map(\.text), ["ㄱ", "가", "감"])
        XCTAssertEqual(h.client.insertCalls.map(\.replacementRange), [
            NSRange(location: 5, length: 0),
            NSRange(location: 5, length: 1),
            NSRange(location: 5, length: 1),
        ])
        XCTAssertFalse(h.session.isDirectCompositionDisabled)
    }

    func testLaggingCaretAcrossSyllablesKeepsComposing() {
        let h = makeHarness(autoAdvance: false)
        for c in "rkskek" { // 가나다
            h.type(c)
            h.clock.uptime += 0.03
        }

        XCTAssertEqual(h.client.insertCalls.map(\.text), ["ㄱ", "가", "간", "가나", "낟", "나다"])
        XCTAssertEqual(h.session.directPreeditRange, NSRange(location: 7, length: 1))
    }

    func testLaggingCaretAfterReplacingSelectionKeepsComposing() {
        let h = makeHarness(selected: NSRange(location: 5, length: 3), autoAdvance: false)
        h.type("r")
        h.type("k")

        XCTAssertEqual(h.client.insertCalls.map(\.text), ["ㄱ", "가"])
        XCTAssertEqual(h.client.insertCalls.last?.replacementRange, NSRange(location: 5, length: 1))
    }

    func testLaggingDocumentContentKeepsComposing() {
        let h = makeHarness()
        h.type("r")
        h.client.attributedSubstringHandler = { _ in NSAttributedString(string: "ㄱ") }
        h.type("k") // 가를 썼지만 호스트는 아직 ㄱ을 돌려준다
        h.type("a")

        XCTAssertEqual(h.client.insertCalls.map(\.text), ["ㄱ", "가", "감"])
    }

    func testStaleDocumentContentAbandonsAfterTolerance() {
        let h = makeHarness()
        h.type("r")
        h.client.attributedSubstringHandler = { _ in NSAttributedString(string: "ㄱ") }
        h.type("k")
        h.clock.uptime += 1

        h.engine.abandonDirectCompositionIfStale()

        XCTAssertFalse(h.session.isDirectComposing)
        XCTAssertFalse(h.session.isDirectCompositionDisabled)
    }

    func testCaretMovedBackToStartAfterConfirmationAbandons() {
        let h = makeHarness()
        h.type("r")
        h.type("k") // 이 시점에 ㄱ의 반영이 확인된다
        h.client.stubbedSelectedRange = NSRange(location: 5, length: 0) // 사용자가 음절 앞을 클릭

        h.type("a")

        XCTAssertEqual(h.client.insertCalls.last?.text, "ㅁ")
        XCTAssertEqual(h.client.insertCalls.last?.replacementRange, NSRange(location: 5, length: 0))
        XCTAssertFalse(h.session.isDirectCompositionDisabled)
    }

    func testHostNeverUpdatingCaretDisablesDirectModeAfterTolerance() {
        let h = makeHarness(autoAdvance: false)
        h.type("g")
        XCTAssertTrue(h.session.isDirectComposing)
        h.clock.uptime += 1
        h.engine.abandonDirectCompositionIfStale()

        XCTAssertTrue(h.session.isDirectCompositionDisabled)
        XCTAssertFalse(h.session.isDirectComposing)
        XCTAssertEqual(h.session.preeditText, "")
        XCTAssertFalse(h.engine.canUseDirectComposition())
    }

    func testHostIgnoringReplacementRangeDisablesDirectMode() {
        let h = makeHarness()
        h.type("g")
        h.client.autoAdvanceSelectionOnInsert = false
        h.client.stubbedSelectedRange = NSRange(location: 6, length: 0)
        h.client.onInsert = { [client = h.client] in
            client.stubbedSelectedRange = NSRange(location: 7, length: 0) // 치환하지 않고 덧붙임
        }
        h.type("k")

        XCTAssertTrue(h.session.isDirectCompositionDisabled)
        XCTAssertFalse(h.session.isDirectComposing)
        XCTAssertEqual(h.session.preeditText, "")
        XCTAssertFalse(h.engine.canUseDirectComposition())
    }

    func testResetDoesNotClearDisabledFlag() {
        let h = makeHarness()
        h.session.disableDirectComposition()
        h.session.reset()
        XCTAssertTrue(h.session.isDirectCompositionDisabled)
    }

    func testExcludedBundleIdentifierAndNotFoundSelectionDisableDirect() {
        let h = makeHarness()
        XCTAssertTrue(h.engine.canUseDirectComposition())

        h.client.stubbedBundleIdentifier = "com.apple.Terminal"
        XCTAssertFalse(h.engine.canUseDirectComposition())

        h.client.stubbedBundleIdentifier = "com.apple.TextEdit"
        XCTAssertTrue(h.engine.canUseDirectComposition())

        h.client.stubbedSelectedRange = NSRange(location: NSNotFound, length: 0)
        XCTAssertFalse(h.engine.canUseDirectComposition())
    }

    func testBackspaceShrinksSyllableInPlace() {
        let h = makeHarness()
        for c in "gks" { h.type(c) } // 한

        XCTAssertTrue(h.backspace())

        XCTAssertEqual(h.client.insertCalls.last?.text, "하")
        XCTAssertEqual(h.client.insertCalls.last?.replacementRange, NSRange(location: 5, length: 1))
        XCTAssertEqual(h.session.directPreeditRange, NSRange(location: 5, length: 1))
    }

    func testBackspaceToEmptyClearsRangeAndLetsHostDelete() {
        let h = makeHarness()
        h.type("g") // ㅎ

        XCTAssertFalse(h.backspace())

        XCTAssertFalse(h.session.isDirectComposing)
        XCTAssertEqual(h.session.preeditText, "")
        XCTAssertEqual(h.client.insertCalls.map(\.text), ["ㅎ"])
    }
}
