# Open the user's Emacs with this checkout's elisp on the load-path. It uses
# the goblins CLI, configuration and server you already have; nothing is built.
# GOBLINS_STATE_DIR and GOBLINS_EXECUTABLE, when set, choose another server
# and CLI, as `just emacs-daemon' does.
[positional-arguments]
emacs *args:
    #!/usr/bin/env bash
    set -euo pipefail
    setup="(progn
      (add-to-list 'load-path \"{{justfile_directory()}}/emacs\")
      ;; Never a stale .elc beside the checkout's sources.
      (setq load-prefer-newer t)
      (let ((executable (getenv \"GOBLINS_EXECUTABLE\")))
        (when executable (setq goblins-executable executable)))
      (let ((state (getenv \"GOBLINS_STATE_DIR\")))
        (when state (setq goblins-state-directory state)))
      (require 'goblins-workspace))"
    exec emacs --eval "$setup" "$@"

# `just emacs` with the checkout's build: the dev-goblins package as the CLI,
# with its demo configuration, and its own server beside yours in a random
# GOBLINS_STATE_DIR. Emacs exiting stops that server and removes its state
# directory.
[positional-arguments]
emacs-daemon *args:
    #!/usr/bin/env bash
    set -euo pipefail
    base=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/goblins-dev.XXXXXX")
    export GOBLINS_STATE_DIR=$base/state
    unset GOBLINS_MANIFEST
    goblins=$(nix build --out-link "$base/package" --print-out-paths .#dev-goblins)/bin/goblins
    export GOBLINS_EXECUTABLE=$goblins
    if [[ -n "${GOBLINS_ACP_ELISP:-}" ]]; then
      set -- --eval '(add-to-list (quote load-path) (getenv "GOBLINS_ACP_ELISP") t)' "$@"
    fi
    # Keep the directory when the server did not stop: it is how to reach it.
    cleanup() {
      if "$goblins" --state-dir "$GOBLINS_STATE_DIR" server stop >/dev/null; then
        rm -rf "$base"
      else
        echo "Kept $GOBLINS_STATE_DIR; stop it with: $goblins --state-dir $GOBLINS_STATE_DIR server stop" >&2
        exit 1
      fi
    }
    trap cleanup EXIT
    echo "Goblins state directory: $GOBLINS_STATE_DIR (goblins --state-dir \"\$GOBLINS_STATE_DIR\" …)"
    {{just_executable()}} --justfile {{justfile()}} emacs "$@"

# A shell in a BoxLite box, with the directory you call this from as its
# workspace (docs/guides/BOXLITE.org). It uses this checkout's build and a
# server of its own beside yours, which end with the shell. Arguments go to
# `goblins run box`, for example --rw DIR.
[no-cd]
[positional-arguments]
box *args:
    #!/usr/bin/env bash
    set -euo pipefail
    base=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/goblins-box.XXXXXX")
    # Its history stays out of yours.
    export XDG_STATE_HOME=$base/history
    unset GOBLINS_MANIFEST
    goblins=$(nix build --out-link "$base/package" --print-out-paths "{{justfile_directory()}}#box-goblins")/bin/goblins
    # Keep the directory when the server did not stop: it is how to reach it.
    cleanup() {
      if "$goblins" --state-dir "$base/state" server stop >/dev/null; then
        rm -rf "$base"
      else
        echo "Kept $base; stop the server with: $goblins --state-dir $base/state server stop" >&2
        exit 1
      fi
    }
    trap cleanup EXIT
    "$goblins" --state-dir "$base/state" server start >/dev/null
    # It scrolls up when the shell opens.
    echo "From another terminal: $goblins --state-dir $base/state list, exec -t NAME, terminal create NAME"
    echo "In Emacs: GOBLINS_STATE_DIR=$base/state GOBLINS_EXECUTABLE=$goblins just emacs"
    "$goblins" --state-dir "$base/state" run box "$@"

# Run the scope and Docker tests inside a fresh box, on a checkout of its own of
# what is committed here (docs/guides/BOXLITE.org). The logs go to target/in-box.
# With arguments, the Python tests of those feature tasks instead, for example
# `just test-in-box slow host-docker`. `just test-in-box full` runs the whole
# merge gate instead, in the box of the goblin box-codex, which needs nested KVM.
[positional-arguments]
test-in-box *features:
    #!/usr/bin/env bash
    set -euo pipefail
    base=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/goblins-box.XXXXXX")
    export XDG_STATE_HOME=$base/history
    unset GOBLINS_MANIFEST
    # Those of an earlier run, also if the box does not start.
    rm -rf target/in-box
    configuration=box
    if [ "$*" = full ]; then configuration=tests; fi
    package=$(nix build --out-link "$base/package" --print-out-paths .#box-goblins)
    goblins=("$package/bin/goblins" --state-dir "$base/state")
    trap '"${goblins[@]}" server stop >/dev/null && rm -rf "$base"' EXIT
    "${goblins[@]}" server start >/dev/null
    session=$("${goblins[@]}" run "$configuration" --name tests --detached | jq -r .session)
    # Longer than the supervisor waits for a box.
    state=starting deadline=$((SECONDS + 150))
    until "${goblins[@]}" exec "$session" -- true 2>/dev/null; do
      record=$("${goblins[@]}" list | jq -c --arg id "$session" '.[] | select(.id == $id)')
      state=$(jq -r .state <<< "$record")
      if [ "$state" != starting ] && [ "$state" != running ]; then
        echo "The box did not start: $(jq -r .detail <<< "$record")" >&2
        exit 1
      elif [ $SECONDS -gt $deadline ]; then
        echo "The box was not ready after 150 s; it is $state" >&2
        exit 1
      fi
      sleep 0.5
    done
    "${goblins[@]}" exec -e "GOBLINS_TESTCONTAINERS_CLASSPATH=${GOBLINS_TESTCONTAINERS_CLASSPATH-}" \
      tests -- bash tests/in-box.sh "$@"

# Enter `nix develop` once, then run these commands directly.
# Rust, Python and Emacs suites run one after another.
test: test-rust test-python test-emacs

test-rust:
    python3 tests/rust_tests.py

# Rust tests that need the host kernel (user and mount namespaces) and its Nix
# store: the ignored tests of `host` modules. Never in the Nix build sandbox.
test-rust-host:
    python3 tests/rust_tests.py --host

[positional-arguments]
test-python *args:
    python3 tests/run.py "$@"

# List named tasks, preview selections, or run a union of features.
test-features:
    python3 tests/tasks.py --list

[positional-arguments]
test-plan *args:
    python3 tests/tasks.py --plan "$@"

# Fast feedback while implementing one step. Defaults to worktree changes.
[positional-arguments]
test-step *args:
    python3 tests/tasks.py --step "$@"

[positional-arguments]
test-feature *args:
    python3 tests/tasks.py "$@"

test-feature-check:
    python3 tests/tasks.py --check

# Required on the final candidate before merging, not before requesting review.
[positional-arguments]
test-merge *args:
    python3 tests/tasks.py full "$@"

# Release retained test fixtures after all tests/standalone test daemons stop.
test-cache-clean:
    python3 tests/run.py --clean-cache

# Nix removes dangling indirect-root metadata while finding roots. This does
# not collect store outputs or remove live roots; applies to all stale links.
test-roots-clean:
    nix-store --gc --print-roots --quiet > /dev/null

# The dev shell's pinned Emacs, with its own throwaway Emacs directory.
test-emacs:
    home=$(mktemp -d "${TMPDIR:-/tmp}/goblins-test-emacs.XXXXXX") && trap 'rm -rf "$home"' EXIT && \
      "${GOBLINS_TEST_EMACS:-emacs}" --batch -Q --init-directory="$home" \
      -l tests/emacs-init.el -l goblins-tests -f ert-run-tests-batch-and-exit

# Browse the current contracts using the pinned upstream OpenRPC Playground.
api-playground endpoint="host" port="8765":
    playground_assets=$(nix build --no-link --print-out-paths .#openrpc-playground) && python3 tests/api_playground.py --assets "$playground_assets" --endpoint "{{endpoint}}" --port "{{port}}"

# Regenerate the checked-in Emacs readers; Rust types are generated by Cargo.
api-generate:
    python3 tests/api_contract.py --write

api-check:
    python3 tests/api_contract.py

# In a feature task or the merge gate this runs before the stages that need its
# packages, and beside no test workers, so it may use more of the machine than
# fixture builds do (docs/RESULTS.org).
test-nix:
    nix flake check --max-jobs 4 --cores 4

[positional-arguments]
test-packaged *args:
    python3 tests/run.py --packaged "$@"
