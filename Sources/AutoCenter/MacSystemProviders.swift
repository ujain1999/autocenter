import AppKit
import ApplicationServices
import AutoCenterCore
import CoreGraphics
import Foundation
import os
import ServiceManagement

/// Maintains an immutable, thread-safe snapshot of display geometry in AX top-left coordinates.
/// Automatically refreshes whenever monitors, resolution, Dock, or menu bar settings change.
final class AppKitScreenProvider: ScreenProvider, @unchecked Sendable {
    private static let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

    private let lockPtr: UnsafeMutablePointer<os_unfair_lock>
    private var cachedSnapshot: ScreenLayoutSnapshot = .empty
    private var observerToken: (any NSObjectProtocol)?

    init() {
        let ptr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock())
        self.lockPtr = ptr

        if Thread.isMainThread {
            refreshNowOnMainThread()
        } else {
            DispatchQueue.main.sync {
                self.refreshNowOnMainThread()
            }
        }

        observerToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshNowOnMainThread()
        }
    }

    deinit {
        if let observerToken {
            NotificationCenter.default.removeObserver(observerToken)
        }
        lockPtr.deinitialize(count: 1)
        lockPtr.deallocate()
    }

    func currentScreenLayout() -> ScreenLayoutSnapshot {
        os_unfair_lock_lock(lockPtr)
        let snapshot = cachedSnapshot
        os_unfair_lock_unlock(lockPtr)
        return snapshot
    }

    func refreshAsync() {
        DispatchQueue.main.async { [weak self] in
            self?.refreshNowOnMainThread()
        }
    }

    /// Lightweight update of `activeScreenID` (called on app activation on main thread).
    @MainActor
    func refreshActiveScreenOnMainThread() {
        let activeID = NSScreen.main.flatMap(Self.displayID(for:))
        os_unfair_lock_lock(lockPtr)
        if cachedSnapshot.activeScreenID != activeID {
            cachedSnapshot = ScreenLayoutSnapshot(
                screens: cachedSnapshot.screens,
                activeScreenID: activeID
            )
        }
        os_unfair_lock_unlock(lockPtr)
    }

    /// Synchronously refreshes display frames on the main thread.
    func refreshNowOnMainThread() {
        let screens = NSScreen.screens
        let activeID = NSScreen.main.flatMap(Self.displayID(for:))
        var descriptors: [AppKitScreenDescriptor] = []
        descriptors.reserveCapacity(screens.count)
        for (index, screen) in screens.enumerated() {
            let id = Self.displayID(for: screen) ?? UInt32(index + 1)
            let name = screen.localizedName.isEmpty ? "Display \(index + 1)" : screen.localizedName
            descriptors.append(AppKitScreenDescriptor(
                id: id,
                name: name,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame
            ))
        }

        let snapshot = ScreenLayoutSnapshot.fromAppKit(descriptors, activeScreenID: activeID)
        os_unfair_lock_lock(lockPtr)
        cachedSnapshot = snapshot
        os_unfair_lock_unlock(lockPtr)
    }

    @inline(__always)
    private static func displayID(for screen: NSScreen) -> UInt32? {
        guard let number = screen.deviceDescription[screenNumberKey] as? NSNumber else { return nil }
        return number.uint32Value
    }
}

/// Thread-safe CoreGraphics input state reader (requires NO Input Monitoring permission).
final class CGInputStateProvider: InputStateProvider, @unchecked Sendable {
    @inline(__always)
    func isPrimaryMouseButtonDown() -> Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
    }

    @inline(__always)
    func isAnyMouseButtonDown() -> Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
            || CGEventSource.buttonState(.combinedSessionState, button: .center)
    }

    @inline(__always)
    func mouseLocationAX() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    func currentInputState() -> InputStateSnapshot {
        let leftDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        let anyDown = leftDown
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
            || CGEventSource.buttonState(.combinedSessionState, button: .center)
        let location = CGEvent(source: nil)?.location
        return InputStateSnapshot(
            isPrimaryMouseButtonDown: leftDown,
            isAnyMouseButtonDown: anyDown,
            mouseLocationAX: location
        )
    }
}

/// Bridges `NSWorkspace` app lifecycle events into `RunningAppInfo` callbacks.
@MainActor
final class WorkspaceAppMonitor {
    private var tokens: [any NSObjectProtocol] = []

    var onAppLaunched: ((RunningAppInfo) -> Void)?
    var onAppActivated: ((RunningAppInfo) -> Void)?
    var onAppTerminated: ((Int32) -> Void)?
    var onSystemDidWake: (() -> Void)?

    func start() {
        guard tokens.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter

        tokens.append(center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let info = Self.makeInfo(from: app)
            MainActor.assumeIsolated {
                self?.onAppLaunched?(info)
            }
        })

        tokens.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let info = Self.makeInfo(from: app)
            MainActor.assumeIsolated {
                self?.onAppActivated?(info)
            }
        })

        tokens.append(center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            MainActor.assumeIsolated {
                self?.onAppTerminated?(pid)
            }
        })

        tokens.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onSystemDidWake?()
            }
        })
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        for token in tokens {
            center.removeObserver(token)
        }
        tokens.removeAll()
    }

    func currentRunningApps() -> [RunningAppInfo] {
        let running = NSWorkspace.shared.runningApplications
        var result: [RunningAppInfo] = []
        result.reserveCapacity(running.count)
        for app in running {
            result.append(Self.makeInfo(from: app))
        }
        return result
    }

    func frontmostApp() -> RunningAppInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return Self.makeInfo(from: app)
    }

    nonisolated static func makeInfo(from app: NSRunningApplication) -> RunningAppInfo {
        let policy: AppActivationPolicy
        switch app.activationPolicy {
        case .regular: policy = .regular
        case .accessory: policy = .accessory
        case .prohibited: policy = .prohibited
        @unknown default: policy = .prohibited
        }

        let bundleID = app.bundleIdentifier
        let name = app.localizedName ?? bundleID ?? "App (\(app.processIdentifier))"
        return RunningAppInfo(
            pid: app.processIdentifier,
            bundleID: bundleID,
            localizedName: name,
            activationPolicy: policy
        )
    }
}

/// Monitors macOS Accessibility permission with instant notification delivery and zero polling once granted.
@MainActor
final class AccessibilityPermissionMonitor {
    private static let accessibilityAPINotification = Notification.Name("com.apple.accessibility.api")
    private nonisolated(unsafe) static let promptOptions: CFDictionary = [
        "AXTrustedCheckOptionPrompt" as CFString: kCFBooleanTrue!
    ] as CFDictionary
    private nonisolated(unsafe) static let noPromptOptions: CFDictionary = [
        "AXTrustedCheckOptionPrompt" as CFString: kCFBooleanFalse!
    ] as CFDictionary

    private var pollTimer: Timer?
    private var distributedObserver: (any NSObjectProtocol)?
    private var appActiveObserver: (any NSObjectProtocol)?
    private var waitingActivity: (any NSObjectProtocol)?
    private(set) var isTrusted: Bool = AXIsProcessTrusted()

    var onTrustChanged: ((Bool) -> Void)?

    @discardableResult
    func checkNow() -> Bool {
        let trusted = Self.queryTrustStatus()
        if trusted != isTrusted {
            isTrusted = trusted
            onTrustChanged?(trusted)
        }
        if trusted {
            stopWaitingForTrust()
        }
        return trusted
    }

    func markUntrustedAndWait() {
        isTrusted = false
        startWaitingForTrust()
    }

    func startWaitingForTrust() {
        if checkNow() { return }

        // Prevent App Nap from suspending our permission check while the user is in System Settings.
        if waitingActivity == nil {
            waitingActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Waiting for user to grant Accessibility permission"
            )
        }

        // Instant wakeup when macOS broadcasts an Accessibility database change.
        if distributedObserver == nil {
            distributedObserver = DistributedNotificationCenter.default().addObserver(
                forName: Self.accessibilityAPINotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    _ = self?.checkNow()
                    try? await Task.sleep(for: .milliseconds(250))
                    _ = self?.checkNow()
                }
            }
        }

        if appActiveObserver == nil {
            appActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    _ = self?.checkNow()
                }
            }
        }

        if pollTimer == nil {
            let timer = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    _ = self?.checkNow()
                }
            }
            timer.tolerance = 0.15
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
        }
    }

    func stopWaitingForTrust() {
        pollTimer?.invalidate()
        pollTimer = nil

        if let distributedObserver {
            DistributedNotificationCenter.default().removeObserver(distributedObserver)
            self.distributedObserver = nil
        }

        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
            self.appActiveObserver = nil
        }

        if let waitingActivity {
            ProcessInfo.processInfo.endActivity(waitingActivity)
            self.waitingActivity = nil
        }
    }

    func requestSystemPrompt() {
        _ = AXIsProcessTrustedWithOptions(Self.promptOptions)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func queryTrustStatus() -> Bool {
        AXIsProcessTrusted() || AXIsProcessTrustedWithOptions(Self.noPromptOptions)
    }
}

enum LoginItemManager {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static var statusDescription: String {
        switch SMAppService.mainApp.status {
        case .enabled:
            return "Enabled"
        case .requiresApproval:
            return "Needs approval in System Settings → Login Items"
        case .notRegistered, .notFound:
            return "Disabled"
        @unknown default:
            return "Unavailable"
        }
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return true
        } catch {
            return false
        }
    }
}
