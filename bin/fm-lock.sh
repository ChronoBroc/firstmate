#!/usr/bin/env bash
# Acquire or inspect the per-home firstmate session lock.
#
# Line 1 of state/.lock remains a complete PID, tagged on Windows.
# fm_session_lock_anchor_pid selects the engine for a fresh acquisition.
# Confirmation can preserve a live front-end above a verified loop.
#
# Acquisition serializes through state/.lock.acquire. Both claim paths use
# fm-wake-lib.sh's stale real-directory recovery for that lock and its .steal
# mutex, and opt into fm_lock_acquire_wait's --refuse-unreapable mode. When
# recovery reports an unremovable stale directory, acquisition exits 1 naming
# the path to inspect for contents or permission problems. Live contention has no new
# deadline. tests/fm-watcher-lock.test.sh covers recovery and refusal.
#
# The optional .lock-session sidecar carries a trusted Claude id, anchor
# and start stamp. A confirmed re-key preserves the registration. A live
# front-end outside the verified loop's ancestry moves to the loop PID
# under the claim lock and then the
# lease-command lock, and task leases recorded against the old pid move to the
# anchor in that same section (fm_lease_rekey_holder in bin/fm-lease-lib.sh),
# as does a Claude auto-arm rewake bound to the old pid, under
# state/.claude-autoarm.lock (fm_autoarm_rekey_session in bin/fm-wake-lib.sh).
# A later /clear re-key in the same process is then still proven by ancestry
# after the id changes, a held lease stays live, and the mid-turn guard still
# accepts that rewake. A lease or rewake that cannot be moved, including when
# the auto-arm lock stays busy past LEASE_LOCK_WAIT seconds, is reported as a
# warning and the re-anchor still completes. When the lease-command
# lock stays busy past LEASE_LOCK_WAIT seconds, the confirmation only refreshes
# the sidecar, as for a line 1 in the ancestry, and a later acquisition
# re-anchors.
#
# The registration in state/.main-sessions/ binds one loop birth to its
# canonical state directory. The atomic .lock-owner selects a registration
# and binds line 1 and its birth. Readers stand down while .lock-pending
# holds the preimage. The next serialized acquisition completes rollback
# after an interrupted publication. .lock-format prevents legacy downgrade.
#
# Usage: fm-lock.sh identify PID    print the birth for attended recovery
#        fm-lock.sh recover --loop PID --start STAMP   issue a five-minute
#            one-use grant from an independent terminal for a legacy home
#        fm-lock.sh handoff   as the registered launcher, print a one-use token
#            for the loop it spawns; that loop runs fm-lock.sh with
#            FM_LOCK_HANDOFF set in its launch environment to take over
#        fm-lock.sh           acquire; exit 1 unless ownership is verified
#        fm-lock.sh status [--identity]    print holder and liveness; always exits 0.
#                             A held lock is not proof the holder is consuming
#                             wakes. Machine-readable lock fields live on
#                             fm-inbox.sh ready, from the same inspect helper.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
LOCK="$STATE/.lock"
LOCK_SESSION="$STATE/.lock-session"
mkdir -p "$STATE" 2>/dev/null || {
  echo "error: cannot create session-lock state directory $STATE; operate read-only until resolved" >&2
  exit 1
}

# Harness identity (FM_HARNESS_RE, ancestry walk, holder liveness, trusted
# session id, anchor pid) is owned by the shared session-lock lib so the Claude
# Stop auto-arm applies the exact same identity contract.
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

if [ "${1:-}" = --help ]; then
  echo 'usage: fm-lock.sh [status [--identity] | identify PID | recover --loop PID --start STAMP | handoff]'
  echo 'Use identify from the intended home, then recover from an independent terminal for an ambiguous legacy lock.'
  exit 0
fi
if [ "${1:-}" = "status" ]; then
  fm_session_lock_inspect "$STATE"
  if [ "${2:-}" = --identity ]; then
    if [ -e "$STATE/.lock-pending" ]; then echo 'identity: publication interrupted or in progress'
    elif fm_main_owner_read "$STATE"; then echo "identity: registered loop $FM_MAIN_LOOP ($FM_MAIN_BIRTH)"
    elif [ -e "$STATE/.lock-format" ]; then echo 'identity: registered owner unavailable'
    elif [ -e "$LOCK" ]; then
      fm_session_lock_anchor_state "$STATE"
      if [ "$FM_SESSION_LOCK_ANCHOR_STATE" = alive ] && [ "$FM_SESSION_LOCK_ANCHOR_PID" != "$(<"$LOCK")" ]; then
        echo 'identity: legacy loop anchor'
      else
        echo 'identity: legacy, verify direct engine or use attended recovery for an ambiguous launcher'
      fi
    else echo 'identity: no publication'
    fi
  fi
  case "$FM_LOCK_INSPECT_STATE" in
    free) echo "lock: free" ;;
    unreadable) echo "lock: unreadable" ;;
    held) echo "lock: held by live harness pid $FM_LOCK_INSPECT_PID" ;;
    unknown)
      if [ "$FM_LOCK_INSPECT_DETAIL" = anchor-unverified ]; then
        echo "lock: unknown (recorded model-loop anchor pid $FM_LOCK_INSPECT_PID has not been shown to have exited, but its identity cannot be verified)"
      elif [ "$FM_LOCK_INSPECT_DETAIL" = sidecar-unreadable ]; then
        echo "lock: unknown (pid $FM_LOCK_INSPECT_PID; the session sidecar beside the lock cannot be read, so whether its recorded holder is still running cannot be verified)"
      elif [ "$FM_LOCK_INSPECT_DETAIL" = holder-unverified ]; then
        echo "lock: unknown (pid $FM_LOCK_INSPECT_PID has not been shown to have exited, but its identity cannot be read)"
      else
        echo "lock: stale (pid $FM_LOCK_INSPECT_PID dead or not a harness)"
      fi
      ;;
    *) echo "lock: stale (pid $FM_LOCK_INSPECT_PID dead or not a harness)" ;;
  esac
  exit 0
fi

probe=$(mktemp "$STATE/.lock-write.XXXXXX" 2>/dev/null) || {
  echo "error: cannot write session lock; operate read-only until resolved" >&2
  exit 1
}
rm -f "$probe" 2>/dev/null || {
  echo "error: cannot clean session-lock publication probe; operate read-only until resolved" >&2
  exit 1
}
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
CLAIM_LOCK="$STATE/.lock.acquire"
CLAIM_LOCK_HELD=0
LEASE_LOCK="$STATE/.fm-lease-command.lock"
LEASE_LOCK_HELD=0
LEASE_LOCK_WAIT=5
AUTOARM_LOCK="$STATE/.claude-autoarm.lock"
AUTOARM_LOCK_HELD=0
# The live line-1 pid a same-session confirmation is moving off, or empty.
REANCHOR=
publishing=0
registration=
birth=
release_autoarm_lock() {
  if [ "$AUTOARM_LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$AUTOARM_LOCK"
    AUTOARM_LOCK_HELD=0
  fi
}
release_lease_lock() {
  if [ "$LEASE_LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$LEASE_LOCK"
    LEASE_LOCK_HELD=0
  fi
}
release_claim_lock() {
  if [ "$CLAIM_LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$CLAIM_LOCK"
    CLAIM_LOCK_HELD=0
  fi
}
commit_lock_session() {
  if [ "${FM_MAIN_LOOP:-}" = "$me" ] && [ "${FM_MAIN_BIRTH:-}" != "$birth" ]; then
    atomic_record "$(fm_main_record_path "$STATE" "$me")" "$registration" || owner_error 'cannot register reused PID'
  fi
  atomic_record "$STATE/.lock-format" v1 || owner_error 'cannot mark session format'
  atomic_record "$STATE/.lock-owner" "$publication" || owner_error 'cannot publish the session owner'
  finish_pending || owner_error 'cannot finish session publication'
}
on_lock_exit() {
  if [ "$publishing" = 1 ]; then finish_pending || echo 'error: lock rollback incomplete' >&2; fi
  release_autoarm_lock
  release_lease_lock
  release_claim_lock
}
trap on_lock_exit EXIT
trap 'exit 1' HUP INT TERM

# Record the trusted session id beside the lock, or remove a sidecar that no
# trusted id backs; an ancestry or CLAUDE_PID read that cannot be completed,
# including a walk that stopped early beside any existing sidecar,
# fails the publication and leaves the sidecar as it was. A second line
# `anchor=<pid>` records the CLAUDE_PID the trusted id was verified against in
# this same ancestry walk, tagged when the
# walk lists it tagged (_fm_session_lock_anchor_in), and a third line
# `anchor-start=<start>` its process start time (fm_pid_start_time) when that is
# readable (_fm_session_lock_anchor_start_in); when it is not, a start
# time already recorded beside this same anchor is kept, across a re-key too.
# An existing sidecar is read once, and a failed read fails the publication and
# leaves it as it was. Called only while the claim lock is held. A sidecar that already has exactly this content
# is left untouched, so a same-session confirmation keeps it byte-identical; one
# rewritten under the same recorded id keeps its modification time, which marks
# when that session id was recorded, or the rewrite fails.
publish_lock_session() {
  local pids trusted='' rc anchor existing='' content start recorded tmp
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] && [ -n "${CLAUDE_PID:-}" ] && [ -z "${CLAUDE_PID//[0-9]/}" ]; then
    pids=$(fm_harness_ancestry_pids) || return 1
    rc=0
    trusted=$(fm_session_lock_trusted_session_id "$pids") || rc=$?
    [ "$rc" -ne 2 ] || return 1
    if [ "$rc" -ne 0 ]; then
      trusted=
      if [ -e "$LOCK_SESSION" ] || [ -L "$LOCK_SESSION" ]; then
        fm_harness_ancestry_complete "$pids" || return 1
      fi
    fi
  fi
  if [ -n "${trusted:-}" ]; then
    anchor=$CLAUDE_PID
    fm_harness_pid_listed "$anchor" "$pids" || anchor="$FM_WIN_PID_PREFIX$CLAUDE_PID"
    content="$trusted"$'\n'"anchor=$anchor"
    if [ -f "$LOCK_SESSION" ] && [ ! -L "$LOCK_SESSION" ]; then
      existing=$(_fm_session_lock_sidecar_text "$STATE") || return 1
    fi
    if [ "${FM_SESSION_LOCK_ANCHOR_PID:-}" = "$anchor" ] && [ -n "${FM_SESSION_LOCK_OBSERVED_START:-}" ]; then
      start=$FM_SESSION_LOCK_OBSERVED_START
    elif [ "$anchor" = "$me" ] && [ -n "${birth:-}" ] && [ "${birth#win-ticks=}" = "$birth" ]; then
      start=${birth%%@*}
    elif ! { start=$(fm_pid_start_time "$anchor" 2>/dev/null) && [ -n "$start" ]; }; then
      start=
      if [ "$(_fm_session_lock_anchor_in "$existing")" = "$anchor" ]; then
        start=$(_fm_session_lock_anchor_start_in "$existing") || start=
      fi
    fi
    case "$start" in
      ''|*$'\n'*|*$'\r'*) ;;
      *) content="$content"$'\n'"anchor-start=$start" ;;
    esac
    [ "$existing" != "$content" ] || return 0
    tmp=$(mktemp "$STATE/.lock-session.XXXXXX" 2>/dev/null) || return 1
    if ! printf '%s\n' "$content" > "$tmp" 2>/dev/null; then
      rm -f "$tmp" 2>/dev/null
      return 1
    fi
    if recorded=$(_fm_session_lock_session_id_in "$existing") && [ "$recorded" = "$trusted" ]; then
      if ! touch -r "$LOCK_SESSION" "$tmp" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null
        return 1
      fi
    fi
    if ! mv -f "$tmp" "$LOCK_SESSION" 2>/dev/null; then
      rm -f "$tmp" 2>/dev/null
      return 1
    fi
    return 0
  fi
  if [ -e "$LOCK_SESSION" ] || [ -L "$LOCK_SESSION" ]; then
    rm -f "$LOCK_SESSION" 2>/dev/null || return 1
  fi
  return 0
}

publish_lock_session_or_die() {
  publish_lock_session && return 0
  echo "error: cannot record the session identity beside the lock; operate read-only until resolved" >&2
  exit 1
}

# This session already holds the lock, recorded as pid $1. Line 1 stays exactly
# as recorded while that pid is alive and in this session's ancestry; only the
# sidecar is refreshed, under the claim lock, so a /clear re-key inside the same
# process replaces the old id. A live line 1 outside the ancestry is re-anchored
# as the header describes: REANCHOR records it and the caller keeps both locks
# for the guarded write below.
# Confirm a verified owner under .lock.acquire.
confirm_own_lock() {
  local recorded pids reanchor=0
  recorded=$old
  if [ "${FM_SESSION_LOCK_DECISION_REASON:-}" = front-departed ]; then
    reanchor=2
  elif [ "$recorded" != "$me" ] && pids=$(fm_harness_ancestry_pids) \
    && ! fm_harness_pid_listed "$recorded" "$pids"; then
    reanchor=1
  fi
  if [ "$reanchor" != 0 ]; then
    if fm_lock_acquire_wait_max "$LEASE_LOCK" "$LEASE_LOCK_WAIT"; then
      LEASE_LOCK_HELD=1
      REANCHOR=$recorded
      return 0
    fi
    [ "$reanchor" = 1 ] || owner_error 'lease command still running'
  fi
  begin_publication "$recorded"
  publish_lock_session_or_die
  commit_lock_session
  release_claim_lock
  echo "lock acquired: harness pid $recorded"
  exit 0
}

refuse_live_owner() {  # <recorded-pid>
  local recorded trusted
  case "${FM_SESSION_LOCK_DECISION:-}:${FM_SESSION_LOCK_DECISION_REASON:-}" in
    unknown:lock-unreadable)
      echo "error: session lock is unreadable; operate read-only until resolved" >&2
      exit 1
      ;;
    unknown:sidecar-unreadable)
      echo "error: whether the lock holder is still running could not be verified (lock pid $1): the session sidecar beside the lock cannot be read; operate read-only until resolved" >&2
      exit 1
      ;;
    unknown:*)
      if [ "$FM_SESSION_LOCK_DECISION_REASON" = legacy-front ]; then
        echo "note: the lock was recorded before model-loop anchors existed, by a session under the front-end pid $1 that this session shares, so the original model loop cannot be told from a duplicate; this arises once for a session started before this change, and clears when front-end pid $1 is stopped, after which session start reclaims the lock" >&2
      fi
      echo "error: whether the lock holder is still running could not be verified (pid $1): $(fm_session_lock_decision_reason_text); operate read-only until resolved" >&2
      exit 1
      ;;
  esac
  recorded=${FM_SESSION_LOCK_SNAPSHOT_ID:-}
  if [ -n "$recorded" ] \
    && trusted=$(fm_session_lock_trusted_session_id) && [ "$trusted" = "$recorded" ]; then
    echo "error: another live process holds the lock under this same session id (pid $1, session $recorded) and this session's continuity with that holder could not be verified; operate read-only until resolved" >&2
  elif [ -n "$recorded" ]; then
    echo "error: another live firstmate session holds the lock (pid $1, session $recorded); operate read-only until resolved" >&2
  else
    echo "error: another live firstmate session holds the lock (pid $1); operate read-only until resolved" >&2
  fi
  exit 1
}

# Registration and publication are serialized by .lock.acquire.
owner_error() {
  printf 'error: %s; operate read-only and rerun bin/fm-session-start.sh to reacquire\n' "$1" >&2
  exit 1
}

atomic_record() {
  local dest=$1 content=$2 temp
  [ ! -L "$dest" ] && { [ ! -e "$dest" ] || { [ -f "$dest" ] && [ -w "$dest" ]; }; } || return 1
  temp=$(mktemp "$STATE/.publish.XXXXXX") || return 1
  if printf '%s\n' "$content" > "$temp" && mv -f "$temp" "$dest"; then return 0; fi
  rm -f "$temp"
  return 1
}

register_main() {
  local file old='' prefix path pid
  [ ! -L "$STATE/.main-sessions" ] && mkdir -p "$STATE/.main-sessions" || return 1
  file=$(fm_main_record_path "$STATE" "$me")
  home=$(cd "$STATE" && pwd -P) || return 1
  case "$home" in *$'\t'*|*$'\n'*) return 1 ;; esac
  if [ -e "$file" ] || [ -L "$file" ]; then
    [ -f "$file" ] && [ ! -L "$file" ] && IFS= read -r old < "$file" || return 1
  fi
  birth=$(fm_main_birth "$me" 2>/dev/null) || return 1
  printf -v prefix 'v1\t%s\t%s\t%s\t' "$home" "$me" "$birth"
  case "$old" in
    "$prefix"?*) registration=$old ;;
    *) registration="$prefix$$.$RANDOM.$RANDOM"
       if [ "${FM_MAIN_LOOP:-}" != "$me" ]; then
         atomic_record "$file" "$registration" || return 1
       fi ;;
  esac
  for path in "$STATE"/.main-sessions/*; do
    [ -f "$path" ] && [ ! -L "$path" ] && [ "$path" != "$file" ] || continue
    pid=${path##*/}
    pid=${pid/#win-/win:}
    fm_session_pid_valid "$pid" || continue
    fm_session_lock_pid_verdict "$pid"
    [ "$FM_SESSION_LOCK_PID_VERDICT" != dead ] || [ "$pid" = "${FM_MAIN_LOOP:-}" ] || rm -f "$path" || return 1
  done
}

begin_publication() {
  local line=$1 line_birth tmp name
  [ -n "${registration:-}" ] || owner_error 'cannot verify the main process birth'
  if [ "$line" = "$me" ]; then line_birth=$birth
  else line_birth=$(fm_main_birth "$line") || owner_error 'cannot verify the front-end birth'
  fi
  printf -v publication '%s\t%s\t%s\t%s' "$registration" "$line" "$line_birth" "$$.$RANDOM.$RANDOM"
  tmp=$(mktemp -d "$STATE/.preimage.XXXXXX") || owner_error 'cannot stage lock publication'
  for name in .lock .lock-session .lock-owner .lock-format; do
    if [ -e "$STATE/$name" ] || [ -L "$STATE/$name" ]; then
      [ -f "$STATE/$name" ] && [ ! -L "$STATE/$name" ] || owner_error 'invalid session record'
      cp -p "$STATE/$name" "$tmp/$name" || owner_error 'cannot preserve the session lock'
    fi
  done
  name=$(fm_main_record_path "$STATE" "$me")
  if [ -f "$name" ] && [ ! -L "$name" ]; then
    { mkdir "$tmp/.main-sessions" && cp -p "$name" "$tmp/.main-sessions/"; } || owner_error 'cannot preserve the session registration'
  fi
  printf '%s\n' "$publication" > "$tmp/next" || owner_error 'cannot stage owner'
  mv "$tmp" "$STATE/.lock-pending" || owner_error 'cannot mark lock publication'
  publishing=1
}

finish_pending() {
  local pending=$STATE/.lock-pending next current='' name
  [ -d "$pending" ] && [ ! -L "$pending" ] && [ -f "$pending/next" ] && IFS= read -r next < "$pending/next" && [ -n "$next" ] || return 1
  if [ -f "$STATE/.lock-owner" ]; then IFS= read -r current < "$STATE/.lock-owner" || return 1; fi
  if [ "$next" != "$current" ]; then
    for name in .lock .lock-session .lock-owner .lock-format; do
      if [ -f "$pending/$name" ]; then
        cmp -s "$pending/$name" "$STATE/$name" && continue
        cp -p "$pending/$name" "$pending/restore" && mv -f "$pending/restore" "$STATE/$name" || return 1
      else
        rm -f "$STATE/$name" || return 1
      fi
    done
    for name in "$pending"/.main-sessions/*; do
      [ -f "$name" ] || continue
      cmp -s "$name" "$STATE/.main-sessions/${name##*/}" && continue
      cp -p "$name" "$pending/restore" && mv -f "$pending/restore" "$STATE/.main-sessions/${name##*/}" || return 1
    done
  fi
  local completed
  completed=$(mktemp -d "$STATE/.published.XXXXXX") || return 1
  mv "$pending" "$completed/backup" && rm -rf "$completed" || return 1
  publishing=0
}

# A grant names one live loop, one home and the unchanged legacy pair.
recovery_tuple() {
  local loop=$1 stamp=$2 line side='' front_birth
  [ ! -e "$STATE/.lock-owner" ] && [ ! -e "$STATE/.lock-format" ] && [ ! -L "$STATE/.lock-owner" ] || return 1
  [ -f "$LOCK" ] && [ ! -L "$LOCK" ] && IFS= read -r line < "$LOCK" && fm_session_pid_valid "$line" || return 1
  fm_session_pid_valid "$loop" && [ "$loop" != "$line" ] && fm_harness_pid_alive "$loop" && fm_harness_pid_alive "$line" || return 1
  [ "$(fm_main_birth "$loop")" = "$stamp" ] || return 1
  front_birth=$(fm_main_birth "$line") || return 1
  if [ -e "$LOCK_SESSION" ] || [ -L "$LOCK_SESSION" ]; then
    side=$(_fm_session_lock_sidecar_text "$STATE") || return 1
    case "$side" in
      *$'\n'*) [ "$(_fm_session_lock_anchor_in "$side")" = "$line" ] || return 1 ;;
    esac
  fi
  printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$(cd "$STATE" && pwd -P)" "$loop" "$stamp" "$line" "$front_birth" "$side"
}

issue_grant() {
  local tuple answer expected
  [ "$#" = 5 ] && [ "$2" = --loop ] && [ "$4" = --start ] || owner_error 'usage: fm-lock.sh recover --loop PID --start STAMP'
  [ -t 0 ] && [ -t 1 ] || owner_error 'recovery requires a terminal'
  local ancestor=$$ depth
  for ((depth=0; depth<64; depth++)); do
    [ "$ancestor" != 1 ] || break
    fm_proc_info "$ancestor" || owner_error 'cannot verify operator terminal ancestry'
    if fm_harness_process_matches "$FM_PROC_COMM" "$FM_PROC_ARGS"; then owner_error 'recovery requires an independent operator terminal'; fi
    ancestor=$FM_PROC_PPID
  done
  [ "$ancestor" = 1 ] || owner_error 'cannot verify operator terminal ancestry'
  tuple=$(recovery_tuple "$3" "$5") || owner_error 'cannot verify the legacy holder and selected loop'
  expected="$(cd "$STATE" && pwd -P) $(cat "$LOCK") $3"
  printf 'Confirm state directory, old holder and selected loop by entering "%s": ' "$expected"
  IFS= read -r answer && [ "$answer" = "$expected" ] || owner_error 'confirmation mismatch'
  fm_lock_acquire_wait "$CLAIM_LOCK" --refuse-unreapable || exit 1
  CLAIM_LOCK_HELD=1
  [ ! -e "$STATE/.lock-pending" ] && [ "$(recovery_tuple "$3" "$5")" = "$tuple" ] || owner_error 'legacy ownership changed'
  atomic_record "$STATE/.lock-recover" "$(($(date +%s) + 300))"$'\n'"$tuple" || owner_error 'cannot publish recovery grant'
  echo 'Recovery authorized for five minutes. Run bin/fm-session-start.sh in the selected loop.'
}

take_grant() {
  local expiry tuple grant=$STATE/.lock-recover
  [ -f "$grant" ] && [ ! -L "$grant" ] && IFS= read -r expiry < "$grant" || return 1
  case "$expiry" in ''|*[!0-9]*) return 1 ;; esac
  [ "$expiry" -ge "$(date +%s)" ] || return 1
  tuple=$(recovery_tuple "$me" "$birth") && [ "$tuple" = "$(tail -n +2 "$grant")" ] || return 1
  fm_lock_acquire_wait_max "$LEASE_LOCK" "$LEASE_LOCK_WAIT" || owner_error 'lease command still running'
  LEASE_LOCK_HELD=1
  REANCHOR=$old
  rm -f "$grant" || owner_error 'cannot consume recovery grant'
}

handoff_hash() {
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  fi
}

# The registered launcher, as line 1 and loop, issues one token for the loop it
# spawns. Only its hash is stored, bound to the home, birth and registration.
issue_handoff() {
  local token hash
  FM_LOCK_CONFIRMING=$STATE FM_LOCK_LOOP=$me FM_LOCK_LOOP_BIRTH=$birth fm_session_lock_decide "$STATE"
  [ "$FM_SESSION_LOCK_DECISION" = own ] && fm_main_owner_read "$STATE" && [ "$FM_MAIN_LOOP" = "$me" ] &&
    [ "$FM_MAIN_LINE" = "$me" ] && [ "$FM_MAIN_BIRTH" = "$birth" ] || owner_error 'handoff requires the registered launcher'
  token=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  hash=$(handoff_hash "$token")
  [ "${#token}" = 32 ] && [ -n "$hash" ] || owner_error 'cannot create a launcher handoff'
  atomic_record "$STATE/.lock-handoff" "$(printf 'v1\t%s\t%s\t%s\t%s\t%s' "$home" "$me" "$birth" "$FM_MAIN_TOKEN" "$hash")" \
    || owner_error 'cannot record the launcher handoff'
  printf '%s\n' "$token"
}

# A start-verified loop under the registered launcher redeems the token once.
redeem_handoff() {
  local rec=$STATE/.lock-handoff version rhome launcher lbirth rtoken hash pids
  [ -e "$rec" ] || [ -L "$rec" ] || return 0
  [ -n "$registration" ] || owner_error 'cannot verify the main process birth'
  { [ -f "$rec" ] && [ ! -L "$rec" ] && IFS=$'\t' read -r version rhome launcher lbirth rtoken hash < "$rec"; } \
    || owner_error 'launcher handoff unreadable'
  fm_main_owner_read "$STATE" && [ "$version" = v1 ] && [ "$rhome" = "$home" ] && [ "$launcher" = "$FM_MAIN_LOOP" ] &&
    [ "$launcher" = "$FM_MAIN_LINE" ] && [ "$launcher" = "$old" ] && [ "$lbirth" = "$FM_MAIN_BIRTH" ] &&
    [ "$rtoken" = "$FM_MAIN_TOKEN" ] && [ "$me" != "$launcher" ] || owner_error 'launcher handoff does not match the registered launcher'
  pids=$(fm_harness_ancestry_pids) && fm_harness_pid_listed "$launcher" "$pids" &&
    [ "$(fm_main_birth "$launcher" 2>/dev/null)" = "$lbirth" ] || owner_error 'launcher handoff requires a loop under the registered launcher'
  [ -n "$hash" ] && [ "$(handoff_hash "$FM_LOCK_HANDOFF")" = "$hash" ] || owner_error 'launcher handoff token mismatch'
  rm -f "$rec" || owner_error 'cannot consume the launcher handoff'
  begin_publication "$launcher"
  publish_lock_session_or_die
  commit_lock_session
  echo "lock acquired: harness pid $launcher"
  exit 0
}

# A surviving registered loop may repair a missing or damaged lock. Moving
# line 1 off its published front-end takes the guarded re-anchor path.
repair_registered_lock() {  # <refusal>
  fm_main_owner_read "$STATE" || owner_error "$1"
  fm_main_departed "$FM_MAIN_LOOP" "$FM_MAIN_BIRTH" && return 0
  [ "$me" = "$FM_MAIN_LOOP" ] && [ "$birth" = "$FM_MAIN_BIRTH" ] || owner_error "$1"
  [ "$FM_MAIN_LINE" != "$me" ] || return 0
  fm_lock_acquire_wait_max "$LEASE_LOCK" "$LEASE_LOCK_WAIT" || owner_error 'lease command still running'
  LEASE_LOCK_HELD=1
  REANCHOR=$FM_MAIN_LINE
}

case "${1:-}" in
  recover) issue_grant "$@"; exit 0 ;;
  handoff) [ "$#" = 1 ] || owner_error 'usage: fm-lock.sh handoff' ;;
  identify)
    if [ "$#" != 2 ] || ! fm_session_pid_valid "$2" || ! fm_harness_pid_alive "$2"; then
      owner_error 'expected a live harness PID'
    fi
    fm_main_birth "$2" || owner_error 'cannot read process birth'
    exit 0 ;;
  '') ;;
  *) echo 'usage: fm-lock.sh [status [--identity] | identify PID | recover --loop PID --start STAMP | handoff]' >&2; exit 2 ;;
esac
me=$(fm_session_lock_anchor_pid) || {
  if fm_win_boundary_applies; then
    echo "error: cannot identify this harness session on Windows: it publishes no session pid this build recognizes (see FM_WIN_HARNESS_PID_VARS in bin/fm-session-lock-lib.sh; CLAUDE_PID is taken only together with CLAUDE_CODE_SESSION_ID); operate read-only until resolved" >&2
  else
    echo "error: cannot locate harness process in ancestry" >&2
  fi
  exit 1
}
if [ "$CLAIM_LOCK_HELD" -ne 1 ]; then
  if ! fm_lock_try_acquire "$CLAIM_LOCK"; then
    sweep_pid=$(sed -n 's/^pid=//p' "$STATE/.startup-network.status" 2>/dev/null | tail -1)
    if [ -n "${FM_LOCK_HELD_PID:-}" ] && [ "$FM_LOCK_HELD_PID" = "$sweep_pid" ] && ! fm_session_lock_owned_by_self "$STATE"; then
      echo "error: the prior session's bounded startup sweep is finishing; operate read-only until it releases the fleet lock" >&2
      exit 1
    fi
    fm_lock_acquire_wait "$CLAIM_LOCK" --refuse-unreapable || exit 1
  fi
  CLAIM_LOCK_HELD=1
fi

if [ -e "$STATE/.lock-pending" ] || [ -L "$STATE/.lock-pending" ]; then
  finish_pending || owner_error 'incomplete session publication'
fi
fm_main_owner_read "$STATE" || :
register_main || registration=
if [ "${1:-}" = handoff ]; then
  [ -n "$registration" ] || owner_error 'cannot verify the main process birth'
  issue_handoff
  exit 0
fi
if [ ! -e "$LOCK" ] && [ ! -L "$LOCK" ]; then
  if [ -e "$STATE/.lock-owner" ] || [ -e "$STATE/.lock-format" ]; then
    repair_registered_lock 'missing lock with another surviving owner'
  elif [ -e "$LOCK_SESSION" ]; then
    fm_session_lock_anchor_state "$STATE"
    [ "$FM_SESSION_LOCK_ANCHOR_STATE" = gone ] || [ "$FM_SESSION_LOCK_ANCHOR_PID" = "$me" ] || owner_error 'missing lock with surviving sidecar'
  fi
fi
if [ -e "$LOCK" ] || [ -L "$LOCK" ]; then
  if [ ! -f "$LOCK" ] || [ -L "$LOCK" ]; then
    echo "error: session lock is not a regular file; operate read-only until resolved" >&2
    exit 1
  fi
  old=$(cat "$LOCK" 2>/dev/null) || {
    echo "error: session lock is unreadable; operate read-only until resolved" >&2
    exit 1
  }
  if ! fm_session_pid_valid "$old" && [ -e "$STATE/.lock-format" ]; then
    repair_registered_lock 'damaged lock with surviving owner'
  fi
  if [ -n "$registration" ] && take_grant; then
    :
  else
    FM_LOCK_CONFIRMING=$STATE FM_LOCK_LOOP=$me FM_LOCK_LOOP_BIRTH=$birth fm_session_lock_decide "$STATE"
    case "$FM_SESSION_LOCK_DECISION" in
      own) confirm_own_lock ;;
      unknown|foreign)
        [ -z "${FM_LOCK_HANDOFF:-}" ] || redeem_handoff
        refuse_live_owner "$FM_SESSION_LOCK_FOREIGN_OWNER_PID" ;;
      none)
        if [ "$FM_SESSION_LOCK_DECISION_REASON" = departed-loop ]; then
          begin_publication "$old"
          publish_lock_session_or_die
          commit_lock_session
          echo "lock acquired: harness pid $old"
          exit 0
        fi
        if [ "$FM_SESSION_LOCK_DECISION_REASON" != owner-departed ] && fm_session_lock_pid_blocks_reclaim "$old"; then
          refuse_live_owner "$old"
        fi ;;
    esac
  fi
fi
# Publish the sidecar, PID and owner under the pending marker.
begin_publication "$me"
publish_lock_session_or_die
if ! atomic_record "$LOCK" "$me" 2>/dev/null; then
  echo "error: cannot write session lock; operate read-only until resolved" >&2
  exit 1
fi
written=$(cat "$LOCK" 2>/dev/null) || {
  echo "error: cannot verify session lock ownership; operate read-only until resolved" >&2
  exit 1
}
if [ ! -f "$LOCK" ] || [ -L "$LOCK" ] || [ "$written" != "$me" ]; then
  echo "error: session lock ownership verification failed; operate read-only until resolved" >&2
  exit 1
fi
commit_lock_session
if [ -n "$REANCHOR" ] && ! fm_lease_rekey_holder "$REANCHOR" "$me"; then
  echo "warning: a task lease recorded against pid $REANCHOR could not be moved to pid $me, so it reads as stale" >&2
fi
if [ -n "$REANCHOR" ] && fm_autoarm_ledger_read "$STATE" && [ "$FM_AUTOARM_SESSION" = "$REANCHOR" ]; then
  if fm_lock_acquire_wait_max "$AUTOARM_LOCK" "$LEASE_LOCK_WAIT"; then
    AUTOARM_LOCK_HELD=1
  fi
  if [ "$AUTOARM_LOCK_HELD" -ne 1 ] || ! fm_autoarm_rekey_session "$STATE" "$REANCHOR" "$me"; then
    echo "warning: the Claude auto-arm rewake recorded against pid $REANCHOR could not be moved to pid $me, so a mid-turn guard can report supervision off until the next Stop" >&2
  fi
  release_autoarm_lock
fi
release_lease_lock
release_claim_lock
echo "lock acquired: harness pid $me"
