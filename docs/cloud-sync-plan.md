# 云端账户同步计划

## 目标

新增一台机器时，只在这台机器上登录账户，就能与其他机器同步。其他机器不做任何操作。

完成标准：两台机器位于不同网络、互相无法访问。A 已登录，B 新装后登录同一账户。A 上不做任何操作，60 秒内两边都显示对方的用量，并且合计相同。

## 已确定的选择

| 问题 | 决定 |
|---|---|
| 数据加密 | 端到端加密，服务器只存密文 |
| 登录方式 | 邮箱 + 密码 |
| 部署位置 | 自己的 VPS：Rust 单程序、SQLite、Docker、现有 Nginx 和 Certbot |
| 旧的配对同步 | 完全替换，最后删除 |

## 为什么替换而不是扩展

现在的同步以机器直连为前提，问题都由此而来：

- 加机器要在已入群的机器上生成 120 秒有效的配对码。
- 机器必须互相可达，跨网络要靠 VPN 和手填地址。
- 全群共用一个密钥，无法单独移除一台机器。

统计数据的模型不用改。每条快照由 `(机器, 日期, 服务商)` 唯一确定，带递增的 `revision`，内容是完整值。重复、乱序、中转都能得到同样的结果。`UsageStore.mergeClusterSnapshots` 和 `ClusterManager.aggregate` 继续使用，只更换数据的来源。

## 数据结构

### 密钥

```text
salt       = SHA256("elink-ai-account-v1\0" + 小写邮箱)
master     = PBKDF2-HMAC-SHA256(NFKC(密码), salt, 600000 次)
authKey    = HKDF(master, "auth")    发给服务器，服务器只存它的 SHA-256
wrapKey    = HKDF(master, "wrap")    不离开本机
accountKey = 32 字节随机数           不离开本机
idKey      = HKDF(accountKey, "record-id")
dataKey    = HKDF(accountKey, "record")   加密记录
wrapped    = AES-GCM(wrapKey, {accountKey, timezone})   存在服务器
```

HKDF 使用 SHA-256，盐为 `elink-ai-account-v1`，输出 32 字节。新机器用密码算出 `wrapKey`，解开 `wrapped`，得到 `accountKey`。这就是其他机器不用参与的原因。

`accountKey` 取代现在的 `clusterSecret`。凭据仍存在 `usage.db` 的 `cluster_credentials`，不使用 Keychain，与现有约定一致。

### 服务器的表

```text
accounts(id, email UNIQUE, auth_hash, kdf_version, wrapped, created_at, sealed_bytes, history_bytes)
email_codes(email, purpose, code_hash, expires_at, attempts, PRIMARY KEY(email, purpose))
devices(account_id, id, name, token_hash, created_at, last_seen_at, PRIMARY KEY(account_id, id))
records(account_id, record_id, revision, sealed, seq, stream, PRIMARY KEY(account_id, record_id))
```

- `history_bytes` 统计 `history` 流的当前密文字节数，独享 100 MiB。未标记记录、`sessions` 和其他流共用 `sealed_bytes` 的 20 MiB，均按解码后的大小计算。升级时按实际记录回填，之后由触发器在同一事务内维护。批末任一项超限且比批前增长，整批回滚并返回 `quota_exceeded`。
- 账户内不单独删除记录，因此最新的 `seq` 始终保留在表中。写事务从该账户的最大 `seq` 开始分配序号。
- `record_id = HMAC-SHA256(idKey, "usage\0机器\0日期\0服务商")`。服务器不知道某条记录属于哪天或哪家服务商。
- 实时状态也是一条记录：`record_id = HMAC-SHA256(idKey, "live\0机器")`，`revision` 是毫秒时间戳。不另设接口。
- SSH 服务器在 `servers` 流里每台一条：`record_id = HMAC-SHA256(idKey, "server\0服务器 ID")`，`revision` 是最后修改的毫秒时间戳，删除时留下空记录。包含密码、私钥口令和核实过的主机公钥，不含私钥文件。默认开启，可在设置中关闭。
- 加密时把 `record_id` 和 `revision` 作为附加认证数据，服务器无法调换记录或伪造版本。

### 接口

| 接口 | 作用 |
|---|---|
| `POST /v1/codes` | 发送注册或找回用的邮箱验证码 |
| `POST /v1/register` | 提交验证码、`authKey`、`wrapped`，创建账户并返回设备 token |
| `POST /v1/login` | 返回设备 token 和 `wrapped` |
| `POST /v1/sync` | 上传变更，并取回 `cursor` 之后的变更 |
| `GET /v1/devices`、`DELETE /v1/devices/{id}` | 查看和移除机器 |
| `POST /v1/password` | 更换 `authKey` 和 `wrapped`，其他机器需重新登录 |
| `POST /v1/reset` | 用邮箱验证码找回，见下文 |
| `DELETE /v1/account` | 删除账户和全部云端数据 |

没有“未验证账户”这种状态：验证码和密码在同一次请求里提交。否则别人可以先用你的邮箱提交他的密码，等你输入验证码后激活的就是他的密码。

`/v1/sync` 为所有流共用账户内递增的 `seq`，同一记录的 `revision` 更大时才更新。客户端只保存一个 `cursor`，中断后重试不会产生重复。拉取始终包含未标记记录，标记记录先按 `streams` 订阅过滤，再分页。请求带 `streams` 时，响应包含 `supported_streams: ["sessions","history"]`。`/v1/sync/streams` 是同一处理器的别名，用于上传带流标记的记录。

客户端每 30 秒同步一次，本地用量变化后 2 秒内补一次。开启会话或历史同步时，会话有新内容后约 2 至 5 秒上传，打开界面时每 5 秒左右取一次。在线判定仍为 90 秒。

### 忘记密码

| 情况 | 处理 |
|---|---|
| 有机器仍登录 | 在那台机器上用邮箱验证码设新密码，重新加密 `accountKey`。数据不变 |
| 没有机器登录 | 用邮箱验证码重置。云端密文清空，各机器重新登录后从本地历史补传 |

## 安全边界

- 服务器能看到邮箱、设备名、IP、记录数量、大小和时间，看不到用量内容。
- 弱密码仍可能被拿到数据库的人离线猜解。注册时要求密码至少 12 个字符。
- 被移除的机器立刻失去访问权，但它已下载的数据和密钥收不回。需要彻底隔离时，走“没有机器登录”的重置流程。
- 服务器可以扣住数据不发。客户端显示每台机器的最后同步时间，用户能发现。
- 登录、注册、验证码接口按 IP 和邮箱限流。注册和找回的响应不透露邮箱是否已注册。
- 每账户最多 50 台机器，单条密文记录最多 64 KiB。每账户的密文配额按流分别计算，见上文。

## 从旧集群迁移

1. 第一台机器注册后，上传它知道的所有快照，包括已离线机器的历史。
2. 其他机器升级后登录同一账户，上传各自的快照。相同记录按 `revision` 去重。
3. 从配对集群切换到账户时保留本地的远端数据；从一个账户换到另一个账户时必须清除，避免数据混入。

旧版本和新版本不互相同步。迁移期间，没升级的机器继续显示它最后已知的数据。

## 已验证

- Swift（CommonCrypto + CryptoKit）和 Rust（`ring`）用含中文的同一密码得到相同的 `authKey`，并能互相解开对方的密文。Rust 端为统一密码的 Unicode 写法新增了 `unicode-normalization`，Swift 端没有新依赖。
- 派生一次密钥：本机 Intel Mac 约 340 毫秒，M4 约 85 毫秒。只在登录时执行。
- 当前真实数据：5 台机器、196 天、441 条快照，明文约 107 KB。首次同步一两次请求就能完成。

## PR 顺序

```text
P1 账户服务 + P4 客户端加密 ──> P2 同步接口 ──> P3 部署 ──┬──> P5 macOS ──┬──> P7 删除旧同步
                                                            └──> P6 Linux ──┘
```

P1 和 P4 合在第一个 PR 里。PR 审查和合并遵循 [AGENTS.md](../AGENTS.md)。P3 部署已确认。P5 先合并并发布 v0.1.32-rc1，P6 暂停开发。

### P1 账户服务

- 依赖：无
- 文件：新增 `elink-cloud/`，修改 `.github/workflows/ci.yml`
- [x] 注册、邮箱验证、登录、设备列表、移除设备、改密码、找回、删除账户
- [x] 发信使用 SMTP 配置；测试用内存收件箱
- [x] 单元：验证码过期和超次、错误密码、已移除设备的 token 被拒、限流
- [x] 实测：启动真实程序和本地 SMTP 收信程序，走完注册、登录、移除，移除后再请求返回 401
- [x] 性能：登录请求在 M4 上 p95 低于 50 毫秒，两轮各 500 次顺序请求，实测 20 和 25 毫秒

### P2 同步接口

- 依赖：P1
- 文件：`elink-cloud/`、`docs/protocol.md`
- [x] `POST /v1/sync`，包含分页和各项上限
- [x] 单元：低 `revision` 不覆盖、重复上传不增加 `seq`、分页不丢不重、两个账户互不可见
- [x] 实测：两个客户端各上传 500 条。在合计 500 条时强制终止服务，重启后重传同一批，内容和游标不变。第二批发出后，客户端还没读取响应就再次终止服务并重试。重传前检查每批记录全部存在或全部缺失。重传后两端的 1,000 条记录逐条相同，`cursor` 均为 1,000。再更新第一条记录，从零拉取仍有 1,000 条，游标为 1,001
- [x] 首次拉取 441 条低于 500 毫秒。含建连和两页响应，中位数 60.2 毫秒，范围 50.9 至 86.6 毫秒
- [ ] 空同步 p95 低于 20 毫秒。复用连接时中位数 0.22 毫秒，范围 0.17 至 0.88 毫秒。每次新建连接时中位数 85.2 毫秒，范围 81.8 至 93.1 毫秒，仍超标

[本机复测步骤](../elink-cloud/README.md#test)使用 release 程序和回环 HTTP。共测五轮，每轮首次拉取一次，每种连接方式各测 100 次空同步。尚未测外网 HTTPS。

对每次新连接分段计时，TCP 建连 p95 中位数为 68.0 毫秒，范围 58.9 至 74.2 毫秒。建连后的首次 HTTP 往返含 JSON 编解码，p95 中位数为 25.5 毫秒，范围 22.5 至 26.2 毫秒。各段独立计算分位数。

另用双账户测量配额检查对其他请求的影响。账户 A 有 30 万条各 64 字节的合成记录。A 发起单条更新后 2 毫秒，账户 B 发起空同步。预热后各测五轮，B 的耗时中位数从 30.76 毫秒降至 0.18 毫秒，范围分别为 29.44 至 64.89 毫秒、0.18 至 0.22 毫秒。此项测量复用连接。

### P3 部署

- 依赖：P2，以及你提供的 VPS、域名和 SMTP 账号
- 文件：`elink-cloud/Dockerfile`、`elink-cloud/compose.yml`、`elink-cloud/nginx.conf`、`elink-cloud/backup.py`、[部署文档](../elink-cloud/DEPLOY.md)
- [x] 仅允许 `@gmail.com` 注册，发码和提交时都检查
- [x] Nginx 独立站点与 Certbot 自动 HTTPS，程序仅绑定宿主机回环端口
- [x] 本地验证 SQLite 在线备份、同日重试和保留 14 天。使用模拟验证码注册后，在新容器中恢复备份并重新登录，同步记录一致
- [x] 在 VPS 启用并核对每日备份任务
- [x] 实测：从外网用 HTTPS 完成注册并收到邮件
- [x] 已确认部署并开放 Gmail 注册

### P4 客户端加密

- 依赖：无
- 文件：新增 `AccountCrypto.swift`、`elink-tui/src/account_crypto.rs`、`fixtures/account-crypto-v1.json`
- [x] 两端实现密钥派生、`wrapped`、`record_id` 和记录加密
- [x] 单元：两端读取同一份测试向量，覆盖中文密码、邮箱大小写和被篡改的密文。向量由独立的 Python 实现生成
- [x] 实测：Swift 加密的内容由 Rust 解开，反向也成立（原型阶段完成）
- [x] 性能：本机派生一次低于 1 秒，实测约 340 毫秒

### P5 macOS 登录与同步

- 依赖：P3、P4
- 文件：新增 `CloudAPI.swift`、`CloudAccount.swift`、`CloudSync.swift` 和 `CloudAccountView.swift`，修改集群管理、用量存储和设置页
- [x] 设置页的“多机同步”改为登录、注册、设备列表、退出
- [x] 断网时照常显示本地数据，恢复后自动补齐
- [x] 登录失效时提示重新登录，不清除本地历史
- [x] 单元：断网重试、换账户时清除旧数据、旧集群迁移时保留数据、`cursor` 保存
- [x] 双机测试：M2 与 M4 通过 SSH 隧道连接本地测试服务。模拟用量分别为 17 和 25，约 30 秒后两端均显示 42。移除 M4 后，它在下一轮同步提示重新登录，保留本机用量 25
- [ ] 跨网络实测：两台机器互相无法访问时，按“完成标准”验证 60 秒内自动汇总
- [x] 空闲同步 CPU：Release 构建，441 条快照、模拟网络响应，7 轮各 50 个等效 30 秒周期。每周期 CPU 时间中位数从旧版两次直连的 5.60 毫秒降至一次云同步的 1.41 毫秒，不含真实 TLS 和整机空闲开销
- [ ] 用户试用界面。本次 RC 暂缓界面试用和跨网络实测。

### P6 Linux TUI 登录与同步

- 依赖：P3、P4
- 文件：`elink-tui/src/cluster.rs`、新增 `elink-tui/src/cloud.rs`
- [ ] `elink-tui account register|login|logout|devices`，密码不回显，也不接受命令行参数传入
- [ ] 单元：与 P5 相同的断网、换账户和迁移场景
- [ ] 实测：Docker 里的 Linux TUI 与 Mac 显示相同的合计
- [ ] 性能：首次拉取 441 条低于 2 秒

### P7 删除旧同步

- 依赖：Mac 端只依赖 P5，已先行删除；Linux TUI 端依赖 P6
- 文件：两端的配对、直连、自动发现代码，`main.swift` 路由、`README.md`、`docs/protocol.md`
- [x] Mac 端：删除配对码、`/v2/cluster/*`、`/v3/cluster/*`、Bonjour 发现和手动地址
- [ ] Linux TUI 端：删除同样的内容
- [ ] 保留 `/v1/status` 的 `cluster` 字段，电子纸屏幕和 MCP 不受影响
- [ ] 单元：现有的合并和汇总测试不改断言仍然通过
- [ ] 实测：两端和电子纸用真实数据各看一遍；从 v0.1.31 升级后历史合计不变
- [ ] 性能：与 P5 相同的空闲 CPU 测量，不高于 P5 的结果

v0.2.1-rc27 仅在 macOS 提供云账户同步。Linux TUI 保留直连同步，只能在 TUI 之间使用，不再能与 Mac 同步。TUI 端的删除待 P6 完成后再推进。

## 部署前确认

- VPS 和域名已提供。保留现有站点，单独配置 Nginx 和 Certbot。
- SMTP 使用 587 端口和 STARTTLS。部署前需要受信任的邮件服务器证书、匹配的主机名和在服务器上配置的发信凭据。
- 已选定仅允许 Gmail 注册。所有能接收验证码的 Gmail 用户均可注册。
