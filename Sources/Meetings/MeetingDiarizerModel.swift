import Foundation
import os

private let diarizerModelLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "DiarizerModel")

/// Downloads and tracks the optional on-device speaker-detection models.
///
/// Speaker detection is off by default and not bundled, so the base app stays
/// small; people who want it opt in and this fetches the two pyannote CoreML
/// models (segmentation + WeSpeaker embedding, ~14 MB combined, MIT/Apache-2.0)
/// into Application Support. Everything runs locally once downloaded — the
/// models are only fetched, never any audio sent. Mirrors the speech-model
/// manager's download UX (status + progress + a button).
@MainActor
final class MeetingDiarizerModel: ObservableObject {
    static let shared = MeetingDiarizerModel()

    enum Status: Equatable {
        case notDownloaded
        case downloading(Double)   // 0...1
        case installed
        case failed(String)
    }

    @Published private(set) var status: Status

    /// One CoreML model bundle to fetch, as the files inside its `.mlmodelc`.
    struct Bundle {
        let name: String            // e.g. "pyannote_segmentation.mlmodelc"
        let files: [String]         // paths inside the bundle
    }

    /// HF repo pinned to an immutable revision (FluidAudio's `.diarizer` rev),
    /// so the model never shifts under us.
    nonisolated static let repo = "FluidInference/speaker-diarization-coreml"
    nonisolated static let revision = "df2625ac79a7ac6b65ad868fee6d80f320da4232"

    nonisolated static let bundles: [Bundle] = [
        Bundle(name: "pyannote_segmentation.mlmodelc", files: [
            "analytics/coremldata.bin", "coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin",
        ]),
        Bundle(name: "wespeaker_v2.mlmodelc", files: [
            "analytics/coremldata.bin", "coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin",
        ]),
    ]

    /// Where the models live once installed.
    nonisolated static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Megaphone/DiarizerModels", isDirectory: true)
    }

    /// Full HF download URL for one file inside a bundle.
    nonisolated static func downloadURL(bundle: String, file: String) -> URL {
        URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(bundle)/\(file)")!
    }

    /// The local `.mlmodelc` URLs the engine loads, in (segmentation, embedding)
    /// order, or nil when not fully installed.
    nonisolated static var installedModelURLs: (segmentation: URL, embedding: URL)? {
        guard isInstalled else { return nil }
        return (directory.appendingPathComponent(bundles[0].name),
                directory.appendingPathComponent(bundles[1].name))
    }

    /// True when every file of every bundle is present on disk.
    nonisolated static var isInstalled: Bool {
        bundles.allSatisfy { bundle in
            bundle.files.allSatisfy { file in
                FileManager.default.fileExists(atPath:
                    directory.appendingPathComponent(bundle.name).appendingPathComponent(file).path)
            }
        }
    }

    init() {
        status = Self.isInstalled ? .installed : .notDownloaded
    }

    /// Downloads all model files into Application Support, reporting progress.
    /// Writes into a temporary directory first and moves it into place only on
    /// success, so a cancelled or failed download never leaves a half model the
    /// engine would try to load.
    func download() {
        switch status {
        case .installed, .downloading: return
        case .notDownloaded, .failed: Task { await performDownload() }
        }
    }

    /// Identifies the app honestly, the same way the update check does.
    private static var userAgent: String {
        let version = Foundation.Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return "Megaphone/" + (version ?? "unknown")
    }

    private func performDownload() async {
        status = .downloading(0)
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("diarizer-\(UUID().uuidString)", isDirectory: true)
        let allFiles = Self.bundles.flatMap { bundle in bundle.files.map { (bundle.name, $0) } }
        var done = 0
        do {
            for (bundleName, file) in allFiles {
                let url = Self.downloadURL(bundle: bundleName, file: file)
                var request = URLRequest(url: url)
                request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                let (temp, response) = try await URLSession.shared.download(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw Failure.badStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
                }
                let destination = staging.appendingPathComponent(bundleName).appendingPathComponent(file)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: temp, to: destination)
                done += 1
                status = .downloading(Double(done) / Double(allFiles.count))
            }
            // Move the staged models into place atomically per bundle.
            try fm.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            for bundle in Self.bundles {
                let target = Self.directory.appendingPathComponent(bundle.name)
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.moveItem(at: staging.appendingPathComponent(bundle.name), to: target)
            }
            try? fm.removeItem(at: staging)
            status = .installed
            os_log(.info, log: diarizerModelLog, "speaker-detection models installed")
        } catch {
            try? fm.removeItem(at: staging)
            os_log(.error, log: diarizerModelLog, "diarizer model download failed: %{public}@", error.localizedDescription)
            status = .failed(error.localizedDescription)
        }
    }

    /// Removes the downloaded models.
    func remove() {
        try? FileManager.default.removeItem(at: Self.directory)
        status = .notDownloaded
    }

    enum Failure: LocalizedError {
        case badStatus(Int)
        var errorDescription: String? {
            switch self {
            case .badStatus(let code): return "Download failed (HTTP \(code))."
            }
        }
    }
}
