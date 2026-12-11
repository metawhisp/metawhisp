import AppKit
import SwiftUI
import XCTest
@testable import MetaWhisp

/// TASK-30 — Settings → General drawn to PNG without ordering a window, so the text-provider block can be looked
/// at: a provider without a key, and a key the provider refused.
@MainActor
final class TextProviderSectionRenderTests: XCTestCase {
    func testRenderTheTextProviderBlock() throws {
        guard let folder = ProcessInfo.processInfo.environment["METAWHISP_RENDER_DIR"] else {
            throw XCTSkip("Set METAWHISP_RENDER_DIR to write the text-provider renders.")
        }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = OnboardingAppFixture()
        defer { fixture.tearDown() }
        let settings = AppSettings.shared
        let saved = (settings.llmProvider, settings.textUsesPro, settings.anthropicKey)
        defer {
            settings.llmProvider = saved.0
            settings.textUsesPro = saved.1
            settings.anthropicKey = saved.2
        }

        settings.llmProvider = LLMProvider.openrouter.rawValue
        settings.textUsesPro = false
        try render("provider-no-key", fixture: fixture, in: directory)

        settings.llmProvider = LLMProvider.anthropic.rawValue
        settings.anthropicKey = "test-key-for-render-0000"
        OwnKeyHealth.shared.record(.anthropic, key: "test-key-for-render-0000", refusedWith: "invalid x-api-key")
        try render("provider-key-refused", fixture: fixture, in: directory)
    }

    private func render(_ name: String, fixture: OnboardingAppFixture, in directory: URL) throws {
        let look = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let app = NSApplication.shared
        let previous = app.appearance
        app.appearance = look
        defer { app.appearance = previous }
        let size = NSSize(width: 760, height: 1600)
        let view = MainSettingsView(modelManager: fixture.manager, initialTab: .general)
            .frame(width: size.width, height: size.height)
            .background(MW.bg)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        host.appearance = look
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = look
        window.contentView = host
        defer { window.close() }
        host.setFrameSize(size)
        for _ in 0..<30 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        XCTAssertFalse(window.isVisible, name)
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("\(name).png"))
    }
}
