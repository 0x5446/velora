import AppKit
import ApplicationServices
import AVFoundation
import Foundation
import UniformTypeIdentifiers
import Velora
import VeloraQwenASR

/// Pure-local, zero-telemetry diagnostic bundle exporter.
///
/// Packages a human-readable, PII-redacted `.zip` archive onto the location chosen
/// by the user via `NSSavePanel` and reveals it in Finder so the user can inspect
/// every byte before deciding whether to attach it to a GitHub issue.
/// Contains ZERO networking code, ZERO upload endpoints, and ZERO crash SDKs.
@MainActor
enum MacDiagnosticsExporter {
    enum ExportError: LocalizedError {
        case zipFailed(String)

        var errorDescription: String? {
            switch self {
            case .zipFailed(let detail):
                return detail.isEmpty ? "Failed to create diagnostic archive." : detail
            }
        }
    }

    struct ExportResult: Sendable {
        var destinationURL: URL
        var includedLog: Bool
        var crashReportCount: Int
    }

    nonisolated static let maxCrashReports = 3
    private nonisolated static let maxCrashBytesPerFile = 1_048_576

    /// Presents a native macOS save panel and writes a redacted `.zip` diagnostic bundle.
    /// Returns `nil` if the user cancels the save dialog.
    static func exportWithSavePanel() async throws -> ExportResult? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let defaultName = "Velora-Diagnostics-\(stamp).zip"

        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultName
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.title = MacL10n.tr("diagnostics.export_panel_title")
        panel.message = MacL10n.tr("diagnostics.export_panel_message")

        guard await panel.begin() == .OK, let destURL = panel.url else {
            return nil
        }

        let summary = buildSystemSummary()
        let logURL = MacLearningDebugLog.logFileURL
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path

        let result = try await Task.detached(priority: .userInitiated) {
            try createRedactedZipArchive(
                destinationURL: destURL,
                summaryText: summary,
                debugLogURL: logURL,
                homePath: homePath,
                bundleFolderName: "Velora-Diagnostics-\(stamp)"
            )
        }.value

        NSWorkspace.shared.activateFileViewerSelecting([result.destinationURL])
        return result
    }

    /// Builds a pre-filled GitHub New Issue URL with minimal non-PII environment context.
    static func githubIssueURL() -> URL {
        let version = appVersionString()
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let ramGB = max(1, Int((Double(ProcessInfo.processInfo.physicalMemory) / Double(1 << 30)).rounded()))
        let arch = machineArchitecture()
        let polish = MacSpeculativePolishSettings.modelProfile.rawValue
        let asr = MacSpeculativePolishSettings.asrArchitectureMode.rawValue

        let body = """
        ### Environment
        - **Velora**: \(version)
        - **macOS**: \(osVersion)
        - **Hardware**: \(arch), \(ramGB) GB RAM
        - **Active Pipeline**: Polish=\(polish), ASR=\(asr)

        ### What happened?
        <!-- Describe the issue and steps to reproduce. You may drag & drop your exported Velora-Diagnostics-*.zip after inspecting it. -->
        """

        var comps = URLComponents(string: "https://github.com/0x5446/velora/issues/new")!
        comps.queryItems = [
            URLQueryItem(name: "body", value: body),
        ]
        return comps.url ?? URL(string: "https://github.com/0x5446/velora/issues/new")!
    }

    // MARK: - Summary & Archive Construction

    static func buildSystemSummary() -> String {
        let manager = MacModelDownloadManager.shared
        let now = ISO8601DateFormatter().string(from: Date())
        let version = appVersionString()
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let ramGB = max(1, Int((Double(ProcessInfo.processInfo.physicalMemory) / Double(1 << 30)).rounded()))
        let cores = ProcessInfo.processInfo.processorCount
        let arch = machineArchitecture()
        let axTrusted = AXIsProcessTrusted()
        let micStatus = microphoneStatusString()
        let polishProfile = MacSpeculativePolishSettings.modelProfile.rawValue
        let asrMode = MacSpeculativePolishSettings.asrArchitectureMode.rawValue
        let langPreset = MacLanguagePresetSettings.current.rawValue
        let mirror = manager.mirror.rawValue
        let idlePolicy = MacSpeculativePolishSettings.idleUnloadPolicy.rawValue
        let loggingOn = MacLearningDebugLog.isRecordingEnabled
        let engines = MacSpeculativeEngines.shared

        var lines: [String] = [
            "# Velora Local Diagnostic Summary",
            "# Privacy Notice: Contains NO speech audio, NO transcripts, NO clipboard text, and NO screen content.",
            "# Inspect this archive freely before sharing.",
            "",
            "generated_at: \(now)",
            "velora_version: \(version)",
            "macos: \(osVersion)",
            "architecture: \(arch)",
            "physical_memory_gb: \(ramGB)",
            "cpu_cores: \(cores)",
            "",
            "[permissions]",
            "accessibility_trusted: \(axTrusted)",
            "microphone_authorization: \(micStatus)",
            "",
            "[pipeline]",
            "polish_profile: \(polishProfile)",
            "loaded_polisher: \(engines.loadedModelName ?? "none")",
            "asr_mode: \(asrMode)",
            "qwen_asr_ready: \(engines.isQwenASRReady)",
            "qwen_asr_resolved: \(Qwen3ASRTranscriber.Configuration.resolvedDefault()?.shortDisplayName ?? "none")",
            "language_preset: \(langPreset)",
            "download_mirror: \(mirror)",
            "idle_unload_minutes: \(idlePolicy)",
            "local_diagnostic_logging: \(loggingOn)",
            "",
            "[models]",
        ]

        for descriptor in VeloraModelCatalog.allModels {
            let state = manager.state(for: descriptor.id)
            let statusDesc: String
            switch state {
            case .notInstalled:
                statusDesc = "not_installed"
            case .installedManaged(let bytes):
                statusDesc = "installed_managed (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))"
            case .installedExternal(let path):
                statusDesc = "installed_external (\(VeloraDiagnosticRedactor.redactHomePaths(path)))"
            case .queued:
                statusDesc = "queued"
            case .preparing(let detail):
                statusDesc = "preparing (\(detail))"
            case .downloading(let frac, _, _, _, _):
                statusDesc = "downloading (\(Int((frac * 100).rounded()))%)"
            case .verifying(let detail):
                statusDesc = "verifying (\(detail))"
            case .failed(let msg):
                statusDesc = "failed (\(VeloraDiagnosticRedactor.redactHomePaths(msg)))"
            }
            lines.append("\(descriptor.id.rawValue): \(statusDesc)")
        }

        let raw = lines.joined(separator: "\n") + "\n"
        return VeloraDiagnosticRedactor.redactHomePaths(raw)
    }

    private nonisolated static func createRedactedZipArchive(
        destinationURL: URL,
        summaryText: String,
        debugLogURL: URL,
        homePath: String,
        bundleFolderName: String
    ) throws -> ExportResult {
        let fm = FileManager.default
        let stagingParent = fm.temporaryDirectory
            .appendingPathComponent("velora-diag-\(UUID().uuidString)", isDirectory: true)
        let bundleDir = stagingParent.appendingPathComponent(bundleFolderName, isDirectory: true)
        defer { try? fm.removeItem(at: stagingParent) }

        try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)

        // 1. Redacted system summary
        try Data(summaryText.utf8).write(to: bundleDir.appendingPathComponent("system-summary.txt"))

        // 2. Redacted local diagnostic log (if present)
        var includedLog = false
        if fm.fileExists(atPath: debugLogURL.path),
           let rawLog = try? String(contentsOf: debugLogURL, encoding: .utf8),
           !rawLog.isEmpty {
            let cleanLog = VeloraDiagnosticRedactor.redactHomePaths(rawLog, homePath: homePath)
            try Data(cleanLog.utf8).write(to: bundleDir.appendingPathComponent("velora-debug.log"))
            includedLog = true
        }

        // 3. Up to 3 most recent macOS native crash reports for Velora (redacted, deduplicated)
        let crashFiles = findRecentVeloraCrashReports(homePath: homePath, limit: maxCrashReports)
        var copiedCrashes = 0
        var seenCrashNames = Set<String>()
        let crashesDir = bundleDir.appendingPathComponent("crashes", isDirectory: true)
        for crashURL in crashFiles {
            let fileName = crashURL.lastPathComponent
            guard seenCrashNames.insert(fileName).inserted else { continue }
            guard let data = try? Data(contentsOf: crashURL),
                  !data.isEmpty,
                  data.count <= maxCrashBytesPerFile,
                  let text = String(data: data, encoding: .utf8) else {
                continue
            }
            if copiedCrashes == 0 {
                try fm.createDirectory(at: crashesDir, withIntermediateDirectories: true)
            }
            let redacted = VeloraDiagnosticRedactor.redactHomePaths(text, homePath: homePath)
            let outFile = crashesDir.appendingPathComponent(fileName)
            try Data(redacted.utf8).write(to: outFile)
            copiedCrashes += 1
        }

        // 4. Zip via macOS built-in `/usr/bin/ditto` (zero external dependencies)
        let tmpZip = stagingParent.appendingPathComponent("archive.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", bundleDir.path, tmpZip.path]
        process.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ExportError.zipFailed(errText)
        }

        // Atomic write works safely across local volumes, iCloud Drive, and external disks.
        let zipData = try Data(contentsOf: tmpZip)
        try zipData.write(to: destinationURL, options: .atomic)

        return ExportResult(
            destinationURL: destinationURL,
            includedLog: includedLog,
            crashReportCount: copiedCrashes
        )
    }

    private nonisolated static func findRecentVeloraCrashReports(homePath: String, limit: Int) -> [URL] {
        let fm = FileManager.default
        let dirs = [
            URL(fileURLWithPath: homePath).appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
            URL(fileURLWithPath: "/Library/Logs/DiagnosticReports", isDirectory: true),
        ]
        var candidates: [(url: URL, modified: Date)] = []
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for item in items {
                let name = item.lastPathComponent
                let lower = name.lowercased()
                guard lower.hasPrefix("velora"),
                      lower.hasSuffix(".ips") || lower.hasSuffix(".crash") else {
                    continue
                }
                let values = try? item.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
                candidates.append((item, values?.contentModificationDate ?? .distantPast))
            }
        }
        return candidates
            .sorted { $0.modified > $1.modified }
            .prefix(limit)
            .map(\.url)
    }

    private static func appVersionString() -> String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    private static func machineArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private static func microphoneStatusString() -> String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not_determined"
        @unknown default: return "unknown"
        }
    }
}
