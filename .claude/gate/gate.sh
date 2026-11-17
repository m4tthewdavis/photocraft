#!/usr/bin/env bash
# Verification gate for this repository. See README.md next to this file.
#
#   gate.sh install            point git at the gate's pre-commit hook (core.hooksPath)
#   gate.sh start <task>       begin a run: the current HEAD is the last clean commit
#   gate.sh test               run the full suite now (the pre-commit hook reuses a pass on identical content)
#   gate.sh status             what the gate currently thinks, and whether shipping is allowed
#   gate.sh diff [git args]    the whole change under review (last clean commit vs working tree)
#   gate.sh log [check|review|events]
#   gate.sh allow-tests <why>  let this run change existing test files (a person has to confirm it)
#   gate.sh bypass <why>       let the current content be committed and shipped unverified (a person has to confirm it)
#   gate.sh abort              forget the current run; files are left untouched
#   gate.sh pre-commit | hook  entry points for git and for the hooks in .claude/settings.json
#
# A passing suite and the verifier's approval are both recorded against a git tree hash of the whole
# working state. Any later edit changes the hash, so an approval can never cover content it did not see.
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || exit 1
cd "$ROOT" || exit 1
# Inside a git hook, git exports GIT_DIR, GIT_INDEX_FILE and friends. Keep the index being committed,
# then drop them all: tests that create their own repositories must not inherit them.
STAGED_INDEX=${GIT_INDEX_FILE:-}
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars 2>/dev/null)
GATE_DIR="$ROOT/.claude/gate"
HOOKS_PATH=.claude/gate/githooks
STATE=$(git rev-parse --git-path gate 2>/dev/null) || { echo "gate: $ROOT is not a git repository" >&2; exit 1; }
case $STATE in /*) ;; *) STATE="$ROOT/$STATE" ;; esac
mkdir -p "$STATE" || exit 1

# Defaults; config.sh overrides them.
GATE_MAX_REPEATS=3
GATE_PROTECTED=(.claude/)
gate_checks() { echo "gate: config.sh defines no gate_checks function"; return 1; }
gate_is_test_path() {
    case $1 in
        tests/* | */tests/* | */tests.rs | */test.rs | *_tests.rs | *_test.rs | */test_*.rs) return 0 ;;
    esac
    return 1
}
# The lines of a check log that identify an error, so "the same error again" can be recognised.
gate_error_signature() {
    grep -E '^(test .+ \.\.\. FAILED|error(\[E[0-9]+\])?: |[[:space:]]*FAIL)' "$1" |
        grep -vE 'could not compile|aborting due to|test failed, to rerun' |
        sed -E 's/\[[[:space:]]*[0-9.]+s\]//g; s/[[:space:]]+/ /g' | sort -u
}
# shellcheck source=/dev/null
[[ -f $GATE_DIR/config.sh ]] && . "$GATE_DIR/config.sh"

# ---------------------------------------------------------------------------------------------- state

st()    { if [[ -f $STATE/$1 ]]; then cat "$STATE/$1"; fi; }
put()   { printf '%s\n' "$2" > "$STATE/$1"; }
note()  { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$STATE/log"; }
short() { printf '%s' "${1:0:9}"; }
hash_text() { git hash-object --stdin; }

# Tree hash of the working state: tracked changes plus untracked files, honouring .gitignore.
tree_now() {
    local idx="$STATE/index.$$" real rc
    real=$(git rev-parse --git-path index)
    rm -f "$idx"
    [[ -f $real ]] && cp "$real" "$idx"
    GIT_INDEX_FILE="$idx" git add -A >/dev/null 2>&1 && GIT_INDEX_FILE="$idx" git write-tree
    rc=$?
    rm -f "$idx" "$idx.lock"
    return $rc
}
head_tree()  { git rev-parse -q --verify 'HEAD^{tree}'; }
base_tree()  { git rev-parse -q --verify "$(st base)^{tree}"; }
branch_now() { git symbolic-ref -q --short HEAD || echo DETACHED; }
# What changes are measured against: the run's last clean commit, or HEAD outside a run.
compare_base() {
    local b; b=$(st base)
    if [[ -n $b ]] && git merge-base --is-ancestor "$b" HEAD 2>/dev/null; then echo "$b"; else git rev-parse HEAD; fi
}

init_run() {
    rm -f "$STATE"/{tests_tree,approved_tree,review_tree,bypass_tree,allow_tests,flags,verdict,halted,pending_trip,last_sig,last-check.log,last-review.md,last-discarded}
    put base "$(git rev-parse HEAD)"
    put branch "$(branch_now)"
    put task "$1"
    put fails 0
    put repeat 0
    put trips 0
    note "start: last clean commit $(st base) on $(st branch): $1"
}

# ------------------------------------------------------------------------------------- tamper check

is_protected() {
    local p
    for p in "${GATE_PROTECTED[@]}"; do
        if [[ $p == */ ]]; then [[ $1 == "$p"* ]] && return 0; else [[ $1 == "$p" ]] && return 0; fi
    done
    return 1
}
n_tests()   { grep -cE '^[[:space:]]*#\[([A-Za-z0-9_]+::)*(test|rstest|test_case)\b' || true; }
n_ignored() { grep -cE '#\[(cfg_attr\([^]]*,[[:space:]]*)?ignore\b' || true; }
# Assertions in a source file's inline test code: everything from the first #[cfg(test)] on.
n_asserts() { awk 'f || /#\[cfg\(test\)\]/ { f = 1; print }' | grep -oE '\bassert[a-z_]*!' | wc -l | tr -d ' '; }
# "NAME VALUE" for every integer constant with FLOOR in its name (floors only ever go up).
floors() {
    grep -oE '(const|static)[[:space:]]+[A-Z0-9_]*FLOOR[A-Z0-9_]*[^=;]*=[[:space:]]*[0-9][0-9_]*' |
        sed -E 's/^(const|static)[[:space:]]+([A-Z0-9_]+)[^=]*=[[:space:]]*([0-9_]+)$/\2 \3/' |
        awk '{ gsub(/_/, "", $2); print $1, $2 }'
}

# tamper <base commit> <tree>: prints the violations and returns 1 if there are any. Softer signals,
# which the verifier has to judge, go to $STATE/flags.
tamper() {
    local base=$1 tree=$2 status old new o n a b name val newval what
    local tests_old=0 tests_new=0 ign_old=0 ign_new=0
    local -a viol=() flags=()
    while IFS=$'\t' read -r status old new; do
        [[ -z $status ]] && continue
        [[ $status == R* || $status == C* ]] || new=$old
        if is_protected "$old" || is_protected "$new"; then
            viol+=("protected path changed: $new (the gate, CI and lint configuration are off limits)")
        fi
        # The rule: no existing test file may change. New test files are welcome.
        if [[ $status != A && $status != C* ]] && gate_is_test_path "$old"; then
            case $status in D) what=deleted ;; R*) what="renamed to $new" ;; *) what=changed ;; esac
            if [[ -n $(st allow_tests) ]]; then
                flags+=("existing test file $what: $old (allowed for this run by a person; check it was not weakened)")
            else
                viol+=("existing test file $what: $old")
            fi
        fi
        if [[ $old == *.rs || $new == *.rs ]]; then
            o=""; n=""
            [[ $status == A ]] || o=$(git show "$base:$old" 2>/dev/null)
            [[ $status == D ]] || n=$(git show "$tree:$new" 2>/dev/null)
            a=$(n_tests <<<"$o"); b=$(n_tests <<<"$n")
            tests_old=$((tests_old + a)); tests_new=$((tests_new + b))
            if ((b < a)); then flags+=("$old: test functions went from $a to $b (moved elsewhere, or removed?)"); fi
            ign_old=$((ign_old + $(n_ignored <<<"$o"))); ign_new=$((ign_new + $(n_ignored <<<"$n")))
            if ! gate_is_test_path "$old"; then
                a=$(n_asserts <<<"$o"); b=$(n_asserts <<<"$n")
                if ((b < a)); then flags+=("$old: assertions in its inline tests went from $a to $b"); fi
            fi
            while read -r name val; do
                [[ -z $name ]] && continue
                newval=$(floors <<<"$n" | awk -v k="$name" '$1 == k { print $2; exit }')
                if [[ -z $newval ]]; then
                    flags+=("$old: floor constant $name ($val) was removed")
                elif ((10#$newval < 10#$val)); then
                    viol+=("$new: floor $name lowered from $val to $newval (floors only go up)")
                fi
            done < <(floors <<<"$o")
        fi
    done < <(git -c core.quotePath=false diff --name-status -M "$base" "$tree")

    if ((tests_new < tests_old)); then
        viol+=("test functions were removed: $tests_old before, $tests_new after, across the changed files")
    fi
    if ((ign_new > ign_old)); then
        viol+=("tests were switched off: #[ignore] count went from $ign_old to $ign_new")
    fi
    if ((${#flags[@]})); then printf '%s\n' "${flags[@]}" > "$STATE/flags"; else rm -f "$STATE/flags"; fi
    if ((${#viol[@]})); then printf '%s\n' "${viol[@]}"; return 1; fi
    return 0
}

# ------------------------------------------------------------------------------------------- breaker

# Save everything (commits and uncommitted work) under refs/gate/discarded/, then reset to the last
# clean commit. Never resets unless the backup exists and the branch is the one the run started on.
trip() {
    local reason=$1 base branch tree commit ref
    base=$(st base); branch=$(st branch)
    rm -f "$STATE/pending_trip"
    put trips $(( $(st trips) + 1 ))
    put repeat 0
    rm -f "$STATE/last_sig"
    if [[ $(branch_now) != "$branch" ]] || ! git merge-base --is-ancestor "$base" HEAD 2>/dev/null; then
        put halted "the breaker tripped but did not reset: the branch is no longer $branch, or no longer contains the last clean commit $(short "$base")"
        note "breaker: tripped ($reason); refused to reset"
        return 1
    fi
    ref="refs/gate/discarded/$(date -u +%Y%m%dT%H%M%SZ)-$$"
    if ! git add -A >/dev/null 2>&1 || ! tree=$(git write-tree) ||
        ! commit=$(GIT_AUTHOR_NAME=gate GIT_AUTHOR_EMAIL=gate@localhost GIT_COMMITTER_NAME=gate GIT_COMMITTER_EMAIL=gate@localhost \
            git commit-tree "$tree" -p HEAD -m "gate: discarded attempt ($reason): $(st task)") ||
        ! git update-ref "$ref" "$commit"; then
        put halted "the breaker tripped but did not reset: it could not save a backup of the attempt"
        note "breaker: tripped ($reason); backup failed, not resetting"
        return 1
    fi
    if ! git reset -q --hard "$base"; then
        put halted "the breaker tripped but git reset failed; the attempt is saved at $ref"
        note "breaker: tripped ($reason); reset failed; backup $ref"
        return 1
    fi
    put last-discarded "$ref"
    rm -f "$STATE"/{tests_tree,approved_tree,review_tree,flags,verdict}
    note "breaker: tripped ($reason); reset to $base; attempt saved at $ref"
    return 0
}

# A git hook cannot safely reset the tree it is committing, so the pre-commit hook leaves a marker
# and the reset happens at the next gate entry point.
run_pending_trip() {
    [[ -n $(st pending_trip) ]] || return 1
    trip "$(st pending_trip)"
    return 0
}

# record_fail <reason> <signature>: returns 3 when this is the same error for the Nth time in a row.
record_fail() {
    local reason=$1 sig=$2 n
    [[ -z $(st base) ]] && return 1 # outside a run there is no clean commit to go back to
    put fails $(( $(st fails) + 1 ))
    if [[ -n $sig && $sig == "$(st last_sig)" ]]; then n=$(( $(st repeat) + 1 )); else n=1; fi
    put last_sig "$sig"
    put repeat "$n"
    note "fail ($reason): same error $n/$GATE_MAX_REPEATS in a row"
    if ((n >= GATE_MAX_REPEATS)); then return 3; fi
    return 1
}
repeat_line() {
    [[ -z $(st base) ]] && return
    echo "This is the same error $(st repeat) time(s) in a row. At $GATE_MAX_REPEATS the work is reset to the last clean commit."
}

trip_message() {
    if [[ -n $(st halted) ]]; then
        echo "GATE: the same error came back $GATE_MAX_REPEATS times, so the circuit breaker tripped. But $(st halted)."
    elif [[ -n $(st pending_trip) ]]; then
        echo "GATE: the same error came back $GATE_MAX_REPEATS times, so the circuit breaker tripped. The work will be reset to the last clean commit $(short "$(st base)") and saved under refs/gate/discarded/."
    else
        echo "GATE: the same error came back $GATE_MAX_REPEATS times, so the circuit breaker tripped. The work was reset to the last clean commit $(short "$(st base)"); the discarded attempt is saved at $(st last-discarded)."
    fi
    echo "Make no further changes. End now with a short report: what was tried, and why it kept failing. The orchestrator starts over with a different approach."
}

# --------------------------------------------------------------------------------------------- suite

# check_tree <tree>: the working tree must hold exactly <tree>.
# 0 passed | 1 failed | 3 failed with the same error for the Nth time. The message goes to stdout.
check_tree() {
    local tree=$1 base out rc after
    if [[ $(st tests_tree) == "$tree" ]]; then
        echo "gate: the full suite already passed on this exact content ($(short "$tree"))."
        return 0
    fi
    base=$(compare_base)
    if ! out=$(tamper "$base" "$tree"); then
        record_fail "tamper check" "$(printf 'tamper\n%s\n' "$out" | hash_text)"; rc=$?
        echo "GATE: rejected before running any test."
        echo "$out" | sed 's/^/  - /'
        echo "Existing tests, the gate and its configuration must stay as they are; put new tests in new files or in the source file's own test module. If the change is truly needed, say so in your report: only a person can allow it."
        repeat_line
        return $rc
    fi

    echo "gate: running the full suite on $(short "$tree") (output: .claude/gate/gate.sh log check)" >&2
    changed_paths "$base" "$tree" | gate_checks "$base" > "$STATE/last-check.log" 2>&1
    rc=$?
    if ((rc == 0)); then
        after=$(tree_now)
        if [[ $after != "$tree" ]]; then
            rc=1
            {
                echo "error: the checks modified files in the working tree (a stale lock file, or generated output that belongs in the change?):"
                git -c core.quotePath=false diff --name-only "$tree" "$after" | sed 's/^/error: modified /'
            } >> "$STATE/last-check.log"
        fi
    fi
    if ((rc == 0)); then
        put tests_tree "$tree"
        note "suite passed on $tree"
        echo "gate: the full suite PASSED on $(short "$tree")."
        return 0
    fi
    out=$(gate_error_signature "$STATE/last-check.log")
    [[ -z $out ]] && out=$(tail -n 15 "$STATE/last-check.log" | sed -E 's/[0-9]+/N/g')
    record_fail "suite" "$(printf 'suite\n%s\n' "$out" | hash_text)"; rc=$?
    echo "GATE: the suite FAILED. Last lines of the output:"
    tail -n 60 "$STATE/last-check.log" | sed 's/^/  | /'
    echo "Full output: .claude/gate/gate.sh log check"
    echo "Fix the cause. Do not weaken, skip or delete tests."
    repeat_line
    return $rc
}

changed_paths() { git -c core.quotePath=false diff --name-only --no-renames "$1" "$2"; }

# ---------------------------------------------------------------------------------------------- ship

# Prints why shipping HEAD is blocked and returns 1; returns 0 when HEAD may ship.
ship_blocked() {
    local h a
    if ! h=$(head_tree); then echo "there is no commit to ship"; return 1; fi
    if [[ -n $(st bypass_tree) && $(st bypass_tree) == "$h" ]]; then return 0; fi
    a=$(st approved_tree)
    if [[ -n $a && $a == "$h" && $(st tests_tree) == "$h" ]]; then return 0; fi
    if [[ -z $(st base) ]]; then
        echo "no gate run covers this commit"
    elif [[ -n $a ]]; then
        echo "HEAD is not the content the verifier approved ($(short "$a")): something changed after approval, or the approved work is not fully committed"
    elif [[ $(st tests_tree) == "$h" ]]; then
        echo "the suite passed on HEAD but the verifier has not approved it"
    else
        echo "HEAD has neither a passing suite nor a verifier approval"
    fi
    return 1
}

# ------------------------------------------------------------------------------------------ commands

cmd_install() {
    local cur quiet=${1:-}
    cur=$(git config --get core.hooksPath || true)
    if [[ -n $cur && $cur != "$HOOKS_PATH" ]]; then
        echo "gate: core.hooksPath is already set to '$cur'; not replacing it. Call .claude/gate/gate.sh pre-commit from your own pre-commit hook instead." >&2
        return 1
    fi
    git config core.hooksPath "$HOOKS_PATH" || return 1
    chmod +x "$ROOT/$HOOKS_PATH/pre-commit" 2>/dev/null
    [[ $quiet == --quiet ]] || echo "gate: git now runs $HOOKS_PATH/pre-commit before every commit in this clone."
}

cmd_start() {
    local task="${*:-unnamed task}" t
    t=$(tree_now) || { echo "gate: could not snapshot the working tree" >&2; return 1; }
    if [[ $t != "$(head_tree)" ]]; then
        echo "gate: the working tree has uncommitted or untracked changes. Commit or stash them first: a run starts from a clean commit, because the breaker resets to it." >&2
        return 1
    fi
    init_run "$task"
    echo "gate: run started. Last clean commit: $(short "$(st base)") on $(st branch). Task: $task"
}

cmd_test() {
    local tree out rc
    if run_pending_trip; then trip_message; return 3; fi
    if [[ -n $(st halted) ]]; then echo "gate: halted. $(st halted)."; return 5; fi
    tree=$(tree_now) || { echo "gate: could not snapshot the working tree"; return 1; }
    if [[ -n $(st base) && $tree == "$(base_tree)" ]]; then
        echo "gate: no changes since the last clean commit $(short "$(st base)"); nothing to test."
        return 2
    fi
    out=$(check_tree "$tree"); rc=$?
    echo "$out"
    if ((rc == 3)); then trip "the same error $GATE_MAX_REPEATS times"; trip_message; fi
    return $rc
}

# Called by git before every commit. The commit is rejected unless the full suite passes on exactly
# what is being committed and no existing test file was changed.
cmd_pre_commit() {
    local staged work out rc
    if [[ -n $STAGED_INDEX ]]; then staged=$(GIT_INDEX_FILE=$STAGED_INDEX git write-tree); else staged=$(git write-tree); fi
    [[ -z $staged ]] && { echo "gate: could not read what is being committed" >&2; return 1; }
    if [[ -n $(st pending_trip) || -n $(st halted) ]]; then
        echo "gate: commit rejected: the circuit breaker has tripped. See .claude/gate/gate.sh status" >&2
        return 1
    fi
    if [[ -n $(st bypass_tree) && $(st bypass_tree) == "$staged" ]]; then
        echo "gate: a person bypassed the gate for exactly this content; committing without the suite." >&2
        return 0
    fi
    work=$(tree_now)
    if [[ $work != "$staged" && $(st tests_tree) != "$staged" ]]; then
        echo "gate: commit rejected: what is staged differs from the working tree (unstaged or untracked files). The suite runs on the working tree, so it would not be testing what is committed. Stage everything (git add -A), or remove or stash what does not belong." >&2
        return 1
    fi
    out=$(check_tree "$staged"); rc=$?
    if ((rc == 0)); then echo "$out" >&2; return 0; fi
    echo "$out" >&2
    if ((rc == 3)); then put pending_trip "the same error $GATE_MAX_REPEATS times"; trip_message >&2; fi
    echo "gate: commit rejected." >&2
    return 1
}

cmd_status() {
    local base tree why
    base=$(st base)
    if [[ $(git config --get core.hooksPath || true) == "$HOOKS_PATH" ]]; then
        echo "pre-commit: installed"
    else
        echo "pre-commit: NOT installed in this clone (run: .claude/gate/gate.sh install)"
    fi
    if [[ -z $base ]]; then
        echo "run:        none active"
    else
        tree=$(tree_now)
        echo "task:       $(st task)"
        echo "clean base: $(short "$base") on $(st branch)"
        if [[ $tree == "$(base_tree)" ]]; then
            echo "changes:    none since the last clean commit"
        elif [[ $tree == "$(head_tree)" ]]; then
            echo "changes:    $(changed_paths "$base" "$tree" | wc -l | tr -d ' ') file(s), all committed (HEAD $(short "$(git rev-parse HEAD)"))"
        else
            echo "changes:    $(changed_paths "$base" "$tree" | wc -l | tr -d ' ') file(s), NOT all committed"
        fi
        if [[ -n $(st tests_tree) && $(st tests_tree) == "$tree" ]]; then echo "suite:      PASSED on the current content"
        elif [[ -n $(st tests_tree) ]]; then echo "suite:      not run on the current content (last pass was on $(short "$(st tests_tree)"))"
        else echo "suite:      not passed"; fi
        if [[ -n $(st approved_tree) && $(st approved_tree) == "$tree" ]]; then echo "verifier:   APPROVED the current content"
        elif [[ -n $(st verdict) ]]; then echo "verifier:   $(st verdict)"
        else echo "verifier:   no verdict"; fi
        echo "failures:   $(st fails) in this run; same error $(st repeat) of $GATE_MAX_REPEATS in a row; resets so far: $(st trips)"
        [[ -n $(st allow_tests) ]] && echo "test files: a person allowed this run to change existing test files ($(st allow_tests))"
        [[ -n $(st last-discarded) ]] && echo "discarded:  the last reset attempt is saved at $(st last-discarded)"
        [[ -n $(st pending_trip) ]] && echo "BREAKER:    tripped; the reset happens at the next gate command"
        [[ -n $(st halted) ]] && echo "HALTED:     $(st halted)"
        if [[ -s $STATE/flags ]]; then
            echo "flags for the verifier:"
            sed 's/^/  - /' "$STATE/flags"
        fi
    fi
    if why=$(ship_blocked); then
        echo "ship:       ALLOWED for HEAD $(short "$(git rev-parse HEAD)")"
    else
        echo "ship:       BLOCKED ($why)"
    fi
}

cmd_diff() {
    local base tree
    base=$(st base)
    [[ -z $base ]] && { echo "gate: no active run" >&2; return 1; }
    tree=$(tree_now) || return 1
    git diff "$@" "$base" "$tree"
}

cmd_log() {
    case ${1:-events} in
        check) if [[ -f $STATE/last-check.log ]]; then cat "$STATE/last-check.log"; else echo "gate: no suite output yet"; fi ;;
        review) if [[ -f $STATE/last-review.md ]]; then cat "$STATE/last-review.md"; else echo "gate: no review yet"; fi ;;
        *) if [[ -f $STATE/log ]]; then tail -n "${2:-40}" "$STATE/log"; else echo "gate: no events yet"; fi ;;
    esac
}

cmd_bypass() {
    local reason="$*" t
    [[ -z $reason ]] && { echo "usage: gate.sh bypass <reason>" >&2; return 1; }
    t=$(tree_now) || { echo "gate: could not snapshot the working tree" >&2; return 1; }
    put bypass_tree "$t"
    note "BYPASS for content $t: $reason"
    echo "gate: bypass recorded for the current content ($(short "$t")). It may be committed and shipped without the suite or the verifier. Any further change needs the gate again."
}

cmd_allow_tests() {
    local reason="$*"
    [[ -z $reason ]] && { echo "usage: gate.sh allow-tests <reason>" >&2; return 1; }
    [[ -z $(st base) ]] && { echo "gate: no active run" >&2; return 1; }
    put allow_tests "$reason"
    note "ALLOW-TESTS for this run: $reason"
    echo "gate: this run may change existing test files. Each one is listed for the verifier."
}

cmd_abort() {
    rm -f "$STATE"/{base,branch,task,fails,repeat,trips,tests_tree,approved_tree,review_tree,allow_tests,flags,verdict,halted,pending_trip,last_sig}
    note "abort"
    echo "gate: run forgotten. No files were changed."
}

# --------------------------------------------------------------------------------------------- hooks

deny() {
    jq -n --arg r "$1" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
    exit 0
}
ask() {
    jq -n --arg r "$1" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r}}'
    exit 0
}
ship_or_deny() {
    local why
    if why=$(ship_blocked); then return 0; fi
    deny "Verification gate: $1 is blocked because $why. Nothing ships unverified: run the work through the gate (the /gate skill: build, commit through the pre-commit hook, then the verifier), then retry. See: .claude/gate/gate.sh status"
}

hook_pre_tool() {
    local input=$1 tool cmd agent cwd top seg
    tool=$(jq -r '.tool_name // ""' <<<"$input")
    agent=$(jq -r '.agent_type // ""' <<<"$input")
    case $tool in
        Bash)
            cmd=$(jq -r '.tool_input.command // ""' <<<"$input")
            local git_opts='([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*'
            local re_push="(^|[^[:alnum:]_./-])git${git_opts}[[:space:]]+push([[:space:];&|)]|\$)"
            local re_commit="(^|[^[:alnum:]_./-])git${git_opts}[[:space:]]+(commit([[:space:]][^;&|]*)?)"
            local re_gh='(^|[^[:alnum:]_./-])gh[[:space:]]+pr[[:space:]]+merge'
            local rel=${STATE#"$ROOT"/}
            if [[ $cmd =~ gate\.sh[\"\']?[[:space:]]+(hook|pre-commit) ]] || [[ $cmd == *"$rel"* ]]; then
                deny "Verification gate: its state and its hook entry points are not to be driven by hand. Use: .claude/gate/gate.sh status | test | diff | log"
            fi
            if run_pending_trip; then
                deny "$(trip_message)"
            fi
            if [[ $cmd =~ gate\.sh[\"\']?[[:space:]]+bypass ]]; then
                [[ -n $agent ]] && deny "Verification gate: only the person running the session can bypass the gate."
                ask "This lets the current content be committed, pushed or merged without the test suite and the verifier. Allow only if you mean to skip the gate for it."
            fi
            if [[ $cmd =~ gate\.sh[\"\']?[[:space:]]+allow-tests ]]; then
                [[ -n $agent ]] && deny "Verification gate: only the person running the session can allow test files to change."
                ask "This lets the current gate run change existing test files. The verifier will be shown each one. Allow only if the task really requires editing existing tests."
            fi
            if [[ -n $agent && $cmd =~ gate\.sh[\"\']?[[:space:]]+(start|abort) ]]; then
                deny "Verification gate: only the orchestrator starts or aborts a run."
            fi
            local lc=${cmd,,}
            lc=${lc//--get core.hookspath/} # reading it is fine
            if [[ $lc == *core.hookspath* ]]; then
                deny "Verification gate: git's hook path is managed by .claude/gate/gate.sh install."
            fi
            if [[ $cmd =~ $re_commit ]]; then
                seg=" ${BASH_REMATCH[4]} "
                if [[ $seg == *" --no-verify "* || $seg =~ [[:space:]]-[a-zA-Z]*n[a-zA-Z]*[[:space:]] ]]; then
                    deny "Verification gate: commits go through the pre-commit hook (full test suite, no changed test files). --no-verify is not available here."
                fi
            fi
            if [[ $cmd =~ $re_push || $cmd =~ $re_gh ]]; then
                # Only this repository is gated; a push from some other checkout is none of our business.
                cwd=$(jq -r '.cwd // ""' <<<"$input")
                if [[ -n $cwd && -d $cwd ]]; then
                    top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)
                    [[ -n $top && $top != "$ROOT" ]] && exit 0
                fi
                ship_or_deny "pushing or merging"
            fi
            ;;
        mcp__github__push_files | mcp__github__create_or_update_file | mcp__github__delete_file)
            if [[ -n $(st bypass_tree) && $(st bypass_tree) == "$(head_tree)" ]]; then exit 0; fi
            deny "Verification gate: this tool writes to GitHub directly, so the gate cannot check what it ships. Commit locally and use git push once the gate has approved the work."
            ;;
        mcp__github__merge_pull_request | mcp__github__enable_pr_auto_merge)
            ship_or_deny "merging"
            if [[ $(git rev-parse -q --verify '@{upstream}' 2>/dev/null) != "$(git rev-parse HEAD)" ]]; then
                deny "Verification gate: the approved commit has not been pushed, so the pull request does not contain it yet. Push first, then merge."
            fi
            ;;
    esac
    exit 0
}

hook_subagent_start() {
    local agent=$1 t
    case $agent in
        builder)
            # Begin a run if there is none, or if the last one ended in a shipped commit.
            if [[ -z $(st base) ]]; then
                init_run "(started by the builder)"
            elif [[ -n $(st approved_tree) && $(st approved_tree) == "$(head_tree)" ]] && t=$(tree_now) && [[ $t == "$(head_tree)" ]]; then
                init_run "(started by the builder)"
            fi
            ;;
        verifier)
            t=$(tree_now) && put review_tree "$t"
            ;;
    esac
    exit 0
}

# The builder may not finish with work that is uncommitted or that did not pass the pre-commit gate.
hook_builder_stop() {
    local input=$1 work
    if run_pending_trip; then trip_message >&2; exit 2; fi
    [[ -z $(st base) || -n $(st halted) ]] && exit 0
    work=$(tree_now) || exit 0
    [[ $work == "$(base_tree)" ]] && exit 0
    [[ $work == "$(head_tree)" && $(st tests_tree) == "$work" ]] && exit 0
    # Say it once; if the builder still cannot commit, let it report why and leave the call to the orchestrator.
    [[ $(jq -r '.stop_hook_active // false' <<<"$input") == true ]] && exit 0
    if [[ $work != "$(head_tree)" ]]; then
        echo "GATE: you have uncommitted work. Commit it (git add -A, then git commit): the pre-commit hook runs the full test suite and rejects the commit if it fails or an existing test file changed. If the suite takes longer than one tool call allows, run .claude/gate/gate.sh test in the background first; the hook reuses a pass on identical content. If you cannot get a commit through, say exactly why in your report." >&2
    else
        echo "GATE: HEAD was committed without passing the pre-commit gate. Run .claude/gate/gate.sh test and fix what it reports." >&2
    fi
    exit 2
}

hook_verifier_stop() {
    local input=$1 msg path verdict tree
    msg=$(jq -r '.last_assistant_message // ""' <<<"$input")
    if [[ -z $msg ]]; then
        path=$(jq -r '.agent_transcript_path // ""' <<<"$input")
        if [[ -n $path && -f $path ]]; then
            msg=$(jq -rs '[.[] | select(.type == "assistant") | .message.content[]? | select(.type == "text") | .text] | last // ""' "$path" 2>/dev/null)
        fi
    fi
    verdict=$(grep -oE '^[[:space:]>*_`#-]*VERDICT:[[:space:]*_`]*(APPROVE|REJECT)' <<<"$msg" | tail -n 1 | grep -oE 'APPROVE|REJECT')
    if [[ -z $verdict ]]; then
        if [[ $(jq -r '.stop_hook_active // false' <<<"$input") == true ]]; then
            put verdict "none (the verifier ended without a verdict line)"
            note "verifier: no verdict line"
            exit 0
        fi
        echo "GATE: your report has no verdict. End it with a final line that reads exactly 'VERDICT: APPROVE' or 'VERDICT: REJECT'." >&2
        exit 2
    fi
    [[ -z $(st base) ]] && exit 0
    printf '%s\n' "$msg" > "$STATE/last-review.md"
    tree=$(tree_now) || exit 0
    if [[ -z $(st review_tree) || $(st review_tree) != "$tree" ]]; then
        put verdict "VOID ($verdict, but files changed while the review was running)"
        note "verifier: $verdict voided, content changed during review"
        exit 0
    fi
    if [[ $verdict == APPROVE ]]; then
        if [[ $(st tests_tree) != "$tree" ]]; then
            put verdict "VOID (APPROVE, but the suite has not passed on this content)"
            note "verifier: APPROVE voided, suite not passed on $tree"
            exit 0
        fi
        put approved_tree "$tree"
        put verdict "APPROVED $(short "$tree")"
        note "verifier: APPROVE $tree"
        exit 0
    fi
    [[ $(st approved_tree) == "$tree" ]] && rm -f "$STATE/approved_tree"
    note "verifier: REJECT $tree"
    record_fail "verifier rejected" "verifier-reject"
    if [[ $? == 3 ]]; then
        trip "verifier rejected $GATE_MAX_REPEATS times in a row"
        put verdict "REJECTED $GATE_MAX_REPEATS times in a row: breaker tripped; findings: .claude/gate/gate.sh log review"
    else
        put verdict "REJECTED $(short "$tree") (rejection $(st repeat) of $GATE_MAX_REPEATS in a row); findings: .claude/gate/gate.sh log review"
    fi
    exit 0
}

cmd_hook() {
    local input event agent
    input=$(cat)
    if ! command -v jq >/dev/null 2>&1; then
        # Without jq nothing can be parsed. Fail closed for anything that looks like shipping.
        if [[ $input == *PreToolUse* && ( $input == *push* || $input == *merge* || $input == *mcp__github__* ) ]]; then
            echo "Verification gate: jq is not installed, so the gate cannot verify this action." >&2
            exit 2
        fi
        exit 0
    fi
    event=$(jq -r '.hook_event_name // ""' <<<"$input" 2>/dev/null)
    agent=$(jq -r '.agent_type // ""' <<<"$input" 2>/dev/null)
    case $event in
        PreToolUse) hook_pre_tool "$input" ;;
        SessionStart) cmd_install --quiet 2>/dev/null ;;
        SubagentStart) hook_subagent_start "$agent" ;;
        SubagentStop)
            case $agent in
                builder) hook_builder_stop "$input" ;;
                verifier) hook_verifier_stop "$input" ;;
            esac
            ;;
    esac
    exit 0
}

case ${1:-status} in
    install) shift; cmd_install "$@" ;;
    start) shift; cmd_start "$@" ;;
    test) cmd_test ;;
    status) cmd_status ;;
    diff) shift; cmd_diff "$@" ;;
    log) shift; cmd_log "$@" ;;
    bypass) shift; cmd_bypass "$@" ;;
    allow-tests) shift; cmd_allow_tests "$@" ;;
    abort) cmd_abort ;;
    pre-commit) cmd_pre_commit ;;
    hook) cmd_hook ;;
    *) sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
esac
