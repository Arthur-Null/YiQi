# 一炁输入法架构与技术栈规范（ARCHITECTURE）

本文档记录经 Leader 与 Consigliere（`gpt-6.2-astra`）共同评审拍板的跨端架构决策、目录所有权及演进路线。

---

## 1. 五端技术栈总览

| 平台 | 输入法本体（IME） | 设置窗口与伴侣后台 | 同步与词库核心 |
| --- | --- | --- | --- |
| **macOS（桌面基准）** | 定制 Squirrel 1.1.2（源码补丁 `macos/inputmethod/`）+ 预编译 `rime-frost` | 原生 SwiftUI 设置窗（`macos/Sources/Settings.swift`）+ `NSApplication` 伴侣进程 | 共享 Swift Package `shared/YiQiCore`（收口自 `macos/Sources/` 与 `ios/Shared/`） |
| **Windows** | **源码编译定制 Weasel 0.17.4**（GitHub Actions `windows-latest` 构建，复用版本匹配预编译 `librime`）+ 候选框右侧切换按钮 + 独立 TSF GUID / IPC / 注册表 | Go 后台（`windows/app/`，托盘 + 剪贴板 + 快捷键 + 同步）+ **嵌入 WebView2 加载共享桌面设置页**（`desktop-ui/`） | Go `sync/client` + `sync/protocol` |
| **Linux** | 系统 `fcitx5-rime` / `ibus-rime` + 定制一炁 Fcitx5 浅/深色主题（`linux/themes/`） | Go 守护进程（`linux/app/`，本地 Unix Socket + 剪贴板 + 同步）+ **轻量 WebKitGTK 壳加载共享桌面设置页**（`desktop-ui/`）+ StatusNotifierItem 托盘 | Go `sync/client` + `sync/protocol` |
| **Android（移动基准）** | 基于 Trime `v3.3.13`（短期维护 `android/overlay/` + `android/theme/`，中期迁为锁定提交的独立 fork/submodule 取代脆性 `patch.py`） | Kotlin 原生一炁设置首页（去 Trime 残留壳，直达一炁设置） | Kotlin `QiSync.kt` / `QiDict.kt`（通过跨端 Golden Vectors 锁死协议一致） |
| **iOS** | 纯原生 UIKit 键盘扩展（`ios/Keyboard/`）+ `librime-static.xcframework` | SwiftUI 主应用（`ios/App/`），付费开发者账号 + App Group `group.im.yiqi.input` 共享数据 | 共享 Swift Package `shared/YiQiCore` |

---

## 2. 四项核心架构决策（ADR 摘要）

### ADR-001：桌面设置窗采用「macOS SwiftUI 基准 + Win/Linux 共享 WebView 前端」
- **背景**：当前 Windows 为 819 行裸 Win32 绝对坐标界面，Linux 为 758 行手写 C+GTK3 搭配 `strstr` JSON 解析，三端体验割裂且改一处动三份。
- **决策**：
  - 保留 **macOS SwiftUI** 作为可操作的桌面视觉与交互基准；
  - 新建 **`desktop-ui/`**（无框架或极简静态 HTML/CSS/JS，消费 `design/tokens.json`），随安装包发布；
  - Windows（WebView2，Win10/11 内置 + 安装器兜底）与 Linux（WebKitGTK，`.deb` 显式声明依赖）共用 `desktop-ui/`，前端仅负责「读状态 JSON + 发动作指令」，托盘、全局快捷键、剪贴板监听、WebSocket 同步继续由 Go 后台进程持有。
- **必测基线**：Win/Linux 实际安装包走完「打开设置 → 切换方案 → 关闭窗口 → 后台仍正常同步剪贴板」。

### ADR-002：Windows 输入法本体改为源码编译定制 Weasel 0.17.4（最高优先级）
- **背景**：旧 `windows/inputmethod/patch.py` 针对 0.16.3 且从未被构建脚本调用，更未将候选框「双拼/全拼」按钮接入绘制和点击处理；`build.ps1` 与 `build.sh` 直接解包官方 Weasel 0.17.4，导致 Windows 缺少候选框切换按钮且品牌/注册表与小狼毫冲突。
- **决策**：
  - 基于 Weasel 0.17.4 固定 commit 维护可审查源码补丁，在 GitHub Actions (`windows-latest`) 编译定制 Weasel 运行时（复用匹配版本的预编译 `librime` 以控制构建时长）；
  - 完整接入：候选框右侧「双拼/全拼」胶囊按钮绘制 + 鼠标命中检测 + 当前输入会话即时切换；独立 TSF CLSID、独立 IPC 服务名、独立注册表路径（`Software\YiQi\Weasel`）与用户目录（`%APPDATA%\YiQi\Rime`）；精简托盘避免与 `YiQi.exe` 双托盘冲突；移除 WinSparkle；
  - 对齐 [windows/installer/yiqi.nsi](../windows/installer/yiqi.nsi) 注册表键与进程终止逻辑；`build.ps1` 与 `build.sh` 统一消费同一份定制产物，缺件直接失败，禁止静默回退原版小狼毫。

### ADR-003：同步核心先做 Golden Test Vectors + Swift Package 收口
- **背景**：同步与加密逻辑在 Go、macOS Swift、iOS Swift、Android Kotlin 写了 4 份。
- **决策**：
  - 先建立跨语言 **Golden Test Vectors**（`tests/vectors/`），覆盖配对码解析、几千字中文含换行剪贴板、gzip 词库快照（校验解压后词条）、异组密钥解密失败，Go / Swift / Kotlin 三端测试互相读取校验；
  - 将 macOS 与 iOS 重复的 Swift 协议/加密/帧/快照编解码收口为共享 Swift Package（`shared/YiQiCore`，兼容 iOS Keyboard Extension），各端通过协议注入剪贴板、存储和 Rime 同步触发器；
  - 暂不引入 UniFFI / gomobile 等 FFI 层，优先保证现有已部署设备 100% 互通与极简构建。

### ADR-004：移动端采用声明式键盘契约 + Android 逐步摆脱脆性 `patch.py`
- **决策**：
  - 以当前已对标微信输入法的 Android 键盘冻结 V1 声明式契约 [design/mobile-keyboard.json](../design/mobile-keyboard.json)，覆盖键位顺序、相对宽度、浅/深色、候选栏状态优先级、动作语义；
  - 构建脚本由契约生成 Trime 主题片段与 iOS Swift 常量，平台原生层保留触摸手势、安全区、地球键、权限与生命周期处理；
  - Android 端中期将 `v3.3.13` 上生效的 431 行 `patch.py` 迁移为可审查的锁定 commit（fork/submodule），先复现现有 APK 输入体验再接入生成主题，确保变更可归因。

---

## 3. 目录所有权矩阵（防止并行写冲突）

| 目录 / 文件 | 主责角色 | 说明 |
| --- | --- | --- |
| `AGENTS.md`, `docs/`, `design/` | **Leader** | 规范、架构文档、设计 Token 与键盘契约（改前需评审） |
| `sync/`, `server/`, `rime/`, `scripts/`, `.github/` | **Backend** | 中转服务、协议、Go 客户端、词库构建脚本、CI/CD |
| `shared/YiQiCore/`（新建） | **Backend** | macOS/iOS 共享同步/协议 Swift Package |
| `windows/inputmethod/`, `windows/installer/`, `windows/build.*` | **Backend** | 定制 Weasel 源码编译、NSIS 安装包与构建脚本 |
| `desktop-ui/`（新建） | **Frontend** | Windows & Linux 共享现代卡片设置前端（消费 `design/tokens.json`） |
| `macos/Sources/Settings.swift`, `macos/inputmethod/` | **Frontend** | macOS 基准设置窗与候选框样式 |
| `windows/app/ui_*`, `linux/ui/`, `linux/themes/` | **Frontend**（壳接入需与 Backend 对齐 RPC） | Win WebView2 / Linux WebKitGTK 界面壳与 Fcitx5 主题 |
| `android/theme/`, `android/overlay/.../QiSyncActivity.kt`, `QiIcons.kt`, `QiBadgeDrawable.kt` | **Frontend** | Android 基准键盘外观与设置首页 |
| `ios/App/ContentView.swift`, `ios/Keyboard/` | **Frontend** | iOS 键盘（1:1 对齐 Android）与设置页 |
| `tests/vectors/`, `tests/rime/` | **Backend** | 跨端协议测试向量、Rime 回归测试 |
| `verify/`（新建） | **Leader / QA 子代理** | 实机/模拟器验收脚本与基线归档（验收由独立 `huddle spawn codex` 子代理执行） |

### 3.1 隔空传送（AirDrop）V1 模块归属

按 [协议 §5](SPEC_PROTOCOL.md) 与 [体验 §4](SPEC_UX.md) 新增下列职责。HTTPS 承载分块密文与定向收件箱，现有 WS 仅为本功能发送轻信令。沿用同组互信，提交后默认暂存 24 小时，校验保存并 ACK 后立即删密文。

| 模块位置 | 主责角色 | 新增职责 |
| --- | --- | --- |
| `sync/relay/` | Backend | 能力协商、设备目录、在线状态、传送状态机、组隔离、配额与回收 |
| `sync/protocol/`、`sync/client/`、`shared/YiQiCore/`、`android/overlay/` 中的 Kotlin 协议模块、`tests/vectors/airdrop.json` | Backend | Go、Swift、Kotlin 资料与信封、流式分块加解密、HTTP 客户端、对账和互操作向量 |
| `macos/Sources/`、`windows/app/`、`linux/app/` 的伴侣任务模块 | Backend | 常驻收发、自动安全落盘、ACK 与通知，设置窗只读状态和发动作 |
| `macos/Sources/Settings.swift`、`desktop-ui/`、Windows/Linux 原生界面壳 | Frontend | 桌面独立页、选文件、拖放与定位文件 |
| `android/overlay/` 与 `ios/App/` 的主应用页面和保存适配器 | Frontend | 前台查收、点击保存、系统选择器、权限与导出，向任务模块报告保存结果 |

传送任务只由桌面伴侣或移动主 App 持有。键盘扩展、输入法核心和已有剪贴板、词库数据流保持原样。

---

## 4. 分阶段执行路线图

### Phase 0：地基、规范与验收环境（当前）
- [x] 摸底代码库并识别全部体验与工程断层
- [x] 建立团队 Huddle 协作机制并完成 Consigliere 架构评审
- [x] 升级 `AGENTS.md`、落盘 `docs/` 四大规范、`design/tokens.json` 与 `design/mobile-keyboard.json`
- [x] 修复 `ios/project.yml` 防止 `xcodegen` 覆盖 `Info.plist` / `entitlements`，恢复 App Group `group.im.yiqi.input`
- [ ] 建立 `tests/vectors/` 黄金测试向量 + 补全 CI（覆盖五端并真跑 iOS 单元测试）
- [ ] 搭建 `verify/` 验收脚本（macOS 本机、iOS Simulator、Android AVD `qi`、Linux `archlinux`）

### Phase 1：高优先级主线 + 双基准定稿
1. **【P0 / Backend】Windows 定制 Weasel 0.17.4 源码编译链路**（ADR-002）：候选框右侧「双拼/全拼」按钮 + 独立品牌/TSF/注册表 + NSIS 对齐。
2. **【P0 / Backend】同步协议 Golden Vectors + `shared/YiQiCore` 收口**（ADR-003）+ 清理 `rime/` 冗余皮肤与 `windows/build.ps1` 重复词库逻辑。
3. **【P1 / Frontend】双基准视觉定稿**（消费 `design/tokens.json`）：
   - macOS 基准：设置窗与候选框统一品牌色，冻结桌面基准截图；
   - Android 基准：设置入口去除 Trime 残留外壳直达一炁设置页，冻结移动键盘基准截图。
4. **【P1 / QA】** Codex 在本机 macOS + Android AVD `qi` 完成基准端实测归档。

### Phase 2：全平台严格对齐
1. **【P0 / Frontend】iOS 1:1 对齐 Android**（消费 `design/mobile-keyboard.json`）：重构 `KeyboardView.swift` / `KeyboardTopBar.swift`（5 键底行、三态 Shift、滑移光标、空格显方案、`digits`/`number`/`symbols` 三层、一致工具栏与剪贴板气泡）→ Codex iOS Simulator 实测验收。
2. **【P0 / Frontend + Backend】Windows & Linux 设置窗升级为共享 `desktop-ui/`**（WebView2 / WebKitGTK）：现代卡片风 + 彩色状态圆点 + 深浅色跟随，彻底替换 819 行裸 Win32 与 758 行手写 C/GTK3 → Codex 在 `archlinux`（VNC）与 Windows 实测验收。
3. **【P1 / Backend】Linux Fcitx5 体验补齐**：浅/深色主题跟随与评估自动触发 Rime 用户资料同步（尝试消除 T2）。
4. **【P2 / Backend】Android 上游迁出 `patch.py`**：将 Trime `v3.3.13` 补丁转为锁定 commit 的可审查 fork/submodule。
