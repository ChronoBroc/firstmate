#!/usr/bin/env bash
# Tests for bounded foreground watcher checkpoints used by Codex supervision.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-checkpoint)

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

wait_for_checkpoint_lock() {
  local home=$1 i=0
  while [ "$i" -lt 100 ]; do
    if [ -s "$home/state/.watch.lock/pid" ] \
      && [ -e "$home/state/.last-watcher-beat" ]; then
      return 0
    fi
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

test_quiet_checkpoint_exits_124_cleanly() {
  local home out err status
  home=$(make_home quiet)
  out="$home/out.txt"
  err="$home/err.txt"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 1 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "quiet checkpoint exit"
  assert_contains "$(cat "$out")" "checkpoint: no actionable wake within 1s" "quiet checkpoint line missing"
  assert_absent "$home/state/.watch.lock/pid" "watch lock pid survived quiet checkpoint timeout"
  pass "quiet checkpoint exits 124 with a clean checkpoint line and no live lock"
}

# Copy the checkpoint into <home>/root/bin and build <home>/fixture-bin, a
# PATH holding only the named host tools, so stubs decide which timeout runs.
make_isolated_checkpoint() {  # <home> <tool...>
  local home=$1 tool tool_path
  shift
  mkdir -p "$home/root/bin" "$home/fixture-bin"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  for tool in "$@"; do
    tool_path=$(command -v "$tool") || fail "could not locate $tool for the isolated checkpoint fixture"
    ln -s "$tool_path" "$home/fixture-bin/$tool"
  done
}

write_non_gnu_timeout_stub() {  # <path>
  cat > "$1" <<'SH'
#!/bin/bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'uutils 0.12.0'
  exit 0
fi
exit 137
SH
  chmod +x "$1"
}

# A GNU stub records its name and arguments, then reports a timeout.
write_gnu_timeout_stub() {  # <path>
  cat > "$1" <<'SH'
#!/bin/bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'timeout (GNU coreutils) 9.5'
  exit 0
fi
printf '%s' "${0##*/}" >> "$FM_HOME/timeout-calls"
printf ' %s' "$@" >> "$FM_HOME/timeout-calls"
printf '\n' >> "$FM_HOME/timeout-calls"
exit 124
SH
  chmod +x "$1"
}

expect_gnu_timeout_call() {  # <home> <command-name> <label>
  local home=$1 name=$2 label=$3 status
  status=0
  PATH="$home/fixture-bin" FM_HOME="$home" FM_SIGNAL_GRACE=1 \
    "$home/root/bin/fm-watch-checkpoint.sh" --seconds 1 >"$home/out.txt" 2>"$home/err.txt" || status=$?
  expect_code 124 "$status" "$label checkpoint exit"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 1s" \
    "$label did not return a quiet checkpoint"
  [ "$(cat "$home/timeout-calls" 2>/dev/null)" = "$name --signal=INT --kill-after=5s 1 $home/root/bin/fm-watch.sh" ] \
    || fail "$label did not run $name with the watcher bound: $(cat "$home/timeout-calls" 2>/dev/null)"
}

test_gnu_timeout_runs_the_watcher_bound() {
  local home
  home=$(make_home gnu-timeout)
  make_isolated_checkpoint "$home" bash dirname mktemp rm grep cat
  write_gnu_timeout_stub "$home/fixture-bin/timeout"
  write_gnu_timeout_stub "$home/fixture-bin/gtimeout"
  expect_gnu_timeout_call "$home" timeout "GNU timeout"
  pass "GNU timeout runs the watcher with the INT signal and kill-after bound"
}

test_non_gnu_timeout_uses_gnu_gtimeout() {
  local home
  home=$(make_home non-gnu-timeout-gtimeout)
  make_isolated_checkpoint "$home" bash dirname mktemp rm grep cat
  write_non_gnu_timeout_stub "$home/fixture-bin/timeout"
  write_gnu_timeout_stub "$home/fixture-bin/gtimeout"
  expect_gnu_timeout_call "$home" gtimeout "GNU gtimeout"
  pass "non-GNU timeout yields to GNU gtimeout with the INT signal and kill-after bound"
}

test_non_gnu_timeout_falls_back_to_perl_before_escalating() {
  local home fallback_bin status watcher_pid
  home=$(make_home non-gnu-timeout)
  fallback_bin="$home/fixture-bin"
  make_isolated_checkpoint "$home" bash dirname mktemp rm perl grep cat
  write_non_gnu_timeout_stub "$fallback_bin/timeout"
  cat > "$home/root/bin/fm-watch.sh" <<'PL'
#!/usr/bin/env perl
use strict;
use warnings;
$SIG{INT} = sub {
  open my $int_file, '>', "$ENV{FM_HOME}/int-received" or die "open INT marker: $!";
  close $int_file;
};
open my $pid_file, '>', "$ENV{FM_HOME}/watcher.pid" or die "open pid file: $!";
printf {$pid_file} "%s\n", $$;
close $pid_file;
my $cleanup_deadline = time + 7;
while ((my $left = $cleanup_deadline - time) > 0) {
  sleep $left;
}
open my $cleanup_file, '>', "$ENV{FM_HOME}/cleanup-reached" or die "open cleanup marker: $!";
print {$cleanup_file} "reached\n";
close $cleanup_file;
END {
  if (open my $exit_file, '>', "$ENV{FM_HOME}/natural-exit") {
    print {$exit_file} "natural\n";
  }
}
sleep 20;
PL
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-watch.sh"

  status=0
  PATH="$fallback_bin" FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_WATCHER_CLEANUP_LOCK_BOUND=8 \
    "$home/root/bin/fm-watch-checkpoint.sh" --seconds 1 >"$home/out.txt" 2>"$home/err.txt" || status=$?

  expect_code 124 "$status" "Perl fallback checkpoint exit"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 1s" \
    "Perl fallback did not return a quiet checkpoint"
  [ -e "$home/int-received" ] || fail "the Perl fallback did not deliver INT to the watcher"
  [ -e "$home/cleanup-reached" ] || fail "the Perl fallback killed the watcher before its 8-second cleanup bound"
  [ ! -e "$home/natural-exit" ] || fail "the INT-surviving watcher exited naturally instead of being killed"
  [ -s "$home/watcher.pid" ] || fail "the INT-surviving watcher did not start"
  watcher_pid=$(cat "$home/watcher.pid")
  if kill -0 "$watcher_pid" 2>/dev/null; then
    fail "the watcher survived the Perl fallback KILL escalation"
  fi
  pass "non-GNU timeout falls back to Perl and honors the cleanup bound before escalating"
}

test_announced_recovery_is_not_reannounced_by_next_checkpoint() {
  local home out err status marker
  home=$(make_home announced-recovery)
  out="$home/out.txt"
  err="$home/err.txt"
  append_wake "$home/state" check buried 'check: unacknowledged durable wake' \
    || fail "could not append the unacknowledged durable wake"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "first recovery checkpoint exit"
  assert_contains "$(cat "$out")" "check: rearm-resurface" \
    "first checkpoint did not announce the pending recovery"
  marker=$(cat "$home/state/.watcher-down")
  case "$marker" in
    announced:downtime:*) ;;
    *) fail "first checkpoint did not leave an announced generation: $marker" ;;
  esac
  [ -s "$home/state/.wake-queue" ] \
    || fail "durable wake did not stay unacknowledged after the announcement"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 1 >"$out" 2>"$err" || status=$?

  expect_code 124 "$status" "announced recovery checkpoint exit"
  assert_contains "$(cat "$out")" "checkpoint: no actionable wake within 1s" \
    "announced recovery checkpoint did not supervise for its bound"
  assert_not_contains "$(cat "$out")" "check: rearm-resurface" \
    "announced recovery was reannounced by the next checkpoint"
  [ "$(cat "$home/state/.watcher-down")" = "$marker" ] \
    || fail "announced recovery checkpoint changed the outstanding generation"
  grep "$(printf '\tcheck\tburied\tcheck: unacknowledged durable wake')" \
    "$home/state/.wake-queue" >/dev/null \
    || fail "unacknowledged durable wake was not retained"
  pass "an announced recovery is not reannounced by the next foreground checkpoint"
}

test_hostless_recovery_stays_quiet() {
  local home kind status
  for kind in empty routine; do
    home=$(make_home "hostless-$kind")
    : > "$home/config/supervision-host-off"
    printf 'pending:downtime:unreported.1.aaa\n' > "$home/state/.watcher-down"
    if [ "$kind" = routine ]; then
      printf 'project=demo\nwindow=fm-demo\nharness=claude\n' > "$home/state/demo.meta"
      printf '1\t1\tsignal\tdemo.turn-ended\tsignal: %s/state/demo.turn-ended\n' "$home" > "$home/state/.wake-queue"
    fi
    status=0
    FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
      "$CHECKPOINT" --seconds 4 >"$home/out" 2>"$home/err" || status=$?
    expect_code 124 "$status" "hostless $kind recovery reached main: $(cat "$home/out" "$home/err")"
    if [ "$kind" = routine ]; then
      grep -q 'demo.turn-ended' "$home/state/.wake-queue" || fail "routine row was lost"
      mkdir "$home/state/late.status"
      status=0
      FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
        "$CHECKPOINT" --seconds 12 >"$home/out" 2>"$home/err" || status=$?
      expect_code 0 "$status" "a routine recovery kept off main was not routed again: $(cat "$home/out" "$home/err")"
      assert_contains "$(cat "$home/out")" "check: rearm-resurface" "newly unreadable work after a routine recovery missing"
    fi
  done
  pass "hostless checkpoints keep empty and routine downtime recoveries off main until work for main appears"
}

test_hostless_unsafe_recovery_reaches_main() {
  local home kind status
  for kind in blank unreadable; do
    home=$(make_home "hostless-$kind")
    : > "$home/config/supervision-host-off"
    printf 'pending:downtime:unsafe.1.aaa\n' > "$home/state/.watcher-down"
    case "$kind" in
      blank) printf '\n' > "$home/state/.wake-queue" ;;
      unreadable) mkdir "$home/state/demo.status" ;;
    esac
    status=0
    FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
      "$CHECKPOINT" --seconds 12 >"$home/out" 2>"$home/err" || status=$?
    expect_code 0 "$status" "hostless $kind recovery exit"
    assert_contains "$(cat "$home/out")" "check: rearm-resurface" "hostless $kind recovery missing"
  done
  pass "hostless recovery sends blank records and unreadable sources to main"
}

# A checkpoint bound that ends while the hostless recovery query still waits
# delivered nothing, so the announcement it made must stay retryable
# (docs/watcher-continuity.md "Recovery routing").
test_hostless_recovery_interrupted_during_query_stays_pending() {
  local home holder status marker i=0
  home=$(make_home hostless-interrupted)
  : > "$home/config/supervision-host-off"
  : > "$home/state/branch-outcomes.jsonl"
  printf 'pending:downtime:interrupted.1.aaa\n' > "$home/state/.watcher-down"
  FM_HOME="$home" bash -c '
    . "$1"
    fm_lock_try_acquire "$STATE/.branch-outcomes.lock" || exit 1
    trap "fm_lock_release \"$STATE/.branch-outcomes.lock\"" EXIT
    j=0
    while [ ! -e "$2" ] && [ "$j" -lt 300 ]; do sleep 0.1; j=$((j + 1)); done
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$home/lock-release" &
  holder=$!
  while [ ! -e "$home/state/.branch-outcomes.lock" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$home/state/.branch-outcomes.lock" ] || fail "fixture: the outcome lock was not held"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_STATUS_PRESENTATION_LOCK_TIMEOUT=60 \
    "$CHECKPOINT" --seconds 2 >"$home/out" 2>"$home/err" || status=$?
  : > "$home/lock-release"
  wait "$holder" 2>/dev/null || true
  expect_code 124 "$status" "interrupted hostless recovery: $(cat "$home/out" "$home/err")"
  marker=$(cat "$home/state/.watcher-down")
  [ "$marker" = "pending:downtime:interrupted.1.aaa" ] \
    || fail "an interrupted recovery decision left the announcement unretryable: $marker"
  pass "a hostless recovery interrupted during its query stays pending for the next checkpoint"
}

# A stale singleton means a watcher died before its close publication. Its
# announcement stays delivered only when its identity-bound delivery record
# shows the recovery close (docs/watcher-continuity.md "Recovery routing");
# otherwise a replacement interrupted before routing it leaves it pending.
make_reclaimed_home() {  # <name>; prints the home
  local home dead_pid=999999
  home=$(make_home "$1")
  : > "$home/config/supervision-host-off"
  printf 'announced:downtime:reclaimed.1.aaa\n' > "$home/state/.watcher-down"
  while kill -0 "$dead_pid" 2>/dev/null; do dead_pid=$((dead_pid + 1)); done
  mkdir "$home/state/.watch.lock"
  printf '%s\n' "$dead_pid" > "$home/state/.watch.lock/pid"
  printf 'dead-watcher-identity\n' > "$home/state/.watch.lock/pid-identity"
  printf '%s\n' "$home"
}

test_reclaimed_recovery_interrupted_before_routing_stays_pending() {
  local home holder status i=0
  home=$(make_reclaimed_home reclaimed-interrupted)
  mkdir "$home/state/late.status"
  FM_HOME="$home" bash -c '
    . "$1"
    fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || exit 1
    trap "fm_lock_release \"$FM_WAKE_QUEUE_LOCK\"" EXIT
    j=0
    while [ ! -e "$2" ] && [ "$j" -lt 300 ]; do sleep 0.1; j=$((j + 1)); done
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$home/lock-release" &
  holder=$!
  while [ ! -e "$home/state/.wake-queue.lock" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$home/state/.wake-queue.lock" ] || fail "fixture: the queue lock was not held"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 2 >"$home/out" 2>"$home/err" || status=$?
  expect_code 124 "$status" "interrupted reclaimed recovery: $(cat "$home/out" "$home/err")"
  assert_not_contains "$(cat "$home/out")" "check: rearm-resurface" "an interrupted replacement delivered a wake"
  [ ! -e "$home/state/.watch.lock" ] || fail "the stale singleton was not reclaimed and released"
  [ "$(cat "$home/state/.watcher-down")" = "pending:downtime:reclaimed.1.aaa" ] \
    || fail "the undelivered reclaimed announcement is not pending: $(cat "$home/state/.watcher-down")"
  : > "$home/lock-release"
  wait "$holder" 2>/dev/null || true
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 12 >"$home/out" 2>"$home/err" || status=$?
  expect_code 0 "$status" "a reclaimed recovery interrupted before routing was lost: $(cat "$home/out" "$home/err")"
  assert_contains "$(cat "$home/out")" "check: rearm-resurface" "reclaimed recovery with unreadable work missing"
  pass "a reclaimed undelivered recovery interrupted before routing reaches main at the next checkpoint"
}

test_reclaimed_delivered_recovery_is_not_routed_again() {
  local home status pid
  home=$(make_reclaimed_home reclaimed-delivered)
  pid=$(cat "$home/state/.watch.lock/pid")
  printf '%s\tdead-watcher-identity\tcheck: rearm-resurface\n' "$pid" > "$home/state/.watch-deliveries.log"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 4 >"$home/out" 2>"$home/err" || status=$?
  expect_code 124 "$status" "a delivered reclaimed recovery was routed again: $(cat "$home/out" "$home/err")"
  [ "$(cat "$home/state/.watcher-down")" = "announced:downtime:reclaimed.1.aaa" ] \
    || fail "the delivered reclaimed announcement was reopened: $(cat "$home/state/.watcher-down")"
  [ ! -e "$home/state/.watch.lock" ] || fail "the stale singleton was not reclaimed and released"
  pass "a reclaimed recovery its dead watcher recorded delivering is not routed again"
}

test_never_announced_recovery_is_announced_once() {
  local home out err status
  home=$(make_home pending-recovery)
  out="$home/out.txt"
  err="$home/err.txt"
  printf 'blocked [key=outage]: unseen work during downtime\n' > "$home/state/outage.status"
  printf 'pending:downtime:unreported.1.aaa\n' > "$home/state/.watcher-down"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?

  expect_code 0 "$status" "pending recovery checkpoint exit"
  [ "$(grep -c '^check: rearm-resurface$' "$out" || true)" -eq 1 ] \
    || fail "never-announced recovery did not surface exactly once: $(cat "$out")"
  [ "$(cat "$home/state/.watcher-down")" = 'announced:downtime:unreported.1.aaa' ] \
    || fail "never-announced recovery did not retain its announced generation"
  pass "a never-announced recovery still surfaces once from a foreground checkpoint"
}

test_queue_append_during_checkpoint_still_resurfaces() {
  local home out err status checkpoint_pid
  home=$(make_home queue-append)
  out="$home/out.txt"
  err="$home/err.txt"

  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" &
  checkpoint_pid=$!
  wait_for_checkpoint_lock "$home" || {
    kill "$checkpoint_pid" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail "queue-append checkpoint did not take the watcher lock"
  }
  append_wake "$home/state" check concurrent 'check: appended during checkpoint' \
    || fail "could not append a durable wake during the checkpoint"
  status=0
  wait "$checkpoint_pid" || status=$?

  expect_code 0 "$status" "queue-append checkpoint exit"
  assert_contains "$(cat "$out")" "check: rearm-resurface" \
    "queue append during checkpoint did not resurface"
  grep "$(printf '\tcheck\tconcurrent\tcheck: appended during checkpoint')" \
    "$home/state/.wake-queue" >/dev/null \
    || fail "queue append was not retained durably after checkpoint recovery"
  pass "a queue append during a foreground checkpoint still resurfaces"
}

test_signal_passes_through_and_exits_zero() {
  local home out err status drained
  home=$(make_home signal)
  out="$home/out.txt"
  err="$home/err.txt"
  (
    sleep 1
    printf 'done: synthetic wake\n' > "$home/state/demo.status"
  ) &
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 8 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "signal checkpoint exit"
  assert_contains "$(cat "$out")" "signal:" "signal wake was not passed through"
  drained=$(FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh")
  assert_contains "$drained" $'\tsignal\tdemo.status\t' "signal wake was not queued durably"
  pass "checkpoint passes through a real watcher wake and leaves the queue for drain"
}

test_registered_check_uses_preserved_watcher_environment() {
  local home out err status
  home=$(make_home check-env)
  out="$home/out.txt"
  err="$home/err.txt"
  cat > "$home/state/env-check.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'env check fired with FM_CHECK_INTERVAL=%s\n' "${FM_CHECK_INTERVAL:-missing}"
SH
  chmod 0700 "$home/state/env-check.check.sh"
  FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" env-check >/dev/null \
    || fail "could not register checkpoint custom check"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "check checkpoint exit"
  assert_contains "$(cat "$out")" "check:" "check wake was not passed through"
  assert_contains "$(cat "$out")" "FM_CHECK_INTERVAL=1" "watcher environment was not preserved"
  pass "checkpoint preserves watcher environment for registered custom checks"
}

test_existing_singleton_watcher_is_not_success() {
  local home out err status
  home=$(make_home singleton)
  out="$home/out.txt"
  err="$home/err.txt"
  mkdir "$home/state/.watch.lock"
  printf '%s\n' "$$" > "$home/state/.watch.lock/pid"
  status=0
  FM_HOME="$home" FM_GUARD_GRACE=300 "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 1 "$status" "singleton checkpoint exit"
  assert_contains "$(cat "$out")" "watcher: already running" "singleton watcher output was not passed through"
  assert_contains "$(cat "$err")" "outside this foreground checkpoint" "singleton watcher failure was not explained"
  pass "checkpoint rejects an existing watcher singleton as unowned"
}

# A home opted into the supervision host whose checkpoint runs a stub host in
# a fixture code root: the stub records the bound it was given, then closes
# the way $FM_HOME/host-kind says.
make_host_home() {  # <name>
  local home
  home=$(make_home "$1")
  mkdir -p "$home/root/bin"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  cat > "$home/root/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'args=%s\nprimary=%s\npark=%s\nlimit=%s\n' "$*" "${FM_SUPERVISION_HOST_PRIMARY:-}" \
  "${FM_SUPERVISION_HOST_PARK_SECONDS:-}" "${FM_SUPERVISION_HOST_PARK_LIMIT:-}" > "$FM_HOME/host-env"
case "$(cat "$FM_HOME/host-kind")" in
  boundary) printf 'supervision-host: cycle boundary - fixture\n' ;;
  handback)
    printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
    printf 'signal: demo.status\nsupervision-host: the away session could not take this wake: fixture; this wake is yours\n'
    ;;
  stood-down) printf 'supervision-host stood down: this session no longer owns supervision\n' ;;
esac
SH
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-supervision-host.sh"
  : > "$home/config/supervision-host"
  printf '%s\n' "$home"
}

run_host_checkpoint() {  # <home> <kind> [checkpoint args...]; sets STATUS
  local home=$1
  printf '%s\n' "$2" > "$home/host-kind"
  shift 2
  STATUS=0
  FM_HOME="$home" "$home/root/bin/fm-watch-checkpoint.sh" "$@" >"$home/out.txt" 2>"$home/err.txt" || STATUS=$?
}

test_host_checkpoint_bounds_the_park_by_posture() {
  local home f
  home=$(make_host_home host-bound)
  run_host_checkpoint "$home" boundary --seconds 5
  expect_code 124 "$STATUS" "a host park that reached its bound is a quiet checkpoint"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 5s" "the boundary must read as the ordinary quiet line"
  assert_contains "$(cat "$home/host-env")" $'args=park\nprimary=codex\npark=5\nlimit=1235' \
    "attended, the host must park for the checkpoint's own bound with the codex pin and a turn limit past it"
  : > "$home/state/.afk-contract"
  run_host_checkpoint "$home" boundary --seconds 5
  expect_code 124 "$STATUS" "an away park that reached its bound is a quiet checkpoint"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 3600s" "away, the bound must be raised"
  assert_contains "$(cat "$home/host-env")" 'park=3600' "away, the host must park for the away bound"
  FM_CODEX_WATCH_CHECKPOINT_AWAY=900 run_host_checkpoint "$home" boundary --seconds 5
  assert_contains "$(cat "$home/host-env")" 'park=900' "the away bound must be configurable"
  FM_CODEX_WATCH_CHECKPOINT_AWAY=900 run_host_checkpoint "$home" boundary --seconds 1000
  assert_contains "$(cat "$home/host-env")" 'park=1000' "the away bound must never shorten a longer checkpoint"
  # Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
  # QUIET), so the checkpoint keeps its attended bound beside it.
  for f in fm-afk-contract.sh fm-classify-lib.sh fm-timeout-lib.sh; do cp "$ROOT/bin/$f" "$home/root/bin/$f"; done
  rm -f "$home/state/.afk-contract"
  FM_HOME="$home" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
    || fail "fixture: could not record quiet mode"
  run_host_checkpoint "$home" boundary --seconds 5
  expect_code 124 "$STATUS" "a park beside a quiet record that reached its bound is a quiet checkpoint"
  assert_contains "$(cat "$home/host-env")" 'park=5' "beside a quiet record the host must park for the attended bound"
  pass "checkpoint: an opted-in home runs the host for the checkpoint's bound, raised only while away"
}

test_host_checkpoint_passes_a_handback_and_reports_a_stand_down() {
  local home
  home=$(make_host_home host-handback)
  run_host_checkpoint "$home" handback --seconds 5
  expect_code 0 "$STATUS" "a handed-back wake is an actionable checkpoint"
  assert_contains "$(cat "$home/out.txt")" $'signal: demo.status\nsupervision-host: the away session could not take this wake' \
    "the wake and its host line must pass through"
  assert_not_contains "$(cat "$home/out.txt")" "watcher: started" "the host's cycle status is not part of the wake"
  run_host_checkpoint "$home" stood-down --seconds 5
  expect_code 1 "$STATUS" "a host that stood down is a failed checkpoint"
  assert_contains "$(cat "$home/out.txt")" "supervision-host stood down" "the stand-down must be shown"
  pass "checkpoint: a handed-back wake passes through, and a host stand-down is a failure"
}

# The Codex owner stays file-gated: without config/supervision-host, or with
# config/supervision-host-off, the checkpoint never runs the host.
test_host_checkpoint_needs_the_file_and_honors_off() {
  local home line
  home=$(make_host_home host-gate)
  for line in - off; do
    rm -f "$home/config/supervision-host" "$home/config/supervision-host-off" "$home/host-env"
    [ "$line" = - ] || : > "$home/config/supervision-host-off"
    run_host_checkpoint "$home" boundary --seconds 1
    [ ! -e "$home/host-env" ] || fail "a Codex home whose config/supervision-host is ${line/-/absent} ran the supervision host"
  done
  pass "checkpoint: a Codex home without config/supervision-host, or with an off file, never runs the host"
}

# The real host under a fake Codex harness that holds the home's session lock.
# shellcheck disable=SC2016 # the fake harness's script expands in its own shell
test_real_host_checkpoint_ends_quietly_at_its_bound() {
  local home fakebin status
  home=$(make_home host-real)
  : > "$home/config/supervision-host"
  fakebin="$TMP_ROOT/host-real-bin"
  mkdir -p "$fakebin"
  ln -s /bin/bash "$fakebin/codex"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$fakebin/codex" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    "$0" --seconds 4
  ' "$CHECKPOINT" >"$home/out.txt" 2>"$home/err.txt" || status=$?
  expect_code 124 "$status" "a quiet host checkpoint: $(cat "$home/out.txt" "$home/err.txt")"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 4s" "the real host's boundary must read as the quiet line"
  assert_grep '	boundary	' "$home/state/.supervision-host.log" "the host must have ended its own park"
  if [ -e "$home/state/.watch.lock/pid" ] && kill -0 "$(cat "$home/state/.watch.lock/pid")" 2>/dev/null; then
    fail "a host checkpoint left its watcher running"
  fi
  pass "checkpoint: the real host ends its park at the checkpoint bound as a quiet checkpoint"
}

test_hostless_recovery_stays_quiet
test_hostless_unsafe_recovery_reaches_main
test_hostless_recovery_interrupted_during_query_stays_pending
test_reclaimed_recovery_interrupted_before_routing_stays_pending
test_reclaimed_delivered_recovery_is_not_routed_again
test_quiet_checkpoint_exits_124_cleanly
test_gnu_timeout_runs_the_watcher_bound
test_non_gnu_timeout_uses_gnu_gtimeout
test_non_gnu_timeout_falls_back_to_perl_before_escalating
test_announced_recovery_is_not_reannounced_by_next_checkpoint
test_never_announced_recovery_is_announced_once
test_queue_append_during_checkpoint_still_resurfaces
test_signal_passes_through_and_exits_zero
test_registered_check_uses_preserved_watcher_environment
test_existing_singleton_watcher_is_not_success
test_host_checkpoint_bounds_the_park_by_posture
test_host_checkpoint_passes_a_handback_and_reports_a_stand_down
test_host_checkpoint_needs_the_file_and_honors_off
test_real_host_checkpoint_ends_quietly_at_its_bound
