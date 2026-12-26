import CryptoKit
import Foundation
import SwiftUI
import Velora
import VeloraQwenASR
import VeloraXASR

// MARK: - Mirror Settings

enum MacModelMirrorSettings {
    nonisolated static var current: VeloraModelMirror {
        get {
            guard let raw = UserDefaults.standard.string(forKey: VeloraModelMirror.defaultsKey),
                  let parsed = VeloraModelMirror(rawValue: raw) else {
                return .huggingFace
            }
            return parsed
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: VeloraModelMirror.defaultsKey)
        }
    }
}

// MARK: - Download State & Manager

enum MacModelInstallState: Equatable {
    case notInstalled
    /// Installed inside the app-managed `~/Library/Application Support/Velora/Models/`.
    case installedManaged(sizeBytes: Int64)
    /// Detected in a custom/developer directory (`VELORA_MODELS_DIR` or `~/workspace/velora/Models`).
    case installedExternal(path: String)
    case queued
    case downloading(fraction: Double, bytesCompleted: Int64, bytesTotal: Int64, fileLabel: String)
    case verifying(detail: String)
    case failed(message: String)

    var isInstalled: Bool {
        switch self {
        case .installedManaged, .installedExternal: return true
        default: return false
        }
    }

    var isBusy: Bool {
        switch self {
        case .queued, .downloading, .verifying: return true
        default: return false
        }
    }
}

/// Resumable, SHA-256 verified, progressive on-device model downloader.
///
/// Installs models atomically into `~/Library/Application Support/Velora/Models/`
/// with zero Python or terminal dependencies and immediately prewarms the loaded
/// engines once a model finishes installing.
@MainActor
final class MacModelDownloadManager: ObservableObject {
    static let shared = MacModelDownloadManager()

    @Published private(set) var states: [VeloraModelID: MacModelInstallState] = [:]
    @Published var mirror: VeloraModelMirror = MacModelMirrorSettings.current {
        didSet {
            MacModelMirrorSettings.current = mirror
        }
    }
    @Published private(set) var isRunningRecommendedBundle = false

    private var activeTasks: [VeloraModelID: Task<Void, Never>] = [:]
    private var activeDelegates: [VeloraModelID: SingleFileDownloadController] = [:]
    private var pendingBundleQueue: [VeloraModelID] = []
    private var bundleTask: Task<Void, Never>?

    private init() {
        refreshInstallationStatus()
    }

    var hasAnyASRInstalled: Bool {
        state(for: .xasrStreaming).isInstalled
            || state(for: .qwen3ASR06B).isInstalled
            || state(for: .qwen3ASR17B).isInstalled
    }

    var hasAnyPolisherInstalled: Bool {
        state(for: .polish4B).isInstalled
            || state(for: .polish17B).isInstalled
            || SpeculativePolishAssets.resolvedModelDirectory() != nil
    }

    var isCorePipelineReady: Bool {
        MacSpeculativeEngines.assetsAvailable
    }

    func state(for id: VeloraModelID) -> MacModelInstallState {
        states[id] ?? .notInstalled
    }

    func refreshInstallationStatus() {
        let managedRoot = VeloraModelPaths.applicationSupportModelsDirectory().standardizedFileURL.path
        for descriptor in VeloraModelCatalog.allModels {
            if let existing = states[descriptor.id], existing.isBusy {
                continue
            }
            if let resolved = Self.resolveInstalledDirectory(for: descriptor.id) {
                let stdPath = resolved.standardizedFileURL.path
                if stdPath.hasPrefix(managedRoot + "/") || stdPath == managedRoot {
                    let bytes = Self.directorySizeBytes(resolved)
                    states[descriptor.id] = .installedManaged(sizeBytes: bytes)
                } else {
                    states[descriptor.id] = .installedExternal(path: stdPath)
                }
            } else if case .failed = states[descriptor.id] {
                // Keep visible error message until user retries or dismisses.
                continue
            } else {
                states[descriptor.id] = .notInstalled
            }
        }
    }

    /// Progressive 2-step setup: installs fast streaming X-ASR (~134 MB) first so
    /// the user can speak within ~30s, then installs the RAM-recommended polisher
    /// and optional Qwen3-ASR in sequence. Every active step runs through
    /// `startDownloadTask(for:mirror:)` so `activeTasks` is the single source of truth.
    func downloadRecommendedBundle() {
        guard !isRunningRecommendedBundle else { return }
        let rec = VeloraHardwareRecommendation.recommend(languagePreset: MacLanguagePresetSettings.current)
        let bundle = VeloraModelCatalog.recommendedBundle(for: rec)
        let missing = bundle.filter { !state(for: $0).isInstalled && activeTasks[$0] == nil }
        guard !missing.isEmpty else {
            refreshInstallationStatus()
            return
        }

        isRunningRecommendedBundle = true
        pendingBundleQueue = missing
        for id in missing {
            states[id] = .queued
        }
        let chosenMirror = mirror
        bundleTask?.cancel()
        bundleTask = Task { @MainActor [weak self] in
            defer {
                if let self {
                    let remaining = self.pendingBundleQueue
                    self.pendingBundleQueue.removeAll()
                    for id in remaining where self.states[id] == .queued && self.activeTasks[id] == nil {
                        self.states[id] = .notInstalled
                    }
                    self.isRunningRecommendedBundle = false
                    self.bundleTask = nil
                    self.refreshInstallationStatus()
                }
            }
            while let self, !Task.isCancelled, !self.pendingBundleQueue.isEmpty {
                let id = self.pendingBundleQueue.removeFirst()
                if self.state(for: id).isInstalled { continue }
                let task = self.startDownloadTask(for: id, mirror: chosenMirror)
                await task.value
            }
        }
    }

    func startDownload(for id: VeloraModelID) {
        pendingBundleQueue.removeAll { $0 == id }
        _ = startDownloadTask(for: id, mirror: mirror)
    }

    @discardableResult
    private func startDownloadTask(for id: VeloraModelID, mirror: VeloraModelMirror) -> Task<Void, Never> {
        if let existing = activeTasks[id] {
            return existing
        }
        states[id] = .queued
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performDownload(id: id, mirror: mirror)
        }
        activeTasks[id] = task
        return task
    }

    func cancelDownload(for id: VeloraModelID) {
        pendingBundleQueue.removeAll { $0 == id }
        activeDelegates[id]?.cancelSavingResumeData()
        activeTasks[id]?.cancel()
        activeTasks[id] = nil
        activeDelegates[id] = nil
        if states[id]?.isBusy == true {
            states[id] = .notInstalled
        }
        refreshInstallationStatus()
    }

    func cancelAllDownloads() {
        pendingBundleQueue.removeAll()
        bundleTask?.cancel()
        bundleTask = nil
        isRunningRecommendedBundle = false
        for id in Array(activeDelegates.keys) {
            activeDelegates[id]?.cancelSavingResumeData()
        }
        for id in Array(activeTasks.keys) {
            activeTasks[id]?.cancel()
        }
        activeDelegates.removeAll()
        activeTasks.removeAll()
        for descriptor in VeloraModelCatalog.allModels where states[descriptor.id]?.isBusy == true {
            states[descriptor.id] = .notInstalled
        }
        refreshInstallationStatus()
    }

    /// Deletes a model installed inside the app-managed `Application Support/Velora/Models/` folder.
    func deleteManagedModel(_ id: VeloraModelID) {
        guard activeTasks[id] == nil, !state(for: id).isBusy else { return }
        let descriptor = VeloraModelCatalog.descriptor(for: id)
        let managedDir = VeloraModelPaths.applicationSupportModelsDirectory()
            .appendingPathComponent(descriptor.directoryName, isDirectory: true)
        let stagingDir = VeloraModelPaths.stagingDirectory()
            .appendingPathComponent(descriptor.directoryName, isDirectory: true)
        try? FileManager.default.removeItem(at: managedDir)
        try? FileManager.default.removeItem(at: stagingDir)
        states[id] = .notInstalled
        refreshInstallationStatus()
        switch id {
        case .polish4B, .polish17B:
            MacSpeculativeEngines.shared.reloadForCurrentProfile()
        case .qwen3ASR06B, .qwen3ASR17B:
            MacSpeculativeEngines.shared.reloadASRArchitectureMode()
        case .xasrStreaming:
            break
        }
    }

    func clearError(for id: VeloraModelID) {
        if case .failed = states[id] {
            states[id] = .notInstalled
            refreshInstallationStatus()
        }
    }

    // MARK: - Core Download Execution

    private func performDownload(id: VeloraModelID, mirror: VeloraModelMirror) async {
        let descriptor = VeloraModelCatalog.descriptor(for: id)
        defer {
            activeTasks[id] = nil
            activeDelegates[id] = nil
        }

        do {
            let modelsRoot = VeloraModelPaths.applicationSupportModelsDirectory()
            let stagingRoot = VeloraModelPaths.stagingDirectory()
            try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

            let destDir = modelsRoot.appendingPathComponent(descriptor.directoryName, isDirectory: true)
            let stagingDir = stagingRoot.appendingPathComponent(descriptor.directoryName, isDirectory: true)
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            let existingStagedBytes = Self.directorySizeBytes(stagingDir)
            let initialNeed = max(256_000_000, descriptor.requiredDiskSpaceBytes - existingStagedBytes)
            try Self.ensureSufficientDiskSpace(requiredBytes: initialNeed, at: modelsRoot)

            switch descriptor.source {
            case .tarBz2Archive(let url, let expectedSHA, let expectedRoot):
                try await downloadAndInstallTarBz2(
                    id: id,
                    url: url,
                    expectedSHA256: expectedSHA,
                    expectedArchiveRoot: expectedRoot,
                    approxBytes: descriptor.approxSizeBytes,
                    stagingDir: stagingDir,
                    destDir: destDir
                )
            case .huggingFaceRepo(let repoID, let revision):
                try await downloadAndInstallHuggingFaceRepo(
                    id: id,
                    repoID: repoID,
                    revision: revision,
                    mirror: mirror,
                    modelsRoot: modelsRoot,
                    stagingDir: stagingDir,
                    destDir: destDir
                )
            }

            try? FileManager.default.removeItem(at: stagingDir)
            let finalBytes = Self.directorySizeBytes(destDir)
            states[id] = .installedManaged(sizeBytes: finalBytes)
            notifyEnginesAfterInstall(id: id)
        } catch is CancellationError {
            states[id] = .notInstalled
            refreshInstallationStatus()
        } catch {
            states[id] = .failed(message: error.localizedDescription)
        }
    }

    private func downloadAndInstallTarBz2(
        id: VeloraModelID,
        url: URL,
        expectedSHA256: String,
        expectedArchiveRoot: String,
        approxBytes: Int64,
        stagingDir: URL,
        destDir: URL
    ) async throws {
        let archiveFile = stagingDir.appendingPathComponent("archive.tar.bz2")
        let resumeFile = stagingDir.appendingPathComponent("gh_archive.tar.bz2.resume")

        var alreadyVerified = false
        if FileManager.default.fileExists(atPath: archiveFile.path) {
            states[id] = .verifying(detail: MacL10n.tr("download.verifying_existing"))
            if (try? await Self.sha256Hex(of: archiveFile)) == expectedSHA256.lowercased() {
                alreadyVerified = true
            } else {
                try? FileManager.default.removeItem(at: archiveFile)
            }
        }

        if !alreadyVerified {
            try await downloadSingleFileWithResumeFallback(
                id: id,
                url: url,
                destinationFile: archiveFile,
                resumeDataFile: resumeFile,
                fileLabel: "X-ASR",
                bytesPrior: 0,
                overallTotalBytes: approxBytes
            )
            states[id] = .verifying(detail: MacL10n.tr("download.verifying_sha256"))
            let actual = try await Self.sha256Hex(of: archiveFile)
            guard actual == expectedSHA256.lowercased() else {
                try? FileManager.default.removeItem(at: archiveFile)
                throw DownloadError.checksumMismatch(file: archiveFile.lastPathComponent)
            }
        }

        states[id] = .verifying(detail: MacL10n.tr("download.extracting"))
        let unpackDir = stagingDir.appendingPathComponent("unpacked", isDirectory: true)
        try? FileManager.default.removeItem(at: unpackDir)
        try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true)

        try await Self.extractTarBz2Safely(archive: archiveFile, into: unpackDir)
        let extractedModelDir = unpackDir.appendingPathComponent(expectedArchiveRoot, isDirectory: true)
        let tokensURL = extractedModelDir.appendingPathComponent("tokens.txt")
        guard FileManager.default.fileExists(atPath: tokensURL.path) else {
            throw DownloadError.unexpectedArchiveLayout
        }
        guard !Self.containsSymbolicLinks(inside: extractedModelDir) else {
            throw DownloadError.unexpectedArchiveLayout
        }

        // Generate xasr_bpe.vocab in pure Swift so hotword biasing works out of the box.
        let vocabURL = extractedModelDir.appendingPathComponent("xasr_bpe.vocab")
        if !FileManager.default.fileExists(atPath: vocabURL.path),
           let tokensText = try? String(contentsOf: tokensURL, encoding: .utf8) {
            let vocab = VeloraModelCatalog.generateXASRBPEVocab(fromTokensText: tokensText)
            if !vocab.isEmpty {
                try vocab.write(to: vocabURL, atomically: true, encoding: .utf8)
            }
        }

        try Self.atomicInstall(from: extractedModelDir, to: destDir)
    }

    private func downloadAndInstallHuggingFaceRepo(
        id: VeloraModelID,
        repoID: String,
        revision: String,
        mirror: VeloraModelMirror,
        modelsRoot: URL,
        stagingDir: URL,
        destDir: URL
    ) async throws {
        states[id] = .verifying(detail: MacL10n.tr("download.fetching_manifest"))
        let treeURL = VeloraModelCatalog.treeAPIURL(repoID: repoID, revision: revision, mirror: mirror)
        let (treeData, response) = try await URLSession.shared.data(from: treeURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw DownloadError.httpStatus(http.statusCode, repoID)
        }
        let remoteFiles = try VeloraModelCatalog.parseHuggingFaceTreeJSON(treeData)
        guard !remoteFiles.isEmpty else {
            throw DownloadError.emptyRepository(repoID)
        }

        let payloadDir = stagingDir.appendingPathComponent("payload", isDirectory: true)
        let resumeDir = stagingDir.appendingPathComponent("resume", isDirectory: true)
        try FileManager.default.createDirectory(at: payloadDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resumeDir, withIntermediateDirectories: true)

        let totalBytes = max(1, remoteFiles.reduce(Int64(0)) { $0 + $1.size })
        let alreadyPayloadBytes = Self.directorySizeBytes(payloadDir)
        let remainingBytes = max(0, totalBytes - alreadyPayloadBytes)
        try Self.ensureSufficientDiskSpace(
            requiredBytes: Int64(Double(remainingBytes) * 1.25) + 256_000_000,
            at: modelsRoot
        )

        var completedBytes: Int64 = 0
        for file in remoteFiles {
            try Task.checkCancellation()
            let targetFile = payloadDir.appendingPathComponent(file.path)
            let parentDir = targetFile.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

            if FileManager.default.fileExists(atPath: targetFile.path) {
                let verified: Bool
                if let expectedSHA = file.sha256 {
                    states[id] = .verifying(detail: file.path)
                    verified = (try? await Self.sha256Hex(of: targetFile)) == expectedSHA
                } else if file.size > 0 {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: targetFile.path)
                    let existingSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    verified = existingSize == file.size
                } else {
                    verified = false
                }
                if verified {
                    completedBytes += file.size
                    let fraction = min(1.0, Double(completedBytes) / Double(totalBytes))
                    states[id] = .downloading(
                        fraction: fraction,
                        bytesCompleted: completedBytes,
                        bytesTotal: totalBytes,
                        fileLabel: file.path
                    )
                    continue
                } else {
                    try? FileManager.default.removeItem(at: targetFile)
                }
            }

            let fileURL = VeloraModelCatalog.resolveFileURL(
                repoID: repoID,
                revision: revision,
                filePath: file.path,
                mirror: mirror
            )
            // Scope resume file by mirror so switching between HuggingFace and HF-Mirror
            // never reuses stale resumeData pinned to the previous host.
            let safeResumeName = "\(mirror.rawValue)_" + file.path.replacingOccurrences(of: "/", with: "_") + ".resume"
            let resumeFile = resumeDir.appendingPathComponent(safeResumeName)

            try await downloadSingleFileWithResumeFallback(
                id: id,
                url: fileURL,
                destinationFile: targetFile,
                resumeDataFile: resumeFile,
                fileLabel: file.path,
                bytesPrior: completedBytes,
                overallTotalBytes: totalBytes
            )

            if let expectedSHA = file.sha256 {
                states[id] = .verifying(detail: MacL10n.tr("download.verifying_file", file.path))
                let actual = try await Self.sha256Hex(of: targetFile)
                guard actual == expectedSHA else {
                    try? FileManager.default.removeItem(at: targetFile)
                    throw DownloadError.checksumMismatch(file: file.path)
                }
            } else if file.size > 0 {
                let attrs = try? FileManager.default.attributesOfItem(atPath: targetFile.path)
                let actualSize = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
                guard actualSize == file.size else {
                    try? FileManager.default.removeItem(at: targetFile)
                    throw DownloadError.checksumMismatch(file: file.path)
                }
            }

            completedBytes += file.size
        }

        // Verify required model files exist before swapping into Application Support.
        let hasConfig = FileManager.default.fileExists(atPath: payloadDir.appendingPathComponent("config.json").path)
        let hasWeights = ((try? FileManager.default.contentsOfDirectory(atPath: payloadDir.path)) ?? [])
            .contains { $0.hasSuffix(".safetensors") }
        guard hasConfig && hasWeights else {
            throw DownloadError.incompleteModelBundle(repoID)
        }

        try Self.atomicInstall(from: payloadDir, to: destDir)
    }

    /// Runs a single file download; if cached `resumeData` fails due to an expired
    /// presigned CDN URL or HTTP 403/416 (any non-cancellation error), automatically
    /// purges the stale `.resume` file and retries once cleanly from `url`.
    private func downloadSingleFileWithResumeFallback(
        id: VeloraModelID,
        url: URL,
        destinationFile: URL,
        resumeDataFile: URL,
        fileLabel: String,
        bytesPrior: Int64,
        overallTotalBytes: Int64
    ) async throws {
        let hadResumeData = FileManager.default.fileExists(atPath: resumeDataFile.path)
        do {
            try await downloadSingleFile(
                id: id,
                url: url,
                destinationFile: destinationFile,
                resumeDataFile: resumeDataFile,
                allowResume: hadResumeData,
                fileLabel: fileLabel,
                bytesPrior: bytesPrior,
                overallTotalBytes: overallTotalBytes
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard hadResumeData else { throw error }
            try? FileManager.default.removeItem(at: resumeDataFile)
            try await downloadSingleFile(
                id: id,
                url: url,
                destinationFile: destinationFile,
                resumeDataFile: resumeDataFile,
                allowResume: false,
                fileLabel: fileLabel,
                bytesPrior: bytesPrior,
                overallTotalBytes: overallTotalBytes
            )
        }
    }

    private func downloadSingleFile(
        id: VeloraModelID,
        url: URL,
        destinationFile: URL,
        resumeDataFile: URL,
        allowResume: Bool,
        fileLabel: String,
        bytesPrior: Int64,
        overallTotalBytes: Int64
    ) async throws {
        let controller = SingleFileDownloadController(
            url: url,
            destinationFile: destinationFile,
            resumeDataFile: resumeDataFile,
            allowResume: allowResume
        ) { [weak self] controllerRef, written, expected in
            Task { @MainActor [weak self] in
                guard let self,
                      let controllerRef,
                      self.activeDelegates[id] === controllerRef else {
                    return
                }
                // Never overwrite terminal or verifying states with late progress callbacks.
                switch self.states[id] {
                case .queued, .downloading:
                    let currentTotal = max(overallTotalBytes, bytesPrior + max(expected, written))
                    let currentDone = min(currentTotal, bytesPrior + written)
                    let fraction = currentTotal > 0 ? Double(currentDone) / Double(currentTotal) : 0
                    self.states[id] = .downloading(
                        fraction: min(max(fraction, 0), 1),
                        bytesCompleted: currentDone,
                        bytesTotal: currentTotal,
                        fileLabel: fileLabel
                    )
                default:
                    return
                }
            }
        }
        activeDelegates[id] = controller
        defer {
            if activeDelegates[id] === controller {
                activeDelegates[id] = nil
            }
        }
        try await controller.run()
    }

    private func notifyEnginesAfterInstall(id: VeloraModelID) {
        switch id {
        case .xasrStreaming:
            if MacSpeculativeEngines.assetsAvailable {
                MacSpeculativeEngines.shared.prewarm()
            }
        case .polish4B:
            if MacSpeculativePolishSettings.modelProfile == .quality {
                MacSpeculativeEngines.shared.reloadForCurrentProfile()
            } else if MacSpeculativeEngines.assetsAvailable {
                MacSpeculativeEngines.shared.prewarm()
            }
        case .polish17B:
            if MacSpeculativePolishSettings.modelProfile == .fast {
                MacSpeculativeEngines.shared.reloadForCurrentProfile()
            } else if MacSpeculativeEngines.assetsAvailable {
                MacSpeculativeEngines.shared.prewarm()
            }
        case .qwen3ASR06B, .qwen3ASR17B:
            MacSpeculativeEngines.shared.reloadASRArchitectureMode()
        }
    }

    // MARK: - Helpers

    private static func resolveInstalledDirectory(for id: VeloraModelID) -> URL? {
        let fm = FileManager.default
        let descriptor = VeloraModelCatalog.descriptor(for: id)
        for root in VeloraModelPaths.modelSearchDirectories() {
            let candidate = root.appendingPathComponent(descriptor.directoryName, isDirectory: true)
            switch id {
            case .xasrStreaming:
                if fm.fileExists(atPath: candidate.appendingPathComponent("tokens.txt").path)
                    && ((try? fm.contentsOfDirectory(atPath: candidate.path)) ?? []).contains(where: { $0.hasSuffix(".onnx") }) {
                    return candidate
                }
            case .polish17B, .polish4B, .qwen3ASR06B, .qwen3ASR17B:
                if fm.fileExists(atPath: candidate.appendingPathComponent("config.json").path)
                    && ((try? fm.contentsOfDirectory(atPath: candidate.path)) ?? []).contains(where: { $0.hasSuffix(".safetensors") }) {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func directorySizeBytes(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    private static func containsSymbolicLinks(inside directory: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            return false
        }
        for case let itemURL as URL in enumerator {
            if (try? itemURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                return true
            }
        }
        return false
    }

    private static func ensureSufficientDiskSpace(requiredBytes: Int64, at directoryURL: URL) throws {
        // Resolve symlinks so disk capacity is measured on the actual target volume
        // (e.g. an external SSD if the user symlinked ~/Library/Application Support/Velora/Models).
        let targetVolumeURL = directoryURL.resolvingSymlinksInPath()
        let values = try targetVolumeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values.volumeAvailableCapacityForImportantUsage, available < requiredBytes {
            throw DownloadError.insufficientDiskSpace(requiredBytes: requiredBytes, availableBytes: available)
        }
    }

    private static func sha256Hex(of fileURL: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else {
                    break
                }
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    /// Runs a child process while draining stdout and stderr concurrently BEFORE
    /// `waitUntilExit()` to eliminate any 64 KB pipe buffer deadlock.
    private nonisolated static func runProcessCapturingOutput(
        executablePath: String,
        arguments: [String]
    ) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()

        let group = DispatchGroup()
        final class DataBox: @unchecked Sendable {
            var data = Data()
        }
        let outBox = DataBox()
        let errBox = DataBox()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, outBox.data, errBox.data)
    }

    /// Pre-scans archive entries with `tar -tvjf` (rejecting symlinks, hardlinks,
    /// and traversal paths) before extracting with `--no-same-owner --no-same-permissions`.
    private static func extractTarBz2Safely(archive: URL, into destination: URL) async throws {
        try await Task.detached(priority: .utility) {
            let listResult = try runProcessCapturingOutput(
                executablePath: "/usr/bin/tar",
                arguments: ["-tvjf", archive.path]
            )
            guard listResult.status == 0 else {
                let errText = String(data: listResult.stderr, encoding: .utf8) ?? ""
                throw DownloadError.extractionFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let listing = String(data: listResult.stdout, encoding: .utf8) ?? ""
            try VeloraModelCatalog.validateTarVerboseListing(listing)

            let extractResult = try runProcessCapturingOutput(
                executablePath: "/usr/bin/tar",
                arguments: ["--no-same-owner", "--no-same-permissions", "-xjf", archive.path, "-C", destination.path]
            )
            guard extractResult.status == 0 else {
                let errText = String(data: extractResult.stderr, encoding: .utf8) ?? ""
                throw DownloadError.extractionFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.value
    }

    private static func atomicInstall(from sourceDir: URL, to destDir: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destDir.path) {
            _ = try fm.replaceItemAt(destDir, withItemAt: sourceDir)
        } else {
            try fm.moveItem(at: sourceDir, to: destDir)
        }
    }

    enum DownloadError: LocalizedError {
        case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)
        case httpStatus(Int, String)
        case emptyRepository(String)
        case checksumMismatch(file: String)
        case unexpectedArchiveLayout
        case extractionFailed(String)
        case incompleteModelBundle(String)

        var errorDescription: String? {
            switch self {
            case .insufficientDiskSpace(let req, let avail):
                let reqGB = String(format: "%.1f", Double(req) / 1_000_000_000)
                let availGB = String(format: "%.1f", Double(avail) / 1_000_000_000)
                return MacL10n.tr("download.error.disk_space", reqGB, availGB)
            case .httpStatus(let code, let repo):
                return MacL10n.tr("download.error.http", code, repo)
            case .emptyRepository(let repo):
                return MacL10n.tr("download.error.empty_repo", repo)
            case .checksumMismatch(let file):
                return MacL10n.tr("download.error.checksum", file)
            case .unexpectedArchiveLayout:
                return MacL10n.tr("download.error.archive_layout")
            case .extractionFailed(let detail):
                return MacL10n.tr("download.error.extract", detail)
            case .incompleteModelBundle(let repo):
                return MacL10n.tr("download.error.incomplete", repo)
            }
        }
    }
}

// MARK: - Resumable URLSession Download Controller

private final class SingleFileDownloadController: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let url: URL
    private let destinationFile: URL
    private let resumeDataFile: URL
    private let allowResume: Bool
    private let onProgress: @Sendable (SingleFileDownloadController?, Int64, Int64) -> Void

    private let lock = NSLock()
    private var session: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var cancelledBeforeStart = false
    private var lastProgressReportAt: TimeInterval = 0

    init(
        url: URL,
        destinationFile: URL,
        resumeDataFile: URL,
        allowResume: Bool,
        onProgress: @escaping @Sendable (SingleFileDownloadController?, Int64, Int64) -> Void
    ) {
        self.url = url
        self.destinationFile = destinationFile
        self.resumeDataFile = resumeDataFile
        self.allowResume = allowResume
        self.onProgress = onProgress
    }

    func run() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let config = URLSessionConfiguration.default
                config.waitsForConnectivity = true
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 60 * 60 * 4
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                let task: URLSessionDownloadTask
                if allowResume,
                   let resumeData = try? Data(contentsOf: resumeDataFile),
                   !resumeData.isEmpty {
                    task = session.downloadTask(withResumeData: resumeData)
                } else {
                    task = session.downloadTask(with: url)
                }

                let alreadyCancelled: Bool = lock.withLock {
                    if cancelledBeforeStart || finished {
                        finished = true
                        return true
                    }
                    self.session = session
                    self.downloadTask = task
                    self.continuation = cont
                    return false
                }
                if alreadyCancelled {
                    session.invalidateAndCancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                task.resume()
            }
        } onCancel: { [weak self] in
            self?.cancelSavingResumeData()
        }
    }

    func cancelSavingResumeData() {
        let task: URLSessionDownloadTask? = lock.withLock {
            if downloadTask == nil {
                cancelledBeforeStart = true
            }
            return downloadTask
        }
        task?.cancel { [resumeDataFile] resumeData in
            if let resumeData, !resumeData.isEmpty {
                try? resumeData.write(to: resumeDataFile, options: .atomic)
            }
        }
    }

    private func complete(_ result: Result<Void, Error>) {
        let (cont, sess): (CheckedContinuation<Void, Error>?, URLSession?) = lock.withLock {
            guard !finished else { return (nil, nil) }
            finished = true
            let c = continuation
            let s = session
            continuation = nil
            downloadTask = nil
            session = nil
            return (c, s)
        }
        sess?.finishTasksAndInvalidate()
        switch result {
        case .success:
            cont?.resume(returning: ())
        case .failure(let error):
            cont?.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldReport: Bool = lock.withLock {
            guard !finished else { return false }
            let isComplete = totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite
            if isComplete || (now - lastProgressReportAt >= 0.1) {
                lastProgressReportAt = now
                return true
            }
            return false
        }
        if shouldReport {
            onProgress(self, totalBytesWritten, totalBytesExpectedToWrite)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: resumeDataFile)
            complete(.failure(MacModelDownloadManager.DownloadError.httpStatus(http.statusCode, url.lastPathComponent)))
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationFile.path) {
                try fm.removeItem(at: destinationFile)
            }
            try fm.moveItem(at: location, to: destinationFile)
            try? fm.removeItem(at: resumeDataFile)
            complete(.success(()))
        } catch {
            complete(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            // User cancellation already persisted resumeData via `task.cancel(byProducingResumeData:)`.
            complete(.failure(CancellationError()))
            return
        }
        if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !resumeData.isEmpty {
            try? resumeData.write(to: resumeDataFile, options: .atomic)
        }
        complete(.failure(error))
    }
}
