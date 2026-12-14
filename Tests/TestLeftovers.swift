import Foundation

/// Tests use throwaway settings suites with a fresh name each run. The
/// preferences daemon writes a small file for every one of them in
/// `~/Library/Preferences`, some time after the test has finished with it,
/// so the tests cannot remove their own. Each run clears what earlier runs
/// left instead.
enum TestLeftovers {
    private static let suitePattern =
        #"^(DictionaryStoreTests\.|ContextPackTests\.|megaphone\.tests\.[a-z]+\.|streaming-smart-cleanup-tests-)[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}\.plist$"#

    /// Whether `fileName` is a settings file one of these tests created.
    static func isTestSuiteFile(_ fileName: String) -> Bool {
        fileName.range(of: suitePattern, options: .regularExpression) != nil
    }

    /// Removes such files once they are older than `minimumAge`, which
    /// leaves alone a test run that is going on at the same time.
    static func sweep(minimumAge: TimeInterval = 300, now: Date = Date()) {
        let directory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Preferences")
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files where isTestSuiteFile(file.lastPathComponent) {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, now.timeIntervalSince(modified) > minimumAge else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func runTests() {
        precondition(isTestSuiteFile("DictionaryStoreTests.79D961FD-0863-4357-8F7A-528DD89947C1.plist"))
        precondition(isTestSuiteFile("megaphone.tests.streaming.425CE286-9E77-4F00-B64A-4FCA4C90A13C.plist"))
        precondition(isTestSuiteFile("streaming-smart-cleanup-tests-425CE286-9E77-4F00-B64A-4FCA4C90A13C.plist"))
        // Nothing but these tests' own files: not the app's settings, not
        // another app's, not a name that merely starts the same way.
        precondition(!isTestSuiteFile("com.kuberwastaken.megaphone.plist"))
        precondition(!isTestSuiteFile("studio.kuber.megaphone.dev.plist"))
        precondition(!isTestSuiteFile("DictionaryStoreTests.plist"))
        precondition(!isTestSuiteFile("DictionaryStoreTests.backup.plist"))
        precondition(!isTestSuiteFile("com.example.app.79D961FD-0863-4357-8F7A-528DD89947C1.plist"))
    }
}
