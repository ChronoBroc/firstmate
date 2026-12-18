#!/usr/bin/env bash
# Registered main-session records: process birth, the published owner and its
# per-loop registrations, departure of a registered incarnation, durable
# background-loop classification, and damaged lock lines. Sourced only by
# bin/fm-session-lock-lib.sh, which owns the harness identity and ancestry walk
# this file reads; callers source that library and never this file directly.
# The one ownership decision built on these records stays in
# bin/fm-session-lock-decision-lib.sh. No side effects on source.

# True when home $1 carries either registration indicator. Such a home is
# decided only from its validated registration: an incomplete publication is
# refused, never read as a legacy or free lock.
fm_main_migrated() {  # <state>
  [ -e "$1/.lock-owner" ] || [ -L "$1/.lock-owner" ] || [ -e "$1/.lock-format" ] || [ -L "$1/.lock-format" ]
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

# Print the form of birth stamp $1 as fm_main_birth produces it: proc, a
# canonical /proc start tick bound to its kernel boot UUID; win, Windows start
# ticks; or lstart, a real UTC ps lstart date whose weekday matches. False
# for anything else.
fm_main_birth_form() {  # <stamp>
  local uuid='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
  local lstart='^(Sun|Mon|Tue|Wed|Thu|Fri|Sat) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) ([ 1-3][0-9]) ([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9] ([1-9][0-9]{3})$'
  local months=JanFebMarAprMayJunJulAugSepOctNovDec days=SunMonTueWedThuFriSat
  local wday mon day year len y offsets=(0 3 2 5 0 3 5 1 4 6 2 4)
  case "$1" in
    proc-starttime=*)
      [[ $1 =~ ^proc-starttime=(0|[1-9][0-9]{0,18})@$uuid$ ]] || return 1
      echo proc; return ;;
    win-ticks=*)
      [[ $1 =~ ^win-ticks=[1-9][0-9]{0,18}$ ]] || return 1
      echo win; return ;;
  esac
  [[ $1 =~ $lstart ]] || return 1
  wday=${days%%"${BASH_REMATCH[1]}"*} mon=${months%%"${BASH_REMATCH[2]}"*}
  wday=$((${#wday} / 3)) mon=$((${#mon} / 3 + 1))
  day=${BASH_REMATCH[3]# } year=${BASH_REMATCH[5]}
  case "$day" in 0*) return 1 ;; esac
  case $mon in
    2) len=28
      if (( year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) )); then len=29; fi ;;
    4|6|9|11) len=30 ;;
    *) len=31 ;;
  esac
  (( day >= 1 && day <= len )) || return 1
  y=$year
  (( mon >= 3 )) || y=$((y - 1))
  (( (y + y / 4 - y / 100 + y / 400 + offsets[mon - 1] + day) % 7 == wday )) || return 1
  echo lstart
}

# Print the form of process start time $1 as fm_process_start produces it:
# proc, an unbound /proc start tick; or lstart. False for anything else.
fm_process_start_form() {  # <start>
  case "$1" in
    proc-starttime=*)
      [[ $1 =~ ^proc-starttime=(0|[1-9][0-9]{0,18})$ ]] || return 1
      echo proc ;;
    win-ticks=*) return 1 ;;
    *) fm_main_birth_form "$1" ;;
  esac
}

fm_main_birth_valid() {  # <stamp>
  fm_main_birth_form "$1" >/dev/null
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
  fm_main_birth_valid "$FM_MAIN_BIRTH" && fm_main_birth_valid "$FM_MAIN_LINE_BIRTH" || return 1
  [ "$FM_MAIN_LINE" != "$FM_MAIN_LOOP" ] || [ "$FM_MAIN_BIRTH" = "$FM_MAIN_LINE_BIRTH" ] || return 1
  path=$(fm_main_record_path "$state" "$FM_MAIN_LOOP")
  [ -f "$path" ] && [ ! -L "$path" ] && [ ! -L "$state/.main-sessions" ] || return 1
  IFS= read -r reg < "$path" || return 1
  printf -v expected 'v1\t%s\t%s\t%s\t%s' "$home" "$FM_MAIN_LOOP" "$FM_MAIN_BIRTH" "$FM_MAIN_TOKEN"
  [ "$reg" = "$expected" ]
}

# True when observed birth $1 is positive evidence that a different process
# now holds a pid registered with birth $2: both are valid stamps of the same
# form and differ.
_fm_main_birth_differs() {  # <observed> <registered>
  local observed registered
  [ "$1" != "$2" ] || return 1
  observed=$(fm_main_birth_form "$1") && registered=$(fm_main_birth_form "$2") || return 1
  [ "$observed" = "$registered" ]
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

# A loop seen running under the registered loop that owns this home is a
# background loop. A registration an attempt left behind without becoming
# owner never classifies anything. The classification is kept beside the
# registrations as <pid>.background, bound to the home and that loop's birth,
# so it stays a non-owner after its ancestry or the publication changes. A
# later process reusing the pid has another birth and is not affected.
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
# stopped early leaves it unclassified, 1 otherwise. The owner's loop counts
# unless the listed process's birth positively differs; the parent such a walk
# stopped at counts too.
fm_main_background_seen() {  # <state> <pids>
  local state=$1 inner=${2%%$'\n'*} list='' owner observed
  [ -d "$state/.main-sessions" ] && [ -n "$inner" ] || return 1
  fm_main_background_marked "$state" "$inner" && return 0
  [ "$2" = "$inner" ] || list=${2#*$'\n'}
  if [ "$2" = "$FM_ANCESTRY_PIDS" ] && [ -n "$FM_ANCESTRY_UNREAD" ]; then
    list=${list:+$list$'\n'}$FM_ANCESTRY_UNREAD
  fi
  if [ -n "$list" ] && owner=$(fm_main_owner_read "$state" && printf '%s\t%s' "$FM_MAIN_LOOP" "$FM_MAIN_BIRTH") &&
    fm_harness_pid_listed "${owner%%$'\t'*}" "$list"; then
    observed=$(fm_main_birth "${owner%%$'\t'*}" 2>/dev/null) || observed=
    if ! _fm_main_birth_differs "$observed" "${owner#*$'\t'}"; then
      fm_main_mark_background "$state" "$inner" || return 2
      return 0
    fi
  fi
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
