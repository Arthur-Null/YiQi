# 一炁输入法端侧语音识别（On-Device Dictation）规划方案

> **状态**：规划草案（暂不实现，待立项拍板）  
> **参考来源**：[Voxt: Extending the Quality-Latency Frontier of Speech Dictation](https://www.sglang.io/blog/voxt-dictation)（`sgl-project/sglang-omni`，Apache 2.0）  
> **评审结论**：建议后续立项时**先在 Apple Silicon macOS 上直接复用 Voxt 2 原生 C++ + MLX 核心做 Phase 0 原型验证**，达标后再以 `sherpa-onnx` 补齐五端；一炁自持录音、快捷键、词库热词、上屏、模型管理与权限体验。

---

## 1. 核心调研结论与关键约束

1. **Voxt 2 已彻底去 Python 化**：
   - 上游 [Voxt README](https://github.com/sgl-project/sglang-omni/blob/main/Voxt/README.md) 与 [原生 CMakeLists.txt](https://github.com/sgl-project/sglang-omni/blob/main/sglang_omni_mlx/native/CMakeLists.txt) 表明，其本地推理核心已采用 **纯 C++ + MLX**，并将 `qwen3_asr`、`silero_vad` 拆分为独立静态库（含 `realtime.cpp`）以及独立的 `qwen3_asr_server`。
   - **结论**：Apple Silicon Mac 上无需打包 Python，也无需从零用 Swift 重写 8 秒窗口缓存与实时解码，可直接封装上游原生 C++ MLX 核心为独立签名 Helper。
2. **iOS App Store 审核与系统红线**：
   - Apple 明确禁止自定义键盘扩展访问麦克风，且 [App Store 审核指南 4.4.1](https://developer.apple.com/app-store/review/guidelines/#extensions) 禁止键盘扩展启动除「系统设置」之外的其他 App。
   - **结论**：上架版 iOS 不能将「键盘 URL Scheme 跳主 App 录音再自动跳回」作为可靠方案；正式合规路径为主 App / 快捷指令启动听写 → 写入 App Group → 回到原 App 点候选气泡上屏。
3. **不直接捆绑模型与输入法本体**：
   - 基础安装包目标保持 **< 80 MB**，语音功能默认关闭、模型按需下载并做 SHA-256 校验，推理运行在独立进程/Helper 中，崩溃或内存回收不影响正常打字与剪贴板/词库同步。

---

## 2. 值得复用的 Voxt 三大工程思想

1. **增量识别与计算复用（8 秒编码窗口 + KV Cache）**：
   - Voxt 的 8 秒窗口是模型内部可独立计算的音频编码窗口；已完整窗口在 log-mel 特征不变时复用编码结果与 KV，松手时主要计算尾段残余音频，长语音配合 Silero VAD 在自然停顿处分段定稿并重对齐。
   - 官方 M4 评测中，松手后等待中位数由 1,502 ms 降至约 **226 ms**（注意：该结果依赖暖机、处理速率快于输入速率且缓存有效，实机冷启动/低端 CPU/额外润色会有差异）。
2. **把计算提前到说话期间**：
   - 录音线程持续采集、推理线程异步消费；稳定前文冻结、仅尾段修订；实时预览仅绘制在一炁浮层，确认后一次性上屏（避免反复删改用户正文或污染撤销栈）。
   - 后续如引入润色层，可对短句 0.5 秒停顿做投机润色（与最终识别不一致时回退原文），长句按语义段增量润色，热词与系统提示提前预填。
3. **用户词库自动成为语音热词（一炁独家优势）**：
   - 异步读取一炁已合并的 `rime_frost.userdb.txt` 快照（绝不直接打开运行中的 LevelDB，也不在按麦克风时触发 Rime 同步维护），过滤注释/删除项/单字/虚词/URL/号码/潜在隐私，按频次与相对活跃度提炼 **Top 50–150** 高价值专名（人名、项目名、技术缩写）。
   - 支持上下文注入的引擎（如 Qwen3-ASR）在说话时预填热词表，其余引擎用于候选纠错或可选润色；设置页提供查看、增删与总开关，换组/退组时同步清理缓存。

---

## 3. 五端可行性与引擎选型矩阵

> 模型大小为公开权重体积，内存预算为工程预留估计，延迟为建议验收目标，均待 Phase 0/真机实测校准。

| 平台 | 推荐端侧引擎与模型 | 按需下载体积 | 推理内存预算 | 暖机松手延迟目标 | 上屏主路径与关键限制 |
|---|---|---:|---:|---:|---|
| **macOS (Apple Silicon · 轻量)** | Voxt Native C++ MLX + `Qwen3-ASR-0.6B-4bit` | ~713 MB | 1.2–2 GB | 300–700 ms | 原型走 Accessibility，产品版走 `YiQiInput` IMK `insertText`（需核实最低 macOS 版本兼容性） |
| **macOS (Apple Silicon · 高配)** | Voxt Native C++ MLX + `Qwen3-ASR-1.7B-8bit`（含 draft） | ~3.2 GB | 4–6 GB | 250–600 ms | 同上；作为可选高精度档位 |
| **Windows** | `sherpa-onnx` 流式 Paraformer 或 SenseVoice INT8（CPU 优先；后续可评估 `llama.cpp` / ONNX Qwen3-ASR） | ~226–239 MB | 400–900 MB | 300–1,000 ms | 定制 Weasel TSF `ITfContext` 编辑会话经受控 IPC 提交；`SendInput` 仅作受限降级（UIPI 无法跨高权限进程） |
| **Linux** | 同 Windows（`sherpa-onnx` CPU 优先） | ~226–239 MB | 400–900 MB | 300–1,000 ms | Fcitx5 addon 通过 `InputContext` 提交 / IBus 引擎扩展（需独立插件开发；`xdotool`/`wtype` 不作全环境保证） |
| **Android** | `sherpa-onnx`（独立 `android:process=":voice"` 绑定服务） | ~226–239 MB | 400–900 MB | 400–1,200 ms | 可见 IME 持有 `AudioRecord` 录音，通过 `InputConnection.commitText()` 上屏；键盘隐藏/切焦点/电话抢占立即丢弃会话 |
| **iOS** | 系统离线 `Speech`（强制 `requiresOnDeviceRecognition = true`）或主 App `sherpa-onnx`；高配可选 `mlx-swift` 0.6B 4-bit | 系统自带或 239–713 MB | 0.4–2 GB | 识别 400–1,200 ms（另计切换） | 键盘扩展禁麦克风且受审核 4.4.1 限制；合规路径为主 App / 快捷指令听写写 App Group → 返回原 App 点候选气泡 `insertText()` |

### 安全与体验硬约束
- **严禁默认走系统剪贴板降级上屏**：一炁会跨设备同步剪贴板，写听写草稿到剪贴板极易引发隐私误同步与覆盖用户复制内容。
- **密码框与焦点安全**：所有平台在密码框禁止录音；切换输入框/焦点后不得静默把旧会话文字提交到新窗口；存在未上屏拼音组合串时先结束组合或暂缓听写。
- **录音与模型存储**：录音默认仅驻留内存不落盘；模型存放于独立应用数据目录，排除在词库/剪贴板同步和系统备份之外；空闲数分钟或内存吃紧时自动释放模型。
- **签名与合规**：移动端只按需下载模型权重数据，严禁动态下发可执行代码；桌面端推理代码随 Developer ID 签名组件分发。

---

## 4. 润色（去口癖 / 标点 / 改写）分层策略

| 模式 | 能力范围 | 隐私与资源 | 建议阶段 |
|---|---|---|---|
| **极速离线模式（默认）** | ASR 原文 + 模型自带标点 + 确定性规则清理 | 纯端侧、零额外显存、无外发 | **V1 默认** |
| **用户自配兼容 API / 本机 Ollama** | 去口癖、顺句、口语转书面 | 默认关闭；显式告知发送内容与目标，默认不传词库/录音/上下文，密钥存系统凭据库，超时回退原文 | **V2 可选** |
| **端侧小 LLM 润色** | 纯本地智能改写 | 需额外显存与下载量，高配桌面可选 | **V2/V3 可选** |

---

## 5. 架构抽象与分阶段路线图

### 统一抽象边界
```text
全局快捷键 / 键盘麦克风
         ↓
各端 VoiceSession（录音、权限、焦点代次、取消、密码框拦截）
         ↓
本机 VoiceEngine（Voxt Native MLX / sherpa-onnx / Apple Speech）
         ↓
稳定文本 + 可修订尾段 → 本地热词 / 可选润色
         ↓
各端原生上屏适配器（IMK / TSF / Fcitx5 / InputConnection / App Group 气泡）
```

### 分阶段规划（估算按熟悉仓库工程师计，不含商店审核等待）

| 阶段 | 核心交付 | 预计投入 |
|---|---|---:|
| **Phase 0（Mac 原型验证）** | 锁定 `sglang-omni` commit 编译原生 `qwen3_asr_server` + `silero_vad`；Swift 录音外壳实测 `0.6B 4-bit` vs `1.7B 8-bit` vs `sherpa-onnx` Paraformer 的延迟、内存、中英混说与热词效果；浮窗 + AX 上屏验证，**不改 `YiQiInput`** | 1–2 人周 |
| **Phase 1（macOS 产品化）** | Developer ID 签名独立语音 Helper、模型按需下载与 SHA-256 校验、设置页「语音输入」、IMK 稳定上屏、`rime_frost.userdb.txt` 热词提取、异常/内存回收与独立 QA 验收 | 3–5 人周 |
| **Phase 2（Win / Linux / Android）** | 三端接入 `sherpa-onnx` 统一引擎、Weasel TSF / Fcitx5 / Android `:voice` 服务原生上屏、设置页与权限对齐及独立 QA 验收 | 8–13 人周 |
| **Phase 3（iOS + 可选润色）** | 完成 T1 真机 App Group 闭环后的 iOS 主 App 听写 + 候选气泡上屏；开放可选自配 API / Ollama / 高配本地润色 | 4–8 人周 |

### Phase 0 核心验收门槛（决定是否进入 Phase 1）
- 测试语料覆盖普通话、中英混说、项目/人名专词、方言、噪声、自我纠正与无停顿长说，时长覆盖 `5s / 30s / 2min / 5min / 20min`。
- 暖机 Apple Silicon（如 M4）上，30 秒听写松手到最终 ASR 文本：**P50 ≤ 500 ms、P95 ≤ 1,000 ms**，长语音持续处理 **RTF < 1**（建议预留 ≥ 30% 余量）。
- 量化记录冷启动时间、峰值内存、CPU/GPU 占用、中文字符错误率（CER）与专名命中率；验证离线断网可用，以及杀掉语音进程不影响打字与同步。
- 按 `AGENTS.md` 铁律 #2，任何带 UI/交互的产品化阶段均须独立 QA 子代理完成真机/模拟器实测并留存前后截图与上屏文本。

---

## 6. 正式立项前待拍板的 5 项决策

1. **切入顺序**：是否先投入 1–2 人周做 macOS Phase 0 原型验证，达标后再扩其余四端？（推荐：**是**）
2. **跨端引擎异构**：是否接受 macOS 用 Voxt Native MLX（Qwen3-ASR），Windows / Linux / Android 用 `sherpa-onnx`，统一交互与语义？（推荐：**是**）
3. **macOS 默认模型档位**：初期提供 713 MB 轻量版（0.6B 4-bit）与 3.2 GB 高精度版（1.7B 8-bit + draft），按 Phase 0 实测确定默认推荐项？（推荐：**是**）
4. **润色能力节奏**：V1 是否先聚焦纯离线极速 ASR，二期再加可选自配 API / 本机 Ollama / 本地小模型润色？（推荐：**是**）
5. **iOS 交互基线**：是否接受 App Store 合规基线（主 App / 快捷指令启动听写 → 返回原 App 点候选气泡上屏）？（推荐：**是**）
