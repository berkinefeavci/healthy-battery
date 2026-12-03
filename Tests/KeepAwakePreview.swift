import AppKit
import SwiftUI

// Offscreen render of the Keep Awake card (idle, and running with options open), dark appearance.
// App.swift is excluded from this compile, like the other preview tools.
final class AppDelegate {
    static var shared: AppDelegate? { nil }
    func showSettings(page: SettingsPage = .dashboard) {}
    func closePanel() {}
}

@main
enum KeepAwakePreview {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else { fatalError("Provide idle and active PNG output paths") }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        UserDefaults.standard.set(false, forKey: KeepAwakePreferences.lidClosed)
        try render(KeepAwakeCard().chargeCard(), path: CommandLine.arguments[1])
        KeepAwakeController.shared.start(.minutes(120))
        try render(KeepAwakeCard(optionsOpen: true).chargeCard(), path: CommandLine.arguments[2])
        KeepAwakeController.shared.shutdown()
    }

    private static func render<V: View>(_ content: V, path: String) throws {
        let view = NSHostingView(rootView: content.padding(16).frame(width: 368).background(Color(white: 0.11)))
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.fileWriteUnknown) }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}
