# Verification gate

How Claude Code sessions in this repository get a change from "asked for" to "merged": one
orchestrator runs a plan, build, test, verify loop, and nothing ships unverified.

```text
              orchestrator                Fable 5.2: runs the loop (/gate)
                   |
              plan + build                builder subagent: Opus 5.5, high effort
                   |
     +-------------+-------------+
     |             |             |
 pre-commit     verifier      breaker
     |             |             |
 full test     reads the     same error
 suite; no     diff cold:    3 times: reset
 failing or    Opus 5.5      to the last
 edited tests  (medium)      clean commit,
     |         must approve  start over
     +-------------+-------------+
                   |
          merge only if the gate
               says yes
```

## The parts

| Part | Where | What it does |
|---|---|---|
| Orchestrator | `.claude/skills/gate/SKILL.md` (`model: fable`) | The loop: start, plan and build, test, verify, merge. Run it with `/gate <task>`. |
| Builder | `.claude/agents/builder.md` (`model: opus`, `effort: high`) | Plans the change, builds it, commits it. |
| Pre-commit hook | `.claude/gate/githooks/pre-commit`, installed by `gate.sh install` | Runs the full test suite on exactly what is being committed. Rejects the commit if the suite fails or an existing test file changed. |
| Verifier | `.claude/agents/verifier.md` (`model: opus`, `effort: medium`) | Reads the whole diff cold, read-only. A `SubagentStop` hook records its `VERDICT:` line. |
| Breaker | `gate.sh` | The same error three times in a row resets the work to the last clean commit; the orchestrator starts over with a different approach. |
| Merge gate | `PreToolUse` hooks in `.claude/settings.json` | `git push`, `gh pr merge` and the GitHub merge and write tools are refused unless HEAD is exactly the content that passed the suite and that the verifier approved. |

## The pre-commit hook

It is a normal git hook, so it applies to every commit made in a clone where it is installed, by
Claude or by a person. Claude Code sessions install it when they start (`SessionStart` hook); in
your own clone run `.claude/gate/gate.sh install` if you want it, and `git commit --no-verify` skips
it (Claude is not allowed to use that flag here).

On each commit it:

1. Refuses a commit that leaves working-tree files out: the suite runs on the working tree, so
   everything in it has to be in the commit (or be stashed, removed or ignored).
2. Rejects the commit if **an existing test file was changed, renamed or deleted**. Test files are
   anything under a `tests/` directory and files named `tests.rs`, `*_test.rs`, `*_tests.rs` or
   `test_*.rs` (`gate_is_test_path` in `config.sh`). New test files are fine. Tests that live inline
   in a source file's `#[cfg(test)]` module cannot be covered by a file rule, so three more rules
   cover them: fewer `#[test]` functions than before, more `#[ignore]` than before, or a lowered
   `*FLOOR*` constant all reject the commit.
3. Rejects a change to a protected path (`GATE_PROTECTED`: the gate itself, CI workflows, lint policy).
4. Runs the full suite (`gate_checks` in `config.sh`): `cargo xtask test`, which is every workspace
   test plus the doctests, then clippy with `-D warnings` on the touched crates and
   `cargo xtask layers`. Any failure rejects the commit.

The suite runs with `CARGO_INCREMENTAL=0`, and `.claude/settings.json` sets the same for every
command Claude runs, so the builder's own cargo runs share one build cache with the hook. With
incremental data the cache is about 29 GB, which fills a cloud session's disk; a full disk then
fails tests for reasons unrelated to the change, and the breaker would count those failures.

A pass is recorded against the content's hash. Committing identical content again, or committing
right after `.claude/gate/gate.sh test` passed, reuses that pass instead of running the suite twice.
That matters because the suite can outlast the ten minutes one Claude tool call may take: the builder
runs `gate.sh test` in the background, then commits.

Inside a gate run, changes are measured against the run's last clean commit, so a test file added
in one commit of the run may still be edited in the next.

## How approval is bound to content

A passing suite and the verifier's approval are both recorded against a git tree hash of the whole
working state (tracked changes and untracked files, `.gitignore` honoured). Shipping is allowed only
when the tree of HEAD equals the tree that passed the suite and the tree the verifier approved. Edit
one byte after approval and the hashes differ, so the gate closes again.

The verifier's verdict is void if any file changed while it was reviewing, or if the suite had not
passed on the content it looked at. Softer signals the gate cannot judge (fewer assertions in a
file's inline tests, tests that moved between files, a test file a person allowed to change) are
listed as flags, and the verifier must find a convincing reason for each or reject.

## The breaker

Every failure gets a signature: for the suite, the failing test names and compiler or clippy error
lines (`gate_error_signature`); for a tamper rejection, the violations; for the verifier, the fact
of a rejection. The same signature three times in a row trips the breaker. A different error starts
the count again.

Before it resets, the breaker commits everything (commits made during the run and uncommitted
files) to `refs/gate/discarded/<time>`, so a reset never loses work:

```sh
git for-each-ref refs/gate/discarded
git diff HEAD refs/gate/discarded/<name>
git checkout refs/gate/discarded/<name> -- .
```

It refuses to reset, and halts the run instead, if the branch changed during the run, the last
clean commit is no longer an ancestor of HEAD, or the backup could not be written. When the third
failure happens inside `git commit`, the reset is deferred until git has finished and runs at the
next gate command.

## Commands

```sh
.claude/gate/gate.sh install             # point git at the pre-commit hook in this clone
.claude/gate/gate.sh start "<task>"      # begin a run; HEAD is the last clean commit
.claude/gate/gate.sh status              # suite, verdict, repeat count, whether shipping is allowed
.claude/gate/gate.sh test                # run the full suite now
.claude/gate/gate.sh diff [git args]     # the change under review
.claude/gate/gate.sh log [check|review|events]
.claude/gate/gate.sh allow-tests "<why>" # let this run change existing test files; a person confirms
.claude/gate/gate.sh bypass "<why>"      # let the current content ship unverified; a person confirms
.claude/gate/gate.sh abort               # forget the run; touches no files
.claude/gate/selftest.sh                 # test the gate itself in a throwaway repository
```

State lives in `.git/gate/`, so it is never committed and survives a reset.

## Changing the gate

Edit `config.sh` for what the suite runs, which paths are test files, which paths are protected and
how many repeats trip the breaker. Because `.claude/` is protected, a change to the gate cannot pass
through the gate: a person ships it, by committing and pushing from their own terminal or by
approving a `bypass`. Run `selftest.sh` after editing.

## Limits

- This guards against careless or corner-cutting work, not against a model that sets out to defeat
  it: an agent with a shell can still reach `.git/gate/` by other means. Treat a bypass or a state
  edit that nobody asked for as a serious finding.
- The merge gate, the verifier and the breaker apply to Claude Code only. The pre-commit hook
  applies to anyone in a clone where it is installed.
- The merge gate checks the local HEAD. It cannot see what a pull request on GitHub contains beyond
  requiring that the approved commit has been pushed.
- If `gate.sh` cannot run at all (a syntax error, no `bash`), the shell hook fails open so that a
  broken gate does not lock every session out of its shell; the GitHub merge and write tools fail
  closed.
- Pulling in upstream changes (a merge commit) produces content no run has verified, including
  upstream's own test changes. Start the next run after the merge; shipping the merge itself needs
  a `bypass`.
