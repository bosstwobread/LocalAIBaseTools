// Generated from Shared/host-services.json. Do not edit.
// Regenerate with python3 scripts/generate-host-services.py
import Foundation
import MacHelper

public enum SelectionReplacementOutcome: String, Codable, CaseIterable, Sendable {
    case confirmed, unverified, changedByEditor, pasteRequested, rejected
}

public struct CapabilitySelectionInput: Equatable, Sendable {
    public let text: String
    public let sentence: String?

    public init(text: String, sentence: String? = nil) {
        self.text = text
        self.sentence = sentence
    }
}

public struct CapabilityTranslationResult: Equatable, Sendable {
    public let text: String
    public let model: String?
    public let title: String?

    public init(text: String, model: String? = nil, title: String? = nil) {
        self.text = text
        self.model = model
        self.title = title
    }
}

@MainActor
struct SelectionRevalidationRequest {
    let original: SelectionSnapshot
    let context: SelectionRevalidationContext
}

@MainActor
struct SelectionApplyRequest {
    let original: SelectionSnapshot
    let replacement: String
    let context: SelectionApplyContext
}

@MainActor
protocol SelectionSnapshotFields {
    var text: String { get }
    var sentence: String? { get }
    var canApply: Bool { get }
    var input: CapabilitySelectionInput { get }
}
extension SelectionSnapshot: SelectionSnapshotFields {}

@MainActor
protocol SelectionService: AnyObject {
    func startAutomatic(_ request: SelectionObservationRequest) -> Bool
    func stopAutomatic()
    func capture(_ request: SelectionCaptureRequest) async -> SelectionSnapshot?
    func revalidate(_ request: SelectionRevalidationRequest) async -> SelectionSnapshot?
    func apply(_ request: SelectionApplyRequest) async throws -> SelectionReplacementOutcome
}

@MainActor
protocol SelectionPresentation: AnyObject {
    func showToolbar(_ request: SelectionToolbarRequest)
    func dismissToolbar()
    func showPreview(_ request: SelectionPreviewRequest)
}
