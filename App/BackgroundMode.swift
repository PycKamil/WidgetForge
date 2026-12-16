import AppKit
import Observation
import os
import ServiceManagement

private let log = Logger(subsystem: "WidgetForge", category: "background")

/// Keeps WidgetForge running after its last window closes. Command data sources, live
/// widgets and the MCP server only work while the app runs, so closing the window hides
/// the Dock icon and leaves a menu bar item instead. Quitting really quits.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var observers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Self.updateActivationPolicy(closing: nil) }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
                let window = note.object as? NSWindow
                MainActor.assumeIsolated { Self.updateActivationPolicy(closing: window) }
            },
        ]
        if Self.launchedAsLoginItem {
            // Started by the system at login: run in the menu bar without opening a window.
            log.info("launched at login; starting in the menu bar")
            DispatchQueue.main.async {
                NSApp.windows.filter(Self.isAppWindow).forEach { $0.close() }
                Self.updateActivationPolicy(closing: nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Opening the app again (Finder, Spotlight) while it runs in the menu bar shows a window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { NSApp.setActivationPolicy(.regular) }
        return true
    }

    /// The Dock icon shows only while one of the app's own windows is open.
    @MainActor
    static func updateActivationPolicy(closing: NSWindow?) {
        let hasWindow = NSApp.windows.contains { $0 !== closing && $0.isVisible && isAppWindow($0) }
        let policy: NSApplication.ActivationPolicy = hasWindow ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if policy == .regular { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Document and Settings windows, not the status item, menus or panels.
    static func isAppWindow(_ window: NSWindow) -> Bool {
        window.canBecomeMain && !(window is NSPanel) && window.level == .normal
    }

    /// True when macOS opened the app as a login item.
    private static var launchedAsLoginItem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventID == kAEOpenApplication
            && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}

/// Whether WidgetForge opens at login, registered with `SMAppService` (System Settings ›
/// General › Login Items shows and can change it too).
@MainActor
@Observable
final class LaunchAtLogin {
    private(set) var status: SMAppService.Status = SMAppService.mainApp.status
    private(set) var errorMessage: String?

    var isEnabled: Bool {
        get { status == .enabled || status == .requiresApproval }
        set { setEnabled(newValue) }
    }

    /// The user still has to allow the login item in System Settings.
    var needsApproval: Bool { status == .requiresApproval }

    /// Re-reads the status, which the user can change in System Settings at any time.
    func refresh() {
        status = SMAppService.mainApp.status
    }

    private func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            log.error("launch at login \(enabled ? "register" : "unregister", privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = error.localizedDescription
        }
        refresh()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
