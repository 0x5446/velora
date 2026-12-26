<div align="center">

<img src="Apps/VeloraMac/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="120" alt="Velora 图标" />

# Velora 2.0

**按下 `Fn`，自然开口。~0.3 秒，清晰成段的文字直接落在光标处——100% 离线。**

原生 Swift 6 + Apple Silicon MLX 端侧语音输入法、双步流式翻译与语音指令。<br/>
**零云端 · 零屏幕录制权限 · Mac 核心听写应用与开源权重（`Apache-2.0`）永久免费。**

[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B%20(Apple%20Silicon)-0A84FF?style=flat-square)](#环境要求)
[![Swift](https://img.shields.io/badge/Swift-6%20%2B%20MLX-F05138?style=flat-square)](Velora/Package.swift)
[![Privacy](https://img.shields.io/badge/inference-100%25%20离线运行-10B981?style=flat-square)](#可审计的隐私保护)
[![License](https://img.shields.io/badge/license-Apache--2.0-8B5CF6?style=flat-square)](LICENSE)
[![Website](https://img.shields.io/badge/官网-velora.novabox.ai-111827?style=flat-square)](https://velora.novabox.ai)

[官方网站](https://velora.novabox.ai) · [技术深度解析](docs/launch/TECH_BLOG_SPECULATIVE_MLX.md) · [Pro 与企业版路线图](https://velora.novabox.ai/pro/) · [English](README.md) · [简体中文](README.zh-CN.md)

</div>

---

## 一行安装（Apple Silicon，macOS 14+）

```bash
brew install --cask 0x5446/velora/velora
```

或前往 [GitHub Releases](https://github.com/0x5446/velora/releases) 直接下载经过 Apple 公证（Notarized）的 DMG 安装包。

> **零 Ollama · 零 Python · 零命令行折腾。** 打开 Velora，在引导页按你的 Mac 内存档位（`1.7B 极速` 或 `4B 旗舰`）一键下载模型——内置断点续传与 SHA-256 完整性校验，支持一键切换 **HF-Mirror 中国大陆加速镜像**。

---

<p align="center">
  <img src="docs/assets/hud-listening.png" width="440" alt="Velora 录音悬浮 HUD" /><br/>
  <em>说话时底部浮出的安静 HUD——绝不抢占当前窗口焦点，也不拦截鼠标点击。</em>
</p>

<p align="center">
  <img src="docs/assets/review-panel.png" width="660" alt="Velora 双步流式翻译卡片" /><br/>
  <em>双步流式翻译（Fn ⇧）：先秒出润色后原文，下方流式生成译文，支持原地编辑、一键互换语种与 ⌘⏎ 上屏。</em>
</p>

---

## 为什么选择 Velora 2.0？

市面上大多数 macOS 语音工具都逼你在体验与隐私之间二选一：

- **云端语音输入法**（$12–15/月）不仅把你的语音上传云端，很多还索要**「屏幕录制」**权限截屏取上下文。
- **传统本地开源方案**要么只输出满屏“嗯、呃”且毫无排版的 Whisper 原始转写，要么在松键后才调用 Ollama 润色，每说完一句要干等 2–4 秒。

**Velora 2.0 在一个纯原生 Swift 6 二进制里同时解决这两个痛点：**

1. **端侧 MLX 投机自草稿润色（~0.3–0.45 秒）**：在你说话的自然停顿期间，后台持续产出滚动润色草稿；松开 `Fn` 的瞬间，定制版 [`PredictedOutputTokenIterator`](https://github.com/0x5446/mlx-swift-lm) 通过单次批处理 Metal 前向计算**并行校验 75–85% 已有草稿 token**，只需自回归解码最后新说的尾巴。
2. **真正能直接发出的结构化文本**：自动清除口头禅与口吃、理解话中自纠（*“明天不对改成后天上午十点”*）、按主题自动分段并在适合时生成 `1. / 2. / 3.` 编号列表（同时针对长散文做负样本防滥用），并按当前应用（`Cursor/IDE`、`Slack/飞书`、`邮件`、`文档`、`搜索`）自适应排版。
3. **三个快捷键覆盖全部语音场景**：
   - **`Fn`** — **听写润色**，直接上屏到任意 App 光标处。
   - **`Fn ⇧`** — **双步流式翻译**，悬浮双语确认卡片，支持修改源文后 `⌘R` 仅重译、`⌘⏎` 上屏。
   - **`Fn ⌥`** — **语音指令**，选中文本原地改写、光标处直接起草，或在非侵入式卡片中给出回答。
4. **为真实主力开发机打磨**：按内存自动推荐模型档位、**空闲 10 分钟自动卸载 GPU 显存**（绝不与 Xcode / Docker / Chrome 抢内存）、**自定义语音短语（Snippets）**、**CoreAudio 麦克风选择器**、**36 个内置高频开发术语热词**、以及严格保护密码框的**本地自学习词典**。
5. **可自证的隐私底线**：零屏幕录制权限、零后台静默联网、更新检查仅手动触发、自动避开密码框与密码管理器。

---

## 可审计的隐私保护（两条命令直接验真）

无需轻信隐私声明，直接对安装好的 `.app` 二进制运行审计命令：

```bash
# 1. 检查 Hardened Runtime 签名权限声明（仅有麦克风，零屏幕录制权限）
codesign -d --entitlements :- /Applications/Velora.app

# 2. 听写过程中检查进程网络连接（应为空；或直接关闭 Wi-Fi 实测）
lsof -i -a -p "$(pgrep -x Velora)"
```

| 隐私承诺 | 技术实现与可验证边界 |
|---|---|
| **零屏幕录制权限** | `VeloraMacApp.entitlements` 仅声明 `com.apple.security.device.audio-input`。上下文热词仅通过 macOS 辅助功能 API（`AXUIElement`）获取焦点窗口信息，绝不截屏。 |
| **零后台静默联网** | 软件更新检查（`appcast.xml`）**100% 仅在用户主动点击「检查更新…」时触发**。无统计 SDK、无崩溃上报、无启动回传。 |
| **密码框与密码管理器全自动屏蔽** | 自动识别 `IsSecureEventInputEnabled()`、`kAXSecureTextFieldSubrole` 及 1Password / 钥匙串访问 / Bitwarden / KeePassXC，禁止读取上下文与记录学习反馈；语音短语展开结果也绝不写入本地纠错日志。 |
| **纯本地存储，一键清零** | 模型权重与可选本地历史全部保存在 `~/Library/Application Support/Velora/`，可通过设置一键清除，或通过 `brew uninstall --zap velora` 彻底卸载。 |

完整安全策略与漏洞反馈通道见 [SECURITY.md](SECURITY.md)。

---

## 竞品横向对比

| 维度 | **Velora 2.0** | Wispr Flow / Typeless | Superwhisper | VoiceInk / Handy |
|---|---|---|---|---|
| **价格与开源** | **核心版永久免费（Apache-2.0）** | $12–15 / 月 | 免费 / $8.49 / 月 | 买断 / 开源免费 |
| **100% 离线全链路** | **是（ASR + 润色 + 翻译）** | 否（云端 API） | 可选本地 | 本地识别为主（润色多依赖外置 LLM） |
| **屏幕录制权限** | **绝不索要** | 常索要 | 可选 | 不索要 / 可选 |
| **松键到润色上屏延迟** | **~0.3–0.45 秒（投机 MLX）** | ~0.4–1.0 秒（网络） | 本地 LLM ~1.5–4.0 秒 | 接 Ollama ~1.5–4.0 秒 |
| **自纠与 1-2-3 排版质量** | **专训 1.7B / 4B 润色模型** | 云端大模型 | 通用提示词 | 通用 / 原始转写 |
| **开源润色权重（`Apache-2.0`）** | **是（`4B` + `1.7B` 6-bit MLX）** | 否 | 否 | 仅上游 Whisper |
| **空闲 GPU 显存自动释放** | **是（默认 10 分钟，可配）** | 不适用 | 手动 | 因工具而异 |

---

## 核心架构：Apple Silicon 端侧投机自草稿

```text
麦克风输入（16 kHz PCM，支持指定 CoreAudio 设备）
   │
   ├─► 超轻路径（8–16 GB）：流式 X-ASR（~140 MB，sherpa-onnx，480 ms 分块，CPU 运行）
   ├─► 旗舰路径（16–24 GB+）：Silero VAD v6.3（< 0.5 ms/帧）→ 停顿分块 Qwen3-ASR（MLX）
   │
   ▼  （在你说话的停顿间隙后台抢跑）
RollingComposer（Swift Actor + MLXExecutionGate 优先级调度）
   │   • 停顿时在 GPU 产出滚动润色草稿 D_k
   │   • 松键尾段识别需要 GPU 时，立即抢占取消草稿任务
   │
   ▼  （松开 Fn，获得最终转写 T_final）
PredictedOutputTokenIterator（定制 MLX-Swift 投机校验器）
   │   • 单次批处理前向计算并行验证上一轮草稿 D_{k-1}（75–85% token 直接复用）
   │   • 仅自回归生成末尾新说出的少量 token
   │
   ▼
确定性保真护栏（数字 / URL / 代码标识 / 语言锁）→ 无损剪贴板还原上屏
```

完整技术文章见：[**`docs/launch/TECH_BLOG_SPECULATIVE_MLX.md`**](docs/launch/TECH_BLOG_SPECULATIVE_MLX.md)（官网阅读：[velora.novabox.ai/blog/speculative-mlx/](https://velora.novabox.ai/blog/speculative-mlx/)）。

---

## 内存档位与开源权重（`Apache-2.0`）

Velora 首次启动时会自动根据 Mac 统一内存大小推荐最佳本地组合（随时可在 **设置 → 模型管理** 切换）：

| Mac 统一内存 | 推荐语音识别（ASR） | 推荐本地润色模型（6-bit MLX） | 模型体积 | 典型润色延迟* |
|---|---|---|---|---|
| **8–12 GB** | 流式 X-ASR（CPU） | [`Velora-Polish-1.7B-v7.2-OSS`](https://huggingface.co/0x5446/Velora-Polish-1.7B-v7.2-OSS-mlx-6bit) | ~140 MB + 1.3 GB | ~0.3 秒 |
| **16 GB** | Qwen3-ASR 0.6B（英文）/ X-ASR（中英） | [`Velora-Polish-1.7B-v7.2-OSS`](https://huggingface.co/0x5446/Velora-Polish-1.7B-v7.2-OSS-mlx-6bit) | ~0.8 / 0.14 GB + 1.3 GB | ~0.3 秒 |
| **24 GB+** | Silero VAD v6.3 + Qwen3-ASR 1.7B | [`Velora-Polish-4B-v7.2-OSS`](https://huggingface.co/0x5446/Velora-Polish-4B-v7.2-OSS-mlx-6bit) | ~1.4 GB + 3.1 GB | ~0.45 秒 |

> **公开实测 `v7.2-OSS` 评测成绩（386 条盲测样本，BF16 基准；MLX 6-bit 已在 Apple Silicon 通过一致性校验）：**
> - **4B (`Velora-Polish-4B-v7.2-OSS`)**：`E2` 科技混说纠错 **85.4%**（干扰词误改率 **0.0%**）、`E6` 双步翻译保真 **100%**、`E7` 语音指令 **100%**（60/60）、`E_struct_v72` **85.0%**（负样本零伪列表 **100%**）、纯英文 `E_en_dev_v72` **93.3%**（干扰词幻觉 **0.0%**、音近热词召回 **100%**）。
> - **1.7B (`Velora-Polish-1.7B-v7.2-OSS`)**：`E2` 热词 **95.8%**、`E3` 列表 F1 **96.8%** / 分段 **100%**、`E7` 语音指令 **100%**（60/60）、`E_struct_v72` **90.0%**（负样本零伪列表 **100%**）、纯英文 `E_en_dev_v72` **90.0%**（干扰词幻觉 **0.0%**、音近热词召回 **100%**）。
> - 完整 Apache-2.0 源权重（BF16 + LoRA）同步开源：[`4B BF16`](https://huggingface.co/0x5446/Velora-Polish-4B-v7.2-OSS) · [`1.7B BF16`](https://huggingface.co/0x5446/Velora-Polish-1.7B-v7.2-OSS)。

所有模型统一存放在 `~/Library/Application Support/Velora/Models/`（可通过环境变量 `VELORA_MODELS_DIR` 覆盖），下载过程执行流式 SHA-256 校验，空闲默认 **10 分钟** 自动释放 GPU 显存（可选 `5 分钟 / 10 分钟 / 30 分钟 / 永不`）。

---

## 快捷键速查

| 操作 | 默认快捷键 |
|---|---|
| 听写并润色（按住说或轻按切换） | `Fn`（支持在设置中改为 `⌥Space` 等） |
| 双步流式翻译 | `Fn ⇧` |
| 语音指令（改写选中内容 / 光标起草） | `Fn ⌥` |
| 取消当前录音 | `Esc` |
| 翻译确认卡片：上屏 / 修改后重译 / 关闭 | `⌘⏎` / `⌘R` / `Esc` |

> **建议配合系统设置**：在 **系统设置 → 键盘 →「按下 🌐 键时」** 设为 **无操作**（或执行 `defaults write com.apple.HIToolbox AppleFnUsageType -int 0`，首次引导页也会自动检测提示）。

---

## 从源码构建

### 环境要求
- macOS 14+（Sonoma 及以上），**Apple Silicon (`arm64`)**
- Xcode 26+（Swift 6.3 工具链）与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）
- **无需 Apple 开发者账号**——默认 ad-hoc 签名（`CODE_SIGN_IDENTITY="-"`）开箱即编。

```bash
git clone https://github.com/0x5446/velora.git
cd velora

# 1. 运行 Swift 单元测试
cd Velora && swift test && cd ..

# 2. 生成 Xcode 工程并构建 Release 版 Velora.app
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

如果你需要频繁本地重编并保持 macOS 辅助功能权限不失效，可将 `LocalSigning.xcconfig.example` 复制为 `LocalSigning.xcconfig`（已 gitignore）填入你自己的 `DEVELOPMENT_TEAM`。详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

---

## 坦诚的局限性

- **仅支持 Apple Silicon macOS 14+**：深度依赖 Apple Silicon 统一内存与 MLX Metal 着色器（不支持 Intel Mac 或 Windows）。
- **首次启动需下载本地模型**：流式 X-ASR 约 140 MB，润色模型为 1.35 GB（`1.7B`）或 3.1 GB（`4B`）；下载完成后即可彻底断网使用。
- **极冷门专有名词**：内置 36 个高频开发术语热词之外的生僻词，依赖当前窗口上下文（`AXUIElement`）与你的本地自学习词典，而非云端超大参数 ASR。

---

## 仓库目录结构

```text
Apps/VeloraMac/          原生 macOS SwiftUI 菜单栏应用、悬浮 HUD、翻译卡片、模型管理与中英双语资源
Velora/                  Swift 6 核心包：音频、Silero VAD v6.3、X-ASR、Qwen3-ASR、MLX 投机润色引擎
Casks/velora.rb          Homebrew Cask 安装定义
site/                    官方网站源码（https://velora.novabox.ai）—— Cloudflare Workers 静态托管
docs/                    架构文档、模型策略、评测体系与全球发布资料包（docs/launch/）
scripts/                 打包公证脚本、双语/官网自动化测试与 v7.2 微调训练管线
```

## Open-Core 长期可持续承诺与路线图

**核心开源承诺：** Velora 的 Mac 核心听写、双步流式翻译、语音指令、本地热词自学习与 `Velora-Polish` 开源权重将**永久保持 Apache-2.0 协议并免费使用**——零账号、零遥测、绝不向核心听写功能加付费墙。

为了在不牺牲纯本地隐私底线的前提下支撑长期独立研发（**无论免费版还是未来可选增值服务，全线死守 100% 零数据留存 ZDR、绝不拿任何用户数据训练模型，隐私永不分级售卖**），我们规划了三层可选商业增值：

- **Velora Pro** *（可选）* — 100% 本地无 Bot 会议纪要与批量音视频转写、夜间插电本地静默 Personal LoRA 个人风格微调、本地 Git 代码库 / Obsidian 知识库语义上下文注入，以及 Voice-to-Agent / MCP 自动化工作流。
- **Velora Enterprise** *（可选）* — 面向金融、律所、医疗与研发团队的 MDM 内网分发包（Jamf / Kandji）、离线模型私有镜像、团队加密共享术语库、零外连合规审计包与行业词库私有微调。
- **Velora iOS + 真 E2EE 跨端同步** *（规划中）* — iPhone 配套端支持加密桥接自家 Mac 算力（`Mac-as-a-Brain`）、外出合盖时可选 100% ZDR 零训练云端加速，以及真端到端加密的跨设备词典/历史同步。

欢迎为优先开发的功能投票，或咨询企业合规试点（零第三方追踪）：**[velora.novabox.ai/pro](https://velora.novabox.ai/pro/)** · **[GitHub Discussions](https://github.com/0x5446/velora/discussions)**。

---

## 参与贡献与开源协议

欢迎提 Issue、提交 PR 或分享不同 Mac 机型的压测反馈——请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。

本项目遵循 **[Apache License 2.0](LICENSE)** 开源协议（详见 [NOTICE](NOTICE)）。应用源码与公开发布的 `Velora-Polish-v7.2-OSS` 模型权重均采用 Apache-2.0。
