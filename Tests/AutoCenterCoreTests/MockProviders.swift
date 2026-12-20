import AutoCenterCore
import CoreGraphics
import Foundation

final class FakeScheduler: EngineScheduler, @unchecked Sendable {
    final class ScheduledItem: CancellableTask, @unchecked Sendable {
        let id: Int
        let fireTime: TimeInterval
        let work: @Sendable () -> Void
        var isCancelled = false

        init(id: Int, fireTime: TimeInterval, work: @escaping @Sendable () -> Void) {
            self.id = id
            self.fireTime = fireTime
            self.work = work
        }

        func cancel() {
            isCancelled = true
        }
    }

    private(set) var now: TimeInterval = 100.0
    private var immediateQueue: [@Sendable () -> Void] = []
    private var timers: [ScheduledItem] = []
    private var nextID = 1

    func async(_ work: @escaping @Sendable () -> Void) {
        immediateQueue.append(work)
    }

    @discardableResult
    func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> any CancellableTask {
        let item = ScheduledItem(id: nextID, fireTime: now + delay, work: work)
        nextID += 1
        timers.append(item)
        return item
    }

    func drainImmediate() {
        while !immediateQueue.isEmpty {
            let work = immediateQueue.removeFirst()
            work()
        }
    }

    func advance(by seconds: TimeInterval) {
        drainImmediate()
        let targetTime = now + seconds
        while true {
            let nextDue = timers
                .filter { !$0.isCancelled && $0.fireTime <= targetTime + 1e-9 }
                .min { a, b in
                    if abs(a.fireTime - b.fireTime) < 1e-9 {
                        return a.id < b.id
                    }
                    return a.fireTime < b.fireTime
                }

            guard let item = nextDue else { break }
            timers.removeAll { $0.id == item.id }
            now = item.fireTime
            item.work()
            drainImmediate()
        }
        now = targetTime
        timers.removeAll(where: \.isCancelled)
    }

    var pendingTimerCount: Int {
        timers.filter { !$0.isCancelled }.count
    }
}

final class MockWindowHandle: WindowHandle, @unchecked Sendable {
    let identity: WindowIdentity
    let pid: Int32

    init(identity: WindowIdentity, pid: Int32) {
        self.identity = identity
        self.pid = pid
    }

    convenience init(cgWindowID: UInt32, pid: Int32) {
        self.init(identity: .cgWindowID(cgWindowID), pid: pid)
    }
}

struct RecordedMove: Equatable, Sendable {
    let identity: WindowIdentity
    let targetOrigin: CGPoint
}

final class MockWindowSystem: WindowSystemProvider, @unchecked Sendable {
    var existingCGWindowIDs: Set<UInt32> = []
    var activeCGWindowIDsByPID: [Int32: Set<UInt32>] = [:]
    var snapshots: [WindowIdentity: WindowSnapshot] = [:]
    var handlesByPID: [Int32: [MockWindowHandle]] = [:]
    var focusedWindowByPID: [Int32: MockWindowHandle] = [:]

    var attachResultsByPID: [Int32: [ObserverAttachResult]] = [:]
    var observerHandlers: [Int32: @Sendable (Int32, any WindowHandle, WindowDiscoverySource) -> Void] = [:]
    var attachedPIDs: Set<Int32> = []
    var detachedPIDs: [Int32] = []

    var snapshotOverride: ((WindowIdentity) -> WindowSnapshotResult)?
    var setPositionOverride: ((WindowIdentity, CGPoint) -> WindowSetPositionResult)?
    var raiseOverride: ((WindowIdentity) -> WindowRaiseResult)?
    var clampFirstCrossMonitorMoveFor: Set<WindowIdentity> = []
    var recordedMoves: [RecordedMove] = []
    var recordedRaises: [WindowIdentity] = []

    func addWindow(_ snapshot: WindowSnapshot, focused: Bool = false) -> MockWindowHandle {
        let handle = MockWindowHandle(identity: snapshot.identity, pid: snapshot.pid)
        snapshots[snapshot.identity] = snapshot
        handlesByPID[snapshot.pid, default: []].append(handle)
        if let wid = snapshot.identity.cgWindowIDValue {
            activeCGWindowIDsByPID[snapshot.pid, default: []].insert(wid)
        }
        if focused {
            focusedWindowByPID[snapshot.pid] = handle
        }
        return handle
    }

    func updateWindow(_ identity: WindowIdentity, _ transform: (inout WindowSnapshot) -> Void) {
        guard var current = snapshots[identity] else { return }
        transform(&current)
        snapshots[identity] = current
    }

    func removeWindow(_ identity: WindowIdentity) {
        if let snap = snapshots.removeValue(forKey: identity) {
            handlesByPID[snap.pid]?.removeAll { $0.identity == identity }
            if focusedWindowByPID[snap.pid]?.identity == identity {
                focusedWindowByPID.removeValue(forKey: snap.pid)
            }
            if let wid = identity.cgWindowIDValue {
                activeCGWindowIDsByPID[snap.pid]?.remove(wid)
            }
        }
    }

    func emit(_ source: WindowDiscoverySource, for handle: MockWindowHandle) {
        observerHandlers[handle.pid]?(handle.pid, handle, source)
    }

    func allExistingCGWindowIDs() -> Set<UInt32> {
        existingCGWindowIDs
    }

    func activeCGWindowIDs(forPID pid: Int32) -> Set<UInt32> {
        activeCGWindowIDsByPID[pid] ?? []
    }

    func attachObserver(
        forPID pid: Int32,
        handler: @escaping @Sendable (Int32, any WindowHandle, WindowDiscoverySource) -> Void
    ) -> ObserverAttachResult {
        if var queue = attachResultsByPID[pid], !queue.isEmpty {
            let next = queue.removeFirst()
            attachResultsByPID[pid] = queue
            if next == .attached {
                observerHandlers[pid] = handler
                attachedPIDs.insert(pid)
            }
            return next
        }
        observerHandlers[pid] = handler
        attachedPIDs.insert(pid)
        return .attached
    }

    func detachObserver(forPID pid: Int32) {
        observerHandlers.removeValue(forKey: pid)
        attachedPIDs.remove(pid)
        detachedPIDs.append(pid)
    }

    func detachAllObservers() {
        let all = Array(attachedPIDs)
        for pid in all {
            detachObserver(forPID: pid)
        }
    }

    func windows(forPID pid: Int32) -> [any WindowHandle] {
        handlesByPID[pid] ?? []
    }

    func focusedWindow(forPID pid: Int32) -> (any WindowHandle)? {
        focusedWindowByPID[pid] ?? handlesByPID[pid]?.last
    }

    func snapshot(for window: any WindowHandle) -> WindowSnapshotResult {
        if let override = snapshotOverride {
            return override(window.identity)
        }
        guard let snap = snapshots[window.identity] else {
            return .notFound
        }
        return .snapshot(snap)
    }

    func setPosition(_ point: CGPoint, for window: any WindowHandle) -> WindowSetPositionResult {
        recordedMoves.append(RecordedMove(identity: window.identity, targetOrigin: point))

        if let override = setPositionOverride {
            return override(window.identity, point)
        }

        guard let snap = snapshots[window.identity] else {
            return .invalidWindow
        }

        let appliedPosition: CGPoint
        if clampFirstCrossMonitorMoveFor.remove(window.identity) != nil {
            // Simulate macOS WindowServer clamping the first cross-display setPosition at x - 200
            appliedPosition = CGPoint(x: point.x - 200, y: point.y)
        } else {
            appliedPosition = point
        }

        snapshots[window.identity] = WindowSnapshot(
            identity: snap.identity,
            pid: snap.pid,
            title: snap.title,
            role: snap.role,
            subrole: snap.subrole,
            position: appliedPosition,
            size: snap.size,
            isMinimized: snap.isMinimized,
            isFullScreen: snap.isFullScreen,
            isModal: snap.isModal,
            isPositionSettable: snap.isPositionSettable,
            windowLayer: snap.windowLayer
        )
        return .success
    }

    func raise(_ window: any WindowHandle) -> WindowRaiseResult {
        recordedRaises.append(window.identity)
        if let override = raiseOverride {
            return override(window.identity)
        }
        guard snapshots[window.identity] != nil else {
            return .invalidWindow
        }
        return .success
    }
}

final class MockScreenProvider: ScreenProvider, @unchecked Sendable {
    var layout: ScreenLayoutSnapshot

    init(layout: ScreenLayoutSnapshot) {
        self.layout = layout
    }

    func currentScreenLayout() -> ScreenLayoutSnapshot {
        layout
    }

    static func dualMonitorUserSetup() -> ScreenLayoutSnapshot {
        ScreenLayoutSnapshot.fromAppKit(
            [
                // Primary 1920x1080 with 57px left dock & 31px top menu bar
                AppKitScreenDescriptor(
                    id: 1,
                    name: "Primary Monitor",
                    frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                    visibleFrame: CGRect(x: 57, y: 0, width: 1863, height: 1049)
                ),
                // Secondary 1470x956 to the right, bottom aligned, 32px notch menu bar
                AppKitScreenDescriptor(
                    id: 2,
                    name: "Built-in Retina",
                    frame: CGRect(x: 1920, y: 0, width: 1470, height: 956),
                    visibleFrame: CGRect(x: 1920, y: 0, width: 1470, height: 924)
                ),
            ],
            activeScreenID: 1
        )
    }
}

final class MockInputStateProvider: InputStateProvider, @unchecked Sendable {
    var state = InputStateSnapshot(
        isPrimaryMouseButtonDown: false,
        isAnyMouseButtonDown: false,
        mouseLocationAX: CGPoint(x: 960, y: 540)
    )

    func currentInputState() -> InputStateSnapshot {
        state
    }
}
