<div align="center">

<img src="Apps/VeloraMac/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="120" alt="Velora icon" />

# Velora 2.0

**Press `Fn`. Speak naturally. Clean, structured text lands at your cursor in ~0.3s — 100% offline.**

Native Swift 6 + Apple Silicon MLX voice dictation, two-step streaming translation, and voice commands.<br/>
**Zero cloud. Zero Screen Recording permission. Core macOS dictation &amp; open weights (`Apache-2.0`): $0 forever.**

[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B%20(Apple%20Silicon)-0A84FF?style=flat-square)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-6%20%2B%20MLX-F05138?style=flat-square)](Velora/Package.swift)
[![Privacy](https://img.shields.io/badge/inference-100%25%20offline-10B981?style=flat-square)](#auditable-privacy)
[![License](https://img.shields.io/badge/license-Apache--2.0-8B5CF6?style=flat-square)](LICENSE)
[![Website](https://img.shields.io/badge/website-velora.novabox.ai-111827?style=flat-square)](https://velora.novabox.ai)

[Website](https://velora.novabox.ai) · [Technical Deep Dive](docs/launch/TECH_BLOG_SPECULATIVE_MLX.md) · [Pro &amp; Enterprise Roadmap](https://velora.novabox.ai/pro/) · [English](README.md) · [简体中文](README.zh-CN.md)

</div>

---

## Install (Apple Silicon, macOS 14+)

```bash
brew install --cask 0x5446/velora/velora
```

Or grab the signed, notarized DMG from [GitHub Releases](https://github.com/0x5446/velora/releases).

> **Zero Ollama. Zero Python. Zero CLI glue.** Launch Velora, pick your RAM tier (`1.7B Fast` or `4B Quality`) in onboarding, and the built-in SHA-256 verified downloader fetches the models directly from HuggingFace (with 1-click **HF-Mirror** acceleration for Mainland China).

---

<p align="center">
  <img src="docs/assets/hud-listening.png" width="440" alt="Velora floating recording HUD" /><br/>
  <em>Non-activating floating HUD while listening — never steals window focus or clicks.</em>
</p>

<p align="center">
  <img src="docs/assets/review-panel.png" width="660" alt="Velora two-step streaming translation review card" /><br/>
  <em>Two-step streaming translation (Fn ⇧): polished source appears first, translation streams live below, ⌘⏎ inserts at cursor.</em>
</p>

---

## Why Velora 2.0?

Most macOS voice tools force an ugly tradeoff:

- **Cloud apps** ($12–15/mo) send your voice — and often **Screen Recording** screenshots — to remote servers.
- **Local apps** either dump raw Whisper walls of text (full of *"um"*, stutters, and no formatting) or run Ollama *after* you release the hotkey, stalling for 2–4 seconds on every sentence.

**Velora 2.0 solves both in one native Swift 6 binary:**

1. **~0.3–0.45s Local Polishing via Speculative Self-Drafting (MLX)**: While you speak, Velora generates rolling polished drafts during your natural pauses. The instant you release `Fn`, our custom [`PredictedOutputTokenIterator`](https://github.com/0x5446/mlx-swift-lm) verifies 75–85% of the previous draft tokens **in parallel** in a single batched Metal forward pass — only decoding the newly spoken tail.
2. **Structured Polish, Not Raw Transcripts**: Strips fillers and stutters, applies mid-sentence self-corrections (*"make it 30, actually no 60 requests per minute"*), formats paragraphs and `1. / 2. / 3.` lists when appropriate (without spamming bullets on casual prose), and adapts to the active app (`Cursor/IDE`, `Slack`, `Mail`, `Docs`, `Search`).
3. **Three Modes, One Muscle Memory**:
   - **`Fn`** — **Dictate & Polish** straight into any app at the cursor.
   - **`Fn ⇧`** — **Two-Step Streaming Translate** with an editable bilingual review card and 1-click language swap (`⌘⏎` inserts, `⌘R` re-translates).
   - **`Fn ⌥`** — **Voice Command** to rewrite selected text in-place, draft at the cursor, or answer in a non-destructive card.
4. **Built for Real Developer Macs**: Automatic **RAM-tier selection**, **10-minute idle GPU auto-unload** (so MLX never fights Xcode, Docker, or Chrome), **voice snippets**, **CoreAudio microphone picker** (with AirPods/HFP safety), **36-term developer starter hotwords**, and a **local self-learning dictionary** that never touches password fields.
5. **Auditable Privacy**: Zero Screen Recording permission, zero silent background network calls, manual-only update checks, and password manager protection built in.

---

## Auditable Privacy (Verify With Two Commands)

Don't trust a privacy policy — inspect the compiled binary directly:

```bash
# 1. Verify Hardened Runtime entitlements (ONLY Microphone — ZERO Screen Recording)
codesign -d --entitlements :- /Applications/Velora.app

# 2. Verify zero open network sockets while dictating (or run in Airplane Mode)
lsof -i -a -p "$(pgrep -x Velora)"
```

| Guarantee | How Velora Enforces It |
|---|---|
| **Zero Screen Recording** | `VeloraMacApp.entitlements` declares **only** `com.apple.security.device.audio-input`. Context hotwords come strictly from macOS Accessibility APIs (`AXUIElement`), never screenshots. |
| **Zero Background Telemetry** | Software update checks (`appcast.xml`) are **100% manual-only** (`Check for Updates…`). No analytics SDK, no crash uploader, no launch ping. |
| **Password Safety** | Automatically skips `IsSecureEventInputEnabled()`, `kAXSecureTextFieldSubrole`, and 1Password / Keychain Access / Bitwarden / KeePassXC. Expanded voice snippets are also excluded from local learning logs. |
| **Local-Only Storage** | Models and optional local history stay inside `~/Library/Application Support/Velora/`. Remove everything cleanly with `brew uninstall --zap velora`. |

See [SECURITY.md](SECURITY.md) for full details and vulnerability reporting.

---

## How Velora Compares

| Feature | **Velora 2.0** | Wispr Flow / Typeless | Superwhisper | VoiceInk / Handy |
|---|---|---|---|---|
| **Price** | **Core: $0 Forever (Apache-2.0)** | $12–15 / mo | Free / $8.49 / mo | Paid / Free OSS |
| **100% Offline Inference** | **Yes (ASR + Polish + Translate)** | No (Cloud API) | Optional local | Local ASR (mostly raw / external LLM) |
| **Screen Recording Permission** | **Never Requested** | Often requested | Optional | Never / Optional |
| **Release → Polished Text Latency** | **~0.3–0.45s (Speculative MLX)** | ~0.4–1.0s (Network) | ~1.5–4.0s local LLM | ~1.5–4.0s w/ Ollama |
| **Self-Correction & 1-2-3 Formatting** | **Purpose-tuned 1.7B & 4B weights** | Cloud LLM | Generic prompt | Generic / Raw ASR |
| **Open Weights (`Apache-2.0`)** | **Yes (`4B` + `1.7B` 6-bit MLX)** | No | No | Upstream Whisper only |
| **Idle GPU Auto-Unload** | **Yes (10m default, configurable)** | N/A | Manual | Varies |

---

## Architecture: Speculative Self-Drafting on Apple Silicon

```text
Microphone (16 kHz PCM, selectable CoreAudio device)
   │
   ├─► Ultra-Light Path (8–16 GB): Streaming X-ASR (~140 MB, sherpa-onnx, 480 ms chunks, CPU)
   ├─► Flagship Path (16–24 GB+): Silero VAD v6.3 (< 0.5 ms/frame) → Pause-Chunked Qwen3-ASR (MLX)
   │
   ▼  (on speech pauses WHILE you are still speaking)
RollingComposer (Swift Actor + MLXExecutionGate)
   │   • Generates rolling polished draft D_k during pauses
   │   • Preemptively cancels draft if final tail ASR needs Metal GPU
   │
   ▼  (on Fn release — final transcript T_final)
PredictedOutputTokenIterator (Custom MLX-Swift Speculative Verifier)
   │   • Batched forward pass verifies previous draft D_{k-1} in parallel (75–85% reuse)
   │   • Autoregressively decodes only the short newly spoken tail
   │
   ▼
Deterministic Preservation Guards (Numbers / URLs / Code / Language) → Lossless Cursor Paste
```

Read the full engineering deep dive: **[`docs/launch/TECH_BLOG_SPECULATIVE_MLX.md`](docs/launch/TECH_BLOG_SPECULATIVE_MLX.md)** (also live at [velora.novabox.ai/blog/speculative-mlx/](https://velora.novabox.ai/blog/speculative-mlx/)).

---

## Hardware RAM Tiers & Open Weights (`Apache-2.0`)

Velora automatically picks the right local model tier for your Mac's unified memory (configurable anytime in **Settings → Models**):

| Mac Unified Memory | Recommended ASR | Recommended Polisher (6-bit MLX) | Weight Size | Typical Polish Latency* |
|---|---|---|---|---|
| **8–12 GB** | Streaming X-ASR (CPU) | [`Velora-Polish-1.7B-v7.2-OSS`](https://huggingface.co/0x5446/Velora-Polish-1.7B-v7.2-OSS-mlx-6bit) | ~140 MB + 1.3 GB | ~0.3s |
| **16 GB** | Qwen3-ASR 0.6B (EN) / X-ASR (ZH-EN) | [`Velora-Polish-1.7B-v7.2-OSS`](https://huggingface.co/0x5446/Velora-Polish-1.7B-v7.2-OSS-mlx-6bit) | ~0.8 / 0.14 GB + 1.3 GB | ~0.3s |
| **24 GB+** | Silero VAD v6.3 + Qwen3-ASR 1.7B | [`Velora-Polish-4B-v7.2-OSS`](https://huggingface.co/0x5446/Velora-Polish-4B-v7.2-OSS-mlx-6bit) | ~1.4 GB + 3.1 GB | ~0.45s |

> **Verified `v7.2-OSS` Open-Weight Benchmarks (386 held-out items, BF16 ref; MLX 6-bit verified on Apple Silicon):**
> - **4B (`Velora-Polish-4B-v7.2-OSS`)**: `E2` AEC **85.4%** (`0.0%` distractor false-edit), `E6` Translate **100%** literal/struct, `E7` Command **100%** (60/60), `E_struct_v72` **85.0%** (`100%` neg no-list), pure-EN `E_en_dev_v72` **93.3%** (`0.0%` distractor hallucination, `100%` phonetic hotword recall).
> - **1.7B (`Velora-Polish-1.7B-v7.2-OSS`)**: `E2` Terms **95.8%**, `E3` List F1 **96.8%** / Para **100%**, `E7` Command **100%** (60/60), `E_struct_v72` **90.0%** (`100%` neg no-list), pure-EN `E_en_dev_v72` **90.0%** (`0.0%` distractor hallucination, `100%` phonetic hotword recall).
> - Source BF16 + LoRA weights are also published under Apache-2.0: [`4B BF16`](https://huggingface.co/0x5446/Velora-Polish-4B-v7.2-OSS) · [`1.7B BF16`](https://huggingface.co/0x5446/Velora-Polish-1.7B-v7.2-OSS).

All models are stored under `~/Library/Application Support/Velora/Models/` (override via `VELORA_MODELS_DIR`), verified with streaming SHA-256 checksums, and automatically unloaded from GPU memory after **10 minutes of idle** (configurable: `5m / 10m / 30m / Never`).

---

## Keyboard Shortcuts

| Action | Default Shortcut |
|---|---|
| Dictate & Polish (press & hold or tap) | `Fn` (remappable, e.g. `⌥Space`) |
| Two-Step Streaming Translate | `Fn ⇧` |
| Voice Command (rewrite selection / draft) | `Fn ⌥` |
| Cancel active session | `Esc` |
| Review card: insert / re-translate / dismiss | `⌘⏎` / `⌘R` / `Esc` |

> **Recommended macOS tweak:** Set **System Settings → Keyboard → "Press 🌐 key to" → Do Nothing** (or run `defaults write com.apple.HIToolbox AppleFnUsageType -int 0` — Velora also detects this in onboarding).

---

## Build from Source

### Requirements
- macOS 14+ (Sonoma or newer) on **Apple Silicon (`arm64`)**
- Xcode 26+ (Swift 6.3 toolchain) & [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- **No Apple Developer account required** — defaults to ad-hoc signing (`CODE_SIGN_IDENTITY="-"`).

```bash
git clone https://github.com/0x5446/velora.git
cd velora

# 1. Run Swift package unit tests
cd Velora && swift test && cd ..

# 2. Generate Xcode project & build Release Velora.app
xcodegen generate
xcodebuild -project Velora.xcodeproj \
  -scheme Velora \
  -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build-xcode \
  -skipPackagePluginValidation \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  build
```

For stable macOS Accessibility grants across frequent rebuilds, copy `LocalSigning.xcconfig.example` → `LocalSigning.xcconfig` (gitignored) with your own `DEVELOPMENT_TEAM`. See [CONTRIBUTING.md](CONTRIBUTING.md).

---

## Honest Limitations

- **Apple Silicon macOS 14+ only**: Uses Apple Silicon MLX unified memory and Metal shaders (no Intel Mac or Windows build).
- **First-run weight download**: Requires a one-time download (~140 MB for streaming ASR + 1.35 GB for `1.7B` or 3.1 GB for `4B`) before going 100% offline.
- **Very niche proper nouns**: Uncommon jargon outside the built-in 36-term developer starter pack relies on active window context (`AXUIElement`) and your local self-learning dictionary rather than a giant cloud ASR model.

---

## Project Layout

```text
Apps/VeloraMac/          Native macOS SwiftUI menu-bar app, HUD, review cards, model manager, EN/ZH strings
Velora/                  Swift 6 package: audio, Silero VAD v6.3, X-ASR, Qwen3-ASR, MLX speculative polisher
Casks/velora.rb          Homebrew Cask definition
site/                    Official website (https://velora.novabox.ai) — Cloudflare Workers static assets
docs/                    Architecture specs, model strategy, evaluation plans & launch kit (docs/launch/)
scripts/                 Build, DMG/notarization, localization/website tests & v7.2 fine-tuning pipeline
```

## Open-Core Sustainability & Roadmap

**Our Core Commitment:** Velora's core macOS dictation, two-step streaming translation, voice commands, local auto-hotword learning, and `Velora-Polish` open weights will **always remain Apache-2.0 and $0 forever** — zero accounts, zero telemetry, zero paywalls on core dictation.

To fund long-term independent development without ever compromising local privacy (we enforce **100% Zero Data Retention & zero training on user data** across every tier — privacy is never paywalled), we are building optional paid add-ons:

- **Velora Pro** *(optional)* — 100% local bot-free meeting notes & batch audio/video transcription, overnight on-device Personal LoRA style adaptation, local Git repository / Obsidian vault semantic context, and Voice-to-Agent MCP workflows.
- **Velora Enterprise** *(optional)* — MDM `.pkg` deployment (Jamf / Kandji), offline weight mirrors, encrypted shared team glossaries, zero-egress compliance dossier, and private domain fine-tuning.
- **Velora iOS + E2EE Sync** *(planned)* — iPhone companion with private Mac compute bridge (`Mac-as-a-Brain`), optional 100% ZDR zero-training cloud acceleration when your Mac is asleep, and true end-to-end encrypted cross-device sync.

Vote on what we build first or request an enterprise compliance pilot (zero third-party trackers): **[velora.novabox.ai/pro](https://velora.novabox.ai/pro/)** · **[GitHub Discussions](https://github.com/0x5446/velora/discussions)**.

---

## Contributing & License

Contributions, issues, and benchmark reports are warmly welcome — start with [CONTRIBUTING.md](CONTRIBUTING.md).

Licensed under the **[Apache License 2.0](LICENSE)** (see [NOTICE](NOTICE)). Both the source code and the released `Velora-Polish-v7.2-OSS` model weights are Apache-2.0.
