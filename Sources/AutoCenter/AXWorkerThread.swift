import AutoCenterCore
import CoreFoundation
import Darwin
import Foundation
import os

/// A dedicated lightweight `.userInteractive` background thread running its own `CFRunLoop`.
/// All `AXObserver` run loop sources, `AXUIElement` IPC calls, and `WindowLifecycleEngine` state
/// execute serially on this thread so slow or hung target apps NEVER block the main UI thread.
///
/// Uses a single reusable `CFRunLoopTimer` backed by a lightweight binary min-heap so bursts of
/// readiness/stabilization timers allocate zero CoreFoundation timers and trigger minimal syscalls.
final class AXWorkerThread: EngineScheduler, @unchecked Sendable {
    private static let distantFutureTime: CFAbsoluteTime = 4_102_444_800.0

    private final class TimerTask: CancellableTask, @unchecked Sendable {
        let fireTime: CFAbsoluteTime
        var sequence: UInt64 = 0
        private let worker: AXWorkerThread
        var work: (@Sendable () -> Void)?
        var isCancelled = false

        init(worker: AXWorkerThread, fireTime: CFAbsoluteTime, work: @escaping @Sendable () -> Void) {
            self.worker = worker
            self.fireTime = fireTime
            self.work = work
        }

        func cancel() {
            worker.cancelTask(self)
        }
    }

    private let readySemaphore = DispatchSemaphore(value: 0)
    private let cancelLockPtr: UnsafeMutablePointer<os_unfair_lock>
    private var thread: Thread?
    private var _runLoop: CFRunLoop!
    private var workerPthread: pthread_t!

    // Timer heap state — accessed strictly on the worker thread.
    private var masterTimer: CFRunLoopTimer?
    private var armedFireTime: CFAbsoluteTime = AXWorkerThread.distantFutureTime
    private var timerHeap: [TimerTask] = []
    private var nextSequence: UInt64 = 0
    private var pendingCancelledCount = 0

    var runLoop: CFRunLoop {
        _runLoop
    }

    @inline(__always)
    var isCurrentThread: Bool {
        pthread_equal(pthread_self(), workerPthread) != 0
    }

    var now: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    init(name: String = "com.autocenter.ax-worker") {
        let ptr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock())
        self.cancelLockPtr = ptr

        let workerThread = Thread { [weak self] in
            guard let self else { return }
            self.workerPthread = pthread_self()
            let rl = CFRunLoopGetCurrent()!
            self._runLoop = rl

            // Add a dummy port source so CFRunLoopRun() never exits prematurely when idle.
            var context = CFRunLoopSourceContext()
            if let keepAliveSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) {
                CFRunLoopAddSource(rl, keepAliveSource, .defaultMode)
            }

            // Single reusable master timer driven by the binary min-heap.
            if let timer = CFRunLoopTimerCreateWithHandler(
                kCFAllocatorDefault,
                Self.distantFutureTime,
                Self.distantFutureTime,
                0,
                0,
                { [weak self] _ in
                    self?.fireDueTimers()
                }
            ) {
                self.masterTimer = timer
                CFRunLoopAddTimer(rl, timer, .defaultMode)
            }

            self.readySemaphore.signal()
            CFRunLoopRun()
        }
        workerThread.name = name
        workerThread.qualityOfService = .userInteractive
        self.thread = workerThread
        workerThread.start()
        readySemaphore.wait()
    }

    deinit {
        cancelLockPtr.deinitialize(count: 1)
        cancelLockPtr.deallocate()
    }

    func async(_ work: @escaping @Sendable () -> Void) {
        let rl = _runLoop!
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) {
            work()
        }
        CFRunLoopWakeUp(rl)
    }

    @inline(__always)
    var executesObserverCallbacksInline: Bool {
        isCurrentThread
    }

    @discardableResult
    func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> any CancellableTask {
        let clampedDelay = max(0.001, delay)
        let fireTime = CFAbsoluteTimeGetCurrent() + clampedDelay
        let task = TimerTask(worker: self, fireTime: fireTime, work: work)

        if isCurrentThread {
            enqueueOnWorkerThread(task)
            return task
        }

        async { [weak self] in
            self?.enqueueOnWorkerThread(task)
        }
        return task
    }

    func stop() {
        let rl = _runLoop!
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            if let self {
                if let timer = self.masterTimer {
                    CFRunLoopTimerInvalidate(timer)
                    self.masterTimer = nil
                }
                self.timerHeap.removeAll()
                self.pendingCancelledCount = 0
                self.armedFireTime = Self.distantFutureTime
            }
            CFRunLoopStop(rl)
        }
        CFRunLoopWakeUp(rl)
    }

    // MARK: - Min-Heap Timer Scheduler (worker thread)

    private func cancelTask(_ task: TimerTask) {
        os_unfair_lock_lock(cancelLockPtr)
        let wasCancelled = task.isCancelled
        task.isCancelled = true
        task.work = nil
        os_unfair_lock_unlock(cancelLockPtr)

        if !wasCancelled && isCurrentThread {
            pendingCancelledCount += 1
            if timerHeap.count > 64 && pendingCancelledCount * 2 >= timerHeap.count {
                compactHeapOnWorkerThread()
            }
        }
    }

    private func enqueueOnWorkerThread(_ task: TimerTask) {
        os_unfair_lock_lock(cancelLockPtr)
        let alreadyCancelled = task.isCancelled
        os_unfair_lock_unlock(cancelLockPtr)
        if alreadyCancelled { return }

        nextSequence &+= 1
        task.sequence = nextSequence
        heapPush(task)

        if task.fireTime < armedFireTime, let timer = masterTimer {
            armedFireTime = task.fireTime
            CFRunLoopTimerSetNextFireDate(timer, armedFireTime)
        }
    }

    private func fireDueTimers() {
        let now = CFAbsoluteTimeGetCurrent()

        while let top = timerHeap.first {
            os_unfair_lock_lock(cancelLockPtr)
            let cancelled = top.isCancelled
            let work: (@Sendable () -> Void)?
            if !cancelled && top.fireTime <= now + 0.0005 {
                work = top.work
                top.work = nil
                top.isCancelled = true
            } else {
                work = nil
            }
            os_unfair_lock_unlock(cancelLockPtr)

            if cancelled {
                _ = heapPop()
                if pendingCancelledCount > 0 { pendingCancelledCount -= 1 }
                continue
            }

            if let work {
                _ = heapPop()
                work()
            } else {
                break
            }
        }

        // Skip any remaining cancelled entries at the top of the heap before re-arming.
        while let top = timerHeap.first {
            os_unfair_lock_lock(cancelLockPtr)
            let cancelled = top.isCancelled
            os_unfair_lock_unlock(cancelLockPtr)
            if cancelled {
                _ = heapPop()
                if pendingCancelledCount > 0 { pendingCancelledCount -= 1 }
            } else {
                break
            }
        }

        if let timer = masterTimer {
            let nextFire = timerHeap.first?.fireTime ?? Self.distantFutureTime
            armedFireTime = nextFire
            CFRunLoopTimerSetNextFireDate(timer, nextFire)
        }
    }

    private func compactHeapOnWorkerThread() {
        os_unfair_lock_lock(cancelLockPtr)
        var live: [TimerTask] = []
        live.reserveCapacity(timerHeap.count - pendingCancelledCount)
        for task in timerHeap where !task.isCancelled {
            live.append(task)
        }
        os_unfair_lock_unlock(cancelLockPtr)

        timerHeap = live
        pendingCancelledCount = 0
        // Bottom-up Floyd heapify in O(N).
        if timerHeap.count > 1 {
            var i = (timerHeap.count / 2) - 1
            while i >= 0 {
                siftDown(from: i)
                i -= 1
            }
        }
    }

    @inline(__always)
    private func isHigherPriority(_ a: TimerTask, _ b: TimerTask) -> Bool {
        a.fireTime < b.fireTime || (a.fireTime == b.fireTime && a.sequence < b.sequence)
    }

    private func heapPush(_ task: TimerTask) {
        timerHeap.append(task)
        var child = timerHeap.count - 1
        while child > 0 {
            let parent = (child - 1) >> 1
            if isHigherPriority(timerHeap[child], timerHeap[parent]) {
                timerHeap.swapAt(child, parent)
                child = parent
            } else {
                break
            }
        }
    }

    private func heapPop() -> TimerTask {
        let top = timerHeap[0]
        let last = timerHeap.removeLast()
        if !timerHeap.isEmpty {
            timerHeap[0] = last
            siftDown(from: 0)
        }
        return top
    }

    private func siftDown(from startIndex: Int) {
        let count = timerHeap.count
        var parent = startIndex
        while true {
            let left = (parent << 1) + 1
            guard left < count else { break }
            let right = left + 1
            var smallest = left
            if right < count && isHigherPriority(timerHeap[right], timerHeap[left]) {
                smallest = right
            }
            if isHigherPriority(timerHeap[smallest], timerHeap[parent]) {
                timerHeap.swapAt(parent, smallest)
                parent = smallest
            } else {
                break
            }
        }
    }
}
