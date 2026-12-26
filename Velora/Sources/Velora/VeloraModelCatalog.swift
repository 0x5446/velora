import Foundation

/// Selectable model download mirror (global HuggingFace, ModelScope China, or HF-Mirror).
public enum VeloraModelMirror: String, CaseIterable, Identifiable, Sendable, Codable {
    case huggingFace = "hf"
    case modelScope = "modelscope"
    case hfMirror = "hf_mirror"

    public var id: String { rawValue }

    public static let defaultsKey = "velora.models.mirror.v1"
    public static let endpointEnvKey = "VELORA_HF_ENDPOINT"
    public static let modelScopeEndpointEnvKey = "VELORA_MODELSCOPE_ENDPOINT"

    /// Mainland China IANA timezone identifiers used strictly offline to pick a fast
    /// initial download mirror with zero network calls or IP geolocation.
    public static let mainlandChinaTimeZoneIdentifiers: Set<String> = [
        "Asia/Shanghai",
        "Asia/Chongqing",
        "Asia/Chungking",
        "Asia/Harbin",
        "Asia/Urumqi",
        "Asia/Kashgar",
        "PRC",
    ]

    /// Selects the optimal initial download mirror using purely local system locale
    /// and timezone signals (zero network requests, zero IP geolocation).
    public static func recommendedDefault(
        regionIdentifier: String? = Locale.current.region?.identifier,
        timeZoneIdentifier: String = TimeZone.current.identifier
    ) -> VeloraModelMirror {
        if regionIdentifier?.uppercased() == "CN" {
            return .modelScope
        }
        if mainlandChinaTimeZoneIdentifiers.contains(timeZoneIdentifier) {
            return .modelScope
        }
        return .huggingFace
    }

    public func baseURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        switch self {
        case .modelScope:
            if let override = environment[Self.modelScopeEndpointEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty,
               let url = URL(string: override.hasSuffix("/") ? String(override.dropLast()) : override) {
                return url
            }
            return URL(string: "https://modelscope.cn")!
        case .huggingFace, .hfMirror:
            if let override = environment[Self.endpointEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty,
               let url = URL(string: override.hasSuffix("/") ? String(override.dropLast()) : override) {
                return url
            }
            return self == .huggingFace
                ? URL(string: "https://huggingface.co")!
                : URL(string: "https://hf-mirror.com")!
        }
    }
}

/// Stable identifiers for all downloadable on-device model bundles.
public enum VeloraModelID: String, CaseIterable, Identifiable, Sendable, Codable {
    case xasrStreaming = "xasr-streaming"
    case polish17B = "polish-1.7b"
    case polish4B = "polish-4b"
    case qwen3ASR06B = "qwen3-asr-0.6b"
    case qwen3ASR17B = "qwen3-asr-1.7b"

    public var id: String { rawValue }
}

public enum VeloraModelKind: String, Sendable, Codable {
    case asr
    case polisher
}

public enum VeloraModelSource: Equatable, Sendable {
    /// Single SHA-256 verified `.tar.bz2` archive (used by sherpa-onnx X-ASR).
    case tarBz2Archive(url: URL, sha256: String, expectedArchiveRoot: String)
    /// Multi-file HuggingFace repository resolved via `/api/models/{repoID}/tree/{revision}`.
    case huggingFaceRepo(repoID: String, revision: String)
}

/// Descriptor for one downloadable on-device model bundle.
public struct VeloraModelDescriptor: Identifiable, Equatable, Sendable {
    public var id: VeloraModelID
    public var kind: VeloraModelKind
    /// Target directory name inside `~/Library/Application Support/Velora/Models/`.
    public var directoryName: String
    public var approxSizeBytes: Int64
    /// Minimum free disk bytes required before starting download (includes staging safety margin).
    public var requiredDiskSpaceBytes: Int64
    public var source: VeloraModelSource
    /// Optional ModelScope repository ID (e.g. `mlx-community/Qwen3-ASR-1.7B-4bit`)
    /// used for high-speed Mainland China downloads when `.modelScope` is selected.
    public var modelScopeRepoID: String?
    public var minRecommendedRAMGB: Int

    public init(
        id: VeloraModelID,
        kind: VeloraModelKind,
        directoryName: String,
        approxSizeBytes: Int64,
        requiredDiskSpaceBytes: Int64,
        source: VeloraModelSource,
        modelScopeRepoID: String? = nil,
        minRecommendedRAMGB: Int
    ) {
        self.id = id
        self.kind = kind
        self.directoryName = directoryName
        self.approxSizeBytes = approxSizeBytes
        self.requiredDiskSpaceBytes = requiredDiskSpaceBytes
        self.source = source
        self.modelScopeRepoID = modelScopeRepoID
        self.minRecommendedRAMGB = minRecommendedRAMGB
    }
}

/// One remote file returned by the HuggingFace repo tree API.
public struct VeloraRemoteFile: Equatable, Sendable {
    public var path: String
    public var size: Int64
    /// Optional expected SHA-256 hex digest (present for all Git LFS files such as `.safetensors`).
    public var sha256: String?

    public init(path: String, size: Int64, sha256: String?) {
        self.path = path
        self.size = size
        self.sha256 = sha256
    }
}

public enum VeloraModelCatalogError: Error, Equatable, Sendable {
    case invalidTreePayload
    case unsafeRemotePath(String)
    case unsafeArchiveEntry(String)
}

/// Curated mutually-exclusive model tiers presented during onboarding.
public enum VeloraModelTier: String, CaseIterable, Identifiable, Sendable, Codable {
    case fast
    case flagship

    public var id: String { rawValue }

    public var models: [VeloraModelID] {
        switch self {
        case .fast:
            return [.xasrStreaming, .polish17B]
        case .flagship:
            return [.polish4B, .qwen3ASR17B]
        }
    }

    public var polishProfile: SpeculativePolishProfile {
        switch self {
        case .fast: return .fast
        case .flagship: return .quality
        }
    }

    public var prefersQwenASR: Bool {
        self == .flagship
    }

    public var totalApproxSizeBytes: Int64 {
        models.reduce(Int64(0)) { $0 + VeloraModelCatalog.descriptor(for: $1).approxSizeBytes }
    }

    public static func recommended(for recommendation: VeloraHardwareRecommendation) -> VeloraModelTier {
        recommendation.physicalMemoryGB >= 24 ? .flagship : .fast
    }
}

public enum VeloraModelCatalog {
    public static let xasrDirectoryName =
        "sherpa-onnx-x-asr-480ms-streaming-zipformer-transducer-zh-en-punct-int8-2026-06-05"
    public static let xasrRepoID = "0x5446/Velora-XASR-Streaming"
    public static let xasrArchiveSHA256 =
        "fa5f63d618e5a01526e275a358bb7772e403f84808a4769fba52cffd8160bf74"

    public static let allModels: [VeloraModelDescriptor] = [
        VeloraModelDescriptor(
            id: .xasrStreaming,
            kind: .asr,
            directoryName: xasrDirectoryName,
            approxSizeBytes: 170_000_000,
            requiredDiskSpaceBytes: 420_000_000,
            source: .huggingFaceRepo(
                repoID: xasrRepoID,
                revision: "main"
            ),
            modelScopeRepoID: "Frankee/Velora-XASR-Streaming",
            minRecommendedRAMGB: 8
        ),
        VeloraModelDescriptor(
            id: .polish17B,
            kind: .polisher,
            directoryName: SpeculativePolishProfile.fast.dedicatedDirectoryName,
            approxSizeBytes: 1_400_000_000,
            requiredDiskSpaceBytes: 2_500_000_000,
            source: .huggingFaceRepo(
                repoID: "0x5446/Velora-Polish-1.7B-v7.2-OSS-mlx-6bit",
                revision: "main"
            ),
            modelScopeRepoID: "Frankee/Velora-Polish-1.7B-v7.2-OSS-mlx-6bit",
            minRecommendedRAMGB: 8
        ),
        VeloraModelDescriptor(
            id: .polish4B,
            kind: .polisher,
            directoryName: SpeculativePolishProfile.quality.dedicatedDirectoryName,
            approxSizeBytes: 3_300_000_000,
            requiredDiskSpaceBytes: 5_200_000_000,
            source: .huggingFaceRepo(
                repoID: "0x5446/Velora-Polish-4B-v7.2-OSS-mlx-6bit",
                revision: "main"
            ),
            modelScopeRepoID: "Frankee/Velora-Polish-4B-v7.2-OSS-mlx-6bit",
            minRecommendedRAMGB: 24
        ),
        VeloraModelDescriptor(
            id: .qwen3ASR06B,
            kind: .asr,
            directoryName: "qwen3-asr-0.6b-8bit",
            approxSizeBytes: 1_010_000_000,
            requiredDiskSpaceBytes: 1_700_000_000,
            source: .huggingFaceRepo(
                repoID: "mlx-community/Qwen3-ASR-0.6B-8bit",
                revision: "main"
            ),
            modelScopeRepoID: "mlx-community/Qwen3-ASR-0.6B-8bit",
            minRecommendedRAMGB: 16
        ),
        VeloraModelDescriptor(
            id: .qwen3ASR17B,
            kind: .asr,
            directoryName: "qwen3-asr-1.7b-4bit",
            approxSizeBytes: 1_600_000_000,
            requiredDiskSpaceBytes: 2_600_000_000,
            source: .huggingFaceRepo(
                repoID: "mlx-community/Qwen3-ASR-1.7B-4bit",
                revision: "main"
            ),
            modelScopeRepoID: "mlx-community/Qwen3-ASR-1.7B-4bit",
            minRecommendedRAMGB: 24
        ),
    ]

    public static func descriptor(for id: VeloraModelID) -> VeloraModelDescriptor {
        allModels.first { $0.id == id }!
    }

    /// Progressive 2-step recommended bundle order:
    /// 1. Fast streaming X-ASR (~134 MB) so the user can start speaking right away.
    /// 2. RAM-matched local polisher (`polish4B` on >=24 GB, `polish17B` on <=16 GB).
    /// 3. Optional high-accuracy Qwen3-ASR when recommended for the Mac's RAM & language preset.
    public static func recommendedBundle(
        for recommendation: VeloraHardwareRecommendation
    ) -> [VeloraModelID] {
        var ids: [VeloraModelID] = [.xasrStreaming]
        ids.append(recommendation.polishProfile == .quality ? .polish4B : .polish17B)
        if recommendation.prefersQwenASR {
            ids.append(recommendation.physicalMemoryGB >= 24 ? .qwen3ASR17B : .qwen3ASR06B)
        }
        return ids
    }

    public static func treeAPIURL(
        repoID: String,
        revision: String = "main",
        mirror: VeloraModelMirror,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let base = mirror.baseURL(environment: environment)
        let raw = base
            .appendingPathComponent("api/models")
            .appendingPathComponent(repoID)
            .appendingPathComponent("tree")
            .appendingPathComponent(revision)
        var components = URLComponents(url: raw, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "recursive", value: "true")]
        return components?.url ?? raw
    }

    public static func resolveFileURL(
        repoID: String,
        revision: String = "main",
        filePath: String,
        mirror: VeloraModelMirror,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let base = mirror.baseURL(environment: environment)
        var url = base
            .appendingPathComponent(repoID)
            .appendingPathComponent("resolve")
            .appendingPathComponent(revision)
        for component in filePath.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        return url
    }

    public static func modelScopeTreeAPIURL(
        repoID: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let base = VeloraModelMirror.modelScope.baseURL(environment: environment)
        let raw = base
            .appendingPathComponent("api/v1/models")
            .appendingPathComponent(repoID)
            .appendingPathComponent("repo/files")
        var components = URLComponents(url: raw, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "Recursive", value: "True")]
        return components?.url ?? raw
    }

    /// Uses ModelScope's official `/api/v1/models/{repo}/repo?Revision=…&FilePath=…`
    /// endpoint so large LFS weights redirect directly to Alibaba Cloud OSS CDN
    /// (`cdn-lfs-cn-*.modelscope.cn`, supporting HTTP Range resume at full line speed).
    public static func modelScopeResolveFileURL(
        repoID: String,
        filePath: String,
        revision: String = "master",
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let base = VeloraModelMirror.modelScope.baseURL(environment: environment)
        let raw = base
            .appendingPathComponent("api/v1/models")
            .appendingPathComponent(repoID)
            .appendingPathComponent("repo")
        var components = URLComponents(url: raw, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "Revision", value: revision),
            URLQueryItem(name: "FilePath", value: filePath),
        ]
        return components?.url ?? raw
    }

    /// Parses the ModelScope `/api/v1/models/{repo}/repo/files?Recursive=True` JSON
    /// payload into downloadable model files with verified SHA-256 digests.
    public static func parseModelScopeTreeJSON(_ data: Data) throws -> [VeloraRemoteFile] {
        struct Envelope: Decodable {
            struct Payload: Decodable {
                struct Entry: Decodable {
                    var type: String
                    var path: String
                    var size: Int64?
                    var sha256: String?

                    enum CodingKeys: String, CodingKey {
                        case type = "Type"
                        case path = "Path"
                        case size = "Size"
                        case sha256 = "Sha256"
                    }
                }
                var files: [Entry]

                enum CodingKeys: String, CodingKey {
                    case files = "Files"
                }
            }
            var code: Int?
            var data: Payload?

            enum CodingKeys: String, CodingKey {
                case code = "Code"
                case data = "Data"
            }
        }

        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw VeloraModelCatalogError.invalidTreePayload
        }
        if let code = envelope.code, code != 200 {
            throw VeloraModelCatalogError.invalidTreePayload
        }
        guard let entries = envelope.data?.files else {
            throw VeloraModelCatalogError.invalidTreePayload
        }

        var files: [VeloraRemoteFile] = []
        for entry in entries where entry.type == "blob" {
            guard isValidRelativePath(entry.path) else {
                throw VeloraModelCatalogError.unsafeRemotePath(entry.path)
            }
            let baseName = (entry.path as NSString).lastPathComponent
            if baseName.hasPrefix(".") || baseName == "README.md" || baseName == "LICENSE" || baseName == "configuration.json" {
                continue
            }
            let size = entry.size ?? 0
            let rawSHA = entry.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let sha256 = (rawSHA?.count == 64 && rawSHA!.allSatisfy { $0.isHexDigit }) ? rawSHA : nil
            files.append(VeloraRemoteFile(path: entry.path, size: max(0, size), sha256: sha256))
        }
        return files.sorted { $0.path < $1.path }
    }

    /// Rejects absolute paths, path traversal (`..`), empty segments, and NUL bytes.
    public static func isValidRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasPrefix("\\"),
              !path.contains("\0"),
              !path.contains("\\") else {
            return false
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                return false
            }
        }
        return true
    }

    /// Parses the HuggingFace `/api/models/{repo}/tree/{rev}` JSON array into
    /// downloadable model files (skipping hidden metadata files like `.gitattributes`).
    public static func parseHuggingFaceTreeJSON(_ data: Data) throws -> [VeloraRemoteFile] {
        struct Entry: Decodable {
            struct LFS: Decodable {
                var oid: String?
                var size: Int64?
            }
            var type: String
            var path: String
            var size: Int64?
            var lfs: LFS?
        }

        let entries: [Entry]
        do {
            entries = try JSONDecoder().decode([Entry].self, from: data)
        } catch {
            throw VeloraModelCatalogError.invalidTreePayload
        }

        var files: [VeloraRemoteFile] = []
        for entry in entries where entry.type == "file" {
            guard isValidRelativePath(entry.path) else {
                throw VeloraModelCatalogError.unsafeRemotePath(entry.path)
            }
            let baseName = (entry.path as NSString).lastPathComponent
            if baseName.hasPrefix(".") || baseName == "README.md" || baseName == "LICENSE" {
                continue
            }
            let size = entry.lfs?.size ?? entry.size ?? 0
            let oid = entry.lfs?.oid?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let sha256 = (oid?.count == 64 && oid!.allSatisfy { $0.isHexDigit }) ? oid : nil
            files.append(VeloraRemoteFile(path: entry.path, size: max(0, size), sha256: sha256))
        }
        return files.sorted { $0.path < $1.path }
    }

    /// Pure-Swift generator for `xasr_bpe.vocab` from sherpa-onnx's `tokens.txt`
    /// so in-app downloaded X-ASR supports BPE hotword biasing with zero Python dependency.
    public static func generateXASRBPEVocab(fromTokensText tokensText: String) -> String {
        var lines: [String] = []
        tokensText.enumerateLines { raw, _ in
            let parts = raw.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let token = parts.first, !token.isEmpty else { return }
            lines.append("\(token)\t0.0")
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// Validates `tar -tvjf` verbose listing output before extraction:
    /// - Permits only regular files (`-`) and directories (`d`) — rejects symlinks (`l`),
    ///   hardlinks (`h`), devices (`b`/`c`), and FIFOs (`p`).
    /// - Rejects any entry whose path fails `isValidRelativePath`.
    public static func validateTarVerboseListing(_ listing: String) throws {
        var foundAnyEntry = false
        var validationError: Error?
        listing.enumerateLines { rawLine, stop in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }
            foundAnyEntry = true
            guard let modeChar = line.first, modeChar == "-" || modeChar == "d" else {
                validationError = VeloraModelCatalogError.unsafeArchiveEntry(line)
                stop = true
                return
            }
            // BSD `tar -tv` emits 8 metadata columns before the entry path:
            //   drwxr-xr-x  0 user group  0 Jun  5 2026 dir/file
            // GNU `tar -tv` emits 5 metadata columns before the entry path:
            //   drwxr-xr-x user/group 0 2026-06-05 12:00 dir/file
            // Splitting up to 8 tokens for BSD (or 5 for GNU ISO date) extracts the path reliably.
            let tokens = line.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            let rawPath: String
            if tokens.count >= 9 {
                rawPath = String(tokens[8])
            } else if tokens.count >= 6 {
                rawPath = String(tokens[5...].joined(separator: " "))
            } else {
                validationError = VeloraModelCatalogError.unsafeArchiveEntry(line)
                stop = true
                return
            }
            if rawPath.contains(" -> ") {
                validationError = VeloraModelCatalogError.unsafeArchiveEntry(line)
                stop = true
                return
            }
            var normalized = rawPath
            if normalized.hasPrefix("./") {
                normalized = String(normalized.dropFirst(2))
            }
            while normalized.hasSuffix("/") {
                normalized.removeLast()
            }
            // Skip lone "." root directory entry if present.
            if normalized.isEmpty || normalized == "." {
                return
            }
            if !isValidRelativePath(normalized) {
                validationError = VeloraModelCatalogError.unsafeArchiveEntry(rawPath)
                stop = true
            }
        }
        if let validationError {
            throw validationError
        }
        guard foundAnyEntry else {
            throw VeloraModelCatalogError.unsafeArchiveEntry("empty_archive")
        }
    }
}

/// Pure, zero-dependency PII redactor for local diagnostic bundles.
public enum VeloraDiagnosticRedactor {
    /// Replaces occurrences of the local user's home directory (and `/Users/<name>`)
    /// with `~` so exported diagnostic summaries, logs, and crash reports never leak
    /// the local macOS username.
    public static func redactHomePaths(
        _ text: String,
        homePath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        var result = text
        let normalizedHome = homePath.hasSuffix("/") ? String(homePath.dropLast()) : homePath
        if !normalizedHome.isEmpty && normalizedHome != "/" {
            result = result.replacingOccurrences(of: normalizedHome, with: "~")
            let resolved = URL(fileURLWithPath: normalizedHome).resolvingSymlinksInPath().path
            if !resolved.isEmpty && resolved != "/" && resolved != normalizedHome {
                result = result.replacingOccurrences(of: resolved, with: "~")
            }
        }
        // Also redact any other `/Users/<segment>` paths that may appear in macOS crash reports.
        if let regex = try? NSRegularExpression(pattern: #"/Users/[^/\s"'`<>()\[\],;:]+"#) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "~")
        }
        return result
    }
}
