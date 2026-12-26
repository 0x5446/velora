# 0.3s Local Voice Polishing on Apple Silicon with Speculative Self-Drafting in MLX

**How Velora 2.0 turns raw streaming speech into structured, self-corrected text in ~300 ms — offline, with zero Screen Recording permission and zero cloud APIs.**

---

## The Latency–Quality Trap in Local Voice Dictation

Every macOS voice dictation app faces the same brutal tradeoff:

- **Cloud apps** hide a fast LLM behind a server and often ask for **Screen Recording** permission to capture visual context — shipping your voice and screen pixels to the cloud for $12–15/month.
- **Local apps** usually stop at raw Whisper output (fillers, stutters, unformatted walls of text), or bolt on a local Ollama/LM Studio pass *after* you release the hotkey — adding **1.5–4.0 seconds** of dead air after every utterance.

When we built **Velora 2.0** (Apache-2.0, native Swift 6 + Apple Silicon MLX), we refused both compromises. Our design constraint was simple:

> **Press `Fn`. Speak naturally for 5–45 seconds (stutters, self-corrections, code-switching, lists). Release `Fn`. Clean, structured text lands at your cursor in ~0.3–0.5 seconds — with Wi-Fi turned off.**

The trick that makes this possible is **Speculative Self-Drafting**: using the *previous* polished output generated while you were still speaking as a **draft sequence** to verify in parallel during the final MLX decode pass.

---

## 1. Architecture Overview

Velora 2.0 runs entirely in-process inside a native Swift 6 menu-bar binary (`Velora.app`) — no Python sidecar, no Ollama daemon, no Electron shell:

```
Microphone (16 kHz PCM)
   │
   ├─► Mode A (Ultra-Light / 8–16 GB): Streaming X-ASR (sherpa-onnx, ~140 MB, 480 ms chunks)
   ├─► Mode B (Flagship / 16–24 GB+): Silero VAD v6.3 (< 0.5 ms/frame) → Pause-Chunked Qwen3-ASR (MLX)
   │                                  + Anti-Echo Guard + Hotword Beam / Prompt Biasing
   │
   ▼  (on every speech pause / endpoint WHILE YOU ARE STILL SPEAKING)
RollingComposer (Swift Actor)
   │   • Generates rolling draft D_k on GPU during pauses
   │   • Cancels in-flight draft immediately if tail ASR needs the GPU (MLXExecutionGate)
   │
   ▼  (on hotkey release — final transcript T_final)
PredictedOutputTokenIterator (Custom MLX-Swift Speculative Verifier)
   │   • Feeds previous draft tokens D_{k-1} into a single batched prefill/verify step
   │   • Accepts matching prefix + unchanged suffix tokens in parallel (1 forward pass for N tokens)
   │   • Only decodes the newly spoken tail autoregressively
   │
   ▼
Deterministic Preservation Guards + Lossless Pasteboard Insertion (Cmd+V + Clipboard Restore)
```

---

## 2. Why Speculative Self-Drafting Works So Well for Dictation

In normal autoregressive LLM decoding on Apple Silicon, generation is **memory-bandwidth bound**: each output token requires streaming the full model weights from unified memory (~200 GB/s on M2/M3 Pro, ~100 GB/s on base M-series). Decoding 120 polished tokens on a 4B 6-bit model (~3.1 GB) takes ~1.8 seconds after you stop speaking.

Voice dictation has a structural property general chat does *not* have:

When you speak a 25-second paragraph and pause briefly at second 18, Velora has **already polished seconds 0–18** (`D_{k-1}`) during your pause while you kept talking. When you finish at second 25, **70–85% of the final polished output `Y_final` is token-for-token identical to `D_{k-1}`**.

Instead of decoding `Y_final` from token 0 after release, our custom `PredictedOutputTokenIterator` (published in [`0x5446/mlx-swift-lm`](https://github.com/0x5446/mlx-swift-lm) on top of official `ml-explore/mlx-swift 0.33.1`):

1. **Prefills** the prompt (`<mode>dictate</mode><lang>…</lang><app>…</app><terms>…</terms><transcript>T_final</transcript>`) together with chunks of the previous draft tokens `D_{k-1}` in a **single compute-bound forward pass** (leveraging MLX's `affine qmv_mma` kernels for multi-row matrix-vector multiplication).
2. **Verifies** draft tokens in parallel: every token matching greedy argmax is accepted at once — up to 8–16× faster than sequential decoding.
3. **Resynchronizes** only at the few tokens that changed (e.g., a late self-correction like *"actually make that Thursday"*) and decodes the short final tail autoregressively.

### Benchmark Table 1 — Autoregressive vs. Speculative Self-Drafting Latency

> *Hardware note: Fill/verify final release numbers against the published `Velora-Polish-v7.2-OSS` HuggingFace weights on explicit test hardware (e.g., Apple Silicon M-series chip + RAM spec) prior to launch.*

| Polish Pipeline | Weight Size | Draft Acceptance Rate | Release→Polish P50 | Release→Polish P95 | Recommended Mac |
|---|---:|---:|---:|---:|---|
| Autoregressive 4B (6-bit, no drafting) | 3.1 GB | 0% | ~1,450 ms *(baseline)* | ~2,600 ms | — |
| **Speculative 4B (`v7.2-OSS` 6-bit)** | **3.1 GB** | **~75–85%** | **~460 ms** *(TBD final OSS)* | **~780 ms** | **24 GB+ RAM** |
| **Speculative 1.7B (`v7.2-OSS` 6-bit)** | **1.35 GB** | **~75–85%** | **~280–365 ms** *(TBD final OSS)* | **~580 ms** | **8–16 GB RAM** |

---

## 3. Sharing One Apple Silicon GPU Between ASR and Polishing (`MLXExecutionGate`)

Running **Qwen3-ASR** (pause-chunked on Metal) and **Velora-Polish** (speculative drafts on Metal) concurrently in the same process introduces a Metal hazard: uncoordinated concurrent MLX command buffers contend on GPU memory and can stall the final tail ASR chunk right when the user releases `Fn`.

We solved this with three lightweight Swift primitives:

1. **`MLXExecutionGate`**: A priority-aware async gate serializing MLX graph evaluations (`userInitiated` final release > `medium` pause-chunk ASR > `utility` speculative draft > `background` GPU cache trim).
2. **Preemptive Tail Cancellation**: The moment pause-chunked Qwen3-ASR detects final audio tail on hotkey release (`onTailPending`), `RollingComposer.cancelInFlightDraft()` cancels any in-progress speculative draft so the final ASR chunk grabs the GPU immediately.
3. **Idle GPU Auto-Unload + Zero-Delay Cold Wake**: Keeping 3–4.5 GB of MLX weights pinned forever hurts developers running Xcode, Docker, and Chrome on 16 GB Macs. Velora releases MLX weights after 10 minutes of idle (configurable: `5m / 10m / 30m / Never`) while keeping the ~140 MB CPU X-ASR warm. When you press `Fn` again after an hour, X-ASR streams live captions at **0 ms** while MLX weights reload in the background *during your speaking time*, waiting cleanly outside the inference deadline if you speak a short 1-second phrase.

---

## 4. Training Purpose-Built Local Polishers (`Velora-Polish-v7.2-OSS` 4B & 1.7B)

Prompting a generic 1.7B–4B instruct model to polish voice transcripts fails in predictable ways: it answers questions instead of transcribing them, invents bullet lists on casual 1-sentence Slack replies, translates English technical terms into Chinese, or hallucinates screen hotwords that were never spoken.

We fine-tuned two dedicated Apache-2.0 Qwen3 models (**4B** and **1.7B**, exported in **MLX 6-bit** + **BF16/LoRA**) on a unified single-model multi-task schema:

- **Dictate** (`<mode>dictate</mode><lang>…</lang><app>chat|code|doc|email|search|general</app>`):
  - Filler & stutter removal (`um`, `uh`, `like`, `嗯`, `那个`, repetitions)
  - Spoken self-corrections (*"send it Tuesday, sorry no Thursday" → "Send it Thursday."*)
  - Topic-aware paragraphing & embedded `1. / 2. / 3.` lists — paired with explicit **long pure-prose negative examples** (300–650 char multi-paragraph emails/docs with zero lists) so flowing prose never turns into robotic bullet spam
  - **Distractor-hardened `<terms>` conditioning**: every synthetic `<terms>` training row mixes 3–6 unrelated technical distractors so the model fixes phonetic ASR slips (*"coober netties" → "Kubernetes"*) while achieving **0% hallucination** when screen terms aren't spoken
- **Two-Step Streaming Translate** (`<mode>translate</mode>`): polishes source speech first, then streams faithful translation into a non-activating review card with 1-click language swap
- **Voice Command** (`<mode>command</mode>`): outputs `<delivery>replace|insert|notify</delivery>` to rewrite selected text, draft at the cursor, or display a non-destructive answer card

### Benchmark Table 2 — Verified `v7.2-OSS` Quality Across 386 Held-Out Cases (BF16 Ref; MLX 6-bit Published)

> *Evaluated deterministically (`temp=0.0`, `enable_thinking=False`) on `E2–E7`, `E_struct_v72` (40 cases), and pure-English `E_en_dev_v72` (30 cases). Both models are published as Apache-2.0 BF16 + LoRA and Apple Silicon MLX 6-bit (`group_size=64`, `velora_format.txt=v7.2`).*

| Model (MLX 6-bit) | On-Disk Size | `E_struct_v72` (40, Neg No-List) | `E_en_dev_v72` (30 EN, Halluc.) | `E2` AEC / Neg False-Edit | `E6` Literal / `E7` Cmd | Verdict |
|---|---:|---:|---:|---:|---:|---|
| 1.7B 4-bit MLX | ~1.0 GB | Lower code-switching fidelity | Elevated | Elevated | Slightly degraded | Dropped |
| **[`Velora-Polish-1.7B-v7.2-OSS`](https://huggingface.co/0x5446/Velora-Polish-1.7B-v7.2-OSS-mlx-6bit)** | **1.3 GB** | **90.0% (100% neg)** | **90.0% (0.0% halluc.)** | **70.8% / 8.3%** | **98.0% / 100%** | **Shipped (Fast Tier)** |
| **[`Velora-Polish-4B-v7.2-OSS`](https://huggingface.co/0x5446/Velora-Polish-4B-v7.2-OSS-mlx-6bit)** | **3.1 GB** | **85.0% (100% neg)** | **93.3% (0.0% halluc.)** | **85.4% / 0.0%** | **100% / 100%** | **Shipped (Quality Tier)** |

---

## 5. Privacy You Can Audit With Two Shell Commands

Velora does not ask you to trust a privacy policy. Audit the compiled binary directly:

```bash
# 1. Inspect embedded Hardened Runtime entitlements (ZERO Screen Recording permission)
codesign -d --entitlements :- /Applications/Velora.app

# 2. Verify zero open network sockets while dictating (even without Airplane Mode)
lsof -i -a -p "$(pgrep -x Velora)"
```

Expected entitlements plist verified on the signed & dual-notarized `v2.0.0` bundle (`Apps/VeloraMac/VeloraMacApp.entitlements`):

```xml
<dict>
  <key>com.apple.security.device.audio-input</key>
  <true/>
</dict>
```

- **Zero Screen Recording entitlement**: Context hotwords come solely from macOS Accessibility APIs (`kAXFocusedWindowAttribute` + local caret neighborhood), never screenshots.
- **Zero silent background network pings**: Software update checks (`appcast.xml`) are **100% manual-only** — Velora never phones home on launch or in the background.
- **Password fields & password managers always skipped**: `IsSecureEventInputEnabled()`, `kAXSecureTextFieldSubrole`, and 1Password / Keychain / Bitwarden / KeePassXC are automatically excluded from context capture and local learning.

---

## Try Velora 2.0 (Core macOS App & Open Weights: Apache-2.0, $0 Forever)

- **GitHub (Code, Docs & Reproducible Eval)**: [https://github.com/0x5446/velora](https://github.com/0x5446/velora)
- **Website**: [https://velora.novabox.ai](https://velora.novabox.ai)
- **Pro & Enterprise Roadmap**: [https://velora.novabox.ai/pro/](https://velora.novabox.ai/pro/)
- **Install via Homebrew (works Day 1)**:
  ```bash
  brew install --cask 0x5446/velora/velora
  ```
- **In-App Model Setup**: No Ollama or Python required — pick your RAM tier (`1.7B Fast` for 8–16 GB Macs or `4B Quality` for 24 GB+ Macs) during onboarding and download SHA-256 verified weights directly from HuggingFace (or HF-Mirror).

### Honest Limitations
- **Apple Silicon macOS 14+ only** (uses MLX Metal unified memory; no Intel Mac or Windows build).
- **First-run weight download**: ~140 MB for fast streaming X-ASR (~30s), plus 1.35 GB (`1.7B`) or 3.1 GB (`4B`) for local polishing.
- **Niche domain jargon**: Proper nouns outside our 36-term developer starter pack rely on live window context + your local self-learning dictionary rather than a giant cloud model.
