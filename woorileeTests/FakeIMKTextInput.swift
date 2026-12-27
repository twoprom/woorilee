// Test double implementing IMKTextInput for unit tests.
//     Copyright (C) 2026 Seungjin Lee.

import AppKit
import InputMethodKit

final class FakeIMKTextInput: NSObject, IMKTextInput {
    struct InsertCall: Equatable {
        let text: String
        let replacementRange: NSRange
    }

    struct MarkCall: Equatable {
        let text: String
        let selectionRange: NSRange
        let replacementRange: NSRange
    }

    private(set) var insertCalls: [InsertCall] = []
    private(set) var markCalls: [MarkCall] = []
    var stubbedMarkedRange: NSRange = NSRange(location: NSNotFound, length: 0)
    var stubbedSelectedRange: NSRange = NSRange(location: 0, length: 0)
    /// Stub for `firstRect(forCharacterRange:actualRange:)`. Returns `.zero` by default.
    var firstRectHandler: ((NSRange) -> NSRect)?
    /// Stub for the line-height rectangle out-param of `attributes(forCharacterIndex:)`.
    var lineHeightRectHandler: ((Int) -> NSRect)?
    /// Stub for `attributedSubstring(from:)` (R1b document-context fetch). `nil` by default —
    /// every pre-existing test's behavior is unaffected; tests that need document text set this.
    var attributedSubstringHandler: ((NSRange) -> NSAttributedString?)?

    /// Stub for `bundleIdentifier()`. `nil` by default.
    var stubbedBundleIdentifier: String?
    /// When true, `insertText` advances `stubbedSelectedRange` to the end of the inserted text
    /// (like a real text view). Off by default so existing tests are unaffected.
    var autoAdvanceSelectionOnInsert = false
    /// Called after each `insertText`, to simulate hosts that move the caret in unusual ways.
    var onInsert: (() -> Void)?

    func insertText(_ string: Any!, replacementRange: NSRange) {
        let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        insertCalls.append(InsertCall(text: text, replacementRange: replacementRange))
        if autoAdvanceSelectionOnInsert {
            let start = replacementRange.location != NSNotFound ? replacementRange.location : stubbedSelectedRange.location
            stubbedSelectedRange = NSRange(location: start + (text as NSString).length, length: 0)
        }
        onInsert?()
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        markCalls.append(
            MarkCall(text: text, selectionRange: selectionRange, replacementRange: replacementRange)
        )
        if text.isEmpty {
            stubbedMarkedRange = NSRange(location: NSNotFound, length: 0)
        } else {
            let location: Int
            if replacementRange.location != NSNotFound {
                location = replacementRange.location
            } else if stubbedMarkedRange.location != NSNotFound {
                location = stubbedMarkedRange.location
            } else {
                location = stubbedSelectedRange.location == NSNotFound ? 0 : stubbedSelectedRange.location
            }
            stubbedMarkedRange = NSRange(location: location, length: (text as NSString).length)
        }
    }

    func selectedRange() -> NSRange { stubbedSelectedRange }
    func markedRange() -> NSRange { stubbedMarkedRange }
    func attributedSubstring(from range: NSRange) -> NSAttributedString? {
        attributedSubstringHandler?(range)
    }
    func length() -> Int { 0 }
    func characterIndex(
        for point: NSPoint,
        tracking: IMKLocationToOffsetMappingMode,
        inMarkedRange: UnsafeMutablePointer<ObjCBool>?
    ) -> Int { NSNotFound }
    func attributes(
        forCharacterIndex index: Int,
        lineHeightRectangle: UnsafeMutablePointer<NSRect>?
    ) -> [AnyHashable: Any]? {
        guard let rect = lineHeightRectHandler?(index) else {
            return nil
        }
        lineHeightRectangle?.pointee = rect
        return [:]
    }
    func validAttributesForMarkedText() -> [Any]? { nil }
    func overrideKeyboard(withKeyboardNamed name: String?) {}
    func selectMode(_ modeIdentifier: String?) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String? { stubbedBundleIdentifier }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
    func uniqueClientIdentifierString() -> String? { nil }
    func string(from range: NSRange, actualRange: NSRangePointer?) -> String? { nil }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = aRange
        return firstRectHandler?(aRange) ?? .zero
    }
}
