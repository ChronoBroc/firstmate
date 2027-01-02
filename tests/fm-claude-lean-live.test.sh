#!/usr/bin/env bash
# Token-free installed Claude Code guard for lean Claude worker sessions
# (docs/configuration.md "Lean Claude worker sessions").
#
# tests/fm-claude-lean.test.sh pins the flags and settings file bin/fm-spawn.sh
# emits; only the real binary can prove they shrink the model request. This guard
# builds a private Claude folder and a linked worktree, without skills of its own,
# of a main checkout holding project skills, with skills, top-level and nested
# legacy commands, and an MCP server, then launches the installed `claude` against a capture-only local
# server (tests/fixtures/fm-claude-request-capture.py) that records each request
# and answers 529, so no model is called and no tokens are spent. A full arm and a
# lean arm (the lean flags and the settings bin/fm-claude-lean-lib.sh builds)
# differ only in those flags; the lean request must keep the four default
# allowlisted skills and the tools worker flows use, and lose every other skill,
# every MCP tool, and the removed built-in tools. The expected skills and removed
# tools are the contract in docs/configuration.md and the library header, written
# out here rather than read from the library. A lean `/no-mistakes` must still
# expand the skill. Once the full arm sends a request, a lean arm that sends none
# fails, since the installed binary then rejected the lean launch. These are
# `claude -p` sessions, so they cannot show the interactive-only easel MCP
# connection docs/verification/runtime-backends.md records.
#
# The launch gets a clean environment, a private config directory and a synthetic
# API key, so it needs no Claude Code login and cannot reach any endpoint but the
# capture server. Enabled by default wherever claude, python3 and jq are
# installed; FM_CLAUDE_LEAN_LIVE=1 makes an absent tool or a claude that sends no
# request a failure, and =0 skips.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_CLAUDE_LEAN_LIVE claude python3 jq

# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"
# shellcheck source=bin/fm-claude-lean-lib.sh
. "$ROOT/bin/fm-claude-lean-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-lean-live)
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
CAPTURE_PID=''
stop_capture() {
  [ -z "$CAPTURE_PID" ] || kill "$CAPTURE_PID" 2>/dev/null || true
  CAPTURE_PID=''
}
# lib.sh's own EXIT trap is fm_test_cleanup; this one replaces it, so it must run it too.
trap 'stop_capture; fm_test_cleanup' EXIT

# unusable <reason>: skip when the host cannot run the comparison, fail when it was requested.
unusable() {
  if [ "${FM_CLAUDE_LEAN_LIVE:-}" = 1 ] || [ "${FM_LIVE:-}" = 1 ]; then
    fail "$1"
  fi
  printf 'skip: live: %s\n' "$1"
  exit 0
}

skill() {  # <dir> <name> <marker>
  mkdir -p "$1/$2"
  printf -- '---\nname: %s\ndescription: Guard skill %s.\n---\n%s\n' "$2" "$2" "$3" > "$1/$2/SKILL.md"
}

DEFAULT_SKILLS='no-mistakes
lavish
firstmate-coding-guidelines
captain-hold-lifecycle'
REMOVED_TOOLS='AskUserQuestion Workflow ScheduleWakeup ReportFindings ListAgents CronCreate CronDelete CronList RemoteTrigger PushNotification DesignSync EnterPlanMode ExitPlanMode EnterWorktree ExitWorktree McpTaskCheck Artifact ArtifactComments ArtifactData ArtifactCheck SendToProject SendToProjectContext EndConversation'

CONFIG=$TMP_ROOT/claude-config
MAIN=$TMP_ROOT/main
PROJECT=$TMP_ROOT/project
HOME_CONFIG=$TMP_ROOT/fm-config
mkdir -p "$CONFIG/commands/guard-group" "$MAIN/.claude/commands/guard-dir" "$HOME_CONFIG" "$TMP_ROOT/home"
skill "$CONFIG/skills" no-mistakes 'NO_MISTAKES_BODY_MARKER'
skill "$CONFIG/skills" lavish 'LAVISH_BODY_MARKER'
skill "$CONFIG/skills" captain-hold-lifecycle 'HOLD_BODY_MARKER'
skill "$CONFIG/skills" guard-user-extra 'USER_EXTRA_BODY_MARKER'
printf -- '---\ndescription: Guard command.\n---\nGUARD_COMMAND_BODY_MARKER\n' > "$CONFIG/commands/guard-user-command.md"
printf -- '---\ndescription: Guard nested command.\n---\nGUARD_NESTED_BODY_MARKER\n' > "$CONFIG/commands/guard-group/guard-user-nested.md"
printf -- '---\ndescription: Guard project nested command.\n---\nGUARD_PROJECT_NESTED_BODY_MARKER\n' > "$MAIN/.claude/commands/guard-dir/guard-project-nested.md"
git -C "$MAIN" init -q
git -C "$MAIN" add .claude/commands
git -C "$MAIN" -c user.name=guard -c user.email=guard@example.invalid commit -q -m guard
git -C "$MAIN" worktree add -q "$PROJECT"
skill "$MAIN/.claude/skills" firstmate-coding-guidelines 'GUIDELINES_BODY_MARKER'
skill "$MAIN/.claude/skills" guard-project-extra 'PROJECT_EXTRA_BODY_MARKER'
jq -n --arg py "$(command -v python3)" --arg stub "$ROOT/tests/fixtures/fm-mcp-stub-server.py" --arg proj "$PROJECT" '
  {hasCompletedOnboarding: true,
   mcpServers: {fmstub: {type: "stdio", command: $py, args: [$stub]}},
   projects: {($proj): {hasTrustDialogAccepted: true}}}' > "$CONFIG/.claude.json"

# capture <label> <prompt> [claude args...]: record the main request body to $TMP_ROOT/<label>.json.
# A launch that sends no request skips the guard; with CAPTURE_REQUIRED=1 it fails
# with claude's output, and with CAPTURE_OPTIONAL=1 it records an empty object.
capture() {
  local label=$1 prompt=$2 port_file capture port
  shift 2
  port_file=$TMP_ROOT/$label.port
  capture=$TMP_ROOT/$label.jsonl
  python3 "$ROOT/tests/fixtures/fm-claude-request-capture.py" "$port_file" "$capture" &
  CAPTURE_PID=$!
  for _ in $(seq 1 50); do
    [ -s "$port_file" ] && break
    sleep 0.1
  done
  [ -s "$port_file" ] || fail "the capture server did not start for $label"
  port=$(cat "$port_file")
  (
    cd "$PROJECT" || exit 1
    fm_run_timed 60 env -i PATH="$PATH" HOME="$TMP_ROOT/home" TERM=dumb \
      CLAUDE_CONFIG_DIR="$CONFIG" \
      ANTHROPIC_API_KEY=sk-ant-""synthetic-capture-only \
      ANTHROPIC_BASE_URL="http://127.0.0.1:$port" \
      DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
      "${CLAUDE_LAUNCHER[@]}" -p "$prompt" --max-turns 1 "$@" </dev/null >"$TMP_ROOT/$label.out" 2>&1 || true
  )
  stop_capture
  if [ ! -s "$capture" ]; then
    [ "${CAPTURE_REQUIRED:-0}" != 1 ] \
      || fail "claude $CLAUDE_VERSION sent no model request for $label, so it rejected the lean launch:"$'\n'"$(cat "$TMP_ROOT/$label.out")"
    [ "${CAPTURE_OPTIONAL:-0}" = 1 ] || unusable "claude $CLAUDE_VERSION sent no model request for $label"
    printf '{}\n' >"$TMP_ROOT/$label.json"
    return 0
  fi
  # The main request is the one carrying the most tools.
  python3 -I - "$capture" >"$TMP_ROOT/$label.json" <<'PY'
import json, sys
best, size = None, -1
for line in open(sys.argv[1]):
    try:
        body = json.loads(line)
    except ValueError:
        continue
    if len(body.get("tools") or []) > size:
        best, size = body, len(body.get("tools") or [])
print(json.dumps(best))
PY
}

tools() { jq -r '.tools[]?.name' "$TMP_ROOT/$1.json"; }
listed() {  # <label>: skill names in the request's skill listing
  jq -r '[.messages[] | .content | if type == "string" then . else (map(.text? // "") | join("\n")) end] | join("\n")' "$TMP_ROOT/$1.json" \
    | awk '/^The following skills are available for use with the Skill tool:/ { on = 1; next }
           on && /^- / { sub(/^- /, ""); sub(/: .*/, ""); print; seen = 1; next }
           on && (seen || NF) { exit }'
}
mentions() { grep -qF -- "$2" "$TMP_ROOT/$1.json"; }
mcp_tools() {  # <label>: every MCP tool name anywhere in the request, as a schema or in any text
  jq -r '.. | strings | scan("mcp__[A-Za-z0-9_-]+(?:__[A-Za-z0-9_-]+)?")' "$TMP_ROOT/$1.json" | sort -u
}

# The lean arms start claude through the production lean launcher, with the
# allowlist fm-spawn validates for a home without config/crew-skill-allowlist
# and the session-keys file fm-spawn writes, as a lean worker's pane does.
CLAUDE_LAUNCHER=(claude)
lean_settings=$TMP_ROOT/lean-settings.json
lean_allow=$(fm_claude_lean_allowlist "$HOME_CONFIG") || fail "could not read the default allowlist"
LEAN_ARGS=(--strict-mcp-config --disallowedTools "$(fm_claude_lean_disallowed_tools)" --settings "$lean_settings")
lean_capture() {  # <label> <prompt>: capture through the lean launcher
  local status=0
  printf '%s\n' '{"feedbackDrafts":"off"}' > "$lean_settings"
  CLAUDE_LAUNCHER=("$ROOT/bin/fm-claude-lean-launch.sh" "${lean_allow//$'\n'/,}" "$PROJECT" "$lean_settings")
  capture "$1" "$2" "${LEAN_ARGS[@]}" || status=$?
  CLAUDE_LAUNCHER=(claude)
  return "$status"
}

capture full 'say hi' --settings '{"feedbackDrafts":"off"}'
CAPTURE_REQUIRED=1 lean_capture lean 'say hi'
CAPTURE_REQUIRED=1 lean_capture lean-invoke '/no-mistakes'
capture full-dropped '/guard-user-extra' --settings '{"feedbackDrafts":"off"}'
CAPTURE_OPTIONAL=1 lean_capture lean-dropped '/guard-user-extra'

full_listed=$(listed full)
for name in no-mistakes guard-user-extra guard-user-command guard-group:guard-user-nested guard-dir:guard-project-nested; do
  printf '%s\n' "$full_listed" | grep -qx -- "$name" \
    || unusable "claude $CLAUDE_VERSION full request does not list $name, so the comparison proves nothing"$'\n'"listed: $full_listed"
done
mcp_tools full | grep -qx mcp__fmstub__stub_probe \
  || unusable "claude $CLAUDE_VERSION full request does not carry the stub MCP server, so the comparison proves nothing"

lean_listed=$(listed lean)
while IFS= read -r name; do
  printf '%s\n' "$lean_listed" | grep -qx -- "$name" \
    || fail "claude $CLAUDE_VERSION lean request dropped the allowlisted $name skill"$'\n'"listed: $lean_listed"
done <<<"$DEFAULT_SKILLS"
extra=$(printf '%s\n' "$lean_listed" | grep -vxF "$DEFAULT_SKILLS" || true)
[ -z "$extra" ] \
  || fail "claude $CLAUDE_VERSION lean request lists skills outside the allowlist: $(printf '%s' "$extra" | tr '\n' ' ')"
pass "Claude Code $CLAUDE_VERSION: a lean session lists only allowlisted skills"

lean_mcp=$(mcp_tools lean)
[ -z "$lean_mcp" ] \
  || fail "claude $CLAUDE_VERSION lean request still carries MCP tools under --strict-mcp-config: $(printf '%s' "$lean_mcp" | tr '\n' ' ')"
pass "Claude Code $CLAUDE_VERSION: a lean claude -p session carries no MCP tool (the interactive easel connection is not exercised here)"

lean_tools=$(tools lean)
read -r -a removed <<<"$REMOVED_TOOLS"
for tool in "${removed[@]}"; do
  printf '%s\n' "$lean_tools" | grep -qx -- "$tool" \
    && fail "claude $CLAUDE_VERSION lean request still sends the removed $tool schema"
done
for tool in Bash Read Edit Write Skill Agent ToolSearch; do
  printf '%s\n' "$lean_tools" | grep -qx -- "$tool" \
    || fail "claude $CLAUDE_VERSION lean request lost the $tool tool worker flows use"
done
printf '%s\n' "$(tools full)" | grep -qx Workflow \
  || unusable "claude $CLAUDE_VERSION full request does not carry Workflow, so the removed-tool comparison proves nothing"
pass "Claude Code $CLAUDE_VERSION: a lean session drops the removed built-in tools and keeps the ones workers use"

mentions lean-invoke NO_MISTAKES_BODY_MARKER \
  || fail "claude $CLAUDE_VERSION lean session did not expand /no-mistakes"
pass "Claude Code $CLAUDE_VERSION: a lean session still invokes an allowlisted skill"

mentions full-dropped USER_EXTRA_BODY_MARKER \
  || unusable "claude $CLAUDE_VERSION full session did not expand /guard-user-extra, so the comparison proves nothing"
mentions lean-dropped USER_EXTRA_BODY_MARKER \
  && fail "claude $CLAUDE_VERSION lean session still expands the dropped /guard-user-extra skill"
pass "Claude Code $CLAUDE_VERSION: a lean session no longer invokes a dropped skill"

full_bytes=$(wc -c <"$TMP_ROOT/full.json" | tr -d ' ')
lean_bytes=$(wc -c <"$TMP_ROOT/lean.json" | tr -d ' ')
[ "$lean_bytes" -lt "$full_bytes" ] \
  || fail "claude $CLAUDE_VERSION lean request ($lean_bytes bytes) is not smaller than the full one ($full_bytes bytes)"
pass "Claude Code $CLAUDE_VERSION: the lean request is $lean_bytes bytes against $full_bytes for the full one"
