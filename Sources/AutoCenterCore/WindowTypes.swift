import CoreGraphics
import Foundation

public enum WindowIdentity: Hashable, Equatable, Sendable, CustomStringConvertible {
    case cgWindowID(UInt32)
    case fallback(pid: Int32, elementHash: Int)

    public var cgWindowIDValue: UInt32? {
        if case let .cgWindowID(id) = self {
            return id
        }
        return nil
    }

    public var description: String {
        switch self {
        case let .cgWindowID(id):
            return "wid:\(id)"
        case let .fallback(pid, hash):
            return "ax:\(pid):\(hash)"
        }
    }
}

public enum AppActivationPolicy: Equatable, Sendable {
    case regular
    case accessory
    case prohibited
}

public struct RunningAppInfo: Equatable, Sendable {
    public let pid: Int32
    public let bundleID: String?
    public let localizedName: String
    public let activationPolicy: AppActivationPolicy

    public init(
        pid: Int32,
        bundleID: String?,
        localizedName: String,
        activationPolicy: AppActivationPolicy
    ) {
        self.pid = pid
        self.bundleID = bundleID
        self.localizedName = localizedName
        self.activationPolicy = activationPolicy
    }
}

public struct WindowSnapshot: Equatable, Sendable {
    public let identity: WindowIdentity
    public let pid: Int32
    public let title: String?
    public let role: String?
    public let subrole: String?
    public let position: CGPoint?
    public let size: CGSize?
    public let isMinimized: Bool
    public let isFullScreen: Bool
    public let isModal: Bool
    public let isPositionSettable: Bool
    /// CoreGraphics window level (`0` = normal app window). `nil` if unavailable.
    public let windowLayer: Int?

    public init(
        identity: WindowIdentity,
        pid: Int32,
        title: String? = nil,
        role: String? = "AXWindow",
        subrole: String? = "AXStandardWindow",
        position: CGPoint?,
        size: CGSize?,
        isMinimized: Bool = false,
        isFullScreen: Bool = false,
        isModal: Bool = false,
        isPositionSettable: Bool = true,
        windowLayer: Int? = 0
    ) {
        self.identity = identity
        self.pid = pid
        self.title = title
        self.role = role
        self.subrole = subrole
        self.position = position
        self.size = size
        self.isMinimized = isMinimized
        self.isFullScreen = isFullScreen
        self.isModal = isModal
        self.isPositionSettable = isPositionSettable
        self.windowLayer = windowLayer
    }

    public var frame: CGRect? {
        guard let position, let size else { return nil }
        return CGRect(origin: position, size: size)
    }
}

public enum WindowSkipReason: Equatable, Sendable, CustomStringConvertible {
    case disabled
    case systemExcluded
    case userExcluded
    case nonRegularApp
    case invalidRole(String?)
    case unsupportedSubrole(String?)
    case minimized
    case fullScreen
    case nonNormalLayer(Int)
    case positionNotSettable
    case tooSmall(CGSize)
    case alreadyMaximized
    case alreadyCentered
    case userDragging
    case tabTearOffDrag
    case noScreenAvailable
    case windowGone
    case neverBecameReady

    public var description: String {
        switch self {
        case .disabled: return "Paused"
        case .systemExcluded: return "System/overlay app"
        case .userExcluded: return "Excluded app"
        case .nonRegularApp: return "Background/menu bar app"
        case let .invalidRole(role): return "Non-window role (\(role ?? "nil"))"
        case let .unsupportedSubrole(subrole): return "Subrole \(subrole ?? "nil")"
        case .minimized: return "Minimized"
        case .fullScreen: return "Full screen"
        case let .nonNormalLayer(layer): return "Floating layer (\(layer))"
        case .positionNotSettable: return "Position locked"
        case let .tooSmall(size): return "Too small (\(Int(size.width))×\(Int(size.height)))"
        case .alreadyMaximized: return "Maximized window"
        case .alreadyCentered: return "Already centered"
        case .userDragging: return "User interacting"
        case .tabTearOffDrag: return "Dragged tab/window"
        case .noScreenAvailable: return "No screen available"
        case .windowGone: return "Window closed"
        case .neverBecameReady: return "Placeholder window"
        }
    }
}

public enum WindowFilterDecision: Equatable, Sendable {
    case eligible
    case deferForReadiness
    case skip(WindowSkipReason)
}

public enum WindowFilter {
    public static let standardWindowRole = "AXWindow"
    public static let standardWindowSubrole = "AXStandardWindow"
    public static let dialogSubrole = "AXDialog"

    public static let minimumWindowSize = CGSize(width: 120, height: 80)

    /// Quick check on whether an application should even have an AXObserver attached.
    public static func shouldObserveApp(
        _ app: RunningAppInfo,
        preferences: AppPreferences
    ) -> WindowSkipReason? {
        if app.activationPolicy != .regular {
            return .nonRegularApp
        }
        if SystemAppDenylist.isSystemExcluded(bundleID: app.bundleID) {
            return .systemExcluded
        }
        if !preferences.excludedBundleIDs.isEmpty,
           let bundleID = app.bundleID,
           preferences.excludedBundleIDs.contains(bundleID)
        {
            return .userExcluded
        }
        return nil
    }

    /// Evaluates whether a window snapshot is eligible for centering, should be deferred briefly
    /// while waiting for size/attributes, or should be skipped permanently.
    public static func evaluate(
        window: WindowSnapshot,
        app: RunningAppInfo,
        preferences: AppPreferences
    ) -> WindowFilterDecision {
        if !preferences.isEnabled {
            return .skip(.disabled)
        }
        if let appSkip = shouldObserveApp(app, preferences: preferences) {
            return .skip(appSkip)
        }
        return evaluateWindowOnly(window: window, preferences: preferences)
    }

    /// Evaluates window-level eligibility when `preferences.isEnabled` and `shouldObserveApp`
    /// have already been verified by the caller.
    @inline(__always)
    internal static func evaluateWindowOnly(
        window: WindowSnapshot,
        preferences: AppPreferences
    ) -> WindowFilterDecision {
        if let layer = window.windowLayer, layer != 0 {
            return .skip(.nonNormalLayer(layer))
        }
        if window.isFullScreen {
            return .skip(.fullScreen)
        }
        if window.isMinimized {
            return .skip(.minimized)
        }

        // If role/subrole haven't populated yet right at creation, defer briefly.
        guard let role = window.role else {
            return .deferForReadiness
        }
        if role != standardWindowRole {
            return .skip(.invalidRole(role))
        }

        guard let subrole = window.subrole else {
            return .deferForReadiness
        }
        let isAllowedSubrole = subrole == standardWindowSubrole
            || (preferences.centerDialogs && subrole == dialogSubrole)
        if !isAllowedSubrole {
            return .skip(.unsupportedSubrole(subrole))
        }

        // Check geometry readiness. Some Electron/Chromium/Java apps emit AXWindowCreated
        // with 0x0 or placeholder sizes before laying out their content.
        guard let position = window.position, let size = window.size else {
            return .deferForReadiness
        }
        if !position.x.isFinite || !position.y.isFinite || !size.width.isFinite || !size.height.isFinite {
            return .deferForReadiness
        }
        if size.width < minimumWindowSize.width || size.height < minimumWindowSize.height {
            return .deferForReadiness
        }

        if !window.isPositionSettable {
            return .skip(.positionNotSettable)
        }

        return .eligible
    }
}

public enum WindowDiscoverySource: String, Sendable {
    case axWindowCreated
    case axFocusedWindowChanged
    case axMainWindowChanged
    case appActivated
    case newlyLaunchedAppInitialScan
    case manualCenter
}

public enum ActivityOutcome: Equatable, Sendable {
    case centered(from: CGPoint, to: CGPoint, size: CGSize, screenName: String, attempt: Int, raised: Bool = false)
    case raised(size: CGSize, centeringSkipReason: WindowSkipReason)
    case skipped(WindowSkipReason)
}

public struct ActivityEvent: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let appName: String
    public let bundleID: String?
    public let windowTitle: String?
    public let source: WindowDiscoverySource
    public let outcome: ActivityOutcome

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        appName: String,
        bundleID: String?,
        windowTitle: String?,
        source: WindowDiscoverySource,
        outcome: ActivityOutcome
    ) {
        self.id = id
        self.timestamp = timestamp
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.source = source
        self.outcome = outcome
    }
}
