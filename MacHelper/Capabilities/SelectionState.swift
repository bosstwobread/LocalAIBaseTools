import Foundation
import NaturalLanguage
import MacHelper

/// Text selected by the user, with an optional bounded sentence captured only
/// for a selected word or short phrase. The sentence is context, never replacement text.
public struct CapabilitySelectionInput: Equatable, Sendable {
    public let text: String
    public let sentence: String?

    public init(text: String, sentence: String? = nil) {
        self.text = text
        self.sentence = sentence
    }
}

/// Pure UTF-16 range planning/extraction. AX offsets are UTF-16 code units,
/// which differ from Swift Character offsets around emoji and combining marks.
enum SelectionSentenceContext {
    static let maximumUTF16 = HostLimits.sentenceUTF16
    static let maximumUTF8 = HostLimits.sentenceUTF8

    static func isWordOrShortPhrase(_ selected: String) -> Bool { wordCount(in: selected) != nil }

    private static func wordCount(in selected: String) -> Int? {
        let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf16.count <= HostLimits.phraseUTF16 else { return nil }
        let words = trimmed.unicodeScalars.split { $0.value == 0x09 || $0.properties.generalCategory == .spaceSeparator }
        guard (1...5).contains(words.count), words.allSatisfy({ isLexicalWord(String($0)) }) else { return nil }
        return words.count
    }

    private static func isLexicalWord(_ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        let connectors: Set<UInt32> = [0x27, 0x2019, 0x02BC, 0x2D, 0x2010, 0x2011]
        var hasLetter = false
        var afterConnector = true
        for scalar in scalars {
            if connectors.contains(scalar.value) {
                guard !afterConnector else { return false }
                afterConnector = true
                continue
            }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
                hasLetter = true; afterConnector = false
            case .decimalNumber, .letterNumber, .otherNumber:
                afterConnector = false
            case .nonspacingMark, .spacingMark, .enclosingMark:
                guard !afterConnector else { return false }
            default: return false
            }
        }
        guard hasLetter, !afterConnector else { return false }
        let spacelessScript = scalars.contains {
            (0x3400...0x9FFF).contains($0.value) || (0x20000...0x2FA1F).contains($0.value) ||
            (0x3040...0x30FF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) ||
            (0x0E00...0x0EFF).contains($0.value) || (0x1000...0x109F).contains($0.value) || (0x1780...0x17FF).contains($0.value)
        }
        if spacelessScript {
            guard word.count <= 8 else { return false }
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = word
            var ranges: [Range<String.Index>] = []
            tokenizer.enumerateTokens(in: word.startIndex..<word.endIndex) { range, _ in
                ranges.append(range)
                return ranges.count < 2
            }
            guard ranges.count == 1, ranges[0] == (word.startIndex..<word.endIndex) else { return false }
        }
        return true
    }

    static func window(selection: NSRange, documentUTF16Length: Int) -> NSRange? {
        guard selection.location >= 0, selection.length > 0, selection.length <= maximumUTF16,
              documentUTF16Length >= 0, selection.location <= documentUTF16Length,
              selection.length <= documentUTF16Length - selection.location else { return nil }
        let margin = (maximumUTF16 - selection.length) / 2
        let start = max(0, selection.location - margin)
        let length = min(maximumUTF16, documentUTF16Length - start)
        return NSRange(location: start, length: length)
    }

    static func sentence(selected: String, selection: NSRange, windowText: String,
                         windowRange: NSRange, documentUTF16Length: Int) -> String? {
        guard let words = wordCount(in: selected), windowRange.location >= 0, windowRange.length <= maximumUTF16,
              windowText.utf16.count == windowRange.length, windowRange.location <= documentUTF16Length,
              windowRange.length <= documentUTF16Length - windowRange.location,
              selection.location >= windowRange.location,
              selection.length == selected.utf16.count,
              selection.location - windowRange.location <= windowRange.length,
              selection.length <= windowRange.length - (selection.location - windowRange.location) else { return nil }
        let text = windowText as NSString
        let relative = NSRange(location: selection.location - windowRange.location, length: selection.length)
        guard text.substring(with: relative).utf16.elementsEqual(selected.utf16) else { return nil }
        let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = (selected as NSString).range(of: trimmed, options: .literal)
        let selectedRange = NSRange(location: relative.location + offset.location, length: offset.length)
        var result: String?
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: [.bySentences, .substringNotRequired]) { _, range, enclosing, stop in
            guard selectedRange.location >= range.location, NSMaxRange(selectedRange) <= NSMaxRange(range) else { return }
            stop.pointee = true
            // A tokenizer labels edge fragments as sentences too. Accept those
            // only at a verified document edge, never at our clipped window edge.
            let clippedLeft = enclosing.location == 0 || text.substring(to: range.location).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let clippedRight = NSMaxRange(enclosing) == text.length || text.substring(from: NSMaxRange(range)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard !clippedLeft || windowRange.location == 0,
                  !clippedRight || NSMaxRange(windowRange) == documentUTF16Length else { return }
            if words > 1 {
                // Selecting all the words in a sentence (with or without its
                // punctuation) should translate the selection just once.
                let before = NSRange(location: range.location, length: selectedRange.location - range.location)
                let after = NSRange(location: NSMaxRange(selectedRange), length: NSMaxRange(range) - NSMaxRange(selectedRange))
                guard text.rangeOfCharacter(from: .alphanumerics, options: [], range: before).location != NSNotFound ||
                      text.rangeOfCharacter(from: .alphanumerics, options: [], range: after).location != NSNotFound else { return }
            }
            result = boundedSentence(text.substring(with: range), selected: selected)
        }
        return result
    }

    static func boundedSentence(_ sentence: String, selected: String, reportedUTF16Length: Int? = nil) -> String? {
        if let reportedUTF16Length, reportedUTF16Length != sentence.utf16.count { return nil }
        let result = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isWordOrShortPhrase(selected), !result.isEmpty, result.utf16.count <= maximumUTF16,
              result.utf8.count <= maximumUTF8, !result.contains("\0"), result.contains(trimmed) else { return nil }
        return result
    }

    static func readBoundedSentence(selected: String, reportedUTF16Length: Int, read: () -> String?) -> String? {
        guard isWordOrShortPhrase(selected), reportedUTF16Length > 0, reportedUTF16Length <= maximumUTF16,
              let text = read() else { return nil }
        return boundedSentence(text, selected: selected, reportedUTF16Length: reportedUTF16Length)
    }
}

struct TextSelection: Equatable, Sendable {
    let text: String
    let sourcePID: Int32
    let rangeLocation: Int
    let rangeLength: Int
    /// AppKit global coordinates, in screen points.
    let bounds: CGRect
    var accessibilityOrigin: AccessibilitySelectionOrigin? = nil
    /// Copy fallback proves readable content, never an editable numeric span.
    var isClipboardOnly = false
    /// Idle toolbar geometry is separate from the selection and result anchor.
    var toolbarAdjustment: SelectionToolbarAdjustment? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sourcePID == rhs.sourcePID && lhs.rangeLocation == rhs.rangeLocation && lhs.rangeLength == rhs.rangeLength &&
            lhs.bounds == rhs.bounds && lhs.text.utf16.elementsEqual(rhs.text.utf16) &&
            lhs.accessibilityOrigin == rhs.accessibilityOrigin && lhs.isClipboardOnly == rhs.isClipboardOnly
    }
}

/// Selection changes invalidate every in-flight result, including repeated text
/// selected in a different app or at a different location.
struct SelectionState {
    private(set) var selection: TextSelection?
    private(set) var generation: UInt64 = 0
    private(set) var dismissed = false
    private(set) var retainsAppliedPreview = false

    @discardableResult
    mutating func observe(_ value: TextSelection?) -> Bool {
        guard value != selection else {
            // Refresh read-only provenance without cancelling an operation
            // when the same control/selection was proved via another route.
            selection = value
            return false
        }
        generation &+= 1
        selection = value
        // AX can briefly return no selection, cached text, or different fallback
        // bounds after an ordinary click. Observations invalidate old work but
        // cannot undo a dismissal; only an explicit selection gesture can.
        return true
    }

    mutating func dismiss() {
        generation &+= 1
        dismissed = true
        retainsAppliedPreview = false
    }

    /// A setter may clear or move its selection asynchronously. Keep the final
    /// preview/Copy through those polling updates; a deliberate gesture or
    /// outside dismissal ends this retention, without permitting another Apply.
    mutating func retainPreviewAfterApply() { retainsAppliedPreview = true }

    /// Refresh independent proof for the same action without treating it as
    /// another user selection or cancelling the operation that requested it.
    mutating func promoteAXProof(from original: TextSelection, to candidate: TextSelection,
                                contextIsCurrent: Bool) -> Bool {
        guard !dismissed, selection == original,
              let verified = SelectionPromotion.verifiedAXSelection(from: original,
                  candidate: candidate, contextIsCurrent: contextIsCurrent) else { return false }
        selection = verified
        return true
    }

    /// Only real selection gestures rearm a dismissed selection. Timer reads,
    /// geometry changes, and intermittent AX availability cannot bring it back.
    mutating func rearmAfterSelectionGesture() {
        guard dismissed else { return }
        generation &+= 1
        selection = nil
        dismissed = false
    }

    var canTranslate: Bool { selection != nil && !dismissed }

    func acceptsResult(for token: UInt64) -> Bool {
        canTranslate && token == generation
    }
}

enum FloatingGeometry {
    private static let screenPadding: CGFloat = 6

    /// AX uses a top-left origin on the main screen; AppKit uses bottom-left.
    /// Other displays may have negative x/y, so never use the union's height.
    static func appKitRect(fromAccessibility rect: CGRect, mainScreenTop: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: mainScreenTop - rect.maxY, width: rect.width, height: rect.height)
    }

    static func screen(for anchor: CGRect, visibleFrames: [CGRect]) -> CGRect? {
        let center = CGPoint(x: anchor.midX, y: anchor.midY)
        if let containing = visibleFrames.first(where: { $0.contains(center) }) { return containing }
        return visibleFrames.max { lhs, rhs in
            intersectionArea(lhs, anchor) < intersectionArea(rhs, anchor)
        }
    }

    static func frame(size: CGSize, near anchor: CGRect, in visibleFrame: CGRect, gap: CGFloat = 7) -> CGRect {
        let inset = visibleFrame.insetBy(dx: screenPadding, dy: screenPadding)
        let width = min(size.width, max(1, inset.width))
        let height = min(size.height, max(1, inset.height))
        let above = anchor.maxY + gap
        let below = anchor.minY - gap - height
        let aboveRoom = inset.maxY - anchor.maxY - gap
        let belowRoom = anchor.minY - inset.minY - gap
        let preferredY = aboveRoom >= height || aboveRoom >= belowRoom ? above : below
        return CGRect(
            x: clamp(anchor.minX, lower: inset.minX, upper: inset.maxX - width),
            y: clamp(preferredY, lower: inset.minY, upper: inset.maxY - height),
            width: width, height: height
        )
    }

    static func toolbarFrame(size: CGSize, near anchor: CGRect, in screen: CGRect,
                             adjustment: SelectionToolbarAdjustment?, gap: CGFloat = 7) -> CGRect {
        let baseline = frame(size: size, near: anchor, in: screen, gap: gap)
        guard let adjustment else { return baseline }
        let pointer = adjustment.pointerY
        let band = adjustment.occupiedY
        let distanceLimit: CGFloat = 32
        let screenArea = screen.insetBy(dx: screenPadding, dy: screenPadding)
        let lower = max(screenArea.minY, pointer - distanceLimit - baseline.height)
        let upper = min(screenArea.maxY - baseline.height, pointer + distanceLimit)
        guard lower <= upper else { return baseline }

        func score(_ y: CGFloat) -> (CGFloat, CGFloat, CGFloat) {
            let top = y + baseline.height
            let overlap = max(0, min(top, band.upperBound + gap) - max(y, band.lowerBound - gap))
            let distance = max(y - pointer, pointer - top, 0)
            return (overlap, distance, abs(y - baseline.minY))
        }
        if (lower...upper).contains(baseline.minY), score(baseline.minY).0 == 0 { return baseline }
        let pointerAnchor = CGRect(x: baseline.minX, y: pointer, width: 1, height: 1)
        let nearPointerY = frame(size: baseline.size, near: pointerAnchor, in: screen, gap: gap).minY
        // If there is no clear side nearby, prefer the least overlap while
        // staying within reach of the pointer.
        let positions = [band.upperBound + gap, band.lowerBound - gap - baseline.height, nearPointerY]
            .map { clamp($0, lower: lower, upper: upper) }
        let y = positions.min { score($0) < score($1) } ?? baseline.minY
        return baseline.offsetBy(dx: 0, dy: y - baseline.minY)
    }

    static func resultFrame(size: CGSize, near anchor: CGRect, replacing toolbar: CGRect,
                            occupiedY: ClosedRange<CGFloat>, in screen: CGRect, gap: CGFloat = 7) -> CGRect {
        let selection = CGRect(x: anchor.minX, y: occupiedY.lowerBound, width: anchor.width,
                               height: occupiedY.upperBound - occupiedY.lowerBound)
        var result = frame(size: size, near: selection, in: screen, gap: gap)
        let above = toolbar.midY >= selection.midY
        let alignedY = above ? toolbar.minY : toolbar.maxY - result.height
        let aboveY = selection.maxY + gap
        let belowY = selection.minY - gap - result.height
        let screenArea = screen.insetBy(dx: screenPadding, dy: screenPadding)
        let positions = above ? [alignedY, aboveY, belowY] : [alignedY, belowY, aboveY]
        if let y = positions.first(where: { $0 >= screenArea.minY && $0 + result.height <= screenArea.maxY }) {
            result.origin.y = y
        }
        return result
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let overlap = a.intersection(b)
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }

    private static func clamp(_ value: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
        min(max(value, lower), max(lower, upper))
    }
}
