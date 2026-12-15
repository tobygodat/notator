import SwiftUI
import XCTest
@testable import NotatorApp

@MainActor
final class InteractionLayoutTests: XCTestCase {
    private func withNotebook(_ body: (NotatorStore) -> Void) throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }
        let bridge = NotatorBridge(databaseURL: directory.appendingPathComponent("test.sqlite3"))
        defer { bridge.close() }
        body(NotatorStore(bridge: bridge, defaults: defaults))
    }

    func testDockingKeepsTitleAlignedWithFixedSidebarButton() throws {
        try withNotebook { store in
            for width: CGFloat in [390, 834, 1194, 1366] {
                store.dockEdge = .top
                let bar = FloatingTopBar(store: store, availableWidth: width, reservesSidebarToggle: true)
                let height = UIHostingController(rootView: bar).sizeThatFits(in: CGSize(width: width, height: 300)).height
                XCTAssertEqual(height, NotatorTokens.Layout.chromeInset + NotatorTokens.Layout.topPillHeight)
                let dock = FloatingPenDock(store: store, containerSize: CGSize(width: width, height: 900))
                if width >= DockPlacement.sharedRowWidth {
                    XCTAssertEqual(dock.placement.center.y, height - NotatorTokens.Layout.topPillHeight / 2)
                } else {
                    XCTAssertGreaterThanOrEqual(dock.placement.frame.minY, height + 6)
                }
            }
        }
    }

    func testSqueezeToolsFitNarrowWindows() throws {
        try withNotebook { store in
            for width: CGFloat in [288, 320, 358, 420, 500] {
                let palette = UIHostingController(rootView: PencilSqueezePalette(store: store))
                let size = palette.sizeThatFits(in: CGSize(width: width, height: 200))
                XCTAssertLessThanOrEqual(size.width, width)
                XCTAssertGreaterThanOrEqual(size.height, 44)
            }
        }
    }

    func testOverflowMainActionsFitLandscape() throws {
        try withNotebook { store in
            let menu = OverflowMenuPopover(store: store, isCompactWidth: false, onExportPDF: {})
            let size = UIHostingController(rootView: menu).sizeThatFits(in: CGSize(width: 344, height: 1600))
            XCTAssertLessThanOrEqual(size.height, 700)
            XCTAssertGreaterThan(size.height, 300)
        }
    }

    func testSegmentedTargetsHaveRoomForTouch() {
        let control = NotatorSegmentedControl(options: ToolKind.allCases, selection: .constant(.pen)) { $0.displayName }
        let size = UIHostingController(rootView: control).sizeThatFits(in: CGSize(width: 360, height: 100))
        XCTAssertGreaterThanOrEqual(size.height, 44)
    }
}
