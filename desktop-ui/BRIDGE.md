# desktop-ui 桥接契约

Windows（WebView2）与 Linux（WebKitGTK）共用的一炁设置页。页面是纯静态的 `index.html` + `styles.css` + `app.js`，没有外部依赖，可以用 Go `embed.FS` 打进 `YiQi.exe` / `yiqi-ui`。

分工：**页面只负责显示宿主给的状态、把用户操作作为语义动作发给宿主。** 托盘、全局快捷键、剪贴板监听、同步连接、配对凭据、更新下载都在 Go 后台；页面不写 localStorage、不保存任何凭据。

## 1. 传输

| 方向 | Windows WebView2 | Linux WebKitGTK |
| --- | --- | --- |
| 页面 → 宿主 | `window.chrome.webview.postMessage(jsonString)`，宿主用 `TryGetWebMessageAsString` 取 | `window.webkit.messageHandlers.yiqi.postMessage(jsonString)`，宿主注册名为 `yiqi` 的 script message handler |
| 宿主 → 页面 | `ExecuteScript("window.yiqiRender(<json>)")`，或 `PostWebMessageAsJson(<json>)`（页面监听 `message` 事件，`{state:{…}}` 或直接是状态对象都认） | WebKitGTK ≥ 2.40：`webkit_web_view_evaluate_javascript(...)`；2.32–2.38：`webkit_web_view_run_javascript(...)`。见第 6 节 |

页面发出的消息**永远是 JSON 字符串**，形如 `{"action": "...", ...参数}`。两边都没有桥接对象时（直接用浏览器打开）自动进入 Mock 模式，见第 5 节。

## 2. 宿主 → 页面：状态快照 `window.yiqiRender(state)`

可以每次发完整快照，也可以只发变化的字段（页面做浅合并）。所有字段都可省略，省略时用默认值。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `version` | string | 当前版本号，底栏显示「版本 x」，更新卡片显示「当前 x」 |
| `platform` | `"windows"` \| `"linux"` | 只影响快捷键标签里 Meta 键叫 `Win` 还是 `Super` |
| `scheme` | `"flypy"` \| `"quanpin"` | 当前输入方式 |
| `hotkeyLabel` | string | 当前切换快捷键的显示文字，如 `Ctrl + Shift + 1` |
| `hotkeyIsDefault` | bool | 为 false 时显示「恢复默认」 |
| `hotkeyError` | string | 宿主拒绝 `setHotkey` 时的提示（橙色），成功时发空串 |
| `schemeNote` | string | 输入方式卡片底部说明；不发则用页面默认文案（Windows 措辞）。Linux 建议发「…也可以点任务栏的一炁图标切换。」 |
| `imReady` | bool | **只有为 `false` 时**才显示启用引导卡片 |
| `imGuide` | `{title, steps[], note, button}` | 引导卡片内容；`button` 为空串时隐藏按钮，点按钮发 `openImSettings` |
| `status` | `"unpaired"` \| `"connecting"` \| `"connected"` \| `"offline"` \| `"invalid"` | 与 `sync/client` 的 `Status` 取值一致；决定圆点颜色（已连接绿 / 未配对灰 / 其余橙） |
| `statusLabel` | string | 可选，覆盖默认状态文字（默认与 `Status.Label()` 相同） |
| `serverHost` | string | 状态行右侧与邀请中显示的服务器主机名 |
| `paired` | bool | 是否已在同步组中 |
| `inviteCode` | string | 非空且 `paired` 时进入邀请中态；6 位时显示为 `482 910` |
| `inviteSecondsLeft` | number | 邀请剩余秒数；页面以收到时刻为起点本地每秒倒计时。**每次发新的 `inviteCode` 时一并发送** |
| `busy` | bool | 加入 / 注册 / 添加设备进行中，相应按钮置灰 |
| `message` | string | 同步卡片里的提示 / 错误（橙色），空串隐藏 |
| `updateVersion` | string | 非空时显示更新卡片 |
| `updateMessage` | string | 更新卡片里的进度文字，如「正在下载… 42%」 |
| `updateBusy` | bool | 下载安装中，「下载并安装」置灰 |
| `checkMessage` | string | 底栏「检查更新」的结果（无新版本时显示） |
| `betaUpdates` | bool | 「接受测试版更新」勾选状态 |
| `theme` | `"light"` \| `"dark"` \| `""` | 强制浅 / 深色；空串或不发时跟随系统 `prefers-color-scheme`。宿主读得到系统深浅色时建议显式下发，见第 6 节 |

## 3. 页面 → 宿主：动作

| action | 参数 | 宿主应做的事 |
| --- | --- | --- |
| `ready` | — | 页面加载完成，宿主发送一次完整快照 |
| `chooseScheme` | `scheme` | 切换输入方式并写回全局状态，然后回发 `scheme`（页面已先行高亮） |
| `recordHotkey` | `active: bool` | 进入 / 退出录制。建议 `true` 时临时注销全局快捷键，免得按下当前组合键直接触发切换；`false` 时恢复 |
| `setHotkey` | `ctrl, alt, shift, meta: bool`, `key`, `code`, `label` | 见第 4 节；校验通过则落盘并回发 `hotkeyLabel / hotkeyIsDefault / hotkeyError:""`，否则回发 `hotkeyError`。无论成败都应恢复全局快捷键注册 |
| `resetHotkey` | — | 恢复默认快捷键并回发 |
| `join` | `server, code` | 加入同步组；过程中回发 `busy:true, message:"正在加入…"`，结束回发结果 |
| `register` | `server, code` | 注册新同步组，同上 |
| `startInvite` | — | 生成（或重新生成）邀请码，回发 `inviteCode` + `inviteSecondsLeft` |
| `stopInvite` | — | 结束邀请，回发 `inviteCode:""` |
| `leave` | — | 退出同步组（页面已做二次确认，宿主不必再弹窗） |
| `checkUpdate` | — | 手动检查，回发 `checkMessage`（或 `updateVersion`） |
| `installUpdate` | — | 下载并安装，持续回发 `updateBusy` / `updateMessage` |
| `setBetaUpdates` | `enabled: bool` | 保存开关并按新设置重新检查 |
| `openImSettings` | — | 打开系统输入法设置（引导卡片按钮） |
| `contentSize` | `width, height` | 页面内容尺寸（CSS 像素）变化时发送，宿主可据此调整窗口高度；可忽略 |

## 4. 快捷键录制

点「切换快捷键」按钮进入录制，页面捕获 `keydown`：

- 只按修饰键时显示 `Ctrl + Shift + …` 预览，继续等待；
- `Esc`（不带修饰键）取消录制；窗口失焦也取消；
- 没有 Ctrl / Alt / Meta 的普通键（F1–F12 除外）在页面就地拒绝，提示后继续等待；
- 其余组合发 `setHotkey`：
  - `ctrl / alt / shift / meta`：修饰键状态；
  - `code`：物理键位（`KeyA`、`Digit1`、`F5`、`Numpad3`、`Backquote`…），**宿主应以它为准**换算 VK 码 / Rime 键名，不受 Shift 与键盘布局影响；
  - `key`：浏览器给出的字符，仅供参考；
  - `label`：页面拼好的显示文字，宿主可直接采用，也可回发自己生成的 `hotkeyLabel`。

最终的 Rime 键名校验与落盘由 Go 后台负责，页面的检查只是为了即时提示。

## 5. 浏览器预览（Mock 模式）

直接用浏览器打开 `index.html` 即可。右下角半透明的条可以一键切换状态与浅 / 深色；所有按钮都有模拟回应（加入 → 已连接、添加设备 → 邀请码倒计时、检查更新、下载进度等），发出的动作打印在控制台。

URL 参数（可用逗号组合）：

```
index.html?state=unpaired|connected|inviting|offline|update|guide&theme=light|dark&devbar=0
```

例：`index.html?state=connected,update&theme=dark`；`devbar=0` 隐藏切换条，便于截图。不带 `theme` 时跟随系统深浅色。

## 6. 宿主接入注意（WebKitGTK / WebView2）

- **先注册再加载**：在 `load_uri` / `Navigate` 之前注册好 `yiqi` message handler（WebView2 的 `WebMessageReceived`），收到 `ready` 后再下发完整快照。
- **状态必须规范序列化**：用 JSON 库生成 `<json>` 再拼进 `window.yiqiRender(<json>)`，不要手工拼接字符串。
- **WebKitGTK 下发脚本的函数随版本不同**：`webkit_web_view_evaluate_javascript` 从 2.40 起才有；2.32–2.38 只能用 `webkit_web_view_run_javascript`（2.40 起标记弃用但仍可用）。C 代码按 `#if WEBKIT_CHECK_VERSION(2, 40, 0)` 条件编译；Go 绑定按目标发行版的库版本二选一。目前只在 WebKitGTK 2.54.3（archlinux）上实测过，2.32 未实测。
- **WebKitGTK 必须关闭 DMABUF 渲染**：Linux 宿主在创建 WebView 之前，若环境里没有 `WEBKIT_DISABLE_DMABUF_RENDERER`，就设为 `1`（例如 Go 里 `os.Setenv`，或 C 里 `g_setenv(..., FALSE)`）。在 archlinux（WebKitGTK 2.54.3）默认环境单变量复测已确认：DMABUF 渲染路径会导致深色时白底浅字、`contentSize` 尺寸通知不完整；只加这个变量、GTK 主题配置不动，显式深色、系统深色和尺寸通知全部恢复正常。
- **深浅色**：页面跟随 `prefers-color-scheme`，系统切换时给 `<html>` 打 `data-sys` 标记强制重新计算样式；按钮和输入框已关闭原生控件外观。宿主能读到系统深浅色（GtkSettings `gtk-application-prefer-dark-theme` / 桌面门户 `color-scheme`，Windows 注册表 `AppsUseLightTheme`）时，建议通过 `theme` 字段显式下发，变化时再发一次。
- **窗口关闭**：关窗只隐藏窗口（后台继续同步）；若宿主选择销毁 WebView，重新打开时会重新收到 `ready`，再发一次完整快照即可。

## 7. 隔空传送（F17A，SPEC_UX §4 / SPEC_PROTOCOL §5）

设置页首页「剪贴板与词库同步」卡片底部的「隔空传送」入口打开二级页（`‹ 返回` + 标题「隔空传送」）。页面只负责展示与发出语义动作，收发、加解密、保存与通知全部在常驻宿主进程里完成：关掉设置窗口照常后台收发。

### 7.1 安全边界（硬约束）

- **页面永远不传本地路径，宿主也永远不接受页面给的路径。** 桥上只有设备 ID、传送 ID、确认令牌、进度与展示用文字。
- 要发送的文件只来自原生宿主：
  - Windows：`airdropPick` 在设置窗口子进程里弹系统文件对话框（`GetOpenFileNameW`）；拖放由页面调用 `chrome.webview.postMessageWithAdditionalObjects(<airdropDrop JSON>, [File])`，宿主从 `ICoreWebView2File.Path` 取路径（运行时根据用户真实拖放给出，脚本伪造不了）。路径经 `WM_COPYDATA` kind `copyPicked`（0x59510004）交给主进程，主进程只接受来自自己设置窗口子进程句柄的消息；页面普通消息里的 `airdropDrop` 一律丢弃。
  - Linux：`airdropPick` 由 yiqi-ui 弹 `GtkFileChooserNative`；拖放在 WebView 的 `drag-data-received` 里先截下原生 URI 列表，页面松手发 `airdropDrop{deviceId}` 时才配对使用。路径经守护进程 RPC `{"cmd":"airdrop_send","to","path","drop"}` 交出；页面动作只能走 `{"cmd":"ui"}`，构造不出这条命令。
- 要定位的已保存文件只按传送 ID 在宿主本地记录里查（`airdropReveal{transferId}`）。

### 7.2 宿主 → 页面：`airdrop` 字段

```js
airdrop: {
  phase: 'unpaired' | 'checking' | 'ok' | 'upgrade' | 'auth' | 'network',
  message: '',                       // 宿主提示（网络原因、拒绝原因等）
  self: { id, name, formFactor },    // 本机（「本机」标记，可改名，不能发给自己）
  renameSeq: 0, renameError: '',     // 改名结果：seq 与页面发出的一致时才显示错误
  devices: [{ id, name, formFactor: 'desktop'|'mobile'|'tablet', online, lastSeenAt /* ms */, valid }],
  inbox:   [{ id, peerName, fileName, size, expiresAt, state, bytes, total, error, canReject, canCancel, canRetry }],
  records: [{ id, dir: 'out'|'in', peerName, fileName, size, time, state, bytes, total, error,
              canCancel, canRetry, canReveal, canReject }],
  pending: { token, deviceName, fileName, size } | null,   // 拖放后待确认的发送
}
```

- 设备已按「在线优先，再按最近活跃倒序」排好；`valid: false` 表示资料无法验证，页面显示「未知设备」并禁用发送。
- 发出状态：`sending` 发送中 / `waiting` 等待对方接收 / `received` 对方已接收（只在收到 `received` 回执后）/ `cancelled` / `rejected` / `expired` / `failed`。
- 收到状态：`ready` 待接收 / `receiving` 接收中 / `verifying` 正在校验 / `savedPending` 已保存，等待确认 / `saved` 已保存 / `cancelled` / `rejected` / `expired` / `failed`。
- `phase` 对应提示：`unpaired`「请先加入同步组，才能向其他设备传文件」+「去关联」；`upgrade`「当前中转服务器暂不支持隔空传送，请升级中转服务后重试」+「重新检查」；`auth` 认证失效；`network` 网络异常（列表仍显示最近一次结果）。

### 7.3 页面 → 宿主：动作

| action | 参数 | 说明 |
| --- | --- | --- |
| `airdropOpen` | — | 进入页面，宿主立即对账 |
| `airdropRetry` | — | 「重新检查 / 重试」：重新探测能力并对账 |
| `airdropPick` | `deviceId` | 「传文件」：宿主弹原生单文件选择器，取消不建任务 |
| `airdropDrop` | `deviceId` | 文件落在设备行上（文件本身走原生通道，见 7.1）；宿主核对后下发 `pending` 让页面确认 |
| `airdropConfirmSend` / `airdropDismissSend` | `token` | 确认 / 放弃拖放发送 |
| `airdropCancel` | `transferId` | 取消发送（页面先二次确认）或取消本地下载 |
| `airdropReject` | `transferId` | 拒收，中转副本随即删除（页面先二次确认） |
| `airdropRetryTransfer` | `transferId` | 发送失败用原文件重发；接收失败立即重收 |
| `airdropReveal` | `transferId` | 在资源管理器 / 文件管理器中定位已保存文件 |
| `airdropRemoveDevice` | `deviceId` | 从列表移除（不撤销同步资格，重新上线后再次出现） |
| `airdropRename` | `name`, `seq` | 改本机名称：去首尾空白后 1–128 字节、无控制字符 |

「关联我的其他设备 → 去关联」沿用 `startInvite`（已入组）或回首页填写服务器地址（未入组）。

### 7.4 宿主行为

- 收件全自动：收到 `file-ready`、启动与重连时，把 ready 的文件流式下载、校验、解密，保存到下载目录下的 `YiQi` 文件夹（Windows 取 Known Folder `FOLDERID_Downloads`，Linux 取 XDG `XDG_DOWNLOAD_DIR`，缺省 `~/Downloads`），然后确认并发系统通知「文件已保存到下载目录中的 YiQi 文件夹」，点击可在资源管理器 / 文件管理器中定位。
- 发送前宿主侧核对：只接受单个普通文件（文件夹或多个文件 →「一次只能发送一个文件」），不超过 100 MiB（恰好 104857600 字节允许）。
- 浏览器预览：`index.html?state=airdrop&view=airdrop`（另有 `airdropUpgrade`）。
