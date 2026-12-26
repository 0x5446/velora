import SwiftUI
import Velora

/// Reusable on-device model manager embedded in both Onboarding Step 2 and Settings.
struct MacModelManagerView: View {
    @ObservedObject var manager = MacModelDownloadManager.shared
    var compact: Bool = false

    private var recommendation: VeloraHardwareRecommendation {
        VeloraHardwareRecommendation.recommend(languagePreset: MacLanguagePresetSettings.current)
    }

    private var recommendedIDs: Set<VeloraModelID> {
        Set(VeloraModelCatalog.recommendedBundle(for: recommendation))
    }

    private var allRecommendedInstalled: Bool {
        VeloraModelCatalog.recommendedBundle(for: recommendation).allSatisfy {
            manager.state(for: $0).isInstalled
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 12) {
            // Hardware banner + 1-click progressive download
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        MacL10n.tr(
                            "models.hardware_banner",
                            recommendation.physicalMemoryGB,
                            recommendedSummary
                        )
                    )
                    .font(VeloraFont.body(compact ? 11.5 : 12, weight: .semibold))
                    .foregroundStyle(Color.veloraInkPrimary)
                    Text(MacL10n.tr("models.storage_hint"))
                        .font(VeloraFont.caption(10.5))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                Spacer(minLength: 8)
                if allRecommendedInstalled {
                    Label(MacL10n.tr("models.all_ready"), systemImage: "checkmark.circle.fill")
                        .font(VeloraFont.caption(11.5, weight: .semibold))
                        .foregroundStyle(Color.veloraSuccess)
                } else if manager.isRunningRecommendedBundle {
                    Button(MacL10n.tr("models.cancel_all")) {
                        manager.cancelAllDownloads()
                    }
                    .controlSize(.small)
                } else {
                    Button(MacL10n.tr("models.download_recommended")) {
                        manager.downloadRecommendedBundle()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.veloraAccent)
                    .controlSize(.small)
                }
            }
            .padding(compact ? 10 : 12)
            .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
            .overlay(
                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                    .strokeBorder(Color.veloraBorder, lineWidth: 1)
            )

            // Mirror picker
            HStack(spacing: 8) {
                Text(MacL10n.tr("models.mirror_label"))
                    .font(VeloraFont.caption(11, weight: .medium))
                    .foregroundStyle(Color.veloraInkSecondary)
                Picker(MacL10n.tr("models.mirror_label"), selection: $manager.mirror) {
                    Text(MacL10n.tr("models.mirror_hf")).tag(VeloraModelMirror.huggingFace)
                    Text(MacL10n.tr("models.mirror_china")).tag(VeloraModelMirror.hfMirror)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
                Spacer()
                Button {
                    manager.refreshInstallationStatus()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .controlSize(.small)
                .help(MacL10n.tr("models.refresh_help"))
            }

            // Per-model rows
            VStack(spacing: compact ? 6 : 8) {
                ForEach(VeloraModelCatalog.allModels) { descriptor in
                    modelRow(descriptor)
                }
            }
        }
        .onAppear {
            manager.refreshInstallationStatus()
        }
    }

    private func modelRow(_ descriptor: VeloraModelDescriptor) -> some View {
        let state = manager.state(for: descriptor.id)
        let isRec = recommendedIDs.contains(descriptor.id)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(modelTitle(descriptor.id))
                            .font(VeloraFont.body(12.5, weight: .semibold))
                            .foregroundStyle(Color.veloraInkPrimary)
                        if isRec {
                            Text(MacL10n.tr("models.badge_recommended"))
                                .font(VeloraFont.caption(9.5, weight: .semibold))
                                .foregroundStyle(Color.veloraAccent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.veloraAccentMuted.opacity(0.6), in: Capsule())
                        }
                        Text(formatBytes(descriptor.approxSizeBytes))
                            .font(VeloraFont.mono(10))
                            .foregroundStyle(Color.veloraInkSecondary)
                    }
                    Text(modelSubtitle(descriptor.id))
                        .font(VeloraFont.caption(10.5))
                        .foregroundStyle(Color.veloraInkSecondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                actionView(for: descriptor.id, state: state)
            }

            // Live progress or error strip
            switch state {
            case .downloading(let fraction, let done, let total, let fileLabel):
                VStack(alignment: .leading, spacing: 3) {
                    ProgressView(value: fraction)
                        .tint(Color.veloraAccent)
                    HStack {
                        Text("\(formatBytes(done)) / \(formatBytes(total)) · \(Int((fraction * 100).rounded()))%")
                            .font(VeloraFont.mono(10))
                            .foregroundStyle(Color.veloraInkSecondary)
                        Spacer()
                        Text(fileLabel)
                            .font(VeloraFont.mono(10))
                            .foregroundStyle(Color.veloraInkSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            case .verifying(let detail):
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(detail)
                        .font(VeloraFont.caption(10.5))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
            case .failed(let message):
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.veloraDanger)
                    Text(message)
                        .font(VeloraFont.caption(10.5))
                        .foregroundStyle(Color.veloraDanger)
                        .lineLimit(2)
                }
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 8 : 9)
        .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.medium)
                .strokeBorder(Color.veloraBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func actionView(for id: VeloraModelID, state: MacModelInstallState) -> some View {
        switch state {
        case .notInstalled:
            Button(MacL10n.tr("models.action_download")) {
                manager.startDownload(for: id)
            }
            .controlSize(.small)
        case .queued:
            HStack(spacing: 6) {
                Text(MacL10n.tr("models.state_queued"))
                    .font(VeloraFont.caption(10.5))
                    .foregroundStyle(Color.veloraInkSecondary)
                Button(MacL10n.tr("common.cancel")) {
                    manager.cancelDownload(for: id)
                }
                .controlSize(.small)
            }
        case .downloading, .verifying:
            Button(MacL10n.tr("common.cancel")) {
                manager.cancelDownload(for: id)
            }
            .controlSize(.small)
        case .installedManaged(let bytes):
            HStack(spacing: 6) {
                Label(
                    bytes > 0 ? "\(MacL10n.tr("models.state_installed")) · \(formatBytes(bytes))" : MacL10n.tr("models.state_installed"),
                    systemImage: "checkmark.circle.fill"
                )
                .font(VeloraFont.caption(10.5, weight: .medium))
                .foregroundStyle(Color.veloraSuccess)
                Button(role: .destructive) {
                    manager.deleteManagedModel(id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.veloraInkSecondary)
                .help(MacL10n.tr("models.delete_help"))
            }
        case .installedExternal:
            Label(MacL10n.tr("models.state_external"), systemImage: "checkmark.circle.fill")
                .font(VeloraFont.caption(10.5, weight: .medium))
                .foregroundStyle(Color.veloraSuccess)
        case .failed:
            Button(MacL10n.tr("models.action_retry")) {
                manager.clearError(for: id)
                manager.startDownload(for: id)
            }
            .controlSize(.small)
        }
    }

    private var recommendedSummary: String {
        let polish = recommendation.polishProfile == .quality
            ? MacL10n.tr("models.tier_4b")
            : MacL10n.tr("models.tier_17b")
        if recommendation.prefersQwenASR {
            let asr = recommendation.physicalMemoryGB >= 24 ? "Qwen3-ASR 1.7B" : "Qwen3-ASR 0.6B"
            return "X-ASR + \(polish) + \(asr)"
        }
        return "X-ASR + \(polish)"
    }

    private func modelTitle(_ id: VeloraModelID) -> String {
        switch id {
        case .xasrStreaming: return MacL10n.tr("models.xasr.title")
        case .polish17B: return MacL10n.tr("models.polish17b.title")
        case .polish4B: return MacL10n.tr("models.polish4b.title")
        case .qwen3ASR06B: return MacL10n.tr("models.qwen06b.title")
        case .qwen3ASR17B: return MacL10n.tr("models.qwen17b.title")
        }
    }

    private func modelSubtitle(_ id: VeloraModelID) -> String {
        switch id {
        case .xasrStreaming: return MacL10n.tr("models.xasr.subtitle")
        case .polish17B: return MacL10n.tr("models.polish17b.subtitle")
        case .polish4B: return MacL10n.tr("models.polish4b.subtitle")
        case .qwen3ASR06B: return MacL10n.tr("models.qwen06b.subtitle")
        case .qwen3ASR17B: return MacL10n.tr("models.qwen17b.subtitle")
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
