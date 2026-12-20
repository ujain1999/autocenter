import Foundation
import os

/// Minimal-overhead wrapper around `os_unfair_lock` allocated at a stable heap address.
/// Avoids both `NSLock` ObjC dispatch and `OSAllocatedUnfairLock` stdlib resilience thunks.
public final class UnfairLock: @unchecked Sendable {
    private let lockPtr: UnsafeMutablePointer<os_unfair_lock>

    public init() {
        lockPtr = .allocate(capacity: 1)
        lockPtr.initialize(to: os_unfair_lock())
    }

    deinit {
        lockPtr.deinitialize(count: 1)
        lockPtr.deallocate()
    }

    @inline(__always)
    public func lock() {
        os_unfair_lock_lock(lockPtr)
    }

    @inline(__always)
    public func unlock() {
        os_unfair_lock_unlock(lockPtr)
    }

    @inline(__always)
    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(lockPtr)
        defer { os_unfair_lock_unlock(lockPtr) }
        return try body()
    }
}

public struct AppPreferences: Equatable, Codable, Sendable {
    public var isEnabled: Bool
    public var targetScreenMode: TargetScreenMode
    public var skipMaximizedWindows: Bool
    public var centerDialogs: Bool
    public var raiseNewWindows: Bool
    public var excludedBundleIDs: Set<String>

    public init(
        isEnabled: Bool = true,
        targetScreenMode: TargetScreenMode = .windowScreen,
        skipMaximizedWindows: Bool = true,
        centerDialogs: Bool = false,
        raiseNewWindows: Bool = true,
        excludedBundleIDs: Set<String> = []
    ) {
        self.isEnabled = isEnabled
        self.targetScreenMode = targetScreenMode
        self.skipMaximizedWindows = skipMaximizedWindows
        self.centerDialogs = centerDialogs
        self.raiseNewWindows = raiseNewWindows
        self.excludedBundleIDs = excludedBundleIDs
    }

    public static let `default` = AppPreferences()
}

/// Built-in system and overlay apps that should never have their windows repositioned.
public enum SystemAppDenylist {
    public static let exactBundleIDs: Set<String> = [
        "com.autocenter.app",
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.Spotlight",
        "com.apple.WindowManager",
        "com.apple.screencaptureui",
        "com.apple.loginwindow",
        "com.apple.SystemUIServer",
        "com.apple.TextInputMenuAgent",
        "com.apple.TextInputSwitcher",
        "com.apple.universalcontrol",
        "com.apple.VoiceOver",
        "com.apple.Siri",
        "com.apple.PIPAgent",
        "com.apple.AirPlayUIAgent",
        "com.apple.CoreLocationAgent",
        "com.apple.FolderActionsDispatcher",
        "com.apple.OSDUIHelper",
        "com.apple.ViewBridgeAuxiliary",
        "com.apple.accessibility.universalAccessAuthWarn",
        "com.apple.SecurityAgent",
        "com.apple.quicklook.QuickLookUIService",
        "com.apple.appkit.xpc.openAndSavePanelService",
        // Popular command-palette launchers that intentionally float in custom positions
        "com.raycast.macos",
        "com.runningwithcrayons.Alfred",
        "com.runningwithcrayons.Alfred-3",
        "com.runningwithcrayons.Alfred-4",
        "com.runningwithcrayons.Alfred-5",
        "at.obdev.LaunchBar",
        "com.pilotmoon.popclip",
    ]

    public static let bundleIDPrefixes: [String] = [
        "com.apple.inputmethod.",
        "com.apple.accessibility.",
    ]

    /// Precomputed fast-reject signature derived directly from `exactBundleIDs` and `bundleIDPrefixes`.
    /// Rejects non-matching third-party bundle IDs in ~2 ns without SipHash computation.
    private struct FastFilter {
        let minLength: Int
        let byte0Lo: UInt64
        let byte0Hi: UInt64
        let byte4Lo: UInt64
        let byte4Hi: UInt64
        let applePrefixUTF8: [UInt8]
        let inputMethodPrefixUTF8: [UInt8]
        let accessibilityPrefixUTF8: [UInt8]

        init() {
            var minLen = Int.max
            var b0Lo: UInt64 = 0
            var b0Hi: UInt64 = 0
            var b4Lo: UInt64 = 0
            var b4Hi: UInt64 = 0

            func record(_ s: String) {
                let bytes = Array(s.utf8)
                if bytes.count < minLen { minLen = bytes.count }
                if bytes.count > 4 {
                    let b0 = bytes[0]
                    if b0 < 64 { b0Lo |= (1 &<< UInt64(b0)) }
                    else if b0 < 128 { b0Hi |= (1 &<< UInt64(b0 - 64)) }
                    let b4 = bytes[4]
                    if b4 < 64 { b4Lo |= (1 &<< UInt64(b4)) }
                    else if b4 < 128 { b4Hi |= (1 &<< UInt64(b4 - 64)) }
                }
            }

            for id in SystemAppDenylist.exactBundleIDs { record(id) }
            for prefix in SystemAppDenylist.bundleIDPrefixes { record(prefix) }

            self.minLength = minLen
            self.byte0Lo = b0Lo
            self.byte0Hi = b0Hi
            self.byte4Lo = b4Lo
            self.byte4Hi = b4Hi
            self.applePrefixUTF8 = Array("com.apple.".utf8)
            self.inputMethodPrefixUTF8 = Array("com.apple.inputmethod.".utf8)
            self.accessibilityPrefixUTF8 = Array("com.apple.accessibility.".utf8)
        }

        @inline(__always)
        func mayMatch(_ utf8: String.UTF8View) -> Bool {
            let count = utf8.count
            guard count >= minLength else { return false }
            return utf8.withContiguousStorageIfAvailable { buf -> Bool in
                let b0 = buf[0]
                let b0Hit: Bool
                if b0 < 64 { b0Hit = (byte0Lo & (1 &<< UInt64(b0))) != 0 }
                else if b0 < 128 { b0Hit = (byte0Hi & (1 &<< UInt64(b0 - 64))) != 0 }
                else { return true }
                guard b0Hit else { return false }

                let b4 = buf[4]
                if b4 < 64 { return (byte4Lo & (1 &<< UInt64(b4))) != 0 }
                else if b4 < 128 { return (byte4Hi & (1 &<< UInt64(b4 - 64))) != 0 }
                else { return true }
            } ?? true
        }
    }

    private static let fastFilter = FastFilter()

    public static func isSystemExcluded(bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        let utf8 = bundleID.utf8
        guard fastFilter.mayMatch(utf8) else {
            return false
        }
        if exactBundleIDs.contains(bundleID) {
            return true
        }
        guard utf8.count >= 22, utf8.starts(with: fastFilter.applePrefixUTF8) else {
            return false
        }
        return utf8.starts(with: fastFilter.inputMethodPrefixUTF8)
            || utf8.starts(with: fastFilter.accessibilityPrefixUTF8)
    }
}

public final class PreferencesStore: @unchecked Sendable {
    private enum Keys {
        static let isEnabled = "autocenter.isEnabled"
        static let targetScreenMode = "autocenter.targetScreenMode"
        static let skipMaximizedWindows = "autocenter.skipMaximizedWindows"
        static let centerDialogs = "autocenter.centerDialogs"
        static let raiseNewWindows = "autocenter.raiseNewWindows"
        static let excludedBundleIDs = "autocenter.excludedBundleIDs"
    }

    private let defaults: UserDefaults
    private let lockPtr: UnsafeMutablePointer<os_unfair_lock>
    private var cached: AppPreferences
    private var _version: UInt64 = 1
    private var observers: [UUID: @Sendable (AppPreferences) -> Void] = [:]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let ptr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock())
        self.lockPtr = ptr
        self.cached = Self.load(from: defaults)
    }

    deinit {
        lockPtr.deinitialize(count: 1)
        lockPtr.deallocate()
    }

    public var current: AppPreferences {
        os_unfair_lock_lock(lockPtr)
        let v = cached
        os_unfair_lock_unlock(lockPtr)
        return v
    }

    public var version: UInt64 {
        os_unfair_lock_lock(lockPtr)
        let v = _version
        os_unfair_lock_unlock(lockPtr)
        return v
    }

    @inline(__always)
    internal func currentWithVersion() -> (preferences: AppPreferences, version: UInt64) {
        os_unfair_lock_lock(lockPtr)
        let pair = (cached, _version)
        os_unfair_lock_unlock(lockPtr)
        return pair
    }

    @discardableResult
    public func update(_ transform: (inout AppPreferences) -> Void) -> AppPreferences {
        let updated: AppPreferences
        let callbacks: [@Sendable (AppPreferences) -> Void]

        os_unfair_lock_lock(lockPtr)
        let previous = cached
        var copy = previous
        transform(&copy)
        cached = copy
        if copy != previous {
            _version &+= 1
            Self.saveDelta(from: previous, to: copy, in: defaults)
        }
        updated = copy
        callbacks = observers.isEmpty ? [] : Array(observers.values)
        os_unfair_lock_unlock(lockPtr)

        for callback in callbacks {
            callback(updated)
        }
        return updated
    }

    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable (AppPreferences) -> Void) -> UUID {
        let id = UUID()
        os_unfair_lock_lock(lockPtr)
        observers[id] = observer
        os_unfair_lock_unlock(lockPtr)
        return id
    }

    public func removeObserver(_ id: UUID) {
        os_unfair_lock_lock(lockPtr)
        observers.removeValue(forKey: id)
        os_unfair_lock_unlock(lockPtr)
    }

    private static func load(from defaults: UserDefaults) -> AppPreferences {
        let isEnabled = defaults.object(forKey: Keys.isEnabled) as? Bool ?? true
        let rawMode = defaults.string(forKey: Keys.targetScreenMode) ?? TargetScreenMode.windowScreen.rawValue
        let mode = TargetScreenMode(rawValue: rawMode) ?? .windowScreen
        let skipMaximized = defaults.object(forKey: Keys.skipMaximizedWindows) as? Bool ?? true
        let centerDialogs = defaults.object(forKey: Keys.centerDialogs) as? Bool ?? false
        let raiseNewWindows = defaults.object(forKey: Keys.raiseNewWindows) as? Bool ?? true
        let excludedList = defaults.stringArray(forKey: Keys.excludedBundleIDs) ?? []
        return AppPreferences(
            isEnabled: isEnabled,
            targetScreenMode: mode,
            skipMaximizedWindows: skipMaximized,
            centerDialogs: centerDialogs,
            raiseNewWindows: raiseNewWindows,
            excludedBundleIDs: Set(excludedList)
        )
    }

    private static func saveDelta(from previous: AppPreferences, to prefs: AppPreferences, in defaults: UserDefaults) {
        if prefs.isEnabled != previous.isEnabled {
            defaults.set(prefs.isEnabled, forKey: Keys.isEnabled)
        }
        if prefs.targetScreenMode != previous.targetScreenMode {
            defaults.set(prefs.targetScreenMode.rawValue, forKey: Keys.targetScreenMode)
        }
        if prefs.skipMaximizedWindows != previous.skipMaximizedWindows {
            defaults.set(prefs.skipMaximizedWindows, forKey: Keys.skipMaximizedWindows)
        }
        if prefs.centerDialogs != previous.centerDialogs {
            defaults.set(prefs.centerDialogs, forKey: Keys.centerDialogs)
        }
        if prefs.raiseNewWindows != previous.raiseNewWindows {
            defaults.set(prefs.raiseNewWindows, forKey: Keys.raiseNewWindows)
        }
        if prefs.excludedBundleIDs != previous.excludedBundleIDs {
            defaults.set(Array(prefs.excludedBundleIDs).sorted(), forKey: Keys.excludedBundleIDs)
        }
    }
}
