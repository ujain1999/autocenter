import CoreGraphics
import Foundation

public enum ObserverAttachResult: Equatable, Sendable {
    case attached
    case transientFailure(code: Int32)
    case permanentFailure(code: Int32)
    case permissionDenied
}

public enum WindowSetPositionResult: Equatable, Sendable {
    case success
    case permissionDenied
    case invalidWindow
    case failure(code: Int32)
}

public enum WindowRaiseResult: Equatable, Sendable {
    case success
    case permissionDenied
    case invalidWindow
    case failure(code: Int32)
}

public enum WindowSnapshotResult: Equatable, Sendable {
    case snapshot(WindowSnapshot)
    case notFound
    case permissionDenied
}

public protocol WindowHandle: AnyObject, Sendable {
    var identity: WindowIdentity { get }
    var pid: Int32 { get }
}

public protocol WindowSystemProvider: AnyObject, Sendable {
    /// Returns all currently existing CGWindowIDs across all Spaces (used once at startup to avoid
    /// centering pre-existing windows on other Spaces or hidden/minimized windows).
    func allExistingCGWindowIDs() -> Set<UInt32>

    /// Returns currently alive CGWindowIDs across all Spaces for periodic pruning.
    func activeCGWindowIDs(forPID pid: Int32) -> Set<UInt32>

    /// Optimized pruning query: returns the subset of `candidateIDs` still alive and owned by `pid`.
    func liveCGWindowIDs(among candidateIDs: Set<UInt32>, forPID pid: Int32) -> Set<UInt32>

    /// Attaches an AXObserver to the given application PID.
    func attachObserver(
        forPID pid: Int32,
        handler: @escaping @Sendable (Int32, any WindowHandle, WindowDiscoverySource) -> Void
    ) -> ObserverAttachResult

    /// Detaches and releases the AXObserver for the given PID.
    func detachObserver(forPID pid: Int32)

    /// Detaches all observers.
    func detachAllObservers()

    /// Lists currently accessible AX windows for a PID.
    func windows(forPID pid: Int32) -> [any WindowHandle]

    /// Returns the currently focused window of the frontmost app (for manual "Center Active Window").
    func focusedWindow(forPID pid: Int32) -> (any WindowHandle)?

    /// Reads attributes for a window handle.
    func snapshot(for window: any WindowHandle) -> WindowSnapshotResult

    /// Lightweight attribute read during short post-creation stabilization, reusing static metadata
    /// (role, subrole, title, position settability, window layer) from `previous` to avoid redundant IPCs.
    func stabilizationSnapshot(for window: any WindowHandle, previous: WindowSnapshot) -> WindowSnapshotResult

    /// Lightweight single-attribute position read (e.g. for cross-monitor clamp verification).
    func position(for window: any WindowHandle) -> CGPoint?

    /// Lightweight single-attribute title read (e.g. for skipped tab tear-off drag logging).
    func title(for window: any WindowHandle) -> String?

    /// Sets the window's top-left AX position.
    func setPosition(_ point: CGPoint, for window: any WindowHandle) -> WindowSetPositionResult

    /// Raises the window to the top of its application's window stack and activates its owning
    /// application so the window rises above other applications.
    func raise(_ window: any WindowHandle) -> WindowRaiseResult
}

public extension WindowSystemProvider {
    func raise(_ window: any WindowHandle) -> WindowRaiseResult {
        .success
    }

    func liveCGWindowIDs(among candidateIDs: Set<UInt32>, forPID pid: Int32) -> Set<UInt32> {
        activeCGWindowIDs(forPID: pid)
    }

    func stabilizationSnapshot(for window: any WindowHandle, previous: WindowSnapshot) -> WindowSnapshotResult {
        snapshot(for: window)
    }

    func position(for window: any WindowHandle) -> CGPoint? {
        if case let .snapshot(snap) = snapshot(for: window) {
            return snap.position
        }
        return nil
    }

    func title(for window: any WindowHandle) -> String? {
        if case let .snapshot(snap) = snapshot(for: window) {
            return snap.title
        }
        return nil
    }
}

public protocol ScreenProvider: AnyObject, Sendable {
    func currentScreenLayout() -> ScreenLayoutSnapshot
}

public struct InputStateSnapshot: Equatable, Sendable {
    public let isPrimaryMouseButtonDown: Bool
    public let isAnyMouseButtonDown: Bool
    /// Mouse location in Quartz / AX top-left coordinates.
    public let mouseLocationAX: CGPoint?

    public init(
        isPrimaryMouseButtonDown: Bool,
        isAnyMouseButtonDown: Bool,
        mouseLocationAX: CGPoint?
    ) {
        self.isPrimaryMouseButtonDown = isPrimaryMouseButtonDown
        self.isAnyMouseButtonDown = isAnyMouseButtonDown
        self.mouseLocationAX = mouseLocationAX
    }
}

public protocol InputStateProvider: AnyObject, Sendable {
    func currentInputState() -> InputStateSnapshot
    func isPrimaryMouseButtonDown() -> Bool
    func isAnyMouseButtonDown() -> Bool
    func mouseLocationAX() -> CGPoint?
}

public extension InputStateProvider {
    func isPrimaryMouseButtonDown() -> Bool {
        currentInputState().isPrimaryMouseButtonDown
    }

    func isAnyMouseButtonDown() -> Bool {
        currentInputState().isAnyMouseButtonDown
    }

    func mouseLocationAX() -> CGPoint? {
        currentInputState().mouseLocationAX
    }
}

public protocol CancellableTask: AnyObject, Sendable {
    func cancel()
}

/// Abstracts timer scheduling and time so `WindowLifecycleEngine` runs deterministically in unit tests
/// AND executes on the dedicated AXWorkerThread CFRunLoop in production.
public protocol EngineScheduler: AnyObject, Sendable {
    var now: TimeInterval { get }
    /// True when an observer callback is already executing on this scheduler's serial thread,
    /// allowing the engine to handle it inline without allocating a closure or hopping runloops.
    var executesObserverCallbacksInline: Bool { get }
    func async(_ work: @escaping @Sendable () -> Void)
    @discardableResult
    func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> any CancellableTask
}

public extension EngineScheduler {
    var executesObserverCallbacksInline: Bool { false }
}
