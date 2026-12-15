import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import NotatorApp

@MainActor
final class PencilLatencySwitchAndRecordTests: XCTestCase {
    func testLaunchOverrideSavedChoiceAndPlatformFallback() {
        func mode(_ saved: String?, override: CanvasInputLoopMode? = nil,
                  pad: Bool = true, supported: Bool = true) -> CanvasInputLoopMode {
            .startupMode(override: override, saved: saved, isPad: pad, supportsUIUpdateLink: supported)
        }
        XCTAssertEqual(mode("unknown"), .uiUpdateLinkLowLatency)
        XCTAssertEqual(mode(nil, pad: false), .metalDisplayLink)
        XCTAssertEqual(mode(nil, supported: false), .metalDisplayLink)
        XCTAssertEqual(mode("metal_display_link"), .metalDisplayLink)
        XCTAssertEqual(mode("ui_update_link_low_latency", pad: false), .uiUpdateLinkLowLatency)
        XCTAssertEqual(mode("metal_display_link", override: .uiUpdateLinkLowLatency), .uiUpdateLinkLowLatency)
        XCTAssertEqual(mode("ui_update_link_low_latency", override: .metalDisplayLink), .metalDisplayLink)
        XCTAssertEqual(mode("ui_update_link_low_latency", override: .uiUpdateLinkLowLatency, supported: false), .metalDisplayLink)
    }

    func testFreshIPadUsesUIUpdateLinkWithoutPersistingAnExplicitChoice() throws {
        guard #available(iOS 18.0, *), UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Requires iPadOS 18 or later")
        }
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        XCTAssertEqual(fixture.store.inputLoopMode, .uiUpdateLinkLowLatency)
        XCTAssertNil(fixture.defaults.string(forKey: "notator.diagnostics.inputLoopMode"))
        let canvas = MetalInkCanvasUIView(store: fixture.store, page: try XCTUnwrap(fixture.store.activePage))
        defer { canvas.tearDownInputLoops() }
        XCTAssertEqual(canvas.inputLoopMode, .uiUpdateLinkLowLatency)
        XCTAssertEqual(canvas.metalLayer.maximumDrawableCount, 3)
    }

    func testSwitchAndRecordStartsOnlyOnNewlyAttachedCanvasWithFreshFrameLoopLabel() async throws {
        guard #available(iOS 18.0, *) else {
            throw XCTSkip("UIUpdateLink input loop mode requires iOS 18+")
        }

        let fixture = try makeFixture(savedMode: .metalDisplayLink)
        defer { fixture.cleanup() }
        let store = fixture.store

        let host = mountEditorScreen(store: store)
        defer { host.unmount() }

        let initialMounted = await waitUntil(onTick: host.layout) {
            store.canvasView != nil
        }
        XCTAssertTrue(initialMounted, "Expected EditorCanvasScreen to mount its initial canvas")

        let originalCanvas = try XCTUnwrap(store.canvasView)
        XCTAssertTrue(originalCanvas.isSwappedOnInputModeChange)
        XCTAssertEqual(store.inputLoopMode, .metalDisplayLink)
        XCTAssertEqual(originalCanvas.inputLoopMode, .metalDisplayLink)
        let originalLabel = originalCanvas.activeFrameLoopLabel

        // Trigger Switch & Record from Metal -> UIUpdateLink.
        store.switchInputLoopModeAndStartPencilLatencyRecording(to: .uiUpdateLinkLowLatency)

        // Synchronously before SwiftUI swaps the representable, recording must NOT start on the outgoing canvas.
        XCTAssertEqual(store.inputLoopMode, .uiUpdateLinkLowLatency)
        XCTAssertTrue(store.hasPendingPencilLatencyStart)
        XCTAssertFalse(store.isPencilLatencyRecording)
        XCTAssertNil(store.activePencilLatencyRecorder)
        XCTAssertNil(store.pencilLatencyRecorderCanvasView)
        XCTAssertNil(store.renderer?.onFramePresented)
        XCTAssertNotEqual(store.activeFrameLoopLabel, originalLabel)

        // Wait for SwiftUI `.id(store.canvasInputLoopIdentity)` to recreate and attach the new canvas.
        let swappedAndStarted = await waitUntil(onTick: host.layout) {
            guard let current = store.canvasView else { return false }
            return current !== originalCanvas && store.isPencilLatencyRecording
        }
        XCTAssertTrue(swappedAndStarted, "Expected recording to start once the new UIUpdateLink canvas attached")

        let switchedCanvas = try XCTUnwrap(store.canvasView)
        XCTAssertTrue(switchedCanvas !== originalCanvas)
        XCTAssertEqual(switchedCanvas.inputLoopMode, .uiUpdateLinkLowLatency)
        XCTAssertFalse(store.hasPendingPencilLatencyStart)
        XCTAssertTrue(store.pencilLatencyRecorderCanvasView === switchedCanvas)
        XCTAssertNotNil(store.renderer?.onFramePresented)

        let recorder = try XCTUnwrap(store.activePencilLatencyRecorder)
        XCTAssertEqual(recorder.requestedInputMode, .uiUpdateLinkLowLatency)
        XCTAssertEqual(recorder.activeFrameLoopLabel, switchedCanvas.activeFrameLoopLabel)
        XCTAssertNotEqual(recorder.activeFrameLoopLabel, originalLabel)

        // Finalize and confirm the emitted report carries the fresh frame loop label, not the stale one.
        store.stopPencilLatencyRecording()
        let finalized = await waitUntil {
            store.latestPencilLatencyReport != nil && !store.isPencilLatencyFinalizing
        }
        XCTAssertTrue(finalized, "Expected PencilLatencyReport to finalize")

        let report = try XCTUnwrap(store.latestPencilLatencyReport)
        XCTAssertEqual(report.requestedInputMode, .uiUpdateLinkLowLatency)
        XCTAssertEqual(report.activeFrameLoopLabel, switchedCanvas.activeFrameLoopLabel)
        XCTAssertNotEqual(report.activeFrameLoopLabel, originalLabel)

        // Switch & Record back to Metal -> must wait for a third canvas and bind to it cleanly.
        store.switchInputLoopModeAndStartPencilLatencyRecording(to: .metalDisplayLink)
        XCTAssertNil(store.latestPencilLatencyReport)
        XCTAssertTrue(store.hasPendingPencilLatencyStart)
        XCTAssertFalse(store.isPencilLatencyRecording)
        XCTAssertNil(store.pencilLatencyRecorderCanvasView)

        let switchedBack = await waitUntil(onTick: host.layout) {
            guard let current = store.canvasView else { return false }
            return current !== switchedCanvas && store.isPencilLatencyRecording
        }
        XCTAssertTrue(switchedBack, "Expected recording to start once the switched-back Metal canvas attached")

        let thirdCanvas = try XCTUnwrap(store.canvasView)
        XCTAssertTrue(thirdCanvas !== switchedCanvas)
        XCTAssertEqual(thirdCanvas.inputLoopMode, .metalDisplayLink)
        XCTAssertTrue(store.pencilLatencyRecorderCanvasView === thirdCanvas)
        XCTAssertEqual(store.activePencilLatencyRecorder?.requestedInputMode, .metalDisplayLink)
        XCTAssertEqual(store.activePencilLatencyRecorder?.activeFrameLoopLabel, thirdCanvas.activeFrameLoopLabel)
        XCTAssertNotEqual(store.activePencilLatencyRecorder?.activeFrameLoopLabel, switchedCanvas.activeFrameLoopLabel)

        store.cancelPencilLatencyRecording()
    }

    func testStaleAttachCallbacksAndModeOverridesAreGuarded() throws {
        guard #available(iOS 18.0, *) else {
            throw XCTSkip("UIUpdateLink input loop mode requires iOS 18+")
        }

        let fixture = try makeFixture(savedMode: .metalDisplayLink)
        defer { fixture.cleanup() }
        let store = fixture.store
        let page = try XCTUnwrap(store.activePage)

        let oldCanvas = MetalInkCanvasUIView(store: store, page: page)
        oldCanvas.isSwappedOnInputModeChange = true
        store.attachCanvasView(oldCanvas)

        // Build another swapped canvas captured under the old mode to simulate a delayed stale attach.
        let staleWrongModeCanvas = MetalInkCanvasUIView(store: store, page: page)
        staleWrongModeCanvas.isSwappedOnInputModeChange = true

        store.switchInputLoopModeAndStartPencilLatencyRecording(to: .uiUpdateLinkLowLatency)
        XCTAssertTrue(store.hasPendingPencilLatencyStart)
        XCTAssertFalse(store.isPencilLatencyRecording)

        // 1. Stale re-attach of the outgoing canvas must be ignored without mutating its mode.
        store.attachCanvasView(oldCanvas)
        XCTAssertTrue(store.hasPendingPencilLatencyStart)
        XCTAssertFalse(store.isPencilLatencyRecording)
        XCTAssertNil(store.activePencilLatencyRecorder)
        XCTAssertNil(store.pencilLatencyRecorderCanvasView)
        XCTAssertEqual(oldCanvas.inputLoopMode, .metalDisplayLink)

        // 2. Stale attach of a different swapped canvas built for the old mode must also be ignored.
        store.attachCanvasView(staleWrongModeCanvas)
        XCTAssertTrue(store.hasPendingPencilLatencyStart)
        XCTAssertFalse(store.isPencilLatencyRecording)
        XCTAssertNil(store.activePencilLatencyRecorder)
        XCTAssertEqual(staleWrongModeCanvas.inputLoopMode, .metalDisplayLink)

        // 3. Explicit cancel clears the pending start so a subsequent matching canvas does not auto-start.
        store.cancelPencilLatencyRecording()
        XCTAssertFalse(store.hasPendingPencilLatencyStart)
        let unrecordedCanvas = MetalInkCanvasUIView(store: store, page: page)
        unrecordedCanvas.isSwappedOnInputModeChange = true
        store.attachCanvasView(unrecordedCanvas)
        XCTAssertTrue(store.canvasView === unrecordedCanvas)
        XCTAssertFalse(store.isPencilLatencyRecording)
        XCTAssertNil(store.activePencilLatencyRecorder)

        // 4. Two-step setInputLoopMode + startPencilLatencyRecording while swapped canvas is stale also defers.
        store.setInputLoopMode(.metalDisplayLink)
        store.startPencilLatencyRecording()
        XCTAssertTrue(store.hasPendingPencilLatencyStart)
        XCTAssertFalse(store.isPencilLatencyRecording)
        XCTAssertNil(store.pencilLatencyRecorderCanvasView)

        let freshMetalCanvas = MetalInkCanvasUIView(store: store, page: page)
        freshMetalCanvas.isSwappedOnInputModeChange = true
        store.attachCanvasView(freshMetalCanvas)

        XCTAssertFalse(store.hasPendingPencilLatencyStart)
        XCTAssertTrue(store.isPencilLatencyRecording)
        XCTAssertTrue(store.pencilLatencyRecorderCanvasView === freshMetalCanvas)
        XCTAssertEqual(store.activePencilLatencyRecorder?.requestedInputMode, .metalDisplayLink)
        XCTAssertEqual(store.activePencilLatencyRecorder?.activeFrameLoopLabel, freshMetalCanvas.activeFrameLoopLabel)

        store.cancelPencilLatencyRecording()
    }

    func testUnmountAndCloseClearPendingStartAndGuardStaleHostToken() async throws {
        guard #available(iOS 18.0, *) else {
            throw XCTSkip("UIUpdateLink input loop mode requires iOS 18+")
        }

        let fixture = try makeFixture(savedMode: .metalDisplayLink)
        defer { fixture.cleanup() }
        let store = fixture.store
        let page = try XCTUnwrap(store.activePage)

        // 1. Unmounting the SwiftUI host immediately after Switch & Record cancels the pending start.
        let host = mountEditorScreen(store: store)
        let mounted = await waitUntil(onTick: host.layout) {
            store.canvasView != nil
        }
        XCTAssertTrue(mounted)

        store.switchInputLoopModeAndStartPencilLatencyRecording(to: .uiUpdateLinkLowLatency)
        XCTAssertTrue(store.hasPendingPencilLatencyStart)
        host.unmount()

        let clearedOnUnmount = await waitUntil {
            !store.hasPendingPencilLatencyStart
        }
        XCTAssertTrue(clearedOnUnmount, "Expected host unmount to clear pending Switch & Record state")
        XCTAssertFalse(store.isPencilLatencyRecording)
        XCTAssertNil(store.activePencilLatencyRecorder)
        XCTAssertNil(store.renderer?.onFramePresented)

        // Attaching a canvas later must not spuriously trigger the cancelled Switch & Record.
        let laterCanvas = MetalInkCanvasUIView(store: store, page: page)
        laterCanvas.isSwappedOnInputModeChange = true
        store.attachCanvasView(laterCanvas)
        XCTAssertFalse(store.isPencilLatencyRecording)
        XCTAssertNil(store.activePencilLatencyRecorder)

        // 2. Closing the active notebook synchronously clears a pending Switch & Record.
        store.switchInputLoopModeAndStartPencilLatencyRecording(to: .metalDisplayLink)
        XCTAssertTrue(store.hasPendingPencilLatencyStart)
        store.closeActiveNotebookToLibrary()
        XCTAssertFalse(store.hasPendingPencilLatencyStart)
        XCTAssertFalse(store.isPencilLatencyRecording)

        // 3. Stale host unregister token cannot cancel a newer host's active recording.
        store.openNotebook(id: page.notebookId)
        let activePage = try XCTUnwrap(store.activePage)
        let liveCanvas = MetalInkCanvasUIView(store: store, page: activePage)
        liveCanvas.isSwappedOnInputModeChange = true
        store.attachCanvasView(liveCanvas)

        let staleToken = UUID()
        let activeToken = UUID()
        store.registerCanvasHost(staleToken)
        store.registerCanvasHost(activeToken)
        store.startPencilLatencyRecording()
        XCTAssertTrue(store.isPencilLatencyRecording)

        store.unregisterCanvasHost(staleToken)
        XCTAssertTrue(store.isPencilLatencyRecording, "Stale host disappear must not cancel a newer host")
        XCTAssertTrue(store.pencilLatencyRecorderCanvasView === liveCanvas)

        store.unregisterCanvasHost(activeToken)
        XCTAssertFalse(store.isPencilLatencyRecording)
        XCTAssertNil(store.activePencilLatencyRecorder)
        XCTAssertNil(store.pencilLatencyRecorderCanvasView)
        XCTAssertNil(store.renderer?.onFramePresented)
    }

    func testSameModeFlowsAndNonSwappedCanvasStartImmediately() throws {
        let fixture = try makeFixture(savedMode: .metalDisplayLink)
        defer { fixture.cleanup() }
        let store = fixture.store
        let page = try XCTUnwrap(store.activePage)

        // 1. Swapped canvas: same-mode Record Again starts immediately on the live canvas.
        let swappedCanvas = MetalInkCanvasUIView(store: store, page: page)
        swappedCanvas.isSwappedOnInputModeChange = true
        store.attachCanvasView(swappedCanvas)

        store.startPencilLatencyRecording()
        XCTAssertFalse(store.hasPendingPencilLatencyStart)
        XCTAssertTrue(store.isPencilLatencyRecording)
        XCTAssertTrue(store.pencilLatencyRecorderCanvasView === swappedCanvas)
        XCTAssertEqual(store.activePencilLatencyRecorder?.requestedInputMode, .metalDisplayLink)
        XCTAssertEqual(store.activePencilLatencyRecorder?.activeFrameLoopLabel, swappedCanvas.activeFrameLoopLabel)
        store.cancelPencilLatencyRecording()

        // 2. Swapped canvas: calling Switch & Record with the already-active mode starts immediately.
        store.switchInputLoopModeAndStartPencilLatencyRecording(to: .metalDisplayLink)
        XCTAssertFalse(store.hasPendingPencilLatencyStart)
        XCTAssertTrue(store.isPencilLatencyRecording)
        XCTAssertTrue(store.pencilLatencyRecorderCanvasView === swappedCanvas)
        XCTAssertEqual(store.activePencilLatencyRecorder?.activeFrameLoopLabel, swappedCanvas.activeFrameLoopLabel)
        store.cancelPencilLatencyRecording()

        // 3. Non-swapped canvas: cross-mode Switch & Record updates in place and starts immediately.
        if #available(iOS 18.0, *) {
            let directCanvas = MetalInkCanvasUIView(store: store, page: page)
            directCanvas.isSwappedOnInputModeChange = false
            store.attachCanvasView(directCanvas)

            store.switchInputLoopModeAndStartPencilLatencyRecording(to: .uiUpdateLinkLowLatency)
            XCTAssertFalse(store.hasPendingPencilLatencyStart)
            XCTAssertTrue(store.isPencilLatencyRecording)
            XCTAssertEqual(directCanvas.inputLoopMode, .uiUpdateLinkLowLatency)
            XCTAssertTrue(store.pencilLatencyRecorderCanvasView === directCanvas)
            XCTAssertEqual(store.activePencilLatencyRecorder?.requestedInputMode, .uiUpdateLinkLowLatency)
            XCTAssertEqual(store.activePencilLatencyRecorder?.activeFrameLoopLabel, directCanvas.activeFrameLoopLabel)
            store.cancelPencilLatencyRecording()
        }
    }

    // MARK: - Helpers

    private struct StoreFixture {
        let suite: String
        let defaults: UserDefaults
        let directory: URL
        let bridge: NotatorBridge
        let store: NotatorStore

        @MainActor
        func cleanup() {
            store.cancelPencilLatencyRecording()
            bridge.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private struct HostedEditor {
        let window: UIWindow
        let hostingController: UIHostingController<EditorCanvasScreen>

        @MainActor
        func layout() {
            hostingController.view.setNeedsLayout()
            hostingController.view.layoutIfNeeded()
        }

        @MainActor
        func unmount() {
            window.rootViewController = nil
            window.isHidden = true
        }
    }

    private func makeFixture(savedMode: CanvasInputLoopMode? = nil) throws -> StoreFixture {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bridge = NotatorBridge(databaseURL: directory.appendingPathComponent("notator.sqlite3"))
        if let savedMode {
            defaults.set(savedMode.rawValue, forKey: "notator.diagnostics.inputLoopMode")
        }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        return StoreFixture(
            suite: suite,
            defaults: defaults,
            directory: directory,
            bridge: bridge,
            store: store
        )
    }

    private func mountEditorScreen(store: NotatorStore) -> HostedEditor {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 834, height: 1194))
        let hostingController = UIHostingController(
            rootView: EditorCanvasScreen(store: store, reservesSidebarToggle: true)
        )
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        hostingController.view.frame = window.bounds
        hostingController.view.setNeedsLayout()
        hostingController.view.layoutIfNeeded()
        return HostedEditor(window: window, hostingController: hostingController)
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 2.0,
        onTick: (() -> Void)? = nil,
        condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int(timeoutSeconds * 1000))
        while !condition() && ContinuousClock.now < deadline {
            onTick?()
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }
}
