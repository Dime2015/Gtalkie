<div align="center">
  <img src="docs/icon.png" width="112" height="112" alt="Gtalkie Icon" style="border-radius: 24px;" />
  <h1>Gtalkie</h1>
  <h3>苏格拉底念经 · 用耳朵听 AI 深度回答的原生 iOS / iPadOS 私人播客客户端</h3>
  <p>
    把深度思考大模型变成你散步、通勤时的随身知识播客：<br/>
    长文深度回答流式转自然人声、锁屏揣兜稳定连播、原文词级对齐与点词即播、三层本地活记忆与个人资料库。
  </p>
  <p>
    <img src="https://img.shields.io/badge/Platform-iOS%2018%2B%20%7C%20iPadOS%2018%2B-D97757?style=flat-square" alt="Platform" />
    <img src="https://img.shields.io/badge/Swift-6.0%20%7C%20SwiftUI-141413?style=flat-square" alt="Swift 6" />
    <img src="https://img.shields.io/badge/Storage-Local%20SQLite%20%2B%20Keychain-6B6A64?style=flat-square" alt="Local First" />
    <img src="https://img.shields.io/badge/License-MIT-D97757?style=flat-square" alt="MIT License" />
  </p>
</div>

---

## 为什么做「苏格拉底念经」？

深度和 AI 聊一个复杂话题时（比如历史脉络、制度演进、技术底层机理），开高思考模式得到的长篇回答非常过瘾，但想在**散步、通勤、做家务时用耳朵听完**，现有官方客户端几乎都踩了三个坑：

1. **锁屏 / 熄屏即断**：思考耗时稍长或手机自动锁屏，SSE 连接与语音播报立刻中断，走路得不停点亮屏幕；
2. **现成实时语音模型太浅**：Speech-to-Speech / Live 语音模型为了追求毫秒级低延迟，通常参数偏小、回答很短，没法追根究底；
3. **朗读体验割裂**：读 Markdown 表格/列表机械生硬，而且语音条不可拖动、切段错位，想回听某一句只能从头听起。

**Gtalkie（苏格拉底念经）** 用原生 Swift 6 / SwiftUI 从零构建，直连官方大语言模型与高质量中文 TTS，把「长思考深度文字」与「播客级后台听读」真正合二为一。

---

## 核心特性

### 1. 深度思考长文 × 听觉优先口语排篇
- **直连 Gemini 旗舰思考模型**：支持 `Gemini 4 Neon` / `Carbon` / `Hydrogen` / `3.1 Pro` / `3.8 Flash`，可一键切换 **轻度 / 均衡 / 深度** 思考强度与 **Google Search Grounding** 联网搜索（默认关闭以省额度，输入框旁一键开启）。
- **听觉优先 System Prompt**：保持维基百科纵深 + 博学老友围炉长谈的思辨质感，自动约束以自然连贯的口语段落组织内容，避免 Markdown 表格、代码块符号等纯视觉排版污染听感；同时明确要求不阿谀奉承、主动给出反方视角。
- **内置成本压缩**：支持「旧轮次摘要压缩（最近 2 轮原样保留，更早对话后台滚动摘要）」与「追问自动轻思考」，显著降低长对话 Token 消耗。

### 2. 双引擎流式自然人声播讲 + 锁屏揣兜稳播
- **OpenRouter & Gemini 双 TTS 引擎**：
  - **OpenRouter（默认推荐）**：接入豆包 `bytedance-seed/seed-tts-3-0`（内置 7 款中文播客音色，原生透传中文讲述风格 `instructions`），并支持 `Qwen 3.1 TTS Flash`、`Qwen3 TTS 1.7B`、`StepAudio 3 TTS` 自由切换，自然段直出、中文声调稳定、无 10 RPM 限流困扰；
  - **Gemini 原生 TTS**：支持 `gemini-3.8-flash-tts` / `gemini-3.8-flash-lite-tts`，内置客户端 8 RPM 节流与 429 自动退避恢复。
- **边生成边开讲 + 本地离线缓存**：按自然段切分流式合成，首段几秒内即刻开播；音频本地硬件压缩/落盘缓存（支持 300 MB 自动 LRU 上限），进地铁断网也能继续听、历史长回答随时回放。
- **完整播客级锁屏播控**：深度集成 `AVAudioSession (.playback)`、`MPNowPlayingInfoCenter` 与 `MPRemoteCommandCenter`，支持锁屏播控、**0.8× ～ 2.0× 实时变速不变调**、耳机线控暂停与 ±15 秒快进/后退；长思考阶段内置低功耗静音保活防锁屏断流。

### 3. 原文词级对齐 · 点任意词即播 · 全篇可拖动进度条
- **双阶段端侧词级强对齐（$0 离线、零起播延迟）**：
  - 每段音频落地 `0 ms` 即先通过「标点停顿加权模型」生成初版词时间表；
  - 随后在前台低优先级串行调用 Apple Silicon 端侧 `SpeechAnalyzer`（iOS 26+，约 30× 实时速）配合单调动态规划（Needleman-Wunsch）锚点强对齐，静默热升级为毫秒级真实词时间戳并持久化至 SQLite。
- **双击任意词精准起播 & 柔光暖雾高亮**：基于只读 TextKit `UITextView` 精确命中 UTF-16 字符坐标，**双击**正文任意字词自动吸附词首并立即定位开播（彻底消除单指滑屏与惯性刹停误触）；播放时当前段呈现极克制的柔光暖雾底色（零边框、零竖条、文字对齐不跳动）配合逐词柔和微高亮，**长按**支持原生划词复制与「引用」一键带入输入框追问。
- **播放自动跟随居中**：音频播放期间自动平滑推进并居中显示当前朗读区域；手动划屏浏览时立即让权，松手无操作 6 秒后静默自动弹回居中恢复跟随。
- **全篇虚拟时间轴可拖动进度条**：主界面底栏迷你播放条与全屏播放器均支持直接按住拖动到整篇回答任意时间点（包含尚未合成的后半段），拖动时正文高亮与时间实时联动；底栏保留「第一步回跳源对话 → 第二步展开大播放器」两步交互。
- **并行任务彻底隔离**：正在收听或中途暂停停留在旧回答时，提出新问题绝不抢占或串扰旧回答的播放上下文。

### 4. 三层本地「活记忆」与个人资料库（Notebook）
- **第一层 · 核心常驻档案（Core Profile）**：长期背景、知识结构、表达偏好与会随时间衰减的「当前聚焦（Active Focus）」，在 App 内完全透明可查看编辑；首次使用支持一键导入 PDF / Word / Markdown / TXT 等多格式资料生成初始记忆草案。
- **第二层 · 静默反思提炼器（Memory Diff）**：深度对话结束后，后台自动提炼结构化记忆增量（新增、演化覆盖旧观点、短期聚焦衰减），支持全自动演化或轻确认审核，并保留完整变更历史与一键回滚。
- **第三层 · 对话摘要卡片 + Notebook 资料库**：本地 SQLite `FTS5` 分词全文索引 + 轻量向量语义检索，提问时按需唤醒最相关的历史片段，也支持手动勾选挂载指定个人资料。

### 5. 本地额度统计、极简编辑风 UI 与严格能效合规
- **月度费用追踪与本地硬熔断**：基于 API 返回的 `usageMetadata` 本地实时估算本月支出，提供近 14 天趋势图、提醒线与硬熔断开关，防止误超预算。
- **暖象牙 / 暖炭黑双色编辑风 + iOS 26/27 原生 Liquid Glass**：悬浮操作按钮、迷你播放条与底部输入框全面采用苹果原生 `.glassEffect` / `GlassEffectContainer` 液态玻璃质感（iOS 18–25 自动回退原生毛玻璃），搭配无气泡杂志感排版、动态弦音细丝声纹、自动长高输入框与侧边栏文件夹归类，完整适配 iPhone 与 iPad 分屏/横竖屏。
- **后台零耗电 & 屏幕防休眠硬红线**：严格遵守 iOS 电源规范——永不阻止系统自动息屏（锁屏继续播客音频而非亮屏保活）；暂停、播完或切后台时立即停引擎、释放 `AVAudioSession`、停止前景定时器和端侧对齐任务，后台不播放时能耗趋近于 0。

---

## 架构概览

```text
Gtalkie/
├── App/
│   ├── GtalkieApp.swift                 # App 入口与场景生命周期
│   └── AppStore.swift                   # 全局状态机、流式对话、历史摘要压缩与并行协调
├── Core/
│   ├── Audio/
│   │   ├── AudioChunker.swift           # UTF-16 精确追踪的自然段切分器与时长估算
│   │   ├── PodcastPlaybackEngine.swift  # AVAudioEngine 变速无缝播控、全篇虚拟时间轴、锁屏保活
│   │   ├── WordAlignmentService.swift   # 标点加权瞬时对齐 + iOS 26 端侧 SpeechAnalyzer 强对齐
│   │   └── SpeechRecorder.swift         # App 内点击说话与实时语音转写
│   ├── Billing/
│   │   └── PricingAndQuota.swift        # 用量账本、单价估算与本地软提醒/硬熔断
│   ├── Memory/
│   │   ├── MemoryCoordinator.swift      # 三层活记忆、反思 Diff、FTS5 + 语义检索
│   │   ├── DocumentIngestionService.swift # 多格式个人资料导入解析
│   │   └── SystemPromptBuilder.swift    # 听觉优先提示词与可缓存静态前缀组装
│   ├── Models/
│   │   └── DomainModels.swift           # 对话、段落 UTF-16 索引、词时间戳、设置与音色模型
│   ├── Network/
│   │   ├── GeminiClient.swift           # Gemini SSE 流式思考、联网搜索、Embedding 与原生 TTS
│   │   ├── GeminiModels.swift           # API 请求/响应数据结构
│   │   └── OpenRouterClient.swift       # OpenRouter /api/v1/audio/speech 语音客户端
│   ├── Security/
│   │   └── KeychainStore.swift          # iOS Keychain 本机加密密钥存储
│   ├── Storage/
│   │   ├── SQLiteDB.swift               # 本地 SQLite3 + FTS5 + 词对齐持久化与无损迁移
│   │   └── AudioDiskCache.swift         # 32 kbps AAC 硬件压缩、MP3 缓存与 300 MB LRU 清理
│   └── Theme/
│       ├── GtalkieTheme.swift           # 暖象牙/暖炭黑配色与中英混排字体体系
│       └── GtalkieChrome.swift          # 弦音声纹、三体思考点、自动长高输入框等基础组件
└── Features/
    ├── Talk/
    │   ├── TalkView.swift               # 主对话界面、可拖动迷你播放条与模型选择器
    │   ├── GtalkieSyncedParagraphView.swift # TextKit 任意词点选与圆角微高亮段落视图
    │   └── PodcastPlayerSheet.swift     # 全屏播客播放器、倍速、章节目录与语音追问
    ├── Memory/
    │   ├── MemoryView.swift             # 活记忆档案、待审 Diff、版本回溯与 Notebook 管理
    │   └── MemoryBootstrapSheet.swift   # 首次投喂资料生成初始记忆向导
    ├── Sidebar/
    │   └── SidebarDrawerView.swift      # 左边缘滑出侧边栏、对话搜索、置顶与文件夹归类
    └── Settings/
        └── SettingsView.swift           # API 密钥、额度熔断、双引擎播客语音、模型与外观设置
```

---

## 环境要求

- **Xcode**：Xcode 16+（推荐 Xcode 16.4+ / iOS 26 SDK 以启用端侧 `SpeechAnalyzer` 毫秒级词对齐；iOS 18+ 设备均可运行，低版本自动降级为标点加权词对齐）
- **设备系统**：iOS 18.0+ / iPadOS 18.0+（原生支持 iPhone 与 iPad）
- **工程生成工具**：[XcodeGen](https://github.com/yonaskolb/XcodeGen)（可选，仓库已包含生成的 `Gtalkie.xcodeproj`）
- **API 密钥**：
  - **Gemini API Key**（必填，用于深度思考对话、联网搜索、语音整理、活记忆提炼与 Gemini 原生 TTS）
  - **OpenRouter API Key**（可选、强烈推荐，用于豆包 Seed-TTS 3.0 / Qwen / StepAudio 中文高自然度播讲）

> **隐私与直连说明**：Gtalkie 为纯客户端本地优先架构，不经过任何第三方中转服务器。你的 API Key 仅存储在 iOS 系统 Keychain 中，所有对话历史、活记忆档案、个人 Notebook 资料与音频缓存均保存在设备本地沙盒。

---

## 本地编译与运行指南

### 1. 克隆项目

```bash
git clone https://github.com/Dime2015/Gtalkie.git
cd Gtalkie
```

### 2. 配置自己的 Bundle ID 与签名 Team

仓库默认使用干净的开源占位配置（`PRODUCT_BUNDLE_IDENTIFIER = com.example.gtalkie`，自动签名）。在真机运行前，请按以下任一方式改为你自己的标识：

- **方式 A：在 Xcode 中直接配置（最简单）**
  1. 双击打开 `Gtalkie.xcodeproj`；
  2. 选中 `Gtalkie` Target → **Signing & Capabilities**；
  3. 勾选 **Automatically manage signing**，选择你的 Apple Developer Team，并将 **Bundle Identifier** 改为你的唯一标识（例如 `com.yourname.gtalkie`）；
  4. 连接 iPhone / iPad 或选择模拟器，按 `⌘R` 编译运行。

- **方式 B：通过 `xcodegen` 或命令行覆盖签名（适合自动化 / 手动 Profile 构建）**

  修改 [project.yml](project.yml) 后执行 `xcodegen generate`，或直接用 `xcodebuild` 命令行覆盖参数（无需改动仓库文件）：

  ```bash
  xcodebuild \
    -project Gtalkie.xcodeproj \
    -scheme Gtalkie \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    PRODUCT_BUNDLE_IDENTIFIER="com.yourname.gtalkie" \
    DEVELOPMENT_TEAM="YOUR_TEAM_ID" \
    build
  ```

### 3. 在 App 内填入 API Key

1. 启动 Gtalkie，打开 **设置 → API 密钥**；
2. 填入你的 **Gemini API Key** 并保存至 Keychain；
3. （推荐）在同一页面填入 **OpenRouter API Key**，保存后会自动切换语音引擎到 **豆包 Seed-TTS 3.0（温柔知识女）**；也可以在 **设置 → 播客语音** 试听并挑选喜欢的音色与语速。

### 4. 可选：使用探测脚本测试 API 连通性

项目附带零依赖 Python 探测脚本 [scripts/probe_gemini.py](scripts/probe_gemini.py)：

```bash
cp .env.local.example .env.local
# 在 .env.local 中填入你的 GEMINI_API_KEY（.env.local 已被 .gitignore 忽略）
python3 scripts/probe_gemini.py --models-only
```

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
