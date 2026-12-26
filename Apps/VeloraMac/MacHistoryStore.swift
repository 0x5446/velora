import AppKit
import Foundation
import Velora

struct MacHistoryEntry: Identifiable, Equatable, Sendable {
    var id: String
    var sessionID: String
    var timestamp: Date
    var mode: String
    var language: String
    var appBundle: String
    var appCategory: VeloraAppCategory
    var asrText: String
    var polishedText: String
    var finalText: String
    var userEditedText: String?
    var engine: String
    var durationMS: Int?

    var appDisplayName: String {
        guard !appBundle.isEmpty else { return MacL10n.tr("history.local_app") }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appBundle) {
            return FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "")
        }
        return appBundle.split(separator: ".").last.map(String.init) ?? appBundle
    }

    var modeLabel: String {
        switch mode {
        case "translate": return MacL10n.tr("mode.translate")
        case "command": return MacL10n.tr("mode.command")
        default: return MacL10n.tr("mode.dictate")
        }
    }

    var hasRawDiff: Bool {
        let raw = asrText.trimmingCharacters(in: .whitespacesAndNewlines)
        let out = (polishedText.isEmpty ? finalText : polishedText).trimmingCharacters(in: .whitespacesAndNewlines)
        return !raw.isEmpty && raw != out
    }
}

struct MacUsageStats: Equatable, Sendable {
    var todayCount: Int = 0
    var totalCount: Int = 0
    var totalCharacters: Int = 0
    var estimatedMinutesSaved: Int = 0
}

@MainActor
final class MacHistoryStore: ObservableObject {
    @Published private(set) var entries: [MacHistoryEntry] = []
    @Published private(set) var stats = MacUsageStats()

    func refresh() {
        let overrides = MacAppStyleStore.shared.categoryMap()
        guard let url = MacCorrectionJournal.journalFileURL,
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            entries = []
            stats = MacUsageStats()
            return
        }

        let iso = ISO8601DateFormatter()
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var postEditsBySession: [String: String] = [:]
        var rawInsertions: [[String: Any]] = []

        for line in content.split(whereSeparator: \.isNewline) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let kind = obj["kind"] as? String else {
                continue
            }
            if kind == "insertion" {
                rawInsertions.append(obj)
            } else if kind == "post_insert_edit",
                      let sid = obj["session_id"] as? String,
                      let span = obj["user_final_span"] as? String,
                      !span.isEmpty {
                postEditsBySession[sid] = span
            }
        }

        var parsed: [MacHistoryEntry] = []
        parsed.reserveCapacity(rawInsertions.count)
        for (idx, obj) in rawInsertions.enumerated() {
            let sid = (obj["session_id"] as? String) ?? "row-\(idx)"
            let atStr = (obj["at"] as? String) ?? ""
            let date = isoFrac.date(from: atStr) ?? iso.date(from: atStr) ?? Date.distantPast
            let mode = (obj["mode"] as? String) ?? "input"
            let lang = (obj["lang"] as? String) ?? ""
            let bundle = (obj["app_bundle"] as? String) ?? ""
            let asr = (obj["asr_text"] as? String) ?? ""
            let polished = (obj["polished_text"] as? String) ?? ""
            let finalText = (obj["final_text"] as? String) ?? polished
            guard !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            let engine = (obj["compose_engine"] as? String) ?? ""
            let duration = obj["compose_duration_ms"] as? Int
            let cat = VeloraAppCategoryClassifier.classify(bundleIdentifier: bundle, overrides: overrides)
            parsed.append(
                MacHistoryEntry(
                    id: "\(sid)-\(idx)",
                    sessionID: sid,
                    timestamp: date,
                    mode: mode,
                    language: lang,
                    appBundle: bundle,
                    appCategory: cat,
                    asrText: asr,
                    polishedText: polished,
                    finalText: finalText,
                    userEditedText: postEditsBySession[sid],
                    engine: engine,
                    durationMS: duration
                )
            )
        }

        parsed.sort { $0.timestamp > $1.timestamp }
        entries = Array(parsed.prefix(300))

        let calendar = Calendar.current
        let todayCount = parsed.filter { calendar.isDateInToday($0.timestamp) }.count
        let totalChars = parsed.reduce(0) { $0 + $1.finalText.count }
        // Conservative productivity estimate: ~50 chars/min typing vs ~170 chars/min dictating
        // => ~0.014 minutes saved per character.
        let minutesSaved = max(0, Int((Double(totalChars) * 0.014).rounded()))
        stats = MacUsageStats(
            todayCount: todayCount,
            totalCount: parsed.count,
            totalCharacters: totalChars,
            estimatedMinutesSaved: minutesSaved
        )
    }

    func deleteEntry(_ entry: MacHistoryEntry) {
        guard let url = MacCorrectionJournal.journalFileURL,
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return
        }
        let remaining = content
            .split(whereSeparator: \.isNewline)
            .filter { line in
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let sid = obj["session_id"] as? String else {
                    return true
                }
                return sid != entry.sessionID
            }
        let rewritten = remaining.isEmpty ? "" : remaining.joined(separator: "\n") + "\n"
        try? Data(rewritten.utf8).write(to: url, options: .atomic)
        refresh()
    }

    func clearAllHistory() {
        guard let url = MacCorrectionJournal.journalFileURL else { return }
        try? Data().write(to: url, options: .atomic)
        refresh()
    }
}
