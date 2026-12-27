// Marked-text and replacement-range bookkeeping for IMKTextInput.
//     Copyright (C) 2026 Seungjin Lee.

import Cocoa
import IMKSwift

func inputDebugRangeString(_ range: NSRange) -> String {
    "{loc=\(range.location), len=\(range.length)}"
}

func inputMarkedAttributedString(_ text: String) -> NSAttributedString {
    NSAttributedString(string: text, attributes: [.underlineStyle: 0])
}

func inputRealtimeMarkedAttributedString(_ state: RealtimeClauseState) -> NSAttributedString {
    let attributedString = NSMutableAttributedString(
        string: state.previewClauseText,
        attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue]
    )
    guard let selectedRange = state.displayRangeForSelectedSegment(),
          selectedRange.length > 0
    else {
        return attributedString
    }

    attributedString.addAttributes(
        [
            .underlineStyle: NSUnderlineStyle.thick.rawValue,
            .backgroundColor: NSColor.selectedTextBackgroundColor.withAlphaComponent(0.18),
        ],
        range: selectedRange
    )

    return attributedString
}

/// Sentence-boundary characters used by `documentContextWindow(from:)` to find where the last two
/// complete sentences begin. Mirrors `RealtimeClauseAutoCommitPolicy`'s ASCII sentence enders plus
/// the full-width Korean/CJK equivalents (`。？！`) that plain `.`/`?`/`!` don't cover in Korean text.
private let documentContextSentenceBoundaryCharacters: Set<Character> = [".", "?", "!", "\n", "。", "？", "！"]

/// R1b pure truncation (docs/plans/hanja-context-scaling-plan.md §6, unit-tested standalone by
/// `DocumentContextFetchTests`): refines a raw pre-cursor text window down to at most the last two
/// complete sentences plus the trailing (incomplete, right-before-cursor) fragment. "마지막 2개
/// 문장 경계" is read here as "the boundary that starts those last two sentences" — everything
/// strictly before it is cut. Fewer than 3 boundary characters in the window means there's nothing
/// meaningful to cut (the window already holds at most ~2 sentences), so the whole (capped) window
/// is kept as-is.
///
/// Independently re-caps to `InputCompositionEngine.documentContextWindowMaxUTF16Length` UTF-16
/// units by keeping the TRAILING units (closest to the cursor) — the caller's fetch range is
/// already capped, but this function is exercised standalone in tests with arbitrary input. The
/// re-cap snaps forward to the nearest valid grapheme boundary so a surrogate pair (or combining
/// cluster) is never split.
func documentContextWindow(from text: String) -> String {
    let capped = documentContextCapToTrailingUTF16Units(
        of: text, maxLength: InputCompositionEngine.documentContextWindowMaxUTF16Length
    )
    guard !capped.isEmpty else {
        return capped
    }

    var boundaryEndIndices: [String.Index] = []
    var cursor = capped.startIndex
    while cursor < capped.endIndex {
        if documentContextSentenceBoundaryCharacters.contains(capped[cursor]) {
            boundaryEndIndices.append(capped.index(after: cursor))
        }
        cursor = capped.index(after: cursor)
    }

    guard boundaryEndIndices.count >= 3 else {
        return capped
    }

    let cutIndex = boundaryEndIndices[boundaryEndIndices.count - 3]
    return String(capped[cutIndex...])
}

/// Keeps the trailing `maxLength` UTF-16 units of `text` (or all of it if already shorter),
/// snapping the cut point FORWARD to the nearest character (grapheme cluster) boundary so a
/// surrogate pair is never split in half.
private func documentContextCapToTrailingUTF16Units(of text: String, maxLength: Int) -> String {
    guard text.utf16.count > maxLength else {
        return text
    }

    let utf16View = text.utf16
    var cutUTF16Index = utf16View.index(utf16View.endIndex, offsetBy: -maxLength)
    while cutUTF16Index < utf16View.endIndex, cutUTF16Index.samePosition(in: text) == nil {
        cutUTF16Index = utf16View.index(after: cutUTF16Index)
    }
    guard let stringIndex = cutUTF16Index.samePosition(in: text) else {
        return text
    }
    return String(text[stringIndex...])
}

struct InputCompositionEngine {
    /// R1b (docs/plans/hanja-context-scaling-plan.md §6): max UTF-16 length of the pre-cursor
    /// document-context fetch window. Shared by `fetchDocumentContextIfNeeded` (the fetch range)
    /// and `documentContextWindow(from:)` (its own independent re-cap for unit testing).
    static let documentContextWindowMaxUTF16Length = 200

    let client: any IMKTextInput
    let session: InputSession
    let analyzeRealtimeClause: (String, Int, HanjaSessionScoringInputs?) -> RealtimeClauseAnalysis
    let analyzeManualClause: (String, [Int]) -> [HanjaSegment]
    var rankManualClause: ([HanjaSegment], [HanjaSegment], HanjaSessionScoringInputs?) -> [HanjaSegment] = { segments, _, _ in segments }
    /// R1b: analyzes the document-context fetch window into content-morpheme features (same
    /// feature space as `analyzeRealtimeClause`'s clause features). Defaults to "no features" so
    /// call sites that predate R1b (only test helpers today) don't need to be touched. `var` (not
    /// `let`) so the default is actually overridable via the memberwise init — a `let` stored
    /// property with an inline default is fixed and excluded from the synthesized init entirely.
    var analyzeDocumentContext: (String) -> [String] = { _ in [] }
    let flushRealtimeUsageEvents: ([PendingHanjaUsageEvent]) -> Void
    let updateComposition: () -> Void
    let debugLog: (String) -> Void
    /// R1b test-injection point: production defers the document-context Kiwi analysis to the next
    /// run-loop turn via `DispatchQueue.main.async` so it never blocks the current keystroke's
    /// response (see `fetchDocumentContextIfNeeded`'s doc); tests inject an immediate-execution
    /// closure so `documentContextFeatures` is observable synchronously within the same test. `var`
    /// for the same memberwise-init-default reason as `analyzeDocumentContext` above.
    var scheduleDocumentContextAnalysis: (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }
    /// 직접 조합의 반영 지연 판정에 쓰는 시계. 테스트에서 시간을 주입한다.
    var currentUptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    func updateDisplay() {
        if session.isRealtimeHanjaMode {
            updateRealtimeDisplay()
            return
        }

        let preeditText = session.preeditText

        if preeditText.isEmpty {
            clearMarkedText()
            session.finishComposition()
        } else {
            session.beginCompositionIfNeeded(with: client.selectedRange())
            updateComposition()
            let clientMarkedRange = client.markedRange()
            session.syncMarkedTextRange(clientRange: clientMarkedRange)
            debugLog(
                "update preeditLength=\(preeditText.utf16.count) selected=\(inputDebugRangeString(client.selectedRange())) clientMarked=\(inputDebugRangeString(clientMarkedRange)) sessionReplacement=\(inputDebugRangeString(session.currentReplacementRange)) mode=\(session.rangeHandlingDescription)"
            )
        }
    }

    /// replacementRange를 무시하는 터미널 계열. 직접 조합을 쓰지 않는다.
    static let directCompositionExcludedBundleIdentifiers: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "org.alacritty",
        "io.alacritty",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
    ]

    func canUseDirectComposition() -> Bool {
        if session.isDirectCompositionDisabled {
            return false
        }

        if let bundleIdentifier = client.bundleIdentifier(),
           Self.directCompositionExcludedBundleIdentifiers.contains(bundleIdentifier) {
            return false
        }

        return client.selectedRange().location != NSNotFound
    }

    /// 비동기 호스트가 직전 쓰기를 `selectedRange`/`attributedSubstring`에 반영할 때까지 기다려 주는 시간.
    static let directWriteLagTolerance: TimeInterval = 0.5

    private enum DirectPreeditStatus {
        case intact
        /// 호스트가 방금 쓴 내용을 아직 반영하지 않았다. 추적 중인 범위를 믿고 조합을 이어 간다.
        case lagging
        /// 허용 시간이 지나도록 캐럿이 쓰기 전 위치에 머물러 있다. 캐럿을 알려 주지 않는 호스트로 본다.
        case unresponsive
        case moved
    }

    /// 직접 조합 범위 바로 뒤에 캐럿이 있고(가능하면 문서 내용도 preedit과 같은지) 확인한다.
    /// 빠르게 입력하면 호스트가 쓰기 전의 캐럿이나 내용을 돌려줄 수 있으므로, 우리가 쓰기 직전에 있던
    /// 값과 같으면 사용자가 캐럿을 옮긴 것과 구분한다.
    private func directPreeditStatus() -> DirectPreeditStatus {
        guard let range = session.directPreeditRange else {
            return .moved
        }

        let selected = client.selectedRange()
        guard selected == NSRange(location: range.location + range.length, length: 0) else {
            guard let write = session.unconfirmedDirectWrites.last(where: { $0.selectionBefore == selected }) else {
                return .moved
            }
            return isWithinLagTolerance(write) ? .lagging : .unresponsive
        }

        // 빈 문자열은 nil과 마찬가지로 내용을 알 수 없다는 뜻으로 본다.
        guard let content = client.attributedSubstring(from: range)?.string,
              !content.isEmpty,
              content != session.preeditText
        else {
            return .intact
        }

        let isPreviousContent = session.unconfirmedDirectWrites.contains {
            $0.preeditBefore == content && isWithinLagTolerance($0)
        }
        return isPreviousContent ? .lagging : .moved
    }

    private func isWithinLagTolerance(_ write: DirectCompositionWrite) -> Bool {
        currentUptime() - write.uptime <= Self.directWriteLagTolerance
    }

    /// 사용자가 캐럿을 옮기거나 문서가 바뀌어 직접 조합 범위가 낡았으면 포기한다. 문서에 있는 텍스트는
    /// 사실상 확정된 것으로 둔다. 로그에는 범위/길이만 남긴다.
    func abandonDirectCompositionIfStale() {
        guard session.isDirectComposing else {
            return
        }

        let status = directPreeditStatus()
        switch status {
        case .intact:
            session.confirmDirectWrites()
            return
        case .lagging:
            debugLog("directLag unconfirmedWrites=\(session.unconfirmedDirectWrites.count)")
            return
        case .unresponsive:
            session.disableDirectComposition()
        case .moved:
            break
        }

        debugLog(
            "directAbandon status=\(status) range=\(inputDebugRangeString(session.directPreeditRange ?? NSRange(location: NSNotFound, length: 0))) selected=\(inputDebugRangeString(client.selectedRange())) preeditLength=\(session.preeditText.utf16.count)"
        )
        session.resetHangulState()
        session.clearDirectPreeditRange()
    }

    /// `session.process` / `session.backspace` 성공 직후 호출한다. libhangul의 commit 문자열은
    /// `getCommitString()` 호출 시 비워지므로(소비형) 여기서 한 번만 읽어 이번 호출분만 삽입한다.
    func applyDirectHangulUpdate(initialSelection: NSRange) {
        let committed = session.committedText
        let preedit = session.preeditText
        let text = committed + preedit
        let replacement = session.directPreeditRange ?? Self.replacementRange(forSelection: initialSelection)

        guard replacement.location != NSNotFound else {
            client.insertText(text, replacementRange: replacement)
            session.disableDirectComposition()
            session.resetHangulState()
            session.clearDirectPreeditRange()
            return
        }

        debugLog(
            "directInsert textLength=\(text.utf16.count) preeditLength=\(preedit.utf16.count) replacement=\(inputDebugRangeString(replacement))"
        )
        session.recordDirectWrite(
            DirectCompositionWrite(
                selectionBefore: session.directPreeditRange.map {
                    NSRange(location: $0.location + $0.length, length: 0)
                } ?? replacement,
                preeditBefore: session.directPreeditText,
                uptime: currentUptime()
            )
        )
        client.insertText(text, replacementRange: replacement)

        guard !preedit.isEmpty else {
            session.clearDirectPreeditRange()
            return
        }

        let newRange = NSRange(
            location: replacement.location + inputUTF16Length(of: committed),
            length: inputUTF16Length(of: preedit)
        )
        session.setDirectPreedit(range: newRange, text: preedit)

        // 쓰기 전 캐럿이 그대로 돌아오면 지연일 수 있으므로 다음 키에서 다시 판정한다.
        let selected = client.selectedRange()
        if selected != NSRange(location: newRange.location + newRange.length, length: 0),
           !session.unconfirmedDirectWrites.contains(where: { $0.selectionBefore == selected }) {
            debugLog(
                "directDisable selected=\(inputDebugRangeString(selected)) expectedEnd=\(newRange.location + newRange.length)"
            )
            session.disableDirectComposition()
            session.resetHangulState()
            session.clearDirectPreeditRange()
        }
    }

    func clearMarkedText() {
        if let markedRange = effectiveMarkedRange() {
            client.setMarkedText(
                "",
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: markedRange
            )
        }

        if let textClient = client as? any NSTextInputClient, textClient.hasMarkedText() {
            textClient.unmarkText()
        }

        session.clearMarkedText()
    }

    func insertCommittedTextIfNeeded() {
        let committed = session.committedText
        guard !committed.isEmpty else {
            return
        }

        if session.isRealtimeHanjaMode {
            session.appendCommittedTextToRealtimeClause(committed)
            debugLog("appendRealtimeCommitted textLength=\(committed.utf16.count) displayLength=\(session.realtimeDisplayText.utf16.count)")
            return
        }

        let replacementRange = effectiveReplacementRange()
        debugLog(
            "insertCommitted textLength=\(committed.utf16.count) replacement=\(inputDebugRangeString(replacementRange)) marked=\(inputDebugRangeString(client.markedRange())) selected=\(inputDebugRangeString(client.selectedRange()))"
        )
        client.insertText(committed, replacementRange: replacementRange)
        session.didInsertCommittedText(length: inputUTF16Length(of: committed), replacedRange: replacementRange)
    }

    func commitCurrentComposition() {
        if session.isRealtimeHanjaMode {
            commitRealtimeComposition()
            return
        }

        if session.isDirectComposing {
            // 미완성 음절이 이미 문서에 쓰여 있다. 아무것도 삽입하지 않고 상태만 정리한다.
            session.reset()
            return
        }

        var textToCommit = session.committedText
        let flushed = session.flushText()
        if !flushed.isEmpty {
            textToCommit += flushed
        }

        if textToCommit.isEmpty {
            clearMarkedText()
        } else {
            let replacementRange = effectiveReplacementRange()
            debugLog(
                "commit textLength=\(textToCommit.utf16.count) replacement=\(inputDebugRangeString(replacementRange)) marked=\(inputDebugRangeString(client.markedRange())) selected=\(inputDebugRangeString(client.selectedRange()))"
            )
            client.insertText(textToCommit, replacementRange: replacementRange)
        }

        session.reset()
    }

    func cancelRealtimeComposition() {
        guard session.isRealtimeHanjaMode else {
            clearMarkedText()
            session.reset()
            return
        }

        debugLog(
            "cancelRealtime displayLength=\(session.realtimeDisplayText.utf16.count) marked=\(inputDebugRangeString(client.markedRange())) selected=\(inputDebugRangeString(client.selectedRange()))"
        )
        session.resetHangulState()
        clearMarkedText()
        session.clearRealtimeClauseState()
        session.finishComposition()
    }

    /// 실시간 절을 미리보기(자동 한자)가 아닌 한글 원문 그대로 확정한다. Option+Return 수동 변환이
    /// 수동 모드와 같은 문서 기준 대상 추출을 하도록 그 직전에 쓴다. 확정한 것은 한자 선택이 아니므로
    /// 실시간 사용 기록·세션 선택 prior는 남기지 않는다.
    func commitRealtimeSourceText() {
        guard session.isRealtimeHanjaMode else {
            commitCurrentComposition()
            return
        }

        let flushed = session.flushText()
        if !flushed.isEmpty {
            session.appendCommittedTextToRealtimeClause(flushed)
        } else {
            session.syncRealtimeTailPreedit()
        }

        let state = session.realtimeClauseState
        let textToCommit = state.rawClauseText + state.tailPreedit
        if textToCommit.isEmpty {
            clearMarkedText()
            session.reset()
            return
        }

        let replacementRange = effectiveReplacementRange()
        debugLog(
            "commitRealtimeSource textLength=\(textToCommit.utf16.count) replacement=\(inputDebugRangeString(replacementRange)) marked=\(inputDebugRangeString(client.markedRange())) selected=\(inputDebugRangeString(client.selectedRange()))"
        )
        client.insertText(textToCommit, replacementRange: replacementRange)
        session.reset()
    }

    func insertSpace() {
        client.insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    static func replacementRange(forSelection selectedRange: NSRange) -> NSRange {
        guard selectedRange.location != NSNotFound else {
            return NSRange(location: NSNotFound, length: 0)
        }

        return selectedRange
    }

    private func effectiveMarkedRange() -> NSRange? {
        if let markedRange = session.markedTextRange {
            return markedRange
        }

        guard let textClient = client as? any NSTextInputClient else {
            return nil
        }

        let markedRange = textClient.markedRange()
        guard markedRange.location != NSNotFound else {
            return nil
        }

        return markedRange
    }

    private func effectiveReplacementRange() -> NSRange {
        effectiveMarkedRange() ?? session.currentReplacementRange
    }

    /// R1b (docs/plans/hanja-context-scaling-plan.md §6): once per composition, fetches the
    /// already-committed document text just before the cursor and folds it into the session
    /// ranking context — so even a freshly-started session (process restart / client switch, no
    /// `hanjaSessionContext` history yet) gets SOME context from text the user already wrote.
    ///
    /// Client IPC (`selectedRange`/`attributedSubstring`) happens SYNCHRONOUSLY here, at the very
    /// top of `updateRealtimeDisplay()` — before any `setMarkedText` call this composition — since
    /// the cursor position is only meaningful at this instant, and marked text would otherwise
    /// contaminate what "before the cursor" means. Kiwi analysis of the fetched (already-truncated)
    /// text is deferred via `scheduleDocumentContextAnalysis` (production: `DispatchQueue.main.async`)
    /// so it never blocks the current keystroke's response — `session.sessionScoringInputs` only
    /// reflects it starting the NEXT keystroke. Kiwi remains main-thread-only (no background queue).
    ///
    /// Every step fails quietly (NSNotFound / location 0 / nil / empty substring / empty truncated
    /// window) — no exception, no retry; `InputSession.sessionScoringInputs` already degrades to
    /// session-buffer-only when `documentContextFeatures` stays nil, so this function itself needs
    /// no explicit fallback logic beyond returning early.
    ///
    /// Privacy (docs/plans/hanja-context-scaling-plan.md §1 common rules): the fetched text is held
    /// only in this function's and the scheduled closure's local scope, long enough to truncate and
    /// analyze, then discarded — only the resulting `[String]` features are stored. The `debugLog`
    /// below is numbers-only (elapsed µs, character/feature counts) — never the text or features.
    func fetchDocumentContextIfNeeded() {
        guard session.isRealtimeHanjaMode, !session.documentContextFetchAttempted else {
            return
        }
        session.markDocumentContextFetchAttempted()

        let fetchStart = DispatchTime.now()
        let selectedRange = client.selectedRange()
        guard selectedRange.location != NSNotFound, selectedRange.location > 0 else {
            return
        }

        let windowStart = max(0, selectedRange.location - Self.documentContextWindowMaxUTF16Length)
        let windowRange = NSRange(location: windowStart, length: selectedRange.location - windowStart)
        guard windowRange.length > 0,
              let attributedText = client.attributedSubstring(from: windowRange),
              !attributedText.string.isEmpty
        else {
            return
        }

        let windowText = documentContextWindow(from: attributedText.string)
        guard !windowText.isEmpty else {
            return
        }

        let fetchElapsedMicroseconds = Double(DispatchTime.now().uptimeNanoseconds - fetchStart.uptimeNanoseconds) / 1000.0
        let characterCount = windowText.utf16.count

        scheduleDocumentContextAnalysis {
            let analyzeStart = DispatchTime.now()
            let features = analyzeDocumentContext(windowText)
            let analyzeElapsedMicroseconds = Double(DispatchTime.now().uptimeNanoseconds - analyzeStart.uptimeNanoseconds) / 1000.0
            session.setDocumentContextFeatures(features)
            debugLog(
                "documentContext fetch=\(String(format: "%.1f", fetchElapsedMicroseconds))µs analyze=\(String(format: "%.1f", analyzeElapsedMicroseconds))µs chars=\(characterCount) features=\(features.count)"
            )
        }
    }

    private func updateRealtimeDisplay() {
        fetchDocumentContextIfNeeded()
        session.syncRealtimeTailPreedit()
        updateRealtimeAnalysis()
        let displayText = session.realtimeDisplayText

        if displayText.isEmpty {
            clearMarkedText()
            session.clearRealtimeClauseState()
            session.finishComposition()
            return
        }

        session.beginCompositionIfNeeded(with: client.selectedRange())
        updateComposition()
        let clientMarkedRange = client.markedRange()
        session.syncMarkedTextRange(clientRange: clientMarkedRange)
        debugLog(
            "updateRealtime displayLength=\(displayText.utf16.count) selected=\(inputDebugRangeString(client.selectedRange())) clientMarked=\(inputDebugRangeString(clientMarkedRange)) sessionReplacement=\(inputDebugRangeString(session.currentReplacementRange)) mode=\(session.rangeHandlingDescription)"
        )
    }

    private func commitRealtimeComposition() {
        let flushed = session.flushText()
        if !flushed.isEmpty {
            session.appendCommittedTextToRealtimeClause(flushed)
        } else {
            session.syncRealtimeTailPreedit()
        }
        updateRealtimeAnalysis()

        let textToCommit = session.realtimeDisplayText
        if textToCommit.isEmpty {
            clearMarkedText()
            session.reset()
            return
        }

        let replacementRange = effectiveReplacementRange()
        debugLog(
            "commitRealtime textLength=\(textToCommit.utf16.count) replacement=\(inputDebugRangeString(replacementRange)) marked=\(inputDebugRangeString(client.markedRange())) selected=\(inputDebugRangeString(client.selectedRange()))"
        )
        client.insertText(textToCommit, replacementRange: replacementRange)
        // R1a (docs/plans/hanja-context-scaling-plan.md §6): must run BEFORE session.reset() below
        // — it reads realtimeClauseState, which reset() clears.
        session.recordRealtimeCommitToSessionContext()
        flushRealtimeUsageEvents(session.drainPendingRealtimeUsageEvents())
        session.reset()
    }

    private func updateRealtimeAnalysis() {
        let state = session.realtimeClauseState
        let sourceText = state.rawClauseText + state.tailPreedit
        guard !sourceText.isEmpty else {
            return
        }

        // 수동 경계 오버레이가 있으면 재분석이 그것을 존중한다(Kiwi 재분절 중단).
        if let boundaries = state.manualBoundaries {
            let segments = analyzeManualClause(sourceText, boundaries)
            session.updateRealtimeAnalysis(segments: rankManualClause(segments, state.automaticContextSegments, session.sessionScoringInputs))
        } else {
            // tailPreedit is still-composing (uncommitted) — its offset is passed through so the
            // context-feature axis can ignore tokens overlapping it (see KiwiAnalysisService.
            // analyzeClause's composingTailStart doc). Segmentation still uses the full sourceText.
            let composingTailStart = inputUTF16Length(of: state.rawClauseText)
            let analysis = analyzeRealtimeClause(sourceText, composingTailStart, session.sessionScoringInputs)
            session.updateRealtimeAnalysis(segments: analysis.segments, clauseContentFeatures: analysis.clauseContentFeatures)
        }
    }
}
