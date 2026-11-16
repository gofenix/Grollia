# Direct/group runtime hardening acceptance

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
- Claude uses installed public `--input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-prompts host --permission-mode manual`. Explicit control responses remain user-driven. Startup with no recognized output stops after 60 seconds. Recognized progress or a permission request cancels this startup deadline.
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

- Codex keeps its official `codex app-server --listen stdio://` connection and `approvalsReviewer: user` policy. No developer automatic reviewer is used by the product.
- agy public help documents print JSON and conversation continuation, but does not establish the print transport's permission-response contract. No agy live probe was attempted this stage. Its adapter remains unverified.
- Neither pi nor omp was present on PATH. No installation or system changes were performed. The adapter remains unavailable here.
- Swift Subprocess 1.0.2 source is available under the ignored `.build/subprocess-reference`. Process-group teardown alone does not establish equivalence to the existing duplex writer/backpressure and `waitid(WNOWAIT)` leader-exit lifecycle. This stage retains the tested POSIX transport. Daemons that deliberately leave the owned process group remain outside cleanup coverage.
- No GUI, screenshot, or UI-script retry was made. The prior tool denial provided no formal app-approval procedure. An authorized human must complete app-level approval before visual/tool-permission UI acceptance can proceed.

The prior real group receipt is historical evidence for the previous default-two scheduling policy. Current default-one behavior is covered by regression fixtures, and is not claimed as a fresh live group validation.
