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
    /// Quitting closes the windows too; that must not look like "moved to the menu bar".
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Self.updateActivationPolicy(closing: nil) }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
                let window = note.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let wentToMenuBar = Self.updateActivationPolicy(closing: window)
                    if wentToMenuBar, !self.isTerminating { self.showMenuBarNoticeOnce() }
                }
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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isTerminating = true
        return .terminateNow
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
    /// Returns true when the app just moved to the menu bar.
    @MainActor @discardableResult
    static func updateActivationPolicy(closing: NSWindow?) -> Bool {
        let hasWindow = NSApp.windows.contains { $0 !== closing && $0.isVisible && isAppWindow($0) }
        let policy: NSApplication.ActivationPolicy = hasWindow ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return false }
        NSApp.setActivationPolicy(policy)
        if policy == .regular { NSApp.activate(ignoringOtherApps: true) }
        return policy == .accessory
    }

    private static let menuBarNoticeKey = "shownMenuBarNotice"

    /// The first time the window closes, explain where the app went and offer launch at login.
    @MainActor
    private func showMenuBarNoticeOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.menuBarNoticeKey) else { return }
        defaults.set(true, forKey: Self.menuBarNoticeKey)
        // After the window has finished closing, so the alert isn't tied to it.
        DispatchQueue.main.async {
            let launchAtLogin = LaunchAtLogin.shared
            launchAtLogin.refresh()
            let alert = NSAlert()
            alert.messageText = "WidgetForge is still running"
            alert.informativeText = "It keeps running in the menu bar, so widgets that run commands or update live keep getting new data. Open it or quit it from the menu bar icon."
            if launchAtLogin.isEnabled {
                alert.addButton(withTitle: "OK")
            } else {
                alert.informativeText += "\n\nTurn on Launch at Login to keep your widgets updating after you restart your Mac."
                alert.addButton(withTitle: "Launch at Login")
                alert.addButton(withTitle: "Not Now")
            }
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn, !launchAtLogin.isEnabled {
                launchAtLogin.isEnabled = true
            }
        }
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
    /// One instance, so the menu bar, Settings, Home and the first-close alert agree.
    static let shared = LaunchAtLogin()

    private(set) var status: SMAppService.Status = SMAppService.mainApp.status
    private(set) var errorMessage: String?

    private init() {}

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
