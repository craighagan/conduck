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

## Task 1. Verify and commit the uncommitted code

**Goal.** The working tree has about 320 uncommitted changed lines in 14 files
(see `git status`). Prove they build and pass, then commit them.

**What the changes are.**
- `FeatureFlags.localAgentToolsEnabled` is now `true`. The owner directed this.
  Do not change it back.
- `ConversationDetailViewModel.swift`: a new `runForegroundToolTurn` path.
  On iPhone/iPad a turn with local tools runs on the foreground client
  (the background path cannot run the tool loop). Also `requestToolsEnabled`,
  `completeToolConsent`, and `resolveToolRegistry(ref:)`, which refuses tools
  for hosted gateways (`AgentToolRegistry.supportsLocalTools`).
- Smaller edits to `RemoteAgentClient`, `ToolLoop`, `AgentToolRegistry`,
  `WebSearchProvider`, `Constants`, `DebugFlags`, `ConversationThreadView`, and
  four test files.

**Steps.**
1. `git status -sb` and `git diff --stat`. Confirm the 14 modified files match
   the list above. If other files changed, stop and report.
2. Run the guard scripts (no Xcode needed). Each must exit 0:
   ```bash
   scripts/add-spdx-headers.sh --check
   scripts/check-storage-seam.sh
   python3 scripts/check-localizations.py
   scripts/check-folder-map.sh
   scripts/check-spec-cites.sh
   scripts/check-legal-copies.sh
   scripts/check-spec-size.sh
   ```
3. Build (see setup). Must print `1`.
4. Run these test classes: `AgentToolRegistryTests`, `ToolCallLoopTests`,
   `WebSearchToolTests`, `RemoteAgentToolLoopTests`,
   `ConversationsModelMigrationTests`, `LoggingPrivacyDriftGuardTests`.
   Find the exact class names with `grep -rn "class .*Tests\|struct .*Tests"`
   in those files.
5. Run the full iOS suite once, in the background, and read the log when it
   ends. It takes a long time.
   ```bash
   xcodebuild test -project Conduck/Conduck.xcodeproj -scheme Conduck \
     -destination "$DEST" $TIMEOUTS > /tmp/conduck-full.log 2>&1
   ```
6. Stage by exact path and commit:
   ```bash
   git add Conduck/Conduck/QA/DebugFlags.swift \
     Conduck/Conduck/Services/RemoteAgent/AgentToolRegistry.swift \
     Conduck/Conduck/Services/RemoteAgent/RemoteAgentClient.swift \
     Conduck/Conduck/Services/RemoteAgent/ToolLoop.swift \
     Conduck/Conduck/Services/WebSearch/WebSearchProvider.swift \
     Conduck/Conduck/Utilities/Constants.swift \
     Conduck/Conduck/Utilities/FeatureFlags.swift \
     Conduck/Conduck/ViewModels/ConversationDetailViewModel.swift \
     Conduck/Conduck/Views/Conversation/ConversationThreadView.swift \
     Conduck/ConduckTests/AgentTool/AgentToolRegistryTests.swift \
     Conduck/ConduckTests/AgentTool/ToolCallLoopTests.swift \
     Conduck/ConduckTests/AgentTool/WebSearchToolTests.swift \
     Conduck/ConduckTests/RemoteAgent/RemoteAgentToolLoopTests.swift
   git commit -s -m "feat(agent-tools): foreground tool turns on iOS, lane on"
   ```
   Leave `docs/agent-tools-handoff.md` and `.pi/` out of this commit.

**Verify.** Steps 2 to 5 all pass by the rules above (rule 3). Report the
`Executed N tests` line from the full run, and the number of skipped tests.
Skips are fine. Failures are not.

**Done when.** One new commit exists, `git status` shows only
`docs/agent-tools-handoff.md` modified and `.pi/` untracked, and the full-suite
log has `** TEST SUCCEEDED **`.

**Stop and report if.** Any guard fails, the build fails, or any test fails.
Include the failing test names. Do not commit.

---

## Task 2. Fix the stale status docs

**Goal.** Three docs still say the UI is "not started". It is committed. Make
the docs match the code. Docs only, no code.

**Steps.**
1. Confirm what is committed, by reading these commits:
   `git show --stat cbb78c1 caef224`. They added: per-chat toggle
   (`toolsEnabled`, Core Data model 25), settings master switch, first-use
   consent, transcript activity row, settings row in `PersonalAISettingsView`.
2. `docs/agent-tools-status.md`: change the "UI (not started)" section to say
   the six UI items are done except item 6 (ledger instrumentation), and list
   what is still open (Tasks 3 to 5 of this file). Update the snapshot date and
   the "Verification state" test counts to the numbers from Task 1's full run.
3. `docs/agent-tools-handoff.md` (already edited, uncommitted): change
   "Step 2 (UI) is not started" on line 3 to say it is committed, and delete
   the "What's left" list items 1 to 5. Keep item 6 (ledger).
4. `docs/agent-tools-plan.md`: in Phase 5, change `[ ]` to `[x]` for "Per-chat
   tool toggle..." (add "Done 2026-12-14 in cbb78c1 and caef224"). Leave the
   ledger box and every Phase 6 box unchecked.
5. `docs/voice-conversation-plan.md`: read it and `git show --stat 818371e`.
   If the voice UI described there is in that commit, change line 3 "Status"
   to say so. If you cannot tell, leave it and mention it in your report.

**Verify.**
```bash
scripts/check-spec-cites.sh && scripts/check-spec-size.sh
grep -n "not started" docs/agent-tools-status.md docs/agent-tools-handoff.md
```
The `grep` must print nothing.

**Done when.** One commit: `git add` the four docs by path, then
`git commit -s -m "docs: agent-tools status after UI landed"`.

**Stop and report if.** A doc says something the commits contradict and you
cannot tell which is right.

---

## Task 3. Record tool turns in the gateway attempt ledger (iOS)

**Goal.** The new `runForegroundToolTurn` in `ConversationDetailViewModel.swift`
writes no gateway attempt row. Its own doc comment says: "Tool turns on iOS
therefore have no attempt row yet." The rule (`agent-tools-spec-delta.md` §3):
a tool turn is **one dispatch, one content-free record**, however many hops it
takes. Hops are not retries.

**Read first.**
- `docs/agent-tools-spec-delta.md` §3.
- `Services/ConversationStore+GatewayAttempts.swift` and
  `Models/GatewayAttemptRecord.swift` (headers explain the ledger).
- How the macOS foreground send path in `ConversationDetailViewModel.swift`
  opens and closes an attempt row. Find it with
  `grep -n "TerminalAttemptObservation\|openAttempt\|beginAttempt\|GatewayAttempt" Conduck/Conduck/ViewModels/ConversationDetailViewModel.swift Conduck/Conduck/Services/ConversationStore*.swift`.

**Steps (test first).**
1. Write a failing test in `Conduck/ConduckTests/RemoteAgent/` (new file, with
   SPDX line and header). Use `MockURLProtocol` as `RemoteAgentToolLoopTests`
   does. Script a two-hop turn (first reply has a `tool_calls` entry, second
   reply is final text). Assert that exactly **one** attempt row exists for the
   turn, that it is closed with a success outcome, and that it holds no tool
   name, query, or reply text.
2. Run that one test class. It must **fail** for the right reason (zero rows).
   Paste the failure line in your report.
3. Change `runForegroundToolTurn` to open the row before the first hop and close
   it once after the loop ends, in the same way the macOS path does. On failure
   close it with the failure outcome the macOS path uses. Reuse existing store
   functions. Do not add a new ledger API unless nothing existing fits.
4. Add a second test: a turn whose second hop fails still yields exactly one
   row, closed as failed.
5. Remove the sentence "Tool turns on iOS therefore have no attempt row yet"
   from the doc comment. Keep the rest.

**Verify.**
- Both new tests pass.
- Re-run the Task 1 step 4 list. Also run the attempt-ledger test classes:
  `ls Conduck/ConduckTests | grep -i attempt` and run what you find.
- Build passes.
- `LoggingPrivacyDriftGuardTests` passes.

**Done when.** One commit: `feat(agent-tools): ledger row per tool turn`. Then
in `agent-tools-plan.md` check the Phase 5 "Ledger instrumentation" box and
delete this task from this file (separate `docs:` commit).

**Stop and report if.**
- The macOS path's attempt handling is not something you can mirror in roughly
  40 lines. Report what makes it hard.
- Making the test pass requires changing `GatewayAttemptRecord` fields or the
  Core Data model. That is a schema change and needs the owner.

---

## Task 4. Write the human verification checklist

**Goal.** There is no UI test target, so a person must check the UI. Write the
list. Docs only.

**Steps.** Create `docs/qa/agent-tools-verification.md`. Use the shape of
`docs/qa/scenarios.md` (read its first 60 lines). Each item has: where to
start, what to do, and what should be true. Cover at least:

1. Build the app to an iPhone simulator with `-ConduckQAMode` (see
   `docs/qa/qa-mode.md` for the arguments). Note that an unsigned simulator
   build cannot write the Keychain, so a stored gateway will not persist.
2. Per-chat sparkle toggle: absent for a hosted (OpenRouter) chat; present for
   a self-hosted or custom gateway chat; default off in a new chat.
3. Turning the toggle on for the first time shows the consent prompt. Cancel
   leaves tools off. Allow turns them on. The second chat does not re-prompt
   for an already-consented tool.
4. Settings > Personal AI: the master switch is present and defaults on.
   Turning it off makes new turns single-hop even where the chat toggle is on.
5. A message that makes the model search shows a transient "searched" activity
   row in the transcript, and that row is gone after the app is relaunched.
6. Cancel during a tool turn stops it and offers Try Again. Nothing re-sends
   by itself.
7. The Mac, Apple Watch, and CarPlay surfaces never advertise tools.
8. `generate_image` and `file_system` are **not** offered yet (Task 5).

Do not claim any item passed. The file is a list for a person.

**Verify.** `scripts/check-folder-map.sh && scripts/check-spec-size.sh` pass.

**Done when.** One commit: `docs: agent-tools human verification list`.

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
