#!/usr/bin/env bash
# fm-claude-lean-launch.sh <config-dir> <worktree> <settings-file> <command> [args...]
#
# Runs in a lean Claude ship or scout worker's pane, as the last step of the
# launch bin/fm-spawn.sh builds, so it sees the environment the worker itself
# gets: the CLAUDE_CONFIG_DIR and HOME a pin, the spawner, a launch environment
# allowlist, or the pane supplies. It merges the lean settings
# (bin/fm-claude-lean-lib.sh) for that Claude folder into the settings file the
# launch passes to --settings, then execs the command. Without a valid
# allowlist or a writable settings file it refuses and the worker never starts.
set -u

# shellcheck source=bin/fm-claude-lean-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-claude-lean-lib.sh"

if [ "$#" -lt 4 ]; then
  echo "usage: fm-claude-lean-launch.sh <config-dir> <worktree> <settings-file> <command> [args...]" >&2
  exit 2
fi
config=$1 wt=$2 file=$3
shift 3

lean=$(fm_claude_lean_settings "$config" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" "$wt") || {
  echo "error: could not build the lean Claude worker settings; refusing to start the worker" >&2
  exit 1
}
tmp=$file.tmp.$$
if ! jq -c --argjson lean "$lean" '. + $lean' "$file" >"$tmp" || ! mv -f -- "$tmp" "$file"; then
  rm -f -- "$tmp"
  echo "error: could not write the lean Claude worker settings to $file; refusing to start the worker" >&2
  exit 1
fi
exec "$@"
