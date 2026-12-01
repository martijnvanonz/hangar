import SwiftUI
import AppKit

@main
struct HangarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var state = AppState.shared

    var body: some Scene {
        Window("Hangar", id: "main") {
            RootView()
                .environment(state)
                .frame(minWidth: 1080, minHeight: 700)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)

        MenuBarExtra {
            MenuBarView().environment(state).preferredColorScheme(.dark)
        } label: {
            MenuBarLabel().environment(state)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            for w in NSApp.windows { w.isMovableByWindowBackground = true }
        }
        if ProcessInfo.processInfo.environment["HANGAR_UPDATE_NOW"] == "1" {
            Task { @MainActor in
                let u = AppState.shared.updater
                await u.check()
                print("HANGAR_UPDATE check current=\(u.current) latest=\(u.latest ?? "nil") available=\(u.available) error=\(u.error ?? "nil")")
                await u.install()
                print("HANGAR_UPDATE install returned installing=\(u.installing) error=\(u.error ?? "nil")")
            }
        }
        if let out = ProcessInfo.processInfo.environment["HANGAR_SNAPSHOT"] {
            let delay = Double(ProcessInfo.processInfo.environment["HANGAR_SNAPSHOT_DELAY"] ?? "3") ?? 3
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                Snapshot.capture(to: out)
                exit(0)
            }
        }
    }
}

/// Renders the main window into a PNG (for checks without screen recording permission).
enum Snapshot {
    @MainActor static func capture(to path: String) {
        guard let main = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 500 && $0.sheetParent == nil }) else { return }
        let w = main.attachedSheet ?? main
        guard let view = w.contentView?.superview ?? w.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

struct RootView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        ZStack {
            HangarBackground()
            if app.showDashboard {
                if app.isMonitor { MonitorView().transition(.opacity) } else { DashboardView().transition(.opacity) }
            } else {
                SetupView().transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: app.showDashboard)
        .task { await app.start() }
    }
}
