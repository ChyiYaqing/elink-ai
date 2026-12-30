# 对话历史同步计划

状态：已确认。H0 到 H3 由 Codex 实现，Claude 审查和验收；H4 部署前再单独确认。数据为 2026-12-25 在 MacBook Air M2（下称本机）和 Mac mini M4 上的只读实测。

## 目标

任一台已登录的 Mac 都能浏览和搜索所有 Mac 上与 Claude、Codex、Gemini（含 Antigravity）、Grok 的历史对话，并从任意一条继续提问。

完成标准，全部满足才算完成：

1. 抽样 40 个会话（每家 10 个，不足则全取），库中的消息与独立的 Python 提取脚本逐条相同，没有工具输出、思考过程和系统注入内容。
2. A 机的对话在 B 机上可见。两端按会话比较消息哈希，结果一致。重复同步和中途断网后重试，结果不变。
3. 搜索“同步”这样的两字中文词，命中数与逐行扫描相同，单次查询低于 100 毫秒。
4. 在 elink 里直接继续：本机会话恢复原会话，其他机器的会话带着上下文开新会话，四家各实测一次。要求写文件时文件不被改动。
5. 对话历史占满配额时，用量同步仍然正常。

## 实测结果

| 事实 | 数据 | 对方案的影响 |
|---|---|---|
| Claude 本地只剩约 30 天 | 136 个文件，最早 30 天前，未设置 `cleanupPeriodDays` | 先做本地归档；原文件消失时不删归档 |
| Codex 大多是自动化会话 | 1,463 个中，744 个 `exec`、629 个子代理，真人对话 90 个 | 只收真人对话 |
| Codex 旧日志已压成 `.zst` | 1,082 个；系统 Compression 框架不支持 zstd | 改读 Codex 自己的 `thread_history_1.sqlite` |
| Codex 库可能缺会话 | 本机 90 个真人对话缺 4 个 | 缺失时读 JSONL；只有 `.zst` 的计入“未导入”并显示 |
| M4 上 `mode=ro` 打不开 Codex 库 | 改用 `immutable=1` 可读，当时没有 `-wal` 文件 | 没有 `-wal` 时用 `immutable=1`，否则用 `mode=ro` |
| Claude 也有自动化会话 | 66 个 `sdk-cli`，文本 3.8 MB，超过真人对话的 2.5 MB | 按 `entrypoint` 排除 |
| Antigravity 的 `transcript.jsonl` 会截断内容 | 完整版在同目录的 `transcript_full.jsonl` | 读完整版 |
| 清理后体积 | 本机原始日志约 1.3 GB，真人对话约 9 MB，zlib 后约 3.7 MB | 单会话分段压缩后增量上传 |
| 子串扫描够快 | 8,526 行、9 MB，`LIKE` 约 10 毫秒（内存库） | 不建全文索引 |
| FTS5 不适合中文短词 | `unicode61` 把 1,674 条“同步”搜成 93 条，`trigram` 搜成 0 条 | 同上 |

## 清理规则

只保留用户输入和助手的正文。

| 来源 | 保留 | 排除 |
|---|---|---|
| Claude | `user`、`assistant` 的 `text` | 工具调用与结果、思考、附件、`isMeta`、`isSidechain`、压缩摘要、`sdk-*` 会话 |
| Codex | `userMessage`、`agentMessage` | 命令、推理、文件改动；来源为 `exec` 或子代理的会话 |
| Antigravity | `USER_INPUT` 中的 `USER_REQUEST`、`PLANNER_RESPONSE` 的 `content` | `GENERIC`、`SYSTEM_MESSAGE`、`CHECKPOINT`、思考 |
| Gemini CLI | `user`、`gemini` 消息正文 | 工具调用、思考、没有回答的会话 |
| Grok | `user_query`、`assistant` 正文 | `synthetic_reason`、系统提示、推理、工具结果 |
| Grok 2（`~/.grok/agent-host`） | `agent-transcripts` 里的 `<user_query>` 和回答正文 | 环境说明、技能附件、注入的后续指令、压缩后重写的提问、子代理、脚本用 `-p` 新建的会话 |

`<system-reminder>` 等注入标签一律去掉。正文不截断。对话里粘贴过的密钥会原样保留并同步，与原始日志一样。

## 数据结构

放在现有 `usage.db`，因为云游标也在这个库里，对话和游标要在同一事务里提交。

```text
history_sessions(node_id, provider, session_id, title, project_dir, model,
                 started_at, updated_at, continued_from,
                 PRIMARY KEY(node_id, provider, session_id))
history_messages(node_id, provider, session_id, seq, role, sent_at, text,
                 PRIMARY KEY(node_id, provider, session_id, seq))
history_continuations(provider, session_id, from_node_id, from_session_id,
                 PRIMARY KEY(provider, session_id))               elink 里新开的会话
history_sources(path PRIMARY KEY, file_id, size, modified_at)     本机扫描进度
history_uploads(owner, provider, session_id, chunks, revision, synced,
                PRIMARY KEY(owner, provider, session_id))        按账户隔离的本机上传进度
history_chunks(node_id, provider, session_id, chunk, count, revision, data,
               PRIMARY KEY(node_id, provider, session_id, chunk))  远端压缩块暂存
```

正文在本地存明文，否则无法搜索；压缩只用于传输和下载暂存。界面查询走单独的只读连接，不占用写队列。

## 同步

- 用量、在线状态、Agent 会话和对话历史共用云游标。先同步用量和在线状态，再传 Agent 会话，最后传一批历史。启用的流放进 `streams`，只需清空时用空数组探测能力。只有本轮响应声明支持 `history`，客户端才会向 `/v1/sync/streams` 发送历史块。
- 每个会话分成一个头和若干段正文，各自压缩、加密，成为独立的云端记录。`record_id = HMAC(idKey, "history\0机器\0服务商\0会话\0块号")`，第 0 块是头，第 1 块起是正文。
- 正文把每条消息编码为 JSON 并各加一个逗号，首尾相接后每 45,000 字节切一段。键的顺序固定，所以追加消息时前面的段逐字节不变，只需上传最后一段和头。时间用 Unix Double 秒，消息原字节保留。
- 头包含标题、项目目录、模型、起止时间、`continuedFrom`，以及各段的版本 `parts`。头在正文之后发送。每次发送的块共用 `revision = max(上次 + 1, 当前毫秒)`，没变的段沿用原来的版本。
- `history_sent` 记录云端已确认的每段版本和 SHA-256。发送前先记下新版本和空哈希，只有同一版本的回包能填上哈希，所以丢失回包后会重传，不会引用云端已被替换的版本。
- 归档一有变动就上传，按更新时间从新到旧。上传状态的 `owner` 与 Agent 会话槽位使用相同的账户摘要。归档变动在同一事务内增加已有行的版本并标为待传。发送前记下云端可能存在的块数，整批被拒绝时恢复原块数。清空后仍保留版本，避免时钟回拨后新正文的版本低于云端空标记。游标失效时清掉 `history_sent`，把所有上传行标为待传，再从头拉取。
- 本机每 10 秒扫描一次，没有变化时只比对文件大小和时间；日志很大时按扫描耗时拉长间隔，最多占用一个核心的 5%。归档更新后约 2 至 5 秒上传。另一台打开界面时每 5 秒左右取一次，未打开时每 30 秒一次。
- 每轮最多发一个符合 1 MiB 请求限制的历史批次。有剩余时安排下一轮，继续优先更新在线状态。超出一批的会话在后续轮次续传，已确认的段不重发，进程重启后也一样。收到历史配额错误后暂停正文上传一小时，期间仍可同步用量和发送整会话清空标记。
- 下载时忽略本机记录。远端各块压缩保存在 `history_parts`，与推进游标在同一事务。头列出的各段版本全部到齐后，才更新本地会话，并且只改写第一处差异之后的消息。坏记录和未知服务商会被跳过，历史页在远端内容提交后刷新。
- 旧版（v0.2.1-rc19 及以前）的历史格式不兼容。升级后首次启动会重传全部历史，并把游标归零一次，补回旧版跳过的记录；已清空的会话会重发删除标记。所有机器都要升级。
- “同步对话历史”默认关闭。打开后游标归零补拉。每次游标归零都清空已下载的块。关闭时以空块覆盖本机在当前账户上传过的块。会话删除也清空全部旧块。空块表示从云端撤下，第 0 块为空表示撤下整段会话，接收端只丢弃块，保留已有的对话。缩短会话时只需清空尾部多余的块。清空从最后一块往前进行。退出、登录失效、换号和游标失效都不删除从其他机器下载的会话。换号会关闭开关，并丢弃上一账户的块。旧账户的会话不会上传到新账户。`history_applied` 记录每个会话已保存的头版本，拉到更旧的版本时不覆盖本机。
- 服务端为 `history` 单设 100 MB 配额，与现有用量和 Agent 会话配额独立。

## 继续对话

在 elink 里直接聊。每次提问启动一次对应 CLI 的无界面模式，流式显示回答，结束后重新归档这个会话。

| 服务商 | 恢复会话 | 新会话 | 正文事件 |
|---|---|---|---|
| Claude | `claude -p --resume ID --output-format stream-json --verbose --include-partial-messages` | 去掉 `--resume` | `stream_event` 的 `text_delta` |
| Codex | `codex exec -s read-only -c approval_policy='"never"' resume --json ID -` | 去掉 `resume ID` | `item.completed` 的 `agent_message`，整条返回 |
| Antigravity | `agy --conversation ID --output-format stream-json` | 去掉 `--conversation` | `step_update` 的 `text_delta`，仅 `agent_response` |
| Grok | `grok --resume ID --output-format stream-json --prompt-file 文件` | 去掉 `--resume` | `assistant` 正文 |

2026-12-25 已用合成对话验证：四家都能恢复会话并答出上一轮的暗号。

- **本机会话且原记录还在**：恢复原会话。会话正在终端里运行时，改为带上历史另开新会话，避免两边同时写。
- **其他机器的会话，或原记录已删**：用同一家 CLI 开新会话，首条消息带上历史对话，过长时保留最近部分并注明省略条数。模型看不到当初的工具输出。
- **只问答，不改动**：elink 里没有权限确认界面，所以以只读方式运行，需要授权的操作一律拒绝，绝不使用跳过权限的参数。
- 只读参数必须显式指定，默认值不可靠。实测 `codex exec -s read-only` 在 `approvals_reviewer = "auto_review"` 的配置下仍写成了文件，`agy` 默认模式也会写。验证有效的组合：
  - Claude：`--permission-mode manual --permission-prompts none --tools Read,Grep,Glob,WebSearch,WebFetch --strict-mcp-config --settings '{"disableAllHooks":true}'`。用户设置里预先允许的工具和 hook 不会询问，只靠权限模式拦不住
  - Codex：`-s read-only -c approval_policy='"never"' -c features.hooks=false`
  - Antigravity：`--mode plan --sandbox`
  - Grok：`--permission-mode plan --sandbox read-only`
  - Antigravity 和 Grok 没有关闭 hook 的参数，用户自己配置的 hook 仍会运行。组织托管策略强制的 Claude hook 也关不掉
- 提问内容通过标准输入或仅本人可读的临时文件传入，不放在命令行参数里。
- 历史放在 `<elink-history>` 标签内，归档时去掉。新会话的 ID 从输出流取得，存入 `history_continuations`，因此不会被当作自动化会话排除。
- 工作目录用原项目目录。目录在本机不存在时，让用户选择。
- Gemini CLI 的旧会话用 Antigravity 开新会话。

## 分步交付

每步一个 PR，验证通过后再做下一步。

| 步骤 | 内容 | 验收 |
|---|---|---|
| H0 | 一次性的 Python 提取脚本，在真实日志上作对照基准，不随仓库提交 | 覆盖四家五种格式，记录当前会话数和消息数；仓库内由 Swift 测试的合成样本覆盖这些格式 |
| H1 | 四家的 Swift 提取器、归档表、增量扫描 | 完成标准 1；二次扫描不产生写入；首次扫描不阻塞界面 |
| H2 | “历史”页：按设备、服务商、项目筛选，搜索并定位到消息 | 完成标准 3；真实 App 截图 |
| H3 | 继续对话 | 四家各实测恢复、带 60 KB 历史的新会话、取消和拒绝写文件，完成标准 4 |
| H4 | 服务端 `history` 配额 | 旧客户端回归；占满历史配额后用量仍可写入；部署前单独确认 |
| H5 | 客户端同步和开关 | 完成标准 2 和 5；M2 与 M4 双机实测 |

H1 至 H3 只在单机上生效，不依赖服务器，可以先发布，尽早留住快被 Claude 清理的对话。

## 不包含

- Linux TUI：它还没有云账户同步（[cloud-sync-plan.md](cloud-sync-plan.md) 的 P6 暂停中），要先完成 P6。
- 自动化会话、子代理对话、工具输出、图片和附件。
- 语义搜索、AI 摘要、单条对话删除。
