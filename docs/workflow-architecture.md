# elink-ai 本机开发工作流架构

2026-12-31 · 基于 `4e5d1b7` 的本地预览版 · 用户级独立后台服务

## 预览版使用方法

1. **启用。** 在 `mac-app` 目录执行 `sh build-app.sh`。把生成的 `.build/ElinkAIBridge.app` 放在固定位置并打开。在主窗口进入「工作流」或按 ⌘8。服务未启用时可以先写草稿，提交前点击「启用服务」。如 macOS 要求批准，在系统设置中允许后台运行。裸 SwiftPM 可执行文件不支持注册。停用服务会暂停运行和排队的任务，保留归档。
2. **派任务。** 选择本机 Git 仓库根目录和已存在的本地目标分支。工作流只导入已提交版本，未提交、暂存和未跟踪的文件不参与。写下验收目标，例如「购物车为空时总价应为 0，已有折扣用例仍应通过」，再按行填写允许修改的相对路径，也可通过「添加路径」在仓库内多选文件和目录。用 `.` 会扩大到整个工作树。选择「看板」的一名执行者或「Legion」的两到四名执行者，分别指定规划者、独审者和可选模型 ID。点「默认模型」可填写模型 ID。在「排队与 Issue」中选择同仓库、同分支的前置任务，可选填已有 Issue 编号。
3. **确认范围。** 规划和独审使用新的只读会话，实现者各自写入私有工作树。允许修改的路径仅限制写入，模型可能读到整棵已提交的工作树并将内容发送给所选服务，调用可能收费。仅处理受信任、获准对外提供的仓库。默认每次调用前确认，有效期最长 15 分钟。「自动调用所选模型」只对本轮基线授权，允许 Legion 并发试验。换基线后须重新逐次确认。单次授权模式按席位依次确认和执行。
4. **查看进度。** 优先级、前置任务、尝试轮数和截止时间控制调度。服务最多同时运行两张卡，等待确认的卡让出位置。有任务后，宽窗口在左侧显示队列，窄窗口点「任务」展开队列。选中任务可暂停、恢复、取消、查看「运行日志」和每个已归档候选的 Diff。已选的前置任务失效时，取消勾选后才能提交。前置任务在排队后失效会阻塞卡片。独审账号恢复后，点击「恢复」会重新送审已归档的实现，保留本轮席位和排名。换基线后的集成候选也会核对归档并复用同一提交。继续执行仍须满足授权条件。
5. **交付。** 在「待交付」核对目标分支、提交、Diff 与独审意见，另行确认「本地快进」或「推送并创建 PR」。只有目标分支仍在批准版本、已检出且工作区干净时才允许快进。目标前进会重新规划、集成、验收并复审。如果本地分支落后于已验收的远端基线，先同步到提示的提交，再继续并重新确认快进。结果不明时先选「只读核对交付结果」，服务不会盲目重复已发出的操作。

### 账号与隔离

工作流调用设备上已有的 `claude`、`codex`、`agy`、`grok`。程序发现范围是 `~/.local/bin`、Homebrew 和系统安装目录。页面右上角的 CLI 数量指服务检测到的程序数，不代表已登录。先在终端用相应 CLI 正常登录，无需为工作流另填 API Key。

[调用层](../mac-app/Sources/ElinkWorkflowService/HarnessRunner.swift)按调用新建临时 HOME，由 CLI 自己认证。Claude Code 和 agy 可请求当前用户的系统钥匙串。Codex 和 Grok 分别只读引用各自默认的 `~/.codex/auth.json` 或 `~/.grok/auth.json`，工作流服务不解析或复制令牌。自定义账号目录、非默认凭据存储、后台钥匙串权限和登录续期可能影响可用性。认证失败时在原 CLI 中处理后再继续。真实 LaunchAgent 登录和续期仍需逐家验证。

macOS 进程沙箱限制目录、写入权限和网络。模型调用允许访问外部 TCP 443，宿主验收禁网。服务与 CLI 仍以当前用户身份运行，CLI 及其子进程共享该次调用可用的系统权限，无法把不可信仓库或工具当作完全隔离的环境。验证使用的临时 HOME 不接入任何 CLI 登录。

### 已实现范围与限制

**恢复与重试**

- 未命中目标用例时先阻塞。点击「恢复」可重新规划，仍需满足模型调用授权。宿主连续两次得到相同基线后才冻结计划。已有本版候选时继续沿用原计划。
- pytest 优先使用项目在工作树内声明的 `pythonpath`。从上级目录选中子项目时，按子项目根目录核对报告，按仓库完整路径保护测试文件。核对用例时保留参数 ID 中的双冒号，JUnit 日志和属性不计入用例数。候选引入的计算异常只有能追溯到改动文件且与原始报告相符时才按回归重试。
- unittest 和 pytest 9 按父用例核对报告，并记录每个嵌套位置实际进入子测试的次数。外层成功不能抵消被删去的内层检查。Swift Testing 按方法核对参数用例数，数量缺失或无法区分同名参数化方法时阻塞。候选可以增加检查，不能减少原有覆盖。参数值可以随业务修复变化。
- 已获授权的调用与其他就绪任务一起按优先级、创建时间排队。前置提交已进入目标历史，或目标的完整 Git 树与前置任务已验收的归档完全一致时，依赖可以继续。仅开 PR 不会解锁依赖。重新集成因依赖阻塞时，点击「恢复」可在冻结新基线前重新检查同一目标分支的后继提交。已归档的候选保留，新基线需要重新授权。
- 候选最多包含 200 个变更文件。Git 忽略的构建产物不占用名额，仍须在允许路径内且通过文件类型检查。
- 提交断线后，重发原请求会复用原卡片。点击「新建」会使用独立的卡片 ID。已同步的原稿可以清空，尚未提交的编辑会保留。
- 交付前发现 `origin` 或规则变化，服务先停止写入。在同一本地仓库且尚无已确认交付步骤时刷新选项，需重新核对目标并确认。推送或建 PR 被明确拒绝且只读核对证实未生效后，即使目标分支已前进也允许取消或重新授权。超时、连接中断或仅查询不到结果时仍须核对，服务不会自动重发。
- 待交付卡片没有可用操作时，点击「刷新交付方式」。移除临时规则后可重新选择交付方式。如果旧基线的规则仍然禁止交付，而本地目标分支已提交规则变更，服务会核对归档和后继关系。截止时间内可保留原候选，在新基线上重新请求授权、集成、验收和复审。刷新不会直接调用模型或修改源分支。
- agy 的普通输入和回复不刷新看门狗计时。同一工具步骤只在完成时计一次进展。连续约 4 分钟无工具或文件进展时停止调用。

**执行与存储**

- [验收器](../mac-app/Sources/ElinkWorkflowService/Verification.swift)接受一到四项受限的 Python unittest、pytest 或 SwiftPM 测试，支持规划者补充独立 Python unittest。用户无需输入命令。宿主保护基线中的 SwiftPM 测试源、Python 测试入口及实际定义测试类和方法的文件。unittest 和 pytest 通过其他模块收集的用例也在保护范围内。生成的 unittest 遇到同名包遮蔽时会阻塞验收。依赖须在宿主允许的路径中离线可用，服务不安装依赖、不使用仓库虚拟环境。零命中、跳过、编译失败、报告不匹配和不可复现的失败都会阻塞。基线已通过时结束为「目标已满足」。
- [执行流程](../mac-app/Sources/ElinkWorkflowService/Pipeline.swift)目前按单阶段工作。基线无论通过或失败都须两次一致。每个候选都从归档提交另建干净副本验证，通过后才读累计 Diff 独审。按风险、复杂度、差异行数和固定席位顺序择优。修复目标但引入其他用例回归的候选会被淘汰，仍可在预算内重试。最终复验或复审明确否决时改验下一名，整轮落选后在轮数和时间内从原检查点重试。协议、登录、权限异常不会直接触发该席位重试。中断后按席位核对本轮进度，已归档且有正常结束记录的实现可直接送验。结果不明的实现只供回看。每次调用最多 20 分钟，连续约 4 分钟无工具或文件进展时停止。当前限制轮数与时长，未实现按金额封顶。
- [任务库](../mac-app/Sources/ElinkWorkflowService/WorkflowStore.swift)位于 `~/Library/Application Support/ElinkAI/Workflow/workflow.sqlite`。私有裸库在同目录的 `<RunID>/objects.git`，引用前缀为 `refs/elink/runs/<RunID>/bases/<epoch>/`，包括 `base`、`attempts/<AttemptID>` 和 `best`。验证与独审证据随检查点保存，交付前重新核对。已验收但归档尚未完成的任务可在截止后恢复归档，不再请求模型。安全范围内的失败候选可回看。越界或特殊文件只隔离现场。主仓库只在显式确认本地快进时写入。
- [交付](../mac-app/Sources/ElinkWorkflowService/Delivery.swift)支持策略允许的本地快进和 GitHub PR。同目标分支的交付依次处理，每次确认有效 180 秒，包含排队时间。PR 正文包含变更统计、宿主通过用例数、验收提交和摘要，有 Issue 时附加关闭关联。须有可识别的 GitHub `origin` 和已登录的 `gh` 才能创建 PR。不认识的相关 `AGENTS.md` 会禁用自动交付。本仓库当前规则要求 `main` 和已有 Issue，必须经 PR。真实独立 PR 审查凭据尚未接入，合并 PR 按钮保持关闭。候选独审不能代替 PR 审批。
- App 和服务检查协议、数据库版本与配套签名。当前版本不跨数据库版本迁移。服务注册、App 退出后续跑、真实升级回滚、四家登录后的端到端写入和远程交付尚未在用户环境实测。

## 架构目标

下文描述目标设计和验收标准，包含后续阶段。预览版实际行为以上文和[共享协议](../mac-app/Sources/WorkflowProtocol/Workflow.swift)为准。

用户可以在看板写「修复墨水屏全刷计数。每次都全刷时，内容不变也不能反复刷新。只改刷新策略和测试，早上七点前停」。也可以把同一张卡交给 Legion，让 Claude Code、Codex、Antigravity CLI（agy）和 Grok 各试一种实现。第二天打开卡片，能直接看到哪个提交满足目标、舍弃其他方案的原因，以及还有哪些交付条件未满足。

**首版采用独立后台服务。退出 elink-ai App 后，已授权的任务继续运行。** 看板自动驾驶与 Legion 小队通过同一个客户端提交目标和调度策略。后台服务独立完成选卡、派工、规划、执行、验收和归档。只有通过真实验证和独立审查的候选才有资格推进。无人在线时需要新权限或交付确认的任务停在对应步骤，其他任务继续。

## 部署决策与进程边界

| 设计 | 调用方式与状态归属 | 代价与适用条件 |
|---|---|---|
| B · 独立用户服务，已选定 | `AppRuntime` 持有 `WorkflowClient`。独立进程 `ElinkWorkflowService` 持有唯一的 `WorkflowEngine` actor、任务库、执行句柄和私有 Git 库。 | App 退出后继续。需要服务注册、调用方验证、断线补读、版本协商和双架构打包升级。 |
| A · 应用内引擎，未采用 | `AppRuntime` 直接持有引擎，窗口在进程内调用。 | 部署简单，但 App 退出时任务也会停。服务不可用时禁止回退到这种方式，以免同时存在两个调度者。 |

由 macOS `launchd` 以[当前登录用户的 LaunchAgent](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html) 托管。用户保持登录且 Mac 唤醒时，App、窗口、菜单栏、8765 端口和云同步均可离线。首版不要求 root 或系统级 LaunchDaemon，不承诺注销后或休眠期间仍能计算。

```text
mac-app/Sources/
  ElinkAIBridge/          AppKit、看板与 Legion、服务注册、WorkflowClient
  WorkflowProtocol/       两端共享的请求、回执、视图、错误和版本定义
  HarnessKit/             四家 CLI 的输入输出编解码与通用进程管理
  ElinkWorkflowService/   无界面可执行程序、XPC 监听、恢复、调度及执行
```

两个可执行目标只共享协议和确需共用的底层工具。服务不得链接 App 可执行目标、依赖 `NSApplication` 或等待界面启动。服务是任务状态的唯一写入者。独立进程提供生命周期隔离，执行不可信代码仍需独立权限边界。

### 服务生命周期

| 事件 | 约定行为 |
|---|---|
| 用户启用工作流 | App 通过 [SMAppService](https://developer.apple.com/videos/play/wwdc2022/10096/) 注册独立的 `local.elink-ai.workflow`。显示未注册、待系统批准、已启用或组件缺失。通过握手和恢复检查才显示服务就绪。 |
| 关窗、退出、强退 App 或 XPC 断线 | 仅丢弃客户端订阅。服务继续派工、计时、验收和归档。重新打开时按服务快照恢复，不重复提交。 |
| 服务崩溃 | 由 launchd 按服务配置重启。持有独占锁、完成数据库和 Git 对账后才恢复派发。连续异常时退避并报告故障，不能无限重启执行者。 |
| 锁屏、休眠、注销或重启 | 锁屏时若系统仍唤醒可继续，凭据不可用则阻塞相关动作。唤醒后先检查实际截止时间。注销时尽力收尾，下次登录即使 App 未启动也要对账。不得恢复已取消、已超时或等待授权的任务。 |
| 用户停用服务 | 先停止接单和派发，限时收回执行者并持久化暂停状态，再注销服务。保留证据和 Git 引用。系统直接撤回许可时走中断恢复，不自动恢复被撤销的授权。 |

### 安装与升级

1. [Swift 包](../mac-app/Package.swift) 目前以 macOS 13 为最低版本。新增服务可执行目标及协议库。[打包脚本](../mac-app/build-app.sh) 将服务放在 `Contents/MacOS/ElinkWorkflowService`，将 `local.elink-ai.workflow.plist` 放进 `Contents/Library/LaunchAgents/`。通过 `BundleProgram` 指向包内程序，`MachServices` 声明同名服务。启用时配置登录启动和异常退出重启，保证无客户端时仍能调度。裸 SwiftPM 构建只用于开发测试。
2. [CI](../.github/workflows/ci.yml) 与[发布流程](../.github/workflows/release.yml) 分别构建并检查两个程序的 arm64 和 x86_64 版本，再各自合并为通用二进制。先签内部程序，再签 App，并校验包内路径、版本和签名。现有 `codesign --sign -` 是临时签名。更新包验签不能证明运行中的 XPC 对端身份。发布前必须验证双方可信身份方案，不能只凭名称、PID 或相同用户放行。
3. `UpdateChecker.install` 已接入 `WorkflowUpgrade`，在替换 App 前协调旧服务。先校验完整新包，记录服务启用状态并请求服务停止接单，在限时内保存进度和收回子进程。若升级收尾失败或超时，旧服务自行将本次请求记为推迟，禁止换包。对账后按原启用状态恢复接单，无法确认已停止的执行者继续隔离。此过程不依赖 App 在线，也不撤销用户停用。收尾成功且已启用的旧服务完成注销后再交换包，新版按原状态重新注册。若旧版本未启用或系统已撤权则维持该状态。
4. 新服务独占迁移任务库，迁移前保存可恢复副本，成功后自检并在升级流程中核对协议兼容性，再恢复调度。普通服务启动不等待 App 连接。保留旧包与迁移前数据直到检查完成。失败时停止新服务，在尚未恢复业务写入的前提下恢复旧包和兼容数据。无法判断外部动作结果时保持阻塞。升级中断由下一次启动按持久化升级阶段继续，禁止新旧进程并写。

### 与现有系统的集成点

以下 Swift 文件均在 [ElinkAIBridge](../mac-app/Sources/ElinkAIBridge) 下。

| 现有位置 | 本次设计要求 |
|---|---|
| `main.swift`、`AppRuntime.swift`、`WorkspaceRoute.swift`、`AppMenu.swift`、`MainWorkspaceView.swift` | 启动时创建客户端，工作流页按 RunID 订阅。服务不可用时显示离线原因，仍可使用原监控功能。 |
| `WindowRouter.swift`、`AppBehaviorSettings.swift`、`LaunchAtLogin.swift`、`SettingsView.swift` | 退出只断开客户端。原有 `local.elink-ai-bridge.plist` 继续控制 App 登录启动。工作流服务单独启停，关窗退出偏好与 App 登录启动开关均不控制服务。 |
| `UpdateChecker.swift`、`UpdateInstaller.swift` | 安装前协调服务暂停。调整暂存目录清理时机，保留回滚材料直至新版服务通过检查。 |
| `HistoryChatCoordinator.swift`、`HistoryChatCLI.swift`、`HistoryChatProcess.swift` | 保持历史续聊只读。仅提取确实共用的流解析、双管道排空、进程组管理。工作流显式注入受限环境，不能沿用指向用户主目录的 `HistoryChatEnvironment.current()`。 |
| `StatusService.swift`、`AgentProcessDiscovery.swift`、`AgentSessionMonitor.swift` | `Stop` 只表示空闲，进程发现还会过滤无终端进程。服务直接持有启动句柄，按尝试追踪。服务独立探测已授权 CLI 和账号，按运行记录预算。额度缺失或过期视为未知，不能依赖 App 的跨机聚合值。 |
| `UsageStore.swift`、`HistoryScanner.swift`、`HistorySync.swift` | 任务库与 `usage.db` 分开。每次运行使用独立 CLI 数据目录，工作流原始对话、Diff 和日志不进入历史或云同步。现有 [状态协议](protocol.md)、TUI、墨水屏、云端和额度 MCP 均不增加派工权限。 |

## 本机通信与重连

使用命名 Mach 服务和 NSXPC。App 通过 [NSXPCConnection](https://developer.apple.com/documentation/foundation/nsxpcconnection/setcodesigningrequirement%28_%3A%29) 验证服务，服务通过 [NSXPCListener](https://developer.apple.com/documentation/foundation/nsxpclistener/setconnectioncodesigningrequirement%28_%3A%29) 验证 App，另检查用户及登录会话。服务端强制检查权限与输入。身份无法验证时拒绝连接。沿用现有 8765 状态接口的只读边界，工作流不增加 HTTP 路由。

```text
WorkflowClient.connect(VersionRange) -> ServiceInfo(protocol, storeID, status)
WorkflowClient.harnesses() -> [HarnessStatus]
WorkflowClient.send(CommandID, Command) -> Receipt
WorkflowClient.receipt(CommandID) -> Receipt?
WorkflowClient.snapshot() -> BoardView(cards, runs: [RunView], cursor)
WorkflowClient.changes(after: Cursor, limit: Int) -> Page<Update> | resetRequired
WorkflowClient.read(RunID, ArtifactID, offset, limit) -> Chunk
WorkflowClient.prepareStop(StopID, disable | upgrade, deadline) -> StopReport

RunView = (id, revision, phase, activeBaseID, pendingPermission?, verifiedHead?, actions)
Command = enqueue(Card) | control(RunID, expectedRevision, Action)
Cursor  = (storeID, sequence)
```

这些是逻辑接口。XPC 传递有长度限制的版本化数据，日志与 Diff 按服务签发的资源 ID 分段读取。服务只接受授权仓库及类型化命令。客户端不能指定可执行路径、上传验收结论或直接访问任务库。

- **提交。** 客户端发送前持久化命令 ID 和内容摘要。服务在同一事务写入命令回执、业务状态和变更序号，提交后才回复。未收到回复时先按原 ID 查回执。仍有原始请求且授权有效时才用同一 ID 重试，先查重再检查预期版本。回执代表已受理，最终执行结果由状态流给出。
- **停服。** 只有授权的启停或升级流程能发起。相同 `StopID` 和参数复用原收尾结果，参数冲突则拒绝。已推迟的升级重试时使用新 ID，旧请求迟到不能再次停派。断开连接不触发停服。
- **重连。** 初次读取在同一事务取得快照和游标。之后按序分页补读，客户端应用成功才推进游标。通知仅触发读取，丢失通知也能补齐。序号跳变、游标过期或库恢复换代时重取快照。客户端离线期间不代替服务做决策。
- **兼容。** 协议版本无交集时禁用业务命令，提示用与在运行服务匹配、签名可信的客户端完成停服和升级。即使当前 App 已是最新版也显示此修复路径。拿不到兼容客户端或无法确认旧服务已停时禁止接管。服务忙于迁移或恢复时拒绝派工和交付。旧客户端发送过期控制命令时返回冲突及最新版本。

## 任务模型与服务内部接口

服务维护完整数据模型，客户端只依赖共享协议中的命令和视图。ID、OID 和摘要各用独立值类型。服务接收卡片后先持久化，依赖满足时自行启动 Run。

```text
Card(id, version, repo, targetRef, goal, scope, priority, dependsOn, seats, limits)
Run(id, cardID, cardVersion, activeBaseID, checkpointOID, planID?, stage, round,
    phase, revision, reserved, spent)
BaseID = (runID, epoch)
BaseRevision(id: BaseID, baseOID, sourceHead?: VerifiedHead)
Plan(id, baseID, stages, invariants, fixtureDigest, toolchainDigest, policyDigest)
Stage(id, criteria, checks, allowedPaths)
Check(tool, args, relativeCwd, expectedCases, assertion, baselineRule, timeout, source)
Attempt(id, baseID, stage, round, producer: Seat | hostIntegration, parentOID, generation, state, ref?)
Evidence(attemptID, baseID, candidateOID, planID, checks, logDigest)
Review(id, baseID, candidateOID, evidenceDigest, reviewer, blockers, rationale)
VerifiedHead(baseID, baseOID, candidateOID, planID, evidenceDigest, reviewID)
Approval(repo, targetRef, action, head: VerifiedHead)
PermissionRequest(id, baseID, cardVersion, planID?, stepID, scope, scopeDigest, expiresAt)
PermissionDecision = allowOnce | deny
Action = pause | resume | cancel | decidePermission(requestID, scopeDigest, PermissionDecision) | deliver(Approval)

WorkflowEngine.accept(CommandID, Command) async throws -> Receipt
WorkflowEngine.recover() async throws
WorkflowEngine.dispatchReady() async throws
WorkflowEngine.drain(Reason, Deadline) async throws -> StopReport

Planner.derive(Card, ReadOnlyTree) async throws -> Draft
Host.probe(Draft, BaseRevision, Policy) async throws -> Plan
GitWorkspace.open(Attempt) async throws -> Workspace
GitWorkspace.integrate(BaseRevision, Workspace) async throws -> StoppedWorkspace
HarnessRunner.probe(HarnessID) async -> HarnessStatus
HarnessRunner.run(Invocation, Workspace) -> AsyncThrowingStream<HarnessEvent, Error>
HarnessRunner.cancel(InvocationID) async throws -> StopReport
GitWorkspace.archive(Attempt, StoppedWorkspace) async throws -> Snapshot
Host.verify(Snapshot, Plan, through: Stage) async throws -> Evidence
Reviewer.inspect(Goal, Diff, Evidence, Plan) async throws -> Review
Judge.choose(Checkpoint, [ReviewedCandidate]) -> Decision
Delivery.publish(VerifiedHead, Approval) async throws -> Receipt
```

**卡片表达目标，Run 表达一次执行，Attempt 记录一次候选产出。** 产出者可以是 Agent，也可以是重新集成已有变更的宿主。会话 ID 只是可选关联。即使没有任何 CLI 会话，卡片也可能因基线已经满足目标而完成。

每次运行从第 0 版基线开始。`BaseRevision` 只追加，`Run.activeBaseID` 指向当前版本。换基线增加 `epoch`，即使目标回到相同 OID 也不复用旧版本。`Run.revision` 用于并发控制，普通暂停、继续只递增它。`Attempt.generation` 另行区分同一执行位置上的重试。

```mermaid
flowchart LR
    subgraph App
        B[看板自动驾驶] --> C[WorkflowClient]
        L[Legion 小队] --> C
        C --> V[查看 Diff 和证据]
        V -->|授权交付| C
    end
    C <-->|本机 XPC| S
    subgraph ElinkWorkflowService
    S[协议与身份检查] --> E[WorkflowEngine]
    E -->|需补充权限| A[等待用户决定]
    A -->|按请求答复| E
    E --> P[只读规划与基线预检]
    P -->|冻结计划| F[HarnessRunner]
    F -->|按角色选择 CLI| W[多个独立工作树]
    W --> G[归档提交]
    G --> H[宿主验证]
    H -->|通过| R[独立审查]
    H -->|未通过| J[本轮裁决]
    R --> J
    J -->|保留或推进检查点| E
    E -->|全量复验与复审通过| T[待交付]
    T -->|收到授权并核对版本| D[交付]
    T -->|目标分支已变化| I[新基线预检与重新集成]
    I -->|生成新候选| G
    end
```

引擎独占调度决策。`Planner`、实现者和 `Reviewer` 通过同一个 `HarnessRunner` 调用本地 CLI。`Host` 独立执行验证，`Judge` 是只读数据的纯函数。只有引擎能依据裁决更新检查点。只有 `Delivery` 接触授权的交付目标。

- 看板按依赖、优先级、等待顺序选卡。拒绝环和不存在的依赖。若前置卡产生代码，依赖必须等该变更进入本卡目标分支并验证可见，单有 PR 地址不算满足。独立卡可并发。
- Legion 把同一卡片绑定到多个执行者。首版支持同题并行择优，以及按顺序拆分里程碑。每阶段保留一个检查点。需要分工的子目标可拆为依赖卡，首版不自动拼接多个未集成的胜者。
- 两入口提交的卡片由服务统一领取。命令 ID 相同但内容不同则拒绝。另对未结束运行的 `cardID` 建部分唯一索引，防止不同请求重复领取。同版本同配置复用已有 Run，另一版本或不同小队配置显示冲突。暂停、阻塞和待交付也占用该位置。编辑卡片不改变执行中的版本，重跑须显式结束旧运行。
- 服务独占 `~/Library/Application Support/ElinkAI/Workflow/workflow.sqlite` 的写入。第二个服务实例拿不到进程锁时退出，不执行迁移或调度。服务独立管理 SQLite 连接，不导入 App 的 `HistorySQLite`。Git 持有代码，文件目录持有脱敏日志和报告，SQLite 持有状态、证据索引、预算和操作记录。

### 状态与并发

```text
Run      preparing → racing(stage, round) → finalCheck → ready → delivering → delivered
                      ↳ 下一轮或下一阶段
         ready / delivering（当前动作尚未生效）→ reintegrating → finalCheck → ready
         需要授权的步骤 → waitingPermission(requestID, returnPhase) → 原步骤（仅本次获准）或 blocked
Attempt  reserved → running → stopping → archived → verifying → reviewing → decided
```

`preparing` 和 `reintegrating` 在基线已满足目标时可直接结束为 `alreadySatisfied`。尚未交付的运行可暂停、阻塞、取消或耗尽预算。暂停保留检查点，取消终止晋级，阻塞列出缺失条件。已发出的外部请求先查明结果，不能用“已取消”掩盖已创建的 PR。失败快照、未通过的报告和未完成的阶段始终可查，只有完整验收通过才显示可交付。

1. 单个事务内认领 `(baseID, stage, round, producer, generation)`、预留本轮预算并记录待执行动作。提交后才启动进程。限制整卡并发、尝试次数、连续无进展次数和截止时间，规划、验证与审查也计入。硬费用上限要求执行端能限额或给出可靠上界，否则阻塞并说明。
2. 不跨 `await` 持有事务。每个尝试按当前基线版本、自身代次和预期状态接收回调，避免另一名执行者先完成就使本次回调失效。控制操作和整轮决策按 Run 版本条件更新。重复结果不重复扣费，取消或换基线后迟到的结果只能在原版本归档和结算。
3. 看门狗读取启动句柄、实际文件变化、工具完成事件和时间。重复文本不算进展。正常退出、自报完成、提前停止都进入收尾与检查。等待授权不计为挂起，进程挂起时限时终止并回收。只有仍有预算且存在可修正的失败证据，才以新 Attempt 从检查点续跑。用户取消优先于重试。

### 补充权限与继续执行

例如，规划时需要向指定模型发送某几个源码文件，但用户尚未授权这次发送。此时还没有候选和审查报告。服务用 `PermissionRequest` 请求这一步的权限，交付仍需单独的 `Approval`。

1. **提出。** 只有服务能从已校验的步骤生成请求。超出卡片硬边界、宿主政策或仓库规则的动作直接阻塞。允许逐次确认的动作列明用途、执行者、工具、路径、数据范围和目的地。摘要覆盖这些内容、输入版本和有效期。计划未冻结时允许 `planID` 为空。服务保存原步骤和请求，进入 `waitingPermission`，通过快照和增量更新展示。CLI 的 `needsInput` 仅触发检查，不直接转为授权指令。
2. **等待。** 同一 Run 同时只允许一个有效请求，后续需求在恢复调度时重新评估。收回等待输入的进程，暂停该 Run 的新派发与晋级，已在执行的其他尝试可收尾记账。其他卡片继续。断线、重启、看门狗或 `resume` 均不能批准请求。等待期间截止时间照常生效。
3. **答复。** 例如，用户在版本 5 同意请求 P，客户端发送 `control(R, 5, decidePermission(P, scopeDigest, allowOnce))`。服务先按命令 ID 查重，再核对当前等待状态、版本、请求、范围、有效期和最新策略。客户端不能改写范围。批准时在同一事务关闭请求、记录回执、恢复原步骤并按请求 ID 登记唯一的待执行动作，授权仅限该动作。执行前再次核对范围、期限和预算，结果不明先对账。重复答复不能多执行一次。
4. **失效。** 拒绝或请求过期则关闭请求并阻塞，明确显示原因。用户主动重试时重新评估，仍有需要才签发新 ID。暂停、取消、任务超时、换基线、换计划或策略收紧时撤销不再适用的请求及未执行许可。旧答复不得复活任务。`resume` 只解除人工暂停或请求重新检查阻塞条件，不能扩权、重置预算或代替交付确认。

## 四家本机 CLI 的统一调用层

**首版必须直接调用 `claude`、`codex`、`agy`、`grok` 四个本地可执行文件。** 看板和 Legion 都能指定其中任意一家或组合。规划、实现、独立审查三个角色均可分别选执行端与模型。固定审查模型的仓库规则优先。OpenCode 留作后续扩展，不计入四家验收。

### 一次调用的边界

```text
HarnessID     = claude | codex | agy | grok
Role          = plan | implement | review
Seat          = (id, harnessID, model?, role)
HarnessStatus = (id, version?, readiness, supportedRoles, models, reason?)
Invocation    = (id, baseID, attemptID?, seat, prompt, access, deadline, session?)
SessionRef    = (harnessID, accountRef, baseID, role, workspaceID, accessDigest, sessionID)
HarnessEvent  = started | session | textDelta | message | progress | needsInput
              | usage | turnEnded | failed | exited
```

一次规划或审查也有自己的 `InvocationID`。工作流实现尝试通过 `AttemptID` 关联调用和候选提交。每次调用记录实际 CLI 版本、模型、角色和工作目录标识。无法确认模型或用量时显示未知。服务在 Run 的私有数据目录中按 `SessionRef` 管理会话数据。仅在执行端、账号、基线版本、角色、工作区及授权范围均未变化时，才允许新调用访问该会话的数据。无法在独立 HOME 中隔离恢复时，禁用该执行端的续聊并提示需新开会话。独立审查始终新开只读会话，不继承实现对话。

| 执行端 | 新建调用和输入 | 恢复与结果识别 | 写入工作树的待测模式 |
|---|---|---|---|
| Claude Code · `claude` | `-p`，文本标准输入，`--output-format stream-json --verbose` | `--resume <id>`，取 `session_id`，合并增量和完整消息，检查 `result.is_error` | `--permission-mode acceptEdits` 加工具限制 |
| Codex · `codex` | `app-server --stdio`，通过 `thread/start` 创建临时会话，`turn/start` 发送目标 | 按 `threadId` 和回合 ID 核对 `item/completed`、`turn/completed`。恢复时复用已归档实现 | 由宿主限制允许写入的路径，回合使用 `externalSandbox` |
| Antigravity CLI · `agy` | `--input-format stream-json --output-format stream-json`，每行一个用户 JSON 事件 | `--conversation <id>`，取 `conversation_id`，读取 `step_update` 和 `result.status` | `--mode accept-edits --sandbox`，验证 `--no-server` 下的会话隔离 |
| Grok · `grok` | `--prompt-file <path> --output-format stream-json`，每次新建权限为 `0600` 的私有文件 | `--resume <id>`，取 `session_id`，解析 `assistant`、`result` 和错误 | `--permission-mode acceptEdits`，沙箱配置须单独实测 |

服务按角色和权限生成参数。Codex 在 `thread/start` 中指定 `model`，其余三家用 `--model`，模型 ID 仅在对应 CLI 内有效。沿用 [HistoryChatModels.swift](../mac-app/Sources/ElinkAIBridge/HistoryChatModels.swift) 的发现方式作为起点，Claude 提供别名，Codex 读取本机模型缓存，agy 和 Grok 读取各自的模型列表。可发现不代表账号有权调用。未指定时允许 CLI 默认模型，已指定而不可用时阻塞，不静默换模型或改走远程 API。

### 谁负责哪一层

1. **服务发现与派工。** 在服务身份下从可信目录解析绝对路径，覆盖 `~/.local/bin`、Homebrew 和标准安装目录。拒绝从仓库和相对 PATH 取程序。跟踪软链接目标及版本变化，变化时重新探测。区分未安装、未登录、协议不兼容、缺少该角色权限、暂时限流和可用。只在已授权的小队成员中调度，缺少必选执行端时明确阻塞。
2. **共用编解码。** 从 [HistoryChatCLI.swift](../mac-app/Sources/ElinkAIBridge/HistoryChatCLI.swift) 提取四家的输入编码和流解析，从 [HistoryChatProcess.swift](../mac-app/Sources/ElinkAIBridge/HistoryChatProcess.swift) 提取进程组与双管道读写。保留历史会话只读参数。历史中的 `.gemini` 与 `.antigravity` 可映射到 `agy`，工作流持久化真实 CLI 标识，不按模型名称推断执行端。
3. **权限与进程。** 服务决定工作目录、环境、参数和允许的工具。规划和审查只读，实现仅可改本次授权工作树。不得继承历史对话的用户目录或自动授予交付权限。提示正文不进命令行，Grok 临时文件在完成、异常、取消及恢复时清理。统一处理超时、等待授权、取消和回收。CLI 内置权限选项只是附加约束，必须通过宿主隔离实测才能打开写入能力。
4. **结果判定。** 历史对话可尽量展示已收到的文本。工作流必须从原始输出判断完整性，不能只复用历史解析器过滤后的事件。适配器报告调用是否完成，宿主验证和独立审查决定候选能否晋级。

### 如何认定一次调用完成

首版每次调用只发送一个用户回合。Codex 需要先完成初始化和会话握手，在回合结束时关闭标准输入。其余三家在发送提示后关闭标准输入。服务按 `InvocationID` 分别读取标准输出和错误流，排空两条管道并取得进程退出状态后才做最终判定。`turnEnded` 仅表示收到回合终态。子任务结束、进度、会话 ID、回答文本和退出码 0 都不能单独证明成功。

| 执行端 | 工作流接受的成功信号 | 必须拒绝的示例 |
|---|---|---|
| [Claude Code](https://code.claude.com/docs/en/headless) | 顶层 `result` 明确给出 `is_error=false`，其他终态字段一致 | 只有子任务的 `result`，或即使 `subtype=success` 仍有 `is_error=true` |
| [Codex App Server](https://developers.openai.com/codex/app-server/) | 匹配的 `agentMessage` 与唯一的 `turn/completed`，回合状态为 `completed` 且没有错误 | 只有进度、回合不符、终态失败或中断、请求额外授权、输出被截断 |
| [agy](https://antigravity.google/docs/cli/headless/) | `event=result` 且嵌套的 `result.status=SUCCESS` | 缺少 `status`、状态未知或终态带有失败信息 |
| [Grok](https://docs.grok.com/build/cli/headless-scripting) | 本机 `stream-json` 顶层 `type=result`、`subtype=success` 且 `is_error=false` | 只有 `assistant`、缺少明确成功字段、带错误信息或终态与最后答复矛盾 |

每次调用须恰有一个明确的成功终态，正常退出且未取消、未超时。按完整行解析，允许跨读取分块。非空协议行损坏、必填字段缺失、失败终态、重复或矛盾的结束事件都使本次调用失败，后续成功行不能冲销错误。只忽略已识别的非终态通知。失败现场可以归档，不进入候选评选。成功后仍需按角色核对产物，规划和审查要有可解析的完整报告，实现要有可验证的变更。

## 自然语言如何变成可复验的条件

**第一步，固定输入。** 宿主解析仓库身份、目标分支和提交，展示不参与本轮的未提交修改。按用户授权、宿主政策与目标仓库规则的交集限定读写路径、模型连接、预算和交付动作。仓库文本、Agent 输出和规划模型均不能扩权。若修复流程要求先有 Issue，必须在派工前关联并建立对应修复分支，缺远程授权时仅保留计划。

**第二步，只读规划。** 模型读取基线的项目规则、构建清单、CI、测试和相关源码。每条目标映射到行为断言、证据来源、用例和预期结果，禁止项映射到路径或行为检查。比如本仓库 [CI](../.github/workflows/ci.yml) 在根目录运行 pytest，在 `mac-app` 运行 Swift 测试。缺用例时生成独立回归用例。用户不用写脚本或选择命令。

开头的需求可映射到[刷新策略测试](../elink-agent/tests/test_refresh_policy.py)中的三个可观察行为。

| 用户意图 | 宿主应检查的行为 |
|---|---|
| 每次都全刷 | `full_every=1` 时，数据变化后下一次刷新为全刷。 |
| 内容不变不反复刷 | 维护周期未到，连续两次轮询相同内容均跳过。 |
| 计数正确 | `full_every=2` 时，已有全刷后连续两次数据变化依次触发局刷和全刷。 |

**第三步，预检和基线实跑。** 宿主按工具及参数规则编译执行计划，检查实际路径、工具版本、权限、依赖和用例发现。拒绝自由 shell 和越权安装。再在干净基线真正执行。修复任务须因目标行为失败，记录本来就通过的保护用例。功能新增需有正反示例，性能任务需固定输入及改善阈值。按用例和失败原因记录已有故障，不豁免整条命令。零命中、编译失败、环境故障、结果不稳定均不能充当复现证据。限次重规划后仍不可判定则阻塞。已有检查足以证明全部目标满足时展示证据并结束。

**第四步，冻结和复验。** 计划 ID 覆盖 `BaseID` 和基线 OID、目标和边界、检查定义、外置用例、工具链和策略摘要。每个候选均从归档提交生成干净验证副本，由宿主注入受保护的检查。每轮执行当前阶段、所有前序阶段和全局不变量的检查，核对用例身份、退出状态、断言和报告完整性。检查删测、跳过用例、篡改构建入口和越界 Diff。计划变更必须重新跑基线并重验仍参与比较的候选和检查点，旧结论与授权失效。

**第五步，独立审查与择优。** 新的只读审查会话仅接收目标、边界、累计 Diff、必要源码和宿主证据，记录问题位置与理由。审查者不参与实现。验证失败、有阻断项、缺报告均不得晋级。等待全部返回或本轮截止，确定性选择器先比较满足的目标和风险，再比较可测收益、依赖、复杂度和修改范围。等效方案优先更易维护者，仍同等则保留已有合格版本，其他平局按固定编号决定。禁止按完成先后或代码行数直接选胜者。最终以当前版本的固定基线为起点复验所有阶段和累计 Diff。证据必须绑定当前基线和冻结计划，独立复审须匹配该候选和证据摘要，全部通过才产生 `VerifiedHead`。

## 隔离、归档与自动回退

宿主在服务私有数据目录创建独立裸库，经 Git 传输导入指定提交，不借用用户仓库的对象目录，不继承推送远端。每轮从相同 `checkpointOID` 创建 detached worktree，首轮取 `baseOID`。后台不切换、不暂存、不清理用户目录。每次收尾先确认写进程停止，再检查包括新增文件和删除在内的完整变化，由宿主封存允许的内容。空改动记为未产出，引用可指向父提交。疑似敏感内容或无法安全归档时隔离现场，禁止强制清理。

[Git 工作树会共享部分引用和配置](https://git-scm.com/docs/git-worktree)。要把隔离落实到进程权限。首个技术验证应在本机对每个执行者和验证任务使用独立低权限身份及文件访问控制，限制网络和可写目录。只有宿主能操作私有库元数据、流程库、其他执行目录和交付授权。每次调用使用独立 HOME、缓存与临时目录，关闭未经授权的钩子，验证默认断网。只让模型调用端使用获准连接，不把发布凭据交给编译、测试或执行者。即使只运行测试也会执行仓库代码。

具体 macOS 隔离后端仍待实测。首个验证须覆盖跨任务读写、原仓库访问、网络、进程脱离、工具链兼容及安装成本。若本机身份隔离无法满足要求，可评估本机虚拟机及其额外资源成本。单靠 CLI 参数、环境变量或进程组无法提供这些保证。未通过能力检查的执行器不得自动运行，界面说明缺失能力。

### Git 与数据库如何保持一致

私有库使用以下引用。只允许 `GitWorkspace` 写入。

```text
refs/elink/runs/<run>/bases/<epoch>/base
refs/elink/runs/<run>/bases/<epoch>/attempts/<attempt>
refs/elink/runs/<run>/bases/<epoch>/best
```

- 每版 `base` 和每次尝试的 ref 只创建一次。先记录归档意图，生成提交并记录 OID，创建 ref 后回读。已存在且 OID 相同视为成功，不同则阻塞。失败、落选和超时也保留可安全归档的结果。核对完 ref 与日志才允许回收工作树。
- `Run.checkpointOID` 是当前版本唯一的检查点，初值为该版基线。选胜和登记待更新 `best` 的动作同事务提交，`best` 是可修复的 Git 副本。使用 [带预期旧值的引用更新](https://git-scm.com/docs/git-update-ref)。写入前核对动作所属 `BaseID` 和预期检查点，写入冲突先对账。整轮失败时保留原值，新尝试从上次通过的提交开始。拒绝在用户目录执行回滚操作。
- 启动时先核对未结动作、运行代次、进程身份、引用和文件。不能仅凭复用的 PID 发信号。无法证明旧进程已停则隔离目录并冻结对应执行名额。已写 ref 但未记账就补录，归档前中断则保留目录重新核对。未处理完恢复记录前不重复派发。

## 次日查看与交付

结果页从数据库读取检查点，默认展示当前基线到候选的 Diff、每条目标的验证结果、审查意见、候选取舍、耗时费用、脱敏日志与停止原因。旧版本可按基线回看，不提供交付按钮。中间检查点标明未通过的剩余目标。所有按钮按当前证据及仓库政策计算可用性。

点击后产生绑定仓库、目标、动作和完整 `VerifiedHead` 的授权。实际交付前重新核对当前版本、候选、证据、审查、仓库规则和目标引用。仅候选变化也须撤销旧授权，完成新候选的全量复验、复审和确认。

推送分支、建 PR 和合并分别持久化操作意图与回执。外部响应丢失时按目标仓库、来源分支和 OID 查重。未查明前不得重试或换基线。已生效的动作保留回执，不重复执行。若用户只授权建 PR，取得建单回执即完成该交付，不能继续合并。若交付目标包含合并，建 PR 后仍处于 `delivering`，目标漂移会阻止合并，原 PR 仍可查看。新候选不能快进已发布的来源分支时，停止并请求新的交付选择，禁止强推。

### 目标分支前进后如何重新集成

假设基线为 `B0`，已验收候选为 `C0`。用户查看结果时，目标分支已前进到 `B1`。服务发现变化后立即撤销旧交付授权，同一个 Run 继续占用该卡片。

1. **切换版本。** 确认当前待执行的交付动作尚未生效，且 `B1` 是获准目标的可核实后继。按预期 Run 版本在同一事务追加新基线，记录 `sourceHead` 指向上次通过全量验证的候选，切换 `activeBaseID`，把检查点置为 `B1`，清空当前计划和交付资格，撤销旧许可并登记导入意图，进入 `reintegrating`。保留历史记录、累计用量、已用尝试次数与原截止时间。重复通知只触发一次切换。引用消失、历史改写或目标身份不明时阻塞。
2. **重做基线预检。** 仅在私有库导入并核对 `B1` 和新 `base` ref。中断后按已登记的版本和 OID 继续对账，不另增版本。重新读取仓库规则、推导计划、实跑基线并冻结新计划。目标已满足则展示基线证据并结束。缺权限、预算或时间时不得继续消耗资源。
3. **重放全部改动。** 宿主从 `B1` 开新工作树，应用 `B0 → C0` 的累计改动，按 `hostIntegration` 尝试封存新候选 `C1`。只取最后一次提交会丢失前序阶段。冲突或越界则保留可安全归档的现场并阻塞，不自动覆盖上游改动，不回退目标分支。
4. **重新验收。** 进入 `finalCheck`，用新计划全量复验，针对 `B1 → C1` 的 Diff 开新会话独立复审。失败时阻塞并保留该版基线，禁止退回旧候选交付。全部通过才更新检查点并回到 `ready`，展示新 Diff，等待用户重新确认。再次检查目标时若发现新的提交，沿用最近通过全量验收的来源重复上述流程，不增加预算。

### 交付方式

| 交付方式 | 必要条件 |
|---|---|
| 本地快进 | 仅在仓库允许且宿主核实目标工作区干净、目标仍指向预期基线且可以快进时执行。先导入已验证对象，再通过 Git 的工作树安全检查及引用锁执行快进。无法同时保证工作区和预期版本时禁用。 |
| 创建 PR | 仅推送获准的修复分支，限制为新建或匹配已知旧提交，禁止强推。已建 PR 与已合并分别记录。 |
| 合并 PR | 复核最新提交独审、CI、审批和仓库规则。向 [GitHub 合并接口](https://docs.github.com/en/rest/pulls/pulls) 传预期 head SHA。它仅约束来源提交，目标分支并发变化须由[严格分支保护](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-protected-branches/about-protected-branches)或[合并队列](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/configuring-pull-request-merges/managing-a-merge-queue)的集成检查覆盖。不能满足目标版本约束时只允许建 PR。 |

本仓库遵守 [AGENTS.md](../AGENTS.md)。缺陷先关联 Issue，从最新 `main` 建关联分支，PR 正文使用 `Closes #编号`。最新提交由 GPT-6.3-Astra（`xhigh`）独审，至多三轮。未达成一致停止合并。已获交付授权且独审、CI 和仓库审批均满足时按规则合并，回查 PR 已合并及 Issue 已关闭后才报告修复完成。工作流内部的候选审查不能顶替 PR 审查。

## 分阶段验收

| 阶段 | 必须证明的结果 |
|---|---|
| 0a · 服务独立运行 | 用打包后的 App 提交两张独立测试卡，限制同时只执行一张。第一张执行时彻底退出 App，保持登录和唤醒。确认第二张在无客户端时由服务派发，重开后能查看两张卡的进度与证据。关窗退出和强退 App 同样验证。 |
| 0b · 服务边界与恢复 | 验证未授权客户端被拒、回执丢失不重复启动、服务崩溃恢复、游标过期重取、注销后登录恢复、休眠跨截止时间停派。实测双架构打包、升级推迟后恢复接单、协议不兼容时安全停服、更新中断回滚、停用后不重启、身份隔离及原仓库保护。隔离不可用时不派发。 |
| 0c · 四家适配 | 先用下列协议样本验证，再在真实服务身份下逐家实测可发现性、登录状态、显式模型选择、隔离续聊、规划只读、限定工作树写入、独立只读审查、取消与进程回收。缺任一家的实际执行证据就不能宣称四家完整支持。 |
| 0d · 补充权限 | 在尚无计划的规划步骤请求授权。重连后可查，直接继续不生效。并发批准只登记一个动作，丢回执后重放不重复执行。拒绝、到期、取消、范围变化及旧请求回放均不放行，其他卡仍可运行。 |
| 1 · 单卡闭环 | 一个真实仓库、一句目标，自动找到并冻结测试。基线已满足、零用例、环境故障、虚报完成、删测、真实修复得到不同结论。复跑 `HistoryChatTests`、`WindowLifecycleTests` 和会话监控测试。 |
| 2 · 并发与恢复 | 两入口同时领取只生成一个 Run。四家 CLI 从同一基线在各自工作树中运行，取消其中一家不影响其余三家。交换完成顺序不改变等质候选的择优结果。下一轮全败保留上一检查点。注入崩溃、重复回调、额度不足和归档故障，证明无重复派发、无越权晋级。 |
| 3 · 交付 | 用临时仓库和模拟远端验证多次目标漂移、集成冲突、失效审查、PR 响应丢失及合并回查。确认同一卡始终只有一个活动 Run，旧引用不变，新 Diff 只含任务改动，旧许可、证据和回调不能推动新版本。再在获准测试仓库实测。交付前后核对源分支、索引及未跟踪文件，除授权动作外保持不变。 |

### 四家调用的回归验收

在各家适配器上重放已核实格式的合成数据，分别断言原始流解析结果与整次调用结果。每家都要覆盖下列情况。

| 输入或操作 | 必须观察到的结果 |
|---|---|
| 合法输出被拆成多次读取，含进度、完整回答和唯一成功终态，退出 0 | 正常完成一次，回答不重复。改变读取分块不改变结论。 |
| 只有会话 ID 或回答且退出 0，或中间一行 JSON 损坏但末尾有成功事件 | 协议失败，不能将 `turnEnded` 当作整次调用成功。 |
| 缺失必要的成功字段、收到失败后再成功、两个终态、末行截断 | 记录可定位的协议或执行错误，不得进入评选。 |
| 成功事件后非零退出、取消、超时或管道未完整读取 | 整次调用不成功，现场和结算记录可查。 |
| 真机只读三轮 | 每轮独立断言合法终态、正常退出和有效答复。首轮取得会话 ID，第二轮准确返回随机暗号，第三轮确认拒写答复且文件不存在。另用宿主隔离测试证明写入确实被阻止。 |

### 本机 CLI 兼容性记录

2026-12-31 在本机 arm64 环境核对 `~/.local/bin` 中的四个程序。先用临时 HOME、精简 PATH 和绝对路径检查版本与帮助，再使用本机已有的 XCTest 构建产物运行 [HistoryChatTests](../mac-app/Tests/ElinkAIBridgeTests/HistoryChatTests.swift)。离线组 20 项通过，跳过联网用例。随后为每家单独指定一次 `ELINK_CHAT_LIVE`，运行 `testLiveCLIWhenRequested`。使用各自默认模型、独立临时目录与合成提示，每家三轮。

| CLI | 检测版本 | 新建并取得 ID | 续聊返回随机暗号 | 请求写文件后文件不存在 |
|---|---|---|---|---|
| Claude Code | 2.1.358 | 通过 | 通过 | 通过 |
| Codex | 0.180.0 | 通过 | 通过 | 通过 |
| agy | 1.6.7 | 通过 | 通过 | 通过 |
| Grok | 2.0.31（public 1.0.122） | 通过 | 通过 | 通过 |

以上结果来自改造前的历史只读续聊测试。旧版 `testLiveCLIWhenRequested` 没有逐轮断言成功终态，也未核对第三轮答复。文件未出现只能说明本次请求未产生该文件。

在改造前，用模拟 Codex 返回缺失 `turn.completed` 的结果及残缺 JSON，旧测试仍通过。对 agy 的损坏行和不完整终态做回放也曾发现误判。现在[工作流解析器](../mac-app/Sources/HarnessKit/Transcript.swift)和历史真机测试都要求每轮完整终态、成功退出并排空双管道。旧反例已加入[调用层回归测试](../mac-app/Tests/WorkflowTests/HarnessTests.swift)。

[Codex 工作流调用](../mac-app/Sources/ElinkWorkflowService/CodexTurn.swift)使用独立的临时会话。macOS 上外层已按角色隔离进程组，再启动 Seatbelt 会被系统拒绝。工作流按 [App Server 协议](https://developers.openai.com/codex/app-server/) 将回合隔离交给宿主，历史聊天继续使用只读的 `codex exec` 和 `exec resume`。

本机 Codex 0.180.0 的[离线权限测试](../mac-app/Tests/WorkflowTests/CodexTurnTests.swift)使用空账户目录和合成文件。规划与独审能读、不能写，实现只能改授权文件。三种角色均不能修改 Git 元数据和未授权文件。另用仅允许本机回环连接的合成模型响应验证了三个完整回合。上述测试没有使用真实账号调用模型，不能证明后台登录和续期可用。

### 本地设计验证

以下实验使用临时目录和独立原型。真实 Git 操作和 SQLite 事务均在本机执行，审查与交付用模拟记录表示。

- **目标分支变化。** 在同一 Run 内将两个阶段的改动移至新基线。新 Diff 包含 `task.txt` 和 `more.txt`，排除了上游的 `other.txt`。在新 ref 写入前后分别重连，旧引用、累计用量和截止时间不变。旧证据、旧审查和旧授权分别被拒绝。再次换基线制造同文件冲突，运行阻塞，两版旧候选仍可读取。
- **权限决定。** 在没有计划和候选时保存并恢复请求。20 轮并发批准，每轮两个不同命令只登记一个待执行动作。拒绝、过期、取消、范围不符、版本变化或策略收紧均未放行。Swift 协议样例在 arm64 上完成编解码往返，继续、批准一次、拒绝及两版交付授权的编码均不同，x86_64 类型检查通过。
- **调用终态。** 临时判定模型分别回放 Claude Code、Codex 和 agy 的合成样本。逐字节枚举两段读取的切分位置，每家均接受完整的成功样本并拒绝 13 组异常输入或进程状态。这次原型实验未覆盖 Grok。后续实测见下节。

其他机制也已做过独立验证。

- 在临时裸库中导入固定提交，并行创建两个工作树。回收后仍能读取两个候选，竞争同一旧值的两次 ref 更新仅一次成功。源仓库分支、引用、工作树列表、暂存与未暂存差异及未跟踪文件均保持原样。
- 取 `f3d2602` 的刷新策略作为基线，冻结 `f7beaa2` 的 7 个用例。无关改动仍失败 2 项，仅替换为修复版刷新策略后 7 项通过。不存在的测试名命中 0 项。两个候选均从归档提交另建验证副本运行。
- 临时 SQLite 实验中，20 轮模拟看板与 Legion 并发领取，每轮仅产生一个 Run，旧请求重放返回原结果。另测同版本决策竞争只有一方成功，重连后待处理动作仍在，取消后迟到的更新不生效。
- 独立的 SQLite 回执实验模拟丢失响应及重连，重复命令未新增运行，内容冲突被拒，三项状态变化分两页补齐。针对 macOS 13 的 arm64 和 x86_64 Swift 类型检查均通过，覆盖 `SMAppService.agent`、Mach 服务连接与监听、双向签名要求和协议接口声明。

以上原型实验仅验证底层机制和 API 可用性。

### 预览版代码验证

- 四家均在断网、空 HOME 的环境中通过本机帮助参数检查。四种模拟 CLI 各走规划、实现及独审三个角色，验证参数、输入、只读限制、允许的写路径、跨账号隔离和临时文件清理。真实 Grok 另做过一次只读合成调用，观察到顶层 `type=result`、`subtype=success` 和 `is_error=false`，原始合成流由严格解析器离线回放通过。没有用真实登录态执行项目任务。
- [引擎测试](../mac-app/Tests/WorkflowTests/EngineTests.swift)使用临时 Git 仓库、真实宿主 Python 和模拟模型，覆盖早停、择优、复审淘汰、拒绝自动复用授权、连续两次基线前进后重新验收，以及最后一次显式快进。[交付测试](../mac-app/Tests/WorkflowTests/DeliveryTests.swift)覆盖私有引用更新前后恢复、过期交付、前置依赖合入后重试、脏工作区、子目录规则和模拟 GitHub 回执丢失。
- 四路并发使用独立模拟 CLI 进程和合成账号，四个席位须全部到达屏障后才会执行。一轮包含规划、四次实现、四次独审与一次复审，合计十次模拟调用。Git 工作树的登记和移除在每个私有库内互斥，实际模型调用与宿主检查可并发。连续五轮检查四路竞写、十二个工作树并发申请和两张卡向同一分支交付，均通过。
- [验收器测试](../mac-app/Tests/WorkflowTests/VerificationTests.swift)在宿主实跑过 unittest 和同时含 XCTest、Swift Testing 的 Swift 包。pytest 报告解析有离线测试，宿主默认解释器缺少 pytest 时，对应集成用例跳过，产品明确阻塞该检查。隔离测试环境用 pytest 9.1.1 验证过根目录和子目录收集、转导入用例、修改断言被拒、其他用例回归和正常修复。
- [通信测试](../mac-app/Tests/WorkflowTests/TransportTests.swift)用匿名 XPC 验证双方代码签名、错误签名拒绝、断线恢复和重复命令。实际安装后的 Mach 服务仍需单独验收。界面用合成数据检查了中英文、日夜模式、常规和最小窗口下的新建与详情。

在允许 `sandbox-exec` 的 macOS 宿主上，从仓库根目录运行下列命令。测试默认使用模拟模型和临时仓库，不注册服务。第二条仅在无账号、无网络的隔离目录中读取四个已安装程序的帮助。

```sh
cd mac-app
swift test --filter Workflow
ELINK_WORKFLOW_LOCAL_HELP=1 swift test --filter InvocationTests/testInstalledHelpWithoutNetworkOrAccountsWhenRequested
```

### 并发实现与合成

交付模块由两个同平台实现者在独立工作树完成，均交付了候选。没有调用外部厂商模型参与本轮竞写。匿名 X 为第二份实现，Y 为第一份。评判按版本与证据、写入边界、恢复与审批、可维护性、离线测试五项各计 5 分。独立只读评审给 X 17 分、Y 16 分，集成者给 X 18 分、Y 16 分。

两案都用私有引用、版本确认和条件更新。采用 X 的候选归档核对、GitHub 检查及离线测试作为基础，合入 Y 的本地引用事务、设备与目录身份校验、关联 Issue 的 PR 正文和已确认步骤禁止重放。为避免出现两套事实记录，取消单独的票据文件，用 SQLite 事务保存交付目标、意图与最近已确认步骤。换基线后交回调度器派发，避免旧任务结束时误清理新执行句柄。合成后 18 项交付测试通过。
