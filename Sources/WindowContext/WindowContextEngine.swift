import Foundation

/// The app whose window a capture reads.
struct CaptureTarget: Sendable, Equatable {
    let pid: pid_t
    let name: String?
    let bundleIdentifier: String?
}

/// The queue hand-off, waiting, retry and caching behind
/// `WindowContextProvider`, generic over the Accessibility backend so it can
/// be driven by a fake in tests. The provider adds what needs AppKit:
/// finding the frontmost app, routing reads of our own windows to the main
/// thread, and warming apps on activation.
final class WindowContextEngine<Backend: AccessibilityBackend>: @unchecked Sendable {
    /// How much longer than a capture's deadline a synchronous caller waits
    /// for the queue before taking a partial snapshot.
    static var queueSlack: TimeInterval { 0.03 }
    /// A timed-out synchronous caller borrows title and URL from a capture
    /// of the same app at most this old.
    static var partialSnapshotBorrowAge: TimeInterval { 2 }
    /// Bound on cached application elements; the cache is cleared past it.
    static var elementCacheLimit: Int { 64 }

    let backend: Backend
    private let queue: DispatchQueue
    private let isTrusted: @Sendable () -> Bool
    private let makeElement: @Sendable (pid_t) -> Backend.Element
    private let terminalHint: @Sendable (pid_t, String?) -> TerminalHint?
    private let lock = NSLock()
    private var latest: WindowContextSnapshot?
    /// Queue-confined.
    private var elements: [pid_t: Backend.Element] = [:]

    init(
        backend: Backend,
        queue: DispatchQueue,
        isTrusted: @escaping @Sendable () -> Bool,
        makeElement: @escaping @Sendable (pid_t) -> Backend.Element,
        terminalHint: @escaping @Sendable (pid_t, String?) -> TerminalHint?
    ) {
        self.backend = backend
        self.queue = queue
        self.isTrusted = isTrusted
        self.makeElement = makeElement
        self.terminalHint = terminalHint
    }

    // MARK: Cached snapshots

    /// The most recent completed capture, if younger than `maxAge`.
    func latestSnapshot(maxAge: TimeInterval) -> WindowContextSnapshot? {
        lock.lock()
        let snapshot = latest
        lock.unlock()
        guard let snapshot, Date().timeIntervalSince(snapshot.capturedAt) <= maxAge else { return nil }
        return snapshot
    }

    /// The same, only if it is for `pid`.
    func latestSnapshot(forProcess pid: pid_t?, maxAge: TimeInterval) -> WindowContextSnapshot? {
        guard let pid, let snapshot = latestSnapshot(maxAge: maxAge), snapshot.processIdentifier == pid else { return nil }
        return snapshot
    }

    // MARK: Captures

    /// Reads on the queue and waits at most the policy's deadline plus a
    /// little. If the queue doesn't answer in time: the app's identity plus
    /// the title and URL of a recent capture of the same app, with
    /// `complete` and `selectionKnown` false.
    func captureWaiting(_ target: CaptureTarget?, fields: WindowContextFields, policy: CapturePolicy) -> WindowContextSnapshot {
        let pending = enqueue { self.read(target, fields: fields, policy: policy, onQueue: true) }
        if let snapshot = pending.wait(timeout: policy.deadline + Self.queueSlack) {
            return snapshot
        }
        var partial = Self.identitySnapshot(for: target)
        partial.complete = false
        partial.selectionKnown = false
        if let recent = latestSnapshot(forProcess: target?.pid, maxAge: Self.partialSnapshotBorrowAge) {
            partial.windowTitle = recent.windowTitle
            partial.documentURL = recent.documentURL
            partial.pageTitle = recent.pageTitle
        }
        return partial
    }

    /// Reads on the queue with the background budget, once more if the
    /// first read was incomplete, keeping what the first read did get.
    func capture(_ target: CaptureTarget?, fields: WindowContextFields) async -> WindowContextSnapshot {
        let first = await readOnQueue(target, fields: fields, policy: .background)
        guard !first.complete else { return first }
        let second = await readOnQueue(target, fields: fields, policy: .background)
        return second.filling(from: first)
    }

    /// Selects `text` before the caret (see
    /// `AccessibilityCapture.selectTextBeforeCaret`). If the reads don't
    /// finish in time nothing is selected; once the change is sent, waits
    /// for its own timeouts.
    func selectTextBeforeCaret(_ target: CaptureTarget, matching text: String) -> Bool {
        let gate = CommitGate()
        let pending = enqueue { self.select(target, matching: text, gate: gate, onQueue: true) }
        let policy = SelectionChangePolicy.standard
        if let selected = pending.wait(timeout: policy.reads.deadline + Self.queueSlack) {
            return selected
        }
        if gate.cancel() {
            return false
        }
        return pending.wait(timeout: policy.setTimeout + policy.confirmTimeout + Self.queueSlack) ?? false
    }

    /// Prepays the first message to an app, off the hotkey path.
    func warm(pid: pid_t) {
        queue.async {
            guard self.isTrusted() else { return }
            _ = self.backend.read(AccessibilityCapture<Backend>.focusedWindow, of: self.element(for: pid, onQueue: true), timeout: 0.1)
        }
    }

    func forget(pid: pid_t) {
        queue.async { self.elements[pid] = nil }
    }

    // MARK: Reads (on the calling thread)

    /// One capture on the calling thread. `onQueue` says whether that is the
    /// engine's queue, which owns the element cache.
    func read(_ target: CaptureTarget?, fields: WindowContextFields, policy: CapturePolicy, onQueue: Bool) -> WindowContextSnapshot {
        var snapshot = Self.identitySnapshot(for: target)
        guard let target else {
            snapshot.selectionKnown = true
            return snapshot
        }
        let isBrowser = KnownApps.isBrowser(target.bundleIdentifier)
        if isTrusted() {
            let result = AccessibilityCapture(backend: backend).capture(
                app: element(for: target.pid, onQueue: onQueue),
                fields: fields,
                isBrowser: isBrowser,
                policy: policy
            )
            snapshot.windowTitle = result.windowTitle
            snapshot.documentURL = result.documentURL
            snapshot.selectedText = result.selectedText
            snapshot.textBeforeCaret = result.textBeforeCaret
            snapshot.focusedRole = result.focusedRole
            snapshot.focusedLabel = result.focusedLabel
            snapshot.focusedText = result.focusedText
            snapshot.selectionKnown = result.selectionKnown
            snapshot.complete = result.complete
        } else {
            snapshot.complete = false
        }
        if isBrowser, let title = snapshot.windowTitle {
            let page = BrowserTitle.clean(title, ownerBundleID: target.bundleIdentifier)
            snapshot.pageTitle = page.isEmpty ? nil : page
        }
        if fields.contains(.terminal), KnownApps.isTerminal(target.bundleIdentifier) {
            snapshot.terminal = terminalHint(target.pid, snapshot.windowTitle)
        }
        lock.lock()
        latest = snapshot
        lock.unlock()
        return snapshot
    }

    func select(_ target: CaptureTarget, matching text: String, gate: CommitGate, onQueue: Bool) -> Bool {
        guard isTrusted() else { return false }
        return AccessibilityCapture(backend: backend).selectTextBeforeCaret(
            app: element(for: target.pid, onQueue: onQueue),
            matching: text,
            gate: gate,
            policy: .standard
        )
    }

    // MARK: Helpers

    private func readOnQueue(_ target: CaptureTarget?, fields: WindowContextFields, policy: CapturePolicy) async -> WindowContextSnapshot {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.read(target, fields: fields, policy: policy, onQueue: true))
            }
        }
    }

    private func enqueue<Value>(_ work: @escaping @Sendable () -> Value) -> Pending<Value> {
        let pending = Pending<Value>()
        queue.async { pending.finish(work()) }
        return pending
    }

    private func element(for pid: pid_t, onQueue: Bool) -> Backend.Element {
        guard onQueue else { return makeElement(pid) }
        if let cached = elements[pid] { return cached }
        if elements.count >= Self.elementCacheLimit { elements.removeAll() }
        let element = makeElement(pid)
        elements[pid] = element
        return element
    }

    static func identitySnapshot(for target: CaptureTarget?) -> WindowContextSnapshot {
        WindowContextSnapshot(
            capturedAt: Date(),
            complete: true,
            appName: target?.name,
            bundleIdentifier: target?.bundleIdentifier,
            processIdentifier: target?.pid
        )
    }
}

extension WindowContextSnapshot {
    /// This (later) snapshot with gaps filled from an `earlier` read of the
    /// same app: a retry that timed out where the first read succeeded must
    /// not lose what the first read got, above all a known selection.
    func filling(from earlier: WindowContextSnapshot) -> WindowContextSnapshot {
        guard earlier.processIdentifier == processIdentifier else { return self }
        var merged = self
        merged.windowTitle = windowTitle ?? earlier.windowTitle
        merged.documentURL = documentURL ?? earlier.documentURL
        merged.pageTitle = pageTitle ?? earlier.pageTitle
        merged.textBeforeCaret = textBeforeCaret ?? earlier.textBeforeCaret
        merged.terminal = terminal ?? earlier.terminal
        if !selectionKnown && earlier.selectionKnown {
            merged.selectedText = earlier.selectedText
            merged.selectionKnown = true
        }
        return merged
    }
}
