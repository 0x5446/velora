import AppKit
import SwiftUI
import Velora

@MainActor
final class MacTranslationReviewPanelModel: ObservableObject {
    @Published var review: MacPendingTranslationReview?
    @Published var editedSource = ""
    @Published var editedTarget = ""
    @Published var isAwaitingInitialTranslation = false
    @Published var isRetranslating = false
    @Published var retranslateIssue = ""
    var onConfirm: ((MacTranslationReviewSelection) -> Void)?
    var onCancel: (() -> Void)?
    var onRetranslate: (() -> Void)?
    var onSwapLanguages: (() -> Void)?
    private var autoRetranslateTask: Task<Void, Never>?
    /// Last source text an AUTO retranslate fired for: stops the debounce
    /// from re-firing on the same text (including after a failed attempt —
    /// the user has to touch the source again to retry automatically).
    private var lastAutoRetranslatedSource: String?

    var sourceWasEdited: Bool {
        guard let review else {
            return false
        }
        return editedSource != review.sourceText
    }

    func resetTransients() {
        autoRetranslateTask?.cancel()
        autoRetranslateTask = nil
        lastAutoRetranslatedSource = nil
    }

    /// Editing the source is a request for a fresh translation — don't make
    /// the user hunt for the button. Debounced so it fires once, after
    /// typing pauses, never mid-edit and never while a retranslate runs.
    func sourceEditDidChange() {
        autoRetranslateTask?.cancel()
        guard sourceWasEdited, !isRetranslating else {
            return
        }
        let snapshot = editedSource
        guard snapshot != lastAutoRetranslatedSource,
              !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        autoRetranslateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !Task.isCancelled else {
                return
            }
            guard self.sourceWasEdited, !self.isRetranslating,
                  self.editedSource == snapshot,
                  snapshot != self.lastAutoRetranslatedSource else {
                return
            }
            self.lastAutoRetranslatedSource = snapshot
            self.onRetranslate?()
        }
    }
}

/// Borderless non-activating panels refuse key status by default; the overlay
/// hosts editable text, so it must be able to take keyboard focus without
/// activating the app (the target app keeps frontmost status for re-insertion).
final class MacKeyableReviewPanel: NSPanel {
    override var canBecomeKey: Bool {
        true
    }
}

@MainActor
final class MacTranslationReviewPanelController {
    private let model = MacTranslationReviewPanelModel()
    private lazy var panel: NSPanel = makePanel()

    init(
        onConfirm: @escaping (MacTranslationReviewSelection) -> Void,
        onCancel: @escaping () -> Void,
        onRetranslate: @escaping () -> Void,
        onSwapLanguages: @escaping () -> Void = {}
    ) {
        model.onConfirm = onConfirm
        model.onCancel = onCancel
        model.onRetranslate = onRetranslate
        model.onSwapLanguages = onSwapLanguages
    }

    var editedSource: String {
        model.editedSource
    }

    var editedTarget: String {
        model.editedTarget
    }

    var isAwaitingInitialTranslation: Bool {
        model.isAwaitingInitialTranslation
    }

    func editedText(for selection: MacTranslationReviewSelection) -> String {
        selection == .source ? model.editedSource : model.editedTarget
    }

    func show(_ review: MacPendingTranslationReview, awaitingInitialTranslation: Bool = false) {
        model.review = review
        model.resetTransients()
        model.editedSource = review.sourceText
        model.editedTarget = review.targetText
        model.isAwaitingInitialTranslation = awaitingInitialTranslation
        model.isRetranslating = awaitingInitialTranslation
        model.retranslateIssue = ""
        positionPanel()
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func hide() {
        panel.orderOut(nil)
    }

    func applyInitialTranslation(_ text: String) {
        model.editedTarget = text
        model.isAwaitingInitialTranslation = false
        model.isRetranslating = false
        model.retranslateIssue = ""
        if model.sourceWasEdited {
            model.sourceEditDidChange()
        }
    }

    /// Streams incremental target text into the card during Step 2 / re-translate.
    func updateStreamingTarget(_ text: String) {
        model.editedTarget = text
        if !text.isEmpty {
            model.isAwaitingInitialTranslation = false
        }
    }

    func updateReviewMetadata(_ review: MacPendingTranslationReview) {
        model.review = review
    }

    func finishInitialTranslationWithError(_ message: String) {
        model.isAwaitingInitialTranslation = false
        model.isRetranslating = false
        model.retranslateIssue = message
    }

    func updateTarget(_ text: String) {
        model.editedTarget = text
        model.isAwaitingInitialTranslation = false
        model.retranslateIssue = ""
    }

    func setRetranslating(_ retranslating: Bool) {
        model.isRetranslating = retranslating
    }

    func showRetranslateIssue(_ message: String) {
        model.retranslateIssue = message
    }

    private func makePanel() -> NSPanel {
        let panel = MacKeyableReviewPanel(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Shadow is drawn by the card itself via .veloraCard(...); a window
        // shadow would double up and show the transparent canvas rectangle.
        panel.hasShadow = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.contentView = NSHostingView(rootView: MacTranslationReviewPanelView(model: model))
        return panel
    }

    private func positionPanel() {
        guard let screen = NSScreen.main else {
            return
        }

        let frame = screen.visibleFrame
        let size = panel.frame.size
        let origin = NSPoint(
            x: frame.midX - size.width / 2,
            // 56 keeps the visible card at the old minY+96 spot now that the
            // window carries a 40pt transparent shadow margin below the card.
            y: frame.minY + 56
        )
        panel.setFrameOrigin(origin)
    }
}

struct MacTranslationReviewPanelView: View {
    @ObservedObject var model: MacTranslationReviewPanelModel
    @FocusState private var focusedField: Field?

    enum Field {
        case source
        case target
    }

    var body: some View {
        if let review = model.review {
            VStack(alignment: .leading, spacing: 10) {
                header(review)
                sourceSection(review)
                targetSection(review)
                footer
            }
            .padding(16)
            .frame(width: 600)
            .veloraCard(radius: VeloraRadius.large, elevation: .high)
            // Transparent margin so the card's shadow can fade out naturally.
            // Without it the window is exactly card-sized and the shadow gets
            // clipped into the four rounded-corner notches, leaving
            // square-edged shadow remnants at each corner.
            .padding(40)
            .onAppear {
                focusedField = .target
            }
        }
    }

    private func header(_ review: MacPendingTranslationReview) -> some View {
        HStack(spacing: 8) {
            Text(MacL10n.tr("overlay.translate.title"))
                .font(VeloraFont.heading(13))
                .foregroundStyle(Color.veloraInkPrimary)
            Text(review.modeSummary)
                .font(VeloraFont.caption(11, weight: .medium))
                .foregroundStyle(Color.veloraInkSecondary)
            Button {
                model.onSwapLanguages?()
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.veloraInkPrimary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(model.isRetranslating)
            .help(MacL10n.tr("overlay.translate.swap_help"))
            .accessibilityLabel(MacL10n.tr("overlay.translate.swap_label"))
            if !review.warnings.isEmpty {
                Text("⚠︎ \(review.warnings.joined(separator: " · "))")
                    .font(VeloraFont.caption(10, weight: .medium))
                    .foregroundStyle(Color.veloraAccent)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                model.onCancel?()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(MacL10n.tr("common.cancel"))
        }
    }

    private func sourceSection(_ review: MacPendingTranslationReview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(MacL10n.tr("overlay.translate.source_header", review.sourceLanguageDisplayName))
                    .font(VeloraFont.caption(11, weight: .semibold))
                    .foregroundStyle(Color.veloraInkSecondary)
                if model.isRetranslating {
                    ProgressView()
                        .controlSize(.small)
                } else if model.sourceWasEdited || model.editedTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        model.onRetranslate?()
                    } label: {
                        Label(MacL10n.tr("overlay.translate.retranslate"), systemImage: "arrow.triangle.2.circlepath")
                            .font(VeloraFont.caption(11, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("r", modifiers: .command)
                }
                if !model.retranslateIssue.isEmpty {
                    Text(model.retranslateIssue)
                        .font(VeloraFont.caption(10))
                        .foregroundStyle(Color.veloraAccent)
                        .lineLimit(1)
                }
                Spacer()
            }

            TextEditor(text: $model.editedSource)
                .font(VeloraFont.body(13))
                .lineSpacing(2)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: Self.editorHeight(for: model.editedSource, min: 96, max: 180))
                .veloraTextEditorStyle(isFocused: focusedField == .source)
                .focused($focusedField, equals: .source)
                .onChange(of: model.editedSource) { _, _ in
                    model.sourceEditDidChange()
                }
        }
    }

    private func targetSection(_ review: MacPendingTranslationReview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(MacL10n.tr("overlay.translate.target_header", review.targetLanguageDisplayName))
                    .font(VeloraFont.caption(11, weight: .semibold))
                    .foregroundStyle(Color.veloraInkSecondary)
                Text(MacL10n.tr("overlay.translate.editable_hint"))
                    .font(VeloraFont.caption(10))
                    .foregroundStyle(Color.veloraInkSecondary.opacity(0.7))
                Spacer()
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $model.editedTarget)
                    .font(VeloraFont.body(14))
                    .lineSpacing(2.5)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(height: Self.editorHeight(for: model.editedTarget, min: 140, max: 240))
                    .veloraTextEditorStyle(isFocused: focusedField == .target)
                    .focused($focusedField, equals: .target)

                if model.isAwaitingInitialTranslation && model.editedTarget.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(MacL10n.tr("overlay.translate.generating"))
                            .font(VeloraFont.body(13))
                            .foregroundStyle(Color.veloraInkSecondary)
                    }
                    .padding(14)
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private static func editorHeight(for text: String, min minH: CGFloat, max maxH: CGFloat) -> CGFloat {
        let hardLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let wrappedLines = hardLines.reduce(0) { acc, line in
            acc + Swift.max(1, Int(ceil(Double(Swift.max(1, line.count)) / 42.0)))
        }
        return Swift.min(maxH, Swift.max(minH, CGFloat(wrappedLines) * 23 + 24))
    }

    private var footer: some View {
        // The prominent ⌘⏎ button always carries the settings-preferred side;
        // the bordered button is the per-utterance override for the other side.
        let preferred = model.review?.preferredSelection ?? .target
        let other: MacTranslationReviewSelection = preferred == .source ? .target : .source
        let targetEmpty = model.editedTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 10) {
            Text(MacL10n.tr("overlay.translate.footer_hint", MacControllerCopy.hotKey, preferred.actionTitle))
                .font(VeloraFont.caption(10))
                .foregroundStyle(Color.veloraInkSecondary.opacity(0.7))
                .lineLimit(1)
            Spacer()
            Button(other.actionTitle) {
                model.onConfirm?(other)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(other == .target && targetEmpty)
            Button {
                model.onConfirm?(preferred)
            } label: {
                Label(preferred.actionTitle, systemImage: "keyboard")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(Color.veloraAccent)
            .disabled(preferred == .target && targetEmpty)
            .keyboardShortcut(.return, modifiers: .command)
        }
    }
}

struct MacPendingCommandResult: Identifiable {
    let id = UUID()
    var instruction: String
    var body: String
    var latencyDetail: String
    var target: MacInsertionTarget?
}

@MainActor
final class MacCommandResultPanelModel: ObservableObject {
    @Published var pending: MacPendingCommandResult?
    @Published var editedBody = ""
    var onCopy: ((String) -> Void)?
    var onInsert: ((String) -> Void)?
    var onDismiss: (() -> Void)?
}

@MainActor
final class MacCommandResultPanelController {
    private let model = MacCommandResultPanelModel()
    private lazy var panel: NSPanel = makePanel()

    init(
        onCopy: @escaping (String) -> Void,
        onInsert: @escaping (String) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        model.onCopy = onCopy
        model.onInsert = onInsert
        model.onDismiss = onDismiss
    }

    func show(_ pending: MacPendingCommandResult) {
        model.pending = pending
        model.editedBody = pending.body
        positionPanel()
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func hide() {
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = MacKeyableReviewPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.contentView = NSHostingView(rootView: MacCommandResultPanelView(model: model))
        return panel
    }

    private func positionPanel() {
        guard let screen = NSScreen.main else { return }
        let frame = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 56))
    }
}

struct MacCommandResultPanelView: View {
    @ObservedObject var model: MacCommandResultPanelModel

    var body: some View {
        if let pending = model.pending {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(MacL10n.tr("overlay.command.title"))
                        .font(VeloraFont.heading(13))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Text(pending.instruction.oneLinePreview(maxLength: 48))
                        .font(VeloraFont.caption(11, weight: .medium))
                        .foregroundStyle(Color.veloraInkSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        model.onDismiss?()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(MacL10n.tr("common.close"))
                }

                TextEditor(text: $model.editedBody)
                    .font(VeloraFont.body(13.5))
                    .lineSpacing(2)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(height: 164)
                    .veloraTextEditorStyle(isFocused: true)

                HStack(spacing: 10) {
                    Text(MacL10n.tr("overlay.command.footer_hint"))
                        .font(VeloraFont.caption(10))
                        .foregroundStyle(Color.veloraInkSecondary.opacity(0.7))
                        .lineLimit(1)
                    Spacer()
                    Button(MacL10n.tr("common.copy")) {
                        model.onCopy?(model.editedBody)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut("c", modifiers: .command)
                    Button {
                        model.onInsert?(model.editedBody)
                    } label: {
                        Label(MacL10n.tr("common.insert"), systemImage: "keyboard")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(Color.veloraAccent)
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .padding(16)
            .frame(width: 560)
            .veloraCard(radius: VeloraRadius.large, elevation: .high)
            .padding(40)
        }
    }
}


enum MacFloatingPhase {
    case idle
    case requestingPermission
    case listening
    case transcribing
    case review
    case inserted
    case error

    var color: Color {
        switch self {
        case .idle:
            return .veloraInkSecondary
        case .requestingPermission, .transcribing, .review:
            return .veloraAccent
        case .listening:
            return .veloraDanger
        case .inserted:
            return .veloraSuccess
        case .error:
            return .veloraDanger
        }
    }

    var symbolName: String {
        switch self {
        case .idle:
            return "waveform"
        case .requestingPermission:
            return "mic.badge.plus"
        case .listening:
            return "record.circle"
        case .transcribing:
            return "waveform.and.magnifyingglass"
        case .review:
            return "text.bubble"
        case .inserted:
            return "checkmark.circle.fill"
        case .error:
            return "exclamationmark.triangle.fill"
        }
    }
}

struct MacFloatingStatus {
    var phase: MacFloatingPhase
    var title: String
    var detail: String
    var startedAt: Date?
}

@MainActor
final class MacFloatingStatusModel: ObservableObject {
    @Published var status = MacFloatingStatus(
        phase: .idle,
        title: MacControllerCopy.name,
        detail: "ready",
        startedAt: nil
    )
    @Published var isVisible = false
    @Published var levelHistory: [Float] = MacFloatingStatusModel.quietLevels
    @Published var liveTranscript = ""

    static var quietLevels: [Float] {
        Array(repeating: 0, count: MacVoiceWaveform.barCount)
    }

    func pushLevel(_ level: Float) {
        var next = levelHistory
        next.removeFirst()
        next.append(min(max(level, 0), 1))
        levelHistory = next
    }

    func resetLevels() {
        levelHistory = Self.quietLevels
    }
}

/// Quiet HUD in the spirit of Typeless: a small bottom-center capsule that
/// appears only while Velora is doing something, never steals clicks, and
/// animates in/out instead of popping.
@MainActor
final class MacFloatingStatusPanelController {
    private let model = MacFloatingStatusModel()
    private lazy var panel: NSPanel = makePanel()
    private var hideTask: Task<Void, Never>?
    private var presentationID: UInt64 = 0

    func show(_ status: MacFloatingStatus) {
        presentationID &+= 1
        hideTask?.cancel()
        model.status = status
        if status.phase != .listening {
            model.resetLevels()
            model.liveTranscript = ""
        }
        positionPanel()
        panel.orderFrontRegardless()
        model.isVisible = true

        // Nothing on this HUD is interactive, so terminal states must
        // self-clear — a persistent toast would squat on the screen forever.
        // Callers may still schedule a shorter hide after this returns.
        switch status.phase {
        case .error:
            hide(after: 6.0)
        case .review:
            hide(after: 5.0)
        case .inserted:
            // Success is always transient. Keeping the policy here prevents a
            // new caller from accidentally creating a permanent click-through
            // window by forgetting to schedule its own hide.
            hide(after: 1.2)
        case .idle, .requestingPermission, .listening, .transcribing:
            break
        }
    }

    func updateAudioLevel(_ level: Float) {
        model.pushLevel(level)
    }

    func updateLiveTranscript(_ text: String) {
        guard model.status.phase == .listening, MacHUDTranscriptSettings.isEnabled else {
            return
        }
        model.liveTranscript = text
    }

    func hide(after delay: TimeInterval) {
        let expectedPresentationID = presentationID
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.presentationID == expectedPresentationID else {
                return
            }
            // Native window visibility is the source of truth. Do not wait for
            // a SwiftUI exit transaction: when the target app is switching tabs
            // or Spaces its backing surface can otherwise remain composited
            // until the next redraw even though `isVisible` is already false.
            self.panel.orderOut(nil)
            self.model.isVisible = false
            self.hideTask = nil
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 156),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Shadow is drawn by the capsule itself; a window shadow would show
        // the full transparent canvas rectangle.
        panel.hasShadow = false
        // Display-only HUD: it must never intercept clicks meant for the app under it.
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: MacFloatingStatusView(model: model))
        return panel
    }

    private func positionPanel() {
        guard let screen = NSScreen.main else {
            return
        }

        let frame = screen.visibleFrame
        let size = panel.frame.size
        let origin = NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.minY + 40
        )
        panel.setFrameOrigin(origin)
    }
}

struct MacFloatingStatusView: View {
    @ObservedObject var model: MacFloatingStatusModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var showsLiveCaption: Bool {
        model.status.phase == .listening
            && MacHUDTranscriptSettings.isEnabled
            && !model.liveTranscript.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if model.isVisible {
                pill
                    .transition(pillTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 12)
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.34, dampingFraction: 0.8),
            value: model.isVisible
        )
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: model.status.phase)
        .animation(.spring(response: 0.25, dampingFraction: 0.88), value: showsLiveCaption)
        .allowsHitTesting(false)
    }

    private static func captionTail(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 88 else { return trimmed }
        return "…" + String(trimmed.suffix(84))
    }

    private var pillTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .scale(scale: 0.9, anchor: .bottom)
            .combined(with: .opacity)
            .combined(with: .offset(y: 10))
    }

    private var pill: some View {
        let cornerRadius: CGFloat = showsLiveCaption ? 16 : 19
        return VStack(spacing: 6) {
            if showsLiveCaption {
                Text(Self.captionTail(model.liveTranscript))
                    .font(VeloraFont.body(12.5))
                    .foregroundStyle(Color.veloraInkPrimary.opacity(0.92))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
                    .padding(.top, 2)
            }
            content
        }
        .padding(.horizontal, 16)
        .padding(.vertical, showsLiveCaption ? 9 : 8)
        .frame(minWidth: 128, minHeight: 38)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    Color.veloraBorder.opacity(colorScheme == .dark ? 0.4 : 0.7),
                    lineWidth: 0.5
                )
        )
        .veloraShadow(.low)
        .fixedSize()
    }

    @ViewBuilder
    private var content: some View {
        switch model.status.phase {
        case .listening:
            listening
        case .requestingPermission, .transcribing:
            processing
        case .inserted:
            inserted
        case .review, .error, .idle:
            message
        }
    }

    private var listening: some View {
        HStack(spacing: 11) {
            MacPulsingDot(reduceMotion: reduceMotion)
            MacVoiceWaveform(
                levels: model.levelHistory,
                tint: .veloraInkPrimary,
                reduceMotion: reduceMotion
            )
            if let startedAt = model.status.startedAt {
                MacElapsedTimeText(startedAt: startedAt)
            }
        }
        .accessibilityLabel(MacL10n.tr("hud.recording"))
    }

    private var processing: some View {
        HStack(spacing: 9) {
            MacThinkingDots()
            Text(model.status.title)
                .font(VeloraFont.body(12, weight: .medium))
                .foregroundStyle(Color.veloraInkSecondary)
                .lineLimit(1)
        }
        .accessibilityLabel(MacL10n.tr("hud.processing"))
    }

    private var inserted: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.veloraSuccess)
                .accessibilityHidden(true)
            Text(model.status.title.isEmpty ? MacL10n.tr("hud.inserted") : model.status.title)
                .font(VeloraFont.body(12, weight: .semibold))
                .foregroundStyle(Color.veloraInkPrimary)
            if !model.status.detail.isEmpty {
                Text(model.status.detail)
                    .font(VeloraFont.mono(11))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 260)
            }
        }
    }

    private var message: some View {
        HStack(spacing: 8) {
            Image(systemName: model.status.phase.symbolName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(model.status.phase.color)
                .accessibilityHidden(true)
            Text(model.status.title)
                .font(VeloraFont.body(12, weight: .semibold))
                .foregroundStyle(Color.veloraInkPrimary)
                .lineLimit(1)
            if !model.status.detail.isEmpty {
                Text(model.status.detail)
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 300)
            }
        }
    }
}

/// Scrolling live waveform: each incoming level pushes the bars one slot to
/// the left, voice-memo style, instead of a synthetic sine wobble.
struct MacVoiceWaveform: View {
    static let barCount = 26

    var levels: [Float]
    var tint: Color
    var reduceMotion: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(levels.indices, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.35 + Double(levels[index]) * 0.6))
                    .frame(width: 2.5, height: barHeight(levels[index]))
            }
        }
        .frame(height: 22)
        .animation(reduceMotion ? nil : .linear(duration: 0.06), value: levels)
        .accessibilityLabel(MacL10n.tr("hud.audio_level"))
    }

    private func barHeight(_ level: Float) -> CGFloat {
        2.5 + CGFloat(pow(Double(level), 0.8)) * 17.5
    }
}

struct MacPulsingDot: View {
    var reduceMotion: Bool
    @State private var dimmed = false

    var body: some View {
        Circle()
            .fill(Color.veloraDanger)
            .frame(width: 7, height: 7)
            .opacity(dimmed ? 0.45 : 1)
            .accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else {
                    return
                }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    dimmed = true
                }
            }
    }
}

struct MacThinkingDots: View {
    @State private var animating = false

    var body: some View {
        HStack(spacing: 3.5) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.veloraInkSecondary)
                    .frame(width: 4.5, height: 4.5)
                    .scaleEffect(animating ? 1 : 0.55)
                    .opacity(animating ? 1 : 0.4)
                    .animation(
                        .easeInOut(duration: 0.55)
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * 0.16),
                        value: animating
                    )
            }
        }
        .accessibilityHidden(true)
        .onAppear {
            animating = true
        }
    }
}

struct MacElapsedTimeText: View {
    var startedAt: Date

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            Text(Self.formattedElapsed(from: startedAt, to: context.date))
                .font(VeloraFont.mono(11, weight: .medium))
                .foregroundStyle(Color.veloraInkSecondary)
                .monospacedDigit()
        }
        .accessibilityLabel(MacL10n.tr("hud.elapsed_time"))
    }

    private static func formattedElapsed(from start: Date, to end: Date) -> String {
        let elapsed = max(0, Int(end.timeIntervalSince(start)))
        return String(format: "%02d:%02d", elapsed / 60, elapsed % 60)
    }
}
