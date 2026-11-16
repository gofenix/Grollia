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
