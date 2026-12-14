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
///   ~6 s to 0.25 s, and each read gets a budget clipped to the capture's
///   deadline (`CapturePolicy`). A hung app costs one timeout, after which
///   the capture stops talking to it and returns what it has.
/// - The application element is cached per pid and warmed when an app is
///   activated, so the first message to an app (11–28 ms, sometimes more)
///   is paid before the hotkey, not during it.
///
/// The queueing, waiting and retry logic is `WindowContextEngine`, the
/// read logic `AccessibilityCapture`; both are unit-tested with a fake
/// backend. Re-implements the bounded-snapshot approach of Hyprnote's
/// meeting-capture `AXSnapshotReader` (MIT); see THIRD_PARTY_NOTICES.md.
final class WindowContextProvider: @unchecked Sendable {
    static let shared = WindowContextProvider()

    typealias Fields = WindowContextFields

    /// Process-wide ceiling on any one Accessibility message.
    static let globalMessagingTimeout: Float = 0.25

    private let engine = WindowContextEngine(
        backend: LiveAccessibility(),
        queue: DispatchQueue(label: "com.kuberwastaken.megaphone.window-context", qos: .userInitiated),
        isTrusted: { AXIsProcessTrusted() },
        makeElement: { AXUIElementCreateApplication($0) },
        terminalHint: { TerminalProcessReader.hint(forTerminalPID: $0, windowTitle: $1) }
    )
    private let lock = NSLock()
    private var started = false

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

        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.globalMessagingTimeout)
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
            self?.engine.forget(pid: app.processIdentifier)
        }
        if let frontmost = NSWorkspace.shared.frontmostApplication {
            warm(pid: frontmost.processIdentifier)
        }
    }

    // MARK: Snapshots

    func latestSnapshot(maxAge: TimeInterval) -> WindowContextSnapshot? {
        engine.latestSnapshot(maxAge: maxAge)
    }

    func latestSnapshot(forProcess pid: pid_t?, maxAge: TimeInterval) -> WindowContextSnapshot? {
        engine.latestSnapshot(forProcess: pid, maxAge: maxAge)
    }

    /// A snapshot of the frontmost app, read on the provider's queue with
    /// the generous background budget, read once more if the first try was
    /// incomplete, keeping what the first try got.
    func capture(_ fields: Fields) async -> WindowContextSnapshot {
        let target = Self.frontmost()
        if target?.pid == getpid() {
            return await MainActor.run { self.engine.read(target, fields: fields, policy: .background, onQueue: false) }
        }
        return await engine.capture(target, fields: fields)
    }

    /// A snapshot for callers that must decide now. The reads still run on
    /// the provider's queue; the caller waits at most the policy's deadline
    /// plus a little and otherwise gets a partial snapshot with `complete`
    /// and `selectionKnown` false.
    func captureWaiting(_ fields: Fields, policy: CapturePolicy = .synchronous) -> WindowContextSnapshot {
        let target = Self.frontmost()
        if target?.pid == getpid() {
            // Accessibility calls into our own process run on the calling
            // thread and touch AppKit, so they belong on the main thread.
            return Self.onMain { self.engine.read(target, fields: fields, policy: policy, onQueue: false) }
        }
        return engine.captureWaiting(target, fields: fields, policy: policy)
    }

    /// Selects `text` only when it is still immediately before the caret in
    /// the focused editable element, so a follow-up edit never touches text
    /// the user has since changed. Generous timeouts (about a second each
    /// for the reads and the change): the user is already waiting, and a
    /// failed selection turns a replacement into an append.
    func selectTextImmediatelyBeforeCaret(matching text: String) -> Bool {
        guard let target = Self.frontmost() else { return false }
        if target.pid == getpid() {
            return Self.onMain { self.engine.select(target, matching: text, gate: CommitGate(), onQueue: false) }
        }
        return engine.selectTextBeforeCaret(target, matching: text)
    }

    private func warm(pid: pid_t) {
        // Our own windows answer in-process on the calling thread; there is
        // no connection to prepay, and AppKit must not run on that queue.
        guard pid != getpid() else { return }
        engine.warm(pid: pid)
    }

    // MARK: Helpers

    /// Runs `work` on the main thread, waiting for it. Only for reads of our
    /// own windows, which never wait on the provider's queue.
    private static func onMain<Value>(_ work: () -> Value) -> Value {
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync(execute: work)
    }

    /// The frontmost app, read on the calling thread: NSWorkspace updates
    /// it through the main run loop, which the provider's queue must not
    /// depend on.
    private static func frontmost() -> CaptureTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return CaptureTarget(pid: app.processIdentifier, name: app.localizedName, bundleIdentifier: app.bundleIdentifier)
    }
}

/// `AccessibilityBackend` over the real Accessibility API.
struct LiveAccessibility: AccessibilityBackend {
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func read(_ attribute: String, of element: AXUIElement, timeout: Float) -> AXReadOutcome<AXUIElement> {
        AXUIElementSetMessagingTimeout(element, timeout)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error != .success else { return .value(Self.convert(value)) }
        switch AXErrorMapping.readOutcomeKind(error) {
        case .absent: return .absent
        case .failed: return .failed
        case .disabled: return .disabled
        }
    }

    func setSelectedRange(location: Int, length: Int, of element: AXUIElement, timeout: Float) -> AXWriteOutcome {
        var range = CFRange(location: location, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return .failed }
        AXUIElementSetMessagingTimeout(element, timeout)
        return AXErrorMapping.writeOutcome(AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value))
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
