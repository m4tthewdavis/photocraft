---
name: gate
description: Run a coding task through the verification gate. The orchestrator runs a plan, build, test, verify loop; a builder subagent (Opus, high effort) plans and builds; a git pre-commit hook runs the full test suite and rejects failing commits or changed test files; a verifier subagent (Opus, medium effort) reads the diff cold and must approve before merge; the same error three times resets to the last clean commit. Use for any code change that will be pushed or merged from this repository, when the user says "through the gate" or runs /gate, or when a commit or push was blocked by the gate.
argument-hint: <task to build>
model: fable
---

# Verification gate

You are the orchestrator. You run the loop below; you do not write the change yourself. Running this
skill is the user's request to use the `builder` and `verifier` subagents.

The task: $ARGUMENTS

The gate is enforced by hooks, not by these instructions. A passing suite and the verifier's approval
are recorded against a hash of the whole working tree, so any edit after approval (yours included)
voids it. `git push` and the GitHub merge tools are refused until HEAD is exactly the approved content.

## The loop

1. **Start.** The working tree must be clean. Run `.claude/gate/gate.sh start "<one-line task>"`.
   The current HEAD becomes the last clean commit, the one the breaker resets to.
   (`.claude/gate/gate.sh status` should say `pre-commit: installed`; if not, run
   `.claude/gate/gate.sh install`.)

2. **Plan and build.** Spawn the `builder` agent, in the foreground, with the task, the acceptance
   criteria, the relevant files or docs, and (on a retry) the previous findings in full. It plans,
   builds and commits.

3. **Test.** This happens inside the builder's commit: the pre-commit hook runs the full suite and
   rejects the commit if it fails or an existing test file was changed. The builder fixes and
   commits again. After every agent returns, run `.claude/gate/gate.sh status` and believe it over
   what the agent reported.
   - *Suite passed on the current content, all committed*: go to step 4.
   - *Not all committed, or suite not passed*: the builder could not get a commit through. Read its
     report and `.claude/gate/gate.sh log check`. Send a builder back with what is missing, or, if it
     says an existing test must change, ask the user (see Rules).
   - *Resets went up and the tree is back at the clean commit*: the same error came back three
     times and the breaker reset the work. **Start over**: work out from the builder's report and
     `.claude/gate/gate.sh log` why that approach kept hitting the same wall, and spawn a new
     builder with a different plan and those lessons. After a second reset, stop and tell the user
     what was tried and where it gets stuck.
   - *Halted*: the breaker could not reset safely. Stop and tell the user what the status says.

4. **Verify.** Spawn the `verifier` agent, in the foreground, with only the original task and
   acceptance criteria as the user gave them. It reads the diff cold: do not summarise the change
   for it, do not pass on the builder's report, and do not argue the builder's case. A hook records
   its verdict.

5. **Act on the verdict** (`.claude/gate/gate.sh status`; `.claude/gate/gate.sh log review` has the
   full findings).
   - *Approved*: go to step 6.
   - *Rejected*: send the findings, verbatim, to a builder, and return to step 3. Three rejections
     in a row count as the same error and reset the work.
   - *Void or no verdict*: something changed during the review. Fix the cause, then verify again.

6. **Merge.** Confirm `.claude/gate/gate.sh status` says `ship: ALLOWED`, then push or merge as the
   user asked, following the repository's and the session's rules for branches and pull requests.
   If it is still blocked, HEAD differs from what was approved: find out why instead of working
   around it.

7. **Report** to the user: what was built, what the suite ran, the verifier's verdict and any
   optional findings it left, how many attempts and resets it took, and what shipped where.

## Rules

- Do not edit the change yourself, not even a small fix after approval. Send it back through the
  builder; the hash would no longer match anyway.
- Do not weaken the gate to get through it: no edits to `.claude/`, no `--no-verify`, no driving its
  state by hand.
- Existing test files may not change. If a task truly requires it, tell the user which file and why,
  and only if they agree run `.claude/gate/gate.sh allow-tests "<reason>"`. They are asked to
  confirm, and the verifier is shown every test file that changed.
- `.claude/gate/gate.sh bypass "<reason>"` lets the current content be committed and shipped
  unverified. Use it only when the user, in their own words in this conversation, asks to skip the
  gate for it. Being blocked, being in a hurry, or a change looking trivial is not a reason.
- A reset never loses work: the breaker saves the attempt under `refs/gate/discarded/` first.
- One builder at a time. The gate tracks one working tree.
- The full suite is slow. Give the builder room, and do not start a second run to save time.
