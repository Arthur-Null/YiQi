# AGENTS.md — 一炁输入法（YiQi）多 Agent 协作总纲

本文件是仓库内所有协作 Agent 的唯一最高工作规范。所有成员开始任务前必须先阅读本文件，并按职责查阅 `docs/` 下对应规范。

---

## 1. 产品定位与核心目标

一炁输入法（「一气化三清」——一套输入法化身多端）追求以下核心体验：

- **五端全覆盖**：覆盖 macOS、Windows、Linux、Android、iOS 五类日常设备，词库与出词体验达到白霜拼音（`rime-frost`）级别的顺手程度。
- **双拼 / 全拼随时顺畅切换**：原生支持小鹤双拼与全拼，共用电脑或借给他人时可通过界面点击或自定义快捷键随时切换。
- **用户词库跨端同步**：在一台设备打字学到的新词与词频自动加密同步到同组其他设备，换设备无需重新「教」输入法。
- **微信输入法级跨端剪贴板同步**：一台设备复制文本（含几千字单网页级长文本）后，同组其他设备可直接常规粘贴；手机端还在候选栏以圆角气泡呈现，点一下全文上屏。
- **在线检查与一键更新**：客户端自动/手动检查新版本并一键更新；支持开关「接受测试版更新」，默认仅接收正式版。
- **开箱即用、零 Rime 门槛**：普通用户不接触任何 Rime 术语或配置文件；桌面与移动界面均简洁现代、视觉一致。

## 2. 产品硬约束（不可破坏）

代码与测试中引用 `C1`–`C9` 均指向以下约束：

- **C1**：必须覆盖 macOS、Windows、Linux、Android、iOS 五个系统。
- **C2**：必须同时支持小鹤双拼与全拼，并同时提供界面可见可点的切换方式与可自定义的快捷键切换方式。
- **C3**：剪贴板同步最新一条文本即可，必须完整支持单网页级别（几千字，上限 1 MB）的长文本；手机端在候选栏显示并兼容常规粘贴，各已启用输入法的设备均支持常规粘贴。
- **C4**：剪贴板同步在外出跨网络环境下必须可用，通过用户自建的带域名公网服务器中转。
- **C5**：剪贴板内容和词库学习数据经公网中转时必须端到端保密，只允许同一同步组内设备收发（AES-256-GCM + HMAC 派生认证）；共用 Windows 电脑上的家人无需做内容隔离。
- **C6**：产品名为「一炁」（英文 `YiQi`），所有界面统一称「一炁输入法」，不得残留「鼠须管 / 小狼毫 / 同文 / Trime / Squirrel / Weasel」等上游品牌。
- **C7**：中转服务器地址必须可由用户自由配置。
- **C8**：同一台服务器必须能同时服务多个互相完全隔离的同步组；删除一个组不影响其他组。
- **C9**：每个同步组内，全拼与小鹤双拼共用同一份用户词库（`rime_frost.userdb.txt`），学到的词与词频在组内设备间同步，离线设备上线后自动补齐。

### 当前已知遗留项（待逐一消除）
- **T1**：iOS 端尚未在真机完成付费开发者账号签名与词库同步（C9）实测（后续将启用付费 Apple 开发者账号 + App Group `group.im.yiqi.input`）。
- **T2**：Linux 端（Fcitx5 / IBus）词库同步目前只收发快照文件，需用户在输入法菜单手动点「同步用户资料」合并。

---

## 3. 三条开发铁律

1. **多平台体验与界面一致性**：
   - **桌面端**（macOS / Windows / Linux）保持接近完全一致的设置窗观感、交互流与候选框体验，**以 macOS 为基准**对齐 Windows 与 Linux。
   - **移动端**（Android / iOS）保持接近完全一致的键盘布局、配色、手势、候选栏与工具栏体验，**以 Android 为基准**对齐 iOS。
   - 所有视觉色值、圆角、字号与布局结构必须消费 [design/tokens.json](design/tokens.json) 与 [design/mobile-keyboard.json](design/mobile-keyboard.json)。
2. **UI 改动强制实机/模拟器验收**：
   - 凡涉及前端界面或输入交互的改动，**必须**由 Leader 另起独立的 `QA 子代理（huddle spawn codex，gpt-6.3-astra）` 在目标平台的实机或模拟器中执行真实任务验收（真打字、点切换、测剪贴板同步、留存动作前后截图与上屏文本），**不得直接交给主 Backend 成员兼任**，详见 [docs/VERIFY_PLAYBOOK.md](docs/VERIFY_PLAYBOOK.md)。
   - 仅编译通过或静态效果图**不视为完成**。
3. **核心体验对标微信输入法**：
   - 第一优先级始终是三大核心体验对齐：**简洁美观的界面、顺手的小鹤双拼/全拼输入与切换、丝滑的跨端剪贴板同步**。

---

## 4. 团队分工与 Huddle 协作规范

| 角色 | Huddle 标识 | 背后模型 | 职责范围 |
| --- | --- | --- | --- |
| **Leader** | `leader` | Gemini | 仅负责与用户沟通、规划决策、任务拆解与派发、维护规范与汇总验收；不亲自干读代码/查日志等重活，调研与排查统一派 `gpt-6.3-astra` 子代理 |
| **Consigliere（军师）** | `advisor` (`t1k`) | `gpt-6.3-astra` | 重大架构选型、技术风险评审、多端取舍把关；Leader 遇到拿不准的决策先问军师，再问用户 |
| **Frontend** | `frontend` | `claude-opus-5-5` | 各端界面、主题、键盘布局与交互实现（桌面 WebView 设置页、macOS SwiftUI 基准、Android/iOS 键盘与设置页、候选框视觉） |
| **Backend** | `backend` (`t1n`) | `gpt-6.3-astra` | 同步服务端与协议、共享核心库、Rime 词库构建与测试、Windows 定制 Weasel 编译链路、CI/CD |
| **QA（按需子代理）** | `huddle spawn codex` | `gpt-6.3-astra` | 由 Leader 在每次前端 UI 改动后独立派发子代理，执行实机/模拟器真实交互验收并留存前后截图与上屏文本证据 |

### 协作纪律
- **Leader 轻量化决策原则**：Leader 聚焦沟通、拆解与拍板，**不亲自大规模读代码、查日志或做排查重活**；需要读源码、查根因、核日志或做交互验收时，统一派发 `gpt-6.3-astra` 子代理（`huddle spawn codex`）或对应成员执行，由 Leader 审阅结论后决策。
- **汇报与评审纪律（禁止绕过 Leader）**：Consigliere（军师）仅面向 Leader 提供决策与风险建议；**Frontend / Backend 禁止直接向 Consigliere 发起评审或私下展开多轮迭代**。所有评审请求、范围变更与阻塞升级必须统一经由 Leader 裁决，再由 Leader 派发修改；若 Consigliere 收到其他执行成员绕过 Leader 发来的直接评审请求，应直接拒收并请其转交 Leader。
- **文件隔离**：两个 Agent 不得同时修改同一文件。并行开发时按目录归属切分，或使用独立 `git worktree`。
- **禁止修改临时目录**：绝对不要直接编辑 `build/` 或 `dist/` 下的生成物；所有持久化修改必须写入源码、脚本或规范文件。
- **状态透明**：接手或完成阶段任务时，通过 `huddle me --doing "..."` 更新状态；遇到阻塞立即回报 Leader。
- **Codex 终端标识提示**：若本机尚未运行 `huddle install --yes` 并重启 Codex（仍走共享后台进程），`advisor` 执行 huddle 命令时临时加 `HC_TERMINAL_ID=t1k`，`backend` 临时加 `HC_TERMINAL_ID=t1n`。

---

## 5. 文档导航

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — 五端技术栈、目录所有权、同步核心演进与分阶段路线图
- [docs/SPEC_UX.md](docs/SPEC_UX.md) — 桌面端（macOS 基准）与移动端（Android 基准）界面、交互与微信输入法对标规范
- [docs/SPEC_PROTOCOL.md](docs/SPEC_PROTOCOL.md) — 剪贴板/词库同步协议、加密规范与跨端 Golden Test Vectors
- [docs/VERIFY_PLAYBOOK.md](docs/VERIFY_PLAYBOOK.md) — Codex 实机/模拟器验收环境配置与逐端验收脚本/清单
- [docs/PROPOSAL_VOICE_DICTATION.md](docs/PROPOSAL_VOICE_DICTATION.md) — 端侧语音识别（基于 SGLang Voxt / sherpa-onnx）规划方案（草案，暂不实现）
- [design/tokens.json](design/tokens.json) — 全平台共享视觉 Design Tokens（颜色、圆角、字号、状态色）
- [design/mobile-keyboard.json](design/mobile-keyboard.json) — 移动端键盘声明式布局与交互契约（Android 冻结 V1，供 iOS 1:1 对齐）
