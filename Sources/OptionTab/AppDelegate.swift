import AppKit
@preconcurrency import ApplicationServices

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarController: MenuBarController?
    private var hotkeyManager: HotkeyManager?
    private let mruTracker = MRUTracker()
    private lazy var switcherPanel = SwitcherPanel()
    private lazy var switcher = WindowSwitcher(panel: switcherPanel, tracker: mruTracker)
    private var accessibilityTimer: Timer?
    private lazy var focusTracker = FocusTracker(tracker: mruTracker)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("[OptionTab] App launched")

        // Apply saved theme
        let currentTheme = UserDefaults.standard.string(forKey: "AppTheme") ?? "System"
        if currentTheme == "Light" {
            NSApp.appearance = NSAppearance(named: .aqua)
        } else if currentTheme == "Dark" {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        
        // Force Dock to use our icon (bypasses macOS icon caching bugs)
        if let iconPath = Bundle.main.path(forResource: "AppIcon", ofType: "icns") {
            NSApp.applicationIconImage = NSImage(contentsOfFile: iconPath)
        }

        switcherPanel.onCloseWindow = { [weak self] window in
            Task { @MainActor in
                guard let self = self else { return }
                // 1. Physically close the window via Accessibility
                WindowActivator.close(window)
                // 2. Remove it from the MRU queue so it doesn't reappear
                self.mruTracker.removeWindow(windowID: window.id)
                // 3. Remove it from the UI immediately
                self.switcherPanel.removeWindow(withId: window.id)
            }
        }
        
        switcherPanel.onSelectWindow = { [weak self] window in
            self?.hotkeyManager?.forceDeactivate()
            self?.switcher.select(window)
        }

        let hotkey = HotkeyManager()
        hotkeyManager = hotkey

        let menuBar = MenuBarController()
        menuBarController = menuBar

        // Keep input events in delivery order alongside main-queue scan completions.
        hotkey.onActivate = { [weak self] mode in
            DispatchQueue.main.async {
                let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
                self?.switcher.begin(mode: mode, frontmostPID: pid)
            }
        }
        hotkey.onCycle = { [weak self] forward in
            DispatchQueue.main.async { self?.switcher.cycle(forward: forward) }
        }
        hotkey.onDeactivate = { [weak self] _ in
            DispatchQueue.main.async { self?.switcher.confirm() }
        }
        hotkey.onCancel = { [weak self] in
            DispatchQueue.main.async { self?.switcher.cancel() }
        }

        // Start menu bar
        menuBar.setup(hotkeyManager: hotkey)

        // Prompt for Accessibility permission, then start hotkey when granted
        startAccessibilityPolling()
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityTimer?.invalidate()
        hotkeyManager?.stop()
        focusTracker.stop()
    }

    /// Prompt for Accessibility and keep checking every second until granted.
    /// Both the event tap and focus observers require Accessibility permission.
    private func startAccessibilityPolling() {
        let alreadyTrusted = AccessibilityHelper.checkPermission(prompt: true)
        NSLog("[OptionTab] Accessibility trusted: %@", alreadyTrusted ? "YES" : "NO")

        if alreadyTrusted {
            focusTracker.start()
            hotkeyManager?.start()
            NSLog("[OptionTab] Hotkey manager started immediately")
            return
        }

        // Poll until the user grants permission
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                if AccessibilityHelper.isAccessibilityGranted {
                    self?.accessibilityTimer?.invalidate()
                    self?.accessibilityTimer = nil
                    self?.focusTracker.start()
                    self?.hotkeyManager?.start()
                    NSLog("[OptionTab] Accessibility granted — hotkey manager started")
                }
            }
        }
    }

    // MARK: - Dock Menu & Theme Management

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let themeItem = NSMenuItem(title: "Theme", action: nil, keyEquivalent: "")
        let themeMenu = NSMenu()
        
        let systemItem = NSMenuItem(title: "System", action: #selector(setThemeSystem), keyEquivalent: "")
        let lightItem = NSMenuItem(title: "Light", action: #selector(setThemeLight), keyEquivalent: "")
        let darkItem = NSMenuItem(title: "Dark", action: #selector(setThemeDark), keyEquivalent: "")
        
        let currentTheme = UserDefaults.standard.string(forKey: "AppTheme") ?? "System"
        systemItem.state = currentTheme == "System" ? .on : .off
        lightItem.state = currentTheme == "Light" ? .on : .off
        darkItem.state = currentTheme == "Dark" ? .on : .off
        
        themeMenu.addItem(systemItem)
        themeMenu.addItem(lightItem)
        themeMenu.addItem(darkItem)
        
        themeItem.submenu = themeMenu
        menu.addItem(themeItem)
        
        return menu
    }

    @objc private func setThemeSystem() {
        UserDefaults.standard.set("System", forKey: "AppTheme")
        NSApp.appearance = nil
    }

    @objc private func setThemeLight() {
        UserDefaults.standard.set("Light", forKey: "AppTheme")
        NSApp.appearance = NSAppearance(named: .aqua)
    }

    @objc private func setThemeDark() {
        UserDefaults.standard.set("Dark", forKey: "AppTheme")
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }
}

/// Wraps Accessibility permission checks, isolating Swift 6 Sendability concerns
/// for C global constants like kAXTrustedCheckOptionPrompt.
enum AccessibilityHelper {
    /// Check whether Accessibility permission is granted, optionally prompting.
    static func checkPermission(prompt: Bool = true) -> Bool {
        // kAXTrustedCheckOptionPrompt is an immutable process-global constant.
        // nonisolated(unsafe) tells Swift 6 that this read is safe across isolation boundaries.
        nonisolated(unsafe) let promptKey = kAXTrustedCheckOptionPrompt
        let options = [promptKey.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Check Accessibility permission without prompting.
    static var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }
}