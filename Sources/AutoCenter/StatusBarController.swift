import AppKit
import AutoCenterCore

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    private let preferencesStore: PreferencesStore
    private let getFrontmostApp: () -> RunningAppInfo?
    private let getIsTrusted: () -> Bool

    var onWillOpenMenu: (() -> Void)?
    var onToggleEnabled: (() -> Void)?
    var onCenterCurrentWindow: ((RunningAppInfo) -> Void)?
    var onToggleExcludeApp: ((String) -> Void)?
    var onSelectTargetScreenMode: ((TargetScreenMode) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenPermissionOnboarding: (() -> Void)?
    var onQuit: (() -> Void)?

    private var lastFrontmostApp: RunningAppInfo?
    private var lastRenderedState: MenuBarIconState?

    init(
        preferencesStore: PreferencesStore,
        getFrontmostApp: @escaping () -> RunningAppInfo?,
        getIsTrusted: @escaping () -> Bool
    ) {
        self.preferencesStore = preferencesStore
        self.getFrontmostApp = getFrontmostApp
        self.getIsTrusted = getIsTrusted
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
    }

    func updateIcon() {
        guard let button = statusItem.button else { return }
        let trusted = getIsTrusted()
        let enabled = preferencesStore.current.isEnabled

        let state: MenuBarIconState
        let tooltip: String
        if !trusted {
            state = .needsPermission
            tooltip = "AutoCenter — Accessibility permission required"
        } else if !enabled {
            state = .paused
            tooltip = "AutoCenter — Paused"
        } else {
            state = .active
            tooltip = "AutoCenter — Active"
        }

        if lastRenderedState == state { return }
        lastRenderedState = state

        button.image = MenuBarIconRenderer.image(for: state)
        button.toolTip = tooltip
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        onWillOpenMenu?()
        menu.removeAllItems()

        let trusted = getIsTrusted()
        let prefs = preferencesStore.current
        let frontmost = getFrontmostApp()
        lastFrontmostApp = frontmost

        // Header / Permission status
        if !trusted {
            let permItem = NSMenuItem(
                title: "Grant Accessibility Permission…",
                action: #selector(handleOpenPermission),
                keyEquivalent: ""
            )
            permItem.target = self
            menu.addItem(permItem)
            menu.addItem(.separator())
        } else {
            let statusTitle = prefs.isEnabled ? "AutoCenter is Active" : "AutoCenter is Paused"
            let header = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
        }

        // Pause / Resume
        let toggleItem = NSMenuItem(
            title: prefs.isEnabled ? "Pause Auto-Centering" : "Resume Auto-Centering",
            action: #selector(handleToggleEnabled),
            keyEquivalent: ""
        )
        toggleItem.target = self
        toggleItem.isEnabled = trusted
        menu.addItem(toggleItem)

        // Center current window manually
        if let frontmost,
           frontmost.activationPolicy == .regular,
           !SystemAppDenylist.isSystemExcluded(bundleID: frontmost.bundleID)
        {
            let centerItem = NSMenuItem(
                title: "Center \(frontmost.localizedName) Window",
                action: #selector(handleCenterCurrentWindow),
                keyEquivalent: ""
            )
            centerItem.target = self
            centerItem.isEnabled = trusted
            menu.addItem(centerItem)

            if let bundleID = frontmost.bundleID {
                let isExcluded = prefs.excludedBundleIDs.contains(bundleID)
                let excludeItem = NSMenuItem(
                    title: isExcluded
                        ? "Stop Excluding \(frontmost.localizedName)"
                        : "Exclude \(frontmost.localizedName)",
                    action: #selector(handleToggleExcludeFrontmost),
                    keyEquivalent: ""
                )
                excludeItem.target = self
                excludeItem.state = isExcluded ? .on : .off
                menu.addItem(excludeItem)
            }
        }

        menu.addItem(.separator())

        // Target Display submenu
        let displayMenuItem = NSMenuItem(title: "Target Display", action: nil, keyEquivalent: "")
        let displaySubmenu = NSMenu()
        for mode in TargetScreenMode.allCases {
            let item = NSMenuItem(
                title: mode.displayName,
                action: #selector(handleSelectTargetDisplay(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (prefs.targetScreenMode == mode) ? .on : .off
            displaySubmenu.addItem(item)
        }
        displayMenuItem.submenu = displaySubmenu
        menu.addItem(displayMenuItem)

        // Settings
        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(handleOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        // Quit
        let quitItem = NSMenuItem(
            title: "Quit AutoCenter",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc private func handleToggleEnabled() {
        onToggleEnabled?()
    }

    @objc private func handleCenterCurrentWindow() {
        if let app = lastFrontmostApp {
            onCenterCurrentWindow?(app)
        }
    }

    @objc private func handleToggleExcludeFrontmost() {
        if let bundleID = lastFrontmostApp?.bundleID {
            onToggleExcludeApp?(bundleID)
        }
    }

    @objc private func handleSelectTargetDisplay(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = TargetScreenMode(rawValue: raw)
        else { return }
        onSelectTargetScreenMode?(mode)
    }

    @objc private func handleOpenSettings() {
        onOpenSettings?()
    }

    @objc private func handleOpenPermission() {
        onOpenPermissionOnboarding?()
    }

    @objc private func handleQuit() {
        onQuit?()
    }
}
