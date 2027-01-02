# Loki

原生 local-first macOS 助手聊天客户端。当前包含单聊 UI、SwiftData 会话存储，以及调用本机已登录 CLI 的 Runtime Broker。

## 构建与运行

Apple Silicon、macOS 27 Golden Gate、Xcode 27.2、macOS 27.2 SDK、Swift 6。

在 Xcode 打开 `Loki.xcodeproj`，选择 Loki / My Mac，按 ⌘R。

```sh
xcodebuild -project Loki.xcodeproj -scheme Loki -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/xcode build
open .build/xcode/Build/Products/Debug/Loki.app
swift test --package-path Packages/LokiCore
```

Debug 可在构建目录中用 ad hoc 签名调试。请勿用 Debug 包覆盖「应用程序」里的 Loki。SPM package 提供 app 使用的 core module、Swift Testing 和显式集成探针。

### 正式安装与升级

在仓库根目录运行 `./scripts/release.sh install`。脚本用 Developer ID Application 构建 Release，核对主程序、LokiHost 和 LokiMLXWorker 的签名、团队、标识符和 Hardened Runtime。首次从开发版迁移时，macOS 可能需要重新授权。后续升级会在退出旧版前双向核验签名要求。验证通过后，脚本在同一卷原子替换 `/Applications/Loki.app`，启动新版并删除临时目录，不保留旧版副本。

- 需要团队 `993F5N3HV6` 的 Developer ID Application 证书及私钥。缺少证书会终止流程，不会切换到 Apple Development 或 ad hoc。主程序保留 `com.gofenix.Grollia` 和麦克风输入 entitlement。系统隐私授权仍由 macOS 管理。
- 仅构建并验证时运行 `./scripts/release.sh build`。产物在 `.build/release-signed/Build/Products/Release/Loki.app`。
- 仅验签时运行 `./scripts/release.sh verify /Applications/Loki.app`。追加另一个 Loki.app 路径即可双向验证 designated requirement。
- 脚本锁定 SwiftPM 依赖。已核对当前锁文件中的 MLX CudaBuild 在 macOS 上不执行编译，仅对这一份锁文件跳过命令行插件确认。依赖更新后恢复 Xcode 插件验证。脚本不上传公证，也不修改系统隐私授权。

原窗口的构建回读、Claude Code 任务交互及长会话滚动，见 [macOS UI 验收流程](docs/hardening-acceptance.md#native-macos-ui-verification)。

## 本地模型

构建 Loki 时需安装 Erlang/OTP 28 以上和 Elixir 1.17 以上，并为 Mix 准备 Hex 和 Rebar。Xcode 会把构建机架构的 Home Lab 运行时打进应用。首次构建需要下载锁定的依赖。中枢默认关闭，在「实时语音」中开启后随 Loki 运行，退出应用时停止。端口 4780 使用 HTTP 和 WebSocket，请仅在可信网络或隔离的 Tailscale 网络中开启。配对凭据保存在 `~/.loki/homelab/`。

构建 MLX 需要 Xcode 的 Metal Toolchain。若 `xcrun metal --version` 提示组件缺失，执行 `xcodebuild -downloadComponent MetalToolchain`。首次构建还需要联网解析 Swift 包。若 Xcode 请求批准 `mlx-swift` 的 `CudaBuild` 插件，先核对锁定版本和插件源码，再在 Xcode 中信任该插件。当前锁定版本在 macOS 上不会执行 CUDA 编译，推理使用 Metal。

在「设置 → 本地模型」下载 [Qwen3 4B 4bit](https://huggingface.co/mlx-community/Qwen3-4B-4bit)，约 2.3 GB。下载使用固定版本并逐文件校验 SHA-256，取消会清理临时文件。模型放在 `~/Library/Application Support/Grollia/Models/Qwen3-4B-4bit`，可在同一页释放内存或移除模型。无需安装 Python、Ollama 或启动本地 HTTP 服务。

选择单聊输入框下方的模型菜单，切到「本地 · Qwen3 4B」。下载完成后使用 MLX Swift 离线生成文字，不自动回退到云端。仅使用 Bot 指令和本地对话历史，上下文保留最近的完整轮次，最多 8192 个输入 token、2048 个输出 token。当前不支持本地工具、附件和群聊。空闲 5 分钟后释放权重。此模式约束本地推理，不会关闭应用中其他 Bot 已启用的联网任务。

安装权重后，可用 `swift run --package-path Packages/LokiCore LokiSmoke local-mlx` 验证流式生成、停止、立即续问和释放内存。下载取消测试需显式联网运行 `LOKI_LIVE_MLX_DOWNLOAD=1 swift test --package-path Packages/LokiCore --filter cancelLiveModelDownload`。

## 使用

1. Loki 以单实例运行，所有会话共用一个主窗口。点击侧栏搜索可找会话或直达消息。新建 Bot时选择名字、角色和颜色，默认使用 Pi 和本机主目录。右键会话可置顶、分组或标记未读。群聊回复保留发言者标记。有未读的会话在预览行显示蓝点和「有未读回复」，打开会话即清除；`+` 菜单的「查看未读」跳到下一个有未读的会话，「紧凑侧栏」把侧栏收成只留头像的一列，切换、新建、搜索和归档移到侧栏底部。
2. 顶部栏右侧可随时切换右栏的「详情 / 资料库 / 设置」。在「详情」里查看本机负载（CPU/内存/磁盘）、切换工作目录、在 Finder/编辑器中打开、管理常用任务、查看 Git 分支与改动统计、跟踪后台任务与上下文窗口用量；在「设置」或输入框模型选择器中切换 Harness、模型与思考深度。
3. 输入框按 `Return` 发送（或确认 `@`/`$`/`/` 补全菜单），`⇧Return` 在光标处换行；输入 `@` 引用工作区文件或提及成员，`$` 使用技能，`/` 执行命令（如 `/model`、`/effort`、`/new`、`/stop`、`/task`、`/wiki`、`/sub`、`/clear`）；右侧提供原生语音输入按钮。生成中发送的消息会进入输入框上方的排队区，支持「立即发送」、上下调整顺序、放回输入框编辑或删除。聊天正文优先显示，工具细节集中到可展开的 **Activity**。截图可发给 Pi、Claude 和 Codex。
4. Codex 和 Claude 默认在 CLI 自己的免批准模式下运行（Claude `--permission-mode bypassPermissions`，Codex `approvalPolicy: never` + `danger-full-access`），工具直接执行。若某个 CLI 仍然主动请求权限，会话上方会以一句话加可展开细节的形式等待用户批准或拒绝；未知请求只能停止，不能批准。

单聊和群聊在生成中仍可发消息。还没开始的消息会排队，可以收回成草稿。切换会话会保留草稿的正文、引用和附件。支持补充当前回复的 Harness 会在输入框 `+` 菜单里提供单独的草稿操作。输入框和前台权限卡只停止当前回复，后台任务继续运行。

右栏「资料库」可筛选和收藏链接、媒体、本地文件和交付物，并跳回原消息。输入框 `+` →「添加常用任务」创建可复用任务，在右栏「活动」编辑、暂停、立即运行或移除。停用 Bot 会暂停自动运行，但仍可主动聊天和手动跑常用任务。定时执行要求 Mac 保持唤醒且 Loki 仍在运行，窗口可以关闭。

首次启动只创建 agent 目录。升级保留已有历史，原静态示例继续标注 STATIC SAMPLE，其示例 follow-up 被隐藏。当前 CLI 没有本地 follow-up 生成源，因此 live 回复不生成建议 chips。

应用连接（MCP）入口在侧栏 `+` 菜单和搜索面板的「操作」里，打开后管理 Pi / Claude 的 MCP 连接器。

## 实现与验证状态

| Runtime | 实现 | 此环境的实测 |
| --- | --- | --- |
| Codex | app-server stdio JSON-RPC，initialize、account/read、thread/start/resume、turn/start、流事件与权限响应 | 本机真实两轮聊天通过；重开 SwiftData store 后使用同一 CLI thread id 继续，第二轮成功回忆首轮问候词 |
| Claude Code | stream-json stdin/stdout、resume、partial deltas、工具调用与 control_request 权限响应 | text/resume 两轮、store reopen、真实工具调用与权限面板 Decline/Approve once 均已实测 |
| Pi / omp | JSON print mode、session-dir 创建及 session 文件继续、text/thinking/tool 事件 | 本机 PATH 与常见目录未发现可执行文件，未通过真实聊天验证 |
| agy | stream-json、conversation 继续、step_update 和 result，未知权限请求停止 | 已实现，真实探针以非成功结果退出 |

Codex 和 Claude 的 text/chat 与 session resume 已实测，Pi/agy 保留未验证标签。工具、thinking、权限等待和取消通过协议 fixture / 本地进程测试；Bot 名册里程碑在真实 app 内用真实 Codex 发起一次 shell 请求，权限面板出现后选择 Decline，时间线由 Working 收为 Finished 且该工具记为 cancelled。Claude 的批准路径随后用真实 CLI 经 `SessionStore` 验收：Decline 当时得到 `User declined in Grollia` 失败行，Approve once 得到列出目录内容的成功行，两次都出现 `Waiting for approval` 阶段；此前的「工具直接被拒、面板不出现」是缺少 `--permission-prompt-tool stdio`。真实 app 内也已用 Claude Code 复现同一面板（`Runtime requests permission` / `can_use_tool` / Decline / Approve once / Stop run），并完成一次批准执行与一次拒绝，时间线收为 `4 steps, 1 failed, Finished`。视觉检查通过 Accessibility 树完成，截屏仍不可用。Pi/agy 的原生工具权限行为依赖各自 CLI；Loki 未增加自动批准参数。未知权限交互需要停止后使用 CLI 自身的交互客户端。该实现尚不能作为这些 CLI 的完整权限 UI。

Codex 新会话与恢复会话使用 `danger-full-access` sandbox 和 `never` approval policy。后续 turn 通过已保存的 CLI session id 恢复，仅发送新 prompt。恢复失败直接报错，避免悄悄创建新会话。

进程 transport 使用 POSIX spawn，沿用先前受限环境下的实现；尚未迁移到官方 Swift Subprocess 1.0.2。子进程原子创建专属 process group，stdin 写入在串行后台队列执行，stdout 按 NDJSON 分帧。取消只按持有的 process group id 发信号。leader 退出时，在回收 leader 前清理同组后代。运行中失败保留已收到的部分输出，应用重启会将残留 running 标记为 interrupted。CLI 自行脱离进程组的 daemon 不在当前清理覆盖范围内。

## 集成探针

以下命令会实际调用已登录的 CLI，可能消耗其正常额度。探针使用 app 的 SessionStore 和相同适配器，在 `.build/` 保存独立测试 SwiftData store，第一轮要求记住一个问候词，重开 store 后第二轮恢复 session。遇到权限请求会停止并报告，等待交互式 UI 处理。

```sh
swift run --package-path Packages/LokiCore LokiSmoke "$PWD"
# 可选第三个参数为 claude、pi 或 agy
```

## 布局

- `Loki/` 为 SwiftUI app、侧栏、Markdown 回复、权限请求和 composer；`Theme.swift` 是颜色/字阶/间距/动效的唯一来源。
- `Packages/LokiCore/Sources/LokiCore/` 包含 SwiftData models、SessionStore、CodexAdapter、StreamAdapter、OwnedProcess 与 discovery。
- `Packages/LokiCore/Sources/LokiSmoke/` 为两轮真实会话探针。
- `Packages/LokiCore/Tests/LokiCoreTests/` 覆盖协议事件、resume、权限等待、磁盘重开、进程组取消、leader 退出清理和大输入背压。

Loki 曾用名 Grollia 和 Iori。现有安装继续使用原 bundle ID `com.gofenix.Grollia` 和本地存储 `~/Library/Application Support/Grollia/Grollia.store`（含 SQLite sidecar），无需搬迁数据。Pi 会话在同一 App Support 目录的 PiSessions 下。附件和 Library 继续读取原目录。Debug 构建可用 `LOKI_STORE_PATH` 指定测试库，用 `LOKI_APPEARANCE` 强制浅色（`light`）或深色（`dark`）外观。两项设置均按 `LOKI_*`、`IORI_*`、`GROLLIA_*` 的顺序读取。现有偏好和 MCP 连接沿用原键名及连接 ID。CloudKit 关闭。SwiftData schema 增加的属性提供默认值或为 optional。已在原 milestone 1 存储的独立 SQLite snapshot 上验证升级，旧会话保留且新字段默认值有效。

Multica 源码仅用于理解协议和信息结构，SwiftUI 与 broker 独立实现。

## Codex milestone 验证

本轮正常 `xcodebuild` 和 `swift test` 经开发执行器的精确操作批准后运行成功。产品 runtime 始终使用 `approvalsReviewer: user`，开发执行器的自动 reviewer 不参与产品授权。

两轮 `LokiSmoke` 使用官方 `codex app-server --listen stdio://` 与 CLI 自有登录。第一轮回复 `HELLO-GROLLIA`，重开本地 store 后第二轮仅发送新问题，并回复同一问候词。两轮 CLI thread id 为 `01a1df8e-b5d9-7b21-a7c9-dd56320ceb15`。测试覆盖 resume 请求不携带完整历史、显式允许与拒绝权限、同组进程清理、无关进程存活、大输入可取消，以及重启保留 partial reply。

## Group/session milestone

新建菜单提供 Manage agents 和 New group room。可新增/编辑 identity 的姓名、instructions、domain keywords、默认工作目录与 runtime。Model ID 与 thinking effort ID 仅为 Codex 启用，使用已安装 app-server public schema 的 `turn/start.model` 和 `turn/start.effort`；空值沿用 runtime 默认，填写的 ID 由 CLI 校验。自定义值尚未实测供应商兼容性。

直聊切换 Harness 时，Loki 按运行时保留各自的原生会话。下一次发送时，若目标会话的配置仍匹配，就恢复该会话并补充游标之后的历史。首次使用或配置不匹配时，从本地可见历史重新选取上下文。交接记录按运行时和原生会话 ID 区分，记录已交付与省略的条目 ID，避免重复投递。

Codex 优先调用 `thread/inject_items`，按 user / assistant 角色注入历史，确认成功后再发当前请求。只有明确返回方法不存在（`-32601`）才改用文本交接。其他运行时直接使用文本。交接结果不确定时停止本轮，后续发送放弃不确定的原生会话并从本地历史重建。

直聊交接最多选取 64,000 字节的历史，实际额度还受当前请求和附件影响。支持并注册了动态工具的 Codex 会话可通过 `loki_thread_read` 读取当前会话省略的历史文本。用 `itemId="index"` 查看条目 ID，再按 ID 和 `nextTextOffset` 分页，每页最多 4,000 个字符。工具执行只作为历史文本提供，历史附件、推理状态和工具调用不会重放。

群创建选择至少两个独立 Codex identity，可共用同一个安装的 codex。每个 `RoomMember` 持有独立 CLI session ID 和 context cursor，room 间也分离。新输入只提供该 member cursor 后的可见 room context，成功后推进到其回复序号。中断时清除该 member 的不确定 CLI session 并重置 cursor，下一次新建 session 从 room context 重建。默认使用 room 工作目录，初值来自第一个成员，可在 Thread settings 编辑。

- 点击成员按钮插入 `@{agent-uuid}`，精确选定 identity，重名也可区分。
- 手输 `@Name` 支持无空格名字，必须唯一且完整匹配。未知/歧义 mention 不广播，不会退回默认调度。
- 无 mention 时**全员都被询问**，按 domain 词项相交数排序：最贴题的先说，`general` 不排序、按成员顺序参与。这个排序没有语义理解，只决定谁先说，不决定谁能说。每个成员都能用 silence marker 弃权，所以一个不相关的成员不会硬凑一句。
- 每个被问到的本地 Codex 看到此前成员已发的回复，据此判断自己是否有新的相关贡献。无贡献返回 silence marker，UI 隐藏该结果。代码只硬性抑制大小写/空白归一化后的**字面重复**，语义重复的避免依赖本地模型指令，未作强保证。
- 明确 @ 一个或多个成员时只问被 @ 的人，不再广播；未知/歧义 mention 不广播，也不会退回全员调度。
- 只有用户发送触发调度，assistant 回复不触发下一轮。取消会停止当前 app-owned process group 和后续成员；同组外自行脱离的 daemon 仍不在清理覆盖内。
- Search 检索标题和消息，标题可直接编辑；侧栏右键 Archive/Restore，Archived 切换存档列表。状态持久化。没有 CLI 原生 follow-up 生成源，因此不生成建议。

工具 name/summary/result 与错误在写入前进行 best-effort redaction，启动时也处理旧 trace/error。识别 bearer/header、常见 token 前缀、key/password/cookie assignment、私钥块，并将 trace/error 限长至 8192 字符。此规则不可能识别任意秘密；没有读取真实秘密进行验证。普通用户聊天正文不做该 trace redaction。

### 本轮验收

```sh
xcodebuild -project Loki.xcodeproj -scheme Loki -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build
swift test --package-path Packages/LokiCore
# 实际执行的 live probe，总计四个模型 turn，使用同一 SessionStore / room scheduler / adapter
Packages/LokiCore/.build/debug/LokiSmoke "$PWD" group
# 对已经写入的 probe store 离线复核，不再次调用模型
Packages/LokiCore/.build/debug/LokiSmoke "$PWD" group-receipt \
  "$PWD/.build/group-probe-9ACC2B08-C8AF-494C-9A7C-89B6530CD9A4.store"
```

四个真实 turn 分别为 Atlas 定向输入、Birch 定向输入、重开 store 后无 mention 的 Atlas、Birch 顺序回复。Atlas 的 thread id 是 `01a1dfbb-ed65-7850-b741-e3ee23f69c8d`，Birch 是 `01a1dfbc-0e09-7c80-822a-6030aeb7956d`。两轮各自回复 `Atlas ORCHID` / `Birch LOTUS`，没有 session 混用。probe 最初误要求重复回复可见，因此最后断言失败；修正验收器后对同一存储离线校验通过，后两条重复回复保持 hidden。没有追加模型调用。

测试覆盖 exact/ambiguous mention、词项路由、跨 room/session 隔离、cursor 增量、串行有界调度、silence/字面重复、无自触发循环、取消、搜索/重命名/存档/成员 reopen、synthetic redaction，以及之前的 direct/permission/process 测试。

GUI 的原拒绝仍然有效，本轮未访问 GUI、截图或 UI scripting。视觉与真实模型触发的权限/工具 UI 验收仍未完成。Claude/Pi/agy 保留未验证状态，本轮无 live smoke。

官方 Swift Subprocess 1.0.2 已通过正常批准获取并检查 source（tag commit `dbe21bd7dfd4ffef8c32588918542a8abfa1b54c`）。其 `TeardownStep.send` 支持隔离 process group；尚需证明可替换当前 duplex writer/backpressure、`waitid(WNOWAIT)` leader-exit cleanup 与 PID ownership 生命周期后才迁移。本阶段保留通过回归测试的 POSIX transport，没有引入第二个 spawn 实现。

## Hardening stage (2026-11-16)

当前房间默认**全员响应**（按 domain 排序逐个执行，每个成员可弃权）；明确 mention 时只问被 mention 的人，人数不再设上限。字面重复只在当前用户 turn 内抑制。旧 group milestone 的两 responder live receipt 是历史证据。

中断/取消后清除不确定 continuation，保留 partial output，下一次新建 CLI session 从聊天 context 重建。成功 resumed direct turn 仍只发送新 prompt。identity/instructions/domain/runtime/model/effort/有效 workdir/CLI override 的 fingerprint 变化会使相关 session 重建；排队期间修改成员配置则停止队列并提示重发。默认 workdir 仅影响新会话，已有会话使用自身设置。

Claude 本轮以 public stream-json、host permission prompts 和 manual permission mode 完成两轮真实聊天及 store reopen，session ID `9984775d-de68-4f40-a40b-540974e15010` 保持一致。后续补入 `--permission-prompt-tool stdio` 后，真实 CLI 的 `can_use_tool` 已能到达宿主：Decline 与 Approve once 两条路径均验收通过。agy 因 print permission response contract 不明确，本轮未做 live probe；Pi/omp 未安装。其他历史状态以上述最新结果为准。

详细验收清单、精确命令、回归测试和剩余 GUI 批准路径见 [hardening acceptance](docs/hardening-acceptance.md)。本轮继续保留已测 POSIX transport。

## Current-default acceptance

本轮用一次四 turn Codex probe 验证当前 default-one：amber 默认只有 Atlas；精确 mention Atlas/Birch 后串行运行，两者 session 分离；Birch 本地判断 silence；重开 store 后 violet 默认仅 Birch，原 session 回忆 `QUARTZ`。没有重复旧四轮 probe，也没有再次调用 Claude/agy/Pi。真实案例只证明该次 silence，字面去重继续由 fixture 验证。

本轮修复权限 request 数字/字符串 ID 混用与复用回调的 stale approval 风险，按 wire type/value、method 和 occurrence UUID 匹配。正常 arm64 build 与 27 项 Swift 测试通过。最新逐次 live receipt 见 [acceptance report](docs/hardening-acceptance.md)，未完成的 first-party transport 迁移及证明义务见 [migration plan](docs/subprocess-migration-plan.md)。GUI 与真实模型工具/权限 UI 仍未验收，agy/Pi 与 transport deviation 也未完成。

## 编辑现有群成员

群顶部 **Manage members** 可添加、移除和上下调整 Codex identities，至少保留两个。顺序决定默认候选优先级；运行中、排队中和已存档群不能修改。Cancel 不保存修改。

留任成员保留独立 session/cursor；新成员会看到已有可见群历史。移除保留历史回复和署名，但忘记该成员在本群的本地 continuation；以后重新加入会新建 session。其他群不受影响，群工作目录与草稿保持不变。每轮为现有 session 补充当前成员名单，消息仍按 cursor 增量发送。过期编辑器保存会被拒绝，需重新打开。

本轮无模型调用；通过真实 SwiftData 磁盘重开与 SessionStore/fixture 集成验证，29 项测试及正常 arm64 app build 通过。新编辑界面尚未视觉验收，既有 GUI 拒绝未重试。详见 [membership acceptance](docs/hardening-acceptance.md#editable-room-membership-milestone-2026-11-16)。

## 工具结果状态

工具 trace 现在区分 Running / Success / Failure / Cancelled / Unknown。只有公开协议的明确结果会标成功，缺少 outcome、旧历史和不完整工具均不会假装成功。工具失败可被 assistant 恢复，不等于整轮失败。展开后按收到事件的先后展示摘要、结果和时长来源；错误内容沿用脱敏与长度限制。Stop 标记尚在运行的工具为 cancelled，正常结束/失败/重启缺少工具结果时为 unknown。

Codex 使用公开 status、exitCode、MCP error、durationMs；Claude 使用显式 is_error。其余 adapter 的 outcome 未验证。本轮零模型调用，32 项测试、磁盘重开/旧合成 store 迁移与正常 arm64 build 通过；未做 GUI 或真实模型工具验收。详见 [tool outcome acceptance](docs/hardening-acceptance.md#explicit-tool-outcomes-2026-11-16)。

## 原生结构化回复

回复支持带语言标签及 Copy 的代码围栏、有序/无序/嵌套列表、可对齐和横向滚动的 pipe 表格，以及标题、段落、引用和行内格式。Copy 直接写入原始代码文本，保留空格、换行与特殊字符；未闭合围栏有明确标记。表格列内换行，长代码横向滚动。

使用自有 Foundation parser 与 SwiftUI，无新增依赖、WebView 或 Markdown 编辑器。原始 HTML 回退为文本，仅允许 http/https/mailto 链接。不是完整 CommonMark/GFM：不含语法高亮、远程图片或交互式任务列表。原始消息持久化格式不变。

本轮 38 项测试及正常 arm64 app build 通过，包含 SessionStore 流入与 SwiftData 重开。未调用模型，未使用 GUI；剪贴板点击和视觉排版仍待人工验收。详见 [structured reply acceptance](docs/hardening-acceptance.md#native-structured-replies-2026-11-16)。

## 运行时可用性与模型设置

Manage agents / 单聊 Thread settings 提供 Refresh availability，显示本机可执行路径，区分“找到 CLI”“登录状态”和“历史聊天已验证”。Codex 通过官方 app-server 的 account/read 与 model/list 读取状态和模型目录，不启动对话。刷新可取消，切换路径/runtime/workdir 会清除旧目录显示。

Codex 模型和 thinking 下拉仅显示该 CLI 返回的选项；Runtime default 不发送 override。旧自定义值保留并标记未验证，可恢复默认。选择不同模型时清除不受支持的 effort。Claude/agy help 虽公开相应参数，当前 adapter 尚未接入这些控制，界面明确说明；Pi/omp 缺失时不提供虚构选项。

本轮一次真实 metadata 检查返回 8 个 Codex 模型，**零模型对话 turn**；仅证明目录协议可用，不证明所有 model/effort 组合。43 项测试和正常 arm64 build 通过。GUI 未访问，视觉/实际选择后对话仍待验收。精确选项、公开来源和日志见 [capability acceptance](docs/hardening-acceptance.md#runtime-availability-and-catalog-backed-settings-2026-11-16)。

## Claude 模型与 effort

刷新 Claude availability 会读取当前可执行文件的公开 `--help`。本机 help 明确列出 model aliases：fable / opus / sonnet；effort：low / medium / high / xhigh / max。另有 Runtime default，选择默认时不传对应 flag。其他完整模型 ID 没有枚举，因此不提供任意输入。旧值不受当前 help 支持时需替换或恢复默认。

StreamAdapter 现在传递公开 `--model` / `--effort`，并在有 override 的 turn 启动前检查同一 binary 的 help。resume、stream-json、manual/host 权限交互沿用现有路径，不自动批准。更改设置沿用 context fingerprint 使下次会话重建。

一次真实 `sonnet + low` 问候完成，随后重开 store，选项和 session 保留；未追加第二轮模型调用。其他组合仅为 help 公布、未逐项实测，不能保证账号权限或模型内部行为。46 项测试与正常 arm64 build 通过，GUI/权限 UI 仍未验收。详见 [Claude control acceptance](docs/hardening-acceptance.md#claude-public-modeleffort-controls-2026-11-16)。

## Claude identity 指令

保存的 Agent instructions 现在通过公开 `--append-system-prompt` 追加到 Claude 默认系统提示；空白值不传参数。有指令时先检查同一 CLI 的公开 help，缺少支持会明确失败，不再静默忽略。值按独立 argv 原样传递，不经过 shell；NUL 会被拒绝。指令属于用户设置，不是秘密存储渠道。

指令不变时 resume 只发送新输入；修改/清空指令时新建 CLI session 并从本地历史重建。旧版“保存但未应用”指令的 Claude session 会在升级后首次使用时隔离重建。Codex 路径保持既有行为。

本轮 49 项测试和正常 arm64 build 通过。两次真实调用中：首轮按保存指令返回标记；重开 store 后修改指令，第二轮确实使用新 session，但模型将变更策略视为疑似注入并拒绝返回新标记。因此指令变更后的行为遵从尚未验证通过，没有重复调用强求通过。GUI 未访问，详见 [instruction acceptance](docs/hardening-acceptance.md#claude-saved-instruction-forwarding-2026-11-16)。

## Bot 名册与逐条 trace 时间线 (2026-11-16)

侧栏现在按 **Bots / Rooms / Older conversations** 三段组织。`+` 菜单（或 ⌘N）是 **New Bot…**，不再为某个 runtime 直接开 1:1 会话：Bot 是有名字、有 runtime、有工作目录的持久个体，创建时同事务分配唯一一条长期会话并立即打开。`Manage Bots` 改名自 Manage agents，仍可改名字、instructions、domain、runtime 和默认工作目录。升级时每个已有 agent 认领其最新一条未归档会话作为 home，其余遗留 direct 会话归入 Older conversations，不删除任何历史。

trace 不再是单块折叠：每段思考与每个工具调用各占一行，按事件到达顺序交错成一条时间线。运行中的行自动展开，结果到达后自动收起；整轮结束时外框从 Working 收为 Finished。行内显示工具名、摘要、时长与来源、成功/失败/取消/未知状态，展开可见完整 summary、result 和 call id。历史上没有分段记录的旧消息回退为单个折叠块，不需要迁移数据。

实现上 `TraceSegment` 是新 SwiftData 模型（thinking / tool 两类，各自按 sequence 排序），`Message.traceRows` 从 segments 派生渲染行；`ToolStep` 仍独立计数，避免与工具顺序耦合。

本轮 65 项 Swift 测试与正常 arm64 build 通过，并在真实 app 中用真实 Codex 走了一次工具请求：权限面板出现、选择 Decline 后工具状态为 cancelled、外框收为 Finished，`ZTRACESEGMENT` 持久化 `tool` 段。批准后真正执行命令的路径仍未验收。旧 store 在迁移后正常打开且历史行回退为折叠块。详见 [bot roster acceptance](docs/hardening-acceptance.md#bot-roster-and-per-step-trace-2026-11-16)。

## 实时活动与可见思考 (2026-11-17)

运行期间输入框上方只有一行状态：`Starting` → `Thinking` / `Writing` / `Running command` / `Reading files` / `Searching code` / `Making edits` / `Searching the web` / `Using a tool`，权限请求待决时变为橙色的 `Waiting for approval`。行尾的秒数每秒跳动，超过一分钟后显示 `1m 05s`。群聊里前面加上发送者名字，侧栏对应 Bot 或房间的预览行同步显示同一行状态，而不是停留在旧预览文字。结束时这一行消失，再无歧义地由回复下方的 `Replied in 12s` 接手（失败为红色 `Failed`，中断为 `Stopped`，不足半秒只写 `Replied`）。

Codex 的 `turn/start` 现在固定请求 `summary: "auto"`。此前不请求摘要，CLI 返回的 reasoning item 摘要始终为空数组，所以界面上永远看不到模型在想什么——这不是渲染问题。现在 reasoning item 开始时会立刻出现一行空白的 `Thinking`（带 spinner），摘要到达后填入该行。Codex 只在 item 完成时整块下发摘要，因此思考是按块出现而非逐字流；Claude 走 stream-json 的 `thinking_delta`，是逐字流。

思考与工具交错成一条时间线。只有正在跑的那一步自动展开：工具行在结果到达时收起，思考行在下一个事件（工具调用或正文）开始时收起，整轮结束时外框收起。读者手动展开/收起过的行保持手动状态，不再被自动规则抢回。

阅读位置也会跟随：内容增长时自动滚到底部；手动上滚后不再抢回，滚回底部即恢复跟随。

`Activity.swift` 把工具名映射为固定动作用词（Codex 的 `commandExecution`/`fileChange`/`mcpToolCall` 与 Claude 的 `Bash`/`Read`/`Grep`/`Edit` 等），未知名字回退到 `Working`，映射只是展示层，不是与 CLI 的契约。本轮 75 项 Swift 测试与正常 arm64 build 通过，新增活动阶段、权限优先、空思考行可见性、摘要合并与 elapsed 格式的测试覆盖。详见 [live activity acceptance](docs/hardening-acceptance.md#live-run-activity-and-visible-reasoning-2026-11-17)。

## Bot 头像、用户气泡与名册式界面 (2026-11-17)

每个 Bot 现在有形状 + 颜色组成的身份标记，按 Grok 的方式画成一块实心色块，上面一个白色形状标记，没有表情：13 种可选形状、12 种可选颜色，显示在侧栏行、会话头部、回复的署名行和 Bot 编辑器里。新建 Bot 时可以自选，未选或旧数据由名字派生（FNV-1a，跨重启稳定），因此升级不需要重写任何行。`Avatar.swift` 是这套标记的唯一来源。

侧栏顶栏收成一行：圆角搜索框加右侧 `+` 菜单，`Show archived` 移进菜单，两行占位不再存在。已验证的 runtime 不再在每行重复 `Chat verified`，只有未验证的 adapter 用橙色提示；会话头部只保留一个 `Verified` / `Unverified` 徽标。自己的消息变成右对齐的 16 pt 气泡，回复仍是左对齐文档；输入框是一个胶囊，只留 placeholder、发送按钮和运行时的 `Stop run`。

`Thread settings` 从内联 disclosure 改为 sheet。内联展开会把 detail 列的最小高度撑大，而 `.windowResizability(.contentMinSize)` 会把它传导成窗口最小尺寸，macOS 随后持久化了一个比任何显示器都高的 split view（实测列高 10367.5），下次启动把窗口恢复到屏幕外并画成空白——侧栏只剩渐变、detail 全白。现在 sheet 不参与窗口尺寸计算，窗口改用 `.automatic`，真实下限由 `frame(minWidth: 820, minHeight: 620)` 保证。连开连关三次后窗口仍停在 `241 134 1120 820`，split 列保持 `270 / 850`。

本轮 85 项 Swift 测试与正常 arm64 build 通过，新增头像解析与建 Bot 落库的覆盖。真实 app 内用 `+` → `New Bot…` 建了 `Scout`（Hexagon + Orchid），`ZAGENT` 落库 `Scout|hexagon|orchid`，旧 agent 的头像列保持空串并由名字派生；几何读数确认用户气泡贴右缘（x=1078）、回复贴左缘（x=576）。视觉外观本身仍未目视确认，截图在本环境不可用。详见 [avatar and layout acceptance](docs/hardening-acceptance.md#bot-avatars-user-bubbles-and-the-grok-style-roster-2026-11-17)。

## 统一名册与无标题栏窗口 (2026-11-17)

侧栏不再分 **Bots / Rooms / Older conversations** 三段。一个 Bot 的长期会话、一个群聊房间、一条遗留会话都是同一份名册里的一行，按最后更新时间统一排序：Bot 行以头像开头，房间行以同样的 26 pt 圆形标记（绿色气泡图标）开头，因此列表读起来是一列身份而不是几个分区。搜索覆盖 Bot 的名字/domain/instructions 与房间标题、消息正文；`Show archived` 仍在 `+` 菜单里，切换后同一份名册显示归档行。排序与筛选逻辑从 app 移到 Core 的 `SessionStore.roster(_:bots:query:archived:)`，返回 `RosterEntry`（`.bot(Agent, ChatThread)` / `.thread(ChatThread)`），由 3 项新测试覆盖混合排序、搜索和归档隔离。

窗口改为 `.hiddenTitleBar`：标题栏里原本画着窗口名 "Loki"，与名册式界面无关，现在不再显示。会话头部整体删除，改为右上角一个 `…` 菜单，内含 `Thread settings…` / `Edit bot…` / `Manage members…` / 归档或恢复；Bot 身份交给每条回复的署名行，运行状态交给 `Verified` 徽标与 `Replied in 12s` 文案，同一屏不再重复写两遍。

隐藏标题栏后 SwiftUI 仍会在侧栏上方浮一个无标签的方形侧栏开关。`.toolbar(removing: .sidebarToggle)` 对它无效，`.toolbarVisibility(.hidden, for: .windowToolbar)` 会把红绿灯一起删掉，直接 `removeItem` 会在下次校验时被加回；最终用 `SidebarToggleRemover`（`NSViewRepresentable` + 包装 `NSToolbarDelegate`，过滤 `com.apple.SwiftUI.navigationSplitView.toggleSidebar`）在 AppKit 层移除该项，红绿灯保持原位。

新建 Bot 弹窗重做：标题 `Create New Bot` 带右上角关闭按钮，名字输入提到形状网格之前，所有形状都用当前颜色绘制、选中项加环，宽度 500 pt。本轮 87 项 Swift 测试与正常 arm64 build 通过。

## 对齐修复与工具摘要 (2026-11-17)

截图里最刺眼的一处是实时状态行：`Thinking 2s` 的左缘比回复正文左侧整整偏出 74 pt，因为它还带着 `LiveStatusBar` 自己的 `.padding(.horizontal, 28)`，而消息列是 720 pt 居中再加 32 pt gutter。现在状态行复用同一套约束（`maxWidth: 720` + 32 pt gutter），和正文、trace 块、composer 一条竖线对齐。

时间线本身重写：不再用 `DisclosureGroup` 套一层 12 pt 填充的灰卡片，而是「一行灰色小字 + 折叠时用 1 pt 竖线悬挂行」。折叠箭头统一成 10 pt 宽的 `DisclosureChevron` 列，行详情再缩进 16 pt，所以「N steps / Thinking / Bash」和它们的展开内容落在同一条缩进栅格上，层级一眼可读。

两个内容质量问题一并修掉：

- 思考行原来 label 里显示 italic 预览、展开后又把同一段文本完整再贴一遍。现在只有文本长度超过 150 字才可展开，短思考就是一行灰字，展开不会重复自己。
- 工具行原来直接把 runtime 的原始 JSON 摊在 label 上（`{"command":"ls /Users/bytedance","description":"List working directory contents"}`）。新增 `ToolSummary`（Core，`ToolSummary.swift`）把 payload 读成人话：按 `query` / `file_path` / `path` / `pattern` / `description` / `command` / `prompt` / `url` 的顺序取值，路径超过三段压成 `.../最后两段`，超长截断加省略号；`commandExecution` / `fileChange` / `mcpToolCall` 这类 runtime 内部类型名显示成 `Command` / `Edit` / `Tool`。原始 JSON 只在展开详情里以 pretty-printed 形式出现。

另外：direct 会话的署名行不再重复 runtime（`Claude Code · claude` → `Claude Code`），群聊保留 runtime 因为同名 Bot 可能挂在两个 runtime 上；消息间距 32 → 24 pt，去掉消息区上方多余的分隔线；空态文案指向 Thread settings（工作目录字段已经搬进 sheet）。

`ToolSummaryTests` 新增 9 项覆盖字段优先级、路径压缩、换行压平、截断和空 payload。本轮 96 项 Swift 测试与正常 arm64 build 通过。

## 消息悬停操作 (2026-11-17)

鼠标悬到任一条消息上，右侧浮出三个不带背景的灰色图标（用户消息在气泡左侧，助手消息在回复收尾行的右端）：

- `Copy message`：复制消息原文（助手消息即 Markdown 源）。
- `Run this prompt again`：只在回答没站住时出现 —— 失败、被停止，或这是对话里最新的一条回复；重发的是那一轮的用户提示，作为新一轮消息追加，不重写历史（CLI 会话已经往前走）。
- `Message identifiers` 菜单：`Copy message ID` / `Copy run ID` / `Copy CLI session ID`（没有 session id 时不显示该项）。

实现：`Loki/MessageActions.swift`（新文件，pbxproj 四处登记）+ `MessageView` 的 `@State hovering` 与 `.onHover`。动作条即使在隐藏时也占着固定宽度（`opacity` 切换，不用 `if`），所以鼠标移上去文字不会跳动；`allowsHitTesting(hovering)` 保证看不见时点不到。牛仔测试：强制可见的构建里 AX 量到助手动作条右缘 3100（=阅读列右缘）、用户动作条 2533–2572（气泡左侧），菜单项三项齐全；正常构建里 AX 不再暴露这些元素，说明隐藏态生效。

## 实时状态回到回复里 (2026-11-17)

输入框上方那条 `Running command · 4s` 改成回复自己的收尾行：运行中它显示阶段和已用时间，结束时在**同一个位置**变成 `Replied in 8s`，窗口里不会再有一条浮动日志行出现又消失。

- `Loki/ActivityView.swift`：`LiveStatusBar` → `LiveCaption`（11 pt，`✳ 阶段 · 已用秒`，`ElapsedLabel` 按尺寸参数化，侧栏用 10 pt）。侧栏的 `LiveStatusLine` 保留。
- `Loki/ConversationView.swift`：`MessageView` 取 `activity: LiveActivity?`（只有正在流式的那条回复有值），`statusCaption` 在 `.running` 分支渲染 `LiveCaption`，其余分支的 `Replied in Xs`/`Failed`/`Stopped` 统一 11 pt，与 trace 行同一字阶。
- `Loki/TimelineView.swift`：折叠标题只留 `N steps`（失败数红色）和运行中的 mini spinner，不再写 `Working`／`Finished` —— 整轮状态由那条 caption 说一次就够；折叠块也不再有整宽灰底，展开的行才落在一块浅色内嵌块里。
- AX 实测（Claude Code 真实轮次，`/tmp/g_live`）：caption 在 x=2380（阅读列左缘），`Starting 0s → Running command 3s → Thinking 5s → Writing 8s`，每秒跳秒，结束后同槽位变 `Replied in 8s`；侧栏同步 `Claude Code, 14:55, Running command, 3s`。测试 97 项仍全绿。

## 统一 YOLO 与 Enter 发送 (2026-11-17)

用户反馈两点：一是实际用起来 Multica 从不问权限，弹出来的 `Runtime requests permission` 面板还摊着一整块原始 JSON；二是 Return 键发不出消息。

现在两个已验收的 runtime 都在 CLI 自己的免批准模式下启动，Loki 不再参与工具授权：

- Claude：argv 改为 `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-mode bypassPermissions`，同时去掉 `--permission-prompts host --permission-prompt-tool stdio`。保留它们会让 argv 看起来仍可能询问，而实际永远不会问。真实 CLI 探针确认 `bypassPermissions` 下工具直接执行、零 `control_request`。
- Codex：`thread/start` 从 `approvalPolicy: untrusted` + `read-only` 改为 `approvalPolicy: never` + `sandbox: danger-full-access`，`approvalsReviewer` 一并去掉。真实 `codex app-server` 握手探针确认命令直接执行、零 `requestApproval`、turn 正常 completed。

权限面板保留为异常路径：万一某个 CLI 仍然主动请求，仍可 Decline / Approve once / Stop run，但请求详情现在先读成一句话（工具名 + 输入摘要，复用 `ToolSummary`），原始 wire JSON 收进 `Request detail` 折叠里。

运行中的工具行不再自动展开：它在自己那一行已经写清「命令 + 人话摘要 + 计时」，展开只会把还没填完的原始 JSON 摊到回复中间。只有正在流式输出的思考行会自动展开。展开工具详情时，payload 先按人话显示，原始 JSON 收进 `Raw input` 折叠。

Enter 发送：多行 `TextField` 里 Return 会被 AppKit 的 field editor 变成换行，`onSubmit` 也不会触发，所以新增 `ReturnToSend`（`NSViewRepresentable`）在焦点位于输入框时挂一个本地 key-down monitor，抢在文本视图之前消费 Return。⇧Return 由该 monitor 直接往 draft 追加换行（交给 field editor 会把整段文字变成全选），⌥Return 保留 AppKit 自己的换行，⌘ 组合交给菜单。monitor 还要求输入框所在窗口仍是 key window，避免 sheet 里的文本框按 Return 被当成发送。发送按钮的 help 文案改为 `Send message (Return, ⇧Return for a new line)`。

侧栏左上那个浮动方块回归也一并修掉：SwiftUI 在工具栏重建时会把 `com.apple.SwiftUI.navigationSplitView.toggleSidebar` 加回来，原来的过滤只在下一次 layout 时生效。新增 `SidebarToggleItemWatcher` 监听 `NSToolbar.willAddItemNotification`，一旦该项被重新插入就立刻移除。

验证：`swift test` 97 项全绿；真实 Claude CLI 经 `SessionStore` 跑一轮 `ls`，零权限提示、`Bash` 成功、run completed（`Replied in 7s`）；真实 `codex app-server` wire 探针 `approvals=0`、命令 items 正常 completed。真实 app 内也已验收（Accessibility 只读读数 + store 复核）：输入文字后按普通 Return 即发出，store 新增 user 消息与一条 5.64s 完成的 run；⇧Return 只把换行写进 draft（`alpha\nbeta`），不发送；YOLO 轮次里 `Bash` 直接执行成功（`List working directory contents`、2.24s、真实目录输出），全程没有权限面板；trace 收起时只有一行 `1 step, Finished`，展开后行为 `Bash, List working directory contents, 2.2s`，原始 JSON 收在 `Raw input` 里；工具栏里 `Hide Sidebar` 不再出现。

## 选中消息文字并引用 (2026-11-17)

- 在任意消息或回复里选中文字，选区上方会浮出一个小胶囊 `Add to chat`（右侧带 `⌘L` 提示）。点它或按 ⌘L，选区会以 Markdown 引用（每行 `> `）的形式放到输入框最前面，光标回到输入框，接着写自己的话即可。
- 引用格式由 `QuotedText.blockquote` 统一处理：首尾空白丢掉、空行保留 `> `、末尾补一个空行，方便紧跟正文（5 项单元测试）。
- 实现：`SelectionQuote.swift` 里的 `SelectionWatcher` 每 0.1 秒读一次当前 `NSTextInteraction` 视图的 `accessibilitySelectedText()`/`accessibilitySelectedTextRange()`，用选区矩形把胶囊定位到转写列里；没读到选区时 ⌘L 会退回「让响应链执行 copy、读完剪贴板再原样写回」的方式取文本。
- 限制：真实鼠标拖选无法在没有指针事件的情况下自动验证，胶囊位置与插入行为已用注入选区的临时构建验证过（胶囊出现在选区上方 42 pt、宽度 118 pt；插入后输入框内容为 `> …` 且原有草稿被保留）。

## 像同事一样对话：steer、多气泡与主动性 (2026-11-17)

目标是把 Loki 做成一个能当 IM 用的 personal agent：bot 像同事一样回消息，可以每条都响应，也可以在回答过程中接收你补的话，一次说好几段，必要时自己开口。

**先实测了 CLI 能力**（真实 Claude Code 2.1.326，`/tmp/claude-steer-probe/`）：

- turn 运行中向 stdin 写第二条 user message，工具会跑完，模型按新指令回复，整轮只产生一个 result —— 是**追加**，不是打断。
- 同一个 `result` 之后继续写消息，同进程会再跑一轮。所以跨轮不必重启进程。
- `control_request{interrupt}` 能立刻停掉正在跑的工具（`sleep 20` 在 6.02s 被终止）。
- 一个 turn 内确实会产生多条独立 assistant 文本：`我先统计该文件的行数。` → `Bash wc -l` → `共有 3 行。`
- Codex 侧是原生 RPC：`turn/steer`（要求 `expectedTurnId` 前置条件）和 `turn/interrupt`。

**1. 运行中可以补话（steer）**

`RuntimeConnection` 新增 `acceptsSteering` 和 `steer(_:emit:)`。Claude 走已有的 stream-json stdin；Codex 走原生 `turn/steer`，并记录 `activeTurnID` 作为前置条件，保证输入不会落到已经结束的 turn 上。`SessionStore.steer` 把你补的话作为**独立一条 user 消息**写进转录（记录诚实），同时把文字送进正在运行的 turn。输入框在运行中不再禁用：按 Return 是 steer，不是被吞掉。

**2. 一次回好几条（气泡）**

`TraceSegment` 新增 `.text` 类型，文字和思考/工具进同一条段流。`Message.bubbles` 按**工具调用**切分气泡：模型叙述 → 调工具 → 再汇报，就是两个气泡，工具行挂在它促成的那个气泡下面。**思考不切分**——停下来想不属于“新的一条消息”，否则一句回复会碎成一堆片段。只有一个气泡时渲染路径与原来完全一致。

**3. 主动性**

`Agent.proactiveMinutes`（默认 0 = 关闭）。开启后，`shouldSpeakUp` 要求：会话空闲超过阈值、有历史可推理、且距上次主动发言也超过阈值（否则一次主动会喂出下一次）。`speakUp` 让 bot 带着自己的 instructions 和对话上下文自问一次，没话说就回 `GROLLIA_SILENT`，此时**自问的 prompt 和空回复一起隐藏**，转录不留痕迹。主动消息在 UI 上带 `On its own` 标记，绝不会被误读成你说的话。

**验证**：`swift test` 113 项 / 14 suites 全绿；arm64 app 构建通过。真实 Claude CLI 对 store 副本（`/tmp/grollia-verify/`，原始数据未动）跑通三条：

```
STEER ACCEPTED true / STEER RESULT status=completed text=SECOND / MESSAGES added=3
BUBBLES count=1 rows=2
PROACTIVE default off=true → opted in 16min quiet → shouldSpeakUp=true
PROACTIVE marked=1 hidden=[true] / visible 5 -> 5
```

**未验证**：真实鼠标拖选触发的气泡视觉、主动性在长时间真实使用中的节奏是否合适、Codex `turn/steer` 尚未跑真实 CLI 探针（协议来自 `codex app-server generate-json-schema` 的公开 schema）。

## 附件、引用与 Bot 交接 (2026-11-17)

对齐 Grok Bot 的三块：文件输入、消息级引用、Bot 之间的交接。范围按用户指定收窄：**附件只做 Claude**，Codex 后面再优化。

**附件**

`Attachment` 模型（`Models.swift`）+ `AttachmentStore`（新文件）。字节存在 `Application Support/Grollia/Attachments/<uuid>/`，`relativePath` 相对该根，所以搬动库不会让文件失联。

- 输入：回形针按钮、拖拽、粘贴。待发送的文件只活在 `ComposerView` 的 `@State` 里，发送时才落库；放弃就什么都不留。
- 图片走 wire：`{"type":"image","source":{"type":"base64","media_type":...,"data":...}}` + 文本块。这是先用真实 CLI 探针验过的格式，不是照文档猜的。
- 非图片复制到 bot 的 workdir 下 `.grollia-attachments/<turn>/<attachment-id>/`，以文件路径提供给 CLI。附件 ID 区分同名文件。
- 只有附件没有文字也能发（截图里带着问题时不该被拦）。
- **其他 runtime 收到图片直接拒绝**，且在写入转录**之前**就拒绝，不会留下一条图片永远到不了的消息。

**引用**

`Message.replyToID`（裸 UUID，不建关系）。hover 出现 `Reply`，输入框上方显示引用条。发送时把被引用原文以 Markdown blockquote 放在本轮 prompt 最前面，复用已有的 `QuotedText.blockquote`。

**消息时间**

跨天插入日期分隔条（Today / Yesterday / M月d日），鼠标悬停时署名行右侧显示 `HH:mm`。

**`@` 补全**

群聊里输入 `@` 弹出成员建议，选中后替换成 `@{uuid}` 规范形式。**限制**：SwiftUI 的 `TextField` 不报告光标位置，所以只能补全草稿**末尾**的 token；句子中间插入仍需用原有的 `@Name` 按钮。

**Bot 交接**

- 房间从 Codex-only 放开到「已验证的 runtime」（Codex + Claude）。`RuntimeCapabilities.isVerified` 判定；pi/agy 仍被拒。
- 成员回复里 `GROLLIA_HANDOFF: @Name <任务>` 会被从正文剥掉（协议不该出现在气泡里），转录留一行 `X handed this to Y: ...`，然后触发目标成员。
- **限定一跳**：`reply(depth:)`，`depth == 0` 才解析交接。防止两个 bot 互相踢皮球。
- `GROLLIA_SILENT` 优先于交接：沉默的回复不交接。

**验证**

```
MIGRATION OK   agents=7 threads=10 messages=78 runs=39（真实 store 副本，原始未动）
IMAGE status=completed  reply=Red
IMAGE stored=1 file=.../Attachments/<uuid>/red.png  file on disk=true
QUOTE token recovered=true        ← 用一个模型没见过的随机 token 验证
CODEX image send accepted=false   ← 发送前拒绝，不留半截消息
swift test 128 项 / 16 suites 全绿
```

**未验证**：拖拽与粘贴的真实指针/剪贴板交互、房间交接在真实双 Claude 成员下的表现、`@` 补全在中间位置的行为（已知不支持）。

## 界面质感重塑与双外观 (2026-11-18)

界面改成一套跟随系统的双外观设计，浅色和深色同权：颜色、字阶、间距、圆角、动效集中到 `Loki/Theme.swift`，视图只引用角色（`Theme.Palette.canvas`），不再写死色值，也不做 `colorScheme` 分支。

**调色板**：近白/近黑的分层表面（canvas / sidebar / surface / surfaceRaised）、1 pt hairline、三级文字色，彩色只留给 Bot 头像和链接。主操作是「前景色压成一块板」而不是彩色按钮：浅色下近黑底白箭头，深色下白底黑箭头。对比度按预算核算过（正文 17.8:1 / 18.5:1，secondary 7.5:1 / 6.8:1，tertiary 4.9:1 / 4.5:1）。动态颜色用 `NSColor(name:dynamicProvider:)`，切换外观不需要重建视图。

**组件**：侧栏去掉系统材质和系统蓝选中态，改成自己的灰阶平面 + 中性选中板 + hover 填充；composer 从 21 pt 胶囊改成 18 pt 圆角矩形，聚焦时描边加深；用户气泡从绿色雾改成炭灰底 + 近白字（浅深两套都保持深底，保证白字始终成立）；代码块、引用块、表格、trace 行组从半透明灰改成 surface + 细线；引用块从填充卡片改成左侧竖线；追问从系统 bordered 按钮换成自定义 chip；`Add to chat` 浮标从模糊材质改成实底 + 细线。

**微动效**：全部收敛到 `Theme.Motion`，并通过 `.gAnimation` / `.gEntrance` 应用 —— 开启「减弱动态效果」时降级为瞬时切换。新消息 4–6 pt 上浮 + 0.99→1（只对 2 秒内的新消息生效，回滚历史不会重播）；hover 0.12 s 只变颜色不位移；按下 `scaleEffect(0.97)`（发送键 0.94）；composer 聚焦 0.15 s 只变描边不变高度；发送时引用条与附件 chip 随输入框一起收起；运行结束的 live caption 原地交叉淡入成完成文案；trace 折叠 0.18 s + chevron 同曲线旋转，新增行 4 pt 上浮；选区浮标 fade + 4 pt 上浮。

**验证**：arm64 build 通过；动态颜色的 appearance 解析用独立探针实测（aqua → `0.980`、darkAqua → `0.040`）。本机 `screencapture -l <windowID>` 可抓窗口而不抢焦点（全屏截图会失败并报 `could not create image from display`），`AXIsProcessTrusted` 为 true，因此浅色外观已逐区域截图核对：侧栏（搜索/加号圆钮、浅灰选中板、无行分隔、底部身份行）、助手气泡（`#EDEEF1` 无描边）、彩色署名、composer（浅灰实心 + 两端圆钮）。深色外观未实际运行过（系统当前是浅色）。

## 审美对齐 grok bot 的第二轮 (2026-11-18)

对照参考截图逐项补齐，并修正上一轮的一处误判：**助手回复原本按「文档式、无气泡」处理，但参考截图里回复明确是浅灰气泡**，这一条推翻并重做了。

**结构**：助手回复改为浅灰气泡（`bubbleAssistant`，无描边无阴影，16 pt 圆角，16×12 内边距）；**气泡贴合文字宽度** —— 渲染器会撑满可用宽度，所以宽度按每一行文字实测后封顶到阅读列，短回答是小气泡而不是整列宽的板子；trace 折叠行留在页面层而不进气泡。**气泡随第一个字出现**：turn 刚起步时没有内容，空白板子只是页面上一个灰框（下方 caption 已经在说"正在运行"）。

**单聊与群聊分开**：单聊不再每条重复发言者 —— 头像和名字在 header，正文只有两个人的声音；群聊仍逐条署名，因为那里要分辨是谁在说话。侧栏行也去掉了时间戳，列表本来就按最近排序。

**侧栏**：顶部搜索框改成「搜索圆钮 + 加号圆钮」，点搜索才展开胶囊输入框；底部新增身份行（头像 + 系统用户名 + `Local workspace` + 网格按钮）；选中板改浅灰 `#DCDEE2` / `#31353A`（tint 只作用在 List 上，窗口 accent 单独一个中性灰以免毁掉焦点环）；行分隔去掉，行距 8，头像 26→30。

**其余**：composer 改浅灰实心无描边（`composer`）、22 pt 圆角、左端圆形 `+`、宽 860（比阅读列 720 宽）；发送键禁用态去掉描边圈，只留裸箭头；日分隔去掉两侧横线，改纯居中；附件从小 chip 改成卡片（图标方块 + 文件名 + 大小）；正文 14.5 → 15；侧栏预览过滤 Markdown 语法（`ReplyMarkdown.preview`，9 项测试）。

**深色外观实测修正**：切到深色后截图发现助手气泡 `#16181B` 与 canvas `#0A0A0B` 只差 12 级、几乎看不出，用户气泡也太暗。改成四个平面的固定顺序 —— canvas → composer → 助手气泡 → 用户气泡 —— 浅色往上爬、深色也往上爬：canvas 10 / composer 22 / 助手 31 / 用户 51（浅色对应 250 / 243 / 237 / 26）。

**验证**：arm64 build 通过；`swift test` 152 项 / 19 suites 全绿（含新增 `ReplyPreviewTests` 9 项）；窗口级截图（`screencapture -l <windowID>`，不抢焦点）在**浅色和深色两套外观下**逐区域核对：侧栏（搜索/加号圆钮、浅灰选中板、无行分隔、底部身份行）、助手气泡、群聊彩色署名、用户气泡、composer。逐像素读数确认四层顺序在两种外观下一致。动效仍未目视确认（无法录屏）。

## 群聊改成全员响应 (2026-11-18)

截图里的房间出现了「怎么只有你一个人回我」。根因不是"第一个响应"，而是 `RoomPolicy.select` 在没有 mention 时对 domain 做词项相交后 `.prefix(1)` —— 只留一个候选；而所有 bot 的 domain 都是默认 `general`，`general` 匹配一切，于是永远轮到排第一的成员。被选中的那个之外，成员根本没被启动，也不存在常驻监听进程。唯一"主动"的 `proactiveMinutes` 被 `shouldSpeakUp` 的 `thread.kind == .direct` 直接排除在群聊之外。

**改动**：`select` 从"选一个赢家"改成"只排序"——全员都是候选，按 domain 词项命中数降序、同分按成员顺序（`general` 不排序也不丢弃）。第一个回答的人看完自己的回复后落库，后面的成员 resume 时能看到它，再决定要不要 `GROLLIA_SILENT` 弃权。弃权与字面重复隐藏沿用原有路径。mention 仍然精确指定，但去掉了 `.prefix(2)` 的上限。

**配套**：成员 prompt 增加一句「每位成员都会被询问，请从自己的 domain 发言，不要替所有人把整个请求答完」；一个成员失败不再中断其余成员（原来 `break`，改成继续）；`Manage members` 与建房 sheet 的文案同步；README 的调度说明同步。

**代价**：一条消息 = N 次真实 CLI turn，串行执行（`peak == 1`）。3 个成员时最后一条要等前两条跑完，延迟和 token 都是原来的 3 倍。这是「像 grok bot 一样群聊」的必然成本；并行版本需要把 `active[UUID: RuntimeConnection]` 单槽改成多槽，未做。

**验证**：`RoomTests` 18 项全绿，包含新增的 `everyoneIsAskedWithTheBestMatchFirst`（广播 + 排序 + `general` 不丢弃 + 同分按顺序）与改写后的 `aRoomAsksEveryMemberAndQueuedEditsStop`（无 mention 时 2 个 prompt、`peak == 1`、排队中改配置仍会停止队列）。arm64 build 通过。

## 表格改为可逐格选中 (2026-11-18)

回复里的表格只能整体选中，拖拽会把整张表染蓝，选不出某一行里的一个会议名。

根因不在样式：`MarkdownText` 把整张表渲染成**文本里的一个附件**（`MarkdownTextConverter.visitTable` → `renderAttachment`），而附件在选中模型里是**一个字符**。实测确认：父 `AXTextArea` 的 `AXValue` 里根本不含表格文字，AX 树里也没有单元格。

**修法**：新增 `ReplySegments.split`（LokiCore），在渲染前把**顶层表格**从 Markdown 源码里拆出来，交给 `ReplyTableView` 用 SwiftUI `Grid` 画成真正的 `Text` 单元格；普通段落仍走原来的单文本视图，跨段选择不受影响。表格解析覆盖：无外框竖线、对齐标记（`:--` / `:-:` / `--:`）、ragged 行补齐/截断、`\|` 转义、围栏代码里的伪表格不误判、带竖线的普通句子不误判。嵌套在引用/列表里的表格仍留在 Markdown 里走附件路径（少见的形态，不值得为它重写缩进）。

**验证**：`ReplySegmentsTests` 9 项；AX 实测每个单元格是独立可选中元素 —— 对 `"10:30–11:00"` 设 `selectedTextRange` 0..5 得到 `"10:30"`，对 `"Loop 开发日会"` 得到 `"Loop "`，并触发了 `Add to chat` 浮标。全量 172 tests / 22 suites 通过。**拖拽选中本身未实测**（合成鼠标事件进不了非前台进程，而把窗口拉到前台会打断你）。

## Bot Template (2026-11-29)

**是什么**：新建 Bot 时先选一个模板。模板是编译期常量（`BotTemplateCatalog`），不是运行时父级：选择时把 soul、domain、巡视重点、记忆维护 cadence 和计划任务**复制一次**到新 Bot 和它的主页会话，并在 `Agent.originTemplateID` / `originTemplateVersion` 留一个溯源戳。之后模板怎么改都不会碰已存在的 Bot，也不新增 `@Model`、不改 `Persistence.schema`。

**六个模板**：空白 Bot（不播任何东西，也不留溯源）、代码审阅（4h 巡视 / 每晚整理 / 只读、按「改动意图 → 风险点带文件:行号 → 缺失测试 → 可否合并」回复）、缺陷调查（4h / 每晚）、发布说明（每晚 / 每天 17:30 整理当天提交）、每日简报（每晚 / 每天 09:00）、会议准备（每晚）。

**播种边界**：模板只写 cadence 和重点，**不替主人打开**巡视、记忆维护开关。soul 末尾追加一段一次性「开局说明」，写明首次对话要做什么、哪些需要主人配置，并声明它是笔记而非长期指令。名字冲突沿用 `freeBotName`（追加 ` 2`），头像按「用户显式选择 > 模板值 > 名字派生」取值。

**界面**：`+` 菜单的 New Bot…（⌘N）打开 880×600 的模板 gallery：左侧自动聚焦的搜索、类目 chips、按类目分组的 30 pt 名册行；右侧详情固定头（avatar 44 + 名字 + 一句话 + 「用这个模板创建」）与四段正文（它会先做什么 / 需要你配置 / 自带 / 示例输出）。↑↓ 选择、Enter 使用、Esc 先清搜索再关闭；窄宽度下详情原地替换列表。gallery 只预填新建 sheet，点 Create 才落库；新建 sheet 顶部只读显示「模板 · 名字」并可「更换」。Bot 设置的「智能体」段在 `originTemplateID` 非空时显示只读「来自」。

**验证**：`swift test --package-path Packages/LokiCore` 全量 **277 tests / 36 suites** 通过（新增 `BotTemplateTests` 7 项 + `SessionTests.creatingABotFromATemplateSupersedesNothing`，覆盖 id 稳定、示例/节奏/计划合法、soul+domain+avatar+origin 播种、空白无溯源、同名加后缀、以及创建模板 Bot 不覆盖已有 Bot 与会话）；`xcodebuild -scheme Loki -destination 'platform=macOS,arch=arm64'` build 通过；`plutil -lint` 通过。gallery 的键盘路径与自动聚焦未做窗口级实测（无法在不抢焦点的情况下驱动 sheet）。

## Bot 是拟人的，不是工具 (2026-12-04)

对照 grok bot 之后，把三类「把 Bot 内部机制做成控制面板」的东西从界面上拿掉。原则：Bot 的灵魂、记忆和主动性属于 Bot 自己，用户在聊天里用自然语言交代，不在设置页里改参数。上面各节里对这些功能的描述是当时的实现，以本节为准。

**群聊不再按领域排序，也没有交接协议**

- `RoomPolicy.select` 在没有 mention 时按成员顺序返回全部成员，不再用 domain 关键词打分排序。每个成员依次被询问，自己决定有没有新的有用内容；没有就回 `GROLLIA_SILENT`。
- `GROLLIA_HANDOFF` 交接协议已移除：`RoomPolicy.takeHandoff`、`Handoff` 和 `SessionStore` 里的一跳交接逻辑一并删除。`RoomDispatch.allowsHandoff` 改为可选并恒为 `nil`，只为让移除前排队的消息仍能解码。
- 群聊提示词里不再出现「你的领域」，改为说明「每位成员都会被依次询问，已有人答过或没有新内容就沉默」。
- `Agent.domain` 字段保留在数据模型里：它仍参与会话指纹和 Bot 搜索，但界面上没有任何地方能修改它。
- `GROLLIA_SILENT` 保留。主动开口和常用任务也在用它。

**设置页不再暴露灵魂、记忆和领域关键词**

- 会话详情栏不再有「设置」页签，只留「活动」「资料库」两个，和 grok bot 一致。Bot 自己的设置放在「活动」页底部：模型与运行时、权限、一句话描述、默认工作目录、主动开口。
- 现在没有任何界面能手动编辑 `Agent.instructions`（灵魂）或 `Agent.memory`（记忆）。灵魂只在创建 Bot 时从模板带入一次；记忆只由「记忆整理」写入。用户在对话里说「记住 X」能保存，但要等下一次记忆整理才落下来。

**「内务」板块已移除**

- 「活动」页删掉「内务」板块（巡视开关、节奏、仅工作日、巡视重点、立即巡视、记忆整理开关、立即整理、撤销上次）。页面现在是：常用任务、电脑。
- 模板详情删掉「巡视」「记忆整理」两行，只留「计划」。
- 聊天里的巡视注记保留：Bot 巡视的结果仍以消息形式出现在对话里，和 grok bot 的做法一致（它的详情栏只有一句「Routines are recurring tasks this Bot runs on a schedule. Ask it in chat to set one up.」，没有开关）。
- 底层的定时巡视和记忆整理调度没有改动，只是不再有界面入口。新建的 Bot 这两个开关默认是关的；以前手动开过的 Bot 会继续按原节奏运行，但现在没有地方关掉。

**验证**：`swift build` 通过；`swift test` 309 个测试，失败的 4 个用例（`speakUpDoesNotDuplicateWorkerResults`、`stageFollowsTheRunEventByEvent`、`pendingPermissionOverridesTheStoredStage`、`diskPersistsCLISessionAndNewSeedHasNoSamples`）在改动前同样失败；`xcodebuild … build` 通过；重启 app 后在「活动」页和「设置」页截图确认。未验证：真实 CLI 下的群聊表现、模板详情页的实际显示、深色外观。

## 对齐 grok bot 的设置与切换入口 (2026-12-05)

对照 grok bot，把「当前用什么、随手能改什么」放到聊天界面上，把 app 级的设置从 Bot 身上拿走。原则不变：一个 Bot 对应一个 harness，harness 和 model 可以随时切换；Bot 的内部机制不做成设置项。

- **输入框下方显示当前运行时和模型**：输入框下面多了一行「Pi · 模型名」胶囊，点开就是模型与运行时选择器，不用再进详情栏。会话标题旁边没有加任何东西。Bot 正在回复或有后台任务时，胶囊变灰并在旁边说明原因。
- **详情栏只留两个页签**：「活动」「资料库」，和 grok bot 一致。原来的「设置」页签去掉了，Bot 自己的设置（模型与运行时、权限、一句话描述、默认工作目录、主动开口）放在「活动」页底部。
- **Bot 设置去掉「通知」和「启用 Bot」**：这两项是 app 级的，不再按 Bot 存。新增「一句话描述」，由用户自己写，不进入提示词。
- **通知改成 app 级开关**：`SessionStore.noticePreferences` 存在 `UserDefaults`（`iori.notices.*`）。原来每个 Bot 上的四个通知字段保留在数据里，不再被读取。
- **新建全局设置窗口**（菜单「Loki → 设置…」）：外观（跟随系统 / 浅色 / 深色）、已停用的 Bot（可在这里重新启用）、通知开关。没有加任何快捷键。
- **新建 Bot 只需要名字和头像**：去掉了运行时选择和「从模板开始」。运行时自动选本机已安装的一个（Claude → Codex → Pi），工作目录用主目录。`BotTemplateGallery` 和 `BotTemplateDetail` 两个视图因此没有入口了，文件暂时保留。

**验证**：`xcodebuild … build` 通过；`swift test` 309 个测试，失败的 4 个用例与改动前相同（`speakUpDoesNotDuplicateWorkerResults`、`stageFollowsTheRunEventByEvent`、`pendingPermissionOverridesTheStoredStage`、`diskPersistsCLISessionAndNewSeedHasNoSamples`）。界面：新构建启动后截图确认输入框下方出现「Pi · CLI 默认」胶囊、会话标题旁没有变化。其余界面（点开选择器、详情栏两个页签、全局设置窗口、新建 Bot）在验收时屏幕处于锁定状态，还没有实际操作过。
