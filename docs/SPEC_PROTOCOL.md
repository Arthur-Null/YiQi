# 一炁输入法同步协议与测试规范（SPEC_PROTOCOL）

本规范定义跨端剪贴板同步（C3/C4/C5/C7/C8）与用户词库同步（C9）的线上契约。Go、Swift（`shared/YiQiCore`）与 Kotlin 实现必须 100% 严格遵守，并通过 `tests/vectors/` 中的黄金测试向量交叉验证。

---

## 1. 密钥与配对码（C5, C7）

- **配对密钥 `K`**：32 字节密码学安全随机数。
- **配对码格式**：
  ```text
  qi://pair?s=<url_encoded_server_url>&k=<base64url_no_padding(K)>
  ```
- **密钥派生（HMAC-SHA256）**：
  - `auth_raw = HMAC-SHA256(key=K, msg="qi-auth-v1")`
  - `auth_token = base64url_no_padding(auth_raw)`（客户端连接中转服务时用于认证）
  - `verifier = base64url_no_padding(SHA256(utf8(auth_token)))`（服务器侧存储的同步组标识与校验摘要，服务器永不接触 `K` 与明文）
  - `enc_key = HMAC-SHA256(key=K, msg="qi-enc-v1")`（32 字节 AES-256-GCM 密钥）

---

## 2. 加密帧与传输限制（C3, C5, C9）

WebSocket 帧统一为 UTF-8 JSON：

```json
{"t": "<type>", "d": "<base64_std_ciphertext>", "f": "<device_id>", "j": "<join_id>"}
```

| 常量 | 值 | 说明 |
| --- | --- | --- |
| `MaxText` | `1 << 20` (1 MiB) | 单条剪贴板明文上限，完整覆盖几千字网页长文本 |
| `MaxDict` | `2560 << 10` (2.5 MiB) | 单设备 gzip + AES-GCM 密文上限（Base64 编码前；编码后约 3.33 MiB，含 JSON 封装仍远小于 4 MiB `MaxFrame`，保持与现有已部署中转服务 100% 兼容） |
| `MaxFrame` | `4 << 20` (4 MiB) | 单个 WebSocket 帧硬上限（与既有 `yiqi-relay` / macOS / iOS `maximumMessageSize` 保持一致） |

### 2.1 剪贴板帧（`t = "clip"`）
- 明文 JSON：`{"id":"<uuid>","from":"<device_id>","ts":<unix_ms>,"text":"<utf8>"}`
- 加密：`AES-256-GCM(key=enc_key, nonce=12B_random, plaintext=json, aad=empty)`
- 编码：`d = base64_std(nonce || ciphertext || 16B_tag)`
- **接收端语义**：
  - 忽略 `from == self.deviceID` 或 `ts <= lastTS` 或内容与当前系统剪贴板相同的消息，防止回环；
  - 写入系统剪贴板（保证常规粘贴立即可用）；
  - 移动端同时推送到候选栏圆角气泡（100 秒内有效），点击后全文上屏并标记已消费。

### 2.2 用户词库快照帧（`t = "dict"`）
- 源文件：Rime 导出的 `rime_frost.userdb.txt`（小鹤双拼与全拼共用同一份用户词库）。
- 压缩与加密：`AES-256-GCM(key=enc_key, nonce=12B_random, plaintext=gzip(text), aad="dict")`
- 字段 `f` 携带 `device_id`（必须匹配 `^[A-Za-z0-9_-]{1,64}$`），服务器按 `(group_verifier, f)` 各自保留最新一份密文，离线设备重连后自动下发同组其他设备的最新快照。
- **防循环上传指纹**：对快照按行过滤掉 `#` 开头注释头后计算 SHA-256，仅当词条指纹发生变化时才上传。
- **同步节奏**：连上服务器后 5 秒首次同步，之后每 30 分钟定时同步；收到他端新快照后防抖 20 秒触发本地合并（iOS 正在打字组合时推迟至空闲后执行）。

---

## 3. 多同步组隔离与配对流程（C5, C8）

- 服务器按 `groups/<verifier>/` 目录隔离各组数据（`latest.json` 与 `dict-<device>.json`）；
- 删除组目录后，服务器 2 秒内自动断开该组全部在线连接，且完全不影响其他同步组；
- 注册临时密码（`yiqi-relay code`）：6 位数字，10 分钟有效，最多 10 次尝试；
- 添加设备邀请码：6 位数字，5 分钟有效，最多 5 次尝试，通过已配对设备端到端加密传递配对码。

---

## 4. 跨端 Golden Test Vectors 规范（`tests/vectors/`）

为防止 Go / Swift / Kotlin 四套实现出现细微漂移，所有端必须通过同一组静态测试向量：

1. **`pair_and_derive.json`**：给定固定 32 字节 `K` 与服务器 URL，断言 `pairCode`、`authToken`、`verifier` 完全一致。
2. **`clip_long_cn.json`**：包含约 4,000 字中文、标点、Emoji 与多行换行的 `Clip`，包含由 Go 生成的密文帧与明文预期；Swift 与 Kotlin 必须能正确解密并还原逐字节一致的文本，同时各自加密产物能被 Go 成功解密。
3. **`dict_snapshot.json`**：真实 `rime_frost.userdb.txt` 样例（含头部注释与多条词频），验证 `SealDict` / `OpenDict` 解压后词条完全一致（不比较 gzip/AES 密文字节本身），且验证 AAD 校验生效（用 `clip` 解密 `dict` 帧必须失败）；另需包含 `MaxDict` 边界用例，断言达到 `MaxDict` 上限的快照经 Base64 + JSON 封装后严格小于 `MaxFrame`（4 MiB）并能通过真实 `yiqi-relay` 传输。
4. **`wrong_group_key.json`**：使用另一同步组密钥 `K2` 解密 `K1` 生成的 `clip` 与 `dict` 帧，必须稳定返回解密失败。
5. **端到端集成回归**：启动本地真实 `yiqi-relay`，验证离线设备重连后自动收到最新剪贴板与他端词库快照，且删除 A 组不影响 B 组收发。
