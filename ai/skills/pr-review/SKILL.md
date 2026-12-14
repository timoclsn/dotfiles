---
name: pr-review
description: Review a PR checked out locally end to end, without changing it — brief the user on it, run a code review, verify each finding against the actual code, test the change end to end, and finish with a summary of what was done, what was found, and which comments are worth leaving on the PR. Read-only on the PR. Use when the user invokes `/pr-review` (optionally with a PR number or branch name and extra focus), or from `/session --review`.
argument-hint: "[PR number or branch (optional)] [code-review level (optional, default medium)] [--artifact]"
---

Review the change below, in this order. Don't edit the PR's code, commit, push, or post anything to GitHub: the output is a briefing and a list of suggested comments for the user to act on.

$ARGUMENTS

Read `--artifact` and a code-review level (`low` … `xhigh`) out of the arguments; the rest is the target and any focus the user wants. No target means the current branch's PR.

## Steps

1. **Brief.** Run the `pr-brief` skill on the target (pass `--artifact` on if given). Keep its terminal walkthrough as is. Its "Agent can test" and "You test" lists are only a starting point for step 4, and its ranked focus list tells you where to look hardest in step 3.

2. **Plan the end-to-end test and collect what it needs.** Aim to exercise the change the way a real user or consumer would, in the running system, not just through tests. Plan it to cover the changed behavior itself, the surrounding behavior it could break, and the edge cases from the brief's focus list. Be ambitious: the brief's "You test" items are candidates to move to the agent. Drive UIs in a browser or simulator, call real endpoints against a locally running app, seed and inspect local databases, run the app against local or containerized dependencies, and stub third parties where the real thing isn't reachable. First find out how the system under test actually authenticates and what it talks to (a local stack may still validate tokens against a shared environment), so the auth needs show up now and not halfway through the test. Then work out what that plan depends on that you don't have: tokens, env vars, seed data, accounts, services, devices. Ask the user for all of it in one go, before the long-running steps, so the session isn't stuck waiting later. A check stays with the user only when it needs real hardware, human judgment or access that can't be shared. Anything the user can't provide becomes "not tested" in the summary. If nothing is missing, don't ask.

3. **Code review, then check every finding.** Run the `code-review` skill on the target at the given level, `medium` by default. Don't take its findings on faith: open the cited code yourself and decide for each one whether it holds, using the surrounding code, callers and tests. Mark each as confirmed, dismissed (with the reason) or unclear. Only keep findings a real user could realistically run into.

4. **Test end to end.** Run the `proof` skill with the plan from step 2 as its focus: the changed behavior, the surrounding behavior that could regress, and anything a confirmed finding needs reproduced. Where the PR's behavior differs from the base, compare before (base branch) and after. Run the real system and show what you observed; green unit tests alone don't count. Anything that touches the PR's code stays local and uncommitted; discard it afterwards and leave the working tree as you found it.

5. **Summarize.** By now the brief is far up the scrollback, so open with a three-line recap: what the PR does, its risk meter from the brief, and the top focus items with `path:line`. Then give one short summary, without repeating the rest of the brief:
   - **Did:** the steps run and anything skipped or untested, with why.
   - **Found:** confirmed findings first, each with `path:line` and what goes wrong for a user; then dismissed ones in one line each with the reason.
   - **Proof:** what the end-to-end test showed, with the evidence, and what still needs the user's hands (from the brief's "You test" list).
   - **Left behind:** anything still running or created outside the PR's working tree (servers, containers, worktrees, databases, copied env files), each with the command that undoes it.
   - **Comments:** the numbered comments worth leaving in the PR review, each as its own small section, not as an ordered-list item: a heading with the number and `path:line` (e.g. `#### 1. path/to/file.ts:42`), then the one or two sentences of draft text below it as a markdown blockquote (`>`) at the top level. Don't nest the quote in a list, since the terminal then loses its indent. Only confirmed or unclear findings become comments; a dismissed finding never does. Split into "should" (confirmed bugs, risks) and "could" (questions, nits, suggestions). End by saying the user can post chosen ones with `/pr-comment`, e.g. `/pr-comment 1,3`.
