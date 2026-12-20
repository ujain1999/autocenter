import CoreGraphics
import Foundation

public final class WindowLifecycleEngine: @unchecked Sendable {
    public struct Configuration: Equatable, Sendable {
        public var attachRetryDelays: [TimeInterval]
        public var launchFollowUpScanDelays: [TimeInterval]
        public var launchGraceWindow: TimeInterval
        public var mouseDragCheckDelay: TimeInterval
        public var mouseDragDistanceThreshold: CGFloat
        public var readinessCheckDelays: [TimeInterval]
        public var stabilizationCheckDelays: [TimeInterval]
        public var maxCenterAttemptsPerWindow: Int
        public var duplicateCreatedCooldown: TimeInterval
        public var maxActivityHistory: Int
        public var perPIDPruneThreshold: Int

        public init(
            attachRetryDelays: [TimeInterval] = [0.06, 0.15, 0.35, 0.80, 1.80],
            launchFollowUpScanDelays: [TimeInterval] = [0.35, 1.20],
            launchGraceWindow: TimeInterval = 10.0,
            mouseDragCheckDelay: TimeInterval = 0.09,
            mouseDragDistanceThreshold: CGFloat = 12.0,
            readinessCheckDelays: [TimeInterval] = [0.05, 0.12, 0.25, 0.45, 0.70],
            stabilizationCheckDelays: [TimeInterval] = [0.05, 0.12, 0.23],
            maxCenterAttemptsPerWindow: Int = 3,
            duplicateCreatedCooldown: TimeInterval = 5.0,
            maxActivityHistory: Int = 50,
            perPIDPruneThreshold: Int = 200
        ) {
            self.attachRetryDelays = attachRetryDelays
            self.launchFollowUpScanDelays = launchFollowUpScanDelays
            self.launchGraceWindow = launchGraceWindow
            self.mouseDragCheckDelay = mouseDragCheckDelay
            self.mouseDragDistanceThreshold = mouseDragDistanceThreshold
            self.readinessCheckDelays = readinessCheckDelays
            self.stabilizationCheckDelays = stabilizationCheckDelays
            self.maxCenterAttemptsPerWindow = maxCenterAttemptsPerWindow
            self.duplicateCreatedCooldown = duplicateCreatedCooldown
            self.maxActivityHistory = maxActivityHistory
            self.perPIDPruneThreshold = perPIDPruneThreshold
        }

        public static let `default` = Configuration()
    }

    private enum SessionPhase {
        case checkingMouseDrag
        case waitingForReadiness(nextDelayIndex: Int)
        case stabilizing(nextDelayIndex: Int)
    }

    /// Consolidated per-PID state so hot paths require a single dictionary lookup instead of six.
    private final class AppState: @unchecked Sendable {
        var info: RunningAppInfo
        var isObserved = false
        var isTerminated = false
        var attachRetryTask: (any CancellableTask)?
        var launchFollowUpTasks: [any CancellableTask] = []
        var launchTimestamp: TimeInterval?
        var knownCGWindowIDs: Set<UInt32> = []
        var knownFallbackHashes: Set<Int> = []
        var activeSessionCount = 0

        private var cachedSkipReason: WindowSkipReason?
        private var cachedSkipPrefsVersion: UInt64 = 0

        init(info: RunningAppInfo) {
            self.info = info
        }

        @inline(__always)
        func updateInfo(_ newInfo: RunningAppInfo) {
            if newInfo.activationPolicy != info.activationPolicy || newInfo.bundleID != info.bundleID {
                cachedSkipPrefsVersion = 0
                info = newInfo
            } else if newInfo.localizedName != info.localizedName {
                info = newInfo
            }
        }

        @inline(__always)
        func skipReason(prefs: AppPreferences, prefsVersion: UInt64) -> WindowSkipReason? {
            if cachedSkipPrefsVersion != prefsVersion {
                cachedSkipReason = WindowFilter.shouldObserveApp(info, preferences: prefs)
                cachedSkipPrefsVersion = prefsVersion
            }
            return cachedSkipReason
        }

        func cancelAttachRetry() {
            attachRetryTask?.cancel()
            attachRetryTask = nil
        }

        func cancelLaunchFollowUps() {
            guard !launchFollowUpTasks.isEmpty else { return }
            for task in launchFollowUpTasks {
                task.cancel()
            }
            launchFollowUpTasks.removeAll(keepingCapacity: false)
        }
    }

    private final class WindowSession: @unchecked Sendable {
        let identity: WindowIdentity
        let pid: Int32
        let appState: AppState
        let window: any WindowHandle
        let source: WindowDiscoverySource
        var phase: SessionPhase
        var centerAttempts: Int = 0
        var hasRaised: Bool = false
        var raiseAttempts: Int = 0
        var sawAlreadyCentered: Bool = false
        var lastSnapshotTitle: String?
        var lastSnapshot: WindowSnapshot?
        var lastEligibleSize: CGSize?
        var lockedTargetScreenID: UInt32?
        var lastCenteredSize: CGSize?
        var lastVisibleFrame: CGRect?
        var lastTargetOrigin: CGPoint?
        var scheduledTask: (any CancellableTask)?
        var evaluateCallback: (@Sendable () -> Void)?
        var isFinished: Bool = false

        init(
            identity: WindowIdentity,
            appState: AppState,
            window: any WindowHandle,
            source: WindowDiscoverySource,
            phase: SessionPhase
        ) {
            self.identity = identity
            self.pid = appState.info.pid
            self.appState = appState
            self.window = window
            self.source = source
            self.phase = phase
        }

        @inline(__always)
        func cancelScheduledTask() {
            scheduledTask?.cancel()
            scheduledTask = nil
        }
    }

    private let windowSystem: any WindowSystemProvider
    private let screenProvider: any ScreenProvider
    private let inputStateProvider: any InputStateProvider
    private let preferencesStore: PreferencesStore
    private let scheduler: any EngineScheduler
    private let config: Configuration

    // All mutable state below is accessed strictly on `scheduler`'s serial context.
    private var isRunning = false
    private var cachedPrefs: AppPreferences
    private var cachedPrefsVersion: UInt64 = 0

    private var appStates: [Int32: AppState] = [:]
    private var knownCGWindowIDs: Set<UInt32> = []
    private var lastProcessedCGWindowTimestamp: [UInt32: TimeInterval] = [:]
    private var lastProcessedFallbackTimestamp: [WindowIdentity: TimeInterval] = [:]
    private var activeCGSessions: [UInt32: WindowSession] = [:]
    private var activeFallbackSessions: [WindowIdentity: WindowSession] = [:]

    // Fixed-capacity ring buffer for O(1) activity recording when no bulk observer is attached,
    // plus an in-place newest-first array when `onActivityUpdated` is active to avoid per-event allocations.
    private var activityRing: [ActivityEvent?] = []
    private var activityWriteIndex = 0
    private var activityCount = 0
    private var activityNewestFirstCache: [ActivityEvent] = []
    private var activityCacheInSync = false

    // Fast monotonic UUID seed + counter (unique valid v4-shaped UUID without per-event CSPRNG syscall).
    private let eventUUIDSeedHi: UInt64
    private var eventUUIDCounter: UInt64 = 0

    private let callbacksLock = UnfairLock()
    private var _onActivityUpdated: (@Sendable ([ActivityEvent]) -> Void)?
    private var _onActivityEvent: (@Sendable (ActivityEvent) -> Void)?
    private var _onPermissionRevoked: (@Sendable () -> Void)?

    public init(
        windowSystem: any WindowSystemProvider,
        screenProvider: any ScreenProvider,
        inputStateProvider: any InputStateProvider,
        preferencesStore: PreferencesStore,
        scheduler: any EngineScheduler,
        configuration: Configuration = .default
    ) {
        self.windowSystem = windowSystem
        self.screenProvider = screenProvider
        self.inputStateProvider = inputStateProvider
        self.preferencesStore = preferencesStore
        self.scheduler = scheduler
        self.config = configuration
        let initial = preferencesStore.currentWithVersion()
        self.cachedPrefs = initial.preferences
        self.cachedPrefsVersion = initial.version
        let seedBytes = UUID().uuid
        self.eventUUIDSeedHi = (UInt64(seedBytes.0) << 56)
            | (UInt64(seedBytes.1) << 48)
            | (UInt64(seedBytes.2) << 40)
            | (UInt64(seedBytes.3) << 32)
            | (UInt64(seedBytes.4) << 24)
            | (UInt64(seedBytes.5) << 16)
            | (UInt64((seedBytes.6 & 0x0F) | 0x40) << 8)
            | UInt64(seedBytes.7)
    }

    deinit {
        for session in activeCGSessions.values {
            session.isFinished = true
            session.cancelScheduledTask()
            session.evaluateCallback = nil
        }
        for session in activeFallbackSessions.values {
            session.isFinished = true
            session.cancelScheduledTask()
            session.evaluateCallback = nil
        }
    }

    public var onActivityUpdated: (@Sendable ([ActivityEvent]) -> Void)? {
        get {
            callbacksLock.lock()
            let cb = _onActivityUpdated
            callbacksLock.unlock()
            return cb
        }
        set {
            callbacksLock.lock()
            _onActivityUpdated = newValue
            callbacksLock.unlock()
        }
    }

    /// Optional zero-copy single-event callback invoked whenever an activity event is recorded.
    public var onActivityEvent: (@Sendable (ActivityEvent) -> Void)? {
        get {
            callbacksLock.lock()
            let cb = _onActivityEvent
            callbacksLock.unlock()
            return cb
        }
        set {
            callbacksLock.lock()
            _onActivityEvent = newValue
            callbacksLock.unlock()
        }
    }

    public var onPermissionRevoked: (@Sendable () -> Void)? {
        get {
            callbacksLock.lock()
            let cb = _onPermissionRevoked
            callbacksLock.unlock()
            return cb
        }
        set {
            callbacksLock.lock()
            _onPermissionRevoked = newValue
            callbacksLock.unlock()
        }
    }

    public func start(runningApps: [RunningAppInfo]) {
        scheduler.async { [weak self] in
            self?.performStart(runningApps: runningApps)
        }
    }

    public func stop() {
        scheduler.async { [weak self] in
            self?.performStop()
        }
    }

    public func handleAppLaunched(_ app: RunningAppInfo) {
        scheduler.async { [weak self] in
            self?.performHandleAppLaunched(app)
        }
    }

    public func handleAppActivated(_ app: RunningAppInfo) {
        scheduler.async { [weak self] in
            self?.performHandleAppActivated(app)
        }
    }

    public func handleAppTerminated(pid: Int32) {
        scheduler.async { [weak self] in
            self?.performHandleAppTerminated(pid: pid)
        }
    }

    public func handlePreferencesChanged(_ prefs: AppPreferences) {
        scheduler.async { [weak self] in
            self?.performHandlePreferencesChanged(prefs)
        }
    }

    public func handleSystemDidWake(runningApps: [RunningAppInfo]) {
        scheduler.async { [weak self] in
            self?.performHandleSystemDidWake(runningApps: runningApps)
        }
    }

    public func centerActiveWindow(for app: RunningAppInfo) {
        scheduler.async { [weak self] in
            self?.performManualCenter(for: app)
        }
    }

    public func clearActivityHistory() {
        scheduler.async { [weak self] in
            guard let self else { return }
            self.activityCount = 0
            self.activityWriteIndex = 0
            self.activityRing.removeAll(keepingCapacity: false)
            self.activityNewestFirstCache.removeAll(keepingCapacity: false)
            self.activityCacheInSync = false
            self.emitActivityHistoryIfObserved()
        }
    }

    public func fetchActivityHistory(_ completion: @escaping @Sendable ([ActivityEvent]) -> Void) {
        scheduler.async { [weak self] in
            completion(self?.materializeActivityHistory() ?? [])
        }
    }

    // MARK: - Preferences Cache (serial on scheduler)

    @inline(__always)
    private func currentPreferences() -> (prefs: AppPreferences, version: UInt64) {
        let storeVersion = preferencesStore.version
        if storeVersion != cachedPrefsVersion {
            let loaded = preferencesStore.currentWithVersion()
            cachedPrefs = loaded.preferences
            cachedPrefsVersion = loaded.version
        }
        return (cachedPrefs, cachedPrefsVersion)
    }

    // MARK: - Core Lifecycle Implementation (runs strictly on scheduler)

    private func performStart(runningApps: [RunningAppInfo]) {
        guard !isRunning else { return }
        isRunning = true

        // Seed all pre-existing CGWindowIDs across ALL Spaces, minimized, and hidden windows
        // so switching Spaces or un-hiding apps never re-centers existing windows.
        knownCGWindowIDs = windowSystem.allExistingCGWindowIDs()

        let (prefs, prefsVersion) = currentPreferences()
        appStates.reserveCapacity(runningApps.count)
        for app in runningApps {
            let appState = AppState(info: app)
            appStates[app.pid] = appState
            if appState.skipReason(prefs: prefs, prefsVersion: prefsVersion) == nil {
                attachObserverWithRetry(
                    for: appState,
                    attempt: 0,
                    centerInitialWindows: false
                )
            }
        }
    }

    private func performStop() {
        guard isRunning else { return }
        isRunning = false

        for appState in appStates.values {
            appState.isTerminated = true
            appState.cancelAttachRetry()
            appState.cancelLaunchFollowUps()
        }

        for session in activeCGSessions.values {
            session.isFinished = true
            session.cancelScheduledTask()
            session.evaluateCallback = nil
        }
        activeCGSessions.removeAll()

        for session in activeFallbackSessions.values {
            session.isFinished = true
            session.cancelScheduledTask()
            session.evaluateCallback = nil
        }
        activeFallbackSessions.removeAll()

        windowSystem.detachAllObservers()
        appStates.removeAll()
        knownCGWindowIDs.removeAll()
        lastProcessedCGWindowTimestamp.removeAll()
        lastProcessedFallbackTimestamp.removeAll()
    }

    private func performHandleAppLaunched(_ app: RunningAppInfo) {
        guard isRunning else { return }
        let appState: AppState
        if let existing = appStates[app.pid] {
            existing.updateInfo(app)
            appState = existing
        } else {
            let created = AppState(info: app)
            appStates[app.pid] = created
            appState = created
        }
        appState.launchTimestamp = scheduler.now

        let (prefs, prefsVersion) = currentPreferences()
        guard appState.skipReason(prefs: prefs, prefsVersion: prefsVersion) == nil else { return }

        attachObserverWithRetry(
            for: appState,
            attempt: 0,
            centerInitialWindows: true
        )
    }

    private func performHandleAppActivated(_ app: RunningAppInfo) {
        guard isRunning else { return }
        let appState: AppState
        if let existing = appStates[app.pid] {
            existing.updateInfo(app)
            appState = existing
        } else {
            let created = AppState(info: app)
            created.launchTimestamp = scheduler.now
            appStates[app.pid] = created
            appState = created
        }

        let (prefs, prefsVersion) = currentPreferences()
        guard appState.skipReason(prefs: prefs, prefsVersion: prefsVersion) == nil else { return }

        if !appState.isObserved && appState.attachRetryTask == nil {
            let recentlyLaunched = isRecentlyLaunched(appState)
            attachObserverWithRetry(
                for: appState,
                attempt: 0,
                centerInitialWindows: recentlyLaunched
            )
            return
        }

        // Fallback discovery for apps that don't emit AXWindowCreated when activated with a new window.
        if let focused = windowSystem.focusedWindow(forPID: app.pid) {
            handleWindowDiscovered(
                appState: appState,
                window: focused,
                source: .appActivated
            )
        }
    }

    private func performHandleAppTerminated(pid: Int32) {
        guard isRunning else { return }
        guard let appState = appStates.removeValue(forKey: pid) else { return }

        appState.isTerminated = true
        appState.cancelAttachRetry()
        appState.cancelLaunchFollowUps()

        if appState.isObserved {
            appState.isObserved = false
            windowSystem.detachObserver(forPID: pid)
        }

        // Cancel any in-flight stabilization sessions for this PID.
        if appState.activeSessionCount > 0 {
            if !activeCGSessions.isEmpty {
                var toRemove: [UInt32] = []
                for (wid, session) in activeCGSessions where session.pid == pid {
                    session.isFinished = true
                    session.cancelScheduledTask()
                    session.evaluateCallback = nil
                    toRemove.append(wid)
                }
                for wid in toRemove {
                    activeCGSessions.removeValue(forKey: wid)
                }
            }
            if !activeFallbackSessions.isEmpty {
                var toRemove: [WindowIdentity] = []
                for (id, session) in activeFallbackSessions where session.pid == pid {
                    session.isFinished = true
                    session.cancelScheduledTask()
                    session.evaluateCallback = nil
                    toRemove.append(id)
                }
                for id in toRemove {
                    activeFallbackSessions.removeValue(forKey: id)
                }
            }
            appState.activeSessionCount = 0
        }

        // Prune known windows owned by this terminated PID.
        for wid in appState.knownCGWindowIDs {
            knownCGWindowIDs.remove(wid)
            lastProcessedCGWindowTimestamp.removeValue(forKey: wid)
        }
        if !appState.knownFallbackHashes.isEmpty {
            for hash in appState.knownFallbackHashes {
                lastProcessedFallbackTimestamp.removeValue(forKey: .fallback(pid: pid, elementHash: hash))
            }
        }
    }

    private func performHandlePreferencesChanged(_ prefs: AppPreferences) {
        guard isRunning else { return }
        let storeVersion = preferencesStore.version
        cachedPrefs = prefs
        cachedPrefsVersion = storeVersion

        if prefs.isEnabled {
            // Seed any windows that opened while paused so un-pausing doesn't retroactively jump them.
            let currentIDs = windowSystem.allExistingCGWindowIDs()
            knownCGWindowIDs.formUnion(currentIDs)
        } else {
            // Cancel in-flight stabilization immediately when user pauses AutoCenter.
            for session in activeCGSessions.values {
                session.isFinished = true
                session.cancelScheduledTask()
                session.evaluateCallback = nil
                session.appState.activeSessionCount = 0
            }
            activeCGSessions.removeAll()
            for session in activeFallbackSessions.values {
                session.isFinished = true
                session.cancelScheduledTask()
                session.evaluateCallback = nil
                session.appState.activeSessionCount = 0
            }
            activeFallbackSessions.removeAll()
        }

        for appState in appStates.values {
            let shouldObserve = appState.skipReason(prefs: prefs, prefsVersion: storeVersion) == nil
            if shouldObserve {
                if !appState.isObserved && appState.attachRetryTask == nil {
                    attachObserverWithRetry(
                        for: appState,
                        attempt: 0,
                        centerInitialWindows: false
                    )
                }
            } else {
                appState.cancelAttachRetry()
                appState.cancelLaunchFollowUps()
                if appState.isObserved {
                    appState.isObserved = false
                    windowSystem.detachObserver(forPID: appState.info.pid)
                }
            }
        }
    }

    private func performHandleSystemDidWake(runningApps: [RunningAppInfo]) {
        guard isRunning else { return }
        let (prefs, prefsVersion) = currentPreferences()

        // Seed existing CGWindowIDs so wake doesn't misclassify existing windows.
        knownCGWindowIDs.formUnion(windowSystem.allExistingCGWindowIDs())

        for app in runningApps {
            let appState: AppState
            if let existing = appStates[app.pid] {
                existing.updateInfo(app)
                appState = existing
            } else {
                let created = AppState(info: app)
                appStates[app.pid] = created
                appState = created
            }
            if appState.skipReason(prefs: prefs, prefsVersion: prefsVersion) == nil,
               !appState.isObserved,
               appState.attachRetryTask == nil
            {
                attachObserverWithRetry(
                    for: appState,
                    attempt: 0,
                    centerInitialWindows: false
                )
            }
        }
    }

    // MARK: - Observer Attachment & Retry

    private func attachObserverWithRetry(
        for appState: AppState,
        attempt: Int,
        centerInitialWindows: Bool
    ) {
        let pid = appState.info.pid
        guard isRunning, !appState.isTerminated else { return }
        guard !appState.isObserved else { return }

        appState.cancelAttachRetry()

        let result = windowSystem.attachObserver(forPID: pid) { [weak self] cbPID, window, source in
            guard let self else { return }
            if self.scheduler.executesObserverCallbacksInline {
                self.handleWindowDiscovered(pid: cbPID, window: window, source: source)
            } else {
                self.scheduler.async { [weak self] in
                    self?.handleWindowDiscovered(pid: cbPID, window: window, source: source)
                }
            }
        }

        switch result {
        case .attached:
            appState.isObserved = true
            scanInitialWindows(for: appState, shouldCenter: centerInitialWindows)

        case .permissionDenied:
            notifyPermissionRevoked()

        case .permanentFailure:
            break

        case .transientFailure:
            guard attempt < config.attachRetryDelays.count else { return }
            let delay = config.attachRetryDelays[attempt]
            appState.attachRetryTask = scheduler.schedule(after: delay) { [weak self] in
                guard let self, !appState.isTerminated else { return }
                appState.attachRetryTask = nil
                self.attachObserverWithRetry(
                    for: appState,
                    attempt: attempt + 1,
                    centerInitialWindows: centerInitialWindows
                )
            }
        }
    }

    private func scanInitialWindows(for appState: AppState, shouldCenter: Bool) {
        let pid = appState.info.pid
        let windows = windowSystem.windows(forPID: pid)
        if shouldCenter && isRecentlyLaunched(appState) {
            for window in windows {
                handleWindowDiscovered(
                    appState: appState,
                    window: window,
                    source: .newlyLaunchedAppInitialScan
                )
            }

            // Lightweight one-shot follow-up scans for newly launched apps to catch initial windows
            // created right after observer attachment or during slow cold starts (Electron/Office/Java).
            appState.cancelLaunchFollowUps()
            var scheduled: [any CancellableTask] = []
            scheduled.reserveCapacity(config.launchFollowUpScanDelays.count)
            for delay in config.launchFollowUpScanDelays {
                let task = scheduler.schedule(after: delay) { [weak self] in
                    guard let self, self.isRunning, !appState.isTerminated else { return }
                    let postLaunchWindows = self.windowSystem.windows(forPID: pid)
                    for window in postLaunchWindows {
                        self.handleWindowDiscovered(
                            appState: appState,
                            window: window,
                            source: .newlyLaunchedAppInitialScan
                        )
                    }
                }
                scheduled.append(task)
            }
            appState.launchFollowUpTasks = scheduled
        } else {
            // Pre-existing app: record all existing windows as known without centering them.
            for window in windows {
                markKnown(window.identity, appState: appState)
            }
        }
    }

    // MARK: - Window Discovery & Session Management

    @inline(__always)
    private func handleWindowDiscovered(
        pid: Int32,
        window: any WindowHandle,
        source: WindowDiscoverySource
    ) {
        guard isRunning else { return }

        // Ultra-fast path for the 99% steady-state case: focus/main/activate signal for an
        // already-known CGWindowID when no active session exists for it.
        if source != .axWindowCreated,
           case let .cgWindowID(wid) = window.identity,
           knownCGWindowIDs.contains(wid),
           activeCGSessions.isEmpty || activeCGSessions[wid] == nil
        {
            return
        }

        guard let appState = appStates[pid] else { return }
        handleWindowDiscovered(appState: appState, window: window, source: source)
    }

    private func handleWindowDiscovered(
        appState: AppState,
        window: any WindowHandle,
        source: WindowDiscoverySource
    ) {
        guard isRunning else { return }

        let identity = window.identity
        if source != .axWindowCreated,
           case let .cgWindowID(wid) = identity,
           knownCGWindowIDs.contains(wid),
           activeCGSessions.isEmpty || activeCGSessions[wid] == nil
        {
            return
        }

        let (prefs, prefsVersion) = currentPreferences()
        guard appState.skipReason(prefs: prefs, prefsVersion: prefsVersion) == nil else { return }

        // Fast-path for the 99% daily case (focus/main/activate on an already-known window with no active session).
        if !prefs.isEnabled {
            markKnown(identity, appState: appState)
            return
        }

        // If a session is already running for this window, avoid duplicate work.
        if let existing = activeSession(for: identity) {
            if case .waitingForReadiness = existing.phase {
                existing.cancelScheduledTask()
                evaluateSession(existing)
            }
            return
        }

        switch identity {
        case let .cgWindowID(wid):
            if !knownCGWindowIDs.insert(wid).inserted {
                // Already known: never re-center for non-creation signals.
                guard source == .axWindowCreated else { return }
                let now = scheduler.now
                if let lastSeen = lastProcessedCGWindowTimestamp[wid],
                   (now - lastSeen) < config.duplicateCreatedCooldown
                {
                    return
                }
                lastProcessedCGWindowTimestamp[wid] = now
            } else {
                appState.knownCGWindowIDs.insert(wid)
                lastProcessedCGWindowTimestamp[wid] = scheduler.now
                pruneKnownWindowsIfNeeded(for: appState)
            }

        case let .fallback(_, hash):
            if !appState.knownFallbackHashes.insert(hash).inserted {
                guard source == .axWindowCreated else { return }
                let now = scheduler.now
                if let lastSeen = lastProcessedFallbackTimestamp[identity],
                   (now - lastSeen) < config.duplicateCreatedCooldown
                {
                    return
                }
                lastProcessedFallbackTimestamp[identity] = now
            } else {
                lastProcessedFallbackTimestamp[identity] = scheduler.now
                pruneKnownWindowsIfNeeded(for: appState)
            }
        }

        if inputStateProvider.isPrimaryMouseButtonDown() {
            // Possible tab tear-off drag (e.g. dragging a browser tab out into a new window).
            // Wait briefly to see if the mouse stays held / drags before deciding.
            let session = WindowSession(
                identity: identity,
                appState: appState,
                window: window,
                source: source,
                phase: .checkingMouseDrag
            )
            registerSession(session)
            session.scheduledTask = scheduler.schedule(after: config.mouseDragCheckDelay) { [weak self] in
                self?.completeMouseDragCheck(for: session)
            }
            return
        }

        let session = WindowSession(
            identity: identity,
            appState: appState,
            window: window,
            source: source,
            phase: .waitingForReadiness(nextDelayIndex: 0)
        )
        registerSession(session)
        evaluateSession(session)
    }

    private func completeMouseDragCheck(for session: WindowSession) {
        guard isRunning, !session.isFinished else { return }
        guard case .checkingMouseDrag = session.phase else { return }
        session.scheduledTask = nil

        if inputStateProvider.isPrimaryMouseButtonDown() {
            // User is still holding the mouse button (e.g. dragging a torn-off browser tab) — never hijack it!
            if !session.appState.isTerminated {
                let title = windowSystem.title(for: session.window)
                recordActivity(
                    app: session.appState.info,
                    windowTitle: title,
                    source: session.source,
                    outcome: .skipped(.tabTearOffDrag)
                )
            }
            finishSession(session)
            return
        }

        // Mouse button was simply released from a normal click — proceed to center!
        session.phase = .waitingForReadiness(nextDelayIndex: 0)
        evaluateSession(session)
    }

    private func evaluateSession(_ session: WindowSession) {
        guard isRunning, !session.isFinished else { return }
        let appState = session.appState
        guard !appState.isTerminated else {
            finishSession(session)
            return
        }
        let app = appState.info

        let (prefs, prefsVersion) = currentPreferences()
        if !prefs.isEnabled {
            finishSession(session)
            return
        }

        if let appSkip = appState.skipReason(prefs: prefs, prefsVersion: prefsVersion) {
            if session.centerAttempts == 0 {
                recordActivity(
                    app: app,
                    windowTitle: session.lastSnapshotTitle,
                    source: session.source,
                    outcome: .skipped(appSkip)
                )
            }
            finishSession(session)
            return
        }

        let isStabilizing: Bool
        if case .stabilizing = session.phase {
            isStabilizing = true
            // Never fight the user if they grabbed the window during stabilization.
            if inputStateProvider.isAnyMouseButtonDown() {
                finishSession(session)
                return
            }
        } else {
            isStabilizing = false
        }

        let snapshotResult: WindowSnapshotResult
        if isStabilizing, let previous = session.lastSnapshot {
            snapshotResult = windowSystem.stabilizationSnapshot(for: session.window, previous: previous)
        } else {
            snapshotResult = windowSystem.snapshot(for: session.window)
        }

        let snapshot: WindowSnapshot
        switch snapshotResult {
        case let .snapshot(snap):
            snapshot = snap
        case .notFound:
            finishSession(session)
            return
        case .permissionDenied:
            finishSession(session)
            notifyPermissionRevoked()
            return
        }
        if !isStabilizing {
            session.lastSnapshot = snapshot
            if let title = snapshot.title {
                session.lastSnapshotTitle = title
            }

            // If the window started with a fallback identity and now resolved its real CGWindowID,
            // record the upgraded CGWindowID as known immediately so follow-up notifications don't
            // spawn a duplicate session (and abort if it was actually a pre-existing window).
            if snapshot.identity != session.identity {
                let upgradedAlreadyKnown = isKnown(snapshot.identity, appState: appState)
                markKnown(snapshot.identity, appState: appState)
                setLastProcessedTimestamp(scheduler.now, for: snapshot.identity)
                if upgradedAlreadyKnown && session.source != .axWindowCreated && session.centerAttempts == 0 {
                    finishSession(session)
                    return
                }
            }
        }

        let decision = WindowFilter.evaluateWindowOnly(window: snapshot, preferences: prefs)
        switch decision {
        case let .skip(reason):
            if session.centerAttempts == 0 {
                recordActivity(
                    app: app,
                    windowTitle: snapshot.title,
                    source: session.source,
                    outcome: .skipped(reason)
                )
            }
            finishSession(session)

        case .deferForReadiness:
            scheduleNextReadinessCheck(for: session, app: app)

        case .eligible:
            guard let position = snapshot.position, let size = snapshot.size else {
                scheduleNextReadinessCheck(for: session, app: app)
                return
            }

            let screenLayout = screenProvider.currentScreenLayout()
            let windowFrame = CGRect(origin: position, size: size)

            let targetScreen: ScreenInfo?
            var windowScreenID: UInt32?
            var computedWindowScreen = false

            if let lockedID = session.lockedTargetScreenID,
               let locked = screenLayout.screen(withID: lockedID)
            {
                targetScreen = locked
            } else {
                let resolved = screenLayout.resolveTargetScreen(
                    for: windowFrame,
                    mode: prefs.targetScreenMode,
                    mouseLocationProvider: { inputStateProvider.mouseLocationAX() }
                )
                targetScreen = resolved.target
                windowScreenID = resolved.windowScreenID
                computedWindowScreen = resolved.computedWindowScreen
                session.lockedTargetScreenID = targetScreen?.id
            }

            guard let targetScreen else {
                if session.centerAttempts == 0 {
                    recordActivity(
                        app: app,
                        windowTitle: snapshot.title,
                        source: session.source,
                        outcome: .skipped(.noScreenAvailable)
                    )
                }
                finishSession(session)
                return
            }

            session.lastEligibleSize = size

            // Fast-path during stabilization: if size and target visible frame are unchanged,
            // reuse cached targetOrigin and check if still approximately centered.
            let targetOrigin: CGPoint
            if let cachedSize = session.lastCenteredSize,
               let cachedVisible = session.lastVisibleFrame,
               let cachedOrigin = session.lastTargetOrigin,
               cachedSize == size && cachedVisible == targetScreen.axVisibleFrame
            {
                if CenteringCalculator.isApproximatelyCentered(
                    currentOrigin: position,
                    targetOrigin: cachedOrigin
                ) {
                    session.sawAlreadyCentered = true
                    switch raiseWindowIfNeeded(session, prefs: prefs) {
                    case .abortPermissionDenied, .abortWindowGone:
                        return
                    case .raised, .notNeededOrFailed:
                        advanceStabilization(for: session, app: app)
                        return
                    }
                }
                targetOrigin = cachedOrigin
            } else {
                if prefs.skipMaximizedWindows,
                   CenteringCalculator.isEffectivelyMaximized(
                       windowSize: size,
                       visibleFrame: targetScreen.axVisibleFrame
                   )
                {
                    switch raiseWindowIfNeeded(session, prefs: prefs) {
                    case .abortPermissionDenied, .abortWindowGone:
                        return
                    case .raised, .notNeededOrFailed:
                        break
                    }
                    if session.centerAttempts == 0 {
                        let outcome: ActivityOutcome = session.hasRaised
                            ? .raised(size: size, centeringSkipReason: .alreadyMaximized)
                            : .skipped(.alreadyMaximized)
                        recordActivity(
                            app: app,
                            windowTitle: snapshot.title,
                            source: session.source,
                            outcome: outcome
                        )
                    }
                    finishSession(session)
                    return
                }

                targetOrigin = CenteringCalculator.centeredOrigin(
                    forWindowSize: size,
                    inVisibleFrame: targetScreen.axVisibleFrame
                )
                session.lastCenteredSize = size
                session.lastVisibleFrame = targetScreen.axVisibleFrame
                session.lastTargetOrigin = targetOrigin

                if CenteringCalculator.isApproximatelyCentered(
                    currentOrigin: position,
                    targetOrigin: targetOrigin
                ) {
                    session.sawAlreadyCentered = true
                    switch raiseWindowIfNeeded(session, prefs: prefs) {
                    case .abortPermissionDenied, .abortWindowGone:
                        return
                    case .raised, .notNeededOrFailed:
                        advanceStabilization(for: session, app: app)
                        return
                    }
                }
            }

            guard session.centerAttempts < config.maxCenterAttemptsPerWindow else {
                finishSession(session)
                return
            }

            let isCrossMonitor: Bool
            if screenLayout.screens.count > 1 {
                let prevID = computedWindowScreen ? windowScreenID : screenLayout.screen(forWindowFrame: windowFrame)?.id
                isCrossMonitor = (prevID != nil && prevID != targetScreen.id)
            } else {
                isCrossMonitor = false
            }

            let setResult = windowSystem.setPosition(targetOrigin, for: session.window)

            switch setResult {
            case .success:
                session.centerAttempts += 1

                // Workaround for macOS WindowServer clamping when moving across displays.
                if isCrossMonitor {
                    if let actualPos = windowSystem.position(for: session.window),
                       !CenteringCalculator.isApproximatelyCentered(
                           currentOrigin: actualPos,
                           targetOrigin: targetOrigin,
                           tolerance: 4.0
                       )
                    {
                        _ = windowSystem.setPosition(targetOrigin, for: session.window)
                    }
                }

                let raisedNow: Bool
                switch raiseWindowIfNeeded(session, prefs: prefs) {
                case .abortPermissionDenied, .abortWindowGone:
                    return
                case .raised:
                    raisedNow = true
                case .notNeededOrFailed:
                    raisedNow = false
                }

                recordActivity(
                    app: app,
                    windowTitle: snapshot.title,
                    source: session.source,
                    outcome: .centered(
                        from: position,
                        to: targetOrigin,
                        size: size,
                        screenName: targetScreen.name,
                        attempt: session.centerAttempts,
                        raised: raisedNow
                    )
                )
                advanceStabilization(for: session, app: app)

            case .permissionDenied:
                finishSession(session)
                notifyPermissionRevoked()

            case .invalidWindow:
                finishSession(session)

            case .failure:
                session.centerAttempts += 1
                switch raiseWindowIfNeeded(session, prefs: prefs) {
                case .abortPermissionDenied, .abortWindowGone:
                    return
                case .raised, .notNeededOrFailed:
                    advanceStabilization(for: session, app: app)
                }
            }
        }
    }

    private enum RaiseStepOutcome {
        case raised
        case notNeededOrFailed
        case abortWindowGone
        case abortPermissionDenied
    }

    private func raiseWindowIfNeeded(
        _ session: WindowSession,
        prefs: AppPreferences
    ) -> RaiseStepOutcome {
        guard prefs.raiseNewWindows, !session.hasRaised, session.raiseAttempts < 2 else {
            return .notNeededOrFailed
        }
        session.raiseAttempts += 1
        switch windowSystem.raise(session.window) {
        case .success:
            session.hasRaised = true
            return .raised
        case .permissionDenied:
            finishSession(session)
            notifyPermissionRevoked()
            return .abortPermissionDenied
        case .invalidWindow:
            finishSession(session)
            return .abortWindowGone
        case .failure:
            return .notNeededOrFailed
        }
    }

    private func scheduleNextReadinessCheck(for session: WindowSession, app: RunningAppInfo) {
        let nextIndex: Int
        switch session.phase {
        case let .waitingForReadiness(index):
            nextIndex = index
        case .checkingMouseDrag, .stabilizing:
            finishSession(session)
            return
        }

        guard nextIndex < config.readinessCheckDelays.count else {
            if session.centerAttempts == 0 {
                recordActivity(
                    app: app,
                    windowTitle: session.lastSnapshotTitle,
                    source: session.source,
                    outcome: .skipped(.neverBecameReady)
                )
            }
            finishSession(session)
            return
        }

        let delay = config.readinessCheckDelays[nextIndex]
        session.phase = .waitingForReadiness(nextDelayIndex: nextIndex + 1)
        session.scheduledTask = scheduler.schedule(after: delay, reusableEvaluateCallback(for: session))
    }

    private func advanceStabilization(for session: WindowSession, app: RunningAppInfo) {
        let nextIndex: Int
        switch session.phase {
        case .waitingForReadiness, .checkingMouseDrag:
            nextIndex = 0
        case let .stabilizing(index):
            nextIndex = index
        }

        guard nextIndex < config.stabilizationCheckDelays.count else {
            if session.centerAttempts == 0 && session.sawAlreadyCentered {
                let outcome: ActivityOutcome = session.hasRaised
                    ? .raised(size: session.lastEligibleSize ?? .zero, centeringSkipReason: .alreadyCentered)
                    : .skipped(.alreadyCentered)
                recordActivity(
                    app: app,
                    windowTitle: session.lastSnapshotTitle,
                    source: session.source,
                    outcome: outcome
                )
            }
            finishSession(session)
            return
        }

        let delay = config.stabilizationCheckDelays[nextIndex]
        session.phase = .stabilizing(nextDelayIndex: nextIndex + 1)
        session.scheduledTask = scheduler.schedule(after: delay, reusableEvaluateCallback(for: session))
    }

    @inline(__always)
    private func reusableEvaluateCallback(for session: WindowSession) -> @Sendable () -> Void {
        if let existing = session.evaluateCallback {
            return existing
        }
        let cb: @Sendable () -> Void = { [weak self] in
            guard let self, !session.isFinished else { return }
            session.scheduledTask = nil
            self.evaluateSession(session)
        }
        session.evaluateCallback = cb
        return cb
    }

    @inline(__always)
    private func activeSession(for identity: WindowIdentity) -> WindowSession? {
        switch identity {
        case let .cgWindowID(wid):
            return activeCGSessions.isEmpty ? nil : activeCGSessions[wid]
        case .fallback:
            return activeFallbackSessions.isEmpty ? nil : activeFallbackSessions[identity]
        }
    }

    @inline(__always)
    private func registerSession(_ session: WindowSession) {
        switch session.identity {
        case let .cgWindowID(wid):
            activeCGSessions[wid] = session
        case .fallback:
            activeFallbackSessions[session.identity] = session
        }
        session.appState.activeSessionCount += 1
    }

    private func finishSession(_ session: WindowSession) {
        guard !session.isFinished else { return }
        session.isFinished = true
        session.cancelScheduledTask()
        session.evaluateCallback = nil
        let removed: Bool
        switch session.identity {
        case let .cgWindowID(wid):
            if activeCGSessions[wid] === session {
                activeCGSessions.removeValue(forKey: wid)
                removed = true
            } else {
                removed = false
            }
        case .fallback:
            if activeFallbackSessions[session.identity] === session {
                activeFallbackSessions.removeValue(forKey: session.identity)
                removed = true
            } else {
                removed = false
            }
        }
        if removed && session.appState.activeSessionCount > 0 {
            session.appState.activeSessionCount -= 1
        }
    }

    // MARK: - Manual Centering

    private func performManualCenter(for app: RunningAppInfo) {
        guard let window = windowSystem.focusedWindow(forPID: app.pid) else {
            return
        }

        let snapshot: WindowSnapshot
        switch windowSystem.snapshot(for: window) {
        case let .snapshot(snap):
            snapshot = snap
        case .notFound:
            return
        case .permissionDenied:
            notifyPermissionRevoked()
            return
        }

        guard let position = snapshot.position,
              let size = snapshot.size,
              !snapshot.isFullScreen,
              !snapshot.isMinimized,
              snapshot.isPositionSettable,
              snapshot.role == WindowFilter.standardWindowRole
        else {
            return
        }

        let (prefs, _) = currentPreferences()
        let screenLayout = screenProvider.currentScreenLayout()
        let windowFrame = CGRect(origin: position, size: size)

        let resolved = screenLayout.resolveTargetScreen(
            for: windowFrame,
            mode: prefs.targetScreenMode,
            mouseLocationProvider: { inputStateProvider.mouseLocationAX() }
        )
        guard let targetScreen = resolved.target else {
            return
        }

        let targetOrigin = CenteringCalculator.centeredOrigin(
            forWindowSize: size,
            inVisibleFrame: targetScreen.axVisibleFrame
        )

        if CenteringCalculator.isApproximatelyCentered(currentOrigin: position, targetOrigin: targetOrigin) {
            recordActivity(
                app: app,
                windowTitle: snapshot.title,
                source: .manualCenter,
                outcome: .skipped(.alreadyCentered)
            )
            return
        }

        let isCrossMonitor: Bool
        if screenLayout.screens.count > 1 {
            let prevID = resolved.computedWindowScreen ? resolved.windowScreenID : screenLayout.screen(forWindowFrame: windowFrame)?.id
            isCrossMonitor = (prevID != nil && prevID != targetScreen.id)
        } else {
            isCrossMonitor = false
        }

        let result = windowSystem.setPosition(targetOrigin, for: window)

        switch result {
        case .success:
            if isCrossMonitor {
                if let actualPos = windowSystem.position(for: window),
                   !CenteringCalculator.isApproximatelyCentered(
                       currentOrigin: actualPos,
                       targetOrigin: targetOrigin,
                       tolerance: 4.0
                   )
                {
                    _ = windowSystem.setPosition(targetOrigin, for: window)
                }
            }
            recordActivity(
                app: app,
                windowTitle: snapshot.title,
                source: .manualCenter,
                outcome: .centered(
                    from: position,
                    to: targetOrigin,
                    size: size,
                    screenName: targetScreen.name,
                    attempt: 1
                )
            )
        case .permissionDenied:
            notifyPermissionRevoked()
        case .invalidWindow, .failure:
            break
        }
    }

    // MARK: - Known Window Bookkeeping & Memory Hygiene

    @inline(__always)
    private func isKnown(_ identity: WindowIdentity, appState: AppState) -> Bool {
        switch identity {
        case let .cgWindowID(wid):
            return knownCGWindowIDs.contains(wid)
        case let .fallback(_, hash):
            return appState.knownFallbackHashes.contains(hash)
        }
    }

    @inline(__always)
    private func markKnown(_ identity: WindowIdentity, appState: AppState) {
        switch identity {
        case let .cgWindowID(wid):
            knownCGWindowIDs.insert(wid)
            appState.knownCGWindowIDs.insert(wid)
        case let .fallback(_, hash):
            appState.knownFallbackHashes.insert(hash)
        }
    }

    @inline(__always)
    private func setLastProcessedTimestamp(_ ts: TimeInterval, for identity: WindowIdentity) {
        switch identity {
        case let .cgWindowID(wid):
            lastProcessedCGWindowTimestamp[wid] = ts
        case .fallback:
            lastProcessedFallbackTimestamp[identity] = ts
        }
    }

    private func pruneKnownWindowsIfNeeded(for appState: AppState) {
        let totalKnown = appState.knownCGWindowIDs.count + appState.knownFallbackHashes.count
        guard totalKnown > config.perPIDPruneThreshold else { return }

        let pid = appState.info.pid
        if !appState.knownCGWindowIDs.isEmpty {
            let aliveIDs = windowSystem.liveCGWindowIDs(among: appState.knownCGWindowIDs, forPID: pid)
            var keptCG: Set<UInt32> = []
            keptCG.reserveCapacity(aliveIDs.count + appState.activeSessionCount)
            for wid in appState.knownCGWindowIDs {
                if aliveIDs.contains(wid) || activeCGSessions[wid] != nil {
                    keptCG.insert(wid)
                } else {
                    knownCGWindowIDs.remove(wid)
                    lastProcessedCGWindowTimestamp.removeValue(forKey: wid)
                }
            }
            appState.knownCGWindowIDs = keptCG
        }

        if !appState.knownFallbackHashes.isEmpty {
            var keptFallback: Set<Int> = []
            for hash in appState.knownFallbackHashes {
                let identity = WindowIdentity.fallback(pid: pid, elementHash: hash)
                if activeFallbackSessions[identity] != nil {
                    keptFallback.insert(hash)
                } else {
                    lastProcessedFallbackTimestamp.removeValue(forKey: identity)
                }
            }
            appState.knownFallbackHashes = keptFallback
        }
    }

    @inline(__always)
    private func isRecentlyLaunched(_ appState: AppState) -> Bool {
        guard let launchTime = appState.launchTimestamp else { return false }
        return (scheduler.now - launchTime) <= config.launchGraceWindow
    }

    // MARK: - Activity & Notifications

    @inline(__always)
    private func nextEventUUID() -> UUID {
        eventUUIDCounter &+= 1
        let hi = eventUUIDSeedHi
        let lo = (eventUUIDCounter & 0x3FFF_FFFF_FFFF_FFFF) | 0x8000_0000_0000_0000
        let bytes: uuid_t = (
            UInt8(truncatingIfNeeded: hi >> 56),
            UInt8(truncatingIfNeeded: hi >> 48),
            UInt8(truncatingIfNeeded: hi >> 40),
            UInt8(truncatingIfNeeded: hi >> 32),
            UInt8(truncatingIfNeeded: hi >> 24),
            UInt8(truncatingIfNeeded: hi >> 16),
            UInt8(truncatingIfNeeded: hi >> 8),
            UInt8(truncatingIfNeeded: hi),
            UInt8(truncatingIfNeeded: lo >> 56),
            UInt8(truncatingIfNeeded: lo >> 48),
            UInt8(truncatingIfNeeded: lo >> 40),
            UInt8(truncatingIfNeeded: lo >> 32),
            UInt8(truncatingIfNeeded: lo >> 24),
            UInt8(truncatingIfNeeded: lo >> 16),
            UInt8(truncatingIfNeeded: lo >> 8),
            UInt8(truncatingIfNeeded: lo)
        )
        return UUID(uuid: bytes)
    }

    private func recordActivity(
        app: RunningAppInfo,
        windowTitle: String?,
        source: WindowDiscoverySource,
        outcome: ActivityOutcome
    ) {
        let event = ActivityEvent(
            id: nextEventUUID(),
            timestamp: Date(),
            appName: app.localizedName,
            bundleID: app.bundleID,
            windowTitle: windowTitle,
            source: source,
            outcome: outcome
        )

        callbacksLock.lock()
        let onEvent = _onActivityEvent
        let onUpdated = _onActivityUpdated
        callbacksLock.unlock()

        let cap = config.maxActivityHistory
        if cap > 0 {
            if onUpdated != nil {
                if !activityCacheInSync {
                    activityNewestFirstCache = materializeRingHistory()
                    activityNewestFirstCache.reserveCapacity(cap + 1)
                    activityCacheInSync = true
                }
                activityNewestFirstCache.insert(event, at: 0)
                if activityNewestFirstCache.count > cap {
                    activityNewestFirstCache.removeLast(activityNewestFirstCache.count - cap)
                }
            } else {
                if activityCacheInSync {
                    // Sync cache back into ring only if needed before dropping it
                    activityCacheInSync = false
                    activityNewestFirstCache.removeAll(keepingCapacity: false)
                }
            }

            if activityRing.isEmpty {
                activityRing = Array(repeating: nil, count: cap)
            }
            activityRing[activityWriteIndex] = event
            activityWriteIndex += 1
            if activityWriteIndex == cap {
                activityWriteIndex = 0
            }
            if activityCount < cap {
                activityCount += 1
            }
        }

        onEvent?(event)
        if let onUpdated {
            onUpdated(activityNewestFirstCache)
        }
    }

    private func materializeRingHistory() -> [ActivityEvent] {
        guard activityCount > 0 else { return [] }
        let cap = activityRing.count
        var result: [ActivityEvent] = []
        result.reserveCapacity(activityCount)
        var idx = activityWriteIndex - 1
        for _ in 0..<activityCount {
            if idx < 0 { idx = cap - 1 }
            if let event = activityRing[idx] {
                result.append(event)
            }
            idx -= 1
        }
        return result
    }

    private func materializeActivityHistory() -> [ActivityEvent] {
        if activityCacheInSync {
            return activityNewestFirstCache
        }
        return materializeRingHistory()
    }

    private func emitActivityHistoryIfObserved() {
        callbacksLock.lock()
        let onUpdated = _onActivityUpdated
        callbacksLock.unlock()
        if let onUpdated {
            onUpdated(materializeActivityHistory())
        }
    }

    private func notifyPermissionRevoked() {
        performStop()
        callbacksLock.lock()
        let callback = _onPermissionRevoked
        callbacksLock.unlock()
        callback?()
    }
}
