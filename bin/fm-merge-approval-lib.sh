#!/usr/bin/env bash
# The captain's recorded approval, asked of crew before a forge merge.
#
#   fm_merge_approval_require <url> <repository> <head> <task-id> <kind> <shown> <projects-dir>
#       0 when the merge may proceed, 1 with the reason on stderr otherwise.
#       <repository> is <host>/<path> of the pull request, <head> the final
#       verified commit, <kind> new, repair or ask-first, and <shown> the
#       previously approved commit giving the same result, or empty.
#
# Runs crew approval check once with a fixed 30-second limit. Crew missing from
# PATH, or crew's own unknown-command answer to approval, leaves the merge as it
# was before approvals existed. Every other nonzero answer refuses, including an
# unsupported URL and reaching the limit. Crew currently accepts github.com URLs
# only. A missing approval (exit 3) is given by the captain on the questions
# page for that version; nothing here replaces it.
#
# The approval choice belongs to the project, so the pull request's repository
# alone names it, never the clone a task record points at. The project is the
# entry of <projects-dir> whose clone has a remote for that repository:
#   - an entry counts only when it is the top of its own clone, or a symlink to
#     one; a plain folder does not inherit the repository around it;
#   - an entry that looks like a clone but cannot be read refuses and is named,
#     because it may be the project: a .git git does not accept, a folder that
#     cannot be searched, a dangling symlink, or a failing remote lookup;
#   - entries whose origin is the repository win over entries that only have it
#     as another remote;
#   - more than one left refuses;
#   - no entry, once every entry could be read, leaves one exception: when the
#     firstmate checkout this library runs from has a remote for the repository,
#     the project is "firstmate". That fixed name is never taken from a
#     directory, and neither FM_ROOT_OVERRIDE nor a task record moves the
#     checkout. Anything else refuses.
#
# Sourced by bin/fm-pr-merge.sh. No side effects on source beyond its sourced
# libraries.

_FM_MERGE_APPROVAL_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-timeout-lib.sh
. "$_FM_MERGE_APPROVAL_LIB_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-role-lib.sh
. "$_FM_MERGE_APPROVAL_LIB_DIR/fm-role-lib.sh"

# Print the remote of the clone at <dir> that is <repository>, origin first, or
# nothing when none is. Fails when <dir> is not the top of a readable clone.
fm_merge_approval_matching_remote() {  # <dir> <normalized-repository>
  local dir=$1 repository=$2 top remotes remote urls url match=
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ "$top" -ef "$dir" ] || return 1
  remotes=$(git -C "$dir" remote 2>/dev/null) || return 1
  while IFS= read -r remote; do
    [ -n "$remote" ] || continue
    urls=$(git -C "$dir" remote get-url --all "$remote" 2>/dev/null) || return 1
    while IFS= read -r url; do
      [ "$(fm_role_remote_identity "$url" "$dir" nolocal)" = "$repository" ] || continue
      [ "$match" = origin ] || match=$remote
    done <<< "$urls"
  done <<< "$remotes"
  printf '%s\n' "$match"
}

FM_MERGE_APPROVAL_PROJECT=
FM_MERGE_APPROVAL_ERROR=
fm_merge_approval_resolve_project() {  # <repository> <projects-dir>
  local repository projects=$2 checkout entry match names
  local matches=() others=()
  FM_MERGE_APPROVAL_PROJECT=
  FM_MERGE_APPROVAL_ERROR=
  repository=$(fm_role_scope_norm "$1")
  # An unlistable directory would read as an empty one.
  if [ -e "$projects" ] || [ -L "$projects" ]; then
    if [ ! -d "$projects" ] || [ ! -r "$projects" ] || [ ! -x "$projects" ]; then
      FM_MERGE_APPROVAL_ERROR="$projects could not be read"
      return 1
    fi
  fi
  for entry in "$projects"/*; do
    if [ ! -e "$entry" ]; then
      [ -L "$entry" ] || continue
    elif [ ! -d "$entry" ] || { [ -x "$entry" ] && [ ! -e "$entry/.git" ] && [ ! -L "$entry/.git" ]; }; then
      continue
    fi
    FM_MERGE_APPROVAL_ERROR="$entry looks like a clone but could not be read, and it may be the project"
    match=$(fm_merge_approval_matching_remote "$entry" "$repository") || return 1
    FM_MERGE_APPROVAL_ERROR=
    case "$match" in
      '') ;;
      origin) matches+=("${entry##*/}") ;;
      *) others+=("${entry##*/}") ;;
    esac
  done
  if [ "${#matches[@]}" -eq 0 ] && [ "${#others[@]}" -gt 0 ]; then
    matches=("${others[@]}")
  fi
  if [ "${#matches[@]}" -eq 0 ]; then
    checkout=${_FM_MERGE_APPROVAL_LIB_DIR%/*}
    if match=$(fm_merge_approval_matching_remote "$checkout" "$repository") && [ -n "$match" ]; then
      FM_MERGE_APPROVAL_PROJECT=firstmate
      return 0
    fi
    FM_MERGE_APPROVAL_ERROR="no project in $projects, nor the firstmate checkout $checkout, has a remote for $repository"
    return 1
  fi
  if [ "${#matches[@]}" -gt 1 ]; then
    names=$(printf '%s, ' "${matches[@]}")
    FM_MERGE_APPROVAL_ERROR="more than one project in $projects is a clone of $repository: ${names%, }"
    return 1
  fi
  if ! [[ "${matches[0]}" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,63}$ ]]; then
    FM_MERGE_APPROVAL_ERROR="crew accepts no project named ${matches[0]}"
    return 1
  fi
  FM_MERGE_APPROVAL_PROJECT=${matches[0]}
}

fm_merge_approval_require() {  # <url> <repository> <head> <task-id> <kind> <shown> <projects-dir>
  local url=$1 repository=$2 head=$3 id=$4 kind=$5 shown=$6 projects=$7
  local crew_bin output rc=0
  local args=(approval)
  crew_bin=$(type -P crew) || return 0
  if fm_merge_approval_resolve_project "$repository" "$projects"; then
    args+=(check "$url" --version "$head" --project "$FM_MERGE_APPROVAL_PROJECT" --task "$id" --kind "$kind")
    if [ -n "$shown" ]; then args+=(--shown "$shown"); fi
  fi
  output=$(fm_run_timed 30 "$crew_bin" "${args[@]}" 2>&1) || rc=$?
  if [ "$rc" -eq 2 ]; then
    case "$output" in
      'error: unknown command: approval'|$'error: unknown command: approval\nhelp: crew help') return 0 ;;
    esac
  fi
  if [ -n "$output" ]; then printf '%s\n' "$output" >&2; fi
  if [ -z "$FM_MERGE_APPROVAL_PROJECT" ]; then
    echo "error: cannot determine the crew project for $url: $FM_MERGE_APPROVAL_ERROR" >&2
    return 1
  fi
  [ "$rc" -ne 0 ] || return 0
  echo "error: crew approval check refused $url at $head (exit $rc)" >&2
  if [ "$rc" -eq 3 ]; then
    echo "error: the captain's yes has to be given on the questions page for this version" >&2
  fi
  return 1
}
