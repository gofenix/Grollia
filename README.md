# Grollia

Grollia 是原生、local-first 的 macOS 助手聊天客户端。当前仅实现 milestone 1：可运行的单聊 UI 和本地会话存储。

## 环境与运行

- Apple Silicon Mac，macOS 27 Golden Gate 或以上
- Xcode 27.2，macOS 27.2 SDK，Swift 6 language mode
- 无第三方依赖，无服务端、daemon 或登录要求

在 Xcode 打开 `Grollia.xcodeproj`，选择 **Grollia / My Mac**，按 ⌘R。

```sh
xcodebuild -project Grollia.xcodeproj -scheme Grollia \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/xcode build
open .build/xcode/Build/Products/Debug/Grollia.app
swift test --package-path Packages/GrolliaCore
```

本地开发使用 ad hoc 签名，无需 Apple Developer Team。尚未提供分发、签名公证或发布包。

## 当前功能

- 侧栏显示会话标题、agent、最后消息预览及时间；右上方新建菜单可选 Codex、Claude Code、Pi / omp、agy **stub**。
- 文档式聊天，无消息气泡。助手回复支持轻量 Markdown：标题、列表、引用、代码块及行内格式，未实现完整 CommonMark。
- 静态示例工具轨迹默认折叠，显示步数和总时长，展开查看摘要、结果、耗时和 `call_id`。
- Follow-up 使用独立的 `{ label, prompt }`，点击会把完整 prompt 保存为用户消息。
- 输入框支持多行，点击发送或 ⌘Return；每个会话的草稿自动保存在本机。
- 首次启动预置一个演示会话。示例工具活动从未执行。实际发送只追加明确标注的本地占位回复。

**Runtimes 尚未接入。** 不启动任何 CLI 进程，不调用模型，不连接 Multica 或 dmyh。群聊、附件、云执行均未实现。

## 项目布局

```text
Grollia.xcodeproj/                  Xcode app target、共享 scheme、本地 SPM 引用
Grollia/
  GrolliaApp.swift                  启动、SwiftData 容器与存储失败提示
  WorkspaceView.swift              侧栏、选择与创建会话
  ConversationView.swift           消息、工具 disclosure、follow-up、composer
  MarkdownView.swift               原生轻量 Markdown 渲染
Packages/GrolliaCore/
  Package.swift                    Swift 6 本地 package
  Sources/GrolliaCore/
    Models.swift                   Agent、ChatThread、Message、Run、ToolStep 和事件词汇
    SessionStore.swift             Observation 会话逻辑、SwiftData 存储与首次 seed
  Tests/GrolliaCoreTests/           Swift Testing，含磁盘重开及关系级联测试
```

`ChatThread` 避免与 `Foundation.Thread` 同名；模型预留 direct/group 类型，当前仅创建与展示 direct。Message 通过 Run 持有 ToolStep；同一 Run 内一个 ToolStep 的 `callID` 对应工具调用及结果。消息使用 sequence 排序，不依赖 SwiftData relationship 数组顺序。

## 本地数据

存储在 `~/Library/Application Support/Grollia/Grollia.store`（以及 SQLite sidecar 文件）。SwiftData 仅本地使用，CloudKit 明确禁用。启动失败显示错误，不静默切换到临时内存数据库。不要把该目录提交到仓库；内容可能含私人对话。本 milestone 不提供删除会话或数据迁移 UI。

后续 Runtime Broker 可消费 `RuntimeEvent` 词汇（text / thinking / tool_use / tool_result / error / done / follow_ups）；当前仅定义 Swift 类型，没有适配器、流消费或进程管理。

Multica 的本地 chat 类型仅用于理解信息结构。Grollia 的 SwiftUI 组件、示例文案和存储实现独立编写，没有复制其 UI、资产或品牌。
