# Sourced by gate.sh: what is specific to this repository.
# shellcheck shell=bash

# How many times in a row the same error may come back before the breaker resets the work to the
# last clean commit.
GATE_MAX_REPEATS=3

# Paths a gated change may not touch. A trailing slash means the whole directory.
# The gate itself, CI (AGENTS.md: no CI changes in a feature or fix PR) and the lint policy.
GATE_PROTECTED=(.claude/ .github/workflows/ clippy.toml .config/nextest.toml)

# Which paths are test files. Existing ones may not be changed, renamed or deleted by a commit;
# new ones may be added. Inline `#[cfg(test)]` modules live in source files and are covered by the
# test-count, #[ignore] and floor rules instead.
gate_is_test_path() {
    case $1 in
        tests/* | */tests/* | */tests.rs | */test.rs | *_tests.rs | *_test.rs | */test_*.rs) return 0 ;;
    esac
    return 1
}

# gate_checks <base commit>: changed paths, one per line, on stdin; cwd is the repository root.
# Exit 0 means the commit may go ahead. Everything printed is kept for `gate.sh log check`.
#
# The full test suite is the repository's own definition of it: `cargo xtask test`, which runs every
# workspace test (lib, bins, integration) and then the doctests. Clippy on the touched crates and the
# layering check follow, because AGENTS.md section 5 makes them part of "done" and both are quick
# once the tests have compiled.
gate_checks() {
    local path dir name workspace=0
    local -A touched=()
    while IFS= read -r path; do
        case $path in
            Cargo.toml | Cargo.lock | .cargo/* | rust-toolchain*) workspace=1; continue ;;
        esac
        dir=$(dirname "$path")
        while [[ $dir != . && $dir != / ]]; do
            if [[ -f $dir/Cargo.toml ]]; then
                name=$(awk '/^\[package\]/ { p = 1; next } /^\[/ { p = 0 }
                            p && /^name[[:space:]]*=/ { gsub(/^[^"]*"|".*$/, ""); print; exit }' "$dir/Cargo.toml")
                [[ -n $name ]] && touched[$name]=1
                break
            fi
            dir=$(dirname "$dir")
        done
    done

    # Incremental data roughly doubles the build cache (11 GB on top of 18 GB here), which fills a
    # cloud session's disk and then fails tests for reasons unrelated to the change.
    export CARGO_INCREMENTAL=0
    step() { echo "== $*"; "$@"; }
    step cargo xtask test || return 1

    local -a sel=()
    if ((workspace)); then
        sel=(--workspace)
    else
        for name in $(printf '%s\n' "${!touched[@]}" | sort); do sel+=(-p "$name"); done
    fi
    if ((${#sel[@]})); then
        step cargo clippy "${sel[@]}" --all-targets -- -D warnings || return 1
    fi
    step cargo xtask layers
}
