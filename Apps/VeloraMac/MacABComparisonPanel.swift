import AppKit
import SwiftUI
import Velora

enum MacABSide: String, Sendable {
    case trackA = "xasr"
    case trackB = "qwen3_chunked"

    var label: String {
        switch self {
        case .trackA: return "A · X-ASR 流式"
        case .trackB: return "B · Qwen3-ASR 分句"
        }
    }
}

struct MacABComparisonCandidate: Equatable, Sendable {
    var side: MacABSide
    var asrText: String
    var polishedText: String
    var asrMS: Int
    var polishMS: Int
    var warnings: [String]
    var draftTag: String
    var isLoading: Bool
    var failure: String?

    var totalMS: Int { asrMS + polishMS }

    static func loading(side: MacABSide) -> MacABComparisonCandidate {
        MacABComparisonCandidate(
            side: side,
            asrText: "",
            polishedText: "",
            asrMS: 0,
            polishMS: 0,
            warnings: [],
            draftTag: "",
            isLoading: true,
            failure: nil
        )
    }
}

struct MacPendingABComparison: Identifiable {
    let id = UUID()
    var sessionID: String
    var language: String
    var target: MacInsertionTarget?
    var audioRef: String?
    var learnBlocked: Bool
    var firstFinishedSide: MacABSide
    var candidateA: MacABComparisonCandidate
    var candidateB: MacABComparisonCandidate
}

@MainActor
final class MacABComparisonModel: ObservableObject {
    @Published var pending: MacPendingABComparison?
    @Published var editedA: String = ""
    @Published var editedB: String = ""
    @Published var showRawASR: Bool = false

    func load(_ item: MacPendingABComparison) {
        pending = item
        editedA = item.candidateA.polishedText
        editedB = item.candidateB.polishedText
    }

    func updateCandidate(_ candidate: MacABComparisonCandidate) {
        guard var current = pending else { return }
        switch candidate.side {
        case .trackA:
            current.candidateA = candidate
            editedA = candidate.polishedText
        case .trackB:
            current.candidateB = candidate
            editedB = candidate.polishedText
        }
        pending = current
    }
}

@MainActor
final class MacABComparisonPanelController {
    private let model = MacABComparisonModel()
    private let onSelect: (MacABSide, String) -> Void
    private let onCancel: () -> Void
    private var panel: NSPanel?

    init(
        onSelect: @escaping (MacABSide, String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.onSelect = onSelect
        self.onCancel = onCancel
    }

    func show(_ comparison: MacPendingABComparison) {
        model.load(comparison)
        let panel = ensurePanel()
        position(panel)
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func updateCandidate(_ candidate: MacABComparisonCandidate) {
        model.updateCandidate(candidate)
    }

    func editedText(for side: MacABSide) -> String {
        side == .trackA ? model.editedA : model.editedB
    }

    func hide() {
        panel?.orderOut(nil)
        model.pending = nil
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let root = MacABComparisonView(
            model: model,
            onSelect: { [weak self] side in
                guard let self else { return }
                let text = self.editedText(for: side)
                self.onSelect(side, text)
            },
            onCancel: { [weak self] in
                self?.onCancel()
            }
        )
        let hosting = NSHostingController(rootView: root)
        let panel = NSPanel(contentViewController: hosting)
        panel.styleMask = [.titled, .closable, .fullSizeContentView]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.setContentSize(NSSize(width: 820, height: 420))
        self.panel = panel
        return panel
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let size = panel.frame.size
        let x = visible.midX - size.width / 2
        let y = visible.midY - size.height / 2 + 24
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

private struct MacABComparisonView: View {
    @ObservedObject var model: MacABComparisonModel
    var onSelect: (MacABSide) -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.veloraBorder)

            if let pending = model.pending {
                HStack(alignment: .top, spacing: 14) {
                    candidateColumn(
                        candidate: pending.candidateA,
                        text: $model.editedA,
                        shortcutHint: "⌘1",
                        isAccent: false,
                        otherTotalMS: pending.candidateB.isLoading ? nil : pending.candidateB.totalMS
                    )
                    candidateColumn(
                        candidate: pending.candidateB,
                        text: $model.editedB,
                        shortcutHint: "⌘2",
                        isAccent: true,
                        otherTotalMS: pending.candidateA.isLoading ? nil : pending.candidateA.totalMS
                    )
                }
                .padding(16)
            }

            Divider().overlay(Color.veloraBorder)
            footer
        }
        .frame(width: 820, height: 420)
        .background(Color.veloraBackground, in: RoundedRectangle(cornerRadius: VeloraRadius.large))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.large)
                .strokeBorder(Color.veloraBorder, lineWidth: 1)
        )
        .veloraShadow(.high)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.veloraAccent)
            Text("A/B 识别与润色对比")
                .font(VeloraFont.heading(14))
                .foregroundStyle(Color.veloraInkPrimary)
            let orderNote = model.pending.map {
                "左右同源录音 · 独立 KV Cache · 本轮先收尾 \($0.firstFinishedSide == .trackA ? "A" : "B")"
            } ?? "左右同源录音 · 独立 KV Cache"
            Text(orderNote)
                .font(VeloraFont.caption(11))
                .foregroundStyle(Color.veloraInkSecondary)

            Spacer()

            Toggle("显示原始识别 (Raw ASR)", isOn: $model.showRawASR)
                .toggleStyle(.checkbox)
                .font(VeloraFont.caption(11))
                .foregroundStyle(Color.veloraInkSecondary)

            Button {
                onCancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("取消 (Esc)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(Color.veloraSurface)
    }

    private func candidateColumn(
        candidate: MacABComparisonCandidate,
        text: Binding<String>,
        shortcutHint: String,
        isAccent: Bool,
        otherTotalMS: Int?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Top bar: title + latency breakdown
            HStack(spacing: 6) {
                Text(candidate.side.label)
                    .font(VeloraFont.body(12.5, weight: .semibold))
                    .foregroundStyle(isAccent ? Color.veloraAccent : Color.veloraInkPrimary)
                Spacer()
                if candidate.isLoading {
                    ProgressView().controlSize(.mini)
                    Text(candidate.side == .trackA ? "流式收尾中…" : "分句收尾中…")
                        .font(VeloraFont.mono(10.5))
                        .foregroundStyle(Color.veloraInkSecondary)
                } else {
                    let isFaster = otherTotalMS.map { candidate.totalMS < $0 } ?? false
                    Text("松手 \(candidate.totalMS)ms")
                        .font(VeloraFont.mono(11, weight: .semibold))
                        .foregroundStyle(isFaster ? Color.veloraSuccess : Color.veloraInkPrimary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (isFaster ? Color.veloraSuccess.opacity(0.12) : Color.veloraBackground),
                            in: Capsule()
                        )
                }
            }

            // Sub-metrics row
            HStack(spacing: 8) {
                if !candidate.isLoading {
                    Text("ASR \(candidate.asrMS)ms + 润色 \(candidate.polishMS)ms")
                        .font(VeloraFont.mono(10))
                        .foregroundStyle(Color.veloraInkSecondary)
                    if !candidate.draftTag.isEmpty {
                        Text(candidate.draftTag)
                            .font(VeloraFont.caption(10))
                            .foregroundStyle(Color.veloraInkSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.veloraBackground, in: Capsule())
                    }
                } else {
                    Text(candidate.side == .trackA ? "等待尾句 X-ASR + v7 润色…" : "等待尾句 Qwen3-ASR + v7 润色…")
                        .font(VeloraFont.caption(10))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                Spacer()
                if !candidate.warnings.isEmpty {
                    Text("⚠ \(candidate.warnings.first ?? "")")
                        .font(VeloraFont.mono(9.5))
                        .foregroundStyle(Color.veloraDanger)
                        .lineLimit(1)
                }
            }

            // Editable output
            ZStack {
                if candidate.isLoading {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(candidate.side == .trackA ? "正在完成 A 方案流式收尾与润色…" : "正在完成 B 方案尾句转写与润色…")
                            .font(VeloraFont.caption(11))
                            .foregroundStyle(Color.veloraInkSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    TextEditor(text: text)
                        .font(VeloraFont.body(13.5))
                        .foregroundStyle(Color.veloraInkPrimary)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.veloraBackground, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
            .overlay(
                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                    .strokeBorder(Color.veloraBorder, lineWidth: 1)
            )

            // Optional raw ASR preview
            if model.showRawASR && !candidate.isLoading {
                VStack(alignment: .leading, spacing: 2) {
                    Text("原始识别：")
                        .font(VeloraFont.caption(9.5, weight: .semibold))
                        .foregroundStyle(Color.veloraInkSecondary)
                    ScrollView {
                        Text(candidate.asrText.isEmpty ? "(空)" : candidate.asrText)
                            .font(VeloraFont.caption(11))
                            .foregroundStyle(Color.veloraInkSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 44)
                }
                .padding(7)
                .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.small))
                .overlay(
                    RoundedRectangle(cornerRadius: VeloraRadius.small)
                        .strokeBorder(Color.veloraBorder.opacity(0.7), lineWidth: 1)
                )
            }

            // Pick CTA
            Button {
                onSelect(candidate.side)
            } label: {
                HStack {
                    Text(candidate.side == .trackA ? "选用 A (X-ASR) 上屏" : "选用 B (Qwen3-ASR) 上屏")
                        .font(VeloraFont.body(12.5, weight: .semibold))
                    Spacer()
                    Text(shortcutHint)
                        .font(VeloraFont.mono(11))
                        .opacity(0.85)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(isAccent ? Color.veloraAccent : Color.veloraInkPrimary)
            .disabled(candidate.isLoading || text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .keyboardShortcut(candidate.side == .trackA ? "1" : "2", modifiers: .command)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.medium)
                .strokeBorder(isAccent ? Color.veloraAccent.opacity(0.35) : Color.veloraBorder, lineWidth: 1)
        )
    }

    private var footer: some View {
        HStack {
            Text("按 ⌘1 选左侧 X-ASR 上屏 · 按 ⌘2 选右侧 Qwen3-ASR 上屏 · Esc 取消 · 每次选择会记录到本地日志用于统计胜率")
                .font(VeloraFont.caption(10.5))
                .foregroundStyle(Color.veloraInkSecondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color.veloraSurface)
    }
}
