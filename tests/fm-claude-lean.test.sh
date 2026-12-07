#!/usr/bin/env bash
# Behavior tests for lean Claude ship and scout worker sessions
# (docs/configuration.md "Lean Claude worker sessions").
#
# These drive the real bin/fm-spawn.sh through a fake tmux pane and a real
# isolated git worktree, against a throwaway user HOME whose Claude folder holds
# skills, commands, synced skills, and plugins of every kind the lean settings
# must account for, then read back the launch command and the settings file the
# worker would load. tests/fm-claude-lean-live.test.sh proves the installed
# Claude Code honors those settings.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-lean)
REMOVED_TOOLS=(AskUserQuestion Workflow ScheduleWakeup ReportFindings ListAgents CronCreate CronDelete CronList RemoteTrigger PushNotification DesignSync EnterPlanMode ExitPlanMode EnterWorktree ExitWorktree McpTaskCheck Artifact ArtifactComments ArtifactData ArtifactCheck SendToProject SendToProjectContext EndConversation)
KEPT_TOOLS=(Agent Bash Edit Read Write Skill ToolSearch Monitor TaskStop SendMessage WebFetch WebSearch LSP NotebookEdit)

skill() {  # <dir> <name> [front-matter-name]
  mkdir -p "$1/$2"
  printf -- '---\nname: %s\ndescription: test skill %s\n---\nbody\n' "${3:-$2}" "$2" > "$1/$2/SKILL.md"
}

# make_case <name> <harness> [main-skills]: a spawn home, a worktree, and a
# populated Claude folder in the spawn's throwaway HOME. With main-skills the
# project skills stay uncommitted in the main checkout, so the worktree has no
# .claude/skills of its own. Sets CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR
# LAUNCH_LOG CLAUDE_DIR ID.
make_case() {
  local name=$1 harness=$2 layout=${3:-}
  CASE_DIR=$TMP_ROOT/$name
  HOME_DIR=$CASE_DIR/home
  PROJ_DIR=$CASE_DIR/project
  WT_DIR=$CASE_DIR/wt
  LAUNCH_LOG=$CASE_DIR/launch.log
  ID=lean-$name
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$CASE_DIR/fake")
  fm_test_spawn_home "$HOME_DIR" "$harness"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
  fm_test_spawn_brief "$HOME_DIR" "$ID"
  CLAUDE_DIR=$HOME_DIR/user-home/.claude
  populate_claude_folder "$CLAUDE_DIR"
  # Project skills are committed project content, so the worktree stays clean.
  mkdir -p "$PROJ_DIR/.claude/commands/frontend"
  printf 'a project command\n' > "$PROJ_DIR/.claude/commands/project-command.md"
  printf 'a nested project command\n' > "$PROJ_DIR/.claude/commands/frontend/component.md"
  printf '%s\n' '{"enabledPlugins":{"project-plugin@market":true}}' > "$PROJ_DIR/.claude/settings.json"
  git -C "$PROJ_DIR" add .claude
  skill "$PROJ_DIR/.claude/skills" firstmate-coding-guidelines
  skill "$PROJ_DIR/.claude/skills" project-only-skill
  [ "$layout" = main-skills ] || git -C "$PROJ_DIR" add .claude/skills
  git -C "$PROJ_DIR" commit -q -m 'project claude content'
  git -C "$PROJ_DIR" push -q origin HEAD
  git -C "$WT_DIR" merge -q --ff-only "$(git -C "$PROJ_DIR" rev-parse HEAD)"
}

populate_claude_folder() {  # <claude-folder>
  local c=$1
  skill "$c/skills" no-mistakes
  skill "$c/skills" lavish
  skill "$c/skills" user-extra
  skill "$c/skills" renamed-dir front-matter-name
  skill "$c/skills/synced/bucket-1" synced-extra
  mkdir -p "$c/commands" "$c/plugins"
  printf 'a user command\n' > "$c/commands/user-command.md"
  mkdir -p "$c/commands/group"
  printf 'a nested user command\n' > "$c/commands/group/nested-command.md"
  printf '%s\n' '{"version":2,"plugins":{"installed-plugin@market":[{"scope":"user"}],"kept-plugin@market":[{"scope":"user"}]}}' \
    > "$c/plugins/installed_plugins.json"
  printf '%s\n' '{"enabledPlugins":{"user-enabled@other":true,"already-off@other":false}}' > "$c/settings.json"
}

spawn() {  # [fm-spawn args...]
  : > "$LAUNCH_LOG"
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

launch() {
  fm_test_launch_unframe "$(cat "$LAUNCH_LOG")"
}

# run_pane <launch> [NAME=value...]: run the launch command as the worker's pane
# would, in the worktree with the spawn's HOME plus the given pane environment,
# with a stand-in claude that records that it started.
run_pane() {
  local command
  command=$(fm_test_launch_command "$1")
  shift
  mkdir -p "$CASE_DIR/pane-bin"
  printf '#!/bin/sh\ntouch "%s"\n' "$CASE_DIR/claude-started" > "$CASE_DIR/pane-bin/claude"
  chmod +x "$CASE_DIR/pane-bin/claude"
  rm -f "$CASE_DIR/claude-started"
  (
    cd "$WT_DIR" || exit 1
    eval "env -i PATH=\"\$CASE_DIR/pane-bin:\$PATH\" HOME=\"\$HOME_DIR/user-home\" \"\$@\" $command"
  ) >"$CASE_DIR/pane.out" 2>&1
}

# settings_arg <launch> [NAME=value...]: run the launch in its pane (run_pane),
# then print the one --settings value it hands claude, read as a file when it
# is a path.
settings_arg() {
  local command
  run_pane "$@" || fail "the launch did not start claude in its pane: $(cat "$CASE_DIR/pane.out")"
  assert_present "$CASE_DIR/claude-started" "the launch did not start claude in its pane"
  command=$(fm_test_launch_command "$1")
  eval "set -- $command"
  while [ "$#" -gt 0 ]; do
    if [ "$1" = --settings ]; then
      case "$2" in
      \{*) printf '%s' "$2" ;;
      *) cat "$2" ;;
      esac
      return 0
    fi
    shift
  done
  fail "launch has no --settings value: $1"
}

# disallowed_arg <launch>: the --disallowedTools value, empty when absent.
disallowed_arg() {
  local command
  command=$(fm_test_launch_command "$1")
  eval "set -- $command"
  while [ "$#" -gt 0 ]; do
    if [ "$1" = --disallowedTools ]; then
      printf '%s' "$2"
      return 0
    fi
    shift
  done
}

has_arg() {  # <launch> <arg>
  local command want=$2
  command=$(fm_test_launch_command "$1")
  eval "set -- $command"
  while [ "$#" -gt 0 ]; do
    [ "$1" = "$want" ] && return 0
    shift
  done
  return 1
}

jq_true() {  # <json> <filter> <message>
  printf '%s' "$1" | jq -e "$2" >/dev/null || fail "$3"$'\n'"settings: $1"
}

assert_lean_tools() {  # <launch> [extra-removed...]
  local l=$1 list tool
  shift
  list=",$(disallowed_arg "$l"),"
  for tool in "${REMOVED_TOOLS[@]}" "$@"; do
    case "$list" in *",$tool,"*) ;; *) fail "lean launch does not remove $tool: $list" ;; esac
  done
  for tool in "${KEPT_TOOLS[@]}"; do
    case "$list" in *",$tool,"*) fail "lean launch removes $tool, which worker flows use: $list" ;; esac
  done
}

test_claude_ship_launch_is_lean_and_keeps_its_hooks() {
  local out rc l s
  make_case ship claude
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "claude ship spawn should succeed"$'\n'"$out"
  l=$(launch)
  has_arg "$l" --strict-mcp-config || fail "lean launch does not pass --strict-mcp-config: $l"
  assert_lean_tools "$l"
  assert_contains "$l" "--settings '$(cd "$HOME_DIR/state" && pwd -P)/$ID.claude-settings.json'" \
    "lean launch does not pass its state settings file"
  s=$(settings_arg "$l")
  jq_true "$s" '.feedbackDrafts == "off" and .attribution == {"commit":"","pr":"","sessionUrl":false}' \
    "lean settings dropped the session keys every Claude launch carries"
  jq_true "$s" '.disableBundledSkills == true' "lean settings keep bundled skills"
  jq_true "$s" '.enabledPlugins == {"installed-plugin@market":false,"kept-plugin@market":false,"user-enabled@other":false,"project-plugin@market":false,"plugin-authoring@builtin":false,"easel@builtin":false}' \
    "lean settings did not turn off exactly the worker's plugins"
  jq_true "$s" '.skillOverrides == {"user-extra":"off","renamed-dir":"off","front-matter-name":"off","synced-extra":"off","user-command":"off","group:nested-command":"off","project-only-skill":"off","project-command":"off","frontend:component":"off"}' \
    "lean settings did not turn off exactly the skills outside the allowlist"
  jq_true "$(cat "$WT_DIR/.claude/settings.local.json")" \
    '.hooks.UserPromptSubmit and .hooks.Stop and .hooks.StopFailure and .hooks.SessionEnd and .hooks.PreToolUse and .hooks.PostToolUse' \
    "the worktree's busy hooks are missing under a lean launch"
  pass "a Claude ship launch is lean: no MCP, unused tools removed, only allowlisted skills, busy hooks kept"
}

test_scout_launch_is_lean() {
  local out rc l
  make_case scout claude
  out=$(spawn "$ID" "$PROJ_DIR" --scout); rc=$?
  expect_code 0 "$rc" "claude scout spawn should succeed"$'\n'"$out"
  l=$(launch)
  has_arg "$l" --strict-mcp-config || fail "lean scout launch does not pass --strict-mcp-config: $l"
  assert_lean_tools "$l"
  jq_true "$(settings_arg "$l")" '.skillOverrides["project-only-skill"] == "off" and (.skillOverrides | has("no-mistakes") | not)' \
    "lean scout settings did not apply the allowlist"
  pass "a Claude scout launch is lean"
}

test_exclude_tools_add_to_the_lean_list() {
  local out rc l
  make_case exclude claude
  printf '%s\n' 'mcp__example' 'NotebookEdit' > "$HOME_DIR/config/crew-exclude-tools"
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "claude spawn with an exclusion list should succeed"$'\n'"$out"
  l=$(launch)
  KEPT_TOOLS=(Agent Bash Edit Read Write Skill ToolSearch)
  assert_lean_tools "$l" mcp__example NotebookEdit
  KEPT_TOOLS=(Agent Bash Edit Read Write Skill ToolSearch Monitor TaskStop SendMessage WebFetch WebSearch LSP NotebookEdit)
  pass "config/crew-exclude-tools adds its names to the lean removed tools"
}

test_home_allowlist_replaces_the_default() {
  local out rc s
  make_case allowlist claude
  printf '%s\n' '# this home' 'user-extra' '  frontend:component  ' '' > "$HOME_DIR/config/crew-skill-allowlist"
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "claude spawn with a home allowlist should succeed"$'\n'"$out"
  s=$(settings_arg "$(launch)")
  jq_true "$s" '(.skillOverrides | has("user-extra") | not) and (.skillOverrides | has("frontend:component") | not) and .skillOverrides["no-mistakes"] == "off" and .skillOverrides.lavish == "off" and .skillOverrides["firstmate-coding-guidelines"] == "off"' \
    "a home allowlist did not replace the default skills"
  jq_true "$s" '.enabledPlugins["kept-plugin@market"] == false and .enabledPlugins["easel@builtin"] == false' \
    "a home allowlist left a plugin enabled"
  pass "config/crew-skill-allowlist replaces the default allowlist, keeps a qualified command, and leaves plugins off"
}

test_main_checkout_skills_are_turned_off() {
  local out rc s
  make_case mainskills claude main-skills
  [ ! -e "$WT_DIR/.claude/skills" ] || fail "the fixture worktree should have no .claude/skills of its own"
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "claude spawn from a worktree without its own skills should succeed"$'\n'"$out"
  s=$(settings_arg "$(launch)")
  jq_true "$s" '.skillOverrides["project-only-skill"] == "off" and (.skillOverrides | has("firstmate-coding-guidelines") | not)' \
    "lean settings did not turn off the main checkout's skills a worktree without its own loads"
  pass "lean settings cover the main checkout's skills when the worktree has none"
}

test_failed_fresh_spawn_removes_its_lean_settings() {
  local out rc store real_tmux
  make_case rollback claude
  store=$HOME_DIR/user-home
  real_tmux=$FAKEBIN_DIR/tmux.spawn
  mv "$FAKEBIN_DIR/tmux" "$real_tmux"
  # The pane's first pre-launch export stands in for a writer that replaces the
  # trust store with a directory, which no user can register trust in, so the
  # final trust confirmation refuses the launch after the settings file was
  # written.
  cat > "$FAKEBIN_DIR/tmux" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" send-keys "*"export GOTMPDIR="*)
    if [ ! -e '$CASE_DIR/dropped' ]; then
      rm -f '$store/.claude.json'
      mkdir '$store/.claude.json'
      touch '$CASE_DIR/dropped'
    fi
    ;;
esac
exec "$real_tmux" "\$@"
SH
  chmod +x "$FAKEBIN_DIR/tmux"
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  [ "$rc" -ne 0 ] || fail "a spawn whose trust confirmation failed reported success"$'\n'"$out"
  assert_present "$CASE_DIR/dropped" "the simulated writer never ran"
  assert_contains "$out" "could not confirm Claude workspace trust" "the spawn did not fail at the final trust confirmation"
  assert_absent "$HOME_DIR/state/$ID.meta" "the failed fresh spawn kept a task record"
  assert_absent "$HOME_DIR/state/$ID.claude-settings.json" "the failed fresh spawn left its lean settings file"
  pass "a failed fresh spawn removes the lean settings file it wrote"
}

test_malformed_allowlist_refuses_before_provisioning() {
  local out rc
  make_case malformed claude
  printf '%s\n' 'no-mistakes' 'easel@builtin' > "$HOME_DIR/config/crew-skill-allowlist"
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  [ "$rc" -ne 0 ] || fail "a malformed allowlist did not refuse the spawn"
  assert_contains "$out" "config/crew-skill-allowlist has a malformed entry 'easel@builtin'" \
    "the refusal does not name the malformed entry"
  assert_absent "$HOME_DIR/state/$ID.meta" "a refused spawn created a task record"
  [ ! -s "$LAUNCH_LOG" ] || fail "a refused spawn launched an agent"
  pass "a malformed allowlist refuses before the worker is provisioned"
}

test_opt_out_keeps_the_full_session() {
  local out rc l
  make_case optout claude
  : > "$HOME_DIR/config/keep-full-claude-workers"
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "claude spawn with the opt-out should succeed"$'\n'"$out"
  l=$(launch)
  has_arg "$l" --strict-mcp-config && fail "an opted-out launch still passes --strict-mcp-config"
  [ -z "$(disallowed_arg "$l")" ] || fail "an opted-out launch still removes tools: $(disallowed_arg "$l")"
  assert_contains "$l" "--settings '{\"feedbackDrafts\":\"off\",\"attribution\":{\"commit\":\"\",\"pr\":\"\",\"sessionUrl\":false}}'" \
    "an opted-out launch does not keep the inline session settings"
  assert_absent "$HOME_DIR/state/$ID.claude-settings.json" "an opted-out launch wrote lean settings"
  pass "config/keep-full-claude-workers keeps the full Claude worker session"
}

test_pinned_config_folder_is_the_one_enumerated() {
  local out rc s other
  make_case cfgdir claude
  other=$CASE_DIR/claude-work
  skill "$other/skills" work-only
  out=$(FM_TEST_CLAUDE_CONFIG_DIR="$other" spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "claude spawn with CLAUDE_CONFIG_DIR should succeed"$'\n'"$out"
  s=$(settings_arg "$(launch)")
  jq_true "$s" '.skillOverrides["work-only"] == "off" and (.skillOverrides | has("user-extra") | not)' \
    "lean settings did not enumerate the worker's own Claude folder"
  pass "lean settings enumerate the Claude folder the worker launches with"
}

test_pane_config_folder_is_the_one_enumerated() {
  local out rc s other
  make_case panecfg claude
  other=$CASE_DIR/pane-claude
  skill "$other/skills" pane-only
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "claude spawn without CLAUDE_CONFIG_DIR should succeed"$'\n'"$out"
  s=$(settings_arg "$(launch)" CLAUDE_CONFIG_DIR="$other")
  jq_true "$s" '.skillOverrides["pane-only"] == "off" and (.skillOverrides | has("user-extra") | not)' \
    "lean settings did not enumerate the Claude folder the worker's pane supplies"
  pass "lean settings enumerate the Claude folder the worker's own pane environment selects"
}

test_pane_refuses_a_malformed_allowlist_before_claude() {
  local out rc
  make_case panebad claude
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "claude spawn should succeed"$'\n'"$out"
  printf '%s\n' 'bad entry' > "$HOME_DIR/config/crew-skill-allowlist"
  run_pane "$(launch)" && fail "a pane with a malformed allowlist still ran the launch"
  assert_absent "$CASE_DIR/claude-started" "a pane with a malformed allowlist still started claude"
  assert_contains "$(cat "$CASE_DIR/pane.out")" "malformed entry 'bad entry'" "the pane refusal does not name the malformed entry"
  pass "a lean launch refuses in its pane, before claude starts, when the allowlist became malformed"
}

test_trailer_opt_in_keeps_attribution_off_the_lean_settings() {
  local out rc s
  make_case trailers claude
  : > "$HOME_DIR/config/keep-ai-trailers"
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "claude spawn with keep-ai-trailers should succeed"$'\n'"$out"
  s=$(settings_arg "$(launch)")
  jq_true "$s" '.feedbackDrafts == "off" and (has("attribution") | not) and .disableBundledSkills == true' \
    "lean settings did not honor config/keep-ai-trailers"
  pass "lean settings honor config/keep-ai-trailers"
}

test_other_runtime_is_unchanged() {
  local out rc l
  make_case codex codex
  out=$(spawn "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "codex spawn should succeed"$'\n'"$out"
  l=$(launch)
  assert_not_contains "$l" "--strict-mcp-config" "a codex launch received a Claude lean flag"
  assert_absent "$HOME_DIR/state/$ID.claude-settings.json" "a codex launch wrote Claude lean settings"
  pass "a non-Claude worker launch is unchanged"
}

test_claude_ship_launch_is_lean_and_keeps_its_hooks
test_scout_launch_is_lean
test_exclude_tools_add_to_the_lean_list
test_home_allowlist_replaces_the_default
test_main_checkout_skills_are_turned_off
test_failed_fresh_spawn_removes_its_lean_settings
test_malformed_allowlist_refuses_before_provisioning
test_opt_out_keeps_the_full_session
test_pinned_config_folder_is_the_one_enumerated
test_pane_config_folder_is_the_one_enumerated
test_pane_refuses_a_malformed_allowlist_before_claude
test_trailer_opt_in_keeps_attribution_off_the_lean_settings
test_other_runtime_is_unchanged
