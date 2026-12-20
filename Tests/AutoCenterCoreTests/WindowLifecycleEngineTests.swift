import AutoCenterCore
import CoreGraphics
import Foundation
import Testing

private final class TestHarness {
    let windowSystem = MockWindowSystem()
    let screenProvider: MockScreenProvider
    let inputProvider = MockInputStateProvider()
    let preferencesStore: PreferencesStore
    let scheduler = FakeScheduler()
    let engine: WindowLifecycleEngine
    let suiteName: String

    let finder = RunningAppInfo(pid: 100, bundleID: "com.apple.finder", localizedName: "Finder", activationPolicy: .regular)
    let chrome = RunningAppInfo(pid: 200, bundleID: "com.google.Chrome", localizedName: "Google Chrome", activationPolicy: .regular)
    let discord = RunningAppInfo(pid: 300, bundleID: "com.hnc.Discord", localizedName: "Discord", activationPolicy: .regular)

    init(
        layout: ScreenLayoutSnapshot = MockScreenProvider.dualMonitorUserSetup(),
        configuration: WindowLifecycleEngine.Configuration = .default
    ) {
        self.suiteName = "com.autocenter.engine.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        self.screenProvider = MockScreenProvider(layout: layout)
        self.preferencesStore = PreferencesStore(defaults: defaults)
        self.engine = WindowLifecycleEngine(
            windowSystem: windowSystem,
            screenProvider: screenProvider,
            inputStateProvider: inputProvider,
            preferencesStore: preferencesStore,
            scheduler: scheduler,
            configuration: configuration
        )
    }

    deinit {
        engine.stop()
        scheduler.drainImmediate()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }
}

@Suite("Window Lifecycle Engine")
struct WindowLifecycleEngineTests {
    @Test("Pre-existing windows including those on other Spaces are never centered")
    func preExistingWindowsNeverMoved() {
        let h = TestHarness()
        h.windowSystem.existingCGWindowIDs = [501, 502]
        let existing1 = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(501),
            pid: h.finder.pid,
            position: CGPoint(x: 80, y: 80),
            size: CGSize(width: 800, height: 600)
        ))
        let space2Window = MockWindowHandle(cgWindowID: 502, pid: h.finder.pid)
        h.windowSystem.snapshots[.cgWindowID(502)] = WindowSnapshot(
            identity: .cgWindowID(502),
            pid: h.finder.pid,
            position: CGPoint(x: 90, y: 90),
            size: CGSize(width: 800, height: 600)
        )

        h.engine.start(runningApps: [h.finder])
        h.scheduler.advance(by: 1.0)
        #expect(h.windowSystem.recordedMoves.isEmpty)

        h.windowSystem.focusedWindowByPID[h.finder.pid] = space2Window
        h.windowSystem.emit(.axFocusedWindowChanged, for: space2Window)
        h.engine.handleAppActivated(h.finder)
        h.windowSystem.emit(.axMainWindowChanged, for: existing1)
        h.scheduler.advance(by: 1.0)

        #expect(h.windowSystem.recordedMoves.isEmpty)
    }

    @Test("New window centers immediately and deduplicates burst notifications")
    func immediateCenterAndBurstDedup() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(900),
            pid: h.finder.pid,
            title: "Downloads",
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))

        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.windowSystem.emit(.axMainWindowChanged, for: handle)
        h.windowSystem.emit(.axFocusedWindowChanged, for: handle)
        h.scheduler.drainImmediate()

        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.recordedMoves[0].targetOrigin == CGPoint(x: 589, y: 256))

        h.scheduler.advance(by: 1.0)
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.scheduler.pendingTimerCount == 0)
    }

    @Test("Electron 0x0 placeholder window waits until real size arrives then centers")
    func electronDelayedSizing() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.discord])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(901),
            pid: h.discord.pid,
            position: .zero,
            size: .zero
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.recordedMoves.isEmpty)

        h.scheduler.advance(by: 0.12)
        h.windowSystem.updateWindow(.cgWindowID(901)) { snap in
            snap = WindowSnapshot(
                identity: snap.identity,
                pid: snap.pid,
                title: "Discord",
                position: CGPoint(x: 120, y: 80),
                size: CGSize(width: 1000, height: 700)
            )
        }

        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.recordedMoves[0].targetOrigin == CGPoint(x: 489, y: 206))
    }

    @Test("Permanent tiny helper window (e.g. 1920x30 bar) expires without ever moving")
    func tinyHelperWindowNeverMoved() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.discord])
        h.scheduler.drainImmediate()

        let bar = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9011),
            pid: h.discord.pid,
            position: .zero,
            size: CGSize(width: 1920, height: 30)
        ))
        h.windowSystem.emit(.axWindowCreated, for: bar)
        h.scheduler.advance(by: 3.0)

        #expect(h.windowSystem.recordedMoves.isEmpty)
        #expect(h.scheduler.pendingTimerCount == 0)
    }

    @Test("App restoring saved bounds and resizing right after creation is re-centered")
    func fightBackSessionRestoreDefeated() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.chrome])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(902),
            pid: h.chrome.pid,
            position: CGPoint(x: 80, y: 80),
            size: CGSize(width: 1000, height: 700)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.recordedMoves.count == 1)

        // App restores saved off-center bounds and resizes 80ms later
        h.scheduler.advance(by: 0.08)
        h.windowSystem.updateWindow(.cgWindowID(902)) { snap in
            snap = WindowSnapshot(
                identity: snap.identity,
                pid: snap.pid,
                position: CGPoint(x: 80, y: 80),
                size: CGSize(width: 1200, height: 800)
            )
        }

        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.recordedMoves.count == 2)
        #expect(h.windowSystem.snapshots[.cgWindowID(902)]?.position == CGPoint(x: 389, y: 156))
    }

    @Test("Window spawning already centered that jumps off-center 100ms later is caught")
    func alreadyCenteredThenJumpsOffCenter() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.discord])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9022),
            pid: h.discord.pid,
            position: CGPoint(x: 589, y: 256), // starts exact center for 800x600
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.recordedMoves.isEmpty)

        // 100ms later Electron loads saved window-state.json and jumps to top-left corner!
        h.scheduler.advance(by: 0.10)
        h.windowSystem.updateWindow(.cgWindowID(9022)) { snap in
            snap = WindowSnapshot(
                identity: snap.identity,
                pid: snap.pid,
                position: CGPoint(x: 100, y: 60),
                size: snap.size
            )
        }

        h.scheduler.advance(by: 0.4)
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.snapshots[.cgWindowID(9022)]?.position == CGPoint(x: 589, y: 256))
    }

    @Test("Stubborn app that rejects centering stops after maxCenterAttemptsPerWindow")
    func stubbornAppStopsAtMoveCap() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.chrome])
        h.scheduler.drainImmediate()

        // App accepts AX call (.success) but refuses to actually move its position
        h.windowSystem.setPositionOverride = { _, _ in .success }

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9025),
            pid: h.chrome.pid,
            position: CGPoint(x: 80, y: 80),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.advance(by: 2.0)

        #expect(h.windowSystem.recordedMoves.count == 3)
        #expect(h.scheduler.pendingTimerCount == 0)
    }

    @Test("User grabbing window during stabilization immediately aborts without fighting")
    func userDragDuringStabilizationAborts() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.chrome])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(903),
            pid: h.chrome.pid,
            position: CGPoint(x: 80, y: 80),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.recordedMoves.count == 1)

        h.scheduler.advance(by: 0.04)
        h.inputProvider.state = InputStateSnapshot(
            isPrimaryMouseButtonDown: true,
            isAnyMouseButtonDown: true,
            mouseLocationAX: CGPoint(x: 700, y: 270)
        )
        h.windowSystem.updateWindow(.cgWindowID(903)) { snap in
            snap = WindowSnapshot(
                identity: snap.identity,
                pid: snap.pid,
                position: CGPoint(x: 200, y: 200),
                size: snap.size
            )
        }

        h.scheduler.advance(by: 1.0)
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.snapshots[.cgWindowID(903)]?.position == CGPoint(x: 200, y: 200))
    }

    @Test("Tab tear-off drag is detected and not hijacked")
    func tabTearOffDragSkipped() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.chrome])
        h.scheduler.drainImmediate()

        h.inputProvider.state = InputStateSnapshot(
            isPrimaryMouseButtonDown: true,
            isAnyMouseButtonDown: true,
            mouseLocationAX: CGPoint(x: 400, y: 120)
        )
        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(904),
            pid: h.chrome.pid,
            position: CGPoint(x: 200, y: 100),
            size: CGSize(width: 900, height: 650)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.advance(by: 0.2)

        #expect(h.windowSystem.recordedMoves.isEmpty)
    }

    @Test("Quick button click still centers after mouse-up even if cursor flicks away")
    func quickClickStillCenters() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.chrome])
        h.scheduler.drainImmediate()

        h.inputProvider.state = InputStateSnapshot(
            isPrimaryMouseButtonDown: true,
            isAnyMouseButtonDown: true,
            mouseLocationAX: CGPoint(x: 400, y: 120)
        )
        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(905),
            pid: h.chrome.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.recordedMoves.isEmpty)

        h.scheduler.advance(by: 0.03)
        h.inputProvider.state = InputStateSnapshot(
            isPrimaryMouseButtonDown: false,
            isAnyMouseButtonDown: false,
            mouseLocationAX: CGPoint(x: 560, y: 310)
        )

        h.scheduler.advance(by: 0.2)
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.snapshots[.cgWindowID(905)]?.position == CGPoint(x: 589, y: 256))
    }

    @Test("Newly launched app retries transient observer attach failures and centers first window")
    func launchRetryAndInitialWindow() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        h.windowSystem.attachResultsByPID[h.chrome.pid] = [
            .transientFailure(code: -25204),
            .transientFailure(code: -25204),
            .attached,
        ]
        _ = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(910),
            pid: h.chrome.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))

        h.engine.handleAppLaunched(h.chrome)
        h.scheduler.advance(by: 1.0)

        #expect(h.windowSystem.attachedPIDs.contains(h.chrome.pid))
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.snapshots[.cgWindowID(910)]?.position == CGPoint(x: 589, y: 256))
    }

    @Test("Newly launched app follow-up scan catches silent initial window")
    func launchFollowUpScanCatchesSilentWindow() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        h.engine.handleAppLaunched(h.discord)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.attachedPIDs.contains(h.discord.pid))

        h.scheduler.advance(by: 0.15)
        _ = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(911),
            pid: h.discord.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))

        h.scheduler.advance(by: 0.30)
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.snapshots[.cgWindowID(911)]?.position == CGPoint(x: 589, y: 256))
    }

    @Test("App activation arriving before launch notification still centers initial window")
    func activationBeforeLaunchStillCenters() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        _ = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(912),
            pid: h.discord.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))

        h.engine.handleAppActivated(h.discord)
        h.scheduler.drainImmediate()

        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.snapshots[.cgWindowID(912)]?.position == CGPoint(x: 589, y: 256))
    }

    @Test("Cross-monitor clamp retries once and locks target screen during stabilization")
    func crossMonitorClampAndTargetLock() {
        let h = TestHarness()
        h.preferencesStore.update { $0.targetScreenMode = .mouseScreen }
        h.inputProvider.state = InputStateSnapshot(
            isPrimaryMouseButtonDown: false,
            isAnyMouseButtonDown: false,
            mouseLocationAX: CGPoint(x: 2400, y: 500)
        )

        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(920),
            pid: h.finder.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.clampFirstCrossMonitorMoveFor.insert(.cgWindowID(920))

        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()

        #expect(h.windowSystem.recordedMoves.count == 2)
        #expect(h.windowSystem.snapshots[.cgWindowID(920)]?.position == CGPoint(x: 2255, y: 318))

        // Move mouse back to primary monitor during stabilization -> window must NOT teleport
        h.inputProvider.state = InputStateSnapshot(
            isPrimaryMouseButtonDown: false,
            isAnyMouseButtonDown: false,
            mouseLocationAX: CGPoint(x: 400, y: 400)
        )
        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.snapshots[.cgWindowID(920)]?.position == CGPoint(x: 2255, y: 318))
    }

    @Test("Negative-coordinate left monitor centers windows accurately")
    func negativeCoordinateLeftMonitor() {
        let layout = ScreenLayoutSnapshot.fromAppKit([
            AppKitScreenDescriptor(
                id: 1,
                name: "Primary",
                frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1055)
            ),
            AppKitScreenDescriptor(
                id: 2,
                name: "Left Display",
                frame: CGRect(x: -1440, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: -1440, y: 0, width: 1440, height: 875)
            ),
        ])
        let h = TestHarness(layout: layout)
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(925),
            pid: h.finder.pid,
            position: CGPoint(x: -1400, y: 220),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()

        // Left display axVisibleFrame = (-1440, 205, 1440, 875)
        // x = -1440 + round((1440 - 800)/2) = -1120
        // y = 205 + round((875 - 600)/2) = 205 + 138 = 343
        #expect(h.windowSystem.snapshots[.cgWindowID(925)]?.position == CGPoint(x: -1120, y: 343))
    }

    @Test("Fallback identity upgrading to CGWindowID prevents duplicate sessions")
    func fallbackIdentityUpgradePreventsDuplicate() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.chrome])
        h.scheduler.drainImmediate()

        let fallbackHandle = MockWindowHandle(identity: .fallback(pid: h.chrome.pid, elementHash: 777), pid: h.chrome.pid)
        h.windowSystem.snapshots[fallbackHandle.identity] = WindowSnapshot(
            identity: .cgWindowID(929), // snapshot resolves the real CGWindowID!
            pid: h.chrome.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        )
        h.windowSystem.emit(.axWindowCreated, for: fallbackHandle)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.recordedMoves.count == 1)

        // Subsequent focusedWindowChanged arrives with the real CGWindowID
        let realHandle = MockWindowHandle(cgWindowID: 929, pid: h.chrome.pid)
        h.windowSystem.snapshots[.cgWindowID(929)] = WindowSnapshot(
            identity: .cgWindowID(929),
            pid: h.chrome.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        )
        h.windowSystem.emit(.axFocusedWindowChanged, for: realHandle)
        h.scheduler.drainImmediate()

        // Must NOT spawn a second move from focusedWindowChanged because 929 was marked known!
        #expect(h.windowSystem.recordedMoves.count == 1)
    }

    @Test("Pause and resume does not retroactively move windows opened while paused")
    func pauseAndResume() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        let paused = h.preferencesStore.update { $0.isEnabled = false }
        h.engine.handlePreferencesChanged(paused)
        h.scheduler.drainImmediate()

        let pausedWin = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(930),
            pid: h.finder.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.existingCGWindowIDs.insert(930)
        h.windowSystem.emit(.axWindowCreated, for: pausedWin)
        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.recordedMoves.isEmpty)

        let resumed = h.preferencesStore.update { $0.isEnabled = true }
        h.engine.handlePreferencesChanged(resumed)
        h.windowSystem.emit(.axFocusedWindowChanged, for: pausedWin)
        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.recordedMoves.isEmpty)

        let freshWin = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(931),
            pid: h.finder.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: freshWin)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.recordedMoves[0].identity == .cgWindowID(931))
    }

    @Test("App termination cleans up observers and cancels pending timers")
    func appTerminationCleanup() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder, h.chrome])
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.attachedPIDs.contains(h.chrome.pid))

        let placeholder = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(940),
            pid: h.chrome.pid,
            position: .zero,
            size: .zero
        ))
        h.windowSystem.emit(.axWindowCreated, for: placeholder)
        h.scheduler.drainImmediate()
        #expect(h.scheduler.pendingTimerCount > 0)

        h.engine.handleAppTerminated(pid: h.chrome.pid)
        h.scheduler.drainImmediate()

        #expect(!h.windowSystem.attachedPIDs.contains(h.chrome.pid))
        #expect(h.scheduler.pendingTimerCount == 0)
    }

    @Test("Display unplugged during stabilization falls back cleanly to remaining display")
    func monitorUnpluggedMidSession() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(945),
            pid: h.finder.pid,
            position: CGPoint(x: 2000, y: 200), // on Secondary
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.snapshots[.cgWindowID(945)]?.position == CGPoint(x: 2255, y: 318))

        // Unplug Secondary monitor mid-stabilization & app nudges window to primary
        let primaryOnly = ScreenLayoutSnapshot(screens: [h.screenProvider.layout.screens[0]], activeScreenID: 1)
        h.screenProvider.layout = primaryOnly
        h.windowSystem.updateWindow(.cgWindowID(945)) { snap in
            snap = WindowSnapshot(
                identity: snap.identity,
                pid: snap.pid,
                position: CGPoint(x: 100, y: 100),
                size: snap.size
            )
        }

        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.snapshots[.cgWindowID(945)]?.position == CGPoint(x: 589, y: 256))
    }

    @Test("Permission revocation stops engine and triggers callback")
    func permissionRevocation() {
        let h = TestHarness()
        final class Flag: @unchecked Sendable { var called = false }
        let flag = Flag()
        h.engine.onPermissionRevoked = { flag.called = true }

        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        h.windowSystem.setPositionOverride = { _, _ in .permissionDenied }

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(950),
            pid: h.finder.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()

        #expect(flag.called)
        #expect(h.windowSystem.attachedPIDs.isEmpty)
    }

    @Test("Manual center works even when paused or app is excluded")
    func manualCenterBypassesPauseAndExclusion() {
        let h = TestHarness()
        h.preferencesStore.update {
            $0.isEnabled = false
            $0.excludedBundleIDs.insert(h.finder.bundleID!)
        }

        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        _ = h.windowSystem.addWindow(
            WindowSnapshot(
                identity: .cgWindowID(960),
                pid: h.finder.pid,
                position: CGPoint(x: 100, y: 100),
                size: CGSize(width: 800, height: 600)
            ),
            focused: true
        )

        h.engine.centerActiveWindow(for: h.finder)
        h.scheduler.drainImmediate()

        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.snapshots[.cgWindowID(960)]?.position == CGPoint(x: 589, y: 256))
    }

    @Test("Dynamic app exclusion detaches observer and re-including re-attaches without jumping existing windows")
    func dynamicAppExclusion() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder, h.chrome])
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.attachedPIDs.contains(h.chrome.pid))

        // Exclude Chrome
        let excluded = h.preferencesStore.update { $0.excludedBundleIDs.insert(h.chrome.bundleID!) }
        h.engine.handlePreferencesChanged(excluded)
        h.scheduler.drainImmediate()
        #expect(!h.windowSystem.attachedPIDs.contains(h.chrome.pid))

        // Open a window while Chrome is excluded
        _ = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(965),
            pid: h.chrome.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))

        // Re-include Chrome -> re-attaches observer, does NOT move existing window 965
        let included = h.preferencesStore.update { $0.excludedBundleIDs.remove(h.chrome.bundleID!) }
        h.engine.handlePreferencesChanged(included)
        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.attachedPIDs.contains(h.chrome.pid))
        #expect(h.windowSystem.recordedMoves.isEmpty)

        // New window 966 opened after re-inclusion IS centered!
        let newWin = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(966),
            pid: h.chrome.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: newWin)
        h.scheduler.drainImmediate()
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.recordedMoves[0].identity == .cgWindowID(966))
    }

    @Test("Slow cold-start app creating silent window at +0.9s is caught by second follow-up scan")
    func slowColdStartCaughtBySecondFollowUpScan() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        h.engine.handleAppLaunched(h.discord)
        h.scheduler.advance(by: 0.90)

        // Heavy app (e.g. Office / Electron cold start) finally creates its first window at +0.90s
        _ = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9115),
            pid: h.discord.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))

        h.scheduler.advance(by: 0.40)
        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.snapshots[.cgWindowID(9115)]?.position == CGPoint(x: 589, y: 256))
    }

    @Test("Permission revocation detected during snapshot read stops engine immediately")
    func permissionRevocationOnSnapshotRead() {
        let h = TestHarness()
        final class Flag: @unchecked Sendable { var called = false }
        let flag = Flag()
        h.engine.onPermissionRevoked = { flag.called = true }

        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        h.windowSystem.snapshotOverride = { _ in .permissionDenied }
        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(951),
            pid: h.finder.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()

        #expect(flag.called)
        #expect(h.windowSystem.attachedPIDs.isEmpty)
    }

    @Test("System wake attaches missing observers without moving pre-existing windows")
    func systemWakeRecovery() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        // Suppose Chrome launched during sleep or had its observer dropped
        _ = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(970),
            pid: h.chrome.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.existingCGWindowIDs.insert(970)

        h.engine.handleSystemDidWake(runningApps: [h.finder, h.chrome])
        h.scheduler.advance(by: 1.0)

        #expect(h.windowSystem.attachedPIDs.contains(h.chrome.pid))
        #expect(h.windowSystem.recordedMoves.isEmpty)
    }

    @Test("High-volume stress test handles 450 windows across 15 apps with zero leaked timers")
    func highVolumeStressTest() {
        let h = TestHarness()
        let apps: [RunningAppInfo] = (1...15).map { i in
            RunningAppInfo(
                pid: Int32(1000 + i),
                bundleID: "com.stress.app\(i)",
                localizedName: "App \(i)",
                activationPolicy: .regular
            )
        }

        h.engine.start(runningApps: apps)
        h.scheduler.drainImmediate()

        var nextID: UInt32 = 5000
        for round in 0..<30 {
            for app in apps {
                let wid = nextID
                nextID += 1
                let handle = h.windowSystem.addWindow(WindowSnapshot(
                    identity: .cgWindowID(wid),
                    pid: app.pid,
                    title: "Win \(round)",
                    position: CGPoint(x: 80 + CGFloat(round), y: 80),
                    size: CGSize(width: 800, height: 600)
                ))
                h.windowSystem.emit(.axWindowCreated, for: handle)
                if round % 3 == 0 {
                    h.windowSystem.emit(.axFocusedWindowChanged, for: handle)
                }
            }
            h.scheduler.advance(by: 0.05)
        }

        h.scheduler.advance(by: 2.0)

        #expect(h.windowSystem.recordedMoves.count == 30 * 15)
        #expect(h.scheduler.pendingTimerCount == 0)
    }

    @Test("Activity ring buffer preserves newest-first order across onActivityEvent, onActivityUpdated, and clear")
    func activityRingBufferAndCallbacks() {
        var config = WindowLifecycleEngine.Configuration.default
        config.maxActivityHistory = 5
        let h = TestHarness(configuration: config)

        final class Collector: @unchecked Sendable {
            var singleEvents: [ActivityEvent] = []
            var snapshots: [[ActivityEvent]] = []
            var fetched: [ActivityEvent] = []
        }
        let collector = Collector()
        h.engine.onActivityEvent = { event in
            collector.singleEvents.append(event)
        }

        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        // Record 7 events while onActivityUpdated is nil (ring buffer mode)
        for i in 1...7 {
            let handle = h.windowSystem.addWindow(WindowSnapshot(
                identity: .cgWindowID(UInt32(8000 + i)),
                pid: h.finder.pid,
                title: "Doc \(i)",
                position: CGPoint(x: 100, y: 100),
                size: CGSize(width: 800, height: 600)
            ))
            h.windowSystem.emit(.axWindowCreated, for: handle)
            h.scheduler.drainImmediate()
        }

        #expect(collector.singleEvents.count == 7)
        #expect(Set(collector.singleEvents.map(\.id)).count == 7)

        h.engine.fetchActivityHistory { events in
            collector.fetched = events
        }
        h.scheduler.drainImmediate()
        #expect(collector.fetched.map(\.windowTitle) == ["Doc 7", "Doc 6", "Doc 5", "Doc 4", "Doc 3"])

        // Now attach onActivityUpdated and record 1 more event -> seamless transition
        h.engine.onActivityUpdated = { events in
            collector.snapshots.append(events)
        }
        let handle8 = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(8008),
            pid: h.finder.pid,
            title: "Doc 8",
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle8)
        h.scheduler.drainImmediate()
        #expect(collector.snapshots.last?.map(\.windowTitle) == ["Doc 8", "Doc 7", "Doc 6", "Doc 5", "Doc 4"])

        h.engine.clearActivityHistory()
        h.scheduler.drainImmediate()
        #expect(collector.snapshots.last?.isEmpty == true)
    }

    @Test("Per-PID known window pruning removes closed windows while retaining live and active ones")
    func perPIDWindowPruning() {
        var config = WindowLifecycleEngine.Configuration.default
        config.perPIDPruneThreshold = 3
        let h = TestHarness(configuration: config)
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        // Create and finish 4 windows, then close the first 3 so pruning triggers on the 5th
        for i in 1...4 {
            let wid = UInt32(8500 + i)
            let handle = h.windowSystem.addWindow(WindowSnapshot(
                identity: .cgWindowID(wid),
                pid: h.finder.pid,
                title: "W \(i)",
                position: CGPoint(x: 100, y: 100),
                size: CGSize(width: 800, height: 600)
            ))
            h.windowSystem.emit(.axWindowCreated, for: handle)
            h.scheduler.advance(by: 1.0)
        }

        h.windowSystem.removeWindow(.cgWindowID(8501))
        h.windowSystem.removeWindow(.cgWindowID(8502))
        h.windowSystem.removeWindow(.cgWindowID(8503))

        let handle5 = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(8505),
            pid: h.finder.pid,
            title: "W 5",
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle5)
        h.scheduler.advance(by: 1.0)

        // Window 8504 is still alive -> focus change must NOT re-center it
        let alive4 = MockWindowHandle(cgWindowID: 8504, pid: h.finder.pid)
        h.windowSystem.updateWindow(.cgWindowID(8504)) { snap in
            snap = WindowSnapshot(identity: snap.identity, pid: snap.pid, position: CGPoint(x: 120, y: 120), size: snap.size)
        }
        let movesBefore = h.windowSystem.recordedMoves.count
        h.windowSystem.emit(.axFocusedWindowChanged, for: alive4)
        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.recordedMoves.count == movesBefore)
    }

    @Test("Fast-path provider methods minimize full snapshot and full input queries on normal window lifecycle")
    func fastPathProviderMethodsUsed() {
        final class FastPathTrackingWindowSystem: WindowSystemProvider, @unchecked Sendable {
            let inner = MockWindowSystem()
            var fullSnapshots = 0
            var stabilizationSnapshots = 0
            var positionReads = 0
            var titleReads = 0
            var livePruneQueries = 0
            var raiseCalls = 0

            func allExistingCGWindowIDs() -> Set<UInt32> { inner.allExistingCGWindowIDs() }
            func activeCGWindowIDs(forPID pid: Int32) -> Set<UInt32> { inner.activeCGWindowIDs(forPID: pid) }
            func liveCGWindowIDs(among candidateIDs: Set<UInt32>, forPID pid: Int32) -> Set<UInt32> {
                livePruneQueries += 1
                return inner.activeCGWindowIDs(forPID: pid).intersection(candidateIDs)
            }
            func attachObserver(forPID pid: Int32, handler: @escaping @Sendable (Int32, any WindowHandle, WindowDiscoverySource) -> Void) -> ObserverAttachResult {
                inner.attachObserver(forPID: pid, handler: handler)
            }
            func detachObserver(forPID pid: Int32) { inner.detachObserver(forPID: pid) }
            func detachAllObservers() { inner.detachAllObservers() }
            func windows(forPID pid: Int32) -> [any WindowHandle] { inner.windows(forPID: pid) }
            func focusedWindow(forPID pid: Int32) -> (any WindowHandle)? { inner.focusedWindow(forPID: pid) }
            func snapshot(for window: any WindowHandle) -> WindowSnapshotResult {
                fullSnapshots += 1
                return inner.snapshot(for: window)
            }
            func stabilizationSnapshot(for window: any WindowHandle, previous: WindowSnapshot) -> WindowSnapshotResult {
                stabilizationSnapshots += 1
                return inner.snapshot(for: window)
            }
            func position(for window: any WindowHandle) -> CGPoint? {
                positionReads += 1
                if case let .snapshot(s) = inner.snapshot(for: window) { return s.position }
                return nil
            }
            func title(for window: any WindowHandle) -> String? {
                titleReads += 1
                if case let .snapshot(s) = inner.snapshot(for: window) { return s.title }
                return nil
            }
            func setPosition(_ point: CGPoint, for window: any WindowHandle) -> WindowSetPositionResult {
                inner.setPosition(point, for: window)
            }
            func raise(_ window: any WindowHandle) -> WindowRaiseResult {
                raiseCalls += 1
                return inner.raise(window)
            }
        }

        final class FastPathTrackingInput: InputStateProvider, @unchecked Sendable {
            var fullCalls = 0
            var primaryButtonCalls = 0
            var anyButtonCalls = 0
            var mouseLocationCalls = 0
            func currentInputState() -> InputStateSnapshot {
                fullCalls += 1
                return InputStateSnapshot(isPrimaryMouseButtonDown: false, isAnyMouseButtonDown: false, mouseLocationAX: CGPoint(x: 960, y: 540))
            }
            func isPrimaryMouseButtonDown() -> Bool { primaryButtonCalls += 1; return false }
            func isAnyMouseButtonDown() -> Bool { anyButtonCalls += 1; return false }
            func mouseLocationAX() -> CGPoint? { mouseLocationCalls += 1; return CGPoint(x: 960, y: 540) }
        }

        let suiteName = "com.autocenter.tests.fastpath.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let ws = FastPathTrackingWindowSystem()
        let sp = MockScreenProvider(layout: MockScreenProvider.dualMonitorUserSetup())
        let ip = FastPathTrackingInput()
        let store = PreferencesStore(defaults: defaults)
        let sched = FakeScheduler()
        let engine = WindowLifecycleEngine(
            windowSystem: ws,
            screenProvider: sp,
            inputStateProvider: ip,
            preferencesStore: store,
            scheduler: sched
        )

        let finder = RunningAppInfo(pid: 100, bundleID: "com.apple.finder", localizedName: "Finder", activationPolicy: .regular)
        engine.start(runningApps: [finder])
        sched.drainImmediate()

        let handle = ws.inner.addWindow(WindowSnapshot(
            identity: .cgWindowID(9991),
            pid: finder.pid,
            title: "Fast",
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        ws.inner.emit(.axWindowCreated, for: handle)
        sched.advance(by: 1.0)

        // Default windowScreen mode: 1 full snapshot + 3 lightweight stabilization snapshots,
        // 1 single raise call (never repeated during stabilization),
        // ZERO full currentInputState() calls, ZERO mouseLocationAX() (CGEvent) calls!
        #expect(ws.fullSnapshots == 1)
        #expect(ws.stabilizationSnapshots == 3)
        #expect(ws.raiseCalls == 1)
        #expect(ip.fullCalls == 0)
        #expect(ip.mouseLocationCalls == 0)
        #expect(ip.primaryButtonCalls == 1)
        #expect(ip.anyButtonCalls == 3)
    }

    @Test("New window rises to top once even when stabilization re-centers it")
    func newWindowRisesOnceAcrossStabilization() {
        let h = TestHarness()
        let powerpoint = RunningAppInfo(
            pid: 400,
            bundleID: "com.microsoft.Powerpoint",
            localizedName: "Microsoft PowerPoint",
            activationPolicy: .regular
        )
        final class Collector: @unchecked Sendable {
            var events: [ActivityEvent] = []
        }
        let collector = Collector()
        h.engine.onActivityEvent = { collector.events.append($0) }

        h.engine.start(runningApps: [h.finder, powerpoint])
        h.scheduler.drainImmediate()

        let pptHandle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9901),
            pid: powerpoint.pid,
            title: "Q4 Deck.pptx",
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 1000, height: 700)
        ))
        h.windowSystem.emit(.axWindowCreated, for: pptHandle)
        h.scheduler.drainImmediate()

        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.recordedRaises == [.cgWindowID(9901)])
        if case let .centered(_, _, _, _, attempt, raised) = collector.events.last?.outcome {
            #expect(attempt == 1)
            #expect(raised == true)
        } else {
            Issue.record("Expected centered & raised outcome")
        }

        // App moves itself back off-center during stabilization -> re-centered, NOT raised again
        h.scheduler.advance(by: 0.08)
        h.windowSystem.updateWindow(.cgWindowID(9901)) { snap in
            snap = WindowSnapshot(
                identity: snap.identity,
                pid: snap.pid,
                title: snap.title,
                position: CGPoint(x: 80, y: 80),
                size: snap.size
            )
        }
        h.scheduler.advance(by: 0.5)

        #expect(h.windowSystem.recordedMoves.count == 2)
        #expect(h.windowSystem.recordedRaises == [.cgWindowID(9901)])
        if case let .centered(_, _, _, _, attempt, raised) = collector.events.last?.outcome {
            #expect(attempt == 2)
            #expect(raised == false)
        } else {
            Issue.record("Expected stabilized centered outcome without re-raise")
        }
    }

    @Test("Maximized new window (e.g. PPT opened from Finder) still rises to the top")
    func maximizedNewWindowStillRises() {
        let h = TestHarness()
        let powerpoint = RunningAppInfo(
            pid: 401,
            bundleID: "com.microsoft.Powerpoint",
            localizedName: "Microsoft PowerPoint",
            activationPolicy: .regular
        )
        final class Collector: @unchecked Sendable {
            var events: [ActivityEvent] = []
        }
        let collector = Collector()
        h.engine.onActivityEvent = { collector.events.append($0) }

        h.engine.start(runningApps: [h.finder, powerpoint])
        h.scheduler.drainImmediate()

        // Matches primary visibleFrame (1863x1049) so skipMaximizedWindows skips centering
        let pptHandle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9902),
            pid: powerpoint.pid,
            title: "Slides.pptx",
            position: CGPoint(x: 57, y: 31),
            size: CGSize(width: 1863, height: 1049)
        ))
        h.windowSystem.emit(.axWindowCreated, for: pptHandle)
        h.scheduler.advance(by: 0.5)

        #expect(h.windowSystem.recordedMoves.isEmpty)
        #expect(h.windowSystem.recordedRaises == [.cgWindowID(9902)])
        #expect(collector.events.last?.outcome == .raised(
            size: CGSize(width: 1863, height: 1049),
            centeringSkipReason: .alreadyMaximized
        ))
    }

    @Test("Already-centered new window still rises to the top")
    func alreadyCenteredNewWindowStillRises() {
        let h = TestHarness()
        final class Collector: @unchecked Sendable {
            var events: [ActivityEvent] = []
        }
        let collector = Collector()
        h.engine.onActivityEvent = { collector.events.append($0) }

        h.engine.start(runningApps: [h.finder, h.chrome])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9903),
            pid: h.chrome.pid,
            title: "Already Centered",
            position: CGPoint(x: 589, y: 256),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.advance(by: 1.0)

        #expect(h.windowSystem.recordedMoves.isEmpty)
        #expect(h.windowSystem.recordedRaises == [.cgWindowID(9903)])
        #expect(collector.events.last?.outcome == .raised(
            size: CGSize(width: 800, height: 600),
            centeringSkipReason: .alreadyCentered
        ))
    }

    @Test("Disabling raiseNewWindows preference centers without raising")
    func raiseNewWindowsPreferenceOff() {
        let h = TestHarness()
        h.preferencesStore.update { $0.raiseNewWindows = false }
        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9904),
            pid: h.finder.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.advance(by: 1.0)

        #expect(h.windowSystem.recordedMoves.count == 1)
        #expect(h.windowSystem.recordedRaises.isEmpty)
    }

    @Test("Pre-existing windows and tab tear-off drags are never raised")
    func preExistingAndTabDragNotRaised() {
        let h = TestHarness()
        h.windowSystem.existingCGWindowIDs = [9905]
        let existing = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9905),
            pid: h.finder.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))

        h.engine.start(runningApps: [h.finder, h.chrome])
        h.scheduler.drainImmediate()

        h.windowSystem.emit(.axFocusedWindowChanged, for: existing)
        h.engine.handleAppActivated(h.finder)
        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.recordedRaises.isEmpty)

        // Tab tear-off drag (mouse held down)
        h.inputProvider.state = InputStateSnapshot(
            isPrimaryMouseButtonDown: true,
            isAnyMouseButtonDown: true,
            mouseLocationAX: CGPoint(x: 400, y: 120)
        )
        let tornTab = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9906),
            pid: h.chrome.pid,
            position: CGPoint(x: 200, y: 100),
            size: CGSize(width: 900, height: 650)
        ))
        h.windowSystem.emit(.axWindowCreated, for: tornTab)
        h.scheduler.advance(by: 0.5)
        #expect(h.windowSystem.recordedRaises.isEmpty)
    }

    @Test("Permission revocation during raise stops engine and notifies callback")
    func permissionRevocationOnRaise() {
        let h = TestHarness()
        final class Flag: @unchecked Sendable { var called = false }
        let flag = Flag()
        h.engine.onPermissionRevoked = { flag.called = true }

        h.engine.start(runningApps: [h.finder])
        h.scheduler.drainImmediate()

        h.windowSystem.raiseOverride = { _ in .permissionDenied }
        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9907),
            pid: h.finder.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.drainImmediate()

        #expect(flag.called)
        #expect(h.windowSystem.attachedPIDs.isEmpty)
    }

    @Test("Transient raise failure retries once during stabilization then stops")
    func transientRaiseFailureRetriesOnce() {
        let h = TestHarness()
        h.engine.start(runningApps: [h.chrome])
        h.scheduler.drainImmediate()

        final class Counter: @unchecked Sendable { var count = 0 }
        let counter = Counter()
        h.windowSystem.raiseOverride = { _ in
            counter.count += 1
            return counter.count == 1 ? .failure(code: -25204) : .success
        }

        let handle = h.windowSystem.addWindow(WindowSnapshot(
            identity: .cgWindowID(9908),
            pid: h.chrome.pid,
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        ))
        h.windowSystem.emit(.axWindowCreated, for: handle)
        h.scheduler.advance(by: 1.0)

        // Attempt 1 failed, stabilization retry #1 succeeded, subsequent checks did not re-raise
        #expect(h.windowSystem.recordedRaises == [.cgWindowID(9908), .cgWindowID(9908)])
    }
}
