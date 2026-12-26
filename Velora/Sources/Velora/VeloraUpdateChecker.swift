import Foundation

/// Semantic version parsed from `CFBundleShortVersionString` or Sparkle appcast feeds.
public struct VeloraSemVer: Comparable, Equatable, Sendable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int
    /// Optional SemVer 2.0 prerelease tag (e.g. `"beta.1"`). `nil` indicates a stable release.
    public var prerelease: String?

    public init(major: Int, minor: Int = 0, patch: Int = 0, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        let cleanedPre = prerelease?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.prerelease = (cleanedPre?.isEmpty == false) ? cleanedPre : nil
    }

    public init?(_ raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard let first = trimmed.first, first.isASCII && first.isNumber else {
            return nil
        }
        // Strip build metadata (+...) before splitting prerelease (-...).
        let withoutBuild = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        let hyphenParts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = String(hyphenParts[0])
        let pre: String? = hyphenParts.count > 1 ? String(hyphenParts[1]) : nil
        if let pre, pre.isEmpty {
            return nil
        }

        let segments = core.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(segments.count) else { return nil }
        var nums: [Int] = []
        for seg in segments {
            guard !seg.isEmpty, seg.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(seg) else {
                return nil
            }
            nums.append(n)
        }
        self.major = nums[0]
        self.minor = nums.count > 1 ? nums[1] : 0
        self.patch = nums.count > 2 ? nums[2] : 0
        self.prerelease = pre
    }

    public var description: String {
        if let prerelease {
            return "\(major).\(minor).\(patch)-\(prerelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: VeloraSemVer, rhs: VeloraSemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        // Per SemVer 2.0: a prerelease version has lower precedence than the matching stable release.
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (let lp?, let rp?):
            return lp.compare(rp, options: .numeric) == .orderedAscending
        }
    }
}

/// One release entry parsed from a Sparkle-compatible RSS `appcast.xml`.
public struct VeloraAppcastRelease: Equatable, Sendable {
    public var version: VeloraSemVer
    public var versionString: String
    public var downloadURL: URL
    public var releaseNotesURL: URL?
    public var summary: String?

    public init(
        version: VeloraSemVer,
        versionString: String,
        downloadURL: URL,
        releaseNotesURL: URL? = nil,
        summary: String? = nil
    ) {
        self.version = version
        self.versionString = versionString
        self.downloadURL = downloadURL
        self.releaseNotesURL = releaseNotesURL
        self.summary = summary
    }
}

public enum VeloraUpdateCheckResult: Equatable, Sendable {
    case upToDate(current: VeloraSemVer)
    case updateAvailable(current: VeloraSemVer, latest: VeloraAppcastRelease)
}

public enum VeloraUpdateCheckError: Error, Equatable, Sendable {
    case invalidFeedURL
    case httpStatus(Int)
    case payloadTooLarge
    case invalidAppcastXML
    case noValidReleaseEntries
}

/// Manual-only, zero-telemetry Sparkle-compatible `appcast.xml` update checker.
///
/// Velora NEVER phones home in the background. Network requests occur strictly
/// when the user explicitly clicks "Check for Updates…".
public enum VeloraUpdateChecker {
    public static let defaultFeedURL = URL(string: "https://github.com/0x5446/velora/releases/latest/download/appcast.xml")!
    public static let releasesPageURL = URL(string: "https://github.com/0x5446/velora/releases")!
    public static let maxFeedBytes = 1_048_576

    public static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "velora.novabox.ai",
    ]

    /// Parses a Sparkle-compatible RSS `appcast.xml` payload and returns all valid
    /// allowlisted HTTPS release entries sorted newest-first.
    public static func parseReleases(from xmlData: Data) throws -> [VeloraAppcastRelease] {
        guard xmlData.count <= maxFeedBytes else {
            throw VeloraUpdateCheckError.payloadTooLarge
        }
        let delegate = AppcastXMLParserDelegate()
        let parser = XMLParser(data: xmlData)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else {
            throw VeloraUpdateCheckError.invalidAppcastXML
        }
        guard !delegate.releases.isEmpty else {
            throw VeloraUpdateCheckError.noValidReleaseEntries
        }
        return delegate.releases.sorted { $0.version > $1.version }
    }

    /// Evaluates an already-fetched appcast payload against `currentVersionString`.
    /// Stable installs skip prerelease entries unless `includePrereleases` is true.
    public static func evaluate(
        appcastXMLData: Data,
        currentVersionString: String,
        includePrereleases: Bool = false
    ) throws -> VeloraUpdateCheckResult {
        let current = VeloraSemVer(currentVersionString) ?? VeloraSemVer(major: 2, minor: 0, patch: 0)
        let allowPre = includePrereleases || current.prerelease != nil
        let releases = try parseReleases(from: appcastXMLData)
        let eligible = releases.filter { allowPre || $0.version.prerelease == nil }
        guard let latest = eligible.first else {
            return .upToDate(current: current)
        }
        if latest.version > current {
            return .updateAvailable(current: current, latest: latest)
        }
        return .upToDate(current: current)
    }

    /// Fetches `feedURL` on explicit user request and compares with `currentVersionString`.
    public static func checkNow(
        currentVersionString: String,
        feedURL: URL = defaultFeedURL
    ) async throws -> VeloraUpdateCheckResult {
        guard validatedHTTPSURL(feedURL.absoluteString) != nil else {
            throw VeloraUpdateCheckError.invalidFeedURL
        }
        var request = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Velora/\(currentVersionString) (macOS)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw VeloraUpdateCheckError.httpStatus(http.statusCode)
        }
        guard data.count <= maxFeedBytes else {
            throw VeloraUpdateCheckError.payloadTooLarge
        }
        return try evaluate(appcastXMLData: data, currentVersionString: currentVersionString)
    }

    public static func validatedHTTPSURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedDownloadHosts.contains(host) else {
            return nil
        }
        return url
    }
}

private final class AppcastXMLParserDelegate: NSObject, XMLParserDelegate {
    var releases: [VeloraAppcastRelease] = []

    private var insideItem = false
    private var currentText = ""

    private var itemVersionString: String?
    private var itemDownloadURL: URL?
    private var itemReleaseNotesURL: URL?
    private var itemSummary: String?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = elementName.lowercased()
        currentText = ""

        if name == "item" {
            insideItem = true
            itemVersionString = nil
            itemDownloadURL = nil
            itemReleaseNotesURL = nil
            itemSummary = nil
        } else if insideItem && name == "enclosure" {
            if let url = VeloraUpdateChecker.validatedHTTPSURL(attributeDict["url"]) {
                itemDownloadURL = url
            }
            if let shortVer = attributeDict["sparkle:shortVersionString"] ?? attributeDict["shortVersionString"],
               !shortVer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                itemVersionString = shortVer.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if itemVersionString == nil,
                      let ver = attributeDict["sparkle:version"] ?? attributeDict["version"],
                      !ver.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                itemVersionString = ver.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideItem else { return }
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = elementName.lowercased()
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if insideItem {
            switch name {
            case "sparkle:shortversionstring", "shortversionstring":
                if !trimmed.isEmpty { itemVersionString = trimmed }
            case "sparkle:version":
                if itemVersionString == nil && !trimmed.isEmpty { itemVersionString = trimmed }
            case "sparkle:releasenoteslink", "link":
                if let url = VeloraUpdateChecker.validatedHTTPSURL(trimmed) {
                    itemReleaseNotesURL = url
                }
            case "description":
                if !trimmed.isEmpty { itemSummary = trimmed }
            case "item":
                if let verStr = itemVersionString,
                   let semver = VeloraSemVer(verStr),
                   let downloadURL = itemDownloadURL ?? itemReleaseNotesURL {
                    releases.append(
                        VeloraAppcastRelease(
                            version: semver,
                            versionString: verStr,
                            downloadURL: downloadURL,
                            releaseNotesURL: itemReleaseNotesURL,
                            summary: itemSummary
                        )
                    )
                }
                insideItem = false
            default:
                break
            }
        }
        currentText = ""
    }
}
