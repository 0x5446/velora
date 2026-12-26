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
                return VeloraModelMirror.recommendedDefault()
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
    /// Detected in a custom environment-configured directory (`VELORA_MODELS_DIR`).
    case installedExternal(path: String)
    case queued
    /// Fetching remote manifest or inspecting pre-existing staged files (0% completed bytes).
    case preparing(detail: String)
    case downloading(
        fraction: Double,
        bytesCompleted: Int64,
        bytesTotal: Int64,
        bytesPerSecond: Double,
        fileLabel: String
    )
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
        case .queued, .preparing, .downloading, .verifying: return true
        default: return false
        }
    }
}

struct MacTierAggregateProgress: Equatable {
    var fraction: Double
    var bytesCompleted: Int64
    var bytesTotal: Int64
    var bytesPerSecond: Double
    var activeCount: Int
    var completedCount: Int
    var totalCount: Int
}

/// Resumable, SHA-256 verified, parallel on-device model downloader.
///
/// Installs models atomically into `~/Library/Application Support/Velora/Models/`
/// with zero Python or terminal dependencies, supports parallel multi-model and
/// multi-file downloads (both HuggingFace Global and HF-Mirror China), and
/// immediately prewarms the loaded engines once a model finishes installing.
@MainActor
final class MacModelDownloadManager: ObservableObject {
    static let shared = MacModelDownloadManager()
    private static let maxConcurrentFilesPerRepo = 4

    @Published private(set) var states: [VeloraModelID: MacModelInstallState] = [:]
    @Published var mirror: VeloraModelMirror = MacModelMirrorSettings.current {
        didSet {
            MacModelMirrorSettings.current = mirror
        }
    }
    @Published private(set) var isRunningRecommendedBundle = false
    @Published private(set) var activeTierDownload: VeloraModelTier?

    private var activeTasks: [VeloraModelID: Task<Void, Never>] = [:]
    private var activeRunIDs: [VeloraModelID: UUID] = [:]
    private var activeDelegates: [VeloraModelID: [String: SingleFileDownloadController]] = [:]
    private var bundleTask: Task<Void, Never>?
    private var activeBundleRunID: UUID?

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

    var isAnyDownloadActive: Bool {
        !activeTasks.isEmpty || isRunningRecommendedBundle
    }

    var totalManagedDiskBytes: Int64 {
        VeloraModelCatalog.allModels.reduce(Int64(0)) { sum, descriptor in
            if case .installedManaged(let bytes) = state(for: descriptor.id) {
                return sum + bytes
            }
            return sum
        }
    }

    func state(for id: VeloraModelID) -> MacModelInstallState {
        states[id] ?? .notInstalled
    }

    func aggregateProgress(for models: [VeloraModelID]) -> MacTierAggregateProgress {
        var total: Int64 = 0
        var completed: Int64 = 0
        var speed: Double = 0
        var active = 0
        var doneCount = 0

        for id in models {
            let approx = VeloraModelCatalog.descriptor(for: id).approxSizeBytes
            switch state(for: id) {
            case .installedManaged(let bytes):
                let size = bytes > 0 ? bytes : approx
                total += size
                completed += size
                doneCount += 1
            case .installedExternal:
                total += approx
                completed += approx
                doneCount += 1
            case .downloading(_, let done, let expected, let bps, _):
                let size = max(expected, approx)
                total += size
                completed += min(done, size)
                speed += max(0, bps)
                active += 1
            case .verifying:
                total += approx
                completed += approx
                active += 1
            case .queued, .preparing:
                total += approx
                active += 1
            case .notInstalled, .failed:
                total += approx
            }
        }

        let fraction = total > 0 ? min(1.0, max(0.0, Double(completed) / Double(total))) : 0
        return MacTierAggregateProgress(
            fraction: fraction,
            bytesCompleted: completed,
            bytesTotal: total,
            bytesPerSecond: speed,
            activeCount: active,
            completedCount: doneCount,
            totalCount: models.count
        )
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
                continue
            } else {
                states[descriptor.id] = .notInstalled
            }
        }
    }

    /// Downloads all missing models in the selected tier concurrently so fast
    /// lightweight components finish first while larger weights saturate bandwidth
    /// in parallel.
    func downloadTier(_ tier: VeloraModelTier) {
        // Align active app settings with the user's selected tier.
        MacSpeculativePolishSettings.modelProfile = tier.polishProfile
        MacASRArchitectureMode.current = tier.prefersQwenASR ? .qwen3Chunked : .xasr

        let missing = tier.models.filter { !state(for: $0).isInstalled && activeTasks[$0] == nil }
        guard !missing.isEmpty else {
            refreshInstallationStatus()
            MacSpeculativeEngines.shared.reloadForCurrentProfile()
            MacSpeculativeEngines.shared.reloadASRArchitectureMode()
            return
        }

        isRunningRecommendedBundle = true
        activeTierDownload = tier
        let chosenMirror = mirror
        let bundleRunID = UUID()
        activeBundleRunID = bundleRunID

        let tasks = missing.map { id in
            startDownloadTask(for: id, mirror: chosenMirror)
        }

        bundleTask?.cancel()
        bundleTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.activeBundleRunID == bundleRunID {
                    self.isRunningRecommendedBundle = false
                    self.activeTierDownload = nil
                    self.bundleTask = nil
                    self.activeBundleRunID = nil
                    self.refreshInstallationStatus()
                }
            }
            for task in tasks {
                await task.value
            }
        }
    }

    func downloadRecommendedBundle() {
        let rec = VeloraHardwareRecommendation.recommend(languagePreset: MacLanguagePresetSettings.current)
        downloadTier(VeloraModelTier.recommended(for: rec))
    }

    func startDownload(for id: VeloraModelID) {
        _ = startDownloadTask(for: id, mirror: mirror)
    }

    private func isCurrentRun(_ runID: UUID, for id: VeloraModelID) -> Bool {
        activeRunIDs[id] == runID
    }

    @discardableResult
    private func startDownloadTask(for id: VeloraModelID, mirror: VeloraModelMirror) -> Task<Void, Never> {
        if let existing = activeTasks[id] {
            return existing
        }
        let runID = UUID()
        activeRunIDs[id] = runID
        states[id] = .queued
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performDownload(id: id, runID: runID, mirror: mirror)
        }
        activeTasks[id] = task
        return task
    }

    func cancelDownload(for id: VeloraModelID) {
        activeRunIDs[id] = nil
        if let controllers = activeDelegates.removeValue(forKey: id) {
            for controller in controllers.values {
                controller.cancelSavingResumeData()
            }
        }
        activeTasks[id]?.cancel()
        activeTasks[id] = nil
        if states[id]?.isBusy == true {
            states[id] = .notInstalled
        }
        if activeTasks.isEmpty {
            activeBundleRunID = nil
            bundleTask?.cancel()
            bundleTask = nil
            isRunningRecommendedBundle = false
            activeTierDownload = nil
        }
        refreshInstallationStatus()
    }

    func cancelAllDownloads() {
        activeBundleRunID = nil
        activeRunIDs.removeAll()
        bundleTask?.cancel()
        bundleTask = nil
        isRunningRecommendedBundle = false
        activeTierDownload = nil
        for controllers in activeDelegates.values {
            for controller in controllers.values {
                controller.cancelSavingResumeData()
            }
        }
        for task in activeTasks.values {
            task.cancel()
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
        case .qwen3ASR06B, .qwen3ASR17B, .xasrStreaming:
            MacSpeculativeEngines.shared.reloadASRArchitectureMode()
        }
    }

    func clearError(for id: VeloraModelID) {
        if case .failed = states[id] {
            states[id] = .notInstalled
            refreshInstallationStatus()
        }
    }

    // MARK: - Core Download Execution

    private func performDownload(id: VeloraModelID, runID: UUID, mirror: VeloraModelMirror) async {
        let descriptor = VeloraModelCatalog.descriptor(for: id)
        defer {
            if isCurrentRun(runID, for: id) {
                activeTasks[id] = nil
                activeDelegates[id] = nil
                activeRunIDs[id] = nil
            }
        }

        do {
            guard isCurrentRun(runID, for: id) else { throw CancellationError() }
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
                    runID: runID,
                    url: url,
                    expectedSHA256: expectedSHA,
                    expectedArchiveRoot: expectedRoot,
                    approxBytes: descriptor.approxSizeBytes,
                    stagingDir: stagingDir,
                    destDir: destDir
                )
            case .huggingFaceRepo(let repoID, let revision):
                try await downloadAndInstallRemoteRepo(
                    descriptor: descriptor,
                    runID: runID,
                    hfRepoID: repoID,
                    hfRevision: revision,
                    mirror: mirror,
                    modelsRoot: modelsRoot,
                    stagingDir: stagingDir,
                    destDir: destDir
                )
            }

            guard isCurrentRun(runID, for: id) else { throw CancellationError() }
            try? FileManager.default.removeItem(at: stagingDir)
            let finalBytes = Self.directorySizeBytes(destDir)
            states[id] = .installedManaged(sizeBytes: finalBytes)
            notifyEnginesAfterInstall(id: id)
        } catch is CancellationError {
            guard isCurrentRun(runID, for: id) else { return }
            states[id] = .notInstalled
            refreshInstallationStatus()
        } catch {
            guard isCurrentRun(runID, for: id) else { return }
            states[id] = .failed(message: error.localizedDescription)
        }
    }

    private func registerController(
        _ controller: SingleFileDownloadController,
        for id: VeloraModelID,
        runID: UUID,
        key: String
    ) throws {
        guard isCurrentRun(runID, for: id) else {
            throw CancellationError()
        }
        var map = activeDelegates[id] ?? [:]
        map[key] = controller
        activeDelegates[id] = map
    }

    private func unregisterController(_ controller: SingleFileDownloadController, for id: VeloraModelID, key: String) {
        guard var map = activeDelegates[id], map[key] === controller else { return }
        map.removeValue(forKey: key)
        activeDelegates[id] = map.isEmpty ? nil : map
    }

    private func downloadAndInstallTarBz2(
        id: VeloraModelID,
        runID: UUID,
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
            guard isCurrentRun(runID, for: id) else { throw CancellationError() }
            states[id] = .preparing(detail: MacL10n.tr("download.verifying_existing"))
            if (try? await Self.sha256Hex(of: archiveFile)) == expectedSHA256.lowercased() {
                alreadyVerified = true
            } else {
                try? FileManager.default.removeItem(at: archiveFile)
            }
        }

        if !alreadyVerified {
            let tracker = RepoProgressTracker(totalExpectedBytes: approxBytes)
            try await downloadSingleFileWithResumeFallback(
                id: id,
                runID: runID,
                fileKey: "archive.tar.bz2",
                url: url,
                destinationFile: archiveFile,
                resumeDataFile: resumeFile,
                fileLabel: "X-ASR",
                tracker: tracker
            )
            guard isCurrentRun(runID, for: id) else { throw CancellationError() }
            states[id] = .verifying(detail: MacL10n.tr("download.verifying_sha256"))
            let actual = try await Self.sha256Hex(of: archiveFile)
            guard actual == expectedSHA256.lowercased() else {
                try? FileManager.default.removeItem(at: archiveFile)
                throw DownloadError.checksumMismatch(file: archiveFile.lastPathComponent)
            }
        }

        guard isCurrentRun(runID, for: id) else { throw CancellationError() }
        states[id] = .verifying(detail: MacL10n.tr("download.extracting"))
        let unpackDir = stagingDir.appendingPathComponent("unpacked", isDirectory: true)
        try? FileManager.default.removeItem(at: unpackDir)
        try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true)

        try await Self.extractTarBz2Safely(archive: archiveFile, into: unpackDir)
        guard isCurrentRun(runID, for: id) else { throw CancellationError() }
        let extractedModelDir = unpackDir.appendingPathComponent(expectedArchiveRoot, isDirectory: true)
        let tokensURL = extractedModelDir.appendingPathComponent("tokens.txt")
        guard FileManager.default.fileExists(atPath: tokensURL.path) else {
            throw DownloadError.unexpectedArchiveLayout
        }
        guard !Self.containsSymbolicLinks(inside: extractedModelDir) else {
            throw DownloadError.unexpectedArchiveLayout
        }

        let vocabURL = extractedModelDir.appendingPathComponent("xasr_bpe.vocab")
        if !FileManager.default.fileExists(atPath: vocabURL.path),
           let tokensText = try? String(contentsOf: tokensURL, encoding: .utf8) {
            let vocab = VeloraModelCatalog.generateXASRBPEVocab(fromTokensText: tokensText)
            if !vocab.isEmpty {
                try vocab.write(to: vocabURL, atomically: true, encoding: .utf8)
            }
        }

        guard isCurrentRun(runID, for: id) else { throw CancellationError() }
        try Self.atomicInstall(from: extractedModelDir, to: destDir)
    }

    private func fetchManifestData(url: URL, repoID: String) async throws -> Data {
        var lastError: Error?
        for attempt in 0..<2 {
            try Task.checkCancellation()
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse {
                    if (200...299).contains(http.statusCode) {
                        return data
                    }
                    let statusError = DownloadError.httpStatus(http.statusCode, repoID)
                    // Retry transient 5xx / 429 once; fail fast on 4xx client errors.
                    if (http.statusCode >= 500 || http.statusCode == 429), attempt == 0 {
                        lastError = statusError
                        try await Task.sleep(nanoseconds: 500_000_000)
                        continue
                    }
                    throw statusError
                }
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch let downloadErr as DownloadError {
                throw downloadErr
            } catch {
                lastError = error
                if attempt == 0 {
                    try await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                throw error
            }
        }
        throw lastError ?? DownloadError.emptyRepository(repoID)
    }

    private func downloadAndInstallRemoteRepo(
        descriptor: VeloraModelDescriptor,
        runID: UUID,
        hfRepoID: String,
        hfRevision: String,
        mirror: VeloraModelMirror,
        modelsRoot: URL,
        stagingDir: URL,
        destDir: URL
    ) async throws {
        let id = descriptor.id
        let useModelScope = (mirror == .modelScope && descriptor.modelScopeRepoID != nil)
        let effectiveMirror: VeloraModelMirror = useModelScope
            ? .modelScope
            : (mirror == .modelScope ? .hfMirror : mirror)
        let activeRepoID = useModelScope ? descriptor.modelScopeRepoID! : hfRepoID

        guard isCurrentRun(runID, for: id) else { throw CancellationError() }
        states[id] = .preparing(detail: MacL10n.tr("download.fetching_manifest"))

        let treeURL: URL = useModelScope
            ? VeloraModelCatalog.modelScopeTreeAPIURL(repoID: activeRepoID)
            : VeloraModelCatalog.treeAPIURL(repoID: hfRepoID, revision: hfRevision, mirror: effectiveMirror)
        let treeData = try await fetchManifestData(url: treeURL, repoID: activeRepoID)
        guard isCurrentRun(runID, for: id) else { throw CancellationError() }
        let remoteFiles: [VeloraRemoteFile] = useModelScope
            ? try VeloraModelCatalog.parseModelScopeTreeJSON(treeData)
            : try VeloraModelCatalog.parseHuggingFaceTreeJSON(treeData)
        guard !remoteFiles.isEmpty else {
            throw DownloadError.emptyRepository(activeRepoID)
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

        let tracker = RepoProgressTracker(totalExpectedBytes: totalBytes)
        var pendingFiles: [VeloraRemoteFile] = []

        // Pass 1: Reuse already-verified staged files so restarts are instant.
        for file in remoteFiles {
            try Task.checkCancellation()
            guard isCurrentRun(runID, for: id) else { throw CancellationError() }
            let targetFile = payloadDir.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(
                at: targetFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: targetFile.path) {
                let verified: Bool
                if let expectedSHA = file.sha256 {
                    states[id] = .preparing(detail: file.path)
                    verified = (try? await Self.sha256Hex(of: targetFile)) == expectedSHA
                } else if file.size > 0 {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: targetFile.path)
                    let existingSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    verified = existingSize == file.size
                } else {
                    verified = false
                }
                guard isCurrentRun(runID, for: id) else { throw CancellationError() }
                if verified {
                    let snap = tracker.markCompleted(fileKey: file.path, bytes: file.size)
                    states[id] = .downloading(
                        fraction: snap.fraction,
                        bytesCompleted: snap.completed,
                        bytesTotal: snap.total,
                        bytesPerSecond: 0,
                        fileLabel: file.path
                    )
                    continue
                } else {
                    try? FileManager.default.removeItem(at: targetFile)
                }
            }
            pendingFiles.append(file)
        }

        // Download largest files first so parallel workers saturate bandwidth cleanly.
        let orderedPending = pendingFiles.sorted { $0.size > $1.size }
        let concurrency = min(Self.maxConcurrentFilesPerRepo, max(1, orderedPending.count))

        try await withThrowingTaskGroup(of: Void.self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < orderedPending.count else { return }
                let file = orderedPending[nextIndex]
                nextIndex += 1
                group.addTask { [self] in
                    try await self.downloadAndVerifySingleRepoFile(
                        id: id,
                        runID: runID,
                        repoID: activeRepoID,
                        revision: hfRevision,
                        mirror: effectiveMirror,
                        useModelScope: useModelScope,
                        file: file,
                        payloadDir: payloadDir,
                        resumeDir: resumeDir,
                        tracker: tracker
                    )
                }
            }

            for _ in 0..<concurrency {
                enqueueNext()
            }
            while try await group.next() != nil {
                enqueueNext()
            }
        }

        guard isCurrentRun(runID, for: id) else { throw CancellationError() }

        // Verify required model files exist before atomically installing into Application Support.
        if id == .xasrStreaming {
            let tokensURL = payloadDir.appendingPathComponent("tokens.txt")
            let hasOnnx = ((try? FileManager.default.contentsOfDirectory(atPath: payloadDir.path)) ?? [])
                .contains { $0.hasSuffix(".onnx") }
            guard FileManager.default.fileExists(atPath: tokensURL.path) && hasOnnx else {
                throw DownloadError.incompleteModelBundle(activeRepoID)
            }
            // Generate xasr_bpe.vocab if not present in the remote repo.
            let vocabURL = payloadDir.appendingPathComponent("xasr_bpe.vocab")
            if !FileManager.default.fileExists(atPath: vocabURL.path),
               let tokensText = try? String(contentsOf: tokensURL, encoding: .utf8) {
                let vocab = VeloraModelCatalog.generateXASRBPEVocab(fromTokensText: tokensText)
                if !vocab.isEmpty {
                    try vocab.write(to: vocabURL, atomically: true, encoding: .utf8)
                }
            }
        } else {
            let hasConfig = FileManager.default.fileExists(atPath: payloadDir.appendingPathComponent("config.json").path)
            let hasWeights = ((try? FileManager.default.contentsOfDirectory(atPath: payloadDir.path)) ?? [])
                .contains { $0.hasSuffix(".safetensors") }
            guard hasConfig && hasWeights else {
                throw DownloadError.incompleteModelBundle(activeRepoID)
            }
        }

        guard isCurrentRun(runID, for: id) else { throw CancellationError() }
        try Self.atomicInstall(from: payloadDir, to: destDir)
    }

    private func downloadAndVerifySingleRepoFile(
        id: VeloraModelID,
        runID: UUID,
        repoID: String,
        revision: String,
        mirror: VeloraModelMirror,
        useModelScope: Bool,
        file: VeloraRemoteFile,
        payloadDir: URL,
        resumeDir: URL,
        tracker: RepoProgressTracker
    ) async throws {
        try Task.checkCancellation()
        guard isCurrentRun(runID, for: id) else { throw CancellationError() }
        let targetFile = payloadDir.appendingPathComponent(file.path)
        let fileURL: URL = useModelScope
            ? VeloraModelCatalog.modelScopeResolveFileURL(repoID: repoID, filePath: file.path)
            : VeloraModelCatalog.resolveFileURL(
                repoID: repoID,
                revision: revision,
                filePath: file.path,
                mirror: mirror
            )
        let safeResumeName = "\(mirror.rawValue)_" + file.path.replacingOccurrences(of: "/", with: "_") + ".resume"
        let resumeFile = resumeDir.appendingPathComponent(safeResumeName)

        try await downloadSingleFileWithResumeFallback(
            id: id,
            runID: runID,
            fileKey: file.path,
            url: fileURL,
            destinationFile: targetFile,
            resumeDataFile: resumeFile,
            fileLabel: file.path,
            tracker: tracker
        )

        guard isCurrentRun(runID, for: id) else { throw CancellationError() }
        if let expectedSHA = file.sha256 {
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

        guard isCurrentRun(runID, for: id) else { throw CancellationError() }
        let snap = tracker.markCompleted(fileKey: file.path, bytes: file.size)
        if case .downloading = states[id] {
            states[id] = .downloading(
                fraction: snap.fraction,
                bytesCompleted: snap.completed,
                bytesTotal: snap.total,
                bytesPerSecond: snap.bytesPerSecond,
                fileLabel: file.path
            )
        }
    }

    /// Runs a single file download with automatic resume fallback and one transient retry.
    private func downloadSingleFileWithResumeFallback(
        id: VeloraModelID,
        runID: UUID,
        fileKey: String,
        url: URL,
        destinationFile: URL,
        resumeDataFile: URL,
        fileLabel: String,
        tracker: RepoProgressTracker
    ) async throws {
        let hadResumeData = FileManager.default.fileExists(atPath: resumeDataFile.path)
        do {
            try await downloadSingleFile(
                id: id,
                runID: runID,
                fileKey: fileKey,
                url: url,
                destinationFile: destinationFile,
                resumeDataFile: resumeDataFile,
                allowResume: hadResumeData,
                fileLabel: fileLabel,
                tracker: tracker
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // If cached resumeData failed (expired presigned CDN URL / HTTP 416), purge and retry cleanly;
            // if a fresh download hit a transient stall/network drop, also allow 1 clean retry.
            if hadResumeData {
                try? FileManager.default.removeItem(at: resumeDataFile)
            }
            tracker.reset(fileKey: fileKey)
            try await Task.sleep(nanoseconds: 500_000_000)
            guard isCurrentRun(runID, for: id) else { throw CancellationError() }
            try await downloadSingleFile(
                id: id,
                runID: runID,
                fileKey: fileKey,
                url: url,
                destinationFile: destinationFile,
                resumeDataFile: resumeDataFile,
                allowResume: FileManager.default.fileExists(atPath: resumeDataFile.path),
                fileLabel: fileLabel,
                tracker: tracker
            )
        }
    }

    private func downloadSingleFile(
        id: VeloraModelID,
        runID: UUID,
        fileKey: String,
        url: URL,
        destinationFile: URL,
        resumeDataFile: URL,
        allowResume: Bool,
        fileLabel: String,
        tracker: RepoProgressTracker
    ) async throws {
        let controller = SingleFileDownloadController(
            url: url,
            destinationFile: destinationFile,
            resumeDataFile: resumeDataFile,
            allowResume: allowResume
        ) { [weak self] controllerRef, written, expected in
            guard let snap = tracker.update(fileKey: fileKey, written: written, expected: expected) else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self,
                      self.isCurrentRun(runID, for: id),
                      let controllerRef,
                      self.activeDelegates[id]?[fileKey] === controllerRef else {
                    return
                }
                switch self.states[id] {
                case .queued, .preparing, .downloading, .verifying:
                    self.states[id] = .downloading(
                        fraction: snap.fraction,
                        bytesCompleted: snap.completed,
                        bytesTotal: snap.total,
                        bytesPerSecond: snap.bytesPerSecond,
                        fileLabel: fileLabel
                    )
                default:
                    return
                }
            }
        }
        try registerController(controller, for: id, runID: runID, key: fileKey)
        defer {
            unregisterController(controller, for: id, key: fileKey)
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
            if MacSpeculativeEngines.assetsAvailable {
                MacSpeculativeEngines.shared.prewarm()
            }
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

// MARK: - Thread-Safe Concurrent Repo Progress & Rolling Speed Tracker

private final class RepoProgressTracker: @unchecked Sendable {
    struct Snapshot: Sendable {
        var fraction: Double
        var completed: Int64
        var total: Int64
        var bytesPerSecond: Double
    }

    private let lock = NSLock()
    private let baseTotalBytes: Int64
    private var fileWritten: [String: Int64] = [:]
    private var fileExpected: [String: Int64] = [:]
    private var speedSamples: [(time: TimeInterval, totalBytes: Int64)] = []
    private var lastReportAt: TimeInterval = 0

    init(totalExpectedBytes: Int64) {
        self.baseTotalBytes = max(1, totalExpectedBytes)
    }

    func update(fileKey: String, written: Int64, expected: Int64) -> Snapshot? {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            fileWritten[fileKey] = max(0, written)
            if expected > 0 {
                fileExpected[fileKey] = max(fileExpected[fileKey] ?? 0, expected)
            }
            let totalCompleted = fileWritten.values.reduce(Int64(0), +)
            let observedTotal = max(baseTotalBytes, totalCompleted)
            let isComplete = expected > 0 && written >= expected
            guard isComplete || (now - lastReportAt >= 0.15) else {
                return nil
            }
            lastReportAt = now
            let bps = recordSpeedLocked(now: now, totalBytes: totalCompleted)
            let fraction = min(1.0, max(0.0, Double(totalCompleted) / Double(observedTotal)))
            return Snapshot(fraction: fraction, completed: totalCompleted, total: observedTotal, bytesPerSecond: bps)
        }
    }

    func reset(fileKey: String) {
        lock.withLock {
            fileWritten.removeValue(forKey: fileKey)
            speedSamples.removeAll()
        }
    }

    func markCompleted(fileKey: String, bytes: Int64) -> Snapshot {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            let finalBytes = max(bytes, fileWritten[fileKey] ?? 0)
            fileWritten[fileKey] = finalBytes
            let totalCompleted = fileWritten.values.reduce(Int64(0), +)
            let observedTotal = max(baseTotalBytes, totalCompleted)
            let bps = recordSpeedLocked(now: now, totalBytes: totalCompleted)
            let fraction = min(1.0, max(0.0, Double(totalCompleted) / Double(observedTotal)))
            return Snapshot(fraction: fraction, completed: totalCompleted, total: observedTotal, bytesPerSecond: bps)
        }
    }

    private func recordSpeedLocked(now: TimeInterval, totalBytes: Int64) -> Double {
        speedSamples.append((now, totalBytes))
        let cutoff = now - 3.0
        while speedSamples.count > 2, speedSamples[0].time < cutoff {
            speedSamples.removeFirst()
        }
        guard let first = speedSamples.first, let last = speedSamples.last else { return 0 }
        let dt = last.time - first.time
        guard dt >= 0.25 else { return 0 }
        let delta = max(0, last.totalBytes - first.totalBytes)
        return Double(delta) / dt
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
    private var cancelRequested = false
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
                config.timeoutIntervalForRequest = 30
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
            guard !cancelRequested && !finished else { return nil }
            cancelRequested = true
            if downloadTask == nil {
                cancelledBeforeStart = true
                return nil
            }
            return downloadTask
        }
        guard let task else { return }
        task.cancel { [weak self, resumeDataFile] resumeData in
            if let resumeData, !resumeData.isEmpty {
                let parentDir = resumeDataFile.deletingLastPathComponent()
                if FileManager.default.fileExists(atPath: parentDir.path) {
                    try? resumeData.write(to: resumeDataFile, options: .atomic)
                }
            }
            self?.complete(.failure(CancellationError()))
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
            if isComplete || (now - lastProgressReportAt >= 0.12) {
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
            let handledByCancelClosure = lock.withLock { cancelRequested }
            if !handledByCancelClosure {
                complete(.failure(CancellationError()))
            }
            return
        }
        if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !resumeData.isEmpty {
            let parentDir = resumeDataFile.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parentDir.path) {
                try? resumeData.write(to: resumeDataFile, options: .atomic)
            }
        }
        complete(.failure(error))
    }
}
