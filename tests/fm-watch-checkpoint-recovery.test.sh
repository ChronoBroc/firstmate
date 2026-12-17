#!/usr/bin/env bash
# Recovery-generation delivery across stale watcher singletons, restarts and
# handbacks (docs/watcher-continuity.md), split from fm-watch-checkpoint.test.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-checkpoint-recovery)

test_stale_checkpoint_recovery() {
  local mode home state marker pid status expected reader
  for mode in inherited delivered interrupted; do
    home=$(make_home "stale-$mode")
    state="$home/state"
    : > "$home/config/supervision-host-off"
    append_wake "$state" check buried 'check: unacknowledged durable wake' || fail "fixture append"
    marker="announced:downtime:$(sed 's/^pending:downtime://' "$state/.watcher-down")"
    if [ "$mode" = inherited ]; then
      FM_HOME="$home" "$CHECKPOINT" --seconds 12 > "$home/first" || fail "first delivery"
      assert_contains "$(cat "$home/first")" "check: rearm-resurface" "first recovery missing"
      rm -f "$state/.last-watcher-beat"
    else
      # Hold wake() at the cadence write preceding output.
      mkfifo "$state/.heartbeat-streak" || fail "fixture fifo"
    fi
    FM_HOME="$home" FM_WATCH_FOREGROUND_CHECKPOINT=1 FM_POLL=1 FM_WATCHER_CLEANUP_LOCK_BOUND=1 \
      "$ROOT/bin/fm-watch.sh" > "$home/watch" 2>&1 &
    pid=$!
    wait_for_checkpoint_lock "$home" || { kill -KILL "$pid"; fail "$mode startup"; }
    [ "$(cat "$state/.watcher-down")" = "$marker" ] || fail "$mode missing announcement"
    expected=124
    if [ "$mode" = interrupted ]; then
      kill -KILL "$pid"
      expected=0
    else
      mkdir "$state/.watcher-down.lock" || fail "fixture marker contention"
      echo "$$" > "$state/.watcher-down.lock/pid"
      if [ "$mode" = delivered ]; then
        cat "$state/.heartbeat-streak" >/dev/null &
        reader=$!
        wait_for_exit "$reader" 150 || { kill -KILL "$pid"; fail "wake never reached output"; }
      else
        kill -TERM "$pid"
      fi
    fi
    wait_for_exit "$pid" 150 2>/dev/null || [ "$?" != 124 ] || fail "$mode did not exit"
    rm -f "$state/.heartbeat-streak" "$state/.watcher-down.lock/pid"
    rmdir "$state/.watcher-down.lock" 2>/dev/null || true
    [ -e "$state/.watch.lock/pid" ] || fail "$mode left no stale singleton: $(cat "$home/watch")"
    if [ "$mode" = delivered ]; then
      assert_contains "$(cat "$home/watch")" "check: rearm-resurface" "stale owner never delivered"
    else
      assert_not_contains "$(cat "$home/watch")" "check: rearm-resurface" "unexpected delivery"
    fi
    status=0
    FM_HOME="$home" FM_POLL=1 "$CHECKPOINT" --seconds 4 > "$home/out" 2>&1 || status=$?
    expect_code "$expected" "$status" "$mode reclaim: $(cat "$home/out")"
    [ "$(cat "$state/.watcher-down")" = "$marker" ] || fail "$mode changed generation"
    if [ "$mode" = interrupted ]; then
      assert_contains "$(cat "$home/out")" "check: rearm-resurface" "missing retry"
      status=0
      FM_HOME="$home" FM_POLL=1 "$CHECKPOINT" --seconds 3 > "$home/again" 2>&1 || status=$?
      expect_code 124 "$status" "$mode second checkpoint: $(cat "$home/again")"
      assert_not_contains "$(cat "$home/again")" "check: rearm-resurface" "retried recovery delivered twice"
    fi
    pass "stale checkpoint reclaim respects $mode recovery"
  done
}

# Leave a dead watcher singleton whose arm check announced pending downtime G
# and never delivered it, as a checkpoint killed before its wake output does.
announce_and_die() {  # <state> <generation>
  printf 'pending:downtime:%s\n' "$2" > "$1/.watcher-down"
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1"
    fm_lock_acquire_wait "$STATE/.watch.lock" || exit 10
    WATCHER_RECOVERY_ARMING=1
    fm_recovery_marker_arm_check "$STATE/.watcher-down" || exit 11
    [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || exit 12
  ' _ "$ROOT/bin/fm-wake-lib.sh" || fail "announce fixture"
  [ "$(cat "$1/.watcher-down")" = "announced:downtime:$2" ] || fail "announce fixture marker"
}

reclaim_watch_lock() {  # <state>
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1" && fm_lock_try_acquire "$STATE/.watch.lock" && fm_lock_release "$STATE/.watch.lock"
  ' _ "$ROOT/bin/fm-wake-lib.sh"
}

# docs/watcher-continuity.md: an announced downtime generation returns to
# pending on stale-lock reclamation only when no owner recorded its delivery.
test_stale_reclaim_follows_delivery_record() {
  local home state rc
  home=$(make_home stale-cleanup-inherited)
  state="$home/state"
  : > "$home/config/supervision-host-off"
  append_wake "$state" check buried 'check: unacknowledged durable wake' || fail "fixture append"
  FM_HOME="$home" "$CHECKPOINT" --seconds 12 > "$home/first" || fail "first delivery"
  assert_contains "$(cat "$home/first")" "check: rearm-resurface" "first recovery missing"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$STATE/.watch.lock" || exit 10
    WATCHER_RECOVERY_ARMING=1
    fm_recovery_marker_publish "$STATE/.watcher-down" || exit 11
  ' _ "$ROOT/bin/fm-wake-lib.sh" || fail "inherited cleanup fixture"
  reclaim_watch_lock "$state" || fail "inherited stale reclaim"
  rm -f "$state/.last-watcher-beat"
  rc=0
  FM_HOME="$home" FM_POLL=1 "$CHECKPOINT" --seconds 3 > "$home/out" 2>&1 || rc=$?
  expect_code 124 "$rc" "inherited reclaim checkpoint: $(cat "$home/out")"
  assert_not_contains "$(cat "$home/out")" "check: rearm-resurface" "inherited delivery announced again"

  home=$(make_home stale-recycled-pid)
  state="$home/state"
  announce_and_die "$state" 1.2.own
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    printf "%s\n" "${BASHPID:-$$}" > "$STATE/.watch.lock/pid" || exit 10
    printf "%s\n" "dead holder start" > "$STATE/.watch.lock/pid-start" || exit 11
    fm_lock_try_acquire "$STATE/.watch.lock" || exit 12
  ' _ "$ROOT/bin/fm-wake-lib.sh" || fail "recycled pid reclaim"
  [ "$(cat "$state/.watcher-down")" = pending:downtime:1.2.own ] \
    || fail "a reused pid discarded the undelivered retry: $(cat "$state/.watcher-down")"

  home=$(make_home stale-host-handback)
  state="$home/state"
  announce_and_die "$state" 1.2.handback
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1" && fm_recovery_marker_handback "$STATE/.watcher-down" delivered
  ' _ "$ROOT/bin/fm-wake-lib.sh" || fail "host handback"
  reclaim_watch_lock "$state" || fail "handback stale reclaim"
  [ "$(cat "$state/.watcher-down")" = announced:downtime:1.2.handback ] \
    || fail "stale reclaim reopened a generation the host handed back: $(cat "$state/.watcher-down")"

  home=$(make_home stale-watcher-handback)
  state="$home/state"
  announce_and_die "$state" 1.2.republished
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1" && fm_recovery_marker_handback "$STATE/.watcher-down"
  ' _ "$ROOT/bin/fm-wake-lib.sh" || fail "watcher handback"
  reclaim_watch_lock "$state" || fail "watcher handback stale reclaim"
  [ "$(cat "$state/.watcher-down")" = pending:downtime:1.2.republished ] \
    || fail "a watcher that died after its handback and before its wake was not retried: $(cat "$state/.watcher-down")"
  pass "stale reclaim retries only an announced generation no owner delivered"
}

# A live successor announces G and the host then hands G back and emits it.
# docs/watcher-continuity.md: G is delivered once, so the successor neither
# prints G when it resumes nor returns it to pending when stopped first.
test_live_successor_honors_host_delivery() {
  local mode home state holder i
  for mode in resume term; do
    home=$(make_home "successor-$mode")
    state="$home/state"
    printf '%s\n' pending:downtime:1.2.host > "$state/.watcher-down"
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_lock_acquire_wait "$STATE/.watch.lock" || exit 10
      WATCHER_RECOVERY_ARMING=1
      fm_recovery_marker_arm_check "$STATE/.watcher-down" || exit 11
      WATCHER_RECOVERY_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN
      : > "$STATE/announced"
      while [ ! -e "$STATE/go" ]; do sleep 0.05; done
      if [ "$3" = resume ]; then
        . "$2"
        wake "check: rearm-resurface" > "$STATE/successor-out"
        [ -z "$WATCHER_RECOVERY_TOKEN" ] || exit 12
        : > "$STATE/kept-watching"
        fm_recovery_transition "$STATE/.watcher-down" release-lock "$STATE/.watch.lock" downtime
      else
        fm_recovery_transition "$STATE/.watcher-down" release-lock "$STATE/.watch.lock" downtime "" "$WATCHER_RECOVERY_TOKEN"
      fi
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-push-transition-lib.sh" "$mode" &
    holder=$!
    i=0
    while [ ! -e "$state/announced" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    [ -e "$state/announced" ] || { kill "$holder"; fail "$mode successor fixture"; }
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1" && fm_recovery_marker_handback "$STATE/.watcher-down" delivered
    ' _ "$ROOT/bin/fm-wake-lib.sh" || { kill "$holder"; fail "$mode host handback"; }
    : > "$state/go"
    wait "$holder" || fail "$mode successor exited $?"
    if [ "$mode" = resume ]; then
      [ -e "$state/kept-watching" ] || fail "resumed successor stopped watching"
      [ ! -s "$state/successor-out" ] || fail "resumed successor delivered G again: $(cat "$state/successor-out")"
    fi
    [ "$(cat "$state/.watcher-down")" = announced:downtime:1.2.host ] \
      || fail "$mode successor reopened the host's delivery: $(cat "$state/.watcher-down")"
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_recovery_marker_arm_check "$STATE/.watcher-down" || exit 10
      [ "$FM_RECOVERY_MARKER_ACTION" = wait ]
    ' _ "$ROOT/bin/fm-wake-lib.sh" || fail "$mode next arm announced G again"
    pass "a $mode successor honors the host's delivery of its generation"
  done
}

# docs/watcher-continuity.md: after a handled host turn, a row left for main
# makes the handling episode a recoverable downtime episode, so its reused
# generation is delivered again even though an earlier watcher delivered it.
# deliver_recovery <push-lib> <tag>: from a shell that sourced fm-wake-lib.sh,
# take the singleton, let the arm check announce the recovery and print its
# wake to $STATE/delivery.<tag>. The token stays in WATCHER_RECOVERY_TOKEN and
# the singleton stays held for the caller.
# shellcheck disable=SC1090,SC2034,SC2153 # Runs in the child shell that sourced fm-wake-lib.sh.
deliver_recovery() {
  fm_lock_acquire_wait "$STATE/.watch.lock" || exit 10
  WATCHER_RECOVERY_ARMING=1
  fm_recovery_marker_arm_check "$STATE/.watcher-down" || exit 11
  [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || exit 12
  WATCHER_RECOVERY_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN
  ( . "$1"; wake "check: rearm-resurface" ) > "$STATE/delivery.$2" || exit 13
}
export -f deliver_recovery

test_settled_handling_reuse_delivers_again() {
  local home state
  home=$(make_home settled-reuse)
  state="$home/state"
  printf '%s\n' pending:downtime:1.2.reuse > "$state/.watcher-down"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    deliver_recovery "$2" first
    fm_lock_release "$STATE/.watch.lock"
    fm_recovery_marker_begin_handling "$STATE/.watcher-down" 1.2.reuse || exit 14
    printf "%s\n" "row left for main" > "$FM_WAKE_QUEUE"
    fm_recovery_marker_handling_settled "$STATE/.watcher-down" || exit 15
    [ "$(cat "$STATE/.watcher-down")" = pending:downtime:1.2.reuse ] || exit 16
    deliver_recovery "$2" second
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-push-transition-lib.sh" || fail "settled reuse fixture (rc=$?)"
  assert_contains "$(cat "$state/delivery.first")" "check: rearm-resurface" "first delivery missing"
  assert_contains "$(cat "$state/delivery.second")" "check: rearm-resurface" "settled handling reuse was not delivered again"
  pass "a handling episode settled with a row left for main is delivered again"
}

# docs/watcher-continuity.md: an arm check keeps only the current generation's
# delivery record. After G is delivered and acknowledged and H is delivered,
# G's record is gone while H's delivery still blocks its re-announcement.
test_arm_check_prunes_retired_delivery_records() {
  local home state
  home=$(make_home prune-records)
  state="$home/state"
  printf '%s\n' pending:downtime:1.2.old > "$state/.watcher-down"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    deliver_recovery "$2" old
    fm_recovery_marker_ack "$STATE/.watcher-down" 1.2.old || exit 14
    fm_lock_release "$STATE/.watch.lock"
    printf "%s\n" "row left for main" > "$FM_WAKE_QUEUE"
    deliver_recovery "$2" new
    printf "%s\n" "${WATCHER_RECOVERY_TOKEN##*:}" > "$STATE/generation.new"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-push-transition-lib.sh" || fail "prune fixture (rc=$?)"
  assert_contains "$(cat "$state/delivery.new")" "check: rearm-resurface" "new generation was not delivered"
  [ ! -e "$state/.watcher-down.delivered.1.2.old" ] || fail "the acknowledged generation kept its delivery record"
  reclaim_watch_lock "$state" || fail "reclaim after the new delivery"
  [ "$(cat "$state/.watcher-down")" = "announced:downtime:$(cat "$state/generation.new")" ] \
    || fail "stale reclaim reopened the delivered new generation: $(cat "$state/.watcher-down")"
  pass "an arm check prunes a retired delivery record and keeps the current one"
}

# Pruning runs inside the arm check's queue-and-marker critical section, so a
# marker change right after the arm releases its locks cannot drop the record
# of a delivered generation G. In "rollback" an append publishes provisional H
# and rolls back to G; in "successor" the host delivers the successor's G and
# an append opens H before the successor's wake. Either way G is not
# announced again (docs/watcher-continuity.md, once per generation).
test_prune_spares_delivery_after_arm_section() {
  local mode home state
  for mode in rollback successor; do
    home=$(make_home "prune-$mode")
    state="$home/state"
    printf '%s\n' "row left for main" > "$state/.wake-queue"
    if [ "$mode" = rollback ]; then
      printf '%s\n' announced:downtime:1.2.kept > "$state/.watcher-down"
      : > "$state/.watcher-down.delivered.1.2.kept"
    else
      printf '%s\n' pending:downtime:1.2.kept > "$state/.watcher-down"
    fi
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      lib=$1 mode=$3
      eval "real_release() $(declare -f fm_lock_release | tail -n +2)"
      fm_lock_release() {
        real_release "$@"
        [ "$1" = "$FM_WAKE_QUEUE_LOCK" ] && [ -z "${hooked:-}" ] || return 0
        hooked=1
        if [ "$mode" = rollback ]; then
          fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 20
          _fm_recovery_marker_publish "$STATE/.watcher-down" downtime "" append || exit 21
        else
          bash -c '"'"'
            . "$1"
            fm_recovery_marker_handback "$STATE/.watcher-down" delivered || exit 22
            fm_wake_append check later "a later row" || exit 23
          '"'"' _ "$lib" || exit $?
        fi
      }
      fm_lock_acquire_wait "$STATE/.watch.lock" || exit 10
      WATCHER_RECOVERY_ARMING=1
      fm_recovery_marker_arm_check "$STATE/.watcher-down" || exit 11
      if [ "$3" = rollback ]; then
        _fm_wake_append_recovery_restore_locked || exit 12
        real_release "$FM_WAKE_QUEUE_LOCK"
      else
        WATCHER_RECOVERY_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN
        ( . "$2"; wake "check: rearm-resurface" ) > "$STATE/successor-out" || exit 13
      fi
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-push-transition-lib.sh" "$mode" \
      || fail "$mode prune fixture (rc=$?)"
    if [ "$mode" = rollback ]; then
      [ "$(cat "$state/.watcher-down")" = announced:downtime:1.2.kept ] \
        || fail "rollback fixture did not restore G: $(cat "$state/.watcher-down")"
      reclaim_watch_lock "$state" || fail "rollback reclaim"
      [ "$(cat "$state/.watcher-down")" = announced:downtime:1.2.kept ] \
        || fail "a pruned record let stale reclaim reopen delivered G: $(cat "$state/.watcher-down")"
    else
      [ ! -s "$state/successor-out" ] \
        || fail "a pruned record let the successor print host-delivered G: $(cat "$state/successor-out")"
    fi
    pass "pruning inside the arm section spares delivered G ($mode)"
  done
}

# A same-pid process reclaims a lock as its own abandoned hold only on proof.
# Here the owner record names its pid but no start time, and another reclaimer
# swaps in a live replacement while that record is read: the replacement stays.
test_self_reclaim_spares_live_replacement() {
  local home state live rc
  home=$(make_home self-reclaim-replacement)
  state="$home/state"
  sleep 300 &
  live=$!
  mkdir "$state/.fixture.lock.owner.replacement"
  printf '%s\n' "$live" > "$state/.fixture.lock.owner.replacement/pid"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    lock="$STATE/.fixture.lock"
    fm_lock_acquire_wait "$lock" || exit 10
    rm -f "$lock/pid-start"
    cat() {
      case "$*" in
        */pid-start)
          rm -f "$lock"
          command cat "$@"
          local s=$?
          ln -s "$STATE/.fixture.lock.owner.replacement" "$lock"
          unset -f cat
          return "$s"
          ;;
      esac
      command cat "$@"
    }
    fm_lock_try_acquire "$lock" && exit 11
    exit 0
  ' _ "$ROOT/bin/fm-wake-lib.sh" || rc=$?
  [ "$(readlink "$state/.fixture.lock" 2>/dev/null)" = "$state/.fixture.lock.owner.replacement" ] \
    || { kill "$live"; fail "self-reclaim removed a live replacement (rc=$rc)"; }
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  [ "$rc" -eq 0 ] || fail "self-reclaim took a live replacement's lock (rc=$rc)"
  pass "a same-pid reclaim without start-time proof spares a live replacement"
}

# Restart clears a stale singleton through the same steal-mutex reclaim as a
# checkpoint: while another reclaimer holds the steal mutex restart changes
# nothing, and once that reclaimer owns the singleton restart leaves its
# publication and its singleton alone, so generation G is reopened only once.
test_restart_clear_races_checkpoint_reclaim() {
  local home state lib holder rc i
  home=$(make_home restart-clear-race)
  state="$home/state"
  lib="$ROOT/bin/fm-wake-lib.sh"
  announce_and_die "$state" 1.2.race
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire_steal_mutex "$STATE/.watch.lock.steal" || exit 10
    : > "$STATE/steal-held"
    while [ ! -e "$STATE/steal-release" ]; do sleep 0.05; done
    fm_lock_release "$STATE/.watch.lock.steal"
  ' _ "$lib" &
  holder=$!
  i=0
  while [ ! -e "$state/steal-held" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  [ -e "$state/steal-held" ] || { kill "$holder"; fail "steal mutex fixture"; }
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1" && fm_recovery_transition "$STATE/.watcher-down" clear-stale-lock "$STATE/.watch.lock" downtime
  ' _ "$lib" && { kill "$holder"; fail "restart cleared a singleton another reclaimer was stealing"; }
  [ "$(cat "$state/.watcher-down")" = announced:downtime:1.2.race ] \
    || { kill "$holder"; fail "restart reopened G without the steal mutex: $(cat "$state/.watcher-down")"; }
  : > "$state/steal-release"
  wait "$holder" 2>/dev/null || true
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$STATE/.watch.lock" || exit 10
    WATCHER_RECOVERY_ARMING=1
    fm_recovery_marker_arm_check "$STATE/.watcher-down" || exit 11
    [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || exit 12
    WATCHER_RECOVERY_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN
    . "$2"
    ( wake "check: rearm-resurface" ) > "$STATE/delivered" || exit 13
    : > "$STATE/reclaimed"
    while [ ! -e "$STATE/reclaim-release" ]; do sleep 0.05; done
    fm_lock_release "$STATE/.watch.lock"
  ' _ "$lib" "$ROOT/bin/fm-push-transition-lib.sh" &
  holder=$!
  i=0
  while [ ! -e "$state/reclaimed" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  [ -e "$state/reclaimed" ] || { kill "$holder"; fail "checkpoint reclaim fixture"; }
  assert_contains "$(cat "$state/delivered")" "check: rearm-resurface" "reclaimer did not deliver G"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1" && fm_recovery_transition "$STATE/.watcher-down" clear-stale-lock "$STATE/.watch.lock" downtime
  ' _ "$lib" || rc=$?
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null)" = "$holder" ] \
    || { kill "$holder"; fail "restart removed the reclaiming checkpoint's singleton"; }
  : > "$state/reclaim-release"
  wait "$holder" 2>/dev/null || true
  [ "$rc" -eq 0 ] || fail "restart failed beside a live reclaimer (rc=$rc)"
  reclaim_watch_lock "$state" || fail "final reclaim"
  [ "$(cat "$state/.watcher-down")" = announced:downtime:1.2.race ] \
    || fail "a reclaim reopened a generation the reclaimer delivered: $(cat "$state/.watcher-down")"
  pass "restart and checkpoint reclaim deliver an undelivered generation once"
}

# docs/watcher-continuity.md: the checkpoint timeout's INT must not separate a
# delivery record from its output, and a duplicate's deferred INT still stops
# the watcher.
test_stop_after_delivery_record_keeps_output() {
  local home state mode
  for mode in fresh duplicate; do
    home=$(make_home "record-signal-$mode")
    state="$home/state"
    printf '%s\n' pending:downtime:1.2.signal > "$state/.watcher-down"
    [ "$mode" = fresh ] || : > "$state/.watcher-down.delivered.1.2.signal"
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_lock_acquire_wait "$STATE/.watch.lock" || exit 10
      WATCHER_RECOVERY_ARMING=1
      fm_recovery_marker_arm_check "$STATE/.watcher-down" || exit 11
      [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || exit 12
      rc=0
      WATCHER_RECOVERY_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN bash -c '\''
        . "$1"
        eval "_real_record_delivery() $(declare -f fm_recovery_marker_record_delivery | tail -n +2)"
        fm_recovery_marker_record_delivery() {
          local rc=0
          _real_record_delivery "$@" || rc=$?
          kill -INT $$
          return "$rc"
        }
        watcher_stop_signals
        wake "check: rearm-resurface"
        echo "kept polling"
      '\'' _ "$2" > "$STATE/delivery" || rc=$?
      printf "%s\n" "$rc" > "$STATE/delivery.rc"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-push-transition-lib.sh" || fail "$mode record signal fixture (rc=$?)"
    if [ "$mode" = fresh ]; then
      [ "$(cat "$state/delivery.rc")" = 0 ] || fail "INT after the delivery record stopped the wake (rc=$(cat "$state/delivery.rc"))"
      [ "$(cat "$state/delivery")" = "check: rearm-resurface" ] \
        || fail "INT after the delivery record suppressed the output: $(cat "$state/delivery")"
    else
      [ "$(cat "$state/delivery.rc")" = 1 ] || fail "a duplicate's deferred INT did not stop the watcher (rc=$(cat "$state/delivery.rc"))"
      [ ! -s "$state/delivery" ] || fail "a duplicate printed or kept polling: $(cat "$state/delivery")"
    fi
  done
  pass "a stop after the delivery record neither drops output nor keeps a duplicate polling"
}

# The checkpoint timeout signals the watcher's whole process group, so it also
# reaches the child that creates the delivery record. A `:` hook holds that
# child after it creates the record until the group INT has been sent; the
# wake must still print and exit 0.
test_group_stop_during_delivery_record_keeps_output() {
  local home state pid tries rc=0
  home=$(make_home record-group-signal)
  state="$home/state"
  printf '%s\n' pending:downtime:1.2.group > "$state/.watcher-down"
  set -m
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$STATE/.watch.lock" || exit 10
    WATCHER_RECOVERY_ARMING=1
    fm_recovery_marker_arm_check "$STATE/.watcher-down" || exit 11
    [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || exit 12
    WATCHER_RECOVERY_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN
    . "$2"
    :() {
      local tries=0
      [ ! -e "$STATE/record-held" ] || return 0
      printf "" > "$STATE/record-held"
      while [ ! -e "$STATE/record-release" ] && [ "$tries" -lt 200 ]; do
        sleep 0.05
        tries=$((tries + 1))
      done
    }
    watcher_stop_signals
    wake "check: rearm-resurface"
    echo "kept polling"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-push-transition-lib.sh" > "$state/delivery" 2>/dev/null &
  pid=$!
  set +m
  tries=0
  while [ ! -e "$state/record-held" ] && [ "$tries" -lt 200 ]; do
    sleep 0.05
    tries=$((tries + 1))
  done
  [ -e "$state/record-held" ] || { kill -- "-$pid" 2>/dev/null; fail "recording child never reached the record"; }
  [ -f "$state/.watcher-down.delivered.1.2.group" ] || fail "record missing while the child is held"
  kill -INT -- "-$pid" 2>/dev/null || fail "group signal"
  : > "$state/record-release"
  wait "$pid" || rc=$?
  [ "$rc" -eq 0 ] || fail "a group INT during the delivery record stopped the wake (rc=$rc)"
  [ "$(cat "$state/delivery")" = "check: rearm-resurface" ] \
    || fail "a group INT during the delivery record suppressed the output: $(cat "$state/delivery")"
  pass "a group stop while the delivery record is created keeps the output"
}

test_stale_checkpoint_recovery
test_stale_reclaim_follows_delivery_record
test_restart_clear_races_checkpoint_reclaim
test_live_successor_honors_host_delivery
test_settled_handling_reuse_delivers_again
test_self_reclaim_spares_live_replacement
test_arm_check_prunes_retired_delivery_records
test_prune_spares_delivery_after_arm_section
test_stop_after_delivery_record_keeps_output
test_group_stop_during_delivery_record_keeps_output
