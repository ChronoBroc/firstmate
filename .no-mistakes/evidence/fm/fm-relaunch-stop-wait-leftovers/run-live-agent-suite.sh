#!/usr/bin/env bash
# Run the relaunch live-agent suite from a plain terminal (a private tmux pane
# with no harness in its ancestry) and record the output and exit status.
# usage: run-live-agent-suite.sh <worktree> <output-file>
cd "$1" || exit 1
tests/fm-control-relaunch-live-agent.test.sh > "$2" 2>&1
echo "suite exit=$?" >> "$2"
