#!/usr/bin/env bash
# Session-lock sidecar records, model-loop anchor classification, the one
# ownership decision, and the read-only lock inspection. Sourced only by
# bin/fm-session-lock-lib.sh, which owns the harness identity, ancestry walk,
# and trusted session id this file reads; callers source that library and never
# this file directly. No side effects on source.

# Print the session id recorded beside the lock in state dir $1, or return 1.
# bin/fm-lock.sh is the only writer of state/.lock-session; a missing,
# symlinked, unreadable, or empty sidecar, or one whose first line contains a
# newline or carriage return, is simply no recorded id.
fm_session_lock_recorded_session_id() {  # <state>
  local text
  text=$(_fm_session_lock_sidecar_text "$1") || return 1
  _fm_session_lock_session_id_in "$text"
}

# Print the session id on line 1 of sidecar text $1, or return 1.
_fm_session_lock_session_id_in() {  # <sidecar-text>
  local recorded
  recorded=$(printf '%s\n' "$1" | sed -n '1p')
  [ -n "$recorded" ] || return 1
  case "$recorded" in *$'\r'*) return 1 ;; esac
  printf '%s\n' "$recorded"
}

# Print state dir $1's sidecar text, or return 1 when it is absent, a symlink,
# not a regular file, or cannot be read.
_fm_session_lock_sidecar_text() {  # <state>
  [ -f "$1/.lock-session" ] && [ ! -L "$1/.lock-session" ] || return 1
  cat "$1/.lock-session" 2>/dev/null
}

# Print the valid anchor pid on line 2 of sidecar text $1, or return 1.
# bin/fm-lock.sh writes the second sidecar line `anchor=<pid>` beside every
# trusted id: the recording session's own anchor pid (its CLAUDE_PID, or that
# pid tagged on Windows).
_fm_session_lock_anchor_in() {  # <sidecar-text>
  local line
  line=$(printf '%s\n' "$1" | sed -n '2p')
  case "$line" in anchor=*) ;; *) return 1 ;; esac
  line=${line#anchor=}
  fm_session_pid_valid "$line" || return 1
  printf '%s\n' "$line"
}

# Print the anchor start time on line 3 of sidecar text $1, or return 1.
# bin/fm-lock.sh writes it as the third line `anchor-start=<start>`
# (fm_process_start of the anchor) whenever that start time is readable; a
# sidecar without it, as for a tagged Windows anchor, records none.
_fm_session_lock_anchor_start_in() {  # <sidecar-text>
  local line
  line=$(printf '%s\n' "$1" | sed -n '3p')
  case "$line" in anchor-start=?*) ;; *) return 1 ;; esac
  printf '%s\n' "${line#anchor-start=}"
}

# Classify the model-loop anchor recorded in state dir $1's sidecar. Sets
# FM_SESSION_LOCK_ANCHOR_PID to the recorded pid and FM_SESSION_LOCK_ANCHOR_STATE
# to one of:
#   none        no sidecar exists, or it records no anchor.
#   unreadable  the sidecar exists but cannot be read, so whether it records an
#               anchor is not known.
#   gone        positive evidence the recorded process ended: no such pid, a
#               readable start time of the same kind that differs from the
#               recorded one, a tagged Windows pid whose readable executable
#               is not a verified harness, or the home's registered loop whose
#               registered incarnation has departed.
#   alive       the pid's readable start time equals the recorded one.
#   unknown     the pid still exists but its identity cannot be confirmed: no
#               start time is recorded, the current one cannot be read, or the
#               two come from different sources (fm_pid_start_time's
#               `proc-starttime=` form against its ps form) and cannot be
#               compared.
# shellcheck disable=SC2034 # Output globals, read by sourcing callers.
FM_SESSION_LOCK_ANCHOR_PID=
# shellcheck disable=SC2034 # Output globals, read by sourcing callers.
FM_SESSION_LOCK_ANCHOR_STATE=none
fm_session_lock_anchor_state() {  # <state>
  local text anchor recorded current
  FM_SESSION_LOCK_SNAPSHOT_ID=
  FM_SESSION_LOCK_OBSERVED_START=
  FM_SESSION_LOCK_ANCHOR_PID=
  FM_SESSION_LOCK_ANCHOR_STATE=none
  if [ -L "$1/.lock-session" ] || { [ -e "$1/.lock-session" ] && [ ! -f "$1/.lock-session" ]; }; then
    FM_SESSION_LOCK_ANCHOR_STATE=unreadable
    return 0
  fi
  [ -f "$1/.lock-session" ] || return 0
  if ! text=$(_fm_session_lock_sidecar_text "$1"); then
    FM_SESSION_LOCK_ANCHOR_STATE=unreadable
    return 0
  fi
  FM_SESSION_LOCK_SNAPSHOT_ID=$(_fm_session_lock_session_id_in "$text") || :
  anchor=$(_fm_session_lock_anchor_in "$text") || return 0
  FM_SESSION_LOCK_ANCHOR_PID=$anchor
  fm_session_lock_pid_verdict "$anchor"
  if [ "$FM_SESSION_LOCK_PID_VERDICT" = dead ] ||
    { fm_main_owner_read "$1" && [ "$anchor" = "$FM_MAIN_LOOP" ] && fm_main_departed "$FM_MAIN_LOOP" "$FM_MAIN_BIRTH"; }; then
    FM_SESSION_LOCK_ANCHOR_STATE=gone
    return 0
  fi
  case "$anchor" in
    "$FM_WIN_PID_PREFIX"*)
      if [ "$FM_SESSION_LOCK_PID_VERDICT" = readable ] \
        && ! fm_harness_process_matches "$FM_PROC_COMM" "$FM_PROC_ARGS"; then
        FM_SESSION_LOCK_ANCHOR_STATE=gone
        return 0
      fi
      ;;
  esac
  FM_SESSION_LOCK_ANCHOR_STATE=unknown
  recorded=$(_fm_session_lock_anchor_start_in "$text") || return 0
  if ! command -v fm_pid_start_time >/dev/null 2>&1; then
    # shellcheck disable=SC2034 # Read by the sourced fm-wake-lib.sh.
    local STATE=${FM_STATE_OVERRIDE:-$1}
    # shellcheck source=/dev/null
    . "$FM_SESSION_LOCK_LIB_DIR/fm-wake-lib.sh"
  fi
  current=$(fm_process_start "$anchor") || return 0
  # shellcheck disable=SC2034 # Used by fm-lock.sh during publication.
  FM_SESSION_LOCK_OBSERVED_START=$current
  case "$current:$recorded" in
    proc-starttime=*:proc-starttime=*) ;;
    proc-starttime=*:*|*:proc-starttime=*) return 0 ;;
  esac
  if [ "$current" = "$recorded" ]; then
    FM_SESSION_LOCK_ANCHOR_STATE=alive
  else
    FM_SESSION_LOCK_ANCHOR_STATE=gone
  fi
  return 0
}

# True when the lock in state dir $1 was recorded by this same Claude session:
# the trusted id equals the id recorded beside the lock. No trusted id, no
# sidecar, or a different recorded id is false.
fm_session_lock_same_session() {  # <state> [<ancestry-pids>]
  local state=$1 trusted recorded
  trusted=$(fm_session_lock_trusted_session_id "${2:-}") || return 1
  recorded=$(fm_session_lock_recorded_session_id "$state") || return 1
  [ "$recorded" = "$trusted" ]
}

# Resolve a verified loop independently of the mutable conversation id.
fm_session_lock_anchor_pid() {
  fm_harness_ancestry_snapshot || return 1
  fm_session_loop_in "$FM_ANCESTRY_PIDS"
}

# Incarnation records are tab-delimited. The owner suffix binds the published
# lock line, its birth and the publication generation to one registration.
fm_main_birth() {
  local pid=$1 stamp boot
  case "$pid" in
    win:*)
      fm_win_untag_pid "$pid" >/dev/null || return 1
      stamp=$(powershell.exe -NoProfile -NonInteractive -Command "(Get-Process -Id ${pid#win:} -ErrorAction Stop).StartTime.ToUniversalTime().Ticks" 2>/dev/null) || return 1
      stamp=${stamp%$'\r'}
      case "$stamp" in ''|*[!0-9]*) return 1 ;; esac
      printf 'win-ticks=%s\n' "$stamp"
      return ;;
  esac
  if ! command -v fm_pid_start_time >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$FM_SESSION_LOCK_LIB_DIR/fm-wake-lib.sh"
  fi
  stamp=$(fm_process_start "$pid") || return 1
  case "$stamp" in
    proc-starttime=*)
      IFS= read -r boot < /proc/sys/kernel/random/boot_id || return 1
      stamp="$stamp@$boot" ;;
  esac
  printf '%s\n' "$stamp"
}

fm_process_start() {
  local stamp
  if stamp=$(fm_pid_start_time "$1" 2>/dev/null) && [ -n "$stamp" ]; then
    printf '%s\n' "$stamp"
    return 0
  fi
  [ "$(uname -s 2>/dev/null)" = Darwin ] && _fm_ps_exec_denied && command -v python3 >/dev/null 2>&1 || return 1
  stamp=$(LC_ALL=C python3 "$FM_SESSION_LOCK_LIB_DIR/fm-procinfo.py" --lstart "$1" 2>/dev/null) && [ -n "$stamp" ] || return 1
  printf '%s\n' "$stamp"
}

fm_main_record_path() {
  printf '%s/.main-sessions/%s\n' "$1" "${2/:/-}"
}

fm_main_owner_read() {
  local state=$1 version home extra path reg expected
  [ -f "$state/.lock-owner" ] && [ ! -L "$state/.lock-owner" ] || return 1
  [ -f "$state/.lock-format" ] && [ ! -L "$state/.lock-format" ] && [ "$(<"$state/.lock-format")" = v1 ] || return 1
  IFS=$'\t' read -r version home FM_MAIN_LOOP FM_MAIN_BIRTH FM_MAIN_TOKEN FM_MAIN_LINE FM_MAIN_LINE_BIRTH FM_MAIN_GENERATION extra < "$state/.lock-owner" || return 1
  [ "$version" = v1 ] && [ "$home" = "$(cd "$state" && pwd -P)" ] && [ -z "$extra" ] || return 1
  fm_session_pid_valid "$FM_MAIN_LOOP" && fm_session_pid_valid "$FM_MAIN_LINE" || return 1
  [ -n "$FM_MAIN_GENERATION" ] && [ -n "$FM_MAIN_TOKEN" ] || return 1
  [ "$FM_MAIN_LINE" != "$FM_MAIN_LOOP" ] || [ "$FM_MAIN_BIRTH" = "$FM_MAIN_LINE_BIRTH" ] || return 1
  path=$(fm_main_record_path "$state" "$FM_MAIN_LOOP")
  [ -f "$path" ] && [ ! -L "$path" ] && [ ! -L "$state/.main-sessions" ] || return 1
  IFS= read -r reg < "$path" || return 1
  printf -v expected 'v1\t%s\t%s\t%s\t%s' "$home" "$FM_MAIN_LOOP" "$FM_MAIN_BIRTH" "$FM_MAIN_TOKEN"
  [ "$reg" = "$expected" ]
}

# True when observed birth $1 is positive evidence that a different process
# now holds a pid registered with birth $2: both are of the same form and differ.
_fm_main_birth_differs() {  # <observed> <registered>
  [ -n "$1" ] && [ "$1" != "$2" ] || return 1
  case "$1:$2" in
    proc-starttime=*:proc-starttime=*|win-ticks=*:win-ticks=*) ;;
    proc-starttime=*:*|*:proc-starttime=*|win-ticks=*:*|*:win-ticks=*) return 1 ;;
  esac
}

# True when the process registered as pid $1 with birth $2 has positively
# departed: nothing holds the pid, or its readable birth differs.
fm_main_departed() {  # <pid> <registered-birth>
  local birth
  fm_session_lock_pid_verdict "$1"
  [ "$FM_SESSION_LOCK_PID_VERDICT" != dead ] || return 0
  birth=$(fm_main_birth "$1" 2>/dev/null) || return 1
  _fm_main_birth_differs "$birth" "$2"
}

# A loop seen running under a process registered in this home is a background
# loop. Its classification is kept beside the registrations as <pid>.background,
# bound to the home and that loop's birth, so it stays a non-owner after its
# ancestry or the publication changes. A later process reusing the pid has
# another birth and is not affected.
fm_main_background_marked() {  # <state> <pid> [<birth>]
  local path version home pid mark extra birth=${3:-}
  path="$(fm_main_record_path "$1" "$2").background"
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  IFS=$'\t' read -r version home pid mark extra < "$path" || return 0
  [ "$version" = v1 ] && [ "$pid" = "$2" ] && [ -z "$extra" ] || return 0
  [ "$home" = "$(cd "$1" && pwd -P)" ] || return 1
  [ -n "$birth" ] || birth=$(fm_main_birth "$2" 2>/dev/null) || return 0
  ! _fm_main_birth_differs "$birth" "$mark"
}

fm_main_mark_background() {  # <state> <pid>
  local path birth home tmp
  [ -d "$1/.main-sessions" ] && [ ! -L "$1/.main-sessions" ] || return 1
  birth=$(fm_main_birth "$2" 2>/dev/null) || return 1
  home=$(cd "$1" && pwd -P) || return 1
  path="$(fm_main_record_path "$1" "$2").background"
  tmp=$(mktemp "$1/.main-sessions/.background.XXXXXX" 2>/dev/null) || return 1
  if printf 'v1\t%s\t%s\t%s\n' "$home" "$2" "$birth" > "$tmp" && mv -f "$tmp" "$path"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Classify the innermost process of ancestry run $2 before anything resolves
# or publishes ownership: 0 when it is a recorded background loop, 2 when it
# is one but its classification could not be recorded, 3 when a walk that
# stopped early leaves it unclassified, 1 otherwise. A registration counts
# unless the listed process's birth positively differs; the parent such a walk
# stopped at counts too.
fm_main_background_seen() {  # <state> <pids>
  local state=$1 inner=${2%%$'\n'*} list='' pid path version home rpid rbirth rest observed
  [ -d "$state/.main-sessions" ] && [ -n "$inner" ] || return 1
  fm_main_background_marked "$state" "$inner" && return 0
  [ "$2" = "$inner" ] || list=${2#*$'\n'}
  if [ "$2" = "$FM_ANCESTRY_PIDS" ] && [ -n "$FM_ANCESTRY_UNREAD" ]; then
    list=${list:+$list$'\n'}$FM_ANCESTRY_UNREAD
  fi
  [ -z "$list" ] || while IFS= read -r pid; do
    path=$(fm_main_record_path "$state" "$pid")
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    IFS=$'\t' read -r version home rpid rbirth rest < "$path" || continue
    [ "$version" = v1 ] && [ "$rpid" = "$pid" ] && [ -n "$rest" ] && [ "$home" = "$(cd "$state" && pwd -P)" ] || continue
    observed=$(fm_main_birth "$pid" 2>/dev/null) || observed=
    ! _fm_main_birth_differs "$observed" "$rbirth" || continue
    fm_main_mark_background "$state" "$inner" || return 2
    return 0
  done <<< "$list"
  fm_harness_ancestry_complete "$2" || return 3
  return 1
}

# True when line $2 of home $1 names no holder: it is not a pid, or the home is
# registered and the line is not its published line but its registered loop pid,
# which only the registration identifies, or names no live holder.
fm_main_line_damaged() {  # <state> <line>
  fm_session_pid_valid "$2" || return 0
  fm_main_owner_read "$1" && [ "$2" != "$FM_MAIN_LINE" ] || return 1
  [ "$2" = "$FM_MAIN_LOOP" ] || ! fm_session_lock_pid_blocks_reclaim "$2"
}

# True while pid $1 is the published front-end and still its incarnation.
_fm_main_line_current() {  # <pid>
  [ "$1" = "$FM_MAIN_LINE" ] || return 1
  fm_session_lock_pid_verdict "$1"
  [ "$FM_SESSION_LOCK_PID_VERDICT" != dead ] && [ "$(fm_main_birth "$1" 2>/dev/null)" = "$FM_MAIN_LINE_BIRTH" ]
}

# A loop may survive a change of front-end or session id. Only the exact
# process, including its birth, can confirm its publication. A failed birth
# probe is replaced only by the birth fm-lock.sh observed for the same loop
# during the current acquisition (FM_LOCK_LOOP and FM_LOCK_LOOP_BIRTH).
fm_main_decide() {
  local state=$1 line=$2 pids=$3 caller birth='' departed=0 front='' gen
  FM_SESSION_LOCK_DECISION=unknown
  FM_SESSION_LOCK_DECISION_REASON=owner-unverified
  fm_main_owner_read "$state" || return 0
  gen=$FM_MAIN_GENERATION
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=$FM_MAIN_LOOP
  fm_session_lock_pid_verdict "$FM_MAIN_LOOP"
  case "$FM_SESSION_LOCK_PID_VERDICT" in
    dead) departed=1 ;;
    readable)
      if [ "$FM_SESSION_LOCK_ANCHOR_PID" = "$FM_MAIN_LOOP" ] && [ -n "$FM_SESSION_LOCK_OBSERVED_START" ] &&
        [ "${FM_SESSION_LOCK_OBSERVED_START#proc-starttime=}" = "$FM_SESSION_LOCK_OBSERVED_START" ]; then
        birth=$FM_SESSION_LOCK_OBSERVED_START
      elif ! birth=$(fm_main_birth "$FM_MAIN_LOOP" 2>/dev/null); then
        FM_SESSION_LOCK_DECISION_REASON="anchor-unverified"
        [ "${FM_LOCK_CONFIRMING:-}" = "$state" ] && [ "${FM_LOCK_LOOP:-}" = "$FM_MAIN_LOOP" ] &&
          [ -n "${FM_LOCK_LOOP_BIRTH:-}" ] || return 0
        birth=$FM_LOCK_LOOP_BIRTH
      fi
      if [ "$birth" != "$FM_MAIN_BIRTH" ]; then
        _fm_main_birth_differs "$birth" "$FM_MAIN_BIRTH" || return 0
        departed=1
      fi
      ;;
    *) return 0 ;;
  esac
  if [ "$departed" = 1 ]; then
    FM_SESSION_LOCK_DECISION_REASON=owner-unverified
    if [ "$line" = "$FM_MAIN_LINE" ] && { [ "$line" = "$FM_MAIN_LOOP" ] || fm_main_departed "$line" "$FM_MAIN_LINE_BIRTH"; }; then
      FM_SESSION_LOCK_DECISION_REASON=owner-departed
    elif [ "$line" = "$FM_MAIN_LINE" ] && fm_harness_pid_listed "$line" "$pids" &&
      [ "$(fm_main_birth "$line")" = "$FM_MAIN_LINE_BIRTH" ]; then
      FM_SESSION_LOCK_DECISION_REASON='departed-loop'
    fi
    FM_SESSION_LOCK_DECISION=none
    caller=$(fm_session_loop_in "$pids") || caller=
    _fm_session_lock_hold_for_anchor "$caller"
    return 0
  fi
  FM_SESSION_LOCK_DECISION_REASON=owner-unverified
  fm_harness_process_matches "$FM_PROC_COMM" "$FM_PROC_ARGS" || return 0
  if [ "$pids" = "$FM_MAIN_LOOP" ]; then
    caller=$pids
  else
    caller=$(fm_session_loop_in "$pids") || caller=
  fi
  if [ "$caller" != "$FM_MAIN_LOOP" ]; then
    if fm_harness_pid_listed "$FM_MAIN_LOOP" "$pids"; then
      FM_SESSION_LOCK_DECISION_REASON=background-loop
    elif [ -n "$caller" ]; then
      FM_SESSION_LOCK_DECISION=foreign
    fi
    return 0
  fi
  if [ "$line" != "$FM_MAIN_LINE" ]; then
    if fm_harness_pid_alive "$line"; then
      FM_SESSION_LOCK_DECISION=foreign
      FM_SESSION_LOCK_FOREIGN_OWNER_PID=$line
    fi
    return 0
  fi
  if [ "$line" != "$caller" ] && ! _fm_main_line_current "$line"; then
    [ "${FM_LOCK_CONFIRMING:-}" = "$state" ] && fm_main_departed "$line" "$FM_MAIN_LINE_BIRTH" || return 0
    front=departed
  fi
  case "$FM_SESSION_LOCK_ANCHOR_STATE" in
    alive|unknown) [ "$FM_SESSION_LOCK_ANCHOR_PID" = "$caller" ] || return 0 ;;
    gone|unreadable) return 0 ;;
  esac
  fm_main_owner_read "$state" && [ "$gen" = "$FM_MAIN_GENERATION" ] && [ ! -e "$state/.lock-pending" ] || return 0
  [ "$front" != departed ] || FM_SESSION_LOCK_DECISION_REASON='front-departed'
  FM_SESSION_LOCK_DECISION=own
}

# The one loop resolver for every reader and writer. CLAUDE_PID counts only
# as the innermost harness process; an inherited launcher pid further out
# is no evidence of this session's loop. Without it, only a single-process
# run whose walk reached its end is an unambiguous direct engine.
fm_session_loop_in() {
  local pids=$1
  if [ -n "${CLAUDE_PID:-}" ] && [ "${pids%%$'\n'*}" = "$CLAUDE_PID" ]; then
    fm_proc_info "$CLAUDE_PID" || return 1
    fm_harness_process_matches "$FM_PROC_COMM" "$FM_PROC_ARGS" && [ "$FM_HARNESS_IS_CLAUDE" = 1 ] || return 1
    printf '%s\n' "$CLAUDE_PID"
  else
    case "$pids" in ''|*$'\n'*) return 1 ;; esac
    fm_harness_ancestry_complete "$pids" || return 1
    printf '%s\n' "$pids"
  fi
}

# Read the sidecar once. A live or unresolved competing anchor wins over
# ancestry. Migrated homes require the published incarnation. Legacy homes
# need a direct engine or a distinct loop anchor under a shared launcher.
# shellcheck disable=SC2034 # Output global.

FM_SESSION_LOCK_DECISION=none
# shellcheck disable=SC2034 # Output globals, read by sourcing callers.
FM_SESSION_LOCK_DECISION_REASON=
# shellcheck disable=SC2034 # Output global, read by the sourcing guard caller.
FM_SESSION_LOCK_FOREIGN_OWNER_PID=
fm_session_lock_decide() {  # <state> [<ancestry-snapshot>]
  local state=$1 lock_pid='' pids='' walked=0 loop
  FM_SESSION_LOCK_DECISION=none
  FM_SESSION_LOCK_DECISION_REASON=
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=
  FM_SESSION_LOCK_SNAPSHOT_ID=
  [ ! -f "$state/.lock" ] || { IFS= read -r lock_pid < "$state/.lock"; } 2>/dev/null || :
  if [ -n "${2:-}" ]; then
    pids=$2 walked=1
  elif [ "$lock_pid" = "$PPID" ] && [ "${CLAUDE_PID:-$PPID}" = "$PPID" ] && [ "${FM_LOCK_CONFIRMING:-}" != "$state" ]; then
    if fm_main_background_marked "$state" "$PPID"; then
      _fm_session_lock_refuse_unclassified "$lock_pid" 0
      return 0
    fi
  else
    walked=2
    fm_harness_ancestry_snapshot && walked=1 pids=$FM_ANCESTRY_PIDS
  fi
  [ "$walked" != 1 ] || ! _fm_session_lock_classified_refusal "$state" "$pids" "$lock_pid" || return 0
  if [ -e "$state/.lock-pending" ] || [ -L "$state/.lock-pending" ]; then
    FM_SESSION_LOCK_DECISION=unknown
    FM_SESSION_LOCK_DECISION_REASON=owner-unverified
    return 0
  fi
  if [ -L "$state/.lock" ] || { [ -e "$state/.lock" ] && [ ! -f "$state/.lock" ]; }; then
    FM_SESSION_LOCK_DECISION=unknown
    FM_SESSION_LOCK_DECISION_REASON='lock-nonregular'
    return 0
  fi
  if ! lock_pid=$(cat "$state/.lock" 2>/dev/null); then
    if [ -e "$state/.lock" ]; then
      FM_SESSION_LOCK_DECISION=unknown
      FM_SESSION_LOCK_DECISION_REASON='lock-unreadable'
      return 0
    fi
    lock_pid=
  fi
  fm_session_lock_anchor_state "$state"
  if [ "$FM_SESSION_LOCK_ANCHOR_STATE" = unreadable ]; then
    FM_SESSION_LOCK_DECISION=unknown
    FM_SESSION_LOCK_DECISION_REASON=sidecar-unreadable
    FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
    return 0
  fi
  if fm_main_line_damaged "$state" "$lock_pid"; then
    loop=
    [ "$walked" != 1 ] || loop=$(fm_session_loop_in "$pids") || loop=
    _fm_session_lock_hold_for_anchor "$loop"
    return 0
  fi
  if [ "$lock_pid" = "$PPID" ] && [ -f "$state/.lock-owner" ] &&
    [ "${CLAUDE_PID:-$PPID}" = "$PPID" ] && [ "${FM_LOCK_CONFIRMING:-}" != "$state" ]; then
    fm_main_decide "$state" "$lock_pid" "$PPID"
    return 0
  fi
  if [ "$walked" = 0 ]; then
    walked=2
    fm_harness_ancestry_snapshot && walked=1 pids=$FM_ANCESTRY_PIDS
    [ "$walked" != 1 ] || ! _fm_session_lock_classified_refusal "$state" "$pids" "$lock_pid" || return 0
  fi
  if [ "$walked" != 1 ]; then
    if [ -e "$state/.lock-owner" ] || [ -e "$state/.lock-format" ]; then
      FM_SESSION_LOCK_DECISION=unknown
      FM_SESSION_LOCK_DECISION_REASON=ancestry-unresolved
      FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
      return 0
    fi
    case "$FM_SESSION_LOCK_ANCHOR_STATE" in
      alive|unknown)
        FM_SESSION_LOCK_DECISION=unknown
        FM_SESSION_LOCK_DECISION_REASON=ancestry-unresolved
        FM_SESSION_LOCK_FOREIGN_OWNER_PID=$FM_SESSION_LOCK_ANCHOR_PID
        ;;
      *)
        if fm_session_lock_pid_blocks_reclaim "$lock_pid"; then
          FM_SESSION_LOCK_DECISION=unknown
          FM_SESSION_LOCK_DECISION_REASON=ancestry-unresolved
          FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
        fi
        ;;
    esac
    return 0
  fi
  case "$FM_SESSION_LOCK_ANCHOR_STATE" in
    alive|unknown)
      if ! fm_harness_pid_listed "$FM_SESSION_LOCK_ANCHOR_PID" "$pids"; then
        FM_SESSION_LOCK_FOREIGN_OWNER_PID=$FM_SESSION_LOCK_ANCHOR_PID
        if ! fm_harness_ancestry_complete "$pids"; then
          FM_SESSION_LOCK_DECISION=unknown
          FM_SESSION_LOCK_DECISION_REASON='ancestry-incomplete'
        elif [ "$FM_SESSION_LOCK_ANCHOR_STATE" = unknown ]; then
          FM_SESSION_LOCK_DECISION=unknown
          FM_SESSION_LOCK_DECISION_REASON='anchor-unverified'
        else
          FM_SESSION_LOCK_DECISION=foreign
        fi
        return 0
      fi
      ;;
  esac
  if [ -e "$state/.lock-owner" ] || [ -L "$state/.lock-owner" ] || [ -e "$state/.lock-format" ] || [ -L "$state/.lock-format" ]; then
    fm_main_decide "$state" "$lock_pid" "$pids"
    return 0
  fi
  loop=$(fm_session_loop_in "$pids") || loop=
  if fm_harness_pid_listed "$lock_pid" "$pids"; then
    if [ "$lock_pid" = "$loop" ] ||
      { [ -n "$loop" ] && [ "$FM_SESSION_LOCK_ANCHOR_STATE" = alive ] && [ "$FM_SESSION_LOCK_ANCHOR_PID" = "$loop" ]; }; then
      FM_SESSION_LOCK_DECISION=own
    else
      FM_SESSION_LOCK_DECISION=unknown
      FM_SESSION_LOCK_DECISION_REASON=legacy-front
      FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
    fi
    return 0
  fi
  if [ -n "$loop" ] && [ "$FM_SESSION_LOCK_ANCHOR_STATE" = alive ] && [ "$FM_SESSION_LOCK_ANCHOR_PID" = "$loop" ] \
    && [ -n "$FM_SESSION_LOCK_SNAPSHOT_ID" ] \
    && [ "$(fm_session_lock_trusted_session_id "$pids")" = "$FM_SESSION_LOCK_SNAPSHOT_ID" ] \
    && fm_harness_pid_alive "$lock_pid"; then
    FM_SESSION_LOCK_DECISION=own
    return 0
  fi
  if fm_session_lock_pid_blocks_reclaim "$lock_pid"; then
    # shellcheck disable=SC2034 # Output global, read by sourcing callers.
    FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
    if [ "$FM_SESSION_LOCK_PID_VERDICT" != readable ]; then
      FM_SESSION_LOCK_DECISION=unknown
      FM_SESSION_LOCK_DECISION_REASON='holder-unverified'
    elif ! fm_harness_ancestry_complete "$pids"; then
      FM_SESSION_LOCK_DECISION=unknown
      FM_SESSION_LOCK_DECISION_REASON='ancestry-incomplete'
    else
      FM_SESSION_LOCK_DECISION=foreign
    fi
  fi
  [ "$FM_SESSION_LOCK_DECISION" != none ] || _fm_session_lock_hold_for_anchor "$loop"
  return 0
}

# Classify ancestry run $2 in home $1 and refuse as its result requires;
# false when the caller is not refused by it.
_fm_session_lock_classified_refusal() {  # <state> <pids> <lock-pid>
  local rc=0
  fm_main_background_seen "$1" "$2" || rc=$?
  _fm_session_lock_refuse_unclassified "$3" "$rc"
}

# Turn a background classification result (fm_main_background_seen) into
# the refusal it requires; false when the caller is not refused by it.
_fm_session_lock_refuse_unclassified() {  # <lock-pid> <classification>
  case $2 in
    0|2) FM_SESSION_LOCK_DECISION_REASON=background-loop ;;
    3) FM_SESSION_LOCK_DECISION_REASON='ancestry-incomplete' ;;
    *) return 1 ;;
  esac
  FM_SESSION_LOCK_DECISION=unknown
  # shellcheck disable=SC2034 # Output global, read by sourcing callers.
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=$1
}

# A live or unresolved sidecar anchor that is not the caller's own loop keeps
# a lock this session does not own from reading as free, whether line 1 is
# dead or damaged.
_fm_session_lock_hold_for_anchor() {  # <caller-loop>
  case "$FM_SESSION_LOCK_ANCHOR_STATE" in alive|unknown) ;; *) return 0 ;; esac
  [ "$FM_SESSION_LOCK_ANCHOR_PID" != "$1" ] || return 0
  # shellcheck disable=SC2034 # Output global, read by sourcing callers.
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=$FM_SESSION_LOCK_ANCHOR_PID
  if [ "$FM_SESSION_LOCK_ANCHOR_STATE" = alive ]; then
    FM_SESSION_LOCK_DECISION=foreign
  else
    FM_SESSION_LOCK_DECISION=unknown
    FM_SESSION_LOCK_DECISION_REASON='anchor-unverified'
  fi
}

# True when fm_session_lock_decide finds this process's session owns state dir
# $1's lock.
fm_session_lock_owned_by_self() {  # <state> [<ancestry-snapshot>]
  fm_session_lock_decide "$1" "${2:-}"
  [ "$FM_SESSION_LOCK_DECISION" = own ]
}

# True when fm_session_lock_decide refuses this process the lock in state dir
# $1, as bin/fm-lock.sh does: a live holder that is not this process's session
# (foreign), or a holder that may be live but cannot be verified (unknown, with
# FM_SESSION_LOCK_DECISION_REASON). Names the holder in
# FM_SESSION_LOCK_FOREIGN_OWNER_PID for a diagnostic caller.
fm_session_lock_foreign_owner_live() {  # <state>
  fm_session_lock_decide "$1"
  if [ "$FM_SESSION_LOCK_DECISION" = none ] && { [ -e "$1/.lock-owner" ] || [ -e "$1/.lock-format" ]; }; then
    FM_SESSION_LOCK_DECISION=unknown
    FM_SESSION_LOCK_DECISION_REASON=owner-unverified
  fi
  case "$FM_SESSION_LOCK_DECISION" in
    foreign|unknown) return 0 ;;
  esac
  return 1
}

# Print why the last fm_session_lock_decide verdict of unknown could not verify
# the holder, from FM_SESSION_LOCK_DECISION_REASON.
fm_session_lock_decision_reason_text() {
  case "$FM_SESSION_LOCK_DECISION_REASON" in
    owner-unverified) printf '%s\n' "the durable session owner cannot be verified, rerun bin/fm-session-start.sh to reacquire" ;;
    background-loop) printf '%s\n' "this session was seen running under another session registered in this home, so it cannot prove it owns this home; restart it as an ordinary foreground session" ;;
    legacy-front) printf '%s\n' "the lock was recorded before model-loop anchors existed under a front-end this session shares, so the original model loop cannot be told from a duplicate" ;;
    sidecar-unreadable) printf '%s\n' "the session sidecar beside the lock cannot be read" ;;
    ancestry-unresolved) printf '%s\n' "this session's harness ancestry cannot be read" ;;
    lock-unreadable) printf '%s\n' "the session lock cannot be read" ;;
    lock-nonregular) printf '%s\n' "the session lock is not a regular file" ;;
    ancestry-incomplete) printf '%s\n' "this session's harness ancestry could not be read to its end, so the recorded holder may be this session's own" ;;
    anchor-unverified) printf '%s\n' "the recorded model-loop anchor has not been shown to have exited, but its identity cannot be confirmed by its recorded start time" ;;
    holder-unverified) printf '%s\n' "the lock holder has not been shown to have exited, but its identity cannot be read" ;;
    *) printf '%s\n' "whether the holder is still running cannot be verified" ;;
  esac
}

# Read-only classification of state/.lock for machine-readable callers.
# Never acquires the lock. A held lock is not proof the holder is consuming
# wakes; that question belongs to the inbox readiness projection.
#
# Sets:
#   FM_LOCK_INSPECT_STATE         free|held|stale|unreadable|unknown
#   FM_LOCK_INSPECT_PID           recorded pid, or empty
#   FM_LOCK_INSPECT_LIVE_HARNESS  true|false|unknown
#
# held: the recorded pid is a live verified harness, or, when it is not, the
# sidecar's recorded model-loop anchor is alive by its recorded start time
# (fm_session_lock_anchor_state) and is a live verified harness; the pid then
# names that anchor.
# stale: the recorded pid is gone.
# unknown: the file or pid cannot be classified without guessing, including a
# live process that is not a verified harness, and a line 1 that is not held
# while the sidecar's recorded model-loop anchor still exists but cannot be
# confirmed by its start time or whose harness identity cannot be read; the pid
# then names that anchor and FM_LOCK_INSPECT_DETAIL is anchor-unverified. A
# valid line 1 whose identity cannot be read and that is not otherwise
# classified is unknown with FM_LOCK_INSPECT_DETAIL holder-unverified. A
# line 1 that is not held beside a sidecar that exists but cannot be read is
# unknown too, with FM_LOCK_INSPECT_DETAIL sidecar-unreadable. A migrated home
# is classified by its registered incarnation instead
# (_fm_session_lock_inspect_registered). Existence of a lock file, a session
# record, or a pane is never treated as liveness.
# shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
FM_LOCK_INSPECT_STATE=unknown
FM_LOCK_INSPECT_PID=
FM_LOCK_INSPECT_LIVE_HARNESS=unknown
FM_LOCK_INSPECT_DETAIL=
# A migrated home whose line 1 is the published line, or is damaged, is held
# while its registered loop is the registered incarnation. After that loop
# departs it is held by a distinct published front-end that is still its
# registered incarnation, and is otherwise stale here; a stale result then
# still yields to a live or unverifiable sidecar anchor in
# fm_session_lock_inspect. A loop or front-end whose birth or harness identity
# cannot be established is unknown.
# shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
_fm_session_lock_inspect_registered() {  # <line-pid>
  local birth
  FM_LOCK_INSPECT_STATE=unknown
  FM_LOCK_INSPECT_LIVE_HARNESS=unknown
  if fm_main_departed "$FM_MAIN_LOOP" "$FM_MAIN_BIRTH"; then
    if [ "$FM_MAIN_LINE" = "$FM_MAIN_LOOP" ] || fm_main_departed "$FM_MAIN_LINE" "$FM_MAIN_LINE_BIRTH"; then
      FM_LOCK_INSPECT_STATE=stale
      FM_LOCK_INSPECT_LIVE_HARNESS=false
    elif _fm_main_line_current "$FM_MAIN_LINE" && [ "$FM_SESSION_LOCK_PID_VERDICT" = readable ] &&
      fm_harness_process_matches "$FM_PROC_COMM" "$FM_PROC_ARGS"; then
      FM_LOCK_INSPECT_STATE=held
      FM_LOCK_INSPECT_LIVE_HARNESS=true
      FM_LOCK_INSPECT_PID=$FM_MAIN_LINE
    else
      FM_LOCK_INSPECT_PID=$FM_MAIN_LINE
      FM_LOCK_INSPECT_DETAIL='anchor-unverified'
    fi
    return 0
  fi
  fm_session_lock_pid_verdict "$FM_MAIN_LOOP"
  birth=$(fm_main_birth "$FM_MAIN_LOOP" 2>/dev/null) || birth=
  if [ "$birth" != "$FM_MAIN_BIRTH" ] || [ "$FM_SESSION_LOCK_PID_VERDICT" != readable ] ||
    ! fm_harness_process_matches "$FM_PROC_COMM" "$FM_PROC_ARGS"; then
    FM_LOCK_INSPECT_PID=$FM_MAIN_LOOP
    FM_LOCK_INSPECT_DETAIL='anchor-unverified'
    return 0
  fi
  FM_LOCK_INSPECT_STATE=held
  FM_LOCK_INSPECT_LIVE_HARNESS=true
  if [ "$1" != "$FM_MAIN_LOOP" ] && ! _fm_main_line_current "$1"; then
    FM_LOCK_INSPECT_PID=$FM_MAIN_LOOP
  fi
}

fm_session_lock_inspect() {  # <state>
  local state=$1 lock pid
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_STATE=unknown
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_PID=
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_LIVE_HARNESS=unknown
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_DETAIL=
  lock="$state/.lock"
  if [ -e "$state/.lock-pending" ] || [ -L "$state/.lock-pending" ]; then
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  fi
  if [ -e "$state/.lock-format" ] && ! fm_main_owner_read "$state"; then
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  fi
  pid=
  if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    if [ ! -e "$state/.lock-format" ]; then
      FM_LOCK_INSPECT_STATE=free
      FM_LOCK_INSPECT_LIVE_HARNESS=false
    fi
  else
    if [ ! -f "$lock" ] || [ -L "$lock" ]; then
      FM_LOCK_INSPECT_STATE=unreadable
      return 0
    fi
    pid=$(cat "$lock" 2>/dev/null) || {
      FM_LOCK_INSPECT_STATE=unreadable
      return 0
    }
    pid=${pid%%$'\n'*}
    # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
    FM_LOCK_INSPECT_PID=$pid
  fi
  if [ -e "$state/.lock-format" ] && { [ "$pid" = "$FM_MAIN_LINE" ] || fm_main_line_damaged "$state" "$pid"; }; then
    _fm_session_lock_inspect_registered "$pid"
    [ "$FM_LOCK_INSPECT_STATE" = stale ] || return 0
  elif fm_session_pid_valid "$pid"; then
    # One verdict for every identity form. A tagged Windows pid is resolved by
    # this same call through the Windows table, so the match below is the single
    # place "live verified harness" is decided.
    fm_session_lock_pid_verdict "$pid"
    case "$FM_SESSION_LOCK_PID_VERDICT" in
      dead)
        # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
        FM_LOCK_INSPECT_STATE=stale
        # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
        FM_LOCK_INSPECT_LIVE_HARNESS=false
        ;;
      readable)
        if fm_harness_process_matches "$FM_PROC_COMM" "$FM_PROC_ARGS"; then
          # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
          FM_LOCK_INSPECT_STATE=held
          # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
          FM_LOCK_INSPECT_LIVE_HARNESS=true
        else
          # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
          FM_LOCK_INSPECT_LIVE_HARNESS=false
        fi
        ;;
      unreadable)
        # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
        FM_LOCK_INSPECT_DETAIL='holder-unverified'
        ;;
    esac
  fi
  [ "$FM_LOCK_INSPECT_STATE" != held ] || return 0
  fm_session_lock_anchor_state "$state"
  if [ "$FM_SESSION_LOCK_ANCHOR_STATE" = unreadable ]; then
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_STATE=unknown
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_LIVE_HARNESS=unknown
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_DETAIL='sidecar-unreadable'
    return 0
  fi
  if [ "$FM_SESSION_LOCK_ANCHOR_STATE" = alive ] && ! fm_harness_pid_alive "$FM_SESSION_LOCK_ANCHOR_PID"; then
    FM_SESSION_LOCK_ANCHOR_STATE=unknown
  fi
  if [ "$FM_SESSION_LOCK_ANCHOR_STATE" = unknown ]; then
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_STATE=unknown
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_PID=$FM_SESSION_LOCK_ANCHOR_PID
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_LIVE_HARNESS=unknown
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_DETAIL='anchor-unverified'
    return 0
  fi
  if [ "$FM_SESSION_LOCK_ANCHOR_STATE" = alive ]; then
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_STATE=held
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_PID=$FM_SESSION_LOCK_ANCHOR_PID
    # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
    FM_LOCK_INSPECT_LIVE_HARNESS=true
  fi
}
