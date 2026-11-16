# Swift Subprocess migration proof obligations

Status: open technical-plan deviation. POSIX transport is retained for this stage. This document proposes review gates; it does not approve the deviation or claim migration is complete.

## Scope and implementation sequence

1. Pin official Swift Subprocess 1.0.x and its resolved dependencies through normal dependency approvals. Review upstream license and macOS/Swift compatibility. Use the already fetched official 1.0.2 source as a reference, not as an untracked production dependency.
2. Preserve the OwnedProcess-facing start/write/stop/exited contract used by both adapters. Prototype a first-party implementation in isolation before changing the production default. Keep protocol parsing, user permission decisions and SessionStore independent of transport choice.
3. Use an isolated subprocess session/process group, never the inherited application group. Read stdout concurrently with serialized asynchronous stdin writes. Keep stderr discarded or explicitly sanitized. Inherit CLI-owned environment without logging it.
4. Give the library sole ownership of child reaping. Do not add a second waitpid alongside its monitor. Establish how group cleanup is guaranteed before leader identity can be reused. If the public lifecycle cannot provide that guarantee, stop the migration and raise the missing primitive upstream or for design review.
5. Run the existing transport regressions against the candidate, then perform one separately approved minimal Codex continuation check. Switch the production implementation only after the obligations below pass. Rollback consists of reverting the normal source commit; no provider/configuration migration is needed.

## Required proofs

| Area | Required evidence before switching |
| --- | --- |
| Duplex/backpressure | Small deltas delivered before EOF; partial writes and EINTR handled; multi-MiB stdin to a non-reading child leaves MainActor and Stop responsive; errors propagate exactly once |
| Cancellation isolation | Independent sentinel process survives; all descendants staying in the app-owned group terminate; no process-name kills; blocked readers/writers and queued writes finish without later application effects |
| Leader exit | Leader exits while child holds stdout open; group cleanup finishes promptly; no descendant leak |
| PID/group reuse | Explicit ownership proof covering signaling versus reaping, including rapid spawn/exit races and repeated Stop; no delayed signal after identity release |
| Resource lifecycle | Spawn failure, early EOF, cancellation before startup, failed stdin, timeout and normal completion close every pipe and release tasks without deadlock |
| Protocol behavior | Numeric/string permission IDs, reused occurrences, refusal/unknown requests, user waiting and store checkpoints behave identically |
| Acceptance | Full normal arm64 Xcode build, complete Swift tests, bounded real Codex text/resume receipt and review of diff/lockfile |

Source inspection establishes that TeardownStep can target a process group when paired with an isolated session/group. It does not by itself prove the leader-exit/PID-reuse contract currently implemented with waitid(WNOWAIT). Deliberately detached daemons remain an explicit limitation of the current transport and need a separate ownership design.

## Evidence assessment on 2026-11-16

**Proposed technical decision awaiting review** — retain the current POSIX OwnedProcess for production. First-party migration remains open. The tested library configuration below does not preserve Grollia's cleanup on natural leader exit. This assessment narrows the missing proof to lifecycle coordination and leaves a future public-API design possible if it can satisfy the gates above.

### Source and dependency availability

The existing reference checkout is clean at official swiftlang/swift-subprocess tag **1.0.2**, commit `dbe21bd7dfd4ffef8c32588918542a8abfa1b54c`. It was inspected without modification. Its manifest requires Swift tools 6.2, supports macOS 13+, and declares swift-system from 1.5.0. Apple platforms use the SDK System module, although SwiftPM still resolves the declared package dependency. License is Apache 2.0 with the Swift runtime exception.

An ignored isolated assessment package at `.build/subprocess-assessment` depends on that clean local checkout. Normal approved SwiftPM dependency resolution successfully fetched official apple/swift-system **1.9.0**, revision `640e5755b5826f4437eaeedd366fd776737db62c`. The package built on this Mac. The assessment's resolved file stays under `.build`; Grollia's production package manifest and dependencies were not changed. Network availability was demonstrated for this dependency resolution only.

### Exact public API and implementation evidence

All links pin the inspected official commit.

| Surface | Evidence and implication |
| --- | --- |
| Group isolation | `PlatformOptions.processGroupID` and `createSession` are public. `teardownSequence` is documented for calling-task cancellation before termination. Pair group signaling with an isolated group/session. [Darwin options](https://github.com/swiftlang/swift-subprocess/blob/dbe21bd7dfd4ffef8c32588918542a8abfa1b54c/Sources/Subprocess/Platforms/Subprocess%2BDarwin.swift#L64-L77) |
| Public signaling | `Execution.send(signal:toProcessGroup:)` supports group delivery. On Darwin its implementation uses the numeric PID/negative group ID. The Execution value must remain inside the run closure. Signaling a saved ID after run returns cannot serve as an ownership-safe cleanup mechanism. [Unix send](https://github.com/swiftlang/swift-subprocess/blob/dbe21bd7dfd4ffef8c32588918542a8abfa1b54c/Sources/Subprocess/Platforms/Subprocess%2BUnix.swift#L112-L124), [Execution lifetime](https://github.com/swiftlang/swift-subprocess/blob/dbe21bd7dfd4ffef8c32588918542a8abfa1b54c/Sources/Subprocess/Execution.swift#L35-L46) |
| Cancellation teardown | `TeardownStep.send(signal:toProcessGroup:allowedDurationToNextStep:)` exists. The terminal kill inherits the last explicit step's group setting. `Execution.teardown` races process monitoring with the teardown task. This does not document unconditional descendant cleanup on a successful natural exit. [Teardown](https://github.com/swiftlang/swift-subprocess/blob/dbe21bd7dfd4ffef8c32588918542a8abfa1b54c/Sources/Subprocess/Teardown.swift#L99-L125), [sequence](https://github.com/swiftlang/swift-subprocess/blob/dbe21bd7dfd4ffef8c32588918542a8abfa1b54c/Sources/Subprocess/Teardown.swift#L184-L207) |
| Leader ownership | The macOS monitor uses WNOWAIT for the fast exit check and kqueue NOTE_EXIT without consuming the zombie. Configuration runs its body/monitor, cancels AsyncIO when the monitor wins, cleans registrations and then reaps. Holding the zombie is already present upstream. The remaining issue is application group cleanup coordinated within that lifetime. [BSD monitor](https://github.com/swiftlang/swift-subprocess/blob/dbe21bd7dfd4ffef8c32588918542a8abfa1b54c/Sources/Subprocess/Platforms/Subprocess%2BBSD.swift#L56-L70), [run lifecycle](https://github.com/swiftlang/swift-subprocess/blob/dbe21bd7dfd4ffef8c32588918542a8abfa1b54c/Sources/Subprocess/Configuration.swift#L104-L190) |
| Duplex I/O | `input: .inputWriter`, `Execution.standardInputWriter.write/finish` and `output: .sequence` provide the required public asynchronous building blocks. Writer and Execution must remain scoped to the run body. Serial ordering/backpressure, delivery before EOF, complete output drain and shutdown of queued writes still require a candidate bridge and regression tests. [Input writer](https://github.com/swiftlang/swift-subprocess/blob/dbe21bd7dfd4ffef8c32588918542a8abfa1b54c/Sources/Subprocess/IO/Input.swift#L269-L365), [streaming API](https://github.com/swiftlang/swift-subprocess/blob/dbe21bd7dfd4ffef8c32588918542a8abfa1b54c/Sources/Subprocess/API.swift) |

### One bounded lifecycle experiment

The assessment used only official public APIs and a local Python child. The configuration sets `processGroupID = 0` and `teardownSequence = [.send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero)]`. The leader forks one child and exits 0 immediately. Its child inherits that process group, waits 0.6 seconds, writes a marker and exits itself. Input/output/error are none/discarded. The harness waits one second after run returns and sends no signal after the library has reaped the leader. No unrelated process is signaled.

```sh
swift build --package-path .build/subprocess-assessment \
  > .build/subprocess-assessment-build.log 2>&1
.build/subprocess-assessment/.build/debug/TransportAssessment "$PWD" \
  > .build/subprocess-assessment-lifecycle.log 2>&1
```

Both commands exited 0. Actual receipt follows.

```text
Library run returned: exited(0)
Marker immediately after return: false
Marker after self-terminating descendant: true
No signal sent by harness after run/reap. Child exits itself within one second.
```

This demonstrates a same-group descendant surviving normal leader exit and library return even with the group teardown sequence configured. The experiment has discarded I/O and does not establish behavior for every streaming configuration. Upstream `IntegrationTests.swift` also contains inherited-pipe termination tests around lines 2645–2692 with explicit test-owned grandchild cleanup. AsyncIO cancellation can unblock a parent whose descendant retains a pipe while the descendant remains alive.

### Remaining design choices requiring proof

1. A public-API candidate needs group cleanup on every terminal path while leader identity is protected, including natural leader exit. The inspected API exposes termination status after run and keeps the termination monitor internal. An upstream always-run pre-reap cleanup contract or another fully scoped design could resolve this gap.
2. A defer inside the run body could call public `Execution.send` before scope exit. This is a plausible avenue, not a demonstrated equivalent. If stdout reaches EOF while the leader remains alive, unconditional group kill could change successful natural completion into a signal exit. EOF alone does not distinguish that case from actual leader termination. Output draining, error status and metadata/help exit-code behavior need proof before adopting this approach.
3. A signal after run returns would lose the ownership boundary. A second waitpid/competing reaper would race library ownership. Neither is an acceptable migration shortcut. A helper whose lifecycle continues to rely on the old POSIX monitor must be described as a hybrid deviation.
4. Model the candidate's scoped command channel for write/stop and shutdown before Execution/writer scope exit. Resolve spawn failure, cancellation-before-start and exactly-once terminal callbacks. Then run all proof obligations above, including rapid exit/repeated Stop and independent sentinel survival. PID reuse remains a reasoning obligation as well as a stress-test target.

The current OwnedProcess retains its atomic isolated spawn, waitid(WNOWAIT), same-group kill before waitpid, and clear-before-reap Stop boundary. Three existing process regressions were refreshed this stage and passed. They cover independent sentinel survival, leader exit with a descendant holding stdout, multi-MiB input to a non-reader, and no ongoing same-group file writes after cancellation. They do not prove every kernel scheduling/PID reuse scenario. Deliberately detached daemons remain outside cleanup coverage for the retained implementation.

**Review disposition remains pending.** Continued POSIX use is the proposed safety-preserving decision for this stage. Acceptance of the technical-plan deviation, the next public lifecycle design, and any upstream API request still require engineering review. Production migration has not been completed or waived.
