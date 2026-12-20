import AppKit
import ApplicationServices
import AutoCenterCore
import CoreGraphics
import Foundation

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(
    _ element: AXUIElement,
    _ windowID: UnsafeMutablePointer<CGWindowID>
) -> AXError

@_silgen_name("CGWindowListCreate")
private func _CGWindowListCreate(
    _ option: CGWindowListOption,
    _ relativeToWindow: CGWindowID
) -> Unmanaged<CFArray>?

private nonisolated(unsafe) let axFullScreenAttributeCF = "AXFullScreen" as CFString
private nonisolated(unsafe) let axEnhancedUserInterfaceAttributeCF = "AXEnhancedUserInterface" as CFString
private nonisolated(unsafe) let axWindowCreatedNotifCF = kAXWindowCreatedNotification as CFString
private nonisolated(unsafe) let axFocusedWindowNotifCF = kAXFocusedWindowChangedNotification as CFString
private nonisolated(unsafe) let axMainWindowNotifCF = kAXMainWindowChangedNotification as CFString
private nonisolated(unsafe) let axRoleAttrCF = kAXRoleAttribute as CFString
private nonisolated(unsafe) let axSubroleAttrCF = kAXSubroleAttribute as CFString
private nonisolated(unsafe) let axTitleAttrCF = kAXTitleAttribute as CFString
private nonisolated(unsafe) let axPositionAttrCF = kAXPositionAttribute as CFString
private nonisolated(unsafe) let axSizeAttrCF = kAXSizeAttribute as CFString
private nonisolated(unsafe) let axMinimizedAttrCF = kAXMinimizedAttribute as CFString
private nonisolated(unsafe) let axModalAttrCF = kAXModalAttribute as CFString
private nonisolated(unsafe) let axWindowsAttrCF = kAXWindowsAttribute as CFString
private nonisolated(unsafe) let axFocusedWindowAttrCF = kAXFocusedWindowAttribute as CFString
private nonisolated(unsafe) let axMainWindowAttrCF = kAXMainWindowAttribute as CFString
private nonisolated(unsafe) let axMainAttrCF = kAXMainAttribute as CFString
private nonisolated(unsafe) let axFrontmostAttrCF = kAXFrontmostAttribute as CFString
private nonisolated(unsafe) let axRaiseActionCF = kAXRaiseAction as CFString

final class AXWindowHandle: WindowHandle, @unchecked Sendable {
    let element: AXUIElement
    let pid: Int32
    let identity: WindowIdentity

    // Cached on the serial worker thread to avoid redundant CGWindowList IPCs during readiness retries.
    var hasCheckedWindowLayer = false
    var cachedWindowLayer: Int?

    init(element: AXUIElement, pid: Int32) {
        self.element = element
        self.pid = pid
        AXUIElementSetMessagingTimeout(element, AXWindowSystem.messagingTimeoutSeconds)

        var wid: CGWindowID = 0
        let err = _AXUIElementGetWindow(element, &wid)
        if err == .success && wid != 0 {
            self.identity = .cgWindowID(wid)
        } else {
            self.identity = .fallback(pid: pid, elementHash: Int(CFHash(element)))
        }
    }
}

/// Real macOS Accessibility + CoreGraphics WindowSystemProvider.
/// Must be called from `workerThread`'s CFRunLoop.
final class AXWindowSystem: WindowSystemProvider, @unchecked Sendable {
    static let messagingTimeoutSeconds: Float = 0.25

    private nonisolated(unsafe) static let observedNotifications: [CFString] = [
        axWindowCreatedNotifCF,
        axFocusedWindowNotifCF,
        axMainWindowNotifCF,
    ]

    private nonisolated(unsafe) static let snapshotAttributes: CFArray = [
        axRoleAttrCF,        // 0
        axSubroleAttrCF,     // 1
        axTitleAttrCF,       // 2
        axPositionAttrCF,    // 3
        axSizeAttrCF,        // 4
        axMinimizedAttrCF,   // 5
        axFullScreenAttributeCF, // 6
        axModalAttrCF,       // 7
    ] as CFArray

    private nonisolated(unsafe) static let stabilizationAttributes: CFArray = [
        axPositionAttrCF,        // 0
        axSizeAttrCF,            // 1
        axMinimizedAttrCF,       // 2
        axFullScreenAttributeCF, // 3
    ] as CFArray

    private nonisolated(unsafe) static let cgWindowNumberKeyPtr = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()
    private nonisolated(unsafe) static let cgWindowOwnerPIDKeyPtr = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
    private nonisolated(unsafe) static let cgWindowLayerKeyPtr = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()

    private final class ObserverEntry {
        let pid: Int32
        let observer: AXObserver
        let appElement: AXUIElement
        let handler: @Sendable (Int32, any WindowHandle, WindowDiscoverySource) -> Void
        var enhancedUIUnsupported = false

        init(
            pid: Int32,
            observer: AXObserver,
            appElement: AXUIElement,
            handler: @escaping @Sendable (Int32, any WindowHandle, WindowDiscoverySource) -> Void
        ) {
            self.pid = pid
            self.observer = observer
            self.appElement = appElement
            self.handler = handler
        }
    }

    private let workerThread: AXWorkerThread
    private var observers: [Int32: ObserverEntry] = [:]

    init(workerThread: AXWorkerThread) {
        self.workerThread = workerThread
    }

    /// Uses `CGWindowListCreate` to fetch raw window IDs directly from WindowServer without
    /// serializing thousands of window info dictionaries (~100x faster than `CGWindowListCopyWindowInfo`).
    func allExistingCGWindowIDs() -> Set<UInt32> {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let array = _CGWindowListCreate(options, kCGNullWindowID)?.takeRetainedValue() else {
            return []
        }

        let count = CFArrayGetCount(array)
        var ids: Set<UInt32> = []
        ids.reserveCapacity(count)
        for i in 0..<count {
            let raw = CFArrayGetValueAtIndex(array, i)
            let wid = UInt32(truncatingIfNeeded: UInt(bitPattern: raw))
            if wid != 0 {
                ids.insert(wid)
            }
        }
        return ids
    }

    /// Fast pruning path: intersects candidates against `CGWindowListCreate`, then verifies PID ownership
    /// ONLY on the tiny surviving subset via `CGWindowListCreateDescriptionFromArray`.
    func liveCGWindowIDs(among candidateIDs: Set<UInt32>, forPID pid: Int32) -> Set<UInt32> {
        guard !candidateIDs.isEmpty else { return [] }
        let allIDs = allExistingCGWindowIDs()
        var survivingPointers: [UnsafeRawPointer?] = []
        for wid in candidateIDs where allIDs.contains(wid) {
            survivingPointers.append(UnsafeRawPointer(bitPattern: UInt(wid)))
        }
        guard !survivingPointers.isEmpty else { return [] }

        let descArray: CFArray? = survivingPointers.withUnsafeMutableBufferPointer { buf in
            guard let idArr = CFArrayCreate(kCFAllocatorDefault, buf.baseAddress, buf.count, nil) else {
                return nil
            }
            return CGWindowListCreateDescriptionFromArray(idArr)
        }
        guard let array = descArray else { return [] }

        let count = CFArrayGetCount(array)
        var owned: Set<UInt32> = []
        owned.reserveCapacity(count)
        for i in 0..<count {
            guard let rawDict = CFArrayGetValueAtIndex(array, i) else { continue }
            let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
            guard let ownerPID = Self.cfDictInt32(dict, keyPtr: Self.cgWindowOwnerPIDKeyPtr),
                  ownerPID == pid
            else {
                continue
            }
            if let num = Self.cfDictUInt32(dict, keyPtr: Self.cgWindowNumberKeyPtr), num != 0 {
                owned.insert(num)
            }
        }
        return owned
    }

    func activeCGWindowIDs(forPID pid: Int32) -> Set<UInt32> {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let array = CGWindowListCopyWindowInfo(options, kCGNullWindowID) else {
            return []
        }

        let count = CFArrayGetCount(array)
        var ids: Set<UInt32> = []
        for i in 0..<count {
            guard let rawDict = CFArrayGetValueAtIndex(array, i) else { continue }
            let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
            guard let ownerPID = Self.cfDictInt32(dict, keyPtr: Self.cgWindowOwnerPIDKeyPtr),
                  ownerPID == pid
            else {
                continue
            }
            if let num = Self.cfDictUInt32(dict, keyPtr: Self.cgWindowNumberKeyPtr), num != 0 {
                ids.insert(num)
            }
        }
        return ids
    }

    func attachObserver(
        forPID pid: Int32,
        handler: @escaping @Sendable (Int32, any WindowHandle, WindowDiscoverySource) -> Void
    ) -> ObserverAttachResult {
        if observers[pid] != nil {
            return .attached
        }

        var observerRef: AXObserver?
        let createErr = AXObserverCreate(pid, Self.axObserverCallback, &observerRef)
        if createErr != .success {
            return mapAttachError(createErr)
        }
        guard let observer = observerRef else {
            return .transientFailure(code: AXError.failure.rawValue)
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, Self.messagingTimeoutSeconds)

        let entry = ObserverEntry(
            pid: pid,
            observer: observer,
            appElement: appElement,
            handler: handler
        )
        let refcon = Unmanaged.passUnretained(entry).toOpaque()

        var registeredCount = 0
        var lastError: AXError = .success

        for notification in Self.observedNotifications {
            let addErr = AXObserverAddNotification(observer, appElement, notification, refcon)
            if addErr == .success || addErr == .notificationAlreadyRegistered {
                registeredCount += 1
            } else {
                lastError = addErr
                if addErr == .apiDisabled {
                    return .permissionDenied
                }
            }
        }

        guard registeredCount > 0 else {
            return mapAttachError(lastError)
        }

        // Store entry BEFORE adding to run loop so refcon is guaranteed alive.
        observers[pid] = entry
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(workerThread.runLoop, source, .defaultMode)
        return .attached
    }

    func detachObserver(forPID pid: Int32) {
        guard let entry = observers.removeValue(forKey: pid) else { return }
        let source = AXObserverGetRunLoopSource(entry.observer)
        CFRunLoopRemoveSource(workerThread.runLoop, source, .defaultMode)

        for notification in Self.observedNotifications {
            AXObserverRemoveNotification(entry.observer, entry.appElement, notification)
        }
    }

    func detachAllObservers() {
        let allPIDs = Array(observers.keys)
        for pid in allPIDs {
            detachObserver(forPID: pid)
        }
    }

    func windows(forPID pid: Int32) -> [any WindowHandle] {
        let appElement = cachedAppElement(forPID: pid)

        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, axWindowsAttrCF, &value)
        guard err == .success, let elements = value as? [AXUIElement] else {
            return []
        }

        var handles: [any WindowHandle] = []
        handles.reserveCapacity(elements.count)
        for element in elements {
            handles.append(AXWindowHandle(element: element, pid: pid))
        }
        return handles
    }

    func focusedWindow(forPID pid: Int32) -> (any WindowHandle)? {
        let appElement = cachedAppElement(forPID: pid)

        var value: CFTypeRef?
        var err = AXUIElementCopyAttributeValue(appElement, axFocusedWindowAttrCF, &value)
        if err != .success || value == nil {
            err = AXUIElementCopyAttributeValue(appElement, axMainWindowAttrCF, &value)
        }
        guard err == .success, let raw = value, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return nil
        }

        let element = unsafeDowncast(raw, to: AXUIElement.self)
        return AXWindowHandle(element: element, pid: pid)
    }

    /// Reads all required window attributes in ONE single batched Mach IPC round-trip
    /// via `AXUIElementCopyMultipleAttributeValues`, avoiding N×timeout stalls on slow apps.
    func snapshot(for window: any WindowHandle) -> WindowSnapshotResult {
        guard let handle = window as? AXWindowHandle else { return .notFound }
        let element = handle.element

        var valuesRef: CFArray?
        let batchErr = AXUIElementCopyMultipleAttributeValues(
            element,
            Self.snapshotAttributes,
            [], // non-strict: individual unsupported attributes return AXError sentinel instead of failing the batch
            &valuesRef
        )

        if batchErr == .apiDisabled {
            return .permissionDenied
        }
        if batchErr == .invalidUIElement {
            return .notFound
        }
        if batchErr == .cannotComplete {
            // App temporarily busy (e.g. launching); let readiness check retry without extra IPC calls.
            return .snapshot(WindowSnapshot(
                identity: handle.identity,
                pid: handle.pid,
                role: nil,
                subrole: nil,
                position: nil,
                size: nil,
                isPositionSettable: false,
                windowLayer: nil
            ))
        }

        guard batchErr == .success, let values = valuesRef, CFArrayGetCount(values) == 8 else {
            return .notFound
        }

        return withExtendedLifetime(values) {
            let v0 = Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 0)!).takeUnretainedValue()
            // If the role entry itself is an AXError(.invalidUIElement), the window was destroyed.
            if let roleAXErr = extractAXError(v0) {
                if roleAXErr == .apiDisabled {
                    return .permissionDenied
                }
                if roleAXErr == .invalidUIElement {
                    return .notFound
                }
            }

            let role = extractString(v0)
            let subrole = extractString(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 1)!).takeUnretainedValue())
            let title = extractString(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 2)!).takeUnretainedValue())
            let position = extractPoint(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 3)!).takeUnretainedValue())
            let size = extractSize(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 4)!).takeUnretainedValue())
            let isMinimized = extractBool(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 5)!).takeUnretainedValue()) ?? false
            let isFullScreen = extractBool(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 6)!).takeUnretainedValue()) ?? false
            let isModal = extractBool(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 7)!).takeUnretainedValue()) ?? false

            // Refresh identity in case CGWindowID wasn't assigned at the exact microsecond of creation.
            let resolvedIdentity: WindowIdentity
            if case .fallback = handle.identity {
                var wid: CGWindowID = 0
                if _AXUIElementGetWindow(element, &wid) == .success && wid != 0 {
                    resolvedIdentity = .cgWindowID(wid)
                } else {
                    resolvedIdentity = handle.identity
                }
            } else {
                resolvedIdentity = handle.identity
            }

            // Fast-path: skip extra IPC/CGWindow queries for non-windows, sheets, minimized, or fullscreen windows.
            let worthLayerProbe = (role == WindowFilter.standardWindowRole)
                && !isMinimized
                && !isFullScreen
                && (subrole == nil || subrole == WindowFilter.standardWindowSubrole || subrole == WindowFilter.dialogSubrole)

            let layer: Int?
            if worthLayerProbe {
                if handle.hasCheckedWindowLayer {
                    layer = handle.cachedWindowLayer
                } else if let wid = resolvedIdentity.cgWindowIDValue {
                    let queried = windowLayer(for: wid)
                    handle.cachedWindowLayer = queried
                    handle.hasCheckedWindowLayer = true
                    layer = queried
                } else {
                    layer = nil
                }
            } else {
                layer = nil
            }

            // Only query AXUIElementIsAttributeSettable when all cheaper checks (role, subrole,
            // layer, geometry readiness) have passed so placeholder/non-normal windows never pay this IPC.
            let isPositionSettable: Bool
            if worthLayerProbe,
               (layer == nil || layer == 0),
               subrole != nil,
               let pos = position, let sz = size,
               pos.x.isFinite && pos.y.isFinite && sz.width.isFinite && sz.height.isFinite,
               sz.width >= WindowFilter.minimumWindowSize.width,
               sz.height >= WindowFilter.minimumWindowSize.height
            {
                var settable: DarwinBoolean = false
                let settableErr = AXUIElementIsAttributeSettable(element, axPositionAttrCF, &settable)
                if settableErr == .apiDisabled {
                    return .permissionDenied
                }
                isPositionSettable = (settableErr == .success) ? settable.boolValue : false
            } else {
                isPositionSettable = false
            }

            return .snapshot(WindowSnapshot(
                identity: resolvedIdentity,
                pid: handle.pid,
                title: title,
                role: role,
                subrole: subrole,
                position: position,
                size: size,
                isMinimized: isMinimized,
                isFullScreen: isFullScreen,
                isModal: isModal,
                isPositionSettable: isPositionSettable,
                windowLayer: layer
            ))
        }
    }

    /// Minimal 1-IPC stabilization read (4 dynamic attributes only), avoiding redundant
    /// `kAXTitleAttribute`, `AXUIElementIsAttributeSettable`, and `CGWindowListCopyWindowInfo` IPCs.
    func stabilizationSnapshot(for window: any WindowHandle, previous: WindowSnapshot) -> WindowSnapshotResult {
        guard let handle = window as? AXWindowHandle else { return .notFound }
        let element = handle.element

        var valuesRef: CFArray?
        let batchErr = AXUIElementCopyMultipleAttributeValues(
            element,
            Self.stabilizationAttributes,
            [],
            &valuesRef
        )

        if batchErr == .apiDisabled {
            return .permissionDenied
        }
        if batchErr == .invalidUIElement {
            return .notFound
        }
        if batchErr == .cannotComplete {
            return .snapshot(previous)
        }

        guard batchErr == .success, let values = valuesRef, CFArrayGetCount(values) == 4 else {
            return .notFound
        }

        return withExtendedLifetime(values) {
            let v0 = Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 0)!).takeUnretainedValue()
            if let posErr = extractAXError(v0) {
                if posErr == .apiDisabled { return .permissionDenied }
                if posErr == .invalidUIElement { return .notFound }
            }

            let position = extractPoint(v0)
            let size = extractSize(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 1)!).takeUnretainedValue())
            let isMinimized = extractBool(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 2)!).takeUnretainedValue()) ?? false
            let isFullScreen = extractBool(Unmanaged<AnyObject>.fromOpaque(CFArrayGetValueAtIndex(values, 3)!).takeUnretainedValue()) ?? false

            return .snapshot(WindowSnapshot(
                identity: previous.identity,
                pid: handle.pid,
                title: previous.title,
                role: previous.role,
                subrole: previous.subrole,
                position: position,
                size: size,
                isMinimized: isMinimized,
                isFullScreen: isFullScreen,
                isModal: previous.isModal,
                isPositionSettable: previous.isPositionSettable,
                windowLayer: previous.windowLayer
            ))
        }
    }

    /// Lightweight 1-IPC position read for cross-monitor clamp verification.
    func position(for window: any WindowHandle) -> CGPoint? {
        guard let handle = window as? AXWindowHandle else { return nil }
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(handle.element, axPositionAttrCF, &value)
        guard err == .success, let raw = value else { return nil }
        return extractPoint(raw)
    }

    /// Lightweight 1-IPC title read for skipped tab tear-off drag logging.
    func title(for window: any WindowHandle) -> String? {
        guard let handle = window as? AXWindowHandle else { return nil }
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(handle.element, axTitleAttrCF, &value)
        guard err == .success, let raw = value else { return nil }
        return raw as? String
    }

    func setPosition(_ point: CGPoint, for window: any WindowHandle) -> WindowSetPositionResult {
        guard let handle = window as? AXWindowHandle else {
            return .invalidWindow
        }

        let element = handle.element
        var mutablePoint = point
        guard let axValue = AXValueCreate(.cgPoint, &mutablePoint) else {
            return .failure(code: AXError.failure.rawValue)
        }

        // Workaround for known macOS AX quirk: when an app already has AXEnhancedUserInterface
        // enabled (e.g. by VoiceOver/Grammarly/Chrome accessibility), setting kAXPositionAttribute
        // can animate erratically or be clamped. Only temporarily disable if it was already true.
        let observerEntry = observers[handle.pid]
        let appElement = observerEntry?.appElement ?? cachedAppElement(forPID: handle.pid)
        let hadEnhancedUI: Bool
        if observerEntry?.enhancedUIUnsupported == true {
            hadEnhancedUI = false
        } else {
            var enhancedVal: CFTypeRef?
            let enhancedErr = AXUIElementCopyAttributeValue(appElement, axEnhancedUserInterfaceAttributeCF, &enhancedVal)
            if enhancedErr == .attributeUnsupported {
                observerEntry?.enhancedUIUnsupported = true
                hadEnhancedUI = false
            } else if enhancedErr == .success, let raw = enhancedVal {
                hadEnhancedUI = extractBool(raw) == true
            } else {
                hadEnhancedUI = false
            }
        }
        if hadEnhancedUI {
            AXUIElementSetAttributeValue(appElement, axEnhancedUserInterfaceAttributeCF, kCFBooleanFalse)
        }
        defer {
            if hadEnhancedUI {
                AXUIElementSetAttributeValue(appElement, axEnhancedUserInterfaceAttributeCF, kCFBooleanTrue)
            }
        }

        let err = AXUIElementSetAttributeValue(element, axPositionAttrCF, axValue)
        switch err {
        case .success:
            return .success
        case .apiDisabled:
            return .permissionDenied
        case .invalidUIElement:
            return .invalidWindow
        default:
            return .failure(code: err.rawValue)
        }
    }

    func raise(_ window: any WindowHandle) -> WindowRaiseResult {
        guard let handle = window as? AXWindowHandle else {
            return .invalidWindow
        }

        let element = handle.element
        let appElement = cachedAppElement(forPID: handle.pid)

        // 1. Promote this window within its owning app BEFORE bringing the app forward
        // so an older window of the same app does not flash on top first.
        let mainErr = AXUIElementSetAttributeValue(element, axMainAttrCF, kCFBooleanTrue)
        if mainErr == .apiDisabled {
            return .permissionDenied
        }
        if mainErr == .invalidUIElement {
            return .invalidWindow
        }

        let raiseErr = AXUIElementPerformAction(element, axRaiseActionCF)
        if raiseErr == .apiDisabled {
            return .permissionDenied
        }
        if raiseErr == .invalidUIElement {
            return .invalidWindow
        }

        // 2. If the owning app is not currently frontmost (e.g. a document opened from
        // Finder while Finder stayed active), bring the owning app to the front.
        let runningApp = NSRunningApplication(processIdentifier: handle.pid)
        var didSetFrontmost = false
        var didActivateApp = false

        if runningApp?.isActive != true {
            if runningApp?.isHidden == true {
                _ = runningApp?.unhide()
            }

            let frontmostErr = AXUIElementSetAttributeValue(appElement, axFrontmostAttrCF, kCFBooleanTrue)
            if frontmostErr == .apiDisabled {
                return .permissionDenied
            }
            didSetFrontmost = (frontmostErr == .success)

            if let runningApp {
                if #available(macOS 14.0, *) {
                    didActivateApp = runningApp.activate()
                } else {
                    didActivateApp = runningApp.activate(options: .activateIgnoringOtherApps)
                }
            }

            // Re-raise the specific new window after activation so it remains above any
            // previously active window of the same application.
            _ = AXUIElementPerformAction(element, axRaiseActionCF)
        }

        if raiseErr == .success || didSetFrontmost || didActivateApp {
            return .success
        }
        return .failure(code: raiseErr.rawValue)
    }

    // MARK: - Private Helpers

    @inline(__always)
    private func cachedAppElement(forPID pid: Int32) -> AXUIElement {
        if let existing = observers[pid] {
            return existing.appElement
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, Self.messagingTimeoutSeconds)
        return appElement
    }

    private static let axObserverCallback: AXObserverCallback = { _, element, notification, refcon in
        guard let refcon else { return }
        let entry = Unmanaged<ObserverEntry>.fromOpaque(refcon).takeUnretainedValue()

        let source: WindowDiscoverySource
        if CFEqual(notification, axWindowCreatedNotifCF) {
            source = .axWindowCreated
        } else if CFEqual(notification, axFocusedWindowNotifCF) {
            source = .axFocusedWindowChanged
        } else if CFEqual(notification, axMainWindowNotifCF) {
            source = .axMainWindowChanged
        } else {
            return
        }

        var targetElement = element

        // Some apps emit focused/main window notifications with the AXApplication element instead
        // of the window element; resolve the actual focused/main window if that happens.
        if source != .axWindowCreated, CFEqual(targetElement, entry.appElement) {
            var focusedRef: CFTypeRef?
            let attr = (source == .axFocusedWindowChanged) ? axFocusedWindowAttrCF : axMainWindowAttrCF
            if AXUIElementCopyAttributeValue(entry.appElement, attr, &focusedRef) == .success,
               let raw = focusedRef,
               CFGetTypeID(raw) == AXUIElementGetTypeID()
            {
                targetElement = unsafeDowncast(raw, to: AXUIElement.self)
            } else {
                return
            }
        }

        let handle = AXWindowHandle(element: targetElement, pid: entry.pid)
        entry.handler(entry.pid, handle, source)
    }

    private func mapAttachError(_ error: AXError) -> ObserverAttachResult {
        switch error {
        case .apiDisabled:
            return .permissionDenied
        case .cannotComplete, .failure, .invalidUIElement, .notImplemented:
            return .transientFailure(code: error.rawValue)
        default:
            return .permanentFailure(code: error.rawValue)
        }
    }

    @inline(__always)
    private func extractAXError(_ value: AnyObject) -> AXError? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axVal = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axVal) == .axError else { return nil }
        var err: AXError = .success
        return AXValueGetValue(axVal, .axError, &err) ? err : nil
    }

    @inline(__always)
    private func extractString(_ value: AnyObject) -> String? {
        guard CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return value as? String
    }

    @inline(__always)
    private func extractBool(_ value: AnyObject) -> Bool? {
        let typeID = CFGetTypeID(value)
        if typeID == CFBooleanGetTypeID() {
            return CFBooleanGetValue(unsafeDowncast(value, to: CFBoolean.self))
        }
        if typeID == CFNumberGetTypeID() {
            var num: Int32 = 0
            return CFNumberGetValue(unsafeDowncast(value, to: CFNumber.self), .sInt32Type, &num) ? (num != 0) : nil
        }
        return nil
    }

    @inline(__always)
    private func extractPoint(_ value: AnyObject) -> CGPoint? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axVal = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axVal) == .cgPoint else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(axVal, .cgPoint, &point) ? point : nil
    }

    @inline(__always)
    private func extractSize(_ value: AnyObject) -> CGSize? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axVal = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axVal) == .cgSize else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(axVal, .cgSize, &size) ? size : nil
    }

    private func windowLayer(for cgWindowID: CGWindowID) -> Int? {
        guard let array = CGWindowListCopyWindowInfo([.optionIncludingWindow], cgWindowID),
              CFArrayGetCount(array) > 0,
              let rawDict = CFArrayGetValueAtIndex(array, 0)
        else {
            return nil
        }
        let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
        guard let rawNum = CFDictionaryGetValue(dict, Self.cgWindowLayerKeyPtr) else {
            return nil
        }
        var layer: Int = 0
        return CFNumberGetValue(unsafeBitCast(rawNum, to: CFNumber.self), .longType, &layer) ? layer : nil
    }

    @inline(__always)
    private static func cfDictInt32(_ dict: CFDictionary, keyPtr: UnsafeRawPointer) -> Int32? {
        guard let raw = CFDictionaryGetValue(dict, keyPtr) else { return nil }
        var val: Int32 = 0
        return CFNumberGetValue(unsafeBitCast(raw, to: CFNumber.self), .sInt32Type, &val) ? val : nil
    }

    @inline(__always)
    private static func cfDictUInt32(_ dict: CFDictionary, keyPtr: UnsafeRawPointer) -> UInt32? {
        guard let raw = CFDictionaryGetValue(dict, keyPtr) else { return nil }
        var val: Int64 = 0
        guard CFNumberGetValue(unsafeBitCast(raw, to: CFNumber.self), .sInt64Type, &val), val > 0 else {
            return nil
        }
        return UInt32(truncatingIfNeeded: val)
    }
}
