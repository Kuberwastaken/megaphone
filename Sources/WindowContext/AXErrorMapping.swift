import ApplicationServices

/// How Accessibility error codes map onto the capture's outcomes. Kept
/// apart from the live calls so the mapping can be tested.
enum AXErrorMapping {
    enum ReadKind: Equatable {
        /// No value or unsupported attribute: an answer.
        case absent
        /// Timed out or failed; the reader decides which from elapsed time.
        case failed
        /// Accessibility is off for us or not implemented by the app.
        case disabled
    }

    static func readOutcomeKind(_ error: AXError) -> ReadKind {
        switch error {
        case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported:
            return .absent
        case .apiDisabled, .notImplemented:
            return .disabled
        default:
            return .failed
        }
    }

    static func writeOutcome(_ error: AXError) -> AXWriteOutcome {
        switch error {
        case .success: return .success
        case .apiDisabled, .notImplemented: return .disabled
        default: return .failed
        }
    }
}
