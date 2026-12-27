// Generated from Shared/host-services.json. Do not edit.
// Regenerate with python3 scripts/generate-host-services.py
import Foundation
import MacHelper

@MainActor
protocol SelectionSnapshotFields {
    var text: String { get }
    var sentence: String? { get }
    var canApply: Bool { get }
}
extension SelectionSnapshot: SelectionSnapshotFields {}

@MainActor
protocol SelectionRevalidationRequestFields {
    var original: SelectionSnapshot { get }
}
extension SelectionRevalidationRequest: SelectionRevalidationRequestFields {}

@MainActor
protocol SelectionApplyRequestFields {
    var original: SelectionSnapshot { get }
    var replacement: String { get }
}
extension SelectionApplyRequest: SelectionApplyRequestFields {}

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
