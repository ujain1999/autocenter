import AppKit
import AutoCenterCore
import Foundation
import os

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let reopenNotificationName = Notification.Name("com.autocenter.app.openSettings")
    private nonisolated static let logger = Logger(subsystem: "com.autocenter.app", category: "app")

    private let preferencesStore = PreferencesStore()
    private let workerThread = AXWorkerThread()
    private lazy var windowSystem = AXWindowSystem(workerThread: workerThread)
    private let screenProvider = AppKitScreenProvider()
    private let inputStateProvider = CGInputStateProvider()
    private let workspaceMonitor = WorkspaceAppMonitor()
    private let permissionMonitor = AccessibilityPermissionMonitor()

    private lazy var engine = WindowLifecycleEngine(
        windowSystem: windowSystem,
        screenProvider: screenProvider,
        inputStateProvider: inputStateProvider,
        preferencesStore: preferencesStore,
        scheduler: workerThread
    )

    private var statusBarController: StatusBarController?
    private var settingsWindowController: SettingsWindowController?
    private var onboardingWindowController: OnboardingWindowController?
    private var preferencesObserverID: UUID?
    private var reopenObserverToken: (any NSObjectProtocol)?
    private nonisolated let settingsOpenLock = UnfairLock()
    private nonisolated(unsafe) var isSettingsWindowOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if terminateIfDuplicateInstanceRunning() {
            return
        }

        // Pure menu bar agent — no Dock icon, no Cmd+Tab entry.
        NSApp.setActivationPolicy(.accessory)
        installMinimalMainMenu()

        setupStatusBar()
        setupCallbacks()
        setupReopenListener()

        if permissionMonitor.checkNow() {
            startEngine()
        } else {
            statusBarController?.updateIcon()
            showOnboardingWindow()
            permissionMonitor.startWaitingForTrust()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionMonitor.stopWaitingForTrust()
        workspaceMonitor.stop()
        engine.stop()
        if let id = preferencesObserverID {
            preferencesStore.removeObserver(id)
        }
        if let token = reopenObserverToken {
            DistributedNotificationCenter.default().removeObserver(token)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if permissionMonitor.isTrusted {
            openSettingsWindow()
        } else {
            showOnboardingWindow()
        }
        return false
    }

    // MARK: - Setup

    /// Installs a minimal standard menu so Cmd+W closes Settings/Onboarding windows
    /// and standard Edit shortcuts work even though AutoCenter runs as an LSUIElement agent.
    private func installMinimalMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "AutoCenter")
        appMenu.addItem(withTitle: "Quit AutoCenter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func terminateIfDuplicateInstanceRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            return false
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != myPID }

        guard !duplicates.isEmpty else { return false }

        DistributedNotificationCenter.default().postNotificationName(
            Self.reopenNotificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        NSApp.terminate(nil)
        return true
    }

    private func setupReopenListener() {
        reopenObserverToken = DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.permissionMonitor.isTrusted {
                    self.openSettingsWindow()
                } else {
                    self.showOnboardingWindow()
                }
            }
        }
    }

    private func setupStatusBar() {
        let controller = StatusBarController(
            preferencesStore: preferencesStore,
            getFrontmostApp: { [weak self] in
                self?.workspaceMonitor.frontmostApp()
            },
            getIsTrusted: { [weak self] in
                self?.permissionMonitor.isTrusted ?? false
            }
        )

        controller.onWillOpenMenu = { [weak self] in
            _ = self?.permissionMonitor.checkNow()
        }

        controller.onToggleEnabled = { [weak self] in
            guard let self else { return }
            self.preferencesStore.update { $0.isEnabled.toggle() }
        }

        controller.onCenterCurrentWindow = { [weak self] app in
            self?.engine.centerActiveWindow(for: app)
        }

        controller.onToggleExcludeApp = { [weak self] bundleID in
            guard let self else { return }
            self.preferencesStore.update { prefs in
                if prefs.excludedBundleIDs.contains(bundleID) {
                    prefs.excludedBundleIDs.remove(bundleID)
                } else {
                    prefs.excludedBundleIDs.insert(bundleID)
                }
            }
        }

        controller.onSelectTargetScreenMode = { [weak self] mode in
            self?.preferencesStore.update { $0.targetScreenMode = mode }
        }

        controller.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
        }

        controller.onOpenPermissionOnboarding = { [weak self] in
            self?.showOnboardingWindow()
        }

        controller.onQuit = {
            NSApp.terminate(nil)
        }

        self.statusBarController = controller
    }

    private func setupCallbacks() {
        let engineRef = self.engine
        preferencesObserverID = preferencesStore.addObserver { [weak self] updated in
            engineRef.handlePreferencesChanged(updated)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.statusBarController?.updateIcon()
                    self.settingsWindowController?.viewModel.preferences = updated
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.statusBarController?.updateIcon()
                    self.settingsWindowController?.viewModel.preferences = updated
                }
            }
        }

        engine.onActivityEvent = { [weak self] latest in
            switch latest.outcome {
            case let .centered(from, to, size, screenName, attempt, raised):
                let action = raised ? "Centered & raised" : "Centered"
                Self.logger.info("\(action, privacy: .public) \(latest.appName, privacy: .public) (\(Int(size.width))x\(Int(size.height))) from (\(Int(from.x)),\(Int(from.y))) to (\(Int(to.x)),\(Int(to.y))) on \(screenName, privacy: .public) [attempt \(attempt)]")
            case let .raised(size, reason):
                Self.logger.info("Raised \(latest.appName, privacy: .public) (\(Int(size.width))x\(Int(size.height))) to front (\(reason.description, privacy: .public))")
            case let .skipped(reason):
                Self.logger.debug("Skipped \(latest.appName, privacy: .public): \(reason.description, privacy: .public)")
            }

            guard let self else { return }
            let shouldForwardToUI = self.settingsOpenLock.withLock { self.isSettingsWindowOpen }
            guard shouldForwardToUI else { return }

            DispatchQueue.main.async { [weak self] in
                self?.settingsWindowController?.viewModel.prependActivityEvent(latest)
            }
        }

        engine.onPermissionRevoked = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handlePermissionLost()
            }
        }

        permissionMonitor.onTrustChanged = { [weak self] trusted in
            guard let self else { return }
            Self.logger.info("Accessibility trust changed: \(trusted)")
            self.settingsWindowController?.viewModel.isAccessibilityTrusted = trusted
            self.statusBarController?.updateIcon()

            if trusted {
                self.closeOnboardingWindow()
                self.startEngine()
            } else {
                self.handlePermissionLost()
            }
        }

        workspaceMonitor.onAppLaunched = { [weak self] app in
            self?.engine.handleAppLaunched(app)
        }

        workspaceMonitor.onAppActivated = { [weak self] app in
            guard let self else { return }
            self.screenProvider.refreshActiveScreenOnMainThread()
            self.engine.handleAppActivated(app)
        }

        workspaceMonitor.onAppTerminated = { [weak self] pid in
            self?.engine.handleAppTerminated(pid: pid)
        }

        workspaceMonitor.onSystemDidWake = { [weak self] in
            guard let self else { return }
            self.screenProvider.refreshAsync()
            self.engine.handleSystemDidWake(runningApps: self.workspaceMonitor.currentRunningApps())
        }
    }

    private func startEngine() {
        Self.logger.info("Starting AutoCenter engine")
        screenProvider.refreshNowOnMainThread()
        workspaceMonitor.start()
        engine.start(runningApps: workspaceMonitor.currentRunningApps())
        statusBarController?.updateIcon()
    }

    private func handlePermissionLost() {
        workspaceMonitor.stop()
        engine.stop()
        permissionMonitor.markUntrustedAndWait()
        statusBarController?.updateIcon()
        settingsWindowController?.viewModel.isAccessibilityTrusted = false
    }

    // MARK: - Windows (lazily created, freed on close)

    private func openSettingsWindow() {
        if let existing = settingsWindowController {
            existing.present()
            return
        }

        let viewModel = SettingsViewModel(
            preferencesStore: preferencesStore,
            isAccessibilityTrusted: permissionMonitor.isTrusted,
            initialActivity: [],
            onClearActivity: { [weak self] in
                self?.engine.clearActivityHistory()
            },
            onOpenAccessibilitySettings: { [weak self] in
                self?.permissionMonitor.requestSystemPrompt()
                self?.permissionMonitor.openAccessibilitySettings()
            }
        )

        settingsOpenLock.withLock { isSettingsWindowOpen = true }

        let controller = SettingsWindowController(viewModel: viewModel) { [weak self] in
            guard let self else { return }
            self.settingsOpenLock.withLock { self.isSettingsWindowOpen = false }
            self.settingsWindowController = nil
        }
        settingsWindowController = controller
        engine.fetchActivityHistory { [weak self] history in
            DispatchQueue.main.async { [weak self] in
                self?.settingsWindowController?.viewModel.activityEvents = history
            }
        }
        controller.present()
    }

    private func showOnboardingWindow() {
        if let existing = onboardingWindowController {
            existing.present()
            return
        }

        let controller = OnboardingWindowController(
            onRequestAccess: { [weak self] in
                self?.permissionMonitor.requestSystemPrompt()
            },
            onOpenSettings: { [weak self] in
                self?.permissionMonitor.openAccessibilitySettings()
            },
            onRecheck: { [weak self] in
                self?.permissionMonitor.checkNow() ?? false
            },
            onDismiss: { [weak self] in
                self?.onboardingWindowController = nil
            }
        )
        onboardingWindowController = controller
        controller.present()
    }

    private func closeOnboardingWindow() {
        onboardingWindowController?.close()
        onboardingWindowController = nil
    }
}
