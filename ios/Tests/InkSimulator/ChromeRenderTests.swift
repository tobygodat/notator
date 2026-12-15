import SwiftUI
import XCTest
@testable import NotatorApp

@MainActor
final class ChromeRenderTests: XCTestCase {
    func testLightAndDarkControls() throws {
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
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = style == .dark ? "Dark" : "Light"
            if style == .dark {
                store.updateActivePageAppearance(surface: .warmCharcoalDark)
                store.selectTool(.highlighter)
            }
            let size = CGSize(width: 834, height: 1000)
            let board = VStack(spacing: 16) {
                FloatingTopBar(store: store, availableWidth: size.width, reservesSidebarToggle: true)
                    .overlay(alignment: .topLeading) {
                        SidebarGlyph(progress: 0).frame(width: 48, height: 48).padding(16)
                    }
                HStack(alignment: .top, spacing: 24) {
                    OverflowMenuPopover(store: store, isCompactWidth: false, onExportPDF: {})
                        .frame(width: 344)
                        .solidPopoverSurface(cornerRadius: 20)
                    PageSettingsPopover(store: store)
                        .frame(width: 360)
                        .solidPopoverSurface(cornerRadius: 20)
                }
                FloatingPenDock(store: store, containerSize: size)
                HStack {
                    PencilSqueezePalette(store: store).frame(width: 300)
                    PencilSqueezePalette(store: store)
                }
                Spacer()
            }
            .frame(width: size.width, height: size.height)
            .background(NotatorTokens.surfaceDesk)
            .environment(\.colorScheme, style == .dark ? .dark : .light)
            render(board, size: size, style: style, name: "Controls-\(name)")

            let toolSize = CGSize(width: 760, height: 720)
            let tools = HStack(alignment: .top, spacing: 24) {
                VStack(spacing: 16) {
                    ToolSettingsPopover(store: store, tool: store.toolSettings.activeTool)
                        .frame(width: 332)
                        .solidPopoverSurface()
                    ColorPalettePopover(store: store, slotIndex: 0)
                        .frame(width: 320)
                        .solidPopoverSurface()
                }
                VStack(spacing: 16) {
                    PageInfoPopover(store: store, showBackButton: true)
                        .frame(width: 344)
                        .solidPopoverSurface()
                    SizeSliderPopover(store: store, slotIndex: store.toolSettings.selectedQuickSizeSlot)
                        .frame(width: 324)
                        .solidPopoverSurface()
                }
            }
            .padding(.top, 26)
            .frame(width: toolSize.width, height: toolSize.height, alignment: .top)
            .background(NotatorTokens.surfaceDesk)
            .environment(\.colorScheme, style == .dark ? .dark : .light)
            render(tools, size: toolSize, style: style, name: "Instruments-\(name)")
        }
    }

    private func render(_ board: some View, size: CGSize, style: UIUserInterfaceStyle, name: String) {
        let host = UIHostingController(rootView: board)
        host.overrideUserInterfaceStyle = style
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.addSubview(host.view)
        defer { host.view.removeFromSuperview() }
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(image.size, size)
    }
}

#if NOTATOR_STRESS
// Build the InkSimulator tests with -DNOTATOR_STRESS to export the dev comparison.
extension ChromeRenderTests {
    func testLibraryExtremes() throws {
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
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let sample = try XCTUnwrap(store.notebooks.first)
        let notebook = try XCTUnwrap(store.activeNotebook)
        let ordinary = ["Calculus", "Reading notes", "Sketches", "Biology", "Lab", "Seminar"]
        let names = ["MATH 3406 — Linear Algebra — Final exam solutions v11.pdf",
                     "MATH 3406 — Linear Algebra — Final exam solutions v12.pdf",
                     "👩🏽‍💻 Đặng Thị Ngọc Hân", "J", "微分方程式とフーリエ解析", "ملاحظات المحاضرة",
                     "IMG_20250914_183022_HDR_portrait_edited_edited.HEIC", "Q&A **Draft**\nLecture"]
        for (scenario, count) in [("Demo", 6), ("Worst", 8), ("Empty", 0), ("One", 1), ("Many", 1000)] {
            let stress = scenario == "Worst" || scenario == "Many"
            let titles = stress ? names : ordinary
            store.notebooks = try (0..<count).map { index in
                var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(sample)) as? [String: Any])
                fields["id"] = "note-\(index)"
                var item = try JSONDecoder().decode(NotebookItem.self, from: JSONSerialization.data(withJSONObject: fields))
                item.title = titles[index % titles.count] + (index >= titles.count ? " · \(index)" : "")
                item.isPinned = index == 0
                item.firstPageId = nil
                item.firstPageWidthPt = stress && index == 4 ? 1190 : 612
                item.pageCount = index == 0 && stress ? 1284 : index + 1
                item.updatedAt -= Int64(index * 86400)
                return item
            }
            store.allNotebooksCount = count
            store.pinnedNotebooksCount = min(1, count)
            store.recentNotebooksCount = min(6, count)
            store.folders = count == 0 ? [] : [FolderItem(id: "fall", name: stress
                ? "Computational Science & Engineering — Fall 2026" : "Fall 2026", notebookCount: count)]
            store.tags = count == 0 ? [] : [TagItem(id: "topic", name: stress
                ? "undergraduate-research-symposium-preparation" : "review")]
            var detail = notebook
            detail.title = titles[0]
            if stress {
                detail.pages = (0..<1284).map { PageSummary(id: "page-\($0)", notebookId: detail.id, pageIndex: $0) }
                detail.pageCount = detail.pages.count
            }
            store.activeNotebook = count == 0 ? nil : detail
            store.activePageIndex = max(0, detail.pages.count - 1)
            for (profile, width) in [("Narrow", 320), ("Portrait", 834), ("Wide", 1376), ("Large", 834), ("RTL", 834)] {
                let dark = profile == "RTL"
                let size = CGSize(width: width, height: 800)
                let library = LibraryGridView(store: store, reservesSidebarToggle: false,
                                              onNoteCreated: {}, onOpenNotebook: { _, _ in })
                for mode in [LibraryLayoutMode.grid, .list] {
                    store.layoutMode = mode
                    let board = VStack(spacing: 8) {
                        if count > 0 {
                            FloatingTopBar(store: store, availableWidth: size.width, reservesSidebarToggle: true)
                                .overlay(alignment: .topLeading) {
                                    SidebarGlyph(progress: 0).frame(width: 48, height: 48).padding(16)
                                }
                        }
                        HStack(spacing: 0) {
                            if width > 320 {
                                LibrarySidebarView(store: store, onSelectLibraryView: {}, onNoteCreated: {})
                                    .frame(width: 300)
                            }
                            library
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .background(NotatorTokens.surfaceDesk)
                    .environment(\.layoutDirection, dark ? .rightToLeft : .leftToRight)
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.dynamicTypeSize, profile == "Large" ? .accessibility3 : .large)
                    render(board, size: size, style: dark ? .dark : .light,
                           name: "Stress-\(scenario)-\(profile)-\(mode == .grid ? "Grid" : "List")")
                }
            }
        }
    }
}
#endif
