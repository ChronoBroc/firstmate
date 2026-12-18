#!/usr/bin/env bash
# Secondmate lifecycle ownership controls for tests/fm-busy-adapter-wiring.test.sh,
# which sources this file and runs test_secondmate_lifecycle_writers_require_child_ownership.
# They drive the generated adapter artifacts with that suite's spawn and
# drive_* helpers, so this file defines functions only.

# A refused duplicate in a secondmate home shares the parent's busy generation.
# Each generated lifecycle writer runs once under a session whose child-home
# lock names a different live harness, then under the session the lock names.
# A different live harness for a child-home lock to name. Stopping it ends
# its sleep child too, so nothing outlives the case holding the suite's output.
sm_lifecycle_holder_start() { # <fake-harness>
  "$1" -c 'sleep 60; exit 0' 7>&- 2>/dev/null &
  SM_LIFECYCLE_HOLDER=$!
}

sm_lifecycle_holder_stop() {
  pkill -P "$SM_LIFECYCLE_HOLDER" 2>/dev/null
  kill "$SM_LIFECYCLE_HOLDER" 2>/dev/null
  wait "$SM_LIFECYCLE_HOLDER" 2>/dev/null
}

sm_lifecycle_run() { # <sm> <harness> <owner|refused|unlocked> <command...>
  local sm=$1 fake="$TMP_ROOT/fake-harness/$2" role=$3 status
  shift 3
  mkdir -p "$TMP_ROOT/fake-harness"
  [ -e "$fake" ] || ln -s /bin/bash "$fake"
  if [ "$role" = refused ]; then
    sm_lifecycle_holder_start "$fake"
    printf '%s\n' "$SM_LIFECYCLE_HOLDER" > "$sm/state/.lock"
  fi
  # shellcheck disable=SC2016 # Expanded by the fake harness shell.
  env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID FM_TEST_LOCK="$sm/state/.lock" FM_TEST_ROLE="$role" "$fake" -c \
    '[ "$FM_TEST_ROLE" != owner ] || printf "%s\n" "$$" > "$FM_TEST_LOCK"; "$@"; status=$?; exit "$status"' \
    "$fake" "$@" >/dev/null 2>&1
  status=$?
  [ "$role" != refused ] || sm_lifecycle_holder_stop
  return "$status"
}

if [ "$(uname)" = Darwin ]; then
  sm_lifecycle_mtime() { /usr/bin/stat -f %m "$1"; }
else
  sm_lifecycle_mtime() { stat -c %Y "$1"; }
fi

sm_lifecycle_records() { # <state> <id>
  local f
  for f in busy-state busy-gen progress model-stream model-stream-order model-progress turn-ended; do
    [ -e "$1/$2.$f" ] || continue
    printf '%s %s %s\n' "$f" "$(cksum < "$1/$2.$f")" "$(sm_lifecycle_mtime "$1/$2.$f")"
  done
}

# One generated Pi extension instance keeps its accepted stream request while
# the child-home lock moves between it and a different live harness, so stream
# progress and close are refused or applied against the same open request.
SM_STREAM_DRIVER='
import { pathToFileURL } from "node:url";
import { createInterface } from "node:readline";
const mod = await import(pathToFileURL(process.env.EXT_PATH).href);
const h = {};
mod.default({ on: (n, f) => { h[n] = f; }, events: { on: (n, f) => { h[n] = f; } } });
const ctx = { isIdle: () => true };
let clock = Date.now(), n = 0;
Date.now = () => clock;
for await (const line of createInterface({ input: process.stdin })) {
  if (line === "quit") break;
  clock += 2000; n += 1;
  if (line === "open") await h.context({ messages: [] }, ctx);
  if (line === "progress") await h.message_update({ message: { role: "assistant", content: [{ type: "thinking", thinking: "step " + n }] } }, ctx);
  if (line === "close") await h.message_end({ message: { role: "assistant" } }, ctx);
  process.stdout.write("done\n");
}
process.exit(0);'

sm_stream_step() { # <owner|refused> <open|progress|close>
  local tries=0
  if [ "$1" = owner ]; then
    printf '%s\n' "$SM_STREAM_PID" > "$SM_STREAM_SM/state/.lock"
  else
    printf '%s\n' "$SM_LIFECYCLE_HOLDER" > "$SM_STREAM_SM/state/.lock"
  fi
  SM_STREAM_STEPS=$((SM_STREAM_STEPS + 1))
  printf '%s\n' "$2" >&7
  while [ "$(grep -c . "$SM_STREAM_OUT")" -lt "$SM_STREAM_STEPS" ]; do
    tries=$((tries + 1))
    [ "$tries" -le 300 ] || return 1
    sleep 0.1
  done
}

sm_stream_rev() { # <record>
  sed -n 's/.* rev=\([0-9]*\) .*/\1/p' "$1"
}

# <label> <sm> <state> <id> <ext>
check_sm_stream_ownership() {
  local label=$1 state=$3 id=$4 fake="$TMP_ROOT/fake-harness/pi" dir before rev
  SM_STREAM_SM=$2
  dir=$(mktemp -d "$TMP_ROOT/stream.XXXXXX")
  mkfifo "$dir/in"
  : > "$dir/out"
  SM_STREAM_OUT=$dir/out SM_STREAM_STEPS=0
  exec 7<>"$dir/in"
  mkdir -p "$TMP_ROOT/fake-harness"
  [ -e "$fake" ] || ln -s /bin/bash "$fake"
  # shellcheck disable=SC2016 # Expanded by the fake harness shell.
  env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID EXT_PATH="$5" "$fake" -c \
    'node --input-type=module -e "$1"; status=$?; exit "$status"' "$fake" "$SM_STREAM_DRIVER" <"$dir/in" >"$dir/out" 2>/dev/null 7>&- &
  SM_STREAM_PID=$!
  sm_lifecycle_holder_start "$fake"

  sm_stream_step owner open || fail "$label: the stream driver did not answer"
  rev=$(sm_stream_rev "$state/$id.model-stream")
  [ "$rev" = 1 ] || fail "$label: the owner's open did not record an accepted request, got rev '$rev'"
  before=$(sm_lifecycle_records "$state" "$id")
  sm_stream_step refused progress || fail "$label: the stream driver did not answer"
  [ "$(sm_lifecycle_records "$state" "$id")" = "$before" ] \
    || fail "$label: a refused session's stream progress changed the parent's records"
  sm_stream_step owner progress || fail "$label: the stream driver did not answer"
  [ "$(sm_stream_rev "$state/$id.model-stream")" = 2 ] && [ "$(sm_stream_rev "$state/$id.model-progress")" = 2 ] \
    || fail "$label: the owner's stream progress did not advance the accepted request"
  before=$(sm_lifecycle_records "$state" "$id")
  sm_stream_step refused close || fail "$label: the stream driver did not answer"
  [ "$(sm_lifecycle_records "$state" "$id")" = "$before" ] && [ -e "$state/$id.model-stream" ] \
    || fail "$label: a refused session's stream close changed the parent's records"
  sm_stream_step owner open || fail "$label: the stream driver did not answer"
  sm_stream_step owner close || fail "$label: the stream driver did not answer"
  [ ! -e "$state/$id.model-stream" ] || fail "$label: the owner's stream close did not clear stream evidence"

  printf 'quit\n' >&7
  exec 7>&-
  sm_lifecycle_holder_stop
  wait "$SM_STREAM_PID" 2>/dev/null
  rm -rf "$dir"
}

# <label> <sm> <state> <id> <harness> <expected verdict or -> <command...>
check_sm_lifecycle_writer() {
  local label=$1 sm=$2 state=$3 id=$4 harness=$5 expect=$6 before out
  shift 6
  touch -t 202001010000 "$state/$id.progress"
  before=$(sm_lifecycle_records "$state" "$id")
  sm_lifecycle_run "$sm" "$harness" refused "$@"
  [ "$(sm_lifecycle_records "$state" "$id")" = "$before" ] \
    || fail "$label: a refused secondmate session changed the parent's busy records"
  sm_lifecycle_run "$sm" "$harness" owner "$@"
  [ "$(sm_lifecycle_records "$state" "$id")" != "$before" ] \
    || fail "$label: the owning secondmate session's event did not reach the parent's busy records"
  [ "$expect" = - ] || {
    out=$(classify "$harness" "$id" "$state")
    [ "$out" = "$expect" ] || fail "$label: the owner's event must classify '$expect', got '$out'"
  }
}

# <label> <owner|unlocked> <sm> <state> <id> <harness> <command...>: the
# session is still refused, for evidence the caller has made unusable.
check_sm_owner_refused() {
  local label=$1 role=$2 sm=$3 state=$4 id=$5 harness=$6 before
  shift 6
  before=$(sm_lifecycle_records "$state" "$id")
  sm_lifecycle_run "$sm" "$harness" "$role" "$@"
  [ "$(sm_lifecycle_records "$state" "$id")" = "$before" ] \
    || fail "$label: a session that cannot prove it owns the child home changed the parent's busy records"
}

# Remove search permission from the child state directory; false, with the
# permission restored, when this identity can still search it.
sm_deny_state_search() { # <sm>
  chmod a-x "$1/state"
  if ( cd "$1/state" ) 2>/dev/null; then
    chmod u+x "$1/state"
    printf 'skip - search permission is not enforced for this identity\n'
    return 1
  fi
}

# Partial ownership evidence in a child home that no session has locked is
# refused like an unverified owner. Only a home with none of it is fresh.
check_sm_incomplete_evidence() { # <sm> <state> <id> <harness> <command...>
  local sm=$1 state=$2 id=$3 harness=$4 name before
  shift 4
  for name in .lock .lock-format .lock-session .lock-owner .lock-pending .main-sessions; do
    rm -rf "$sm/state/$name"
  done
  mkdir "$sm/state/.lock-pending"
  check_sm_owner_refused "$harness interrupted publication" unlocked "$sm" "$state" "$id" "$harness" "$@"
  rmdir "$sm/state/.lock-pending"
  for name in .lock-session .lock-format .lock-owner .main-sessions; do
    ln -s "$sm/state/missing$name" "$sm/state/$name"
    check_sm_owner_refused "$harness dangling $name" unlocked "$sm" "$state" "$id" "$harness" "$@"
    rm -f "$sm/state/$name"
  done
  before=$(sm_lifecycle_records "$state" "$id")
  sm_lifecycle_run "$sm" "$harness" unlocked "$@"
  [ "$(sm_lifecycle_records "$state" "$id")" != "$before" ] \
    || fail "$harness: an event from a genuinely fresh child home did not reach the parent's busy records"
}

# A fresh spawn exposes the generated wiring before it publishes the parent's
# task metadata, so the writer must bind the child home from the hook itself.
sm_unpublish_meta() { # <state> <id>
  mv "$1/$2.meta" "$1/$2.meta.unpublished" || fail "cannot hide $2's metadata"
}

test_secondmate_lifecycle_writers_require_child_ownership() {
  local case_dir sm state id out plugin ext version
  export -f run_claude_hook drive_oc_plugin drive_pi_ext

  case_dir="$TMP_ROOT/sm-own-claude" id=sm-own-claude sm="$case_dir/sm" state="$case_dir/primary/state"
  out=$(spawn_secondmate_harness "$case_dir" "$id" claude) || fail "claude secondmate spawn failed: $out"
  out="$state/$id.claude-settings.json"
  check_sm_lifecycle_writer "claude UserPromptSubmit" "$sm" "$state" "$id" claude "busy claude-hook" run_claude_hook "$out" UserPromptSubmit
  check_sm_lifecycle_writer "claude PreToolUse" "$sm" "$state" "$id" claude "busy claude-hook" run_claude_hook "$out" PreToolUse
  check_sm_lifecycle_writer "claude StopFailure" "$sm" "$state" "$id" claude "idle claude-hook" run_claude_hook "$out" StopFailure
  check_sm_lifecycle_writer "claude SessionEnd" "$sm" "$state" "$id" claude "idle claude-hook" run_claude_hook "$out" SessionEnd
  if sm_deny_state_search "$sm"; then
    check_sm_owner_refused "claude unsearchable child state" owner "$sm" "$state" "$id" claude run_claude_hook "$out" UserPromptSubmit
    chmod u+x "$sm/state"
  fi

  for version in 1.4.0 2.0.21; do
    case_dir="$TMP_ROOT/sm-own-oc-$version" id="sm-own-oc-${version%%.*}" sm="$case_dir/sm" state="$case_dir/primary/state"
    out=$(SECONDMATE_HARNESS_VERSION=$version spawn_secondmate_harness "$case_dir" "$id" opencode) \
      || fail "opencode $version secondmate spawn failed: $out"
    plugin="$sm/.opencode/plugins/fm-busy-state.js"
    sm_unpublish_meta "$state" "$id"
    if [ "$version" = 1.4.0 ]; then
      check_sm_lifecycle_writer "opencode $version busy" "$sm" "$state" "$id" opencode "busy opencode-plugin" drive_oc_plugin "$plugin" "$(oc_status ses_main busy)"
      check_sm_lifecycle_writer "opencode $version idle" "$sm" "$state" "$id" opencode "idle opencode-plugin" drive_oc_plugin "$plugin" "$(oc_status ses_main busy)" "$(oc_idle ses_main)"
    else
      check_sm_lifecycle_writer "opencode $version busy" "$sm" "$state" "$id" opencode "busy opencode-plugin" drive_oc_plugin "$plugin" "$(oc_exec_started ses_main)"
      check_sm_lifecycle_writer "opencode $version idle" "$sm" "$state" "$id" opencode "idle opencode-plugin" drive_oc_plugin "$plugin" "$(oc_exec_started ses_main)" "$(oc_exec_terminal ses_main succeeded)"
    fi
  done

  for harness in pi pi-signed; do
    case_dir="$TMP_ROOT/sm-own-$harness" id="sm-own-$harness" sm="$case_dir/sm" state="$case_dir/primary/state"
    out=$(FM_STREAM_SILENT_MAX_SECS=300 SECONDMATE_HARNESS_VERSION=1.2.0 spawn_secondmate_harness "$case_dir" "$id" "$harness") \
      || fail "$harness secondmate spawn failed: $out"
    ext="$state/$id.pi-ext.ts"
    sm_unpublish_meta "$state" "$id"
    check_sm_lifecycle_writer "$harness agent_start" "$sm" "$state" "$id" pi "busy pi-ext" drive_pi_ext "$ext" agent-start
    check_sm_lifecycle_writer "$harness stream open" "$sm" "$state" "$id" pi "busy pi-ext" drive_pi_ext "$ext" context
    [ -e "$state/$id.model-stream" ] || fail "$harness: the owner's context did not open stream evidence"
    check_sm_stream_ownership "$harness stream" "$sm" "$state" "$id" "$ext"
    check_sm_lifecycle_writer "$harness progress" "$sm" "$state" "$id" pi "busy pi-ext" drive_pi_ext "$ext" progress
    check_sm_lifecycle_writer "$harness agent_settled" "$sm" "$state" "$id" pi "idle pi-ext" drive_pi_ext "$ext" settle-idle
  done

  case_dir="$TMP_ROOT/sm-own-omp" id=sm-own-omp sm="$case_dir/sm" state="$case_dir/primary/state"
  out=$(spawn_secondmate_harness "$case_dir" "$id" omp) || fail "omp secondmate spawn failed: $out"
  ext="$state/$id.omp-ext.ts"
  sm_unpublish_meta "$state" "$id"
  printf '%s' "$id" > "$sm/.fm-secondmate-home"
  check_sm_lifecycle_writer "omp agent_start" "$sm" "$state" "$id" omp "busy omp-ext" drive_pi_ext "$ext" agent-start
  printf '%s\nother\n' "$id" > "$sm/.fm-secondmate-home"
  check_sm_owner_refused "omp marker naming more than this mate" owner "$sm" "$state" "$id" omp drive_pi_ext "$ext" agent-end
  printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
  if sm_deny_state_search "$sm"; then
    check_sm_owner_refused "omp unsearchable child state" owner "$sm" "$state" "$id" omp drive_pi_ext "$ext" agent-end
    chmod u+x "$sm/state"
  fi
  check_sm_incomplete_evidence "$sm" "$state" "$id" omp drive_pi_ext "$ext" agent-start
  check_sm_lifecycle_writer "omp agent_end" "$sm" "$state" "$id" omp "idle omp-ext" drive_pi_ext "$ext" agent-end
  pass "every generated secondmate lifecycle writer is refused for a non-owning session and applied for the owner"
}
