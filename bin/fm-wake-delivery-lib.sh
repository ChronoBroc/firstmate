#!/usr/bin/env bash
# Main's delivery receipts for bin/fm-wake-drain.sh, which sources this file and
# owns STATE, PENDING_QUERY, MAIN_PRESENTER, MAIN_RECEIPTS and the section
# renderers it calls.
#
# Each task's state/.<task>.main-delivery holds the status file identity, main's
# unread floor, then one token per decision opening or record divergence that
# reached main's stdout. Every byte before the floor either reached main or
# holds nothing UNREAD STATUS would show, so a drain main does not read (branch
# or the away-mode daemon) may move the floor past routine lines only, and never
# writes tokens. Only a drain presenting to main records what it printed, and a
# session-start drain, whose output is captured, writes no receipt at all.

# Read one receipt into MAIN_DELIVERY_OFFSET and MAIN_DELIVERY_ROWS. A receipt
# for another file identity, or past the snapshot endpoint, reads as absent.
# Returns 1 when the receipt exists but cannot be read as one.
status_main_delivery() {  # <task> <endpoint> <identity>
  local path="$STATE/.$1.main-delivery" endpoint=$2 ident=$3 data
  MAIN_DELIVERY_OFFSET=0
  MAIN_DELIVERY_ROWS=''
  [ -e "$path" ] || [ -L "$path" ] || return 0
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  data=$(command cat "$path") || return 1
  [ "${data%%$'\n'*}" = "$ident" ] || return 0
  case "$data" in *$'\n'*) data=${data#*$'\n'} ;; *) return 1 ;; esac
  case "${data%%$'\n'*}" in ''|*[!0-9]*) return 1 ;; esac
  [ "${data%%$'\n'*}" -le "$endpoint" ] || return 0
  MAIN_DELIVERY_OFFSET=${data%%$'\n'*}
  case "$data" in *$'\n'*) MAIN_DELIVERY_ROWS=${data#*$'\n'} ;; esac
}

# An unreadable receipt proves nothing: the query reports it unknown, and a
# drain presents that task as if main had seen none of it, replacing it.
main_delivery_read() {  # <task> <endpoint> <identity>
  status_main_delivery "$@" && return 0
  MAIN_DELIVERY_OFFSET=0
  MAIN_DELIVERY_ROWS=''
  [ "$PENDING_QUERY" != true ]
}

main_unread_start() {  # <task> <endpoint> <identity>
  main_delivery_read "$@" || return 1
  printf '%s' "$MAIN_DELIVERY_OFFSET"
}

print_main_delivery_notice() {  # <snapshot>
  local snapshot=$1 task endpoint ident
  [ "$MAIN_PRESENTER" = true ] || return 0
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    status_main_delivery "$task" "$endpoint" "$ident" && continue
    printf 'MAIN DELIVERY RECEIPT UNREADABLE: %s - its unread status and decisions are presented again.\n' "$task" || return 1
  done <<EOF
$snapshot
EOF
}

# Print the byte position of the first line in [start, end) UNREAD STATUS would
# show, or end. Reads bounded chunks and stops at that line, so a pending
# answer costs one chunk however much routine progress follows it.
main_unread_floor() {  # <status-file> <start> <end>
  local f=$1 position=$2 end=$3 chunk line want=4096 length start found=0 LC_ALL=C
  if [ "$position" -lt "$end" ] && [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ]; then
    chunk="$(_fm_open_decisions_cursor_path "$f").floor.$$"
    while [ "$found" -eq 0 ] && [ "$position" -lt "$end" ]; do
      start=$position
      length=$((end - position))
      [ "$length" -le "$want" ] || length=$want
      _fm_status_read_span "$f" "$position" "$length" > "$chunk" 2>/dev/null \
        || { rm -f "$chunk"; return 1; }
      while IFS= read -r line; do
        if status_line_is_unread_surface "$line"; then found=1; break; fi
        position=$((position + ${#line} + 1))
      done < "$chunk"
      [ "$found" -eq 0 ] || break
      if [ "$((start + length))" -ge "$end" ]; then
        [ -z "$line" ] || ! status_line_is_unread_surface "$line" || break
        position=$end
      elif [ "$position" -eq "$start" ]; then
        want=$((want * 2))
      fi
    done
    rm -f "$chunk"
  fi
  [ "$position" -le "$end" ] || position=$end
  printf '%s' "$position"
}

# 0 when a task holds a line UNREAD STATUS would still show main, 1 when none
# does, 2 when a receipt or status span cannot be read.
main_unread_pending() {  # <snapshot>
  local task endpoint ident floor
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    main_delivery_read "$task" "$endpoint" "$ident" || return 2
    floor=$(main_unread_floor "$STATE/$task.status" "$MAIN_DELIVERY_OFFSET" "$endpoint") || return 2
    [ "$floor" -ge "$endpoint" ] || return 0
  done <<EOF
$snapshot
EOF
  return 1
}

delivery_record() {
  delivered="${delivered:+$delivered$'\n'}$1"
}

# Stable partition within each section. A cap can defer a row to the
# following presentation. Previously shown rows retain their receipts.
unseen_first() {
  awk -F '\t' -v section="$1" '
    NR == FNR {seen[$0]=1; next}
    section == "decision" && $3 == "@resolved" {next}
    {
      token = section == "decision" ? $1 " decision " $2 " " $4 : $4 " divergence " $5 " " $1 " " $3 " " $2
      if (token in seen) old[++n]="true" FS token FS $0
      else print "false" FS token FS $0
    }
    END {for (i=1; i<=n; ++i) print old[i]}
  ' /dev/fd/3 - 3<<< "$previous"
}

prepare_decision_sections() {
  local snapshot=$1 history resolved diverged='' bound task endpoint ident previous='' ordered token
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    main_delivery_read "$task" "$endpoint" "$ident" || return 1
    previous="$previous"$'\n'"$MAIN_DELIVERY_ROWS"
  done <<EOF
$snapshot
EOF
  history=$(scan_decision_history_snapshot "$STATE" "$snapshot") || return 1
  [ -n "$history" ] || return 0
  ordered=$(unseen_first decision <<< "$history") || return 1
  print_open_decisions_section "$ordered" || return 1
  # shellcheck disable=SC2154 # unseen belongs to the calling presentation
  if [ "$PENDING_QUERY" = true ] && [ "$unseen" = true ]; then return 0; fi
  resolved=$(decision_history_resolutions <<< "$history") || return 1
  [ -n "$resolved" ] || return 0
  bound=${FM_DIVERGENCE_TIMEOUT:-20}
  case "$bound" in ''|*[!0-9]*|0) bound=20 ;; esac
  if ! diverged=$(fm_run_timed "$bound" "$SCRIPT_DIR/fm-captain-hold.sh" diverged --resolved-snapshot 2>/dev/null <<< "$resolved"); then
    [ "$PENDING_QUERY" != true ] || return 1
    while IFS= read -r token; do
      case "$token" in *' divergence '*) delivery_record "$token" ;; esac
    done <<< "$previous"
    return 0
  fi
  ordered=$(unseen_first divergence <<< "$diverged") || return 1
  print_record_divergence_section "$ordered"
}

# After the prepared sections reached stdout. A presentation to main records
# its tokens and the endpoint; any other drain only moves the floor past
# routine lines, keeping main's tokens.
commit_main_delivery() {  # <snapshot>
  local snapshot=$1 task endpoint ident tmp floor rows
  [ "$MAIN_RECEIPTS" = true ] || return 0
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    if [ "$MAIN_PRESENTER" = true ]; then
      floor=$endpoint
      rows=$(printf '%s\n' "$delivered" | awk -v task="$task" '$1 "" == task ""') || return 1
    else
      main_delivery_read "$task" "$endpoint" "$ident" || return 1
      floor=$(main_unread_floor "$STATE/$task.status" "$MAIN_DELIVERY_OFFSET" "$endpoint") || return 1
      [ "$floor" != "$MAIN_DELIVERY_OFFSET" ] || continue
      rows=$MAIN_DELIVERY_ROWS
    fi
    tmp=$(mktemp "$STATE/.main-delivery.XXXXXX") || return 1
    if ! { printf '%s\n%s\n' "$ident" "$floor" && { [ -z "$rows" ] || printf '%s\n' "$rows"; }; } > "$tmp" \
      || ! mv -f "$tmp" "$STATE/.$task.main-delivery"; then
      rm -f "$tmp"
      return 1
    fi
  done <<EOF
$snapshot
EOF
}
