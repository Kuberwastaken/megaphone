import AppKit
import ApplicationServices

/// Reads what is in front of the user and turns it into a
/// `WindowContextSnapshot`; dictation's context capture goes through it.
/// (ScreenTextService's tree walk and the meetings roster still make their
/// own reads, with their own budgets.)
///
/// - Accessibility messages to other apps go out on one serial queue, never
///   the main thread. Callers that must decide synchronously (the dictation
///   hotkey) wait a bounded time and get a partial snapshot if the queue is
///   slow. Reads of Megaphone's own windows run on the main thread: those
///   calls are handled in-process, on the calling thread, by AppKit.
/// - The process-wide messaging timeout is lowered once from the system's
///   ~6 s to 0.25 s, and each read gets a tighter budget clipped to the
///   capture's deadline (~150 ms). A hung app costs one short timeout, after
///   which the capture stops talking to it and returns what it has.
/// - The application element is cached per pid and warmed when an app is
///   activated, so the first message to an app (11–28 ms, sometimes more)
///   is paid before the hotkey, not during it.
///
/// Re-implements the bounded-snapshot approach of Hyprnote's
/// meeting-capture `AXSnapshotReader` (MIT); see THIRD_PARTY_NOTICES.md.
final class WindowContextProvider: @unchecked Sendable {
    static let shared = WindowContextProvider()

    typealias Fields = WindowContextFields

    /// Process-wide ceiling on any one Accessibility message.
    static let globalMessagingTimeout: Float = 0.25
    /// How much longer than a capture's deadline a synchronous caller waits
    /// for the queue before taking a partial snapshot.
    static let queueSlack: TimeInterval = 0.03

    /// A timed-out synchronous caller borrows title and URL from a capture
    /// of the same app at most this old.
    static let partialSnapshotBorrowAge: TimeInterval = 2
    /// Bound on cached application elements; the cache is cleared past it.
    static let applicationElementCacheLimit = 64

    private let queue = DispatchQueue(label: "com.kuberwastaken.megaphone.window-context", qos: .userInitiated)
    private let lock = NSLock()
    private var latest: WindowContextSnapshot?
    private var started = false
    /// Queue-confined.
    private var applicationElements: [pid_t: AXUIElement] = [:]

    private init() {}

    // MARK: Lifecycle

    /// Lowers the messaging timeout and starts warming apps as they are
    /// activated. Idempotent; call once at launch.
    func start() {
        lock.lock()
        let alreadyStarted = started
        started = true
        lock.unlock()
        guard !alreadyStarted else { return }

        queue.async {
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.globalMessagingTimeout)
        }
        // The singleton lives for the whole process, so the observers are
        // never removed.
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.warm(pid: app.processIdentifier)
        }
        center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            self?.queue.async { self?.applicationElements[pid] = nil }
        }
        if let frontmost = NSWorkspace.shared.frontmostApplication {
            warm(pid: frontmost.processIdentifier)
        }
    }

    // MARK: Snapshots

    /// The most recent completed capture, if younger than `maxAge`. Never
    /// blocks.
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

    /// A snapshot of the frontmost app, read on the provider's queue with
    /// the generous background budget, and read once more if the first try
    /// was incomplete.
    func capture(_ fields: Fields) async -> WindowContextSnapshot {
        let target = Target.frontmost()
        if target?.pid == getpid() {
            return await MainActor.run { self.read(target, fields: fields, policy: .background, onQueue: false) }
        }
        let first = await read(target, fields: fields, policy: .background)
        guard !first.complete else { return first }
        return await read(target, fields: fields, policy: .background)
    }

    private func read(_ target: Target?, fields: Fields, policy: CapturePolicy) async -> WindowContextSnapshot {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.read(target, fields: fields, policy: policy, onQueue: true))
            }
        }
    }

    /// A snapshot for callers that must decide now. The reads still run on
    /// the provider's queue; the caller waits at most the policy's deadline
    /// plus a little and otherwise gets the app's identity, plus the title
    /// and URL of a capture of the same app from the last two seconds, with
    /// `complete` and `selectionKnown` false.
    func captureWaiting(_ fields: Fields, policy: CapturePolicy = .synchronous) -> WindowContextSnapshot {
        let target = Target.frontmost()
        if target?.pid == getpid() {
            // Accessibility calls into our own process run on the calling
            // thread and touch AppKit, so they belong on the main thread.
            return Self.onMain { self.read(target, fields: fields, policy: policy, onQueue: false) }
        }
        let pending = enqueue { self.read(target, fields: fields, policy: policy, onQueue: true) }
        if let snapshot = pending.wait(timeout: policy.deadline + Self.queueSlack) {
            return snapshot
        }
        var partial = Self.identitySnapshot(for: target)
        partial.complete = false
        if let recent = latestSnapshot(forProcess: target?.pid, maxAge: Self.partialSnapshotBorrowAge) {
            partial.windowTitle = recent.windowTitle
            partial.documentURL = recent.documentURL
            partial.pageTitle = recent.pageTitle
        }
        return partial
    }

    /// Selects `text` only when it is still immediately before the caret in
    /// the focused editable element, so a follow-up edit never touches text
    /// the user has since changed. Runs on the provider's queue with
    /// generous timeouts (about a second each for the reads and the change):
    /// the user is already waiting, and a failed selection turns a
    /// replacement into an append. If the reads do not finish in time
    /// nothing is selected.
    func selectTextImmediatelyBeforeCaret(matching text: String) -> Bool {
        guard let target = Target.frontmost() else { return false }
        let gate = CommitGate()
        if target.pid == getpid() {
            return Self.onMain { self.performSelection(matching: text, in: target, gate: gate, onQueue: false) }
        }
        let pending = enqueue { self.performSelection(matching: text, in: target, gate: gate, onQueue: true) }
        let policy = SelectionChangePolicy.standard
        if let selected = pending.wait(timeout: policy.reads.deadline + Self.queueSlack) {
            return selected
        }
        if gate.cancel() {
            return false
        }
        // The change is already being sent; its own timeouts bound this.
        return pending.wait(timeout: policy.setTimeout + policy.confirmTimeout + Self.queueSlack) ?? false
    }

    /// Runs `work` on the provider's queue; the caller decides how long to
    /// wait for it.
    private func enqueue<Value>(_ work: @escaping @Sendable () -> Value) -> Pending<Value> {
        let pending = Pending<Value>()
        queue.async { pending.finish(work()) }
        return pending
    }

    // MARK: Queue work

    private func warm(pid: pid_t) {
        // Our own windows answer in-process on the calling thread; there is
        // no connection to prepay, and AppKit must not run on this queue.
        guard pid != getpid() else { return }
        queue.async {
            guard AXIsProcessTrusted() else { return }
            let app = self.applicationElement(for: pid)
            _ = LiveAccessibility().read(kAXFocusedWindowAttribute, of: app, timeout: 0.1)
        }
    }

    /// The cache is confined to the queue; off it (our own app, on the main
    /// thread) a fresh element is created.
    private func applicationElement(for pid: pid_t, onQueue: Bool = true) -> AXUIElement {
        guard onQueue else { return AXUIElementCreateApplication(pid) }
        if let cached = applicationElements[pid] { return cached }
        if applicationElements.count >= Self.applicationElementCacheLimit { applicationElements.removeAll() }
        let element = AXUIElementCreateApplication(pid)
        applicationElements[pid] = element
        return element
    }

    private func read(_ target: Target?, fields: Fields, policy: CapturePolicy, onQueue: Bool) -> WindowContextSnapshot {
        var snapshot = Self.identitySnapshot(for: target)
        guard let target else {
            snapshot.selectionKnown = true
            return snapshot
        }
        let isBrowser = KnownApps.isBrowser(target.bundleIdentifier)
        let isTerminal = KnownApps.isTerminal(target.bundleIdentifier)

        if AXIsProcessTrusted() {
            let app = applicationElement(for: target.pid, onQueue: onQueue)
            let result = AccessibilityCapture(backend: LiveAccessibility())
                .capture(app: app, fields: fields, isBrowser: isBrowser, policy: policy)
            snapshot.windowTitle = result.windowTitle
            snapshot.documentURL = result.documentURL
            snapshot.selectedText = result.selectedText
            snapshot.textBeforeCaret = result.textBeforeCaret
            snapshot.selectionKnown = result.selectionKnown
            snapshot.complete = result.complete
        } else {
            snapshot.complete = false
        }

        if isBrowser, let title = snapshot.windowTitle {
            let page = BrowserTitle.clean(title, ownerBundleID: target.bundleIdentifier)
            snapshot.pageTitle = page.isEmpty ? nil : page
        }
        if fields.contains(.terminal), isTerminal {
            snapshot.terminal = TerminalProcessReader.hint(forTerminalPID: target.pid, windowTitle: snapshot.windowTitle)
        }

        lock.lock()
        latest = snapshot
        lock.unlock()
        return snapshot
    }

    private func performSelection(matching text: String, in target: Target, gate: CommitGate, onQueue: Bool) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = applicationElement(for: target.pid, onQueue: onQueue)
        return AccessibilityCapture(backend: LiveAccessibility())
            .selectTextBeforeCaret(app: app, matching: text, gate: gate, policy: .standard)
    }

    // MARK: Helpers

    /// Runs `work` on the main thread, waiting for it. Only for reads of our
    /// own windows, which never wait on the provider's queue.
    private static func onMain<Value>(_ work: () -> Value) -> Value {
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync(execute: work)
    }

    private static func identitySnapshot(for target: Target?) -> WindowContextSnapshot {
        WindowContextSnapshot(
            capturedAt: Date(),
            complete: true,
            appName: target?.name,
            bundleIdentifier: target?.bundleIdentifier,
            processIdentifier: target?.pid
        )
    }

    /// The frontmost app, read on the calling thread: NSWorkspace updates
    /// it through the main run loop, which the provider's queue must not
    /// depend on.
    private struct Target: Sendable {
        let pid: pid_t
        let name: String?
        let bundleIdentifier: String?

        static func frontmost() -> Target? {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return Target(pid: app.processIdentifier, name: app.localizedName, bundleIdentifier: app.bundleIdentifier)
        }
    }
}

/// `AccessibilityBackend` over the real Accessibility API.
struct LiveAccessibility: AccessibilityBackend {
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func read(_ attribute: String, of element: AXUIElement, timeout: Float) -> AXReadOutcome<AXUIElement> {
        AXUIElementSetMessagingTimeout(element, timeout)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute as CFString, &value) {
        case .success:
            return .value(Self.convert(value))
        case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported:
            return .absent
        case .apiDisabled, .notImplemented:
            return .disabled
        default:
            return .failed
        }
    }

    func setSelectedRange(location: Int, length: Int, of element: AXUIElement, timeout: Float) -> AXWriteOutcome {
        var range = CFRange(location: location, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return .failed }
        AXUIElementSetMessagingTimeout(element, timeout)
        switch AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) {
        case .success: return .success
        case .apiDisabled, .notImplemented: return .disabled
        default: return .failed
        }
    }

    func isSame(_ lhs: AXUIElement, _ rhs: AXUIElement) -> Bool { CFEqual(lhs, rhs) }

    private static func convert(_ value: CFTypeRef?) -> AXAttributeValue<AXUIElement> {
        guard let value else { return .other }
        let type = CFGetTypeID(value)
        if type == AXUIElementGetTypeID() {
            return .element(unsafeBitCast(value, to: AXUIElement.self))
        }
        if type == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cfRange, &range) {
                return .range(location: range.location, length: range.length)
            }
            return .other
        }
        if type == CFURLGetTypeID() {
            return BrowserURL.string(fromAccessibilityValue: value).map { .url($0) } ?? .other
        }
        if let string = value as? String { return .string(string) }
        if let array = value as? [AnyObject] {
            return .elements(array.compactMap {
                CFGetTypeID($0) == AXUIElementGetTypeID() ? unsafeBitCast($0, to: AXUIElement.self) : nil
            })
        }
        return .other
    }
}
