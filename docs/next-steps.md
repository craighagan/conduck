# Next steps

Snapshot: **2026-12-14**, branch `main`, 13 commits ahead of `origin/main`
(unpushed). The only active workstream is the on-device agent tools lane.
Design and phase gates: [`agent-tools-plan.md`](agent-tools-plan.md). Decision
record: [`agent-tools-spec-delta.md`](agent-tools-spec-delta.md).

This file is the single list of what is outstanding. When a task is done,
delete it. Do not turn this into a history.

It is written to be followed by an AI agent one task at a time. Every task has
the same parts: **Goal**, **Steps**, **Verify**, **Done when**, and **Stop and
report if**. Do the tasks in order. Do not start a task before the previous one
is done.

## Rules for every task

1. **Never push.** No `git push`, ever. No `git reset --hard`, `git clean`,
   force operations, or `git add -A` / `git add .`. Stage files by exact path.
2. **Commit with `git commit -s`** (the `Signed-off-by` trailer is required).
   Message style follows the log: `feat(agent-tools): short subject`,
   `docs: short subject`, `fix(agent-tools): ...`. Subject at most 50
   characters, imperative.
3. **Read the log, not the exit code.** `xcodebuild` can exit 0 when tests did
   not run. A test run passed only if the log contains both
   `** TEST SUCCEEDED **` and `Executed N tests, with 0 failures`. A build
   passed only if the log contains `** BUILD SUCCEEDED **`. Never use `-quiet`.
4. **Write build output to a file** and search it. Do not print it whole:
   `... > /tmp/conduck-build.log 2>&1`, then `grep` or `tail`.
5. **Every new `.swift` file** starts with `// SPDX-License-Identifier: Apache-2.0`
   on line 1, then a header comment saying what the file is for and why. Copy
   the shape of `Services/RemoteAgent/AgentToolRegistry.swift`.
6. **Never log** file names, URLs, search text, prompts, or tool arguments, at
   any level. `LoggingPrivacyDriftGuardTests` scans the source for this.
7. **Do not edit** `docs/ai-context/spec.md` or
   `docs/ai-context/project-structure.md` unless a task says so.
8. **If a step fails and you do not understand why, stop.** Write down the
   command, the last 30 lines of the log, and what you tried. Do not guess,
   disable a test, or edit a test to make it pass. A failing test is a finding.
9. **Do not do work that is not in your task.** Note it at the end of your
   report instead.
10. **No UI claims.** There is no UI test target. Never write "the screen works".
    Hand back a list of what a person should open and what should be true.

## One-time setup (do before Task 1)

Run from the repository root `/Users/hagan/conduck`.

```bash
xcrun simctl list devices available | grep -E "iPhone|Watch"
```

Pick one iPhone line and copy its UDID (the value in parentheses). Call it
`$IPHONE`. At the time of writing, `iPhone 16` is
`EE7C96C0-FDAD-4224-8BA0-0D735AD80276`, but device lists change, so re-check.
No watchOS simulator was listed. If none is listed, skip every watch command
and say so in your report.

Every test or build command below uses these flags. Substitute your UDID:

```bash
DEST="platform=iOS Simulator,id=$IPHONE"
TIMEOUTS="-test-timeouts-enabled YES -default-test-execution-time-allowance 120 -maximum-test-execution-time-allowance 120"
```

Build:

```bash
xcodebuild build -project Conduck/Conduck.xcodeproj -scheme Conduck \
  -destination "$DEST" > /tmp/conduck-build.log 2>&1
grep -c "BUILD SUCCEEDED" /tmp/conduck-build.log   # must print 1
```

Run chosen test classes (replace the class names):

```bash
xcodebuild test -project Conduck/Conduck.xcodeproj -scheme Conduck \
  -destination "$DEST" $TIMEOUTS \
  -only-testing:ConduckTests/AgentToolRegistryTests \
  -only-testing:ConduckTests/RemoteAgentToolLoopTests \
  > /tmp/conduck-test.log 2>&1
grep -E "TEST SUCCEEDED|TEST FAILED|Executed [0-9]+ tests" /tmp/conduck-test.log | tail -5
```

To find a class name, open the test file and copy the name after
`final class` / `struct` (for Swift Testing files, the `@Suite` type name).

If a test run is slow, it moves to a background job. Read the log file when it
finishes. Do not start a second test run while one is going.

---

## Task 5. Do not start without the owner

These need an owner decision. An AI agent must not begin them. If asked to,
ask the owner the question in each item.

- **Register `file_system` in `AgentToolRegistry.current()`.** It lets a model
  write files. Which roots should it reach (app container only, or
  user-picked folders)? The picker and security-scoped bookmarks are not built.
  Per `spec-delta` this is a boundary change.
- **Wire `generate_image` to `ImagePlayground`.** It cannot be tested on a
  simulator and needs a device with Apple Intelligence.
- **Merge the spec delta into `spec.md`.** `spec.md` has two rules against
  adding text and a size guard. The owner decides what, if anything, goes in.
- **Open the Phase 0 issue.** GitHub issues are disabled on the repo.
- **Push the 13 local commits.**
- **Add a CHANGELOG entry.** Only when a build is cut and tagged.
- **`UsageGatewayDetailView.swift:36` TODO** (fold two helper sets together):
  unrelated to this workstream.

---

## Task 6. Small cleanup

1. `.pi/` is untracked and holds only an MCP adapter config. Ask the owner
   whether to ignore it. If yes, add the line `.pi/` to `.gitignore` and run
   `git status` to confirm it disappears. Commit: `chore: ignore .pi`.

## Final check when Tasks 1 to 4 are done

```bash
git status -sb          # clean, except possibly .pi/
git log --oneline -n 8  # one commit per task, all signed off
git log -n 8 --format=%B | grep -c "Signed-off-by"   # equals number of commits shown
```

Report: the commits made, the `Executed N tests, with 0 failures` line from the
last full run, and anything you noticed but did not do.
