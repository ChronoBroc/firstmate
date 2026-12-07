#!/usr/bin/env bash
# fm-claude-lean-lib.sh - lean Claude ship and scout worker sessions, sourced
# by bin/fm-spawn.sh.
#
# docs/configuration.md "Lean Claude worker sessions" owns the operator
# contract (what a lean launch drops, the per-home allowlist file, and the
# opt-out). This header owns the default skill allowlist, the removed built-in
# tool list with each tool's reason, and the settings mechanics.
#
# A lean launch adds --strict-mcp-config (no MCP server loads, since no worker
# flow calls one), removes the built-in tools below with --disallowedTools
# (permissions.deny alone leaves a tool's schema in every request while tool
# search is on), and passes these Claude Code settings in the worker's one
# --settings file:
#   enabledPlugins       every marketplace plugin the worker's Claude folder
#                        has installed, every plugin its user or project
#                        settings enable, and the built-in plugins listed below,
#                        all false - removing their skills, agents, hooks and
#                        MCP servers.
#   disableBundledSkills true: the skills and workflows that ship with Claude
#                        Code leave the listing.
#   skillOverrides       "off" for every other skill or legacy command found on
#                        disk whose name the allowlist does not hold: the
#                        Claude folder's skills/ and commands/, its claude.ai
#                        synced skills (skills/synced/<bucket>/<name>/), and
#                        .claude/skills/ and .claude/commands/ in the worktree
#                        and every directory above it up to its git root, plus
#                        the main checkout's .claude/skills/ when that root has
#                        none (Claude Code loads those instead). Claude Code
#                        keys the override by skill name, which is the directory
#                        name, or for a command its path under commands/ without
#                        .md and with each / as : (frontend/component.md is
#                        frontend:component); a SKILL.md front-matter name that
#                        differs is turned off too.
# Claude Code has no wildcard override, so a skill source this enumeration does
# not read stays listed: the token-free live guard in
# tests/fm-claude-lean-live.test.sh is what notices one.
#
# Default skill allowlist, from what generated briefs and worker flows invoke
# (bin/fm-brief.sh, bin/fm-dod-lib.sh):
#   no-mistakes                  the no-mistakes Definition of done invokes
#                                /no-mistakes.
#   lavish                       the brief's Lavish rule for visual deliverables.
#   firstmate-coding-guidelines  the worker role contract names it for every
#                                Firstmate-repository task (it also gives the
#                                path to read when the name does not resolve).
#   captain-hold-lifecycle       the scout brief's completion gate.
#
# Removed built-in tools, each unused by every worker flow:
#   AskUserQuestion      asks the person at the pane; workers never address the
#                        captain and report decisions through the status file.
#   Workflow             multi-agent orchestration needs the captain's explicit
#                        opt-in, which a worker never receives; with bundled
#                        skills off its description also grows about fourfold.
#   ScheduleWakeup       paces /loop dynamic mode, which workers do not run.
#   ReportFindings       renders code-review findings in a host UI; workers
#                        report through the status file.
#   ListAgents           lists other sessions to message; worker communication
#                        flows only through firstmate.
#   CronCreate, CronDelete, CronList
#                        scheduled prompts; workers wait with background jobs.
#   RemoteTrigger        cloud scheduled tasks.
#   PushNotification     pushes to the person's phone; workers never address
#                        the captain.
#   DesignSync           Claude Design sync.
#   EnterPlanMode, ExitPlanMode
#                        plan mode waits for a person's approval that an
#                        unattended worker cannot get.
#   EnterWorktree, ExitWorktree
#                        workers never create or leave worktrees (the brief's
#                        shared-infrastructure rule).
#   McpTaskCheck         background MCP tasks; a lean worker has no MCP server.
#   Artifact, ArtifactComments, ArtifactData, ArtifactCheck
#                        the built-in artifact tools; workers deliver files,
#                        status lines and Lavish boards, never artifacts.
#   SendToProject, SendToProjectContext
#                        message other projects' sessions; worker communication
#                        flows only through firstmate.
#   EndConversation      ends an abusive chat; no worker flow needs it.
# Kept: Agent, Bash, Edit, Read, Write, Skill, ToolSearch, LSP, Monitor,
# NotebookEdit, SendMessage (continues a worker's own subagent), TaskStop,
# WebFetch, WebSearch. A name the installed Claude Code lacks has no effect.
#
# Built-in plugins turned off: plugin-authoring (authors Claude Code mods) and
# easel (renders charts in the Claude app through its own MCP server, which
# --strict-mcp-config does not stop in an interactive session).

FM_CLAUDE_LEAN_DEFAULT_SKILLS='no-mistakes
lavish
firstmate-coding-guidelines
captain-hold-lifecycle'

FM_CLAUDE_LEAN_REMOVED_TOOLS='AskUserQuestion,Workflow,ScheduleWakeup,ReportFindings,ListAgents,CronCreate,CronDelete,CronList,RemoteTrigger,PushNotification,DesignSync,EnterPlanMode,ExitPlanMode,EnterWorktree,ExitWorktree,McpTaskCheck,Artifact,ArtifactComments,ArtifactData,ArtifactCheck,SendToProject,SendToProjectContext,EndConversation'

FM_CLAUDE_LEAN_OFF_BUILTIN_PLUGINS='plugin-authoring@builtin
easel@builtin'

declare -F fm_config_source_present >/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/fm-config-inherit-lib.sh"

# fm_claude_lean_enabled <config-dir>: succeed when this home launches lean
# Claude workers, which is every home without config/keep-full-claude-workers.
fm_claude_lean_enabled() {
  local present
  present=$(fm_config_source_present "$1/keep-full-claude-workers") || return 2
  [ "$present" = 0 ]
}

# fm_claude_lean_allowlist <config-dir>: print the allowlist, one entry per
# line: config/crew-skill-allowlist when present (an empty file allows
# nothing), the default otherwise. Non-zero with the reason on stderr when the
# file or an entry is invalid.
fm_claude_lean_allowlist() {
  local file=$1/crew-skill-allowlist line out='' present
  present=$(fm_config_source_present "$file") || return 1
  if [ "$present" = 0 ]; then
    printf '%s\n' "$FM_CLAUDE_LEAN_DEFAULT_SKILLS"
    return 0
  fi
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    echo "error: config/crew-skill-allowlist must be a readable regular file" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    case "$line" in
    '' | '#'*) continue ;;
    esac
    if [ -n "${line//[A-Za-z0-9_.:-]/}" ]; then
      echo "error: config/crew-skill-allowlist has a malformed entry '$line'; expected one skill name per line using only letters, digits, _ . : and - (blank lines and # comment lines are allowed)" >&2
      return 1
    fi
    out="$out$line"$'\n'
  done <"$file" || {
    echo "error: cannot read config/crew-skill-allowlist" >&2
    return 1
  }
  printf '%s' "$out"
}

# fm_claude_lean_disallowed_tools [extra-names]: the comma-joined removed
# built-in tools, followed by each comma-joined extra name (such as the
# config/crew-exclude-tools list) not already in it.
fm_claude_lean_disallowed_tools() {
  local out=$FM_CLAUDE_LEAN_REMOVED_TOOLS name
  local -a extra=()
  [ -z "${1:-}" ] || IFS=, read -r -a extra <<<"$1"
  for name in ${extra[@]+"${extra[@]}"}; do
    case ",$out," in
    *",$name,"*) ;;
    *) out="$out,$name" ;;
    esac
  done
  printf '%s' "$out"
}

# _fm_claude_lean_skill_names <claude-folder> <worktree>: print the name of
# every skill and legacy command the enumeration above reads, one per line,
# possibly repeated.
_fm_claude_lean_skill_names() {
  local root=$1 wt=$2 dir top common f name fm
  local -a skill_dirs=("$root/skills" "$root/skills/synced/"*)
  local -a command_dirs=("$root/commands")
  dir=$(cd "$wt" && pwd -P) || dir=$wt
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || top=$dir
  while :; do
    skill_dirs+=("$dir/.claude/skills")
    command_dirs+=("$dir/.claude/commands")
    case "$dir/" in
    "$top"/*/) dir=$(dirname "$dir") ;;
    *) break ;;
    esac
  done
  if [ ! -d "$top/.claude/skills" ] &&
    common=$(git -C "$top" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    case "$common" in
    */.git) skill_dirs+=("${common%/.git}/.claude/skills") ;;
    esac
  fi
  for dir in "${skill_dirs[@]}"; do
    [ -d "$dir" ] || continue
    for f in "$dir"/*/SKILL.md; do
      [ -f "$f" ] || continue
      name=$(basename "$(dirname "$f")")
      printf '%s\n' "$name"
      fm=$(awk 'NR == 1 && $0 != "---" { exit } NR > 1 && $0 == "---" { exit } NR > 1 && /^name:/ { sub(/^name:[[:space:]]*/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit }' "$f" 2>/dev/null)
      [ -z "$fm" ] || [ "$fm" = "$name" ] || printf '%s\n' "$fm"
    done
  done
  for dir in "${command_dirs[@]}"; do
    [ -d "$dir" ] || continue
    while IFS= read -r f; do
      name=${f#"$dir"/}
      name=${name%.md}
      printf '%s\n' "${name//\//:}"
    done < <(find -L "$dir" -name '*.md' -type f 2>/dev/null)
  done
}

# _fm_claude_lean_plugin_ids <claude-folder> <worktree>: print every plugin id
# the worker could load, one per line, possibly repeated. A malformed vendor
# file contributes nothing and is reported on stderr.
_fm_claude_lean_plugin_ids() {
  local root=$1 wt=$2 f
  printf '%s\n' "$FM_CLAUDE_LEAN_OFF_BUILTIN_PLUGINS"
  f=$root/plugins/installed_plugins.json
  if [ -f "$f" ]; then
    jq -r '.plugins // {} | objects | keys[]' "$f" 2>/dev/null \
      || echo "warning: lean worker session: cannot read plugin ids from $f; its plugins stay as configured" >&2
  fi
  for f in "$root/settings.json" "$root/settings.local.json" "$wt/.claude/settings.json" "$wt/.claude/settings.local.json"; do
    [ -f "$f" ] || continue
    jq -r '.enabledPlugins // {} | objects | to_entries[] | select(.value == true) | .key' "$f" 2>/dev/null \
      || echo "warning: lean worker session: cannot read enabledPlugins from $f; its plugins stay as configured" >&2
  done
}

# fm_claude_lean_settings <allowlist> <claude-folder> <worktree>: print the
# lean settings as one compact JSON object (enabledPlugins,
# disableBundledSkills, skillOverrides) for the caller to merge into the
# worker's --settings file. <allowlist> is the comma-joined list
# fm_claude_lean_allowlist validated. Non-zero when jq fails.
fm_claude_lean_settings() {
  local allow=$1 root=$2 wt=$3
  jq -cn \
    --arg allow "$allow" \
    --arg skills "$(_fm_claude_lean_skill_names "$root" "$wt")" \
    --arg plugins "$(_fm_claude_lean_plugin_ids "$root" "$wt")" '
    def lines: split("\n") | map(select(length > 0)) | unique;
    ($allow | split(",") | map(select(length > 0))) as $allow
    | {enabledPlugins: (reduce ($plugins | lines)[] as $p ({}; .[$p] = false)),
       disableBundledSkills: true,
       skillOverrides: (reduce ($skills | lines | map(select(. as $s | $allow | index($s) | not)))[] as $s ({}; .[$s] = "off"))}'
}
