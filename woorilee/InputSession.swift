// Per-client input session state and session cache.
//     Copyright (C) 2026 Seungjin Lee.

import Cocoa
import Foundation
import IMKSwift
import LibHangul

func inputUTF16Length(of text: String) -> Int {
    text.utf16.count
}

private func inputUCSCharsToString(_ chars: [UCSChar]) -> String {
    var text = ""
    text.unicodeScalars.append(contentsOf: chars.compactMap { UnicodeScalar($0) })

    let normalizedText = text.precomposedStringWithCanonicalMapping
    var convertedText = ""

    for scalar in normalizedText.unicodeScalars {
        let value = UCSChar(scalar.value)
        if inputIsCombiningHangulJamo(value),
           let compatibilityScalar = UnicodeScalar(HangulCharacter.jamoToCJamo(value)) {
            convertedText.unicodeScalars.append(compatibilityScalar)
        } else {
            convertedText.unicodeScalars.append(scalar)
        }
    }

    return convertedText
}

private func inputIsCombiningHangulJamo(_ value: UCSChar) -> Bool {
    (0x1100...0x11FF).contains(value)
}

struct InputRangeState {
    private(set) var compositionStartRange: NSRange?
    private(set) var currentMarkedRange: NSRange?
    private(set) var usesImplicitReplacementRange = false

    var markedTextRange: NSRange? {
        currentMarkedRange
    }

    var currentReplacementRange: NSRange {
        if let currentMarkedRange {
            return currentMarkedRange
        }

        if usesImplicitReplacementRange {
            return NSRange(location: NSNotFound, length: 0)
        }

        return compositionStartRange ?? NSRange(location: NSNotFound, length: 0)
    }

    var rangeHandlingDescription: String {
        if currentMarkedRange != nil {
            return "client-marked"
        }

        if usesImplicitReplacementRange {
            return "implicit"
        }

        if compositionStartRange != nil {
            return "initial-selection"
        }

        return "none"
    }

    mutating func beginCompositionIfNeeded(with selectedRange: NSRange) {
        guard compositionStartRange == nil, currentMarkedRange == nil, !usesImplicitReplacementRange else {
            return
        }

        guard selectedRange.location != NSNotFound else {
            compositionStartRange = NSRange(location: NSNotFound, length: 0)
            return
        }

        compositionStartRange = selectedRange
    }

    mutating func syncMarkedTextRange(clientRange: NSRange) {
        if clientRange.location != NSNotFound {
            currentMarkedRange = clientRange
            usesImplicitReplacementRange = false
            return
        }

        currentMarkedRange = nil
        usesImplicitReplacementRange = true
    }

    mutating func didInsertCommittedText(length: Int, replacedRange: NSRange) {
        guard replacedRange.location != NSNotFound else {
            compositionStartRange = nil
            currentMarkedRange = nil
            usesImplicitReplacementRange = true
            return
        }

        compositionStartRange = NSRange(location: replacedRange.location + length, length: 0)
        currentMarkedRange = nil
        usesImplicitReplacementRange = false
    }

    mutating func clearMarkedText() {
        guard let currentMarkedRange else {
            return
        }

        compositionStartRange = NSRange(location: currentMarkedRange.location, length: 0)
        self.currentMarkedRange = nil
        usesImplicitReplacementRange = false
    }

    mutating func finishComposition() {
        compositionStartRange = nil
        currentMarkedRange = nil
        usesImplicitReplacementRange = false
    }
}

/// 직접 조합이 문서에 쓴 기록 한 건. 호스트가 아직 이 쓰기를 반영하지 않았을 때 돌려줄 값을 담는다.
struct DirectCompositionWrite: Equatable {
    let selectionBefore: NSRange
    let preeditBefore: String
    let uptime: TimeInterval
}

struct PendingManualHanjaTrigger: Equatable {
    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags
    let armedAtUptime: TimeInterval
}

@MainActor
final class InputSessionCache {
    private static let cache = NSMapTable<AnyObject, InputSession>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: [.strongMemory]
    )

    static func session(for client: any IMKTextInput) -> InputSession {
        let key = client as AnyObject

        if let cached = cache.object(forKey: key) {
            return cached
        }

        let newSession = InputSession()
        cache.setObject(newSession, forKey: key)
        return newSession
    }
}

@MainActor
final class InputSession {
    private let hangul = LibHangul.createThreadSafeInputContext(keyboard: "2")
    private var rangeState = InputRangeState()
    private(set) var compositionMode: CompositionMode = .hangul
    private(set) var realtimeClauseState = RealtimeClauseState()
    private(set) var manualCandidateState: HanjaCandidatePanelState?
    private(set) var manualNoticeState: ManualHanjaNoticeState?
    private(set) var pendingManualReplacementRange: NSRange?
    private(set) var pendingManualLookupKey: String?
    /// WYSIWYG live-preview bookkeeping for the manual panel: the text currently written into the
    /// client over `pendingManualReplacementRange` by arrow-key browsing. `nil` = nothing applied
    /// yet (the document still shows the original source text).
    private(set) var manualLiveAppliedText: String?
    private(set) var pendingManualHanjaTrigger: PendingManualHanjaTrigger?
    private(set) var pendingManualHanjaNewlineSuppressionUptime: TimeInterval?
    private var manualHanjaNewlineSuppressionGeneration = 0
    /// R1a session vocabulary/selection-prior buffer (docs/plans/hanja-context-scaling-plan.md §6)
    /// — memory-only, survives across `reset()` (see `reset()`'s comment), never persisted or
    /// logged.
    private(set) var hanjaSessionContext = HanjaSessionContext()
    /// R1b (docs/plans/hanja-context-scaling-plan.md §6): content-morpheme features from the
    /// already-committed document text just before the cursor, fetched once per composition (see
    /// `documentContextFetchAttempted` below and `InputCompositionEngine.fetchDocumentContextIfNeeded`).
    /// Unlike `hanjaSessionContext`, this is cleared on `reset()`/`clearRealtimeClauseState()` — the
    /// cursor position changes across compositions, so a stale fetch would describe the wrong spot.
    /// Never Codable, never persisted, never logged (only the raw text is briefly held during
    /// fetch/analysis, in `InputCompositionEngine`, and discarded there).
    private(set) var documentContextFeatures: Set<String>?
    /// Guards the document-context fetch to (at most) once per composition: set the moment the
    /// fetch is ATTEMPTED, regardless of success, so a failed/empty fetch doesn't retry on every
    /// keystroke of the same composition.
    private(set) var documentContextFetchAttempted = false
    /// 비실시간 직접 조합: 밑줄(marked text) 없이 문서에 곧바로 쓰여 있는 미완성 음절의 문서 범위.
    /// non-nil이면 직접 조합이 진행 중이다.
    private(set) var directPreeditRange: NSRange?
    /// `directPreeditRange`에 마지막으로 쓴 텍스트.
    private(set) var directPreeditText = ""
    /// 호스트가 반영했는지 아직 확인되지 않은 직접 조합 쓰기(오래된 순). 메모리에만 두고 로그에 남기지 않는다.
    private(set) var unconfirmedDirectWrites: [DirectCompositionWrite] = []
    /// 이 클라이언트가 제자리 치환(replacementRange)을 지원하지 않음이 확인되면 true. `reset()`으로
    /// 지우지 않는다(`hanjaSessionContext`처럼 세션 객체 수명 동안 유지).
    private(set) var isDirectCompositionDisabled = false

    var isDirectComposing: Bool {
        directPreeditRange != nil
    }

    func setDirectPreedit(range: NSRange, text: String) {
        directPreeditRange = range
        directPreeditText = text
    }

    func clearDirectPreeditRange() {
        directPreeditRange = nil
        directPreeditText = ""
        unconfirmedDirectWrites.removeAll()
    }

    func recordDirectWrite(_ write: DirectCompositionWrite) {
        unconfirmedDirectWrites.append(write)
    }

    func confirmDirectWrites() {
        unconfirmedDirectWrites.removeAll()
    }

    func disableDirectComposition() {
        isDirectCompositionDisabled = true
    }

    var preeditText: String {
        inputUCSCharsToString(hangul.getPreeditString())
    }

    var hasPendingHangulText: Bool {
        !preeditText.isEmpty
    }

    var isRealtimeHanjaMode: Bool {
        compositionMode == .realtimeHanja
    }

    var hasRealtimeClause: Bool {
        !realtimeClauseState.isEmpty
    }

    var realtimeDisplayText: String {
        realtimeClauseState.previewClauseText
    }

    var committedText: String {
        inputUCSCharsToString(hangul.getCommitString())
    }

    var markedTextRange: NSRange? {
        rangeState.markedTextRange
    }

    var currentReplacementRange: NSRange {
        rangeState.currentReplacementRange
    }

    var rangeHandlingDescription: String {
        rangeState.rangeHandlingDescription
    }

    var isShowingManualCandidates: Bool {
        manualCandidateState != nil
    }

    var isShowingManualNotice: Bool {
        manualNoticeState != nil
    }

    var isShowingManualPanel: Bool {
        manualCandidateState != nil || manualNoticeState != nil
    }

    var isShowingRealtimeCandidates: Bool {
        realtimeClauseState.candidateState != nil
    }

    var realtimeCandidateState: HanjaCandidatePanelState? {
        realtimeClauseState.candidateState
    }

    var selectedRealtimeSegment: HanjaSegment? {
        realtimeClauseState.selectedSegment
    }

    /// Immutable snapshot for the ranker (R1a/R1b — docs/plans/hanja-context-scaling-plan.md §6).
    /// `nil` whenever BOTH the session buffer and the document-context fetch are empty, so every
    /// caller's existing `?? [:]` / `.map` fallback reproduces pre-R1a behavior exactly. When
    /// `documentContextFeatures` is nil/empty this returns `hanjaSessionContext.scoringInputs`
    /// (or nil) completely unchanged — R1b is a pure addition, never a behavior change on its own.
    /// Otherwise `vocabularyFeatures` is the Set union of the session buffer's vocabulary and the
    /// document-context features (selectionPriors are untouched — R1b has no selection axis).
    var sessionScoringInputs: HanjaSessionScoringInputs? {
        let bufferScoring = hanjaSessionContext.isEmpty ? nil : hanjaSessionContext.scoringInputs

        guard let documentContextFeatures, !documentContextFeatures.isEmpty else {
            return bufferScoring
        }

        return HanjaSessionScoringInputs(
            vocabularyFeatures: (bufferScoring?.vocabularyFeatures ?? []).union(documentContextFeatures),
            selectionPriors: bufferScoring?.selectionPriors ?? [:],
            isEmpty: false
        )
    }

    /// R1b: marks the document-context fetch as attempted for the current composition, regardless
    /// of outcome (see `documentContextFetchAttempted`'s doc).
    func markDocumentContextFetchAttempted() {
        documentContextFetchAttempted = true
    }

    /// R1b: records the analyzed document-context features. Empty input normalizes to `nil` (same
    /// "empty means absent" convention as the rest of the session-scoring types).
    func setDocumentContextFeatures(_ features: [String]) {
        documentContextFeatures = features.isEmpty ? nil : Set(features)
    }

    func process(_ char: Character) -> Bool {
        hangul.process(char)
    }

    func backspace() -> Bool {
        hangul.backspace()
    }

    func flushText() -> String {
        inputUCSCharsToString(hangul.flush())
    }

    func beginCompositionIfNeeded(with selectedRange: NSRange) {
        rangeState.beginCompositionIfNeeded(with: selectedRange)
    }

    func syncMarkedTextRange(clientRange: NSRange) {
        rangeState.syncMarkedTextRange(clientRange: clientRange)
    }

    func didInsertCommittedText(length: Int, replacedRange: NSRange) {
        rangeState.didInsertCommittedText(length: length, replacedRange: replacedRange)
    }

    func clearMarkedText() {
        rangeState.clearMarkedText()
    }

    func finishComposition() {
        rangeState.finishComposition()
    }

    func beginRealtimeClauseIfNeeded() {
        if compositionMode != .realtimeHanja {
            compositionMode = .realtimeHanja
            realtimeClauseState = RealtimeClauseState()
        }

        refreshRealtimePreviewText()
    }

    func appendCommittedTextToRealtimeClause(_ text: String) {
        beginRealtimeClauseIfNeeded()
        realtimeClauseState.rawClauseText += text
        syncRealtimeTailPreedit()
    }

    func appendRawTextToRealtimeClause(_ text: String) {
        beginRealtimeClauseIfNeeded()
        realtimeClauseState.rawClauseText += text
        syncRealtimeTailPreedit()
    }

    func appendSpaceToRealtimeClause() {
        appendRawTextToRealtimeClause(" ")
    }

    func syncRealtimeTailPreedit() {
        guard compositionMode == .realtimeHanja else {
            return
        }

        realtimeClauseState.tailPreedit = preeditText
        refreshRealtimePreviewText()
    }

    func updateRealtimeAnalysis(segments: [HanjaSegment], clauseContentFeatures: [String]? = nil) {
        guard compositionMode == .realtimeHanja else {
            return
        }

        realtimeClauseState.updateAnalysis(segments: segments, clauseContentFeatures: clauseContentFeatures)
    }

    /// R1a commit hook (docs/plans/hanja-context-scaling-plan.md §6): records the just-committed
    /// clause's stable content-morpheme features and explicitly selected candidates into the
    /// session buffer. Automatic previews must not become strong selection priors. Must be called BEFORE `reset()` — it
    /// reads `realtimeClauseState`, which `reset()` clears.
    func recordRealtimeCommitToSessionContext() {
        guard compositionMode == .realtimeHanja else {
            return
        }

        let features = realtimeClauseState.clauseContentFeatures
        let selections = realtimeClauseState.pendingUsageEvents.map {
            (reading: $0.lookupKey, value: $0.value)
        }
        hanjaSessionContext.recordCommittedClause(features: features, selections: selections)
    }

    /// Manual-panel confirmation records a Hanja pick or clears the reading's stale prior when
    /// the user keeps Hangul. Cancellation never calls this hook.
    func recordManualHanjaSelectionToSessionContext(reading: String, value: String) {
        hanjaSessionContext.recordManualSelection(reading: reading, value: value)
    }

    @discardableResult
    func moveRealtimeSegmentSelection(by delta: Int, wraps: Bool = false) -> Bool {
        guard compositionMode == .realtimeHanja else {
            return false
        }

        return realtimeClauseState.moveSelectedSegment(by: delta, wraps: wraps)
    }

    /// 첫 호출이면 현재 분절로 수동 경계 오버레이를 seed 하고, 포커스 span의 오른쪽 경계를
    /// delta 글자만큼 이동한다(일본어 IME식 문절 신축).
    @discardableResult
    func adjustRealtimeSegmentBoundary(byCharacters delta: Int) -> Bool {
        guard compositionMode == .realtimeHanja else {
            return false
        }

        realtimeClauseState.seedManualBoundariesIfNeeded()
        return realtimeClauseState.adjustFocusedBoundary(byCharacters: delta)
    }

    /// 조합 중인 한글(tailPreedit)을 clause로 flush 해 신축 대상 소스를 안정 grapheme으로 고정한다
    /// (Space 경로와 동일한 안정화).
    func flushPendingHangulIntoRealtimeClause() {
        guard compositionMode == .realtimeHanja else {
            return
        }

        if hasPendingHangulText {
            let flushed = flushText()
            if !flushed.isEmpty {
                appendCommittedTextToRealtimeClause(flushed)
            }
        }

        syncRealtimeTailPreedit()
    }

    /// 소스 편집 시 수동 경계 오버레이를 버리고 Kiwi 자동 분절로 복귀한다.
    func clearManualSegmentation() {
        guard compositionMode == .realtimeHanja else {
            return
        }

        realtimeClauseState.clearManualSegmentation()
    }

    func setRealtimeCandidateState(_ state: HanjaCandidatePanelState) {
        guard compositionMode == .realtimeHanja else {
            return
        }

        realtimeClauseState.setCandidateState(state)
    }

    func updateRealtimeCandidateState(_ update: (inout HanjaCandidatePanelState) -> Void) {
        guard compositionMode == .realtimeHanja else {
            return
        }

        realtimeClauseState.updateCandidateState(update)
    }

    func clearRealtimeCandidateState() {
        realtimeClauseState.clearCandidateState()
    }

    @discardableResult
    func applyRealtimeCandidateSelection(_ candidate: HanjaCandidate) -> Bool {
        guard compositionMode == .realtimeHanja else {
            return false
        }

        return realtimeClauseState.applyCandidateSelection(candidate)
    }

    @discardableResult
    func applyRealtimeHangulFallbackForSelectedSegment(keepingCandidateState: Bool = false) -> Bool {
        guard compositionMode == .realtimeHanja else {
            return false
        }

        return realtimeClauseState.applyHangulFallbackForSelectedSegment(keepingCandidateState: keepingCandidateState)
    }

    func drainPendingRealtimeUsageEvents() -> [PendingHanjaUsageEvent] {
        let events = realtimeClauseState.pendingUsageEvents
        realtimeClauseState.pendingUsageEvents = []
        return events
    }

    @discardableResult
    func deleteLastRealtimeRawCharacter() -> Bool {
        guard compositionMode == .realtimeHanja,
              !realtimeClauseState.rawClauseText.isEmpty
        else {
            return false
        }

        realtimeClauseState.rawClauseText.removeLast()
        syncRealtimeTailPreedit()
        if realtimeClauseState.isEmpty {
            compositionMode = .hangul
        }
        return true
    }

    func clearRealtimeClauseState() {
        realtimeClauseState = RealtimeClauseState()
        // R1b: the cursor position is about to change (or this clause is being abandoned), so a
        // fetch taken at the old position is no longer valid — see documentContextFeatures's doc.
        documentContextFeatures = nil
        documentContextFetchAttempted = false
        if compositionMode == .realtimeHanja {
            compositionMode = .hangul
        }
    }

    func setManualCandidateState(_ state: HanjaCandidatePanelState, lookupKey: String) {
        compositionMode = .manualHanja
        manualCandidateState = state
        manualNoticeState = nil
        pendingManualReplacementRange = state.mode.manualReplacementRange
        pendingManualLookupKey = lookupKey
    }

    func updateManualCandidateState(_ update: (inout HanjaCandidatePanelState) -> Void) {
        guard var state = manualCandidateState else {
            return
        }

        update(&state)
        manualCandidateState = state
    }

    /// Records a WYSIWYG live-preview replacement: `text` is now what the client shows over the
    /// manual replacement range, whose length is updated to match so subsequent replacements (and
    /// the mouse-click selection path) target the correct span.
    func recordManualLivePreview(text: String) {
        guard let range = pendingManualReplacementRange else {
            return
        }

        manualLiveAppliedText = text
        pendingManualReplacementRange = NSRange(location: range.location, length: inputUTF16Length(of: text))
    }

    func setManualNoticeState(_ state: ManualHanjaNoticeState) {
        compositionMode = .manualHanja
        manualCandidateState = nil
        manualNoticeState = state
        pendingManualReplacementRange = nil
        pendingManualLookupKey = nil
    }

    func clearManualCandidateState() {
        clearManualPanelState()
    }

    func clearManualPanelState() {
        manualCandidateState = nil
        manualNoticeState = nil
        pendingManualReplacementRange = nil
        pendingManualLookupKey = nil
        manualLiveAppliedText = nil
        if compositionMode == .manualHanja {
            compositionMode = .hangul
        }
    }

    func armManualHanjaTrigger(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        pendingManualHanjaTrigger = PendingManualHanjaTrigger(
            keyCode: keyCode,
            modifiers: modifiers,
            armedAtUptime: uptime
        )
    }

    func consumeManualHanjaTriggerIfArmedForNewline(
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        maxAge: TimeInterval = 1.0
    ) -> PendingManualHanjaTrigger? {
        guard let pendingManualHanjaTrigger else {
            return nil
        }

        self.pendingManualHanjaTrigger = nil
        guard nowUptime - pendingManualHanjaTrigger.armedAtUptime <= maxAge else {
            return nil
        }

        return pendingManualHanjaTrigger
    }

    func clearManualHanjaTrigger() {
        pendingManualHanjaTrigger = nil
    }

    func suppressNextManualHanjaNewline(
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        manualHanjaNewlineSuppressionGeneration += 1
        let generation = manualHanjaNewlineSuppressionGeneration
        pendingManualHanjaNewlineSuppressionUptime = uptime
        DispatchQueue.main.async { [weak self] in
            self?.clearManualHanjaNewlineSuppressionIfUnchanged(generation: generation)
        }
    }

    func consumeManualHanjaNewlineSuppressionIfNeeded(
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        maxAge: TimeInterval = 0.5
    ) -> Bool {
        guard let pendingManualHanjaNewlineSuppressionUptime else {
            return false
        }

        guard nowUptime - pendingManualHanjaNewlineSuppressionUptime <= maxAge else {
            clearManualHanjaNewlineSuppression()
            return false
        }

        return true
    }

    func clearManualHanjaNewlineSuppression() {
        manualHanjaNewlineSuppressionGeneration += 1
        pendingManualHanjaNewlineSuppressionUptime = nil
    }

    private func clearManualHanjaNewlineSuppressionIfUnchanged(generation: Int) {
        guard manualHanjaNewlineSuppressionGeneration == generation else {
            return
        }

        pendingManualHanjaNewlineSuppressionUptime = nil
    }

    func resetHangulState() {
        hangul.reset()
    }

    func reset() {
        hangul.reset()
        rangeState.finishComposition()
        clearDirectPreeditRange()
        compositionMode = .hangul
        realtimeClauseState = RealtimeClauseState()
        clearManualPanelState()
        clearManualHanjaTrigger()
        clearManualHanjaNewlineSuppression()
        // R1b: cleared on every reset (unlike hanjaSessionContext below) — the next composition
        // starts at a different cursor position, so the fetch must run again there.
        documentContextFeatures = nil
        documentContextFetchAttempted = false
        // hanjaSessionContext is intentionally NOT reset here: reset() runs on every commit, but
        // the R1a session vocabulary/selection buffer must survive across clauses for the whole
        // client session (docs/plans/hanja-context-scaling-plan.md §6).
    }

    private func refreshRealtimePreviewText() {
        realtimeClauseState.refreshPreviewText()
    }
}
