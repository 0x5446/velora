import Foundation
import Testing
@testable import Velora

@Test("VeloraSemVer parses stable & prerelease versions and rejects malformed/signed inputs")
func semVerComparisonAndValidation() {
    #expect(VeloraSemVer("2.0") == VeloraSemVer(major: 2, minor: 0, patch: 0))
    #expect(VeloraSemVer("v2.1.3") == VeloraSemVer(major: 2, minor: 1, patch: 3))
    #expect(VeloraSemVer("2.0.1")! > VeloraSemVer("2.0")!)
    #expect(VeloraSemVer("2.10.0")! > VeloraSemVer("2.2.9")!)
    // Prerelease strictly precedes matching stable release.
    #expect(VeloraSemVer("2.1.0-beta.1")! < VeloraSemVer("2.1.0")!)
    #expect(VeloraSemVer("2.1.0-beta.2")! > VeloraSemVer("2.1.0-beta.1")!)
    // Malformed / negative / signed strings must be rejected.
    #expect(VeloraSemVer("-1.0.0") == nil)
    #expect(VeloraSemVer("+1.0.0") == nil)
    #expect(VeloraSemVer("2.0-") == nil)
    #expect(VeloraSemVer("not-a-version") == nil)
}

@Test("VeloraUpdateChecker enforces HTTPS host allowlist, skips prereleases for stable users, and rejects oversized XML")
func appcastParsingAndSecurity() throws {
    let xml = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
      <channel>
        <title>Velora Releases</title>
        <item>
          <title>Velora 2.0.0</title>
          <sparkle:shortVersionString>2.0.0</sparkle:shortVersionString>
          <enclosure url="https://github.com/0x5446/velora/releases/download/v2.0.0/Velora-2.0.0-arm64.dmg" type="application/octet-stream" />
        </item>
        <item>
          <title>Velora 2.1.0</title>
          <description>Faster Qwen3-ASR chunking and Japanese polish.</description>
          <link>https://github.com/0x5446/velora/releases/tag/v2.1.0</link>
          <enclosure url="https://github.com/0x5446/velora/releases/download/v2.1.0/Velora-2.1.0-arm64.dmg" sparkle:shortVersionString="2.1.0" type="application/octet-stream" />
        </item>
        <item>
          <title>Velora 2.2.0-beta.1</title>
          <sparkle:shortVersionString>2.2.0-beta.1</sparkle:shortVersionString>
          <enclosure url="https://github.com/0x5446/velora/releases/download/v2.2.0-beta.1/Velora-2.2.0-beta.1-arm64.dmg" type="application/octet-stream" />
        </item>
        <item>
          <title>Untrusted HTTPS host must be ignored</title>
          <sparkle:shortVersionString>9.9.9</sparkle:shortVersionString>
          <enclosure url="https://evil.example.com/Velora.dmg" type="application/octet-stream" />
        </item>
        <item>
          <title>Insecure HTTP item must be ignored</title>
          <sparkle:shortVersionString>8.8.8</sparkle:shortVersionString>
          <enclosure url="http://github.com/0x5446/velora/releases/download/v8.8.8/Velora.dmg" type="application/octet-stream" />
        </item>
      </channel>
    </rss>
    """
    let data = Data(xml.utf8)

    // Stable user on 2.0 gets 2.1.0 (skips 2.2.0-beta.1, ignores evil.example.com & http).
    let updateAvailable = try VeloraUpdateChecker.evaluate(appcastXMLData: data, currentVersionString: "2.0")
    guard case .updateAvailable(let current, let latest) = updateAvailable else {
        Issue.record("Expected .updateAvailable")
        return
    }
    #expect(current == VeloraSemVer(major: 2, minor: 0, patch: 0))
    #expect(latest.version == VeloraSemVer(major: 2, minor: 1, patch: 0))
    #expect(latest.downloadURL.absoluteString == "https://github.com/0x5446/velora/releases/download/v2.1.0/Velora-2.1.0-arm64.dmg")

    // Stable user on 2.1.0 is up to date (not pushed 2.2.0-beta.1).
    let upToDate = try VeloraUpdateChecker.evaluate(appcastXMLData: data, currentVersionString: "2.1.0")
    #expect(upToDate == .upToDate(current: VeloraSemVer(major: 2, minor: 1, patch: 0)))

    // Beta user on 2.1.0-beta.1 upgrades to stable 2.1.0 (or 2.2.0-beta.1).
    let betaUpgrade = try VeloraUpdateChecker.evaluate(appcastXMLData: data, currentVersionString: "2.1.0-beta.1")
    guard case .updateAvailable(_, let betaLatest) = betaUpgrade else {
        Issue.record("Expected beta user to see newer release")
        return
    }
    #expect(betaLatest.version == VeloraSemVer("2.2.0-beta.1"))

    // Oversized XML payload rejected.
    let huge = Data(repeating: 0x20, count: VeloraUpdateChecker.maxFeedBytes + 1)
    #expect(throws: VeloraUpdateCheckError.payloadTooLarge) {
        _ = try VeloraUpdateChecker.parseReleases(from: huge)
    }
}
