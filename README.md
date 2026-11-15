# Grollia

原生 local-first macOS 助手聊天客户端。当前包含单聊 UI、SwiftData 会话存储，以及调用本机已登录 CLI 的 Runtime Broker。

## 构建与运行

Apple Silicon、macOS 27 Golden Gate、Xcode 27.2、macOS 27.2 SDK、Swift 6。

在 Xcode 打开 `Grollia.xcodeproj`，选择 Grollia / My Mac，按 ⌘R。

```sh
xcodebuild -project Grollia.xcodeproj -scheme Grollia \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/xcode build
open .build/xcode/Build/Products/Debug/Grollia.app
swift test --package-path Packages/GrolliaCore
```

本地开发使用 ad hoc 签名。SPM package 提供 app 使用的 core module、Swift Testing 和显式集成探针。

## 使用

1. 从侧栏新建菜单选择 runtime，创建 1:1 会话。
2. 展开 Thread settings，填写绝对工作目录。CLI path 留空会自动寻找，也可填写绝对可执行文件路径。
3. 输入消息并按 ⌘Return。实际输出会流入文档式消息，思考与工具步骤可展开，Stop 终止 Grollia 启动的进程组。
4. Codex 和 Claude 的可识别权限请求会在会话上方等待用户批准或拒绝。未知请求显示细节并允许停止，不能批准。

运行中禁止重复发送同一会话。Model 和 thinking 使用 CLI 自身默认值。CLI 仍可能按其现有配置访问供应商，Grollia 在本机运行 CLI 并保存会话。CLI 路由、代理和登录由 CLI 自身管理。

首次启动只创建 agent 目录。升级保留已有历史，原静态示例继续标注 STATIC SAMPLE，其示例 follow-up 被隐藏。当前 CLI 没有本地 follow-up 生成源，因此 live 回复不生成建议 chips。

## 实现与验证状态

| Runtime | 实现 | 此环境的实测 |
| --- | --- | --- |
| Codex | app-server stdio JSON-RPC，initialize、account/read、thread/start/resume、turn/start、流事件与权限响应 | 本机真实两轮聊天通过；重开 SwiftData store 后使用同一 CLI thread id 继续，第二轮成功回忆首轮问候词 |
| Claude Code | stream-json stdin/stdout、resume、partial deltas、工具调用与 control_request 权限响应 | 已实现，真实探针在 60 秒后超时 |
| Pi / omp | JSON print mode、session-dir 创建及 session 文件继续、text/thinking/tool 事件 | 本机 PATH 与常见目录未发现可执行文件，未通过真实聊天验证 |
| agy | stream-json、conversation 继续、step_update 和 result，未知权限请求停止 | 已实现，真实探针以非成功结果退出 |

Codex 的 text/chat 与 session resume 已实测，其他适配器保留未验证标签。工具、thinking、权限等待和取消通过协议 fixture / 本地进程测试，尚未通过真实模型工具请求进行端到端 UI 验收。此次 Computer Use 未批准访问 Grollia，视觉检查未完成。Pi/agy 的原生工具权限行为依赖各自 CLI；Grollia 未增加自动批准参数。未知权限交互需要停止后使用 CLI 自身的交互客户端。该实现尚不能作为这些 CLI 的完整权限 UI。

Codex 新会话使用 read-only sandbox、untrusted approval policy 和 user reviewer，权限弹窗只发送用户显式选择的一次性 accept/decline。后续 turn 通过已保存的 CLI session id 恢复，仅发送新 prompt。恢复失败直接报错，避免悄悄创建新会话。

进程 transport 使用 POSIX spawn，沿用先前受限环境下的实现；尚未迁移到官方 Swift Subprocess 1.0.2。子进程原子创建专属 process group，stdin 写入在串行后台队列执行，stdout 按 NDJSON 分帧。取消只按持有的 process group id 发信号。leader 退出时，在回收 leader 前清理同组后代。运行中失败保留已收到的部分输出，应用重启会将残留 running 标记为 interrupted。CLI 自行脱离进程组的 daemon 不在当前清理覆盖范围内。

## 集成探针

以下命令会实际调用已登录的 CLI，可能消耗其正常额度。探针使用 app 的 SessionStore 和相同适配器，在 `.build/` 保存独立测试 SwiftData store，第一轮要求记住一个问候词，重开 store 后第二轮恢复 session。遇到权限请求会停止并报告，等待交互式 UI 处理。

```sh
swift run --package-path Packages/GrolliaCore GrolliaSmoke "$PWD"
# 可选第三个参数为 claude、pi 或 agy
```

## 布局

- `Grollia/` 为 SwiftUI app、侧栏、Markdown 回复、权限请求和 composer。
- `Packages/GrolliaCore/Sources/GrolliaCore/` 包含 SwiftData models、SessionStore、CodexAdapter、StreamAdapter、OwnedProcess 与 discovery。
- `Packages/GrolliaCore/Sources/GrolliaSmoke/` 为两轮真实会话探针。
- `Packages/GrolliaCore/Tests/GrolliaCoreTests/` 覆盖协议事件、resume、权限等待、磁盘重开、进程组取消、leader 退出清理和大输入背压。

本地数据位于 `~/Library/Application Support/Grollia/Grollia.store` 及 SQLite sidecar。Pi 会话在同一 App Support 目录的 PiSessions 下。CloudKit 关闭。SwiftData schema 增加的属性提供默认值或为 optional。已在原 milestone 1 存储的独立 SQLite snapshot 上验证升级，旧会话保留且新字段默认值有效。

Multica 源码仅用于理解协议和信息结构，SwiftUI 与 broker 独立实现。

## Codex milestone 验证

本轮正常 `xcodebuild` 和 `swift test` 经开发执行器的精确操作批准后运行成功。产品 runtime 始终使用 `approvalsReviewer: user`，开发执行器的自动 reviewer 不参与产品授权。

两轮 `GrolliaSmoke` 使用官方 `codex app-server --listen stdio://` 与 CLI 自有登录。第一轮回复 `HELLO-GROLLIA`，重开本地 store 后第二轮仅发送新问题，并回复同一问候词。两轮 CLI thread id 为 `01a1df8e-b5d9-7b21-a7c9-dd56320ceb15`。测试覆盖 resume 请求不携带完整历史、显式允许与拒绝权限、同组进程清理、无关进程存活、大输入可取消，以及重启保留 partial reply。
