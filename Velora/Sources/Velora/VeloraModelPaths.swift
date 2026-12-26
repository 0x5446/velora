import Foundation

/// Unified on-device model storage locator shared by all Velora engines
/// (X-ASR, Qwen3-ASR, MLX Polisher, and legacy SenseVoice).
///
/// Priority order:
/// 1. `VELORA_MODELS_DIR` (explicit models directory override)
/// 2. `VELORA_SENSEVOICE_ROOT/Models` (legacy workspace root override)
/// 3. `~/Library/Application Support/Velora/Models` (canonical consumer install dir)
/// 4. `<cwd>/Models` (developer checkout convenience)
/// 5. `~/workspace/velora/Models` (legacy developer fallback)
public enum VeloraModelPaths {
    public static let modelsDirEnvKey = "VELORA_MODELS_DIR"
    public static let legacyRootEnvKey = "VELORA_SENSEVOICE_ROOT"

    /// Canonical user-writable directory where the in-app downloader installs models.
    public static func applicationSupportModelsDirectory(
        home: String = NSHomeDirectory()
    ) -> URL {
        URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Application Support/Velora/Models", isDirectory: true)
    }

    /// Hidden staging directory under Application Support used for atomic resumable downloads.
    public static func stagingDirectory(
        home: String = NSHomeDirectory()
    ) -> URL {
        applicationSupportModelsDirectory(home: home)
            .appendingPathComponent(".staging", isDirectory: true)
    }

    /// Explicit environment-scoped model directories, or `nil` when no explicit root override
    /// is configured. Used by checks that must stay isolated from host installs in tests.
    public static func explicitModelDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL]? {
        var explicit: [URL] = []
        if let raw = environment[modelsDirEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            explicit.append(URL(fileURLWithPath: raw, isDirectory: true))
        }
        if let root = environment[legacyRootEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !root.isEmpty {
            explicit.append(
                URL(fileURLWithPath: root, isDirectory: true)
                    .appendingPathComponent("Models", isDirectory: true)
            )
        }
        return explicit.isEmpty ? nil : deduplicated(explicit)
    }

    /// Full ordered list of `Models/` directories searched for installed model assets.
    public static func modelSearchDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory(),
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> [URL] {
        var dirs: [URL] = []
        if let explicit = explicitModelDirectories(environment: environment) {
            dirs.append(contentsOf: explicit)
        }
        dirs.append(applicationSupportModelsDirectory(home: home))
        if !currentDirectory.isEmpty {
            dirs.append(
                URL(fileURLWithPath: currentDirectory, isDirectory: true)
                    .appendingPathComponent("Models", isDirectory: true)
            )
        }
        dirs.append(
            URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent("workspace/velora/Models", isDirectory: true)
        )
        return deduplicated(dirs)
    }

    /// Resolves candidate subdirectories for `names` across all model search directories.
    public static func candidateSubdirectories(
        names: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory(),
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> [URL] {
        let roots = modelSearchDirectories(
            environment: environment,
            home: home,
            currentDirectory: currentDirectory
        )
        var candidates: [URL] = []
        for root in roots {
            for name in names {
                candidates.append(root.appendingPathComponent(name, isDirectory: true))
            }
        }
        return candidates
    }

    private static func deduplicated(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls {
            let key = url.standardizedFileURL.path
            if seen.insert(key).inserted {
                result.append(url)
            }
        }
        return result
    }
}
