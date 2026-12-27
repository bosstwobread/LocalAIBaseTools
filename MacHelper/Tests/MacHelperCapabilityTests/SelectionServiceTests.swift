import XCTest
@testable import MacHelperCapabilities

/// Synthetic observations only. No event monitors, AX queries, real windows,
/// keyboard events, clipboard operations or AI providers are involved.
@MainActor
final class SelectionServiceTests: XCTestCase {
    private let sample = TextSelection(text: "come with", sourcePID: ProcessInfo.processInfo.processIdentifier,
                                       rangeLocation: 10, rangeLength: 9, bounds: CGRect(x: 5, y: 2, width: 84, height: 20))

    func testReadOnlySnapshotRejectsStaleForeignAndUnprovedEdits() async throws {
        let service: any SelectionService = SelectionMonitor()
        let foreign: any SelectionService = SelectionMonitor()
        let captured = await service.capture(.init(original: sample, acceptPromotion: { _ in false }))
        let original = try XCTUnwrap(captured)
        let context = SelectionRevalidationContext(allowsReplacement: false, allowsPaste: true, isCurrent: { true })
        let request = SelectionRevalidationRequest(original: original, context: context)
        let wrongOwner = await foreign.revalidate(request)
        XCTAssertNil(wrongOwner)
        let staleContext = SelectionRevalidationContext(allowsReplacement: true, allowsPaste: true, isCurrent: { false })
        let stale = await service.revalidate(.init(original: original, context: staleContext))
        XCTAssertNil(stale)
        let valid = await service.revalidate(request)
        let readOnly = try XCTUnwrap(valid)
        XCTAssertEqual(readOnly.input, CapabilitySelectionInput(text: sample.text))
        XCTAssertEqual(readOnly.text, readOnly.input.text)
        XCTAssertEqual(readOnly.sentence, readOnly.input.sentence)
        XCTAssertFalse(readOnly.canApply)
        do {
            _ = try await service.apply(.init(original: readOnly, replacement: "test", context: .init(isCurrent: { true })))
            XCTFail("Read-only snapshots must not be editable")
        } catch is CancellationError {}
        var copied = sample
        copied.isClipboardOnly = true
        let noGesture = await service.capture(.init(original: copied, acceptPromotion: { _ in true }))
        XCTAssertNil(noGesture)
    }

    func testObservedSelectionOpensToolbarAndWaitsForActionBeforeCaptureAndPreview() async {
        let monitor = MonitorFixture()
        let panels = PanelsFixture()
        let capability = SelectionActionCapability(monitor: monitor, panels: panels)
        let completed = expectation(description: "Synthetic preview completed")
        panels.didFinish = { completed.fulfill() }
        capability.setActions([.init(identifier: "read", title: "Read") { input, progress in
            XCTAssertEqual(input.text, "come with")
            progress(.init(text: "part"))
            return .init(text: "done")
        }])
        capability.start()
        monitor.observer?.onRead?(.selection(sample))
        XCTAssertEqual(panels.anchor, sample.bounds)
        XCTAssertTrue(panels.phases.isEmpty)
        XCTAssertTrue(monitor.calls.isEmpty)
        panels.onPerformAction?("read")
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(monitor.calls, ["capture", "revalidate"])
        XCTAssertEqual(panels.phases, ["loading", "part", "done"])
        XCTAssertFalse(panels.isToolbarVisible)
        monitor.observer?.onToolbarDismiss?()
        XCTAssertEqual(panels.phases.last, "done", "A modifier must not hide a result")
        panels.onApply?("test")
        XCTAssertEqual(monitor.calls, ["capture", "revalidate"])
        capability.stop()
        XCTAssertNil(monitor.observer)
        XCTAssertTrue(panels.phases.isEmpty)
    }

    private final class MonitorFixture: SelectionService {
        var observer: SelectionObservationRequest?
        var calls: [String] = []
        let source = SelectionMonitor()
        func startAutomatic(_ request: SelectionObservationRequest) -> Bool { observer = request; return true }
        func stopAutomatic() { observer = nil }
        func capture(_ request: SelectionCaptureRequest) async -> SelectionSnapshot? {
            calls.append("capture")
            return await source.capture(request)
        }
        func revalidate(_ request: SelectionRevalidationRequest) async -> SelectionSnapshot? {
            calls.append("revalidate")
            return await source.revalidate(request)
        }
        func apply(_ request: SelectionApplyRequest) async throws -> SelectionReplacementOutcome {
            calls.append("apply")
            throw CancellationError()
        }
    }

    private final class PanelsFixture: MacSelectionPanels {
        var onPerform: (() -> Void)?
        var onPerformAction: ((String) -> Void)?
        var onApply: ((String) -> Void)?
        var onDismiss: (() -> Void)?
        var anchor: CGRect?
        var isToolbarVisible: Bool { anchor != nil }
        var isInteractingWithOverlay: Bool { false }
        var phases: [String] = []
        var didFinish: (() -> Void)?
        func contains(_ point: CGPoint) -> Bool { false }
        func setActions(_ actions: [(identifier: String, title: String, systemSymbolName: String)]) {}
        func setToolTitle(_ value: String) {}
        func refreshToolbar(near anchor: CGRect, adjustment: SelectionToolbarAdjustment?) {}
        func showToolbar(_ request: SelectionToolbarRequest) { anchor = request.anchor }
        func dismissToolbar() { anchor = nil }
        func hide() { dismissToolbar(); phases.removeAll() }
        func showPreview(_ request: SelectionPreviewRequest) {
            dismissToolbar()
            switch request {
            case .loading: phases.append("loading")
            case .progress(let result, _): phases.append(result.text)
            case .result(let result, _): phases.append(result.text); didFinish?()
            case .failure: XCTFail("Unexpected failure"); didFinish?()
            }
        }
        func configureReplacement(allowed: Bool, available: Bool, usesMenuPaste: Bool) {
            XCTAssertFalse(allowed || available || usesMenuPaste)
        }
        func replacementFinished(_ outcome: SelectionReplacementOutcome) { XCTFail("Unexpected edit") }
        func replacementFailed(_ message: String) {}
    }
}
