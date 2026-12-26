import Foundation
import Velora

struct MacLastInsertionRecord {
    var finalText: String
    var asrText: String
    var appliedEdits: [TextEdit]
    var targetBundleID: String?
    var mode: DictationMode
    var at: Date
}

struct MacPendingTranslationReview: Identifiable {
    let id = UUID()
    var sourceText: String
    var targetText: String
    var sourceLanguage: String
    var targetLanguage: String
    var modeSummary: String
    var latencyDetail: String
    var warnings: [String]
    var asrText: String
    var polishedText: String
    var sessionID: String
    var audioRef: String?
    /// Privacy verdict captured at release time (target field still focused).
    /// True → this utterance came from a password/blocked surface; the learning
    /// loop stays off through confirm even though the review panel is showing.
    var learnBlocked: Bool
    var appliedEdits: [TextEdit]
    var target: MacInsertionTarget?
    var composeObservability: MacComposeObservability
    /// The side the settings panel promises to insert on plain confirm
    /// (hotkey / ⌘⏎ / menu). The overlay buttons can still pick either side.
    var preferredSelection: MacTranslationReviewSelection = .target

    var sourceLanguageDisplayName: String {
        TranslationLanguageResolver.displayName(for: sourceLanguage)
    }

    var targetLanguageDisplayName: String {
        TranslationLanguageResolver.displayName(for: targetLanguage)
    }
}

/// Which single-language text to insert. Insertion is never bilingual
/// (product decision 2026-07-05); the bilingual view lives only in the overlay.
enum MacTranslationReviewSelection {
    case source
    case target

    var actionTitle: String {
        self == .source
            ? MacL10n.tr("overlay.translate.insert_source")
            : MacL10n.tr("overlay.translate.insert_target")
    }
}

struct MacComposeObservability: Sendable {
    var engine: String
    var durationMS: Int
    var warnings: [String]
    var contextSource: String
    var historyHitCount: Int

    var usedFallback: Bool {
        engine == "rules" || warnings.contains { warning in
            warning.contains("fallback") || warning.contains("llm_error") || warning.contains("_guard:")
        }
    }
}

/// Locally journaled correction pairs — the raw feed for Phase 2 memory
/// (hotword/glossary evolution). Result text stays on this machine, same
/// privacy tier as History; nothing here is ever logged or sent anywhere.
enum MacCorrectionJournal {
    static let didRecordNotification = Notification.Name("velora.correctionJournal.didRecord")

    static var journalFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Velora/corrections.jsonl")
    }

    static func recordIfEdited(
        review: MacPendingTranslationReview,
        editedSource: String,
        editedTarget: String,
        insertedSelection: MacTranslationReviewSelection
    ) {
        let sourceEdited = editedSource != review.sourceText
        let targetEdited = editedTarget != review.targetText
        guard sourceEdited || targetEdited else {
            return
        }

        var entry: [String: Any] = [
            "kind": "translate_review_edit",
            "at": ISO8601DateFormatter().string(from: Date()),
            "language_pair": "\(review.sourceLanguage)-\(review.targetLanguage)",
            "inserted": insertedSelection == .source ? "source" : "target",
        ]
        if sourceEdited {
            entry["source_before"] = review.sourceText
            entry["source_after"] = editedSource
        }
        if targetEdited {
            entry["target_before"] = review.targetText
            entry["target_after"] = editedTarget
        }
        append(entry)
    }

    static func recordRetryRedictation(
        previous: MacLastInsertionRecord,
        newASRText: String,
        similarity: Double
    ) {
        append([
            "kind": "retry_redictation",
            "at": ISO8601DateFormatter().string(from: Date()),
            "mode": previous.mode.rawValue,
            "similarity": (similarity * 100).rounded() / 100,
            "previous_asr": previous.asrText,
            "previous_final": previous.finalText,
            "new_asr": newASRText,
            "applied_edits": previous.appliedEdits.map { ["from": $0.from, "to": $0.to, "reason": $0.reason] },
        ])
    }

    static func recordUndoAfterInsert(
        record: MacLastInsertionRecord,
        secondsAfterInsert: TimeInterval
    ) {
        append([
            "kind": "undo_after_insert",
            "at": ISO8601DateFormatter().string(from: Date()),
            "mode": record.mode.rawValue,
            "seconds_after_insert": (secondsAfterInsert * 10).rounded() / 10,
            "final_text": record.finalText,
            "asr_text": record.asrText,
            "applied_edits": record.appliedEdits.map { ["from": $0.from, "to": $0.to, "reason": $0.reason] },
        ])
    }

    /// Every successful insertion becomes one corpus row carrying the full
    /// (asr → polished → final) triple. Observer-produced `post_insert_edit`
    /// rows join on `session_id` to complete the user-final leg — together
    /// they are the fine-tune dataset (docs/LEARNING_PIPELINE.md).
    static func recordInsertion(
        sessionID: String,
        mode: DictationMode,
        asrText: String,
        polishedText: String,
        finalText: String,
        appliedEdits: [TextEdit],
        targetBundleID: String?,
        language: String,
        audioRef: String?,
        composeObservability: MacComposeObservability? = nil
    ) {
        // Privacy is enforced by the caller's unified gate (focusedBlockReason
        // at release time); the learning master switch is enforced in append.
        var entry: [String: Any] = [
            "kind": "insertion",
            "at": ISO8601DateFormatter().string(from: Date()),
            "session_id": sessionID,
            "mode": mode.rawValue,
            "lang": language,
            "app_bundle": targetBundleID ?? "",
            "asr_text": asrText,
            "polished_text": polishedText,
            "final_text": finalText,
            "llm_edits": appliedEdits.map { ["from": $0.from, "to": $0.to, "reason": $0.reason] },
            "audio_ref": audioRef ?? NSNull(),
        ]
        if let composeObservability {
            entry["compose_engine"] = composeObservability.engine
            entry["compose_duration_ms"] = composeObservability.durationMS
            entry["compose_fallback"] = composeObservability.usedFallback
            entry["compose_warnings"] = composeObservability.warnings
            entry["context_source"] = composeObservability.contextSource
            entry["correction_history_hit_count"] = composeObservability.historyHitCount
        }
        append(entry)
    }

    static func recordABChoice(
        sessionID: String,
        winner: MacABSide,
        firstFinishedSide: MacABSide,
        insertedText: String,
        candidateA: MacABComparisonCandidate,
        candidateB: MacABComparisonCandidate,
        targetBundleID: String?,
        language: String,
        audioRef: String?
    ) {
        append([
            "kind": "ab_asr_choice",
            "at": ISO8601DateFormatter().string(from: Date()),
            "session_id": sessionID,
            "winner": winner.rawValue,
            "first_finished_side": firstFinishedSide.rawValue,
            "lang": language,
            "app_bundle": targetBundleID ?? "",
            "audio_ref": audioRef ?? NSNull(),
            "inserted_text": insertedText,
            "track_a": [
                "engine": candidateA.side.rawValue,
                "asr_text": candidateA.asrText,
                "polished_text": candidateA.polishedText,
                "asr_ms": candidateA.asrMS,
                "polish_ms": candidateA.polishMS,
                "total_ms": candidateA.totalMS,
                "draft_tag": candidateA.draftTag,
                "warnings": candidateA.warnings,
            ] as [String: Any],
            "track_b": [
                "engine": candidateB.side.rawValue,
                "asr_text": candidateB.asrText,
                "polished_text": candidateB.polishedText,
                "asr_ms": candidateB.asrMS,
                "polish_ms": candidateB.polishMS,
                "total_ms": candidateB.totalMS,
                "draft_tag": candidateB.draftTag,
                "warnings": candidateB.warnings,
            ] as [String: Any],
        ])
    }

    static func recordPostInsertEdit(
        sessionID: String,
        mode: DictationMode,
        language: String,
        appBundle: String,
        insertedText: String,
        finalSpan: String,
        analysis: VeloraEditAnalysis,
        windowMS: Int,
        terminatedBy: String,
        anchorMethod: String
    ) {
        // Master switch enforced in append.
        append([
            "kind": "post_insert_edit",
            "at": ISO8601DateFormatter().string(from: Date()),
            "session_id": sessionID,
            "mode": mode.rawValue,
            "lang": language,
            "app_bundle": appBundle,
            "inserted_text": insertedText,
            "user_final_span": finalSpan,
            "similarity": (analysis.similarity * 100).rounded() / 100,
            "is_rewrite": analysis.isRewrite,
            "edit_blocks": analysis.blocks.map {
                [
                    "type": $0.kind.rawValue,
                    "before": $0.before,
                    "after": $0.after,
                    "pinyin_distance": $0.pinyinDistance,
                ] as [String: Any]
            },
            "window_ms": windowMS,
            "terminated_by": terminatedBy,
            "anchor_method": anchorMethod,
        ])
    }

    private static func append(_ entry: [String: Any]) {
        // Single master-switch chokepoint for EVERY learning write (edit,
        // retry, undo, insertion, post-insert). Turning learning off stops all
        // journaling immediately, including the legacy translate/retry/undo
        // entries that predate the setting.
        guard MacLearningSettings.learningEnabled else {
            return
        }
        guard let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return
        }
        let folder = directory.appendingPathComponent("Velora", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("corrections.jsonl")
        guard let data = try? JSONSerialization.data(withJSONObject: entry),
              let line = String(data: data, encoding: .utf8) else {
            return
        }
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data((line + "\n").utf8))
        } else {
            try? Data((line + "\n").utf8).write(to: file)
        }
        Task { @MainActor in
            NotificationCenter.default.post(name: Self.didRecordNotification, object: nil)
        }
    }
}

