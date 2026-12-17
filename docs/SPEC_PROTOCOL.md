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

#### 2.2.1 首次检查、按需维护与持久化恢复

以下规则只改变客户端调度。配对、加密、AAD、帧格式和中转服务均保持兼容，不增加服务器确认帧。

连接成功后 5 秒首次检查，此后每 30 分钟检查。设备唤醒、键盘收起也可提前检查。收到他端新快照后先落盘，再防抖 20 秒检查。每次检查分别处理以下三种状态。

1. **本地学习**。按用户词库文件变化推进 `localChangeGeneration`，记录成功导出时的 `exportedGeneration` 和 `lastSuccessfulMaintenanceAt`。新设备尚无 `rime_frost.userdb`、引擎忙、失败、超时或没有实际导出时，保留首次或增量待办。仅在确认引擎完成并生成本机快照后置 `bootstrapCompleted`，以维护后的本地文件状态作为新基线。
2. **远端待合并**。按发送设备原子替换快照，把含文件头在内的完整 SHA-256 记入 `remotePending[deviceID]`。启动时扫描当前组的 `sync/` 对账。即使文件完全相同，只要 `remoteApplied[deviceID]` 不等于当前哈希就保留待办。成功合并后只确认本轮处理的版本，期间到达的新版本仍须合并。断网、进程退出或键盘扩展被冻结均不得清空待办。
3. **网络上传**。独立比较已导出快照的词条指纹与 `lastUploadedFingerprint`，仅在 WebSocket 发送成功后推进上传检查点。发送失败、断线或无连接时保留快照，恢复后直接重传。发送完成表示客户端传输层成功，现有协议不提供服务端持久化回执。

仅当 `!bootstrapCompleted || hasPendingRemote || (hasLocalChange && elapsed >= 30min)` 才请求自动维护，且须满足平台空闲条件。首次完成后若没有新学习和待合并快照，连续重连 20 次应触发 0 次维护。macOS 同步和部署串行执行，键鼠空闲至少 15 秒且全部有效会话无组合后才可启动。iOS 主 App 只收发快照，扩展独占引擎，键盘隐藏且无组合时异步串行维护。

客户端按组标识、设备 ID、Rime 安装 ID 和用户目录划分检查点，原子持久化，跨进程共享时须互斥更新。换组先把旧组快照移出引擎遍历的 `sync/`，再初始化新组检查点。旧连接的迟到回调不得写入新组。归档快照不会撤回已经合入本地用户词库的学习记录。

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

---

## 5. 隔空传送（AirDrop）V1

本节冻结方案 B 的新增契约。五端主 App 或桌面伴侣通过 HTTPS 逐批上传、流式下载端到端加密文件。中转暂存供离线收件，提交后默认有效 24 小时，收件端校验并保存成功后 ACK，中转立即删除密文。WS 对本功能只传轻信令。每次只发一个文件给一个同组设备。

### 5.1 接入、认证与兼容

- 从已规范化的配对 `server` 推导 HTTP base URL。保留主机及显式端口，`wss` 换成 `https`，清除原路径、查询和片段，直接拼接下列绝对路径。例如 `wss://example.org:8443/v1/ws` 对应 `https://example.org:8443/v1/capabilities`。拒绝 userinfo、重定向和无效证书。仅本机回环开发测试允许 `ws → http`，其他明文地址禁用本功能并提示配置 HTTPS。原 WS URL 不变。
- 本节每个 HTTP 请求（含探测）均携带 `Authorization: Bearer <token>`（§1 的 auth_token）及 `X-YiQi-Device-ID: <deviceId>`，各一次。按既有 verifier 查组，设备头指定本次操作身份，不接受客户端指定组。旧路由及 WS 握手不新增必填头。设备沿用符合 §2.2 格式的持久随机 ID，缺失时生成 16 个安全随机字节的 32 位小写 hex 并持久化。ID 区分大小写，禁止用设备名或平台作标识。
- C5 同组互信。设备头与 hello 是自报身份，定向收件箱防止误投，同组持钥成员仍可冒用 ID 或解密可取得的组内密文。无设备级非对称密钥、撤权或换组密钥机制。中转可见随机 ID、投递关系、大小、时间和状态。设备名、平台、形态、文件名、MIME、摘要、文件密钥和正文只在端上解密，禁止通过 URL、日志、明文头或平台专属 User-Agent 泄露。
- 新客户端在已配对主机启动、重连、更换服务器和手动重试时独立探测 `GET /v1/capabilities`，成功为 `200 {"capabilities":["airdrop-v1"]}`。仅数组含精确字符串时启用，忽略未知能力。仅此接口 404、405 或 200 且合法能力数组无该值时提示升级中转。401 提示检查配对，超时、TLS、其他非成功状态或响应格式异常提示检查连接或服务配置并允许重试。探测不得阻塞原同步。

| 客户端 | 中转 | 行为 |
| --- | --- | --- |
| 旧 | 旧 | 保持原样 |
| 旧 | 新 | 无 hello 也正常同步和配对，绝不收到新增事件 |
| 新 | 旧 | 探测不支持，停用文件和目录功能，不发送 hello |
| 新 | 新 | 协商成功后启用，仅向目录内其他设备新建传送 |

四种组合均保留 §1–3 的配对、邀请、剪贴板、词库和帧上限。混合组中旧端无需升级即可继续这些操作。

### 5.2 编码、密钥与 AAD

JSON 使用 UTF-8，无 BOM，拒绝重复键、非法 Unicode、缺失必填项和类型错误。下列字段均必填，明确可空者用 JSON null。整数用十进制非负整数，无小数和指数，最大为 2^53−1，时间为 Unix 毫秒。字符串长度按 UTF-8 字节计。B64 为标准 Base64（保留所需的 `=`，无换行），hex 只用小写。JSON 键序和空白不参与 AAD。

```text
profileKey  = HMAC-SHA256(key=K, msg=UTF8("qi-device-profile-v1"))
envelopeKey = HMAC-SHA256(key=K, msg=UTF8("qi-file-envelope-v1"))
```

取完整 32 B 原始输出，K 为 §1 解码后的 32 B。绝不复用剪贴板或词库的 enc_key。资料和信封分别用 profileKey 和 envelopeKey 做 AES-256-GCM，每次加密独立安全随机生成 12 B nonce，同一密钥下禁止重复。两个 Cipher 字段均为 `B64(nonce || ciphertext || tag[16])`，明文为对应 JSON 原始字节。重试复用已生成的密文。

二进制串接符 `||` 不插入分隔符、填充或终止符。U8、U32、U64 分别为 1、4、8 B 无符号大端整数。L(s) 为 `U8(len(UTF8(s))) || UTF8(s)`，不做大小写或 Unicode 转换。标签为引号内 ASCII 字节。T 为 transferId 解码后的 16 B 原始值，F、D 分别为发件、收件 deviceId（各 1–64 B）。AAD 逐字节如下。

```text
profileAAD  = L("qi-device-profile-v1") || L(deviceId)
route       = T || L(F) || L(D)
envelopeAAD = L("qi-file-envelope-v1") || route
chunkAAD(i) = L("qi-file-chunk-v1") || route
              || U64(plaintextSize) || U32(chunkSize) || U32(chunkCount)
              || U32(i) || U32(plainLen(i)) || U8(finalFlag(i))
```

### 5.3 轻信令与设备目录

WS 继续使用 UTF-8 JSON 文本帧。协商成功后每条连接最多注册一次，以首个合法 hello 为准。示例为 `{"t":"hello","deviceId":"a1","role":"host","capabilities":["airdrop-v1"]}`。role 仅允许 `host` 或 `keyboard`。主 App 与伴侣用 host，预留 keyboard，V1 不改键盘扩展或输入法核心。无效或缺失 hello 不注册，不影响旧帧处理。

仅向本组已注册且声明 `airdrop-v1` 的连接推送下列提示，不转发客户端伪造的事件。下表 ID 为占位符。

| JSON 帧 | 触发与投递范围 |
| --- | --- |
| `{"t":"devices-changed"}` | 目录增删、资料改变或在线状态翻转，通知本组 |
| `{"t":"file-ready","transferId":"<id>"}` | commit 发布后仅通知 D |
| `{"t":"file-received","transferId":"<id>"}` | ACK 完成后仅通知 F |
| `{"t":"file-cancelled","transferId":"<id>"}` | 取消、拒绝或过期后通知 F 和 D，未发布时仅通知 F |

同组同 ID 至少一条已认证、声明能力且有效的 host 连接才算在线。按既有 25 秒 ping、20 秒 pong 超时清退，断开最后一条即离线。keyboard 不计在线或活跃。服务端记录该 ID 最近一次 host 注册、有效 pong、正常断开或资料 PUT 的服务端时间为 lastSeenAt，超时保留最后实际活跃时间。事件可丢失、重复、乱序，收到后重新 GET 对应列表。启动、重连及移动端回前台主动查两表，不依赖通知。

- `PUT /v1/devices/me` 请求 `{"profileCipher":"<B64>"}`，按头中 ID 原子新增或替换。返回 200，正文为单条 Device，例如 `{"deviceId":"a1","profileCipher":"<B64>","online":true,"lastSeenAt":1800000000000}`。主机上线时重新登记，改名重新加密上传。相同密文重试不新增记录。
- `GET /v1/devices` 返回 `200 {"devices":[{"deviceId":"a1","profileCipher":"<B64>","online":true,"lastSeenAt":1800000000000}]}`，含本机，空表用 []。资料解密使用该行 ID。
- `DELETE /v1/devices/{id}` 无正文，删除本组其他设备的目录行，重复或不存在均 204，删除本机返回 400。连接和传送不受影响，心跳不得复建目录，下次 PUT 重新出现。仅提供「从列表移除」。
- profileCipher 明文示例为 `{"name":"我的电脑","platform":"macos","formFactor":"desktop","updatedAt":1800000000000}`。name 去除首尾空白后 1–128 B，不含控制字符。platform 枚举为 `macos | windows | linux | ios | android`，formFactor 为 `desktop | mobile | tablet`。updatedAt 为客户端修改时间，不参与服务端在线判定。资料认证或解析失败只显示异常占位，禁止据此发件。

### 5.4 文件信封与密文流

发送前对不可变文件快照流式计算长度 S 和完整 SHA-256。每次新传送独立使用密码学安全随机源生成 transferId（16 B，线上固定 32 位小写 hex，无连字符）、fileKey（32 B）和 noncePrefix（8 B）。源文件变化须废弃该次传送并重新生成三者。

```text
maxFileBytes = 104857600
chunkSize = 524288
uploadBatchBytes = 4194304
0 <= S = plaintextSize <= maxFileBytes
N = chunkCount = max(1, ceil(S / chunkSize))
0 <= i = chunkIndex < N
plainLen(i) = min(chunkSize, S - i * chunkSize)
finalFlag(i) = 1 if i == N - 1 else 0
nonce(i) = noncePrefix[0..8) || U32(i)
block(i) = AES-256-GCM(fileKey, nonce(i), plaintext_i, chunkAAD(i))  # ciphertext || tag[16]
ciphertextSize = S + 16 * N
```

plaintext_i 从偏移 i × chunkSize 取 plainLen(i) 字节。payload.bin 按升序直接拼接各 block，无 nonce、长度头、Base64 或压缩。空文件 N=1，i=0，finalFlag=1，块仅 16 B tag。正整数倍末块为完整块，无额外空块。100 MiB 恰为 200 块、104860800 B 密文。

envelopeCipher 明文结构如下，尖括号处替换为对应编码字符串。

```json
{"fileName":"空文件.txt","mimeType":"text/plain","plaintextSize":0,"sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","chunkSize":524288,"chunkCount":1,"noncePrefix":"<B64 of 8 bytes>","fileKey":"<B64 of 32 bytes>"}
```

fileName 只发末级名（1–1024 B），mimeType 为无参数 ASCII 类型/子类型（1–255 B，未知用 `application/octet-stream`），sha256 为明文摘要 64 位 hex。接收端先核对 D 为本机，以外层路由认证信封，校验全部字段、长度和公式与外层一致。再按预期索引和长度切流，逐块验 tag 后才写私有暂存，必须恰好读完 N 块并到达 EOF，复核总长和完整摘要。任何异常删除暂存，不发布、不 ACK。禁止整文件载入内存。

### 5.5 HTTP 状态机与幂等

除二进制流外，有正文时使用 `application/json`，请求 JSON 至多 16 KiB，两个 Cipher 字符串各至多 8192 B，解码后至少 28 B。响应均 `Cache-Control: no-store`。空请求不带正文，204 无正文。下文 {id} 为 transferId，服务端以 (verifier, transferId) 串行裁决状态变更，先处理到期，再检查状态。首次成功的终态不可逆。

Transfer 为以下完整对象，示例中 Cipher 为占位。F、D 分别对应 fromDeviceId、toDeviceId。服务端只存外层数据和密文。

```json
{
  "transferId":"00112233445566778899aabbccddeeff",
  "fromDeviceId":"a1","toDeviceId":"b2",
  "plaintextSize":0,"chunkCount":1,"ciphertextSize":16,
  "envelopeCipher":"<B64>","state":"uploading","nextChunk":0,
  "createdAt":1800000000000,"committedAt":null,
  "expiresAt":1800001800000,"finishedAt":null
}
```

| state | 可见性与时间字段 |
| --- | --- |
| uploading | 仅 F，createdAt 为预占时刻，expiresAt 为其后 30 分钟，上传不续期 |
| ready | F、D，committedAt 为首次提交时刻，expiresAt 改为提交后默认 24 小时，下载不续期 |
| received / cancelled / rejected / expired | 回执仅保留 ID 三项、state、createdAt、committedAt、expiresAt、finishedAt 八个字段。finishedAt 为终止时刻，expiresAt 改为回执清理时刻（终止后 24 小时）。未发布仅 F 可见，已发布双方可见 |

未发生的时间为 null。nextChunk 为首个未持久化块号，全部写入为 N。回执清理后按不存在处理，客户端永不重用 transferId，超出回执窗口不得自动重建失联任务。

1. **预占**。POST `/v1/transfers` 请求为 Transfer 示例的前七个字段（transferId 至 envelopeCipher）。F 必须匹配头，F 与 D 不同，首次创建时两者均须在本组目录，D 可离线。核验 §5.4 外层公式后原子预占 ciphertextSize，返回 201 和 uploading 对象。相同 F、ID 和完全相同的创建字段重试返回 200 当前活动对象，无二次预占。参数冲突返回 409，已终止返回 410。
2. **顺序写入**。仅 F 在 uploading 时 PUT `/v1/transfers/{id}/chunks?startChunk=<idx>`。唯一查询参数为从 0 开始的十进制整数，无符号、无多余前导零。正文 `application/octet-stream`，必须给出 Content-Length，禁止内容编码。由该起点累计 plainLen(i)+16，必须唯一匹配 1–8 个连续完整块，终点不超过 N，正文不超过 uploadBatchBytes。**4 MiB 限制含 tag**，8 个满块为 4194432 B，须拆批。可发 7 个满块加最后一个至多 524160 B 明文的尾块。反向代理须放行至少 4194304 B 请求体并关闭文件流缓存。
   - 起点必须等于 nextChunk，文件偏移为 idx × 524304。整批实际长度匹配且落盘后原子推进游标，返回 `200 {"nextChunk":1}`（值为新游标）。断流或写失败回滚至原偏移，游标不变。乱序、重叠、重放或越界不写入，返回 `409 {"error":"chunk_conflict","nextChunk":1}`（值为当前游标）。非法块长返回 400。响应丢失后按 sent 游标继续，已持久化块不重复追加。重传只允许完全相同的密文字节。
3. **发布**。仅 F 空 POST `/v1/transfers/{id}/commit`。要求 uploading、nextChunk=N 且实际落盘长度恰为 ciphertextSize，否则 409。同步文件并原子发布 ready 元数据后才可列入收件箱并通知。返回 200 和 ready 对象，重复提交 ready 返回相同对象，不延长 TTL 或重发通知。终态返回 410。
4. **对账**。GET `/v1/transfers` 返回 `200 {"inbox":[],"sent":[]}`，两数组分别装 D、F 匹配本机且可见的全部 Transfer 或回执，按 createdAt 降序、同时间按 transferId 字典升序。此表为断网重连权威来源。条目消失不能推断收件成功。
5. **下载**。仅 D 在 ready 时 GET `/v1/transfers/{id}/content`，返回 200、`application/octet-stream`、Content-Length 等于 ciphertextSize 和完整密文流。忽略 Range，断流从头重试，GET 不改变状态。客户端保存与发布规则见 [体验规范 §4](SPEC_UX.md)。以组和 transferId 持久记录保存目标与完成状态，崩溃恢复先核对已保存文件，已成功只补 ACK，避免重名副本。
6. **确认收件**。仅 D 校验且持久保存成功后空 POST `/v1/transfers/{id}/ack`，ready 转 received，成功与重复 received 均 204。ACK 失败保留本地文件，重查后仅对 ready 重试。其他终态 409。
7. **取消或拒绝**。空 DELETE `/v1/transfers/{id}`，F 可取消 uploading 或 ready（cancelled），D 仅可拒绝 ready（rejected）。首次成功及同一操作重放均 204，冲突终态 409。取消不能撤回已落入对方设备的副本。

进入任何终态先持久化终止意图并禁止新读写，停止相关流、关闭句柄，立即删除 payload.bin、临时文件和信封，释放预占并原子完成回执，之后才响应成功或发事件。删除失败返回 5xx，保持不可读和占额，重试清理，重启优先完成未决终止。同一请求重试不得二次释放。

除上文特例，失败统一为 `{"error":"<code>"}`。400 bad_request（格式或设备头错误），401 unauthorized（认证失败），404 not_found（不存在、跨组、非参与者或对 D 未发布），403 forbidden（可见但角色无权），409 state_conflict（状态冲突），410 gone（终态载荷不可用），411 length_required，413 too_large，415 unsupported_media_type，429 busy（并发或条数上限），507 quota_exceeded（空间不足），500 storage_error。网络错误、429、5xx 退避后先对账。

### 5.6 磁盘、配额与 C8

- 既有组目录下增加 `groups/<verifier>/airdrop/devices/<hex(UTF8(deviceId))>.json` 和 `groups/<verifier>/airdrop/transfers/<transferId>/{meta.json,payload.bin}`。设备文件保存 ID、资料密文、lastSeenAt，在线态只存内存。meta.json 记录 Transfer、恢复游标或终止意图，终态仅保留回执。目录 0700、文件 0600，同目录临时写、同步并原子替换元数据。所有路径由校验后的 ID 构造，禁止跟随符号链接。
- 默认活动载荷预占总量单组 512 MiB、全局 2 GiB，预占包含已写部分，禁止重复计费。新预占后磁盘可用空间减所有尚未写入的预占至少 1 GiB，写入前复查。全局与组内额度原子核算。默认每组最多 256 条设备、4096 条传送（含回执）、4 条并发数据流，全局 32 条数据流，上传和下载合计，每传送同一时刻一条。不得因限流阻塞 ACK、取消和既有 WS 同步。
- 流连续 90 秒无字节进展中断，本批回滚或下载重试。到期即不可继续操作，定时器按 expiresAt 终止并清理，禁止以重试续命。启动服务前逐组清理孤儿载荷、临时文件和过期记录，按已持久化游标截去未提交尾部，缺块、损坏或长度不符的已发布任务禁止下发并清理，按幸存活动元数据重建配额。
- 认证、目录、事件、请求上下文、锁和任务均以组隔离。沿用 §3 删组检测，发现删除立即取消该组在途任务、关闭流和连接、清除索引及预占。持久化前核对原组实例仍有效，禁止迟到写入重建组目录或覆盖同名新组，其他组继续服务。

### 5.7 Golden Test Vectors 契约

`tests/vectors/airdrop.json` 为后续实现必交的静态向量。Go、Swift、Kotlin 读取同一份预期，固定随机输入仅限测试。每例给出 K、派生密钥、三项 ID、资料和信封的原始 JSON 字节、nonce、AAD、Cipher、fileKey、noncePrefix、明文或确定性生成规则、明文 SHA-256、每块索引/长度/finalFlag/nonce/AAD、块密文及总长。二进制用 B64，摘要用 hex。大块允许以密文 SHA-256 加完整 tag 代替全文，三端必须验证加密字节和反向解密，禁止重新序列化固定 JSON 后比较密文。

- 正例含中文、Emoji、不同长度 ID、0、1、524287、524288、524289、1048576 和 104857600 B，验证末块、批次切分和固定字节序。
- 反例分别替换组密钥、设备 ID、投递方向、transferId、块号及末块位，翻转资料、信封、正文或 tag 一位，交换、重复、截断、尾随多余字节、摘要错误、超限 1 B，均须拒绝相应数据，不发布文件、不 ACK。
- 真实中转集成另测兼容矩阵、仅 keyboard 在线、离线补收、游标重试、ACK 与取消竞态、立即删载荷、TTL、容量回收、崩溃恢复及删 A 组时 B 组仍可传送。
