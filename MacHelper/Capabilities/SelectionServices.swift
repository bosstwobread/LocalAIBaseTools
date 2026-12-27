import Foundation

/// Mac-only observation callbacks. Capturing for an action starts with the
/// selection already observed for that gesture, never a new global read.
struct SelectionObservationRequest {
    var onRead: ((SelectionReadResult) -> Void)?
    var onDismiss: (() -> Void)?
    var onToolbarDismiss: (() -> Void)?
    var onFrontApplicationChange: (() -> Void)?
    var onPermissionChange: ((Bool) -> Void)?
    var onSelectionGesture: ((Bool) -> Void)?
    var shouldIgnoreOutsideClick: ((CGPoint) -> Bool)?
    var isInteractingWithOverlay: (() -> Bool)?
}

struct SelectionCaptureRequest {
    let original: TextSelection
    let acceptPromotion: @MainActor (TextSelection) -> Bool
}

struct SelectionRevalidationRequest {
    let original: SelectionSnapshot
    let allowsReplacement: Bool
    let allowsPaste: Bool
    let isCurrent: @MainActor () -> Bool
}

struct SelectionApplyRequest {
    let original: SelectionSnapshot
    let replacement: String
    let isCurrent: @MainActor () -> Bool
}

/// Only input crosses the extension boundary. A snapshot without edit proof
/// can still be translated, previewed and copied.
@MainActor
final class SelectionSnapshot {
    let selection: TextSelection
    let input: CapabilitySelectionInput
    var text: String { input.text }
    var sentence: String? { input.sentence }
    fileprivate weak var owner: SelectionMonitor?
    fileprivate enum Target {
        case exact(AccessibilitySelectionEditTarget)
        case menu(SelectionMenuPasteTarget, original: TextSelection, context: UInt64)
    }
    fileprivate var target: Target?

    fileprivate init(selection: TextSelection, input: CapabilitySelectionInput, owner: SelectionMonitor, target: Target?) {
        self.selection = selection
        self.input = input
        self.owner = owner
        self.target = target
    }

    var canApply: Bool {
        guard let owner, let target else { return false }
        if case let .menu(_, original, context) = target {
            return owner.isCurrentMenuPasteSelection(original, context: context)
        }
        return true
    }

    var usesMenuPaste: Bool {
        if case .menu = target { return true }
        return false
    }
}

extension SelectionMonitor: SelectionService {
    func capture(_ request: SelectionCaptureRequest) async -> SelectionSnapshot? {
        guard !Task.isCancelled, let selection = await recoverAXProof(for: request.original, accept: request.acceptPromotion),
              !Task.isCancelled else { return nil }
        return SelectionSnapshot(selection: selection, input: .init(text: selection.text), owner: self, target: nil)
    }

    func revalidate(_ request: SelectionRevalidationRequest) async -> SelectionSnapshot? {
        guard request.original.owner === self, request.isCurrent() else { return nil }
        let selection = request.original.selection
        var target: SelectionSnapshot.Target?
        if request.allowsReplacement {
            if let exact = AccessibilitySelectionEditTarget.capture(selection, allowsPaste: request.allowsPaste) {
                target = .exact(exact)
            } else if request.allowsPaste, selection.isClipboardOnly {
                let menu = await menuPasteTarget(for: selection)
                guard request.isCurrent() else { return nil }
                if let menu { target = .menu(menu.target, original: selection, context: menu.context) }
            }
        }
        let input = await input(for: selection)
        guard request.isCurrent() else { return nil }
        return SelectionSnapshot(selection: selection, input: input, owner: self, target: target)
    }

    func apply(_ request: SelectionApplyRequest) async throws -> SelectionReplacementOutcome {
        guard request.original.owner === self, let target = request.original.target,
              request.isCurrent() else { throw CancellationError() }
        // Consume proof before any OS operation, including an ambiguous write.
        request.original.target = nil
        switch target {
        case .exact(let exact):
            return try await SelectionApplyPreflight.perform(isCurrent: request.isCurrent) {
                try exact.replace(with: request.replacement, validateInvocation: request.isCurrent)
            }
        case let .menu(menu, original, context):
            return try menu.paste(request.replacement, originalText: original.text) {
                request.isCurrent() && self.isCurrentMenuPasteSelection(original, context: context)
            }
        }
    }
}
