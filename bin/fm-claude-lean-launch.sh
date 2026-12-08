#!/usr/bin/env bash
# fm-claude-lean-launch.sh <allowlist> <worktree> <settings-file> [claude args...]
#
# Starts a lean Claude ship or scout worker. It runs in the worker's pane as the
# launch bin/fm-spawn.sh builds, so it sees the environment the worker itself
# gets: the CLAUDE_CONFIG_DIR and HOME a pin, the spawner, a launch environment
# allowlist, or the pane supplies. It merges the lean settings
# (bin/fm-claude-lean-lib.sh) for the comma-joined <allowlist> fm-spawn
# validated and that Claude folder into the settings file the launch passes to
# --settings, then execs claude with the remaining arguments. Without a
# writable settings file it refuses and the worker never starts.
set -u

# shellcheck source=bin/fm-claude-lean-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-claude-lean-lib.sh"

if [ "$#" -lt 3 ]; then
  echo "usage: fm-claude-lean-launch.sh <allowlist> <worktree> <settings-file> [claude args...]" >&2
  exit 2
fi
allow=$1 wt=$2 file=$3
shift 3

lean=$(fm_claude_lean_settings "$allow" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" "$wt") || {
  echo "error: could not build the lean Claude worker settings; refusing to start the worker" >&2
  exit 1
}
tmp=$file.tmp.$$
if ! jq -c --argjson lean "$lean" '. + $lean' "$file" >"$tmp" || ! mv -f -- "$tmp" "$file"; then
  rm -f -- "$tmp"
  echo "error: could not write the lean Claude worker settings to $file; refusing to start the worker" >&2
  exit 1
fi
exec claude "$@"
