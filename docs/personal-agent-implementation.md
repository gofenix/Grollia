# Loki 个人 Agent 实施说明

[设计目标](personal-agent-plan.md)与[验收规范](personal-agent-acceptance.md)保留了完整路线。本文说明当前代码可以执行的操作，以及仍须验证的行为。

## 在对话中委托任务

在未归档的 Bot 私聊里单独发送一条纯文本指令。不要附带文件或引用消息。先用 `/loki status` 获取当前对话中可见的任务 UUID、版本和状态。下面的尖括号表示必填值，方括号表示可选值，发送时去掉括号。

| 命令 | 作用 |
| --- | --- |
| `/loki start <任务正文>` | 新建后台任务，也可用 `task` 代替 `start` |
| `/loki status [UUID]` | 查看全部任务或某一个任务，单独发送 `/loki` 也能列出任务 |
| `/loki steer <UUID> [版本] <补充指令>` | 追加一次改令 |
| `/loki revise <UUID> [版本] <完整新任务>` | 更新已保存的任务正文 |
| `/loki stop <UUID> [版本]` | 停止指定任务，`cancel` 与 `stop` 等价 |
| `/loki retry <UUID> [版本]` | 在状态允许时重试，冻结或隔离中的任务不能直接重试 |

例如，状态行中的 `rev=7` 对应命令里的整数 `7`。省略版本会使用处理命令时的当前版本。明确填写能防止晚到的停止命令覆盖新改令。改令正文以独立整数开头时请显式填写版本，避免首个整数被解析为版本。重试后重新查询任务 ID。

[命令解析](../Packages/LokiCore/Sources/LokiCore/DispatchMarker.swift)和[任务控制](../Packages/LokiCore/Sources/LokiCore/SessionStore+Routing.swift)在本地执行。启动任务会调用选定的执行器，可能使用模型额度。自然语言自动派工还需要 CLI 版本、禁用工具能力和运行时证据。没有合格路由时仍可显式委托。前台切换 Harness 时，已启动的执行保留原配置。默认权限及 Agent 原始输出沿用既有行为。

## 在 Bot 设置里管理长期工作

打开「订阅与资料库」，在对应标签页点「添加」。[界面实现](../Loki/PersonalAgentSettings.swift)通过 [SessionStore 命令](../Packages/LokiCore/Sources/LokiCore/SessionStore+PersonalAgentSettings.swift)更新本地记录。

- **订阅**支持本机 Git 仓库绝对路径和 GitHub 发布页的 `owner/repo`。首次成功读取建立基线。观察模式仅记录候选，自动模式允许自动订阅，关闭自动策略不取消明确创建的订阅。取消本次检查保留订阅，停用则阻止后续检查并撤销未发出的相关操作。静默时可查看待发结果并标为已读。每日预算按应用内计数，不能用来控制模型供应商账单。
- **记忆**可按 Bot、当前项目或用户范围写入、确认、纠正、遗忘。已确认事实按范围和相关性注入，已知会话按版本增量更新。遗忘会记录删除标记，清理索引并停用受影响的原生会话。历史原文、外部服务留存和旧备份不保证物理删除。恢复旧库前须保留并重放后来的删除标记，无法验证完整性时停用对应范围。
- **技能**先提出候选并确认版本，再从同一 Bot 确认之后完成的运行中选择符合步骤的验证记录。启用、停用和回滚分开操作。验证检查运行状态、步骤文本和证据，拒绝旧记录重放。它不会自动执行任意验证脚本，也无法证明自然语言结论正确。

## 为单个来源变更授权发布

在订阅下展开「按变更发布 PR」，刷新并选定变更。填写本地 GitHub 仓库、目标分支、基线 SHA、允许的相对路径、可信测试和计划时间。测试命令使用 JSON 参数数组，例如 `["/usr/bin/grep","-q","restored","Sources/Adapter.swift"]`。测试进程受沙箱限制，需要联网、执行其他程序或写入仓库的命令可能失败。

本机 Git 来源可点「从来源提交生成补丁」，从已记录的单父提交提取白名单内的普通 UTF-8 文本变更。目标 HEAD 必须与指定基线一致，目标旧文件须与来源父提交匹配。生成结果填入编辑框，仍需检查、测试和授权。GitHub 发布来源仅支持手工提供结构化补丁。当前没有根据发布说明自动推断并编写适配代码的功能。

下面是格式示例，须替换为页面显示的订阅 UUID、实际变更 ID、文件完整内容和来源证据。不要把不可信来源正文当成发布授权。

```json
{
  "schema": "loki.managed-publication.diff.v1",
  "schemaVersion": 1,
  "sourceID": "00000000-0000-0000-0000-000000000001",
  "changeID": "T2",
  "title": "恢复会话",
  "summary": "更新适配器",
  "files": [{"path":"Sources/Adapter.swift","action":"modify","contents":"// restored\n"}],
  "evidence": [{"kind":"commit","locator":"T2","detail":"上游差异"}]
}
```

「仅生成草案并运行指定测试」会在独立 worktree 生成并验证补丁。文件动作支持 `add`、`modify`、`delete`。确认目标仓库、时间和补丁摘要后，点击「授权按时推送此补丁并创建 PR」才允许到期执行真实写入。推送和建 PR 分别记录意图与回执。发布需要本机 Git、已授权的 gh 和匹配的 GitHub 拉取与推送目标。撤销后续发布无法撤回已发出的请求。实现见[发布调度](../Packages/LokiCore/Sources/LokiCore/SessionStore+Publication.swift)与[发布引擎](../Packages/LokiCore/Sources/LokiCore/ManagedPublicationEngine.swift)。

## 退出、交还与故障恢复

关闭最后一个窗口仍保留应用进程。要在真正退出后继续检查，在「设置 → 通用」打开「退出 Loki 后继续检查订阅」，再正常退出。应用停止当前执行、保存并释放库锁，交给随包分发的 LokiHost。后台进程须先取得独占锁才能打开库。重新启动应用时，[启动逻辑](../Loki/HostAppBootstrap.swift)识别配套的持锁进程，请求其停止，再尝试取得锁。锁未释放时不应再启动第二个写入者。此交接不保证运行中的 CLI 进程连续存活。

Mac 退出登录、休眠、断网或异常终止时不保证继续执行。唤醒或重开后按已确认游标补查。前台仍使用进程内 SessionStore，尚未完成所有界面通过 XPC 和独立 ModelActor 访问数据库的迁移。

需要随登录启动时，再单独打开「登录 Mac 时启动后台检查」。如显示等待批准，前往 macOS「系统设置 → 通用 → 登录项与扩展」查看。登录项真实注册、系统批准和重新登录后的行为尚未验收。

| 故障 | 恢复方式 |
| --- | --- |
| 改令回执超时、旧进程退出不明 | 作废旧执行权，隔离冲突资源。可能发生外部写入时冻结，核实后再继续 |
| GitHub 返回 401 或 403 | 保持游标，暂停探针。恢复访问后点「授权后重试」。该按钮不登录 GitHub，也不录入令牌 |
| 来源返回 429 | 遵守重试间隔，保留原游标 |
| 系统通知结果不明 | 对照稳定标识检查待发和已送达记录，无法确认时不重发 |
| PR 已创建但回执未落盘 | 先查远端分支、提交和 PR。已确认的结果补记回执，证据不足时冻结，禁止盲目重提 |

回退时先撤销计划发布、停用订阅与技能，关闭退出后继续检查的开关，并核对在途任务和外部结果。确认应用与 Host 均已停写后再备份数据库、WAL、SHM、附件和发布记录。降级只使用旧版兼容的备份副本，禁止旧版本直接打开升级后的库。重新启用前核对备份之后的外部写入和遗忘记录。

## 本地验证

在仓库根目录执行以下命令。

```sh
xcodebuild -project Loki.xcodeproj -scheme Loki -configuration Debug build
swift test --package-path Packages/LokiCore
swift test --package-path Packages/LokiCore --filter PersonalAgentJourney
```

[七日拨钟测试](../Packages/LokiCore/Tests/LokiCoreTests/PersonalAgentJourneyTests.swift)使用合成来源、模拟执行器、临时 Git 仓库和本地发布替身。它覆盖改令、限流、回执落盘前中断、重新开库、取消和遗忘，断言四条订阅通知、一次推送和一个模拟 PR。它没有调用真实模型、向 GitHub 写入或让机器真实断电。连续七个自然日的真实模型验收、真实系统通知及线上发布核验仍须按验收规范另行记录。
