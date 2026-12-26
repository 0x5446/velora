import AppKit
import SwiftUI
import Velora
import VeloraQwenASR

/// Clean two-mode on-device model manager:
/// - `.onboarding`: 2 mutually-exclusive tier cards (Fast & Light vs Flagship Quality)
///   + unified parallel download progress with live speed + collapsed Advanced disclosure.
/// - `.settings`: Structured into 2 clear slots (Polishing Brain + Speech Recognition)
///   so users never wonder whether to download both 1.7B and 4B.
struct MacModelManagerView: View {
    enum DisplayMode {
        case onboarding
        case settings
    }

    var mode: DisplayMode = .settings
    @ObservedObject var manager = MacModelDownloadManager.shared
    @State private var selectedTier: VeloraModelTier
    @State private var showAdvanced = false
    @AppStorage(SpeculativePolishProfile.defaultsKey) private var activePolishProfileRaw =
        VeloraHardwareRecommendation.recommend(languagePreset: MacLanguagePresetSettings.current).polishProfile.rawValue
    @AppStorage(MacASRArchitectureMode.defaultsKey) private var activeASRModeRaw =
        MacASRArchitectureMode.recommendedDefault.rawValue

    init(mode: DisplayMode = .settings) {
        self.mode = mode
        let rec = VeloraHardwareRecommendation.recommend(languagePreset: MacLanguagePresetSettings.current)
        _selectedTier = State(initialValue: VeloraModelTier.recommended(for: rec))
    }

    private var recommendation: VeloraHardwareRecommendation {
        VeloraHardwareRecommendation.recommend(languagePreset: MacLanguagePresetSettings.current)
    }

    private var recommendedTier: VeloraModelTier {
        VeloraModelTier.recommended(for: recommendation)
    }

    private var activePolishProfile: SpeculativePolishProfile {
        SpeculativePolishProfile(rawValue: activePolishProfileRaw) ?? recommendation.polishProfile
    }

    private var activeASRMode: MacASRArchitectureMode {
        _ = activeASRModeRaw
        return MacASRArchitectureMode.current
    }

    private var activeQwenDirectoryName: String? {
        Qwen3ASRTranscriber.Configuration.resolvedDefault()?.modelDirectory.lastPathComponent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            mirrorBar

            switch mode {
            case .onboarding:
                onboardingTierBody
            case .settings:
                settingsSlotBody
            }
        }
        .onAppear {
            manager.refreshInstallationStatus()
            if let runningTier = manager.activeTierDownload {
                selectedTier = runningTier
            }
        }
    }

    // MARK: - Mirror & Hardware Bar

    private var mirrorBar: some View {
        HStack(spacing: 8) {
            if mode == .onboarding {
                Label(
                    MacL10n.tr("models.ram_badge", recommendation.physicalMemoryGB),
                    systemImage: "memorychip"
                )
                .font(VeloraFont.caption(11, weight: .semibold))
                .foregroundStyle(Color.veloraInkPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.veloraSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.veloraBorder, lineWidth: 1))
            } else {
                Text(MacL10n.tr("models.mirror_label"))
                    .font(VeloraFont.caption(11, weight: .medium))
                    .foregroundStyle(Color.veloraInkSecondary)
            }

            Picker(MacL10n.tr("models.mirror_label"), selection: $manager.mirror) {
                Text(MacL10n.tr("models.mirror_hf")).tag(VeloraModelMirror.huggingFace)
                Text(MacL10n.tr("models.mirror_modelscope")).tag(VeloraModelMirror.modelScope)
                Text(MacL10n.tr("models.mirror_china")).tag(VeloraModelMirror.hfMirror)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)

            Spacer()

            if mode == .settings {
                if manager.totalManagedDiskBytes > 0 {
                    Text(formatBytes(manager.totalManagedDiskBytes))
                        .font(VeloraFont.mono(10.5))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                Button {
                    let dir = VeloraModelPaths.applicationSupportModelsDirectory()
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dir)
                } label: {
                    Image(systemName: "folder")
                }
                .controlSize(.small)
                .help(MacL10n.tr("models.reveal_finder"))
            }

            Button {
                manager.refreshInstallationStatus()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .controlSize(.small)
            .help(MacL10n.tr("models.refresh_help"))
        }
    }

    // MARK: - Onboarding Mode (2 Curated Tier Cards + Unified Progress)

    private var onboardingTierBody: some View {
        let tier = selectedTier
        let tierInstalled = tier.models.allSatisfy { manager.state(for: $0).isInstalled }
        let tierBusy = tier.models.contains { manager.state(for: $0).isBusy }
        let agg = manager.aggregateProgress(for: tier.models)
        let failedModel = tier.models.first {
            if case .failed = manager.state(for: $0) { return true }
            return false
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                tierCard(.fast)
                tierCard(.flagship)
            }

            // Unified CTA / Live Parallel Progress Card
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    if tierInstalled {
                        Label(MacL10n.tr("models.tier_ready"), systemImage: "checkmark.circle.fill")
                            .font(VeloraFont.body(12.5, weight: .semibold))
                            .foregroundStyle(Color.veloraSuccess)
                        Spacer()
                    } else if tierBusy {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                MacL10n.tr(
                                    "models.parallel_downloading",
                                    agg.completedCount,
                                    agg.totalCount
                                )
                            )
                            .font(VeloraFont.body(12, weight: .semibold))
                            .foregroundStyle(Color.veloraInkPrimary)
                            Text(progressSummaryLine(agg))
                                .font(VeloraFont.mono(10.5))
                                .foregroundStyle(Color.veloraInkSecondary)
                        }
                        Spacer()
                        Button(MacL10n.tr("models.cancel_all")) {
                            manager.cancelAllDownloads()
                        }
                        .controlSize(.small)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(MacL10n.tr("models.storage_hint"))
                                .font(VeloraFont.caption(10.5))
                                .foregroundStyle(Color.veloraInkSecondary)
                        }
                        Spacer(minLength: 8)
                        Button {
                            manager.downloadTier(tier)
                        } label: {
                            Text(
                                MacL10n.tr(
                                    "models.download_tier_cta",
                                    tierTitle(tier),
                                    formatBytes(tier.totalApproxSizeBytes)
                                )
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.veloraAccent)
                        .controlSize(.regular)
                    }
                }

                if tierBusy {
                    ProgressView(value: agg.fraction)
                        .tint(Color.veloraAccent)

                    HStack(spacing: 8) {
                        ForEach(tier.models) { id in
                            componentStatusChip(id)
                        }
                        Spacer(minLength: 0)
                    }
                }

                if let failedID = failedModel, case .failed(let msg) = manager.state(for: failedID) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.veloraDanger)
                        Text("\(shortModelName(failedID)): \(msg)")
                            .font(VeloraFont.caption(10.5))
                            .foregroundStyle(Color.veloraDanger)
                            .lineLimit(2)
                        Spacer()
                        Button(MacL10n.tr("models.action_retry")) {
                            manager.clearError(for: failedID)
                            manager.downloadTier(tier)
                        }
                        .controlSize(.mini)
                    }
                }
            }
            .padding(12)
            .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
            .overlay(
                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                    .strokeBorder(Color.veloraBorder, lineWidth: 1)
            )

            // Collapsed power-user disclosure
            DisclosureGroup(isExpanded: $showAdvanced) {
                VStack(spacing: 6) {
                    ForEach(VeloraModelCatalog.allModels) { descriptor in
                        modelRow(descriptor, compactRow: true)
                    }
                }
                .padding(.top, 6)
            } label: {
                Text(MacL10n.tr("models.advanced_toggle"))
                    .font(VeloraFont.caption(11, weight: .medium))
                    .foregroundStyle(Color.veloraInkSecondary)
            }
        }
    }

    private func tierCard(_ tier: VeloraModelTier) -> some View {
        let isSelected = selectedTier == tier
        let isRec = recommendedTier == tier
        let isReady = tier.models.allSatisfy { manager.state(for: $0).isInstalled }

        return Button {
            if !manager.isAnyDownloadActive {
                selectedTier = tier
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: tier == .fast ? "bolt.fill" : "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.veloraAccent : Color.veloraInkSecondary)
                    Text(tierTitle(tier))
                        .font(VeloraFont.body(13, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Spacer(minLength: 4)
                    if isReady {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.veloraSuccess)
                    } else if isRec {
                        Text(MacL10n.tr("models.badge_recommended"))
                            .font(VeloraFont.caption(9.5, weight: .semibold))
                            .foregroundStyle(Color.veloraAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.veloraAccentMuted.opacity(0.65), in: Capsule())
                    }
                }

                Text(tierSubtitle(tier))
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 2)

                HStack(spacing: 6) {
                    Text(formatBytes(tier.totalApproxSizeBytes))
                        .font(VeloraFont.mono(10.5, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Text("·")
                        .foregroundStyle(Color.veloraInkSecondary)
                    Text(tierComponentsSummary(tier))
                        .font(VeloraFont.caption(10))
                        .foregroundStyle(Color.veloraInkSecondary)
                        .lineLimit(1)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
            .background(
                isSelected ? Color.veloraAccentMuted.opacity(0.28) : Color.veloraSurface,
                in: RoundedRectangle(cornerRadius: VeloraRadius.medium)
            )
            .overlay(
                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                    .strokeBorder(
                        isSelected ? Color.veloraAccent : Color.veloraBorder,
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
        .opacity(manager.isAnyDownloadActive && !isSelected ? 0.55 : 1.0)
    }

    private func componentStatusChip(_ id: VeloraModelID) -> some View {
        let state = manager.state(for: id)
        let label: String
        let color: Color
        switch state {
        case .installedManaged, .installedExternal:
            label = "\(shortModelName(id)) ✓"
            color = Color.veloraSuccess
        case .downloading(let fraction, _, _, _, _):
            label = "\(shortModelName(id)) \(Int((fraction * 100).rounded()))%"
            color = Color.veloraAccent
        case .preparing, .verifying:
            label = "\(shortModelName(id)) …"
            color = Color.veloraAccent
        case .failed:
            label = "\(shortModelName(id)) !"
            color = Color.veloraDanger
        default:
            label = shortModelName(id)
            color = Color.veloraInkSecondary
        }
        return Text(label)
            .font(VeloraFont.mono(10))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.1), in: Capsule())
    }

    // MARK: - Settings Mode (2 Logical Slots: Polisher + ASR)

    private var settingsSlotBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Slot 1: Polishing Brain (mutually exclusive 1.7B vs 4B)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(MacL10n.tr("models.section.polisher"))
                        .font(VeloraFont.body(12, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Spacer()
                    Text(MacL10n.tr("models.section.polisher_hint"))
                        .font(VeloraFont.caption(10.5))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                modelRow(VeloraModelCatalog.descriptor(for: .polish17B), compactRow: false)
                modelRow(VeloraModelCatalog.descriptor(for: .polish4B), compactRow: false)
            }

            // Slot 2: Speech Recognition (ASR)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(MacL10n.tr("models.section.asr"))
                        .font(VeloraFont.body(12, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Spacer()
                    Text(MacL10n.tr("models.section.asr_hint"))
                        .font(VeloraFont.caption(10.5))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                modelRow(VeloraModelCatalog.descriptor(for: .xasrStreaming), compactRow: false)
                modelRow(VeloraModelCatalog.descriptor(for: .qwen3ASR06B), compactRow: false)
                modelRow(VeloraModelCatalog.descriptor(for: .qwen3ASR17B), compactRow: false)
            }
        }
    }

    // MARK: - Individual Model Row (Settings & Onboarding Advanced)

    private func isActiveModel(_ descriptor: VeloraModelDescriptor, state: MacModelInstallState) -> Bool {
        guard state.isInstalled else { return false }
        switch descriptor.id {
        case .polish17B:
            return activePolishProfile == .fast
        case .polish4B:
            return activePolishProfile == .quality
        case .xasrStreaming:
            return activeASRMode == .xasr || activeASRMode == .abCompare
        case .qwen3ASR06B, .qwen3ASR17B:
            let qwenUsed = activeASRMode != .xasr || !manager.state(for: .xasrStreaming).isInstalled
            return qwenUsed && activeQwenDirectoryName == descriptor.directoryName
        }
    }

    private func canActivateModel(_ descriptor: VeloraModelDescriptor, state: MacModelInstallState) -> Bool {
        guard state.isInstalled, !isActiveModel(descriptor, state: state) else { return false }
        switch descriptor.id {
        case .polish17B, .polish4B:
            return true
        case .xasrStreaming:
            return activeASRMode != .xasr
        case .qwen3ASR06B, .qwen3ASR17B:
            return activeASRMode == .xasr && activeQwenDirectoryName == descriptor.directoryName
        }
    }

    private func activateModel(_ id: VeloraModelID) {
        switch id {
        case .polish17B:
            MacSpeculativePolishSettings.modelProfile = .fast
            activePolishProfileRaw = SpeculativePolishProfile.fast.rawValue
            MacSpeculativeEngines.shared.reloadForCurrentProfile()
        case .polish4B:
            MacSpeculativePolishSettings.modelProfile = .quality
            activePolishProfileRaw = SpeculativePolishProfile.quality.rawValue
            MacSpeculativeEngines.shared.reloadForCurrentProfile()
        case .xasrStreaming:
            MacASRArchitectureMode.current = .xasr
            activeASRModeRaw = MacASRArchitectureMode.xasr.rawValue
            MacSpeculativeEngines.shared.reloadASRArchitectureMode()
        case .qwen3ASR06B, .qwen3ASR17B:
            MacASRArchitectureMode.current = .qwen3Chunked
            activeASRModeRaw = MacASRArchitectureMode.qwen3Chunked.rawValue
            MacSpeculativeEngines.shared.reloadASRArchitectureMode()
        }
    }

    private func modelRow(_ descriptor: VeloraModelDescriptor, compactRow: Bool) -> some View {
        let state = manager.state(for: descriptor.id)
        let isRec = recommendedTier.models.contains(descriptor.id)
        let isActive = isActiveModel(descriptor, state: state)
        let canUse = canActivateModel(descriptor, state: state)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(modelTitle(descriptor.id))
                            .font(VeloraFont.body(12.5, weight: .semibold))
                            .foregroundStyle(Color.veloraInkPrimary)
                        if isActive {
                            Text(MacL10n.tr("models.badge_active"))
                                .font(VeloraFont.caption(9.5, weight: .semibold))
                                .foregroundStyle(Color.veloraSuccess)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.veloraSuccess.opacity(0.14), in: Capsule())
                        } else if isRec {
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

                actionView(for: descriptor.id, state: state, canUse: canUse)
            }

            switch state {
            case .downloading(let fraction, let done, let total, let bps, let fileLabel):
                VStack(alignment: .leading, spacing: 3) {
                    ProgressView(value: fraction)
                        .tint(Color.veloraAccent)
                    HStack {
                        let speedText = bps >= 1024 ? " · \(formatSpeed(bps))" : ""
                        Text("\(formatBytes(done)) / \(formatBytes(total)) · \(Int((fraction * 100).rounded()))%\(speedText)")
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
            case .preparing(let detail), .verifying(let detail):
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
        .padding(.vertical, compactRow ? 8 : 9)
        .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.medium)
                .strokeBorder(isActive ? Color.veloraSuccess.opacity(0.45) : Color.veloraBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func actionView(for id: VeloraModelID, state: MacModelInstallState, canUse: Bool) -> some View {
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
        case .preparing, .downloading, .verifying:
            Button(MacL10n.tr("common.cancel")) {
                manager.cancelDownload(for: id)
            }
            .controlSize(.small)
        case .installedManaged(let bytes):
            HStack(spacing: 6) {
                if canUse {
                    Button(MacL10n.tr("models.action_use")) {
                        activateModel(id)
                    }
                    .controlSize(.small)
                } else {
                    Label(
                        bytes > 0 ? "\(MacL10n.tr("models.state_installed")) · \(formatBytes(bytes))" : MacL10n.tr("models.state_installed"),
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(VeloraFont.caption(10.5, weight: .medium))
                    .foregroundStyle(Color.veloraSuccess)
                }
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
            HStack(spacing: 6) {
                if canUse {
                    Button(MacL10n.tr("models.action_use")) {
                        activateModel(id)
                    }
                    .controlSize(.small)
                } else {
                    Label(MacL10n.tr("models.state_external"), systemImage: "checkmark.circle.fill")
                        .font(VeloraFont.caption(10.5, weight: .medium))
                        .foregroundStyle(Color.veloraSuccess)
                }
            }
        case .failed:
            Button(MacL10n.tr("models.action_retry")) {
                manager.clearError(for: id)
                manager.startDownload(for: id)
            }
            .controlSize(.small)
        }
    }

    // MARK: - Formatting & Copy Helpers

    private func progressSummaryLine(_ agg: MacTierAggregateProgress) -> String {
        let pct = Int((agg.fraction * 100).rounded())
        let base = "\(formatBytes(agg.bytesCompleted)) / \(formatBytes(agg.bytesTotal)) · \(pct)%"
        if agg.bytesPerSecond >= 1024 {
            return "\(base) · \(formatSpeed(agg.bytesPerSecond))"
        }
        return base
    }

    private func tierTitle(_ tier: VeloraModelTier) -> String {
        switch tier {
        case .fast: return MacL10n.tr("models.preset.fast_title")
        case .flagship: return MacL10n.tr("models.preset.flagship_title")
        }
    }

    private func tierSubtitle(_ tier: VeloraModelTier) -> String {
        switch tier {
        case .fast: return MacL10n.tr("models.preset.fast_subtitle")
        case .flagship: return MacL10n.tr("models.preset.flagship_subtitle")
        }
    }

    private func tierComponentsSummary(_ tier: VeloraModelTier) -> String {
        switch tier {
        case .fast: return "X-ASR + Polish 1.7B"
        case .flagship: return "Qwen3-ASR 1.7B + Polish 4B"
        }
    }

    private func shortModelName(_ id: VeloraModelID) -> String {
        switch id {
        case .xasrStreaming: return "X-ASR"
        case .polish17B: return "Polish 1.7B"
        case .polish4B: return "Polish 4B"
        case .qwen3ASR06B: return "Qwen3 0.6B"
        case .qwen3ASR17B: return "Qwen3 1.7B"
        }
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

    private func formatSpeed(_ bytesPerSecond: Double) -> String {
        "\(ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file))/s"
    }
}
