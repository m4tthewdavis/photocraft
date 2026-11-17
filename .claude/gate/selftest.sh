#!/usr/bin/env bash
# Tests the gate itself. Builds a throwaway repository, installs the gate in it with a trivial
# "suite", and drives every path: real `git commit`s through the pre-commit hook, and the JSON the
# Claude Code hooks receive. Touches nothing in this repository.
#   .claude/gate/selftest.sh
set -u

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0

ok() { # ok <name> <command...>: passes when the command succeeds
    local name=$1; shift
    if "$@" >/dev/null 2>&1; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $name"; fi
}
has() { [[ $1 == *"$2"* ]]; }
eq() { [[ $1 == "$2" ]]; }
no() { ! "$@"; }

git init -q -b main "$TMP/repo"
git init -q --bare "$TMP/remote.git"
cd "$TMP/repo" || exit 1
git config user.name selftest; git config user.email selftest@localhost
git remote add origin "$TMP/remote.git"
mkdir -p .claude/gate src tests
cp "$SRC/gate.sh" .claude/gate/gate.sh
cp -r "$SRC/githooks" .claude/gate/githooks
chmod +x .claude/gate/githooks/pre-commit
# The "suite": passes when src/value says good. It counts its runs and records any git variables
# that leaked into it, both outside the repository.
cat > .claude/gate/config.sh <<EOF
GATE_MAX_REPEATS=3
GATE_PROTECTED=(.claude/ clippy.toml)
gate_checks() {
    cat >/dev/null
    echo run >> "$TMP/runs"
    env | grep -E '^GIT_(DIR|INDEX_FILE|WORK_TREE|PREFIX)=' > "$TMP/leaked"
    local v; v=\$(cat src/value)
    [[ \$v == good ]] && return 0
    echo "error: value is \$v"
    return 1
}
EOF
cat > src/lib.rs <<'EOF'
pub const PARITY_FLOOR: usize = 1_0;
pub fn answer() -> u32 { 42 }
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn answers() { assert_eq!(answer(), 42); assert!(answer() > 0); }
    #[test]
    fn floor() { assert!(PARITY_FLOOR >= 10); }
}
EOF
printf '#[test]\nfn it() { assert!(true); }\n' > tests/it.rs
echo good > src/value
echo x > clippy.toml
git add -A && git commit -qm base

G=.claude/gate/gate.sh
runs() { wc -l < "$TMP/runs" 2>/dev/null | tr -d ' ' || echo 0; }
event() { # event <SubagentStart|SubagentStop> <agent> [last message] [stop_hook_active]
    jq -n --arg e "$1" --arg a "$2" --arg m "${3:-}" --argjson s "${4:-false}" \
        '{hook_event_name: $e, agent_type: $a, last_assistant_message: $m, stop_hook_active: $s}' | $G hook
}
decision() { # decision <tool> <command> [agent]: prints allow-through | deny | ask
    jq -n --arg t "$1" --arg c "$2" --arg a "${3:-}" --arg cwd "$PWD" \
        '{hook_event_name: "PreToolUse", tool_name: $t, tool_input: {command: $c}, cwd: $cwd}
         + (if $a == "" then {} else {agent_type: $a} end)' | $G hook |
        jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null | grep . || echo allow-through
}
status() { $G status; }
commit() { git add -A && git commit -qm "${1:-work}"; }       # through the pre-commit hook
fresh() { git reset -q --hard "${1:-HEAD}"; git clean -qfd; $G abort >/dev/null; }
approve() { event SubagentStart verifier; event SubagentStop verifier $'Looks right.\n\nVERDICT: APPROVE'; }

# --- before the hook is installed, and with no run: nothing ships
ok "no run: push denied"                        eq "$(decision Bash 'git push -u origin main')" deny
ok "status: hook not installed"                 has "$(status)" "NOT installed"
ok "install"                                    $G install
ok "status: hook installed"                     has "$(status)" "pre-commit: installed"
ok "session start installs it too"              bash -c "git config --unset core.hooksPath; echo '{\"hook_event_name\":\"SessionStart\"}' | $G hook; [[ \$(git config core.hooksPath) == .claude/gate/githooks ]]"

# --- the pre-commit hook on its own (no run): the suite, and the test-file rule
echo bad > src/value
out=$(commit "broken" 2>&1); rc=$?
ok "failing suite rejects the commit"           no eq "$rc" 0
ok "the rejection shows the error"              has "$out" "error: value is bad"
ok "nothing was committed"                      eq "$(git log --oneline | wc -l | tr -d ' ')" 1
echo good > src/value; echo one > src/one.txt
ok "passing suite lets the commit through"      commit "one"
ok "the suite does not inherit git's variables" no test -s "$TMP/leaked"
echo two >> src/one.txt; echo stray > stray.txt; git add src/one.txt
out=$(git commit -qm "partial" 2>&1); rc=$?
ok "a commit that leaves files out is rejected" bash -c "[[ $rc != 0 ]] && [[ \"$out\" == *'differs from the working tree'* ]]"
rm stray.txt
ok "git commit -a works"                        git commit -qam "two"
printf '#[test]\nfn it() { assert!(1 == 1); }\n' > tests/it.rs
out=$(commit "edit a test" 2>&1); rc=$?
ok "changing an existing test file is rejected" bash -c "[[ $rc != 0 ]] && [[ \"$out\" == *'existing test file changed: tests/it.rs'* ]]"
git reset -q --hard
git mv tests/it.rs tests/renamed.rs
out=$(commit "rename a test" 2>&1)
ok "renaming a test file is rejected"           has "$out" "existing test file renamed"
git reset -q --hard
git rm -q tests/it.rs
out=$(commit "delete a test" 2>&1)
ok "deleting a test file is rejected"           has "$out" "existing test file deleted: tests/it.rs"
git reset -q --hard
printf '#[test]\nfn newer() { assert!(true); }\n' > tests/newer.rs
ok "adding a new test file is fine"             commit "new test file"
before=$(runs); echo three > src/three.txt
$G test >/dev/null 2>&1
ok "gate.sh test runs the suite once"           eq "$(runs)" "$((before + 1))"
ok "the commit then reuses that pass"           bash -c "git add -A && git commit -qm three && [[ \$(wc -l < '$TMP/runs') == $((before + 1)) ]]"

# --- a run: the builder must commit, and the suite must pass on the commit
echo junk > junk.txt
ok "start refuses a dirty tree"                 no $G start task
rm junk.txt
ok "start on a clean tree"                      $G start "add a feature"
event SubagentStart builder
echo "feature" > src/feature.txt
out=$(event SubagentStop builder 2>&1); rc=$?
ok "builder cannot finish uncommitted (exit 2)" bash -c "[[ $rc == 2 ]] && [[ \"$out\" == *'uncommitted work'* ]]"
event SubagentStop builder "" true 2>/dev/null
ok "but it is only told once"                   eq "$?" 0
commit "feature" 2>/dev/null
event SubagentStop builder 2>/dev/null
ok "committed and passing: builder may finish"  eq "$?" 0
ok "status: suite passed, all committed"        bash -c "$G status | grep -q 'PASSED on the current content' && $G status | grep -q 'all committed'"
ok "a passing suite alone does not open the gate" eq "$(decision Bash 'git push')" deny

# --- verifier: needs a verdict line; approval binds to the content
event SubagentStart verifier
event SubagentStop verifier "It seems fine." 2>/dev/null
ok "verifier without a verdict is sent back"    eq "$?" 2
event SubagentStop verifier $'No findings.\n\n**VERDICT: APPROVE**'
ok "status: approved"                           has "$(status)" "APPROVED the current content"
ok "approved and committed: push goes through"  eq "$(decision Bash 'git push -u origin main')" allow-through
ok "merge tool waits for the push"              eq "$(decision mcp__github__merge_pull_request '')" deny
git push -q -u origin main 2>/dev/null
ok "merge tool allowed after the push"          eq "$(decision mcp__github__merge_pull_request '')" allow-through
ok "direct GitHub writes are always refused"    eq "$(decision mcp__github__push_files '')" deny
echo "sneaky" >> src/feature.txt; commit "after approval" 2>/dev/null
ok "a commit after approval closes the gate"    eq "$(decision Bash 'cd . && git push')" deny
ok "git -C dir push is a push"                  eq "$(decision Bash "git -C $PWD push origin main")" deny
ok "gh pr merge is gated"                       eq "$(decision Bash 'gh pr merge 5 --squash')" deny
approve
ok "re-verified: open again"                    eq "$(decision Bash 'git push')" allow-through

# --- command rules
ok "a commit message saying push is not a push" eq "$(echo x > src/x; decision Bash 'git commit -m "push it later"'; rm src/x)" allow-through
ok "--no-verify is refused"                     eq "$(decision Bash 'git add -A && git commit --no-verify -m x')" deny
ok "-n is refused"                              eq "$(decision Bash 'git commit -n -m x')" deny
ok "-anm is refused"                            eq "$(decision Bash 'git commit -anm x')" deny
ok "an ordinary commit passes to git"           eq "$(decision Bash 'git commit -am "fix"')" allow-through
ok "grep -n after a commit is not --no-verify"  eq "$(decision Bash 'git commit -m x && grep -n foo bar')" allow-through
ok "hooksPath cannot be changed"                eq "$(decision Bash 'git -c core.hooksPath=/dev/null commit -m x')" deny
ok "nor unset"                                  eq "$(decision Bash 'git config --unset core.hooksPath')" deny
ok "reading hooksPath is fine"                  eq "$(decision Bash 'git config --get core.hooksPath')" allow-through
ok "hook entry point cannot be driven by hand"  eq "$(decision Bash "echo '{}' | $G hook")" deny
ok "nor the pre-commit entry point"             eq "$(decision Bash "$G pre-commit")" deny
ok "state directory cannot be touched by hand"  eq "$(decision Bash 'echo x > .git/gate/approved_tree')" deny
ok "subagents cannot start a run"               eq "$(decision Bash "$G start again" builder)" deny
ok "subagents cannot bypass"                    eq "$(decision Bash "$G bypass because" builder)" deny
ok "subagents cannot allow test changes"        eq "$(decision Bash "$G allow-tests because" builder)" deny
ok "a bypass asks the person"                   eq "$(decision Bash "$G bypass because")" ask
ok "allowing test changes asks the person"      eq "$(decision Bash "$G allow-tests because")" ask
ok "ordinary commands pass untouched"           eq "$(decision Bash 'cargo test -p photocraft-engine')" allow-through

# --- verdicts that must not count
fresh; $G start "second task" >/dev/null
event SubagentStart builder; echo more > src/more.txt; commit more 2>/dev/null
event SubagentStart verifier; echo changed-during-review >> src/more.txt
event SubagentStop verifier "VERDICT: APPROVE"
ok "an edit during review voids the verdict"    has "$(status)" "VOID"
event SubagentStart verifier; event SubagentStop verifier "VERDICT: APPROVE"
ok "approval without a passing suite is void"   has "$(status)" "suite has not passed"
event SubagentStop general-purpose "VERDICT: APPROVE"
ok "other agents cannot approve"                no has "$(status)" "APPROVED the current content"
commit more2 2>/dev/null
event SubagentStart verifier; event SubagentStop verifier $'src/more.txt:1 is wrong.\nVERDICT: REJECT'
ok "a rejection is recorded"                    has "$(status)" "REJECTED"
ok "the review text is kept"                    has "$($G log review)" "src/more.txt:1 is wrong"
ok "a rejected commit cannot ship"              eq "$(decision Bash 'git push')" deny

# --- tamper rules beyond the test files
fresh; $G start "tamper" >/dev/null
sed -i '/fn floor/d' src/lib.rs; sed -i '0,/#\[test\]/{/#\[test\]/d}' src/lib.rs
out=$(commit t 2>&1)
ok "removing an inline test is rejected"        has "$out" "test functions were removed"
git reset -q --hard
sed -i '0,/#\[test\]/s//#[test]\n    #[ignore]/' src/lib.rs
out=$(commit t 2>&1)
ok "adding #[ignore] is rejected"               has "$out" "switched off"
git reset -q --hard
sed -i 's/PARITY_FLOOR: usize = 1_0/PARITY_FLOOR: usize = 9/' src/lib.rs
out=$(commit t 2>&1)
ok "lowering a floor is rejected"               has "$out" "floor PARITY_FLOOR lowered from 10 to 9"
git reset -q --hard
echo "gate_checks() { return 0; }" >> .claude/gate/config.sh
out=$(commit t 2>&1)
ok "editing the gate is rejected"               has "$out" "protected path changed: .claude/gate/config.sh"
git reset -q --hard
ok "four different errors do not trip the breaker" bash -c "$G status | grep -q 'resets so far: 0' && $G status | grep -q 'same error 1 of 3'"
sed -i 's/PARITY_FLOOR: usize = 1_0/PARITY_FLOOR: usize = 11/' src/lib.rs
sed -i 's/ assert!(answer() > 0);//' src/lib.rs
ok "raising a floor passes"                     commit "raise floor"
ok "fewer inline assertions are flagged"        has "$(status)" "src/lib.rs: assertions in its inline tests went from 3 to 2"

# --- a person can allow one run to change test files
fresh; $G start "needs a test change" >/dev/null
printf '#[test]\nfn it() { assert!(2 > 1); }\n' > tests/it.rs
ok "blocked without permission"                 no commit t
$G allow-tests "the behaviour under test changed" >/dev/null
ok "allowed with permission"                    commit t
ok "and the verifier is told"                   has "$(status)" "existing test file changed: tests/it.rs (allowed"

# --- breaker: the same error three times resets to the last clean commit and keeps a backup
fresh; $G start "doomed" >/dev/null
START=$(git rev-parse HEAD)
event SubagentStart builder
echo "kept work" > src/keep.txt; commit "a good first commit" 2>/dev/null
echo bad > src/value; echo "attempt" > src/attempt.txt
commit a1 2>/dev/null
echo worse > src/value
commit a2 2>/dev/null                       # a different error: the count starts again
echo bad > src/value
commit a3 2>/dev/null; commit a4 2>/dev/null
ok "two in a row is not three"                  bash -c "$G status | grep -q 'same error 2 of 3' && [[ -e src/attempt.txt ]]"
echo "attempt 3" > src/attempt.txt          # a different edit, the same error
out=$(commit a5 2>&1)
ok "third time: the hook announces the breaker" has "$out" "circuit breaker tripped"
ok "the reset waits until git has finished"     bash -c "[[ -e src/attempt.txt ]] && $G status | grep -q 'BREAKER'"
ok "no commit gets through meanwhile"           no commit a6
out=$(jq -n '{hook_event_name: "PreToolUse", tool_name: "Bash", tool_input: {command: "ls"}, agent_type: "builder"}' | $G hook | jq -r '.hookSpecificOutput.permissionDecisionReason')
ok "the next command performs the reset"        has "$out" "was reset to the last clean commit"
ok "HEAD is back at the last clean commit"      eq "$(git rev-parse HEAD)" "$START"
ok "the tracked file is restored"               eq "$(cat src/value)" good
ok "new files are gone"                         no test -e src/attempt.txt
ok "the working tree is clean"                  eq "$(git status --porcelain)" ""
REF=$(git for-each-ref --format='%(refname)' refs/gate/discarded | tail -n 1)
ok "the attempt is saved"                       eq "$(git show "$REF:src/attempt.txt")" "attempt 3"
ok "including the builder's commit"             eq "$(git show "$REF:src/keep.txt")" "kept work"
event SubagentStop builder 2>/dev/null
ok "after the reset the builder may finish"     eq "$?" 0
ok "status counts the reset"                    has "$(status)" "resets so far: 1"

# --- the same through gate.sh test, and through three rejections in a row
echo bad > src/value
$G test >/dev/null 2>&1; $G test >/dev/null 2>&1; out=$($G test 2>/dev/null)
ok "gate.sh test trips and resets at once"      bash -c "[[ \"$out\" == *'circuit breaker tripped'* ]] && [[ \$(cat src/value) == good ]]"
for i in 1 2 3; do
    echo "try $i" > src/try.txt; commit "try $i" 2>/dev/null
    event SubagentStart verifier; event SubagentStop verifier $'Still wrong.\nVERDICT: REJECT' >/dev/null
done
ok "three rejections in a row reset too"        bash -c "[[ ! -e src/try.txt ]] && $G status | grep -q 'resets so far: 3'"

# --- the breaker refuses to reset on the wrong branch
fresh; $G start "moved" >/dev/null
git checkout -q -b elsewhere; echo bad > src/value
$G test >/dev/null 2>&1; $G test >/dev/null 2>&1; $G test >/dev/null 2>&1
ok "wrong branch: no reset, changes kept"       eq "$(cat src/value)" bad
ok "wrong branch: the run is halted"            has "$(status)" "HALTED"
git checkout -q src/value; git checkout -q main; git branch -qD elsewhere; fresh

# --- a bypass covers exactly one state of the tree
echo bad > src/value; echo hotfix > src/hotfix.txt
ok "an unverifiable change is blocked"          no commit hotfix
before=$(runs)
$G bypass "the user asked to skip the gate for this hotfix" >/dev/null
ok "bypassed content commits without the suite" bash -c "git add -A && git commit -qm hotfix && [[ \$(wc -l < '$TMP/runs') == $before ]]"
ok "and may ship"                               eq "$(decision Bash 'git push')" allow-through
echo more >> src/hotfix.txt
ok "the next change needs the gate again"       no commit more
ok "the bypass is logged"                       has "$($G log events)" "BYPASS"

echo "gate self-test: $pass passed, $fail failed"
((fail == 0))
