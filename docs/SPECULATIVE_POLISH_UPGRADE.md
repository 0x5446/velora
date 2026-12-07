# Velora 升级方案：按论文方案全面重构（第三版）

版本：2026-11-18。依据：论文 *Speculative Regeneration over Streaming Input*（~/workspace/speculative-dictation；冻结说明 results/paper/v5-freeze.md；正文 paper/main.tex §3–§6），以及 2026-11 的 Mac 本地 ASR / LLM 运行时调研与实测。

目标：松键到上屏的延迟与润色效果都达到论文水平；结构简单、可依赖、可替换。

## 0. 一句话

录音中用流式识别器拿到只追加的已确认文字；每到识别端点就把全文重新润色一遍，提示只追加、前缀常驻缓存；上一版润色结果作为逐请求草稿精确校验；新端点到来才取消旧轮；松键给识别器补尾并结束，最后一轮在缓存与草稿上完成后上屏。ASR 与 LLM 都在 App 进程内运行，不再依赖 Python sidecar 与 Ollama（Ollama 只留作兜底）。

## 1. 选型（全部来自论文与调研结论）

| 环节 | 选型 | 依据 |
|---|---|---|
| 流式识别 | **X-ASR zh-en 流式 zipformer transducer，480 ms 块**（sherpa-onnx，int8，约 134 MB，Apache-2.0）；端点：尾部静音 0.3 s；松键时补 1.5 s 静音并发结束信号 | 论文 §5 管线原样；论文项目的流式 ASR 调研（本机可跑、原生流式、中英混说只有 X-ASR 与 Voxtral 可选）与 M4 Pro 实测：松键到识别完毕 40–68 ms、实时倍率约 17× |
| 识别运行方式 | **App 进程内**，用 sherpa-onnx 官方 Swift/C API（xcframework），不经 Python | 去掉 sidecar 进程、Python 环境与 IPC，启动与故障面都更小 |
| 润色模型 | **论文 v5.3 微调 Qwen3-1.7B**（LoRA 合并后转 MLX；量化档位按本机实测定）；temperature 0（贪心） | 论文 §6.4：质量与底座 4B 相当（realx v2 +1.2 [−1.5, +4.0] pp，3 pp 非劣界内），显著优于纯合成数据版本；Mac 上解码时间与参数量近似成正比 |
| 润色提示 | **论文定稿 v3.3 提示**（与训练时一致），提示结构：系统指令 + 转写，只追加 | 论文 §3：append-only prompt；微调时用的就是这份提示，换提示会偏离训练分布 |
| 推理运行时 | **MLX（mlx-swift-lm，App 进程内）**，MLX 核心钉在含 #4787 的提交（M4 上 8 行量化矩阵乘快 2.21×） | 调研：Mac 上最受认可、小模型解码最快的成熟开源方案（Ollama 0.40 起在 Apple Silicon 默认用 MLX）；所有运行时都不支持逐请求草稿，MLX 上自写校验循环 |
| 草稿 | **上一版输出作逐请求草稿**，分块精确校验（块大小按实测，约 8–16）；草稿失配后在已生成文本里重新对齐；草稿用尽时退化为从提示查找（等价论文的"只从本请求的提示与输出取草稿"） | 论文 §3–§6：草稿是决定性部件；论文 clean 设置下的 suffix decoding 只从本请求提示与输出取草稿 |
| 调度 | 识别端点触发整段重生成；**仅被取代时取消**；同一时刻最多一个在途；显式结束信号（松键）提交最后一轮 | 论文 §3 算法与 §6.3 消融（"有新文字就取消"P90 更差） |
| 上屏 | 最后一轮完成后整段粘贴（沿用 Velora 的目标 App 重激活与剪贴板恢复） | 论文的 T3 < T4 依赖逐字写入；往任意 App 反复粘贴不可靠，本期以 T4 为准，逐字上屏另立 |

## 2. 保留 Velora 已有的能力

- **热词纠错**：在已确认的识别文字上做确定性替换（同一段文字永远替换成同样结果），不破坏只追加。
- **规则地板与 deadline**：LLM 不可用或超时，照旧上规则清理结果。
- **保真护栏**：数字、URL、代码标识、术语、语种检查，照旧作用于最终输出。
- **学习闭环**：journal、观察、热词晋升不变。sound_alike / correction_history 若要进 LLM，只能追加在转写之后（不破坏前缀），并且要过评测才启用。
- **翻译模式**：本期沿用现有路径（整段识别后 Ollama 一次 compose + 确认卡）；输入模式稳定后再接同一调度。
- **App 格式路由**：v3.3 已含列表、段落、数字格式规则；Velora 的按 App 类型格式化先作为最终输出上的规则层保留，是否改为提示追加由评测决定。

## 3. 架构

```text
MacAudioCaptureService ──16 kHz 帧──▶ StreamingRecognizer（sherpa-onnx X-ASR，进程内）
                                         │ confirmed(text) / endpoint
                                         ▼
                                   RollingComposer（调度：端点触发、仅被取代时取消、松键提交）
                                         │ prompt = v3.3 系统指令 + 转写（只追加）, draft = 上一版输出
                                         ▼
                                   DraftDecoder（MLX 进程内：前缀缓存 + 草稿分块校验 + 取消）
                                         │ polished
                                         ▼
                      热词/规则地板/护栏（现有 compose 层） ──▶ 粘贴上屏
```

新增模块，各自单一职责：
- `StreamingRecognizer`（协议）+ `XASRRecognizer`（实现）：`start() / accept(samples) / finish() / events`。
- `DraftDecoder`：`generate(promptTokens, draftTokens, cancel) -> (tokens, stats)`；内部持有模型与常驻 KV 缓存，按最长公共前缀复用。
- `RollingComposer`：只有它知道调度；对外是 `begin / onEndpoint / commit`。
- `PolishBackend`（协议）：`MLXDraftBackend`（新，默认）与 `OllamaBackend`（现有逻辑，兜底与翻译模式）。

## 4. 实施顺序与验收

| 步 | 内容 | 验收 |
|---|---|---|
| S1 运行时与模型 | mlx-swift 分支（核心含 #4787，已编译、测试全过）；v5.3 1.7B 转 MLX；`DraftDecoder` Swift 实现 | 与 Python 参考实现逐 token 一致；草稿开/关输出一致率实测；最后一轮耗时（含草稿）p50/p90 |
| S2 流式识别 | sherpa-onnx xcframework 接入；`XASRRecognizer`；端点事件 | Velora 评测音频与论文中英真人子集：CER 不明显差于现有 SenseVoice；松键到识别完毕 ≤ 100 ms |
| S3 调度与集成 | `RollingComposer`；输入模式改走新链路；设置开关可回到旧链路 | 端到端可用；异常（模型未就绪、识别失败、超时）全部回落到规则地板或旧链路 |
| S4 评测 | 回放基准：论文主集 220 段与真人长段，按真实语速推流，记 T3/T4；质量：用论文评审流程（DeepSeek 主评、Kimi 第二）跑 realx v2、gentest、改口集，加 Velora 六套门禁 | T4 p90 相对现状显著下降（配对 bootstrap CI 不跨 0）；质量不低于论文 v5.3 的验收数字 |
| S5 收尾 | 翻译模式接入、包体积（MLX 内核运行时编译评估）、文档 | 另立 |

## 4.1 S2 实施记录（2026-11-18）

- **sherpa-onnx 版本改为 2.0.1**（不是 Velora 旧 venv 里的 1.13.3）：论文测试机与参考 venv 跑 X-ASR 用的都是 2.0.1，两版输出格式不同（1.13.3 出 "交易 ， 就"，2.0.1 出 "交易， 就"），v5.3 是按 2.0.1 的格式训练的。2.0.1 自带官方 SwiftPM 包（`SherpaOnnx.swift` + 静态 xcframework，URL 与 SHA-256 钉在上游清单里），`Velora/Package.swift` 直接 `exact: "2.0.1"` 依赖，`Package.resolved` 钉提交。
- 代码：`StreamingRecognizer` 协议与 `StreamingTranscript`（拼接/清理与 pipeline.py 的 `join`/`clean` 一致）在 `Velora/Sources/Velora/StreamingRecognizer.swift`；`XASRRecognizer` 单独成 `VeloraXASR` 模块（仅 macOS，iOS 不链接 onnxruntime）。识别器配置、端点、补尾照抄论文：greedy、4 线程、rule1 2.4 s / rule2 0.3 s / rule3 300 s、每个端点后 reset、松键补 1.5 s 静音 + input-finished。官方 Swift 封装类只持有一条 stream，input-finished 后不能复用，所以 stream 生命周期直接调官方 C API，配置与结果对象用官方 `SherpaOnnx.swift`。
- 录音：`MacAudioCaptureService.setSpeechFrameHandler` 在写 .caf 的同时经 `StreamingAudioResampler`（AVAudioConverter，跨缓冲保持滤波状态）送出 16 kHz 单声道帧。
- 安装：`scripts/setup_xasr.sh`（解析 Swift 包 + 下载校验模型到 `Models/`）；诊断：`VeloraDiagnostics asr-stream <wav>`；评测：`pocs/tuning/xasr_eval.py`，结果 `pocs/tuning/xasr-results.json`。

验收数据（M4 Pro；错误率按论文 bench_stream 的切分：汉字逐字、英文逐词，去标点大小写与口头禅，同一参考同一归一化）：

| 数据 | X-ASR 流式 | SenseVoice（现有 sidecar） | X-ASR 松键→识别完毕 p50 / p90 |
|---|---|---|---|
| 论文 zh_real（60 段，17–93 s） | **4.62%** | 9.93% | 60 / 81 ms |
| 论文 en_real（60 段，15–90 s） | **4.65%** | 5.34% | 59 / 78 ms |
| Velora AISHELL 中文（30） | **4.33%** | 7.52% | 49 / 67 ms |
| Velora ASCEND 中英混说（30） | **9.13%** | 15.15% | 48 / 72 ms |
| Velora LibriSpeech 英文（20） | 3.72% | **3.47%** | 49 / 73 ms |

论文集按 4 倍速推流，Velora 集按实时推流；两者的松键延迟一致。论文集里有 3 段延迟 0.2–5 s，是当时同机解压数据集抢 CPU 造成的，空闲时重跑为 54–74 ms，表中 p50/p90 不受影响。与论文 Python 管线（sherpa-onnx 2.0.1、50 ms 包、np.interp 重采样）逐段对比：字词差异 0.6%（中）/ 0.8%（英），错误率 4.76% / 4.55%，属同一水平；差异来自推流粒度（100 ms）和重采样器。注意：Velora 的 AISHELL 片段取自 AISHELL-1 训练集，两个模型都可能见过。

## 4.2 S3 实施记录（2026-11-19）

- **依赖**：`Velora/Package.swift` 新增 `VeloraMLX` 模块（仅 macOS，iOS 不链接 MLX），依赖本地分支 `~/workspace/mlx-fork/mlx-swift-lm`（`predicted-outputs`，含 `PredictedOutputTokenIterator`；它再依赖同级 `mlx-swift` 的 `mlx-core-main`）与 `swift-transformers`（Tokenizers）。路径默认取 `$HOME/workspace/mlx-fork/mlx-swift-lm`，可用 `VELORA_MLX_SWIFT_LM_PATH` 覆盖；分支发布后改成 URL 依赖。只用 MLXLLM/MLXLMCommon，没有用 MLXHuggingFace：它的分词器加载宏只是十几行适配代码，直接写在 `MLXDraftPolisher.swift` 里，省掉 swift-syntax 宏插件和 Xcode 的宏信任提示；mlx-swift-lm 的 FoundationModels trait 关闭。
- **提示与模型**：v3.3 提示原样随包（`Velora/Sources/Velora/Resources/polish_v3.3.txt`，测试校验 md5 70669430…）；user 段与训练一致 `<TRANSCRIPT>\n{转写}\n</TRANSCRIPT>`；贪心、关思考。模型 `Models/qwen3-1_7b-v53-mlx-4bit`，查找规则同 X-ASR（`VELORA_POLISH_MODEL_DIR` 优先）。
- **代码**（每个类型一件事）：
  - `DraftPolisher` 协议 + `PolishResult/PolishStats`（`Velora/Sources/Velora/SpeculativePolish.swift`）。
  - `MLXDraftPolisher`（VeloraMLX）：持有模型与一份 KV 缓存；按与上一次提示的最长公共前缀复用缓存；有草稿用 `PredictedOutputTokenIterator`（`maxDraftTokens 127 / baseDraftTokens 15 / lookupContext = 完整提示`），没有用 `TokenIterator`；遇 EOS 停；每个 token 之间检查取消；结束后把缓存裁回提示末尾。prewarm = 加载 + 跑一句短转写（编译内核、系统提示预填进缓存），约 3–4 s。调用由 `ModelContainer.perform` 串行。`firstTokenMS` 是到第一个输出 token 的时间：MLX 惰性求值，预填无法与第一轮解码分开计时。
  - `RollingComposer`（Velora，actor，用假 polisher 单测）：端点去掉标点空白后内容不变就跳过；新端点才取消在途一轮（新一轮先等旧一轮在轮间停下，polisher 不会并发）；松键 `commit(final)`：在途一轮恰好就是 final 则等它（"awaited"，不算被取代），已完成一轮覆盖 final 则直接用（"reused"），否则取消在途、以最新输出为草稿跑最后一轮（"regenerated"）。trace 记端点时刻、开始/取消/完成/失败数、final 来源与耗时。
  - `StreamedTranscriptASREngine` + `SpeculativeComposeEngine`：把流式结果接回现有 `PipelineOrchestrator`。后者算规则地板，对模型输出做 hard-replace 热词（模型看的是原始转写），再过语种护栏与保真护栏；润色缺失/超时/被拒都回落到规则地板。journal、学习、粘贴上屏不变。
- **App 集成**（`Apps/VeloraMac/MacSpeculativeDictation.swift` + `MacSystemInputController.swift`）：开关 `velora.speculativePolish.enabled`（默认开；开发者设置里可关回旧链路）。启动时后台加载 X-ASR 与 MLXDraftPolisher 并预热，期间不再预热 Ollama；两者都就绪后输入模式才走新链路，否则本次照旧走旧链路。录音开始建会话、接 16 kHz 帧；松键 `audioService.stop()` 送完尾帧后立即 `release()` 识别器，流水线里 `finish()` → `commit()`（4 s deadline，同旧 compose）。回落：模型缺失/加载中 → 旧链路；重采样出错或转写为空 → 旧链路（.caf 仍在）；commit 超时或出错 → 规则地板。翻译模式不变。
- **诊断**：`VeloraDiagnostics dictate-replay <wav>... [--speed 1] [--no-draft]`，须用 xcodebuild 构建（见 MODULE_DEBUG_RUNBOOK）。原 `main.swift` 改名 `VeloraDiagnostics.swift`（多文件时 `main.swift` 会被当成顶层代码，与 `@main` 冲突）。

回放验收（M4 Pro；论文 zh_real / en_real 各取 10 段，按文件名每 6 段取 1，17–93 s；实时推流，停说 350 ms 后松键；模型加载与预热不计；结果 `pocs/tuning/dictate-replay-s3.json`）：

| | T_asr p50 / p90 | T4 p50 / p90（草稿） | T4 p50 / p90（无草稿） |
|---|---|---|---|
| 中文 10 段 | 46 / 80 ms | 959 / 1790 ms | 4449 / 7903 ms |
| 英文 10 段 | 70 / 81 ms | 674 / 1084 ms | 6086 / 8224 ms |
| 合计 20 段 | 70 / 81 ms | **827 / 1501 ms**（最大 2207） | 5779 / 8224 ms（最大 8837） |

- 20 段的最后一轮都是 "regenerated"：松键补尾总会多出最后一个端点之后的文字，所以 T4 ≈ T_asr + 一轮带草稿的整段重生成。最后一轮输出中位 171 token，其中 89% 由草稿/提示查找直接接受；每段 4–21 次目标模型调用。T4 随输出长度增长，长段（300+ token）约 2 s。
- 草稿开/关的转写 20/20 相同，润色 13/20 逐字相同，其余 7 段差在个别标点、数字写法（"12"/"十二"）或一两个短语：4-bit 量化下多 token 校验与逐 token 解码不逐位一致（§5 第一条风险，已实测）。
- 2/20（英文）被现有保真护栏拒掉、回落规则地板：护栏把转写里的 "Uh-huh" 当成连字符标识符保护，而 v3.3 按规则删掉了这个口头禅。这是现有护栏的误报，改动会影响旧链路，留给 S4 评测一并处理。
- 无草稿时长段 T4 超过 App 的 4 s deadline，会回落规则地板；带草稿时本批最大 2.2 s。

## 5. 已知风险

| 风险 | 应对 |
|---|---|
| 量化模型上多 token 校验与逐 token 解码不逐位一致（MLX 已知问题） | S1 实测一致率；不足时用 8-bit/bf16 或合入社区逐位一致内核（mlx #4819） |
| X-ASR 在 Velora 场景准确率不如 SenseVoice | S2 以 CER 为硬指标；不达标时用 VAD（sherpa-onnx 自带 Silero/TEN）+ SenseVoice 分段流式替代，其余架构不变 |
| v5.3 微调模型不认识 Velora 的额外上下文 | 本期提示与训练一致；额外上下文只在转写之后追加并经评测 |
| MLX 内核文件约 200 MB | S5 评估运行时编译内核；模型本身约 1 GB 也需下载策略 |
| mlx-swift 分支维护 | 只含核心版本与一行适配；官方发版后切回 |

## 附录：现状代码位置

- 会话生命周期：`Apps/VeloraMac/MacSystemInputController.swift`（`startRecording` :759、`stopAndRunPipeline` :867、`makePipeline` :1352）
- 录音：`Apps/VeloraMac/VeloraMacApp.swift:718` `MacAudioCaptureService`
- ASR：`Velora/Sources/Velora/SenseVoiceASREngine.swift`、`scripts/sensevoice_sidecar.py`
- 润色：`Velora/Sources/Velora/LocalModelEngines.swift`（`compose` :811、user 段拼装 :864-899、`OllamaPromptLibrary` :1413、`OllamaLocalClient` :1543）
- deadline：`Velora/Sources/Velora/TextComposition.swift:281`
- 协议：`Velora/Sources/Velora/PipelineContracts.swift:478-515`
- mlx-swift 分支：`~/workspace/mlx-fork/mlx-swift`（branch `mlx-core-main`，commit 509ba7c）
