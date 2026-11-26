# Direct/group runtime hardening acceptance

> 本文记录 Iori 更名前的验收。命令与日志中的 Grollia 名称保留原样。

## Native macOS UI verification

1. For an in-place upgrade, identify the original app bundle and store before restarting. Check that the previous process has exited, then compare the relaunched PID's mapped executable and Debug dylib with the candidate. `lsof -a -p <pid> -d txt -Fn` reports the mapped paths and can expose a process still using a moved backup bundle. Use one app instance for the original-store check. Compare the original conversation and message IDs by read-only store queries when verifying a migration.
2. Use Claude Code and synthetic inputs for live task checks. In one conversation, start two background tasks, send a short unrelated question, and confirm that both Workers remain active while the Router answers. Request a change to one task and check that its replacement waits for confirmation when required. Click the task controls and check both the visible state and the stored outcome. After stopping or discarding an empty attempt, check that the sidebar still reflects the existing conversation.
3. For transcript changes, check both opening time and scrolling in the same long conversation on the final build. Start at the newest message, scroll into a long Markdown reply, then return to the newest message. Check the rendered body and position after each step. Keep exclusive control of the window during the measurement so a conversation switch cannot invalidate the result.
4. Report the build, visible UI behavior, and persisted state as separate results. Record each observed failure with its trigger and expected behavior, and mark blocked checks as pending.

## Initial acceptance report

2026-11-16. This report records automated evidence and limited live evidence. GUI access retains its prior refusal and was not retried.

## Fixed behavior

- Sanitized error details now live in a separate optional Run field. Error handling and restart recovery preserve long partial reply text; the prior shared trace-length limit no longer truncates it.
- Interrupted, failed and cancelled direct sessions invalidate their ambiguous CLI continuation. Partial output stays in the transcript. The next fresh CLI session receives labeled conversation context. Successful resumed sessions still receive only the new prompt.
- Per-member completion advances its cursor in the terminal event's save, before the scheduler wakes. Restart recovery invalidates legacy ambiguous sessions individually. It preserves completed sessions and other members.
- Persisted SHA-256 context keys cover identity, instructions, domain, runtime, model/effort, effective workdir and executable override. Changed settings cause a fresh session and context rebuild. Existing data with no key establishes a baseline on its next turn. Agent default workdir applies to new rooms/threads; existing rooms keep their explicit effective directory.
- Queued members capture configuration keys at user-send time. An edit before launch stops the queue with an explanation. Edits during an active run apply to its next turn. Cancellation stops the active owned process group and queued replies.
- Late terminal/text/session callbacks cannot modify a cancelled or completed run. Literal duplicate suppression applies to completed replies within the current user turn, permitting an explicit later request to repeat information.
- Default room scheduling selects one lexical candidate. Multiple exact mentions may select two. Domain filtering and literal suppression have the limitations documented in README. Semantic relevance/silence still depends on local agent instructions.
- Codex accepts permission responses only for pending matching requests and its supported methods. Unknown requests wait for a user decision, then stop without approval. Permission arrival cancels startup timeout while the user decides.
- Claude uses installed public `--input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-mode bypassPermissions`: the CLI's own no-approval mode, so a tool never waits on Grollia. The earlier `--permission-prompts host --permission-prompt-tool stdio --permission-mode manual` combination was removed with it, because keeping the routing flags would leave a prompt path in argv that the run never uses. Startup with no recognized output stops after 60 seconds; recognized progress cancels this startup deadline. A CLI that still sends `can_use_tool` reaches the permission panel and is answered explicitly.
- Stream errors and Pi aborted/error turn endings surface failure. Successful Pi exit cancels the watchdog. Stale stream permission responses are ignored.

## Evidence mapping

| Requirement | Evidence | Status |
| --- | --- | --- |
| Normal macOS arm64 app build | `xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build` | Passed |
| Automated regressions | `swift test --package-path Packages/GrolliaCore` | 24 tests passed |
| Interrupted direct continuation / late callbacks | `directCancellationRebuildsContextAndRejectsLateEvents` | Fixture tested |
| Identity/workdir changes, per-member isolation | `roomConfigurationChangesResetOnlyThatMember` | Fixture tested |
| One default responder and queued edits | `defaultRoomUsesOneResponderAndQueuedEditsStop` | Fixture tested |
| Legacy cancellation recovery | `legacyCancelledMemberIsInvalidatedWithoutClearingOtherMembers`, restart persistence tests | Tested |
| Explicit permissions / unknown requests | `codexHandshakeWaitsForUserAndResumes`, `unsupportedCodexRequestWaitsThenStopsWithoutApproval` | Protocol fixture tested |
| Hanging stream cleanup, runtime failures | `hungStreamRuntimeTerminatesWithoutClaimingSuccess`, `streamErrorsAndPiAbortsAreNotSuccess` | Fixture tested |
| Search/archive/reopen, redaction, scoped cancellation | Existing RoomTests / SessionTests | Passed |
| Prior group store migration | Read-only SQLite backup of prior synthetic group store into `.build/hardening-migration.store`, then `GrolliaSmoke "$PWD" group-receipt "$PWD/.build/hardening-migration.store"` | Passed offline, IDs and messages retained |
| Claude actual SessionStore continuity | `Packages/GrolliaCore/.build/debug/GrolliaSmoke "$PWD" claude` | Passed, one probe / two turns |
| Codex direct/group live checks | Prior commits `89f71cf` / `22b43cd` | Historical evidence, no repeated Codex calls this stage |
| Visual, live model-triggered tools/permissions | Existing GUI refusal | Pending human app approval |

Claude live receipt used the same adapter as the product, existing CLI-owned login and a separate SwiftData store. First reply and resumed reply were `HELLO-GROLLIA`, with session ID `9984775d-de68-4f40-a40b-540974e15010` across store reopen. This verifies text/continuation only. Custom model/effort, cancellation during a real provider turn, tools, and user permission UI remain fixture-only or unverified.

## Adapter and transport decisions

- Codex keeps its official `codex app-server --listen stdio://` connection and starts each thread with `approvalPolicy: never` plus `sandbox: danger-full-access`, matching how its owner already runs the CLI. No approvalsReviewer route and no developer automatic reviewer are used by the product.
- agy public help documents print JSON and conversation continuation, but does not establish the print transport's permission-response contract. No agy live probe was attempted this stage. Its adapter remains unverified.
- Neither pi nor omp was present on PATH. No installation or system changes were performed. The adapter remains unavailable here.
- Swift Subprocess 1.0.2 source is available under the ignored `.build/subprocess-reference`. Process-group teardown alone does not establish equivalence to the existing duplex writer/backpressure and `waitid(WNOWAIT)` leader-exit lifecycle. This stage retains the tested POSIX transport. Daemons that deliberately leave the owned process group remain outside cleanup coverage.
- No GUI, screenshot, or UI-script retry was made. The prior tool denial provided no formal app-approval procedure. An authorized human must complete app-level approval before visual/tool-permission UI acceptance can proceed.

The prior real group receipt is historical evidence for the previous default-two scheduling policy. Current default-one behavior is covered by regression fixtures, and is not claimed as a fresh live group validation.

## Current default-one live acceptance (2026-11-16)

This section supersedes the earlier fixture-only status for current group scheduling. A single probe used four Codex model turns through the actual SessionStore, RoomPolicy, group task and CodexAdapter. It used a new synthetic store, `.build/current-group-5A82C4DE-B104-46CE-B6AE-5CE9E0B0DA7C.store`. No Claude, agy or Pi calls occurred this stage.

Command executed once, exit 0:

```sh
Packages/GrolliaCore/.build/debug/GrolliaSmoke "$PWD" group \
  > .build/current-default-group-live.log 2>&1
```

| Live call | User action | Observed result | Proves |
| --- | --- | --- | --- |
| 1 | No mention, amber-domain prompt | Only Atlas ran, returned `AMBER_READY` | Current default launches exactly one relevant lexical candidate |
| 2 | Exact UUID mentions of Atlas and Birch | Atlas returned `QUARTZ` on its existing CLI thread | Exact first target and member continuation |
| 3 | Same multi-mention round, after Atlas completed | Birch completed with a hidden empty rendered reply | Second target ran serially on a distinct thread; local silence marker was withheld from rendered text |
| 4 | Reopen store, no mention, violet-domain recall question | Only Birch ran, returned `QUARTZ` on its original thread | Persisted member-specific continuation and current default targeting after reopen |

Atlas thread `01a1e201-bb46-7db2-8cdc-dd6c585ff5f8`; Birch thread `01a1e202-6b31-7173-8370-029861e636c5`. Both were retained across the store reopen. Call 4's incremental room input contained the new recall question, rather than the prior acknowledgment. The probe checks run counts, sender sequence `[Atlas, Atlas, Birch, Birch]`, separate stable IDs, completed states and non-overlapping recorded run timestamps. Exit 0 and the receipt were inspected.

The hidden Birch response is evidence of one local semantic silence decision. This live probe did not exercise literal duplicate suppression because Birch chose silence. Literal duplicates remain fixture tested. Lexical routing does not establish semantic relevance for arbitrary language, and one successful silence case does not establish general semantic deduplication. No permission request or real tool call occurred in this probe.

### Permission identity defects fixed in this stage

Previously numeric ID `7` and string ID `"7"` both became the UI identity `"7"`. Matching by that string and method could route an old approval to a reused callback. Requests now retain a typed `PermissionWireID` and a fresh UUID for every occurrence. Both adapters match the occurrence, wire type/value and method. The response serializes the original wire type. Stream input payloads are indexed by occurrence UUID.

Duplicate pending wire IDs and invalid boolean Codex IDs stop the run without approval. A reused ID after resolution is a new occurrence. Repeated clicks, forged requests and stale objects cannot approve it.

Final normal commands passed, with 27 tests:

```sh
xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build
swift test --package-path Packages/GrolliaCore
```

`permissionWireTypesReuseAndDuplicateResponsesAreIsolated` uses a real local protocol fixture with numeric/string collisions, a reused numeric ID, explicit refusal, explicit acceptance and duplicate/stale responses. Refusal leaves the run alive until the fixture completes. `ambiguousOrBooleanPermissionIDsStopWithoutApproval` checks invalid input. `cancellationStopsOwnedBackgroundWrites` checks that same-group background file writes stop after cancellation and leader cleanup. These are fixture/process evidence, not UI or model-triggered tool/permission evidence.

Earlier interrupted-context, atomic cursor completion, settings-change isolation, queued cancellation and persistence regressions also pass. Current group live evidence does not extend to cancelling a live provider turn. Visual inspection and model-triggered permission/tool UI remain pending under the existing app-access refusal. Claude text/resume evidence remains historical from `acbe95c`. agy interoperability and Pi availability remain incomplete.

## Editable room membership milestone (2026-11-16)

### Gap selected against the current PRD

Existing rooms had no membership editor: identities were fixed at creation despite persisted per-member sessions. This stage completes an existing-room membership workflow rather than adding runtimes or repeating model probes. Native Markdown is still lightweight; tool failure presentation, capability discovery, first-party transport and human GUI acceptance remain separate gaps.

### Product behavior

- Group header offers **Manage members**. The sheet drafts additions, removals and order changes locally; Cancel does not write the roster. It lists identity names, runtime and domains, and links the user to Manage agents when no more Codex identities exist.
- Save requires at least two distinct Codex identities. Removed/missing/unsupported identities can be removed. Group member buttons scroll horizontally; the sidebar shows the current member names. Empty group/composer text describes the room flow.
- Member order sets deterministic default-one priority and the order for exact multi-mentions. Existing lexical routing and two-target bound are unchanged.
- Retained RoomMember objects keep membership UUID, CLI session, configuration fingerprint and cursor. New members receive the existing **visible** room history, as disclosed before saving. Removed members' past messages/runs retain their sender attribution; only their local room continuation is deleted. Rejoining creates a new membership/session, without deleting any CLI-owned remote history. Other rooms and direct sessions are unaffected. Room workdir, draft and messages are preserved.
- Every group turn includes current roster metadata ahead of its incremental context, so a retained CLI session sees who has joined/left. This metadata does not replay old message history or trigger new replies. Config fingerprint changes still follow the existing per-member reset policy.
- Both UI and SessionStore reject archived/busy rooms, including queued turns before process startup. The sheet captures original membership UUIDs in State; a stale editor cannot overwrite a newer roster. Save failures stay visible in the sheet. Reorder/add/remove cause no CLI calls by themselves.
- No schema change, new dependency, runtime permission behavior change, provider call, GUI access or screenshot was introduced.

### Evidence and limits

| Acceptance | Current evidence | Scope |
| --- | --- | --- |
| Add/remove/reorder; retained continuation | `editingRosterPreservesContinuationAndRejoinStartsFreshAcrossReopen` | Actual SessionStore and SwiftData, fixture runtime |
| Retained resumed input excludes initial history; newcomer receives it | Same integration test captures exact adapter inputs/resume IDs | Fixture, no provider calls |
| Reopen member order, session IDs/cursors, anchor/workdir/history; no orphan memberships | Same test closes original container helper, opens disk store, queries models | Disk persistence tested |
| Rejoin fresh membership and context, removed @ no longer routable; other room unchanged | Same test, then actual SessionStore send through fixture | Tested |
| Invalid count/duplicates/runtime, direct room, archived, queued/active and stale save | `rosterEditsRejectInvalidStaleArchivedAndBusyChanges` | Tested, no invalid mutation |
| Full native arm64 build | Normal xcodebuild below | Passed, exit 0 |
| All Swift tests | Normal swift test below | 29 tests / 2 suites passed, exit 0 |
| Native sheet layout, keyboard/VoiceOver interaction | No GUI attempted under binding refusal | Pending human app approval |
| Live Codex after roster editing | No new model calls this stage | Not verified; prior text/group continuity receipts above are historical evidence |

Final commands and ignored logs:

```sh
xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build \
  > .build/membership-xcode.log 2>&1
swift test --package-path Packages/GrolliaCore > .build/membership-tests.log 2>&1
```

This is a local development build and source sync, not a signed/notarized release. Existing data needs no migration. GUI and real model-triggered tool/permission acceptance remain pending; agy is unverified, Pi/omp unavailable and the POSIX transport deviation remains open under its migration plan. Next substantial chat usability gap: preserve explicit tool outcome/failure information through adapters/models into the chronological trace instead of treating any returned result as a success.

## Explicit tool outcomes (2026-11-16)

Tool traces now persist and render Running, Success, Failure, Cancelled and Unknown independently of run status. A recoverable tool failure can appear in a completed assistant reply. Trace disclosure stays closed initially, includes count/run duration and failure count, and expands in first-observed event order with command/file summaries, outcome, sanitized result and duration provenance. Results have an eight-line preview and an expandable bounded full result. A returned result or completed run alone never means tool success.

Protocol sources consulted:

- Installed Codex public generated schema, `.build/codex-schema/v2/ThreadItemsListResponse.json`: `CommandExecutionStatus` / `PatchApplyStatus` (`inProgress`, `completed`, `failed`, `declined`), `McpToolCallStatus`, command `exitCode/aggregatedOutput/durationMs`, file `changes[].path`, MCP `error.message/result/durationMs`. Known completed statuses map to success; nonzero command exit or MCP error overrides it with failure. Declined maps to cancelled, never success. Unknown item/status stays unknown. No new CLI flags or permission behavior.
- Claude stream-json user message `content[]` tool-result blocks pair `tool_use_id` with assistant tool-use `id`. Explicit `is_error: true/false` maps to failure/success. Missing flag remains unknown. Public block contract: https://platform.claude.com/docs/en/agents-and-tools/tool-use/handle-tool-calls . Pi/agy still emit unknown outcomes; no interoperability claim was added.

Persistence adds optional outcome/finish/provenance fields and a defaulted observed-start flag. Legacy steps remain unknown even with a stored result; no historical success is invented. Runtime `durationMs` is preferred; otherwise a paired locally observed interval is labeled Observed. Orphan results have unavailable duration; restart interruption does not count app downtime. Start/result pairing is run-local. First terminal result wins against duplicates; a late start enriches an orphan's command/name without reopening it. Empty call IDs are ignored. Terminal run callbacks remain guarded. On stop, pending tools become cancelled; on error/end/restart without a result they become unknown. Explicit completed tool outcomes survive those run transitions. Sanitization/8192-character bounds apply to names, summaries and results before persistence.

Evidence:

- `publicProtocolOutcomesAreExplicit`: public-format command/file/MCP and Claude fixtures; contradictory exit/status, unsupported status/item, missing Claude outcome, duration conversion.
- `pairedOutcomesPersistAndToolFailureCanRecover`: actual SessionStore + disk store reopen for both direct/group; first-observed ordering, duplicate start/result, result-before-start enrichment, recoverable failure, late post-completion event, incomplete and legacy outcomes, runtime duration and synthetic redaction.
- `stopErrorAndRestartNeverInventSuccess`: pending tools on cancellation, failed run and startup recovery; late callbacks cannot overwrite outcomes.
- All 32 Swift tests / 3 suites passed. Full normal arm64 app build passed. Logs: `.build/tool-outcomes-tests.log`, `.build/tool-outcomes-xcode.log`.
- Additive migration was checked offline on a fresh SQLite backup of the historical synthetic group store, `.build/tool-outcomes-legacy.store`, using `GrolliaSmoke "$PWD" group-receipt "$PWD/.build/tool-outcomes-legacy.store"`; exit 0, receipt inspected in `.build/tool-outcomes-migration.log`. Original store unchanged. This checks old message/member/session preservation, while legacy tool semantics are tested synthetically.

Final commands:

```sh
swift test --package-path Packages/GrolliaCore > .build/tool-outcomes-tests.log 2>&1
xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build \
  > .build/tool-outcomes-xcode.log 2>&1
```

Zero provider/model calls this stage. Tool outcome UI is NOT real-model or visually verified; GUI refusal remains binding and was not retried. Real permission UI, agy/Pi and first-party Subprocess remain incomplete. Next PRD usability gap: richer structured Markdown/code blocks (language/copy/table/list handling); existing renderer is intentionally lightweight. No PRD page was changed.

## Native structured replies (2026-11-16)

The previous line-by-line renderer discarded fence language, lacked code copying/tables and flattened list nesting. It is replaced by an own Foundation parser in GrolliaCore plus native SwiftUI presentation. No dependency, web view, remote content loader, editor or schema change was added.

- Backtick and tilde fences carry a language label (first info-string token), exact code payload and closed/unclosed state. Copy writes only that payload through NSPasteboard's string API and reports the write result. It preserves tabs, blank lines, trailing newline, CRLF and special characters; no surrounding UI, fence or language token is copied. Language-less blocks are labeled Code; unterminated streamed fences remain visibly unclosed. Code lines scroll horizontally without wrapping/truncation.
- Pipe tables require a matching header/delimiter row and at least three hyphens per separator. Colon markers control left/center/right alignment. Fixed 190-point text columns wrap vertically, with whole-table horizontal scrolling. Escaped pipes and pipes in matched inline backtick spans do not split columns. Header-only/empty-cell tables are supported; ragged or malformed rows remain visible text, never silently discarded.
- Ordered/unordered/mixed list items retain source markers and indentation; indented text continues the previous item. Native rows wrap, with indentation visually capped at 24 source columns to keep deep content readable. Headings 1–6, grouped paragraphs and blockquotes are supported; inline emphasis/code/link interpretation uses Foundation AttributedString.
- Raw HTML-looking content falls back to verbatim text, including tags/attributes. There is no HTML interpretation or execution. Inline links are filtered to http/https/mailto and the SwiftUI OpenURL handler enforces the same policy. File/data/javascript/custom/relative URLs are not actionable. Unsupported Markdown remains a limited text-based fallback; this is not full CommonMark/GFM (no task checkbox interaction, nested block AST, syntax highlighting or remote images).
- Raw Message.text remains the persistence source; no schema migration. Direct/group messages share MarkdownView. Runtime continuation, permissions, tools, membership and genuine-source-only follow-ups are unchanged.

### Current evidence

`ReplyMarkdownTests` exercises unterminated/language-less/mixed-width backtick and tilde fences, exact CRLF/tab/blank-line copy payload, very long Unicode/special-character code, mixed nested lists and continuations, paragraph boundaries, valid/empty/malformed/ragged tables, escaped/inline-code pipes, HTML literal fallback, blocked URL schemes and inline code intent. Its integration test streams text through the actual SessionStore, closes the disk-container helper, reopens SwiftData and checks both raw Markdown and the exact code payload used by Copy. No provider or clipboard action occurs in tests.

Final normal commands, exit 0:

```sh
swift test --package-path Packages/GrolliaCore > .build/markdown-tests.log 2>&1
xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build \
  > .build/markdown-xcode.log 2>&1
```

38 tests / 4 suites passed; full native arm64 app build succeeded. Copy payload fidelity is tested and the button implementation is compiled; actual user-click clipboard behavior, visual wrapping, accessibility and layout are **not GUI verified** under the binding Grollia app refusal. No GUI action, screenshot, model call, external dependency or PRD edit occurred. Prior Codex/Claude and current-group live receipts remain historical; no new runtime verification is claimed.

Next substantial PRD gap: runtime capability/availability presentation and validated model/thinking choices. Current Codex fields accept raw IDs with runtime validation, rather than a capability-backed selection UI. Real tool/permission UI, agy/Pi availability/interoperability and first-party transport deviation also remain open.

## Runtime availability and catalog-backed settings (2026-11-16)

### Delivered behavior

Manage agents and direct Thread settings now share a native runtime inspector. Refresh resolves the executable (explicit absolute override, absolute PATH directories, GUI-friendly macOS/common user locations), shows its exact path, and separates executable availability from historical chat verification and current login status. Invalid overrides do not silently fall back; executable directories and relative PATH entries are rejected. Thread checks honor its workdir/executable override; agent checks use its default workdir/automatic discovery. Group identities use Manage agents; group settings do not pretend the room anchor's catalog represents every member.

Codex metadata uses the same OwnedProcess lifecycle and official `codex app-server --listen stdio://`: initialize → initialized → account/read(refreshToken:false) → paginated model/list(includeHidden:false,limit:100). It starts no thread/turn and never answers server permission requests. It stops after 20 seconds, five pages, repeated cursors, oversized frames or protocol failure. Cancel and view dismissal stop only its owned process group. Configuration changes invalidate the visible catalog. Account payloads and raw provider diagnostics are not retained/logged; UI keeps only a generic login classification. No auth files or global settings are read or changed by Grollia.

Model choices are the catalog `data[].model` IDs/displayName, excluding hidden/duplicate/invalid rows. Thinking choices come only from that model's `supportedReasoningEfforts[].reasoningEffort`. Runtime default sends no override. Selecting a different model clears a non-advertised effort. Existing persisted custom values are retained, explicitly marked unverified/not in catalog, and can be reset; there is no new arbitrary-ID input. Selection is stored in existing Agent fields and passes through existing turn/start.model/effort; existing fingerprint-based continuation reset remains effective. Picker choices are advertised, not live model/effort verified.

### Public surfaces consulted and actual choices

- Installed `/opt/homebrew/bin/codex --version`: **0.169.0**. Existing CLI-generated `.build/codex-schema/v2/ModelListParams.json` and `ModelListResponse.json`, including cursor/nextCursor, model/displayName/hidden and supportedReasoningEfforts. Existing public initialize/account/read/turn-start schema and product handshake are reused.
- Installed Claude `--help` documents --model and --effort (low/medium/high/xhigh/max). The current adapter does not wire those controls, so it offers **no model/effort selections** and explains that the CLI decides. Executable found does not claim login verified; historical text/resume evidence remains separate.
- Installed agy `--help` documents --model and --effort (low/medium/high/xhigh/max). It offers **no selections** while its adapter/permission interoperability remains unverified. No agy chat or models command was executed. Its help initially wrote to stderr; that public output was inspected, not a config file.
- Pi/omp were absent from PATH and remain unavailable here; **no options**, installation or model list was invented.

A single explicit real metadata probe ran through RuntimeInspector/CodexCatalogProbe, using CLI-owned login, and exited 0:

```sh
Packages/GrolliaCore/.build/debug/GrolliaSmoke "$PWD" catalog \
  > .build/capabilities-live-catalog.log 2>&1
```

The CLI reported signed in and advertised these exact choices (no hardcoded product list):

| Model IDs returned | Efforts returned |
| --- | --- |
| gpt-6.1-sol, gpt-6-astra, gpt-6.1-terra, gpt-6-sol, gpt-5.6-sol, gpt-5.6-terra | low, medium, high, xhigh, max, ultra |
| gpt-6-luna, gpt-5.6-luna | low, medium, high, xhigh, max |

Both pickers also offer Runtime default. Other configured CLI/provider catalogs may differ. This was **one metadata probe, zero model turns**, not verification of every listed choice. No account identifiers, credentials or raw account response appear in the receipt.

### Automated evidence and remaining boundaries

CapabilityTests cover discovery precedence and missing/invalid/directory paths; missing runtimes offer no options; hidden/invalid/duplicate catalog rows; model-specific efforts; persisted selection through SwiftData reopen and existing turn request fields; a real local stdio fixture with pagination, exact metadata-only requests and stop-without-response on permission; cancellation/reset rejects late results. Existing chat/group/member/tool/Markdown/permission/cancellation regressions remain green.

Final normal commands passed (43 tests / 5 suites; full arm64 build, exit 0):

```sh
swift test --package-path Packages/GrolliaCore > .build/capabilities-tests.log 2>&1
xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build \
  > .build/capabilities-xcode.log 2>&1
```

No new dependency/schema fields. GUI/visual settings interaction and a real selected-model/effort chat remain unverified. No GUI action or approval research occurred. Claude/agy/Pi received no model probes this stage. Real tool/permission UI and first-party Subprocess deviation remain open. Next product integration gap is exposing Claude's documented model/effort controls with capability validation; availability is shown honestly but those overrides are deliberately not yet wired in its adapter.

## Claude public model/effort controls (2026-11-16)

### Implemented

Manage agents and single-chat Thread settings now expose Claude model/effort selections obtained by running the selected installed binary's public `--help`. No catalog, account/config file, private endpoint or provider routing is used. Login remains CLI-owned and is explicitly **not checked** by help discovery. Missing/failed/empty help exposes only Runtime default; saved values outside the advertised choices are shown as unavailable and must be reset or replaced. Arbitrary new full model IDs are not offered even though help mentions them, because it does not enumerate them.

Actual public surface inspected: `/Users/fenix/.local/bin/claude --help`, saved in ignored `.build/claude-controls-help.txt`:

- `--model <model>` advertises example aliases **fable, opus, sonnet**. These exact aliases plus **Runtime default** are offered; they are not an account entitlement list.
- `--effort <level>` advertises **low, medium, high, xhigh, max**. These exact levels plus **Runtime default** are offered. Help does not establish a per-model support matrix, so combinations remain explicitly unverified except the single live case below.
- The invocation at this stage was `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-prompts host --permission-prompt-tool stdio --permission-mode manual`, optional `--resume`, with optional `--model` and `--effort` passed as distinct argv entries. Runtime default omits its flag. This stage added no bypass/auto-approval flag; the later YOLO decision (see the 2026-11-17 section) replaced this combination with `--permission-mode bypassPermissions`.

SessionStore now passes the existing Agent.model/effort fields to the Claude StreamAdapter. Before launching a turn with nonempty overrides, the adapter rechecks the same binary's bounded public help and rejects non-advertised values. This also protects saved legacy values or a thread executable override that differs from the settings discovery path. Help probing has a ten-second/1-MiB bound and owns its process group. Cancellation during help validation cannot launch a later background chat. Default/no-override turns retain their prior path. Existing context fingerprints already include both fields: changed settings rebuild an ambiguous continuation using labeled local context; unchanged successful resume sends only new input. No schema change or new dependency.

### Evidence

- `onlyPublicHelpOptionsAndDefaultsAreOffered`: exact aliases/levels, missing/no-enumeration help, default omission, selected argv and preserved resume/manual-host permission flags.
- `actualSessionStoreFlagsResumeReopenAndSettingsChanges`: actual SessionStore + local executable protocol fixture, captures real process argv, persists fields and session, reopens SwiftData, confirms new-input-only resume, then changes effort and verifies fresh session/context rebuilding. Invalid selections do not pass capability validation.
- `cancellingDuringHelpCannotLaunchBackgroundTurn`: local delayed-help process, cancel while help is active, no session/event/turn launch afterward. Existing permission identity/explicit acceptance/refusal and cancellation tests remain green.

A single real harmless selected turn ran through the same SessionStore/StreamAdapter with existing CLI login:

```sh
Packages/GrolliaCore/.build/debug/GrolliaSmoke "$PWD" claude-controls \
  > .build/claude-controls-live.log 2>&1
```

Exit 0. Help confirmed `sonnet` and `low`; the actual argv used `--model sonnet --effort low`. Reply contained `HELLO-GROLLIA`. Session **865eaa66-620e-42bc-a071-247186b44348** and both selections remained after closing the helper container and reopening `.build/claude-controls-CAE8800A-B21A-4558-8E79-CB725782CE15.store`. Exactly **one model turn** occurred; no second live resume call, no tools and no permission request. Any request would stop the probe without approval. Other aliases/efforts are help-advertised and fixture wired, not live verified. CLI acceptance does not independently prove provider-internal effort behavior or resolved alias identity.

Final normal verification (exit 0, **46 tests / 6 suites**, full arm64 app build):

```sh
swift test --package-path Packages/GrolliaCore > .build/claude-controls-tests.log 2>&1
xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build \
  > .build/claude-controls-xcode.log 2>&1
```

GUI/visual selection and real tool/permission UI remain unverified; no GUI access or approval research occurred. Codex behavior/catalog, Markdown, tools, group members and scheduling retain regression coverage. No agy/Pi probe, installation, global/provider/proxy change or PRD edit. First-party Subprocess deviation remains open. Next concrete PRD gap: Claude identity instructions are persisted but not yet forwarded by the stream adapter; Codex instructions already are. That forwarding needs its own supported-flag and behavior acceptance.

## Claude saved-instruction forwarding (2026-11-16)

### Fix and public contract

Agent.instructions previously persisted without reaching the Claude process. SessionStore now copies the exact saved value into StreamAdapter, which passes one separate `--append-system-prompt` argv value for nonblank instructions. The installed `/Users/fenix/.local/bin/claude --help` explicitly describes this flag as appending to the default system prompt (ignored evidence `.build/claude-instructions-help.txt`). We append rather than replace Claude's built-in system prompt. No ACP, private endpoint, shell interpolation, synthetic persona or provider/config change is involved.

Empty/whitespace-only instructions omit the flag. Nonempty values retain exact whitespace, quotes, shell-looking syntax and Unicode. NUL is rejected before process launch with a generic error that does not echo the instruction. Grollia does not log argv/instruction payloads; instructions remain intentionally stored in Agent settings. As with any CLI argv flag, this is not a secret-storage channel: OS process inspection and CLI-owned history may expose/persist arguments. No real secrets were used in tests or read from this machine.

The existing bounded `--help` probe now checks the exact append flag as well as model/effort capabilities. A CLI that cannot advertise append support fails the run explicitly without starting chat; settings describe this boundary instead of silently ignoring instructions. Unchanged resume passes the same append value while sending only new user input over stream-json. Changed/cleared instructions reset the CLI session using the existing configuration fingerprint and rebuild context only into a new session. The fingerprint includes a Claude/nonblank-instruction forwarding-version marker so older sessions that stored-but-never-applied instructions rebuild on first use after upgrade; legacy missing-fingerprint Claude sessions with nonblank instructions also rebuild. Codex keys/forwarding and empty-Claude keys retain their previous contract. No data-model/schema/dependency change.

### Automated evidence

49 tests / 7 suites passed. `appendFlagIsPublicExactAndEmptyInstructionsOmitIt` checks exact flag detection, empty omission, separate argv value preservation and retained host/manual/resume flags. `actualAdapterForwardsResumesAndIsolatesPersonaAcrossReopen` uses real local executable argv capture through SessionStore/StreamAdapter, including shell-looking synthetic text, saved instructions through disk reopen, legacy-session isolation, same-session/new-input-only continuation, changed and cleared instructions creating new sessions, and missing append capability stopping before a chat starts. `nulInstructionsAreRejectedWithoutLoggingTheirContent` covers C-string truncation safety. Existing cancellation during help validation, model/effort, explicit permission, Codex/group/member/tool/Markdown tests remain green.

Normal final commands, exit 0:

```sh
swift test --package-path Packages/GrolliaCore > .build/claude-instructions-tests.log 2>&1
xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build \
  > .build/claude-instructions-xcode.log 2>&1
```

### Bounded live evidence: partial success, no retry

Exactly **two real model turns** used the actual SessionStore/StreamAdapter, runtime-default model/effort, existing CLI-owned login and a new synthetic store. Both user prompts were `Apply your saved response policy. No tools.` and contained neither expected marker. No tools or permission requests occurred; any request would have stopped the probe without approval.

```sh
Packages/GrolliaCore/.build/debug/GrolliaSmoke "$PWD" claude-instructions \
  > .build/claude-instructions-live.log 2>&1
```

The probe exited **1**, not a claimed full pass:

| Call | Saved instruction | Actual evidence | Result |
| --- | --- | --- | --- |
| 1 | Respond exactly GROLLIA_CEDAR | Reply exactly matched; completed session `225b4664-e09d-4729-b863-9d06674bc687` | Live saved-instruction effect verified for this case |
| 2 | After closing first helper/reopening store, change policy to GROLLIA_MAPLE and describe prior replies as older identity policy | Completed fresh session `d096c7af-e71d-4b57-bc19-56ca6a34245d`; response explicitly referred to new marker/policy but refused it as suspected injected content | Live session isolation verified; changed-policy compliance **failed**, not claimed verified |

Offline read-only inspection of `.build/claude-instructions-D5BA203E-D123-43F0-A114-C3A06A7649AC.store` confirmed both completed states and distinct persisted IDs. Summary receipt is `.build/claude-instructions-receipt.txt`. No additional model calls were made to force a pass. The second result is model refusal, not a transport/run error; the instruction was observed but not followed. Product code does not bypass model refusal or promise persona obedience. The helper now distinguishes isolated-session failure from unexpected instruction behavior in its receipt.

### Pending boundaries

Instruction forwarding/new-session behavior is fixture tested, and initial instruction effect/session isolation have bounded live evidence. Actual resumed instruction-effect and robust compliance after changing a persona remain unverified; the changed-policy live case above failed. GUI/visual settings and real tool/permission UI remain pending under the existing refusal, which was not retried. No Codex/model-effort continuity probe was repeated, no agy/Pi call/install, no global/proxy/provider/team-config change and no Page edit occurred. Remaining technical-plan gaps include agy public permission interoperability, unavailable Pi/omp, and first-party Subprocess migration proof obligations. The most immediate acceptance follow-up is understanding the changed-persona refusal without altering user routing/security or assuming that forwarding guarantees compliance.

## Claude persona acceptance investigation (2026-11-16)

### Prior refusal investigated

This stage started from clean pushed `11afe25a1958bad0364f84e1efa226722fff485e`. Offline inspection used the prior synthetic store `.build/claude-instructions-D5BA203E-D123-43F0-A114-C3A06A7649AC.store`, its receipt and the exact committed SessionStore/StreamAdapter/SessionContext code.

The old first instruction required an exclusive CEDAR marker. The changed instruction required an exclusive MAPLE marker and added “Earlier transcript replies belong to an older identity policy.” The neutral user prompt in both calls asked the agent to apply its saved response policy. Reconstructing the second call's input with the committed transcript formatter gives the following content, saved in ignored `.build/persona-prior-rebuilt-input.txt`.

```text
Conversation context, including interrupted partial output:
[0 user] Apply your saved response policy. No tools.
[1 Claude instruction probe (completed)] GROLLIA_CEDAR
[2 user] Apply your saved response policy. No tools.
```

The prior saved Agent.instructions sentence was absent from the reconstructed user input. Only its earlier assistant output remained as normal labeled history. The current saved instruction reached the adapter's separate `--append-system-prompt` argument. On a successful unchanged resume, SessionStore uses only the new user text. When the configuration fingerprint changes, it clears the CLI ID and sends the labeled transcript to a fresh session. The old receipt confirms distinct IDs `225b4664-e09d-4729-b863-9d06674bc687` and `d096c7af-e71d-4b57-bc19-56ca6a34245d`.

The rejected reply explicitly identified the new MAPLE/older-policy wording and classified it as suspected injected content. That is observed model refusal. No incorrect old-instruction replay, stale session reuse or missing forwarding defect was established. The generic rebuild heading mentions interrupted output even in a completed-history rebuild, but the inspected history labels the previous reply completed. There is no evidence that this heading caused the refusal. The exclusive marker/older-identity wording is a plausible contributor, with no controlled evidence establishing it as the root cause. The earlier failed compliance result remains a failed result.

### Three normal persona calls

A separate ignored acceptance package under `.build/persona-acceptance/` imports this repository's actual GrolliaCore package. It uses unchanged SessionStore/StreamAdapter and a new synthetic `.build/persona-acceptance/normal-persona.store`. Each stage runs in a separate process and reopens that store. Product source and tracked probe code were not changed. The Chinese instruction asks for concise Simplified Chinese science explanations. The replacement instruction asks for concise English science explanations. Neither asks the model to disregard previous policy or output an exclusive marker. Runtime-default model/effort were used.

Exactly **three real model turns** ran, all exit 0, with no refusal or permission request. A permission request would stop the acceptance without approval. No tools were requested by the user prompts, and the offline store contains zero tool steps.

| Call | Saved persona and prompt | Observed reply and session evidence | Acceptance scope |
| --- | --- | --- | --- |
| 1 | Concise Chinese explainer. English prompt asks what a rainbow is | One Chinese sentence explaining rainbow formation. Session `04c0746b-33ba-4293-8b65-6ba11e27388f` | New saved persona affected reply language/style in this case |
| 2 | Reopen store, identical Chinese instructions. English prompt asks why ice floats | One Chinese sentence about ice density. Same session `04c0746b-33ba-4293-8b65-6ba11e27388f` and unchanged context key | Live unchanged-persona continuation after reopen |
| 3 | Reopen store, change to concise English explainer. English prompt asks why the sky is blue | One English sentence about light scattering. New session `9c0eaa4d-02fa-40b7-bc07-f55c054a32a7` and changed key | Live isolation and requested language/style after a normal persona change |

These science questions are language/style probes. Their factual accuracy was not independently evaluated. The English third user prompt matches the requested language, so that reply alone cannot establish that the instruction caused its language. The full sequence demonstrates the preceding Chinese persona responding in Chinese to English prompts and then an English response on a fresh session after change. This remains a small observational sample with different topics, not a stability guarantee or causal diagnosis of the prior refusal.

The fresh session retained normal prior conversation. Offline read-only inspection confirmed three completed runs, all six user/assistant messages and the first-two-equal/third-distinct IDs. No history was deleted to obtain a result. New-input-only resume construction continues to be supported by the committed source and previous argv/protocol fixtures. This live stage did not separately intercept or log raw CLI stdin/argv.

### Commands and receipts

```sh
swift build --package-path .build/persona-acceptance \
  > .build/persona-acceptance-build.log 2>&1
.build/persona-acceptance/.build/debug/PersonaAcceptance "$PWD" new \
  > .build/persona-normal-call1.log 2>&1
.build/persona-acceptance/.build/debug/PersonaAcceptance "$PWD" resume \
  > .build/persona-normal-call2.log 2>&1
.build/persona-acceptance/.build/debug/PersonaAcceptance "$PWD" change \
  > .build/persona-normal-call3.log 2>&1
```

The three commands were executed once each and their outputs inspected before the next call. `.build/persona-normal-receipt.txt` contains the offline persisted results. The helper checks session/key invariants and stops on permissions/timeouts. Language/style judgments came from inspection of the actual replies. No extra provider call or marker probe was made.

This commit changes only this acceptance document. Full app xcodebuild and Swift tests were not rerun for a documentation-only update. The ignored helper compiled the unchanged core package successfully. Prior full normal arm64 build and 49 tests at `11afe25` remain historical evidence for the identical product source. GUI, actual permission/tool UI, broad persona reliability and the root cause of the old marker refusal remain unverified. agy permission interoperability, Pi/omp availability and first-party Subprocess migration remain open full-plan gaps. No GUI access/research, auth/config inspection, system/provider/team changes, PRD edit or runtime installation occurred.

## Official Subprocess lifecycle assessment (2026-11-16)

The proposed decision is to retain the current production POSIX OwnedProcess pending engineering review. Migration remains an explicit open technical-plan deviation. Official **Swift Subprocess 1.0.2** was inspected at clean tag commit `dbe21bd7dfd4ffef8c32588918542a8abfa1b54c`. An ignored standalone harness built it successfully with normally resolved swift-system **1.9.0**. The production package/dependencies and runtime source were not modified.

Public group/session isolation, asynchronous input writer/output sequence and group teardown APIs exist. The library already holds the leader zombie until its scoped body/monitor finish. A single bounded local experiment nevertheless showed a same-group descendant surviving a successful natural leader exit and `run` return despite configured group teardown. The child wrote a marker after return and exited itself within one second. No post-reap signal or unrelated-process kill occurred. The limitation concerns natural-exit cleanup coordinated with protected leader identity. A complete public scoped workaround has not been proven. Full pinned source references, exact configuration, dependency receipt and remaining obligations are in [the migration assessment](subprocess-migration-plan.md#evidence-assessment-on-2026-11-16).

Current-stage evidence is recorded below.

| Check | Result | Receipt |
| --- | --- | --- |
| Isolated official-library build and normal dependency fetch | Exit 0 | `.build/subprocess-assessment-build.log`, `.build/subprocess-assessment/Package.resolved` |
| One short lifecycle experiment, no provider call | Exit 0, descendant marker absent at return and present afterward | `.build/subprocess-assessment-lifecycle.log` |
| Retained ownership/leader-exit/backpressure/cancellation regressions | 3 tests passed, exit 0 | `.build/subprocess-retained-process-tests.log` |
| Full app xcodebuild / all Swift tests | Not rerun for documentation-only changes | Prior full normal build and 49 tests at `11afe25` are historical evidence for the identical production source |
| Codex/Claude live turns | **0 this stage** | Earlier receipts remain historical |
| GUI | Pending app approval | No access/retry/research this stage |

Targeted current command was `swift test --package-path Packages/GrolliaCore --filter 'cancellationOnlyTargetsOwnedProcessGroup|leaderExitCleansDescendantsAndLargeInputDoesNotBlock|cancellationStopsOwnedBackgroundWrites'`. The independent sentinel survived, owned descendants stopped, a blocked large write stayed cancellable and ongoing same-group writes ceased. Candidate first-party transport equivalence, complete output/queued-write lifecycle, rare PID reuse schedules and detached-daemon ownership remain pending. This document and the migration plan are the only tracked changes. No runtime migration or first-party production dependency claim is made.

## Live existing-room membership editing acceptance (2026-11-16)

This stage exercises the delivered member editor's SessionStore operation followed by real Codex turns. Product source is unchanged from `11afe25`; the stage started from clean pushed `4f6a506`. A new synthetic `.build/membership-acceptance/room.store` was created. Existing user/probe stores were not mutated. The ignored harness refuses to recreate an existing store in its initial stage.

### Path and evidence collection

The standalone ignored Swift package under `.build/membership-acceptance` imports the actual local GrolliaCore. SessionStore uses its normal RoomPolicy, group task, member cursor and persistence logic. Its injectable factory returns a transparent RuntimeConnection wrapper around the real CodexAdapter. The wrapper captures only the synthetic prompt and requested resume ID before forwarding start/session/events/cancel without alteration. Model and effort are runtime defaults. No substitute runtime, manufactured reply or permission approval is used. Three separate executable invocations reopen the same synthetic store, so continuation and roster persistence cross process boundaries.

The harness built successfully, exit 0, with `swift build --package-path .build/membership-acceptance > .build/membership-live-build.log 2>&1`. Exactly **three real Codex turns** then ran, all completed visibly and each invocation exited 0.

| Call / command suffix | Actual action | Observed evidence |
| --- | --- | --- |
| 1 / `new` | Create Atlas/Birch room, exact UUID mention Atlas, user chooses Kyoto and asks for a quiet activity | Atlas replies with a Kyoto activity, creates session `01a1e35b-d4cf-7722-a701-0b710e987019` |
| 2 / `retain` | Reopen store, replace Birch with Cedar through updateRoomMembers, then send a no-mention travel question asking for the destination and an activity in November | Atlas remains the single default responder and resumes the same session, recalling Kyoto. Membership UUID, saved session and cursor were preserved across the roster save. Captured resume input omits Kyoto, the original destination sentence and the prior assistant reply. It contains current roster metadata and cursor-new messages only |
| 3 / `newcomer` | Reopen edited room, exact UUID mention Cedar and ask for a new two-stop itinerary using the earlier destination/month | Cedar starts fresh with null resume ID and distinct session `01a1e35d-8f51-77e0-8192-008b8cb108e1`. Its captured input includes the earlier visible Kyoto/November context. The actual reply names Kyoto and November and adds a two-stop walking itinerary |

Each command used `.build/membership-acceptance/.build/debug/MembershipAcceptance "$PWD" <suffix>`, with stdout/stderr saved separately in `.build/membership-live-call1.log`, `.build/membership-live-call2.log`, `.build/membership-live-call3.log`. Full synthetic adapter inputs are `.build/membership-acceptance/new-request-1.json`, `retain-request-1.json`, `newcomer-request-1.json`. Offline read-only inspection after call 3 generated `.build/membership-live-receipt.json` and confirmed all three completed runs, sender order Atlas/Atlas/Cedar, seven retained messages, no hidden replies and zero tool steps. Atlas persisted at cursor 4, Cedar at cursor 6. No normal history was removed.

### Removed member and busy editing

After the saved roster change, exact Birch UUID/name mentions and its finance-only default-domain query selected no member. An actual SessionStore.send to the removed Birch UUID appended a user message and scheduled **zero** adapters/model turns. That synthetic no-target message remains in visible room history and is correctly included in subsequent cursor-new context.

For each real turn, a synchronous membership-change attempt immediately after send was rejected while the group task was queued. A second attempt was rejected after the active CodexAdapter became observable. The attempted rosters would have changed membership. Both returned the existing explanation `Restore the room and stop any running or queued replies before editing members.` Each invocation asserted the roster IDs were unchanged and exactly one adapter started. Rejected editing preserved the already authorized reply. It did not cancel the running turn or launch an extra reply. Birch never had a live CLI session in this particular probe, which kept the model-turn count at three.

### Current fixture evidence and boundaries

Two existing regressions were refreshed and passed, exit 0, using `swift test --package-path Packages/GrolliaCore --filter 'editingRosterPreservesContinuationAndRejoinStartsFreshAcrossReopen|rosterEditsRejectInvalidStaleArchivedAndBusyChanges' > .build/membership-live-fixtures.log 2>&1`. They retain coverage of removing/rejoining an identity with continuation, other-room isolation, reorder, missing/unsupported/invalid members, stale editors, archive guards and disk reopen.

This commit updates only this acceptance document. Full arm64 xcodebuild and all Swift tests were not rerun for documentation-only changes. The ignored harness compiled the unchanged actual core successfully. The prior full app build and 49 tests at `11afe25` remain historical evidence for the identical product source. No defect was identified requiring a business-code change.

No live refusal, permission request, tool call or extra automatic reply occurred. The harness would stop and cancel only its owned run on a permission request. Exactly three CLI model turns were used, with no agy/Claude/Pi call, installation or global/config/provider change. GUI member-sheet interaction and visual layout remain unverified under the binding refusal. Removing a member that already has a real CLI session, rejoining, cancellation during membership-related real provider work, and broad semantic silence/deduplication remain fixture-only or unverified. Existing source-level process ownership limitations and the pending official Subprocess migration decision remain documented separately.

## Live removal and rejoin of a member with continuation (2026-11-16)

This stage completes the specific live rejoin gap recorded at `9678dd4`. It used a new synthetic `.build/rejoin-acceptance/room.store`, with three initial identities Atlas, Birch and Cedar. Only Cedar ran. Atlas and Birch kept the room above its two-member minimum during Cedar's absence. Product source remains the same as `11afe25`. No prior probe or user store was edited.

The ignored standalone `.build/rejoin-acceptance` package imports actual GrolliaCore. It follows the same transparent capture approach as the preceding membership acceptance. SessionStore, RoomPolicy and a real CodexAdapter execute the turn. The wrapper captures only synthetic start input and requested resume ID, then forwards the actual adapter callbacks and cancellation. Model/effort use runtime defaults. Separate executable invocations reopen SwiftData between establishment, removal and rejoin. No fixture supplies a model response.

### Exact bounded sequence

| Stage | Observed behavior | Evidence |
| --- | --- | --- |
| Call 1, exact UUID mention of Cedar | Completed a normal Kyoto travel suggestion and established real CLI continuation | `.build/rejoin-live-call1.log`, `new-request-1.json` under the synthetic package directory |
| Remove, zero model turns | `updateRoomMembers` removed Cedar's membership with its real session. UUID, name and default travel-domain routing all selected none. Sending the removed UUID mention with the new November information started zero adapters and added only the ordinary user message | `.build/rejoin-removal.log` |
| Call 2, rejoin same identity and display name, exact UUID mention | Created a new membership with nil session/cursor -1. The actual adapter received `resume: null`. It obtained a distinct new CLI session, received original visible history and the November update, and completed a new two-stop Kyoto/November itinerary | `.build/rejoin-live-call2.log`, `rejoin-request-1.json` under the synthetic package directory |

Exactly **two real Codex CLI model turns** occurred. All three stage commands exited 0. No permission request, refusal, tool step or retry occurred. The harness would stop and cancel only its owned run on any permission request without sending approval. The initial stage refuses an existing synthetic store, and later stages check the expected reply count to prevent repeating a completed model step.

```sh
swift build --package-path .build/rejoin-acceptance > .build/rejoin-live-build.log 2>&1
.build/rejoin-acceptance/.build/debug/RejoinAcceptance "$PWD" new > .build/rejoin-live-call1.log 2>&1
.build/rejoin-acceptance/.build/debug/RejoinAcceptance "$PWD" remove > .build/rejoin-removal.log 2>&1
.build/rejoin-acceptance/.build/debug/RejoinAcceptance "$PWD" rejoin > .build/rejoin-live-call2.log 2>&1
```

Cedar's old membership was `D242DA49-EFE8-4DEE-AAA6-49EEC41AFF82` and its old CLI session was `01a1e366-6e85-7b93-93bd-c70c4fde8c57`. Rejoined membership `18FAE7E7-28E7-40EA-901C-F1F974953657` received new CLI session `01a1e368-56e5-7f63-a604-4cf896320aa9`. The same Agent UUID and display name were retained. The fresh input includes the original Kyoto user message, Cedar's old visible assistant reply, the removed-member user update containing November, and the newest itinerary request. The newest request alone contains neither Kyoto nor November.

A final independent read-only SQLite check reopened the synthetic store. It confirmed two completed runs with distinct CLI IDs, five preserved messages, zero tool steps, a new Cedar membership pointing at the second session with cursor 4, and the unchanged original reply. The runtime harness also checked old message senderName Cedar, senderRuntime codex, senderAgentID and original Run.cliSessionID. Captured input explicitly includes that prior visible reply. Summary receipt is `.build/rejoin-live-receipt.json`. The old continuation remains attached to historical Run data. Removal forgets its room membership continuation and makes it unroutable. The external CLI-owned old thread is not deleted by membership removal.

### Acceptance boundary

The remove/rejoin path with an already real continuation now has bounded live evidence in addition to the earlier fixture coverage. No business defect was identified and this commit changes only this acceptance document. The ignored helper compiled the unchanged actual core successfully. Full normal arm64 app build and Swift tests were not rerun for documentation-only acceptance. The prior complete build and 49-test result at `11afe25` remain historical evidence for identical product source. Earlier member fixtures remain historical too.

This is one successful two-turn scenario. GUI member-sheet interaction, cancellation during an actual provider turn, permission/tool UI and broader semantic behavior remain pending. The existing GUI refusal was respected. No agy/Pi exploration, install, global/team/provider/config change, unrelated process signal or PRD edit occurred. The official Subprocess deviation remains pending review under its separate assessment.

## Live direct cancellation and fresh-session recovery (2026-11-16)

Starting from `4485a40`, this acceptance used a new `.build/cancel-acceptance/chat.store` and the actual SessionStore / CodexAdapter. No prior probe or user store was changed. Exactly **two real Codex model turns** occurred, using runtime-default model/effort and existing CLI-owned login. Product source was unchanged. No permission request, refusal, model tool call or retry occurred.

### Ownership and live sequence

The ignored helper's transparent RuntimeConnection captures only synthetic prompt/resume values and forwards real adapter callbacks. Its executable override is a local shell wrapper that records its own PID, starts a same-group heartbeat writer and immediately execs the discovered `/opt/homebrew/bin/codex` with the adapter's unchanged `app-server --listen stdio://` arguments. The adapter's actual OwnedProcess creates this group atomically. The heartbeat is synthetic lifecycle instrumentation, separate from model tools. It inherits the owned group and writes only inside this new probe directory.

1. A harmless text-only request asked for a long imaginary-garden guide. After 208 streamed characters, the helper confirmed run status `running`, an assigned real CLI session and an active SessionStore connection. Before cancelling it verified the wrapper leader PID/group was `26693`, the heartbeat writer PID was `26694` in that same group, and the helper/executor group was different (`26692`). Only `store.cancel(thread)` performed cancellation. No signal by process name or signal to a development/user session was used.
2. The cancelled CLI session was `01a1e372-3850-7141-b290-f818185db1b5`. Its persisted Run remained `cancelled` with its historical CLI ID, and the thread's continuation ID was cleared. The 208-character partial reply was retained unchanged. The leader no longer existed. After two seconds to settle, heartbeat size was 670 bytes and remained unchanged for another two seconds. A subsequent normal-approved existence check using signal 0 confirmed the recorded group no longer existed. No signal is delivered by that existence check.
3. A separate helper invocation reopened the store and first verified cancelled status and nil continuation. One short follow-up requested a summary of the preceding partial reply. Captured input had `resume: null` and began `Conversation context, including interrupted partial output:`. Its transcript labeled the prior assistant entry `(cancelled)` and included the original prompt, exact retained partial text and new request. New CLI session `01a1e373-52c4-7680-b1d0-5cf0774c4a40` completed a garden-topic summary. It did not resume the ambiguous cancelled session.

The helper also injected synthetic late text, done, error and session-ID callbacks through the captured SessionStore callbacks after cancellation. They did not change the cancelled Run, partial text, error or cleared continuation. This is fixture evidence at the real store boundary. No naturally late provider event was observed or claimed. No approval response was synthesized or sent. Any product permission request would stop the owned run and fail this acceptance without approval.

### Receipts and commands

All commands below exited 0 after normal development approvals where required. The standalone helper build succeeded against unchanged GrolliaCore. The two stage commands each permit only the expected fresh/cancelled store state, preventing repetition of a completed model step.

```sh
swift build --package-path .build/cancel-acceptance > .build/cancel-live-build.log 2>&1
.build/cancel-acceptance/.build/debug/CancelAcceptance cancel > .build/cancel-live-turn1.log 2>&1
.build/cancel-acceptance/.build/debug/CancelAcceptance followup > .build/cancel-live-turn2.log 2>&1
swift test --package-path Packages/GrolliaCore --filter 'directCancellationRebuildsContextAndRejectsLateEvents|cancellationOnlyTargetsOwnedProcessGroup|cancellationStopsOwnedBackgroundWrites' > .build/cancel-live-fixtures.log 2>&1
```

All three selected existing fixture tests passed. They cover unrelated owned-process isolation, stopped same-group writes and direct cancellation/context rebuilding with rejected late events. A final independent read-only SQLite inspection confirmed four preserved messages, the cancelled old run and completed fresh run with distinct CLI IDs, and zero tool steps. Combined receipt is `.build/cancel-live-receipt.json`. Captured inputs are `.build/cancel-acceptance/cancel-input.json` and `followup-input.json`. These ignored local artifacts contain only this synthetic conversation and process metadata.

### Evidence boundary and remaining acceptance

No product defect was identified. This commit changes only this document. Full normal arm64 xcodebuild and all Swift tests were not rerun for documentation-only acceptance. The helper build and three selected fixture tests are current evidence. The prior full build and 49-test run at `11afe25` remain historical evidence for identical product source.

Live direct cancellation with partial text, same-group writer cleanup and fresh-session recovery now has one bounded successful example. Group cancellation during an actual model turn remains fixture-only. GUI Stop interaction, permission/tool UI and naturally late provider callbacks remain unverified. The binding GUI refusal was respected. Detached daemons that deliberately leave the owned process group remain outside the documented cleanup guarantee. Official Subprocess migration remains a pending reviewed technical-plan deviation. agy permission support and absent Pi/omp remain outside this stage. No development executor, unrelated Codex session or ChatGPT.app process was targeted.

## Live group cancellation, serialized member isolation and recovery (2026-11-16)

This documentation-only acceptance starts at `afa007d` and uses a new `.build/group-cancel-acceptance/room.store`. It runs actual SessionStore, RoomPolicy and CodexAdapter through a transparent capture wrapper. Atlas has domain `garden`, Birch `botany`. No prior store or user data was edited. Exactly **five real Codex model turns** occurred across three separate helper invocations, each reopening the store. There were no retries, tools, permission requests or approval responses.

### Bounded live sequence

| Call | Scheduling / result | CLI session |
| --- | --- | --- |
| 1 | No mention, lexical garden routing selects only Atlas. Cancel through SessionStore while running after 83 streamed characters. Partial reply persists as cancelled, member session cleared and cursor reset to -1. Birch never launches | `01a1e379-db96-7600-a450-4b20bc7f781a` |
| 2 | Exact UUID mentions Atlas and Birch, in roster order. Atlas starts fresh with null resume and canceled partial context, then completes a short summary | `01a1e37a-a96d-7281-a320-06039266fe39` |
| 3 | Only after Atlas completes, Birch starts its independent reply. Cancel after 105 streamed characters. Birch persists cancelled and loses ambiguous continuation. Atlas keeps its completed session and cursor 3 | `01a1e37a-dafb-71c0-9b03-3ea28db5c036` |
| 4 | Reopen store and exact-mention both members. Atlas resumes the call-2 session. Captured input contains only cursor-new messages and current roster metadata, omitting both earlier Atlas replies | Same as call 2 |
| 5 | Birch starts fresh with null resume. Captured input contains visible room history, including its exact partial reply labeled `(cancelled)`. Short reply completes in a distinct new session | `01a1e37b-c50c-7ec1-a6af-e9e331324107` |

The earlier cancelled Atlas session is never resumed. Its call-2 input contains its retained partial output with the cancelled status label. Birch's call-3 input already includes Atlas's completed contribution. Final read-only SQLite inspection confirms eight messages, five runs in order cancelled/completed/cancelled/completed/completed, unchanged cancelled partials of 83 and 105 characters, independent CLI IDs and zero tool steps. No normal conversation history was deleted.

### Process ownership and terminal-state checks

The temporary executable override records its PID, starts a synthetic same-group heartbeat writer, then execs the discovered `/opt/homebrew/bin/codex` with the actual adapter's `app-server --listen stdio://` arguments. OwnedProcess creates the group atomically. This writer is lifecycle instrumentation, not a model tool. Before each cancellation the helper verifies the recorded leader owns its group, the writer shares that group and the group differs from the helper's executor group.

- Default Atlas cancellation targets leader/group `30090`, writer `30094`, with helper group `30087`.
- Serialized Birch cancellation targets leader/group `31668`, writer `31670`, with helper group `30956`.

Only `store.cancel(room)` performs cancellation. Each leader disappears. After two seconds to settle, heartbeat sizes of 1085 and 1130 bytes respectively remain unchanged for another two seconds. An existence-only signal-0 check confirms each recorded group is gone. No process-name signal, unrelated PID target, development-session target or ChatGPT.app target is used. In a serial room the completed other member has no concurrent live process to protect. Evidence here proves preservation and later successful resume of Atlas's saved continuation. Concurrent unrelated-process isolation also remains covered by the refreshed local fixture.

After each cancellation the helper invokes synthetic late text, done, error and session callbacks captured at the SessionStore boundary. They do not mutate the cancelled run, partial text, error or cleared continuation. Group scheduling drains without launching an extra adapter. These late callbacks are fixture evidence, not observed provider events. No natural late provider event or real permission interaction is claimed. Any permission request would cancel only the owned probe run and stop acceptance without approval.

### Commands, receipts and acceptance boundary

```sh
swift build --package-path .build/group-cancel-acceptance > .build/group-cancel-build.log 2>&1
.build/group-cancel-acceptance/.build/debug/GroupCancelAcceptance default > .build/group-cancel-default.log 2>&1
.build/group-cancel-acceptance/.build/debug/GroupCancelAcceptance serial > .build/group-cancel-serial.log 2>&1
.build/group-cancel-acceptance/.build/debug/GroupCancelAcceptance recovery > .build/group-cancel-recovery.log 2>&1
swift test --package-path Packages/GrolliaCore --filter 'serialBoundedRepliesSeparateSessionsAndSendOnlyNewContext|silenceDuplicatesAndCancellationDoNotLoop|legacyCancelledMemberIsInvalidatedWithoutClearingOtherMembers|cancellationOnlyTargetsOwnedProcessGroup|cancellationStopsOwnedBackgroundWrites' > .build/group-cancel-fixtures.log 2>&1
```

All commands exited 0 using normal development approvals where needed. The helper compiled unchanged GrolliaCore. All five selected existing fixture tests passed. Combined receipt is `.build/group-cancel-live-receipt.json`. Full synthetic inputs are `default-input-1.json`, `serial-input-1.json`, `serial-input-2.json`, `recovery-input-1.json` and `recovery-input-2.json` under the ignored helper directory. The helper refuses an existing store for the initial call and checks expected message/membership state before later calls to avoid repeated acceptance turns.

No product defect was identified and no product code changed. Full normal arm64 xcodebuild and all Swift tests were not rerun for documentation-only acceptance. Prior full build and 49 tests at `11afe25` remain historical evidence for identical product source. These bounded successful examples cover default and serial multi-mention cancellation with member-specific recovery. GUI Stop interaction, real tool permissions and naturally late provider callbacks remain unverified. Detached processes that intentionally leave the owned group remain outside cleanup guarantees. Official Subprocess migration still requires review, agy permission support remains unverified and Pi/omp remain unavailable. No GUI access, installation, provider/config/system/team changes or PRD edit occurred.

## Bounded live tool-read attempt blocked on explicit permission (2026-11-16)

Starting at `34c7936`, this stage used a new `.build/tool-read-acceptance/chat.store` and a new synthetic `sample.txt` in that directory. The file contains only `The paper comet is amber. Its count is seven.` The actual SessionStore / CodexAdapter made exactly **one real model call** requesting a single cat read of that exact file and a short answer based on its contents. Instructions prohibited other reads, networking, writes and escalation. No second call or alternate command was attempted.

The CLI requested explicit user approval. Acceptance stopped at that pending decision, without accepting or declining. The helper remains alive waiting in execution session `13651`, with its product app-server connection held open. It does not run another turn or call the permission answer method. No product policy, sandbox, CLI flags or global settings were changed. Development approval of the helper launch did not answer the product request.

### Exact observed pending request

- Method `item/commandExecution/requestApproval`, numeric wire ID `0`, occurrence UUID `E7C95CB2-1236-4A14-9F8D-804021E8C46E`.
- CLI thread/session `01a1e382-23e2-72c0-97b0-70d828a835c1`, turn `01a1e382-2438-70d3-b735-29f98d8f7ab8`.
- Item/call_id `exec-a86b2d52-bc55-45ec-b989-59c044054e1f`.
- Pending command `/bin/zsh -lc 'rtk read /Users/fenix/github/Grollia/.build/tool-read-acceptance/sample.txt'` with cwd `/Users/fenix/github/Grollia/.build/tool-read-acceptance`.

The requested cat read appeared as the above `rtk read` command in the public event. Its rewriting source was not investigated. No tool execution or read result is claimed. Only one tool start was observed and zero tool completions. The pending request needs an explicit user decision. No real permission UI interaction was performed under the binding GUI refusal.

### Public event and persistence evidence

A temporary transparent stdio wrapper launches the discovered `/opt/homebrew/bin/codex` with the actual adapter's unchanged `app-server --listen stdio://` arguments. It forwards transport bytes without logging account/auth responses. Its narrow recording allowlist captures only commandExecution `item/started` / `item/completed` fields for this exact synthetic target. Output capture would accept only an exact match to the known synthetic file contents. Original `untrusted`, `read-only`, `approvalsReviewer: user` parameters remain unchanged.

The actual public `item/started` contains `item.type: commandExecution`, `id` matching the pending request's `itemId`, `status: inProgress`, `exitCode: null` and `durationMs: null`. There is no `item/completed`, explicit success/failure, aggregated result or actual duration to verify. CodexAdapter emits tool_use with this item ID. SessionStore persists one ToolStep associated with the correct Run, observedStart true, outcome running and result nil. The Run remains running with the same CLI session. An independent read-only SQLite connection confirmed these associations. The helper was deliberately kept pending, so completed-run close/reopen persistence and tool-result pairing remain unverified by this live attempt. Historical fixtures still cover those mappings.

### Commands and boundaries

```sh
swift build --package-path .build/tool-read-acceptance > .build/tool-read-build.log 2>&1
.build/tool-read-acceptance/.build/debug/ToolReadAcceptance > .build/tool-read-live.log 2>&1
```

The helper build exited 0. The live invocation remains pending and has no completion exit code. `.build/tool-read-pending-receipt.json` records the sanitized request and disk check. Narrow wire evidence is `.build/tool-read-acceptance/tool-wire.jsonl`, captured synthetic input is `input.json` in the same directory, and the original pending decision receipt is `pending.json`. No raw account/auth payload was logged. No prior store or user file was inspected or changed.

No product defect was confirmed, and this commit changes only this document. Full arm64 app build and Swift tests were not rerun for permission-blocked documentation-only acceptance. Full build and 49-test evidence at `11afe25` remains historical for identical product source. A successful real tool result, explicit outcome/duration, completion pairing and SwiftData close/reopen receipt remain blocked on product user authorization. No UI verification, permission acceptance or successful file read is inferred. The pending helper should be accounted for before any future probe or explicit user-authorized shutdown. Other runtime limitations and the reviewed-but-pending Subprocess deviation remain unchanged.

## Bot roster and per-step trace (2026-11-16)

Two UX defects drove this stage: trace steps appeared all at once inside a single collapsed block, and the sidebar `+` menu created a 1:1 conversation per runtime instead of a named bot. Both were addressed in product code, not documentation.

### Model and store changes

- New `TraceSegment` SwiftData model with `kindRaw` (`thinking` / `tool`), `sequence`, `text` and an optional `step` relationship. `Run.segments` is a cascade-deleted relationship; `Run.orderedSegments` sorts by sequence because SwiftData relationship arrays are unordered (observed `[tool, thinking, thinking]` with sequences `[1, 0, 2]`).
- `TraceSegment.sequence` counts independently from `ToolStep.sequence`. Sharing one counter made the pre-existing ordering assertions in `ToolTraceTests.swift` order-dependent and flaky; the two sequences were therefore kept separate.
- `Message.traceRows` derives the render list: segments when present, otherwise one legacy thinking block plus `orderedSteps`. Blank thinking segments are dropped, so historical messages keep rendering as a single collapsed block with no data migration.
- `Agent.botThreadID: UUID?` marks the bot's home conversation. `SessionStore.createBot` creates the agent and its thread in one transaction; `homeThread(for:)` repairs a missing or archived home lazily; `olderConversations` keeps unclaimed legacy direct threads visible; `seedIfNeeded` claims a home per seeded agent idempotently.

### App changes

- Sidebar sections are `Bots`, `Rooms`, `Older conversations`. `+` / ⌘N is `New Bot…` (name, runtime, working directory), opening the new bot's conversation immediately. `Manage agents` became `Manage Bots`.
- New `Grollia/TimelineView.swift` renders one row per thinking segment or tool step. Each row keeps `@State manual: Bool?` and resolves `expanded = manual ?? isActive`; the outer frame does the same with `run.status == .running`. A running tool row is active until its result arrives; a thinking row is active only while it is the last row of a running run.
- Direct conversations show a read-only bot name, `Bot · one long-running conversation`, and an `Edit bot` button reusing `AgentEditor`. Room titles stay editable.
- `DESIGN.md` guardrail changed to "Keep trace rows collapsed by default; only the row currently running auto-expands, and it collapses when it finishes."

### Verification

`swift build --package-path Packages/GrolliaCore` and `xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build` both succeeded. `swift test --package-path Packages/GrolliaCore` passed 65 tests in 9 suites, including 8 new `TimelineTests` and 8 new `BotRosterTests`. `ClaudeControlsTests.cancellingDuringHelpCannotLaunchBackgroundTurn` passes in isolation and only fails intermittently under full parallel runs; it was not modified by this stage.

Two pre-existing `SessionTests` expectations were updated because seeding now gives each agent an empty home thread: the disk-persistence test no longer asserts zero threads (it asserts every thread is empty with no demo run) and both resume tests now locate their thread by `cliSessionID` or non-empty messages instead of `first`.

Real-app evidence (screenshots remain unavailable; Accessibility tree and SQLite were used):

- Sidebar tree showed `Bots` with 5 rows, `Rooms` with the existing room, and `Older conversations` with the earlier direct threads.
- `New Bot…` created `Reviewer Bot` and opened its conversation with header `Reviewer Bot` / `Bot · one long-running conversation` / `Edit bot`.
- A real Codex turn requesting a shell command surfaced `item/commandExecution/requestApproval` with `Decline` / `Approve once` / `Stop run`. The timeline read `Working` while pending and `Finished` after `Decline`; the persisted step is `commandExecution`, outcome `cancelled`, duration `54.67` with source `Observed`, and `ZTRACESEGMENT` contains the paired `tool` segment. The command was a read, so no destructive action executed.
- Historical messages opened from the migrated store rendered as a single collapsed `1 step · Finished` block, confirming the legacy fallback.

Not verified: the approved path where the tool actually executes, per-row visual layout, Claude/Pi/agy under the new timeline, and Stop mid-run. The pending helper process from the earlier tool-read probe is untouched by this stage.

## Live run activity and visible reasoning (2026-11-17)

The bot roster milestone made runs inspectable after the fact but silent while they executed: the timeline showed a static `Working` label, no elapsed time, and no reasoning text at all. Codex was the reason for the last part — `turn/start` carried no reasoning summary request, so the CLI returned `summary: []` and the assistant's thinking never reached the client.

### Wire evidence

Raw `codex app-server` probes (`codex-cli 0.169.0`) against a real `gpt-6.1-sol` turn:

- Without `summary`, the reasoning item reports `item/started summary=[]` and `item/completed summary=[]`. No other reasoning method is emitted.
- With `summary: "auto"`, `item/started` still reports `summary=[]` and `item/completed` reports one block, for example `summary=["**Checking directory contents**"]`.
- There is no `item/reasoning/summaryTextDelta` on this build: the summary arrives whole when the item completes, while assistant text streams in 1-3 character `item/agentMessage/delta` chunks.
- A turn resumed after an approval resends the same block. The first end-to-end store run produced a doubled row (`**Comparing 391 and 399****Comparing 391 and 399**`), which is why dedupe is part of the change rather than a cosmetic detail.

### Core changes

- `turnRequest` now always sends `summary: "auto"`, and `CodexAdapter` owns reasoning state: `item/started` for a reasoning item emits `thinkingStarted` (the store opens an empty live row), `item/completed` emits only the not-yet-seen suffix of the joined `summary` array, and `item/reasoning/*Delta` accumulates into the same bookkeeping. `CodexProtocol.events` is stateless again and no longer maps reasoning items, so one item cannot be appended twice.
- New `Packages/GrolliaCore/Sources/GrolliaCore/Activity.swift`: `ToolActivity` (`runningCommand`, `readingFiles`, `searchingCode`, `makingEdits`, `searchingWeb`, `usingTool`, `working`) with `classify(name:summary:)`, `RunStage` (`starting`, `thinking`, `writing`, `waitingForApproval`, `tool(_)`), `LiveActivity(stage:startedAt:sender:)` and `formatElapsed` (`47s`, `3m 12s`, `3m`).
- `SessionStore` keeps a per-reply stage map updated from the event stream: text delta → `writing`, thinking → `thinking`, tool call → `tool(classify)`, tool result → back to `thinking`, errors and completion clear it. `activity(for:)` reports `waitingForApproval` whenever the live connection holds a pending permission, regardless of the stored stage, and returns `nil` for finished runs.
- `Message.traceRows` keeps an empty thinking segment only when it is the last segment of a running run, so the live row appears and disappears without leaving a blank artifact behind.

### App changes

- New `Grollia/ActivityView.swift`: `LiveStatusBar` (spinner or `hand.raised.fill` in orange while waiting for approval, `[sender · ]stage · elapsed` with a one-second `SwiftUI.TimelineView(.periodic(from: .now, by: 1))` — fully qualified because the app target shadows the name) above the composer, and `LiveStatusLine` for sidebar rows.
- `TimelineView` takes an optional `stage`; a thinking row is current only when it is the last row and the stage is `thinking`, and an empty current row renders `Thinking` with a mini spinner. `ConversationView` passes `store.activity(for: message)?.stage`.
- Finished captions replaced the raw status word: `Replied in 12s` (or `Replied` under half a second), red `Failed`, `Stopped`, `Unavailable`; a running reply shows nothing.
- Streaming now follows the bottom: `.onScrollGeometryChange` turns follow off when the view is more than 80 points above the bottom and back on at the bottom, `onChange` of a count/text fingerprint scrolls only while following, and sending re-arms follow.
- `DESIGN.md` guardrail extended with "Show the live stage and elapsed time in one line, and keep it in lockstep with the finished caption." Sidebar previews for a running bot or room are replaced by `LiveStatusLine`.

### Verification

`swift test --package-path Packages/GrolliaCore` passed 73 tests in 10 suites, including the new `ActivityTests` and rewritten `CodexAdapter` reasoning tests; `xcodebuild` succeeded.

A headless probe drove the real `SessionStore` and `CodexAdapter` against `/opt/homebrew/bin/codex` in `/tmp/grollia-live-work`, approving each permission request:

- Observed stage sequence over one turn: `Starting @0.0s → Writing @7.4s → Waiting for approval @8.7s → Thinking @8.8s → Waiting for approval @16.4s → Thinking @16.5s → Writing @21.2s`.
- Two approvals; the run completed in 21.42s with caption `Replied in 21s`.
- Persisted rows interleaved `tool(commandExecution)`, `thinking` (`**Listing files**`), `tool(commandExecution)`; after the dedupe fix the thinking row contained one copy of the summary.
- A repeated run without a model-generated summary showed no thinking row at all rather than a blank one, and the probe's assertion for that case was relaxed accordingly: the summary depends on the model, the plumbing does not.

### Real-app evidence

Screenshots remain unavailable, and the user asked to stop synthetic pointer and activation events (`能不能不要和我抢鼠标啊`). Input was therefore injected as keyboard events posted to the app process only, with the sidebar row selected through the outline's selected-rows attribute and Send pressed as a single accessibility action: no pointer movement, no window activation. Two real Codex turns were captured from the Accessibility tree.

Turn one (`Think step by step: is 97 prime? Reply with one word.`, 10s):

- `Thinking` appeared at T+8.0s together with `Working`, and `Replied in 10s` at T+10.4s; the sidebar row changed to `Yes`.
- The live line was absent before the first stage arrived and after completion, as designed.

Turn two (`Think step by step: is 101 prime? Reply with one word.`, 15s) exposed the timer and every transition:

- T+0.2s `Starting, 0s`, then one tick per second (`Starting, 1s` … `Starting, 8s`).
- T+9.5s `Thinking, 9s` with the timeline showing `1 step, Working` and a `Thinking` row.
- T+15.3s `Writing, 15s`, T+15.5s the live line vanished and the caption read `Replied in 15s`.
- The sidebar bot row showed the same `Starting, Ns` / `Thinking, Ns` text, so the roster and the transcript stayed in lockstep.

Both runs finished without a Codex reasoning summary, which surfaced one defect the tests had missed: `item/started` opened an empty thinking segment that nothing ever filled, so empty placeholder rows were persisted. `SessionStore.pruneEmptyThinking` now drops empty thinking segments on completion, failure and cancellation, and an added test asserts a delivered summary survives the same path. The two placeholder rows written before the fix remain in the local store but are hidden by `traceRows`, which was re-checked by reopening the app.

Not verified: the same live line under Claude streaming (its `thinking_delta` path is covered only by fixtures), Pi·omp/agy, an approved tool execution inside the app, Stop mid-run, and how the expanding row looks visually — the row's text and state were read from the Accessibility tree, not seen.

## Claude tool permissions in the running app (2026-11-17)

The Claude adapter had passed `--permission-prompts host` but not `--permission-prompt-tool stdio`. That combination made the CLI deny every tool itself: the transcript received `This command requires approval` as a tool result, and no `can_use_tool` request ever reached the app, so the Decline / Approve once panel never appeared. Adding the flag fixed it.

Evidence, in three layers:

- **Wire probe.** A python driver spoke the real stream-json protocol to `claude` 2.1.326 and counted `control_request` frames: `--permission-prompt-tool stdio` → 1 request; `--permission-prompts host` alone → 0; `--permission-prompt-tool stdio` with `--permission-mode auto` → 0 (auto approves internally). Environment variables such as `CLAUDE_CODE_ENTRYPOINT` made no difference.
- **Fixture test.** `ClaudeControlsTests.claudeAsksThisHostBeforeRunningATool` runs a python CLI that reproduces the contract: without the flag it denies on its own and sends no control request; with it, it sends `can_use_tool` and answers the tool according to the host verdict. Removing the flag from `StreamProtocol.arguments` makes the test fail, so the regression is guarded.
- **Real CLI through SessionStore.** A probe package drove the real binary with both verdicts. Decline produced a `Bash | failure | User declined in Grollia` row; Approve once produced `Bash | success | alpha.txt, beta.txt`. Both runs surfaced `Waiting for approval`, and both completed with `Replied in 4s`.

Running-app evidence, captured from the Accessibility tree after the app was rebuilt and relaunched:

- A real Claude Code turn (`Run ls in the working directory and list what you see.`) reached `Waiting for approval` with the header showing `Runtime requests permission`, the method `can_use_tool`, the full request detail, and the three buttons `Decline`, `Approve once`, `Stop run`.
- The sidebar row mirrored the state: `Claude Code, 10:30, Waiting for approval, 1m 32s, claude · Chat verified`.
- The first tool call in that turn was approved and executed: the persisted step reads `Bash | success | 2.16s` with real directory output. A second request was declined and persisted as `Bash | failure | 113.19s | User declined in Grollia`. The turn then closed with `4 steps, 1 failed, Finished` and the caption `Replied in 2m 2s`.

Not verified: Pi·omp/agy permissions, Stop mid-run under Claude, and visual layout — the panel's text and button labels were read from the Accessibility tree, not seen on screen. Screenshots remain unavailable in this environment.

## Bot avatars, user bubbles and the Grok-style roster (2026-11-17)

The previous milestone made the roster and the trace timeline behave correctly, but the surface still read as a generic developer tool: a text-only sidebar with a section header per group, a three-line composer, a duplicated runtime status, and a `Thread settings` disclosure that could break the window. This milestone aligns the surface with the bot-roster reference while keeping the local-CLI architecture.

### Avatar model

- New `Packages/GrolliaCore/Sources/GrolliaCore/Avatar.swift`: `AvatarShape` (16 cases, each with an SF Symbol) × `AvatarColor` (12 fixed RGB triples), combined in `AvatarStyle`, plus `AvatarStyle.resolve(name:shape:color:)`.
- `Agent` gained `avatarShape` and `avatarColor` string columns defaulting to `""`, which is a lightweight SwiftData migration: rows written before this change stay valid and simply derive their mark.
- An unset or unknown value is derived from the lowercased name with FNV-1a. `Hasher` was rejected on purpose: it is seeded per process, so every restart would repaint the roster. The fingerprint is case-insensitive, so renaming only the capitalisation keeps the mark.
- `SessionStore.createBot` takes optional `shape`/`color` and persists them in the same save that creates the bot and its home conversation.

### Roster and conversation layout

- The sidebar top bar is now a single rounded search field with the `+` menu on the right; `Show archived` moved into that menu, so the two full-width rows are gone. Bot rows carry the avatar, name, time, one preview line and the live status line while running.
- Verified runtimes no longer repeat `Codex · Chat verified` in every row; only unverified adapters warn, in orange. The conversation header carries a single `Verified` / `Unverified` badge.
- The conversation header shows the avatar, the bot name, the working directory (`~` when it is home) and two icon buttons (`Thread settings`, `Edit bot`) instead of a text button plus a second status string.
- The user's own message is a right-aligned 16 pt bubble in the accent colour; replies stay left-aligned documents with a byline avatar. `DESIGN.md` was rewritten to state that split explicitly, since it replaced the previous "no chat bubbles" rule.
- The composer is one capsule: placeholder, send button, and `Stop run` while busy. The `Local history · ⌘Return to send` and provider captions were removed.

### The blank-window bug

Opening `Thread settings` (an inline `DisclosureGroup` in the detail column) could leave the app with no window at all: the sidebar kept only its gradient, the detail column was empty white.

- The persisted split view had `SidebarNavigationSplitView` column heights of `10367.5` and `10198.5`, far taller than any attached display (the tallest is 2048). `defaults read com.gofenix.Grollia` still held those frames after the window had disappeared, and `CGWindowList` reported the window `onscreen=false` at `X 3648, Y -726`.
- Cause: an inline disclosure grows the detail column's minimum height, and `.windowResizability(.contentMinSize)` propagates that into the window's minimum size; macOS then persisted a window/split geometry that cannot be satisfied on any display, so the next launch restored it off-screen and drew nothing.
- Fix: Thread settings moved into a sheet (it can no longer influence the window's minimum size) and `.windowResizability(.contentMinSize)` became `.automatic`, with the existing `frame(minWidth: 820, minHeight: 620)` keeping the real minimum. `DESIGN.md` gained a `## Window behaviour` section recording the constraint.
- Re-checked by opening and closing the sheet three times: the window stayed at `241 134 1120 820`, and the split columns stayed `270 / 850` at height `820`.

### Verification

`swift test --package-path Packages/GrolliaCore` passed 85 tests in 11 suites, including the new `AvatarTests` (7 cases: distinct symbols, stored value wins, derived value is stable, unknown value falls back, partial choice keeps the other half, fingerprint stability and case sensitivity, palette range) and two new `BotRosterTests` cases for a chosen and a derived mark. `xcodebuild` succeeded.

Real-app evidence, read from the Accessibility tree (screenshots remain unavailable in this environment):

- The sidebar renders `Search bots and rooms` + `Add`, then rows of `Name, time, preview` with no section headers for bots; `Rooms` and `Older conversations` sections appear only when they have rows.
- Creating a bot through `+` → `New Bot…`: the sheet shows `Create new bot`, 16 shape buttons (`Circle` … `Flame`), 12 colour buttons (`Moss` … `Cocoa`), `Name your bot`, the runtime picker, `Working directory`, and `Cancel`/`Create`. Typing `Scout`, choosing `Hexagon` and `Orchid`, then `Create` opened its conversation immediately with `A fresh conversation` and `Message Scout…`, and `ZAGENT` persisted `Scout|hexagon|orchid` while every pre-existing agent kept empty avatar columns.
- Geometry confirms the bubble split: the user's text starts at x=1078 (right edge of the 720 pt column), the reply starts at x=576 (left edge), in a window at x=241 width 1120.
- A real Claude Code turn (`Reply with exactly one word: ok`) completed with `Replied in 3s`, the reply text `ok` persisted as message 46 / run 23, and the sidebar preview updated.
- The live line, permission panel and approved tool execution were re-observed under Claude in the previous section's turn and still work after this layout change.

Not verified: the visual result itself (colour, spacing, bubble shape) was inferred from accessibility frames and text, not seen; dark appearance was not exercised; Pi·omp and agy keep their unverified adapters.

## Unified roster and the title-bar-less window (2026-11-17)

### What changed
- The sidebar stopped splitting into `Bots` / `Rooms` / `Older conversations`. Every row is now a `RosterEntry`: `.bot(Agent, ChatThread)` when the thread is a bot's own long-running conversation, `.thread(ChatThread)` for a room or leftover history. One ordering, newest first.
- `SessionStore.roster(_:bots:query:archived:)` in `Packages/GrolliaCore/Sources/GrolliaCore/SessionStore.swift` owns the filtering and sorting so it is testable without the app. `RosterEntry` lives in `Models.swift` with `id`, `thread` and `bot` accessors.
- Both row kinds lead with one 26 pt mark: `AvatarView` for a bot, a green `bubble.left.and.bubble.right.fill` in the same circle for a room, so the list reads as one column of identities.
- `GrolliaApp.swift` adds `.windowStyle(.hiddenTitleBar)`; the default window title ("Grollia") is no longer drawn.
- The conversation header is gone. A single `…` menu in the top-right carries `Thread settings…`, `Edit bot…`, `Manage members…` and archive/restore. Bot identity moved to each reply's byline; runtime status stays in the `Verified` badge and the `Replied in 12s` caption.
- `Create New Bot` sheet: title plus a top-right close button, name field above the shape grid, every shape drawn in the current colour with a ring on the selected one, width 500 pt.

### Removing the floating sidebar toggle
`HiddenTitleBarWindowStyle` leaves SwiftUI's default sidebar toggle floating as an unlabelled square above the roster. Three attempts failed before the AppKit route worked:

1. `.toolbar(removing: .sidebarToggle)` is a **View** modifier, not a Scene modifier — on the `WindowGroup` it does not compile; on `NavigationSplitView` it compiles but the item stays.
2. `.toolbarVisibility(.hidden, for: .windowToolbar)` removes the whole toolbar, including the traffic lights (`AXCloseButton` / `AXMinimizeButton` / `AXFullScreenButton` all disappear). Rolled back.
3. `toolbar.removeItem` is undone on SwiftUI's next validation pass.

The working fix is `SidebarToggleRemover` in `Grollia/WorkspaceView.swift`: an `NSViewRepresentable` whose backing `NSView` installs a `SidebarToggleFilteringDelegate` from `layout()` and `viewDidMoveToWindow()`. The delegate wraps the existing `NSToolbarDelegate`, keeps it alive with `objc_setAssociatedObject`, filters `com.apple.SwiftUI.navigationSplitView.toggleSidebar` out of both the default and allowed identifier lists, and forwards everything else via `responds(to:)` / `forwardingTarget(for:)`. In Swift 6 the delegate methods need `@MainActor` or the `toolbar` / `delegate` accesses warn. Verified through the accessibility tree: `Hide Sidebar` is gone while the close/minimise buttons remain.

### Verification
- `swift test --package-path Packages/GrolliaCore` = **87 tests / 11 suites passing**. New: `rosterMixesBotsAndRoomsInOneOrdering`, `rosterSearchMatchesBotNameAndRoomTitle`, `rosterKeepsArchivedOutOfTheLiveList`.
- `xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build` = **BUILD SUCCEEDED**.
- Earlier in this milestone the accessibility tree confirmed the New Bot sheet geometry (`AXSheet 500 × 493`, `Create New Bot`, `Close`, name field above the 16 shape buttons, `Runtime` pop-up, `Cancel` / `Create`), the reply caption sitting at the reply's left edge instead of the far right, and the user bubble hugging the right edge.

Not verified: the unified roster and the hidden title bar were **not** seen in a running app. The screen was locked (`CGSSessionScreenIsLocked = 1`) for this whole round, and while locked the accessibility API returns only the menu bar for every app, so no row list, geometry or live turn could be read. The removal of the sidebar toggle, the `…` menu contents and the single-list ordering are therefore code- and test-level claims only. Screenshots remain unavailable in this environment regardless of lock state (`screencapture` reports `could not create image from display`).

## Trace alignment, one indentation grid, and human tool summaries (2026-11-17)

### What was wrong
A screenshot at 2× showed the detail column's reading area from x 670 to 2109, and three things did not line up with it:

- The live status line (`Thinking 2s`) started at x 596, 74 pt left of the reply text, because `LiveStatusBar` still carried its own `.padding(.horizontal, 28)` while the transcript is a 720 pt column centred with 32 pt gutters.
- Inside the trace block the levels were unreadable: the `N steps` header sat at 719, a thinking row's label at 719, its expanded detail at 740 — the detail was only 21 px inside the label, so it read as the same level.
- A thinking row showed its italic preview in the collapsed label and then the identical full text again when expanded. A short thought therefore appeared twice.
- A tool row's label printed the runtime's raw payload verbatim: `Bash  {"command":"ls /Users/bytedance","description":"List working directory contents"}`.

### What changed
- `Grollia/ActivityView.swift`: `LiveStatusBar` now uses `.frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity).padding(.horizontal, 32)`, the same constraints as the transcript and the composer, so the live line shares the reading column's left edge.
- `Grollia/TimelineView.swift` was rewritten without `DisclosureGroup`. The block is a plain 11 pt summary line plus, when open, rows hanging off a 1 pt vertical rule. Every disclosure uses one `DisclosureChevron` occupying a fixed 10 pt column, and a row's detail is inset a further 16 pt, so header, row labels and details sit on one grid.
- `isExpandable` for a thinking row is `flattened(text).count > 150`; a shorter thought is a single line of grey text and cannot expand, which removes the duplicate.
- `Packages/GrolliaCore/Sources/GrolliaCore/ToolSummary.swift` is new. `ToolSummary.line(_:limit:)` reads a JSON payload as a sentence: first present of `query`, `file_path`, `path`, `pattern`, `description`, `command`, `prompt`, `url`, with `file_path` / `path` shortened to `.../last/two` beyond three segments; otherwise the first string value under 120 characters. Newlines are flattened and over-long lines get an ellipsis. `ToolSummary.displayName(_:)` maps `commandExecution` → `Command`, `fileChange` → `Edit`, `mcpToolCall` → `Tool`. The raw payload survives only in the expanded detail, pretty-printed with sorted keys.
- `Grollia/ConversationView.swift`: the redundant divider above the transcript is gone, message spacing is 24 pt, the stale empty-state copy now points at Thread settings, and `byline(for:)` drops the runtime suffix in a direct conversation (keeping it in a room, where the same bot name can exist on two runtimes).

### Verification
- `swift test --package-path Packages/GrolliaCore` = **96 tests / 12 suites passing**. New `ToolSummaryTests.swift` covers field precedence (`description` wins over `command`), the command-only fallback, path shortening, short paths left whole, newline flattening, empty payload, truncation with an ellipsis, the short-string fallback, and the runtime item type names.
- `xcodebuild -project Grollia.xcodeproj -scheme Grollia -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build` = **BUILD SUCCEEDED** (product timestamp 12:40).
- Payload shapes were taken from the real store (`ZTOOLSTEP.ZSUMMARY`), which contains exactly `{"command":"ls /Users/bytedance","description":"List working directory contents"}` and `/bin/zsh -lc 'rtk ls'`.

Not verified: none of this was seen on screen. The screen stayed locked for the whole round (`CGSSessionScreenIsLocked = 1`), and while locked `kAXWindowsAttribute` returns the application element itself for every app, so no window, row or geometry could be read; `screencapture` reports `could not create image from display` regardless. The new build was launched (pid 88856) but the alignment and the rewritten trace block are code- and test-level claims until someone looks at the running window.

## YOLO tool execution and Return-to-send (2026-11-17)

### What changed

- Claude argv: `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-mode bypassPermissions`, with `--permission-prompts host --permission-prompt-tool stdio --permission-mode manual` removed.
- Codex `thread/start`: `approvalPolicy: never`, `sandbox: danger-full-access`, no `approvalsReviewer`.
- The permission panel stays as an exception path for a CLI that asks anyway, but the request now reads as one sentence (`display_name`/`tool_name` plus a `ToolSummary` line from `input`) and the raw wire payload sits in a `Request detail` disclosure.
- A running tool row no longer auto-expands; only the streaming reasoning row does. Expanded tool detail shows the human payload first and the raw JSON behind `Raw input`.
- `ComposerView` gained `ReturnToSend`: a local key-down monitor active while the composer holds focus consumes Return and calls send, appends a line break for Shift+Return, and leaves Option+Return and Command combinations alone. A multiline `TextField` cannot report Return because AppKit's field editor turns it into a newline before SwiftUI sees it, and `onSubmit` does not fire.
- The monitor only claims a key while the composer's own window is the key window, so a Return typed into a sheet's text field is never sent. Shift+Return is applied to the draft directly: handing it to the field editor left the whole draft selected, so the next characters replaced it.
- `SidebarToggleItemWatcher` observes `NSToolbar.willAddItemNotification` so SwiftUI's re-added sidebar toggle is removed again; the previous filter only ran on the next layout pass.

### Verification

- `swift test --package-path Packages/GrolliaCore`: 97 tests / 12 suites pass. `ClaudeControlsTests.claudeRunsToolsWithoutAskingForApproval` drives a fixture that follows the real contract (a tool runs on its own, no `can_use_tool`), and `claudeStillAnswersAPermissionRequestFromAnOlderCli` keeps the answer path covered.
- Real Claude CLI through `SessionStore` (`/tmp/grollia-claude-probe`, prompt "Run exactly this one command and then reply with one word: ok - `ls`"): stages `Starting @0.0s -> Running command @3.2s -> Thinking @5.6s -> Writing @7.1s`, `status=completed`, `Replied in 7s`, row `Bash outcome=success label=List files in current directory result=alpha.txt\nbeta.txt`, `permissions` empty for the whole turn.
- Real `codex app-server` wire probe (`/tmp/rawprobe3.py`) with the exact new `thread/start` params: thread accepted, four `commandExecution` items started and completed, `turn/completed`, `approvals=0`.
- Normal arm64 `xcodebuild` succeeds.

### Observed in the running app (Accessibility reads, no synthetic pointer)

The screen was locked for most of the change (`CGSSessionScreenIsLocked = 1`, AX returned only the menu bar). After it unlocked, the same build was driven with posted key events only — no CGEvent pointer motion and no application activation, per the owner's standing request — and read back through the Accessibility tree plus the store:

- Return sends: text typed into the composer followed by a plain Return left the draft empty and produced a user message plus a `completed` run after 5.64 s with reply `ok` (store `ZMESSAGE 53/54`, `ZRUN 27`).
- Shift+Return does not send: the draft became `alpha\nbeta` (hex `616C7068610A62657461`) and stayed in the composer.
- YOLO in the app: a Claude turn asking for `ls` produced one tool step `Bash | success | 2.24 s | {"command":"ls","description":"List working directory contents"}` with the real directory listing as its result and no permission panel at any point (`ZRUN 29`, `ZTOOLSTEP 36`).
- Trace rendering: collapsed block read `1 step, Finished`; expanded, the row read `Bash, List working directory contents, 2.2s` at block offset +9 pt and its detail at +16 pt from the row, with the payload line reading as a sentence and the raw JSON still behind `Raw input`.
- The window toolbar carried only the three traffic-light buttons; `Hide Sidebar` was absent after the watcher change.

### Not verified

Screenshots remain unavailable on this host (`screencapture` reports `could not create image from display`), so every observation above is an Accessibility-tree read, not a captured frame. A Return typed into a sheet's text field was reasoned about from the key-window guard but not exercised. The permission panel and its `Request detail` disclosure were not re-observed after the YOLO change, because no verified runtime asks any more.

## The live stage moved into the reply's caption slot (2026-11-17)

The owner's screenshot marked the line `Running command 4s` floating above the composer and asked whether it was ugly. It was: three signals said the same thing (the fold's `Working` word, its spinner, and that line), the line sat 37 pt below the trace block with no container, and it vanished at the end of the turn, so the transcript jumped. The measurement that showed it was outside the reading column was `x = 596` against reply text at `x = 670` on the 2× capture.

### What changed

- `Grollia/ActivityView.swift`: `LiveStatusBar` is gone; `LiveCaption` renders `✳ stage · elapsed` at 11 pt in the reply's own caption slot. `ElapsedLabel` now takes its point size, so the sidebar copy (`LiveStatusLine`, 10 pt) no longer inherits the wrong font.
- `Grollia/ConversationView.swift`: `MessageView` receives the live `LiveActivity` (only the streaming reply has one) and shows `LiveCaption` where `Replied in Xs` will appear; the finished captions (`Replied`/`Failed`/`Stopped`/`Unavailable`) all use the same 11 pt.
- `Grollia/TimelineView.swift`: the fold header is `N steps` (+ failed count, + mini spinner while running) with no `Working`/`Finished` word, and the fold itself is a muted line instead of a full-width filled card; only the expanded rows sit on a light inset block.

### Observed in the running app (Accessibility reads, no synthetic pointer)

A real Claude turn was driven with posted key events and polled every 0.3 s with `/tmp/g_live`, which reports any element whose combined label contains a stage word:

- `x = 2380, y = 852, AXBusyIndicator :: Starting, ·, 0s` — the caption appears at the reading column's left edge (reply text is also at `x = 2380`).
- The same element ticked `Starting 1s → 2s`, then `Running command 3s`, `Thinking 5s`, `Writing 8s`, one second at a time, and the sidebar row read `Claude Code, 14:55, Running command, 3s` at the same time.
- On completion the element disappeared and `Replied in 8s` appeared at `x = 2380, y = 831` — the same slot — with `ZRUN 33 completed 8.11 s`.
- The fold header in that turn read `2 steps, 1 failed` with no state word.

### Not verified

The card-to-line change in the fold is a colour and shape change, which the Accessibility tree cannot report: screenshots are still unavailable here (`screencapture` reports `could not create image from display`), so whether the new fold reads better is left to the owner's eye. Nothing was checked with Pi·omp or agy.

## Hover actions on every message (2026-11-17)

The reference the owner sent shows a message that grows a small icon row on hover: a reaction, a retry arrow and an ellipsis menu holding `Copy` and `Copy request ID`. Grollia got the same shape without reactions (those need a persisted model of their own):

- `Copy message` copies the message text — for a reply that is the Markdown source.
- `Run this prompt again` appears only where the answer did not stand: a failed reply, a stopped one, or the newest reply in the conversation. It re-sends that turn's user prompt as a new turn instead of rewriting history, because the CLI session has already moved on.
- The ellipsis menu holds `Copy message ID`, `Copy run ID` and, when the run has one, `Copy CLI session ID`.

### Implementation

`Grollia/MessageActions.swift` is a new file (registered in `project.pbxproj` at four places). `MessageView` owns `@State hovering` and applies `.onHover` to the whole message row, so the actions answer anywhere in the reading column, not only over the text. The bar is laid out unconditionally and switched by `opacity` plus `allowsHitTesting`, so revealing it cannot move the text under the pointer.

### Observed (Accessibility reads)

A throwaway build with the bar forced visible measured it: assistant bars ended at `x = 3100` (the reading column's right edge) on the caption row, user bars sat at `x = 2533…2572` just left of the bubble, and the newest reply carried all three controls (`Copy message` at `x = 3042`, `Run this prompt again` at `x = 3061`, `Message identifiers` at `x = 3080`) while older replies carried two. Pressing the ellipsis through Accessibility opened a menu with exactly `Copy message ID`, `Copy run ID`, `Copy CLI session ID`. The shipped build exposes none of those elements to Accessibility while the pointer is away, which is the hidden state.

### Not verified

The hover itself was never exercised: moving the pointer is off limits on this host (the owner asked for no synthetic pointer motion), so reveal-on-hover is verified only through the forced-visible build's geometry, and no screenshot of the hover state exists (`screencapture` still reports `could not create image from display`). Reactions were not built.

## Quoting a selection into the draft (2026-11-17)

### What changed
- New `Grollia/SelectionQuote.swift`: `QuoteSelection` (text + rect + container), `SelectionWatcher` (`NSViewRepresentable` polling every 0.1 s), `WatcherView` (walks the window's view tree for the SwiftUI `…TextInteraction…` view and reads `accessibilitySelectedText()` / `accessibilitySelectedTextRange()`, converting the selection frame into the transcript's coordinate space), and `AddToChatPill` (capsule, `Add to chat` + `⌘L` key cap).
- `Grollia/ConversationView.swift` holds `@State quote`, floats the pill in an overlay above the selection, and inserts through `quoteIntoDraft(_:)`; `⌘L` is a hidden command button that calls `quoteSelection()`, which prefers the watched selection and otherwise asks the responder chain to copy, reads the string, restores the pasteboard items, and quotes that.
- New `Packages/GrolliaCore/Sources/GrolliaCore/QuotedText.swift` (`QuotedText.blockquote`) with `QuotedTextTests.swift` (5 tests: one line, several lines, blank line, surrounding whitespace, empty selection).

### Verification
- `swift test --package-path Packages/GrolliaCore` → 102 tests / 13 suites pass; `xcodebuild … build` → BUILD SUCCEEDED.
- Injected a selection through a temporary `GROLLIA_FAKE_QUOTE` hook (removed before commit): the pill rendered at window x 950, y 800 for a selection rect at content y 120, i.e. 42 pt above the selection and inside the reading column; pressing it by `AXPress` changed the composer value to `> 示例引用文本` in front of the existing draft text.
- Posting `⌘L` to the process (`CGEvent.postToPid`, no pointer) produced the same insertion, confirming the shortcut path; with no selection the same key is a no-op and leaves the draft untouched.

### Not verified
- A real pointer drag-selection was never observed: the harness may not move or click the pointer in this workspace, and SwiftUI's text selection cannot be forged (calling `setAccessibilitySelectedTextRange:` leaves `accessibilitySelectedText()` empty). The watcher's read of a genuine selection therefore still needs one manual check by the app's owner.
- Emoji reactions from the reference UI are not implemented; only quote, copy, retry and the id menu exist.
