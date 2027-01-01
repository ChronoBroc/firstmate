#!/usr/bin/env bash
# Tests for bin/fm-merge-approval-lib.sh through bin/fm-pr-merge.sh: crew is
# asked once about the final head of the project the pull request belongs to,
# right before the forge merge, and only its exit 0 lets the merge through.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

TMP_ROOT=$(fm_test_tmproot fm-merge-approval-tests)
BASE_PATH=$PATH
HEAD_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OTHER_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
GITHUB_URL=https://github.com/example/repo/pull/63
GITHUB_REMOTE=https://github.com/example/repo.git
GITLAB_URL=https://gitlab.example/group/sub/repo/-/merge_requests/7
GITLAB_REMOTE=https://gitlab.example/group/sub/repo.git
FORGEJO_URL=https://forgejo.example/fixture/repo/pulls/9
FORGEJO_REMOTE=https://forgejo.example/fixture/repo.git

# A home with one ship task and green forges. Every forge mock logs its calls to
# forge.log and reports the pull request merged once its merge call succeeded.
make_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/fakebin" "$dir/state" "$dir/home/data" "$dir/home/config" "$dir/home/projects" "$dir/user-home"
  fm_git_init_commit "$dir/wt"
  git -C "$dir/wt" update-ref refs/remotes/origin/main HEAD
  fm_test_tasks_toml "$dir/home/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' \
    '- [ ] ext-176 - Merge the outside pull request (repo: repo) (kind: ship)' '' '## Done' \
    > "$dir/home/data/backlog.md"
  write_task "$dir" "$dir/home/projects/payments"
  echo "$HEAD_SHA" > "$dir/head"
  echo CLEAN > "$dir/merge-state"
  : > "$dir/forge.log"
  : > "$dir/approval.log"
  cat > "$dir/fakebin/gh" <<'MOCK'
#!/usr/bin/env bash
dir=${0%/fakebin/gh}
echo "gh $*" >> "$dir/forge.log"
case "${1:-} ${2:-}" in
  'pr view')
    case " $* " in
      *statusCheckRollup*|*isDraft*)
        jq -n --arg head "$(cat "$dir/head")" --arg merge "$(cat "$dir/merge-state")" '
          {state: "OPEN", isDraft: false, mergeable: "MERGEABLE", mergeStateStatus: $merge,
           headRefOid: $head, baseRefName: "main", headRefName: "outside",
           headRepository: {name: "repo"}, headRepositoryOwner: {login: "outsider"},
           statusCheckRollup: [{__typename: "CheckRun", name: "ci", status: "COMPLETED", conclusion: "SUCCESS"}]}' ;;
      *) cat "$dir/head" ;;
    esac ;;
  'pr merge')
    for arg in "$@"; do
      case "$arg" in --approval-override*) echo "unknown flag: $arg" >&2; exit 1 ;; esac
    done
    [ ! -e "$dir/queue-required" ] || { echo 'merge queue required' >&2; exit 1; }
    : > "$dir/merged" ;;
  'api graphql')
    if [ -e "$dir/merged" ]; then
      printf '%s\n' state=MERGED merged=true queued=false base=main
    else
      printf '%s\n' state=OPEN merged=false queued=false base=main
    fi ;;
  api\ *)
    case " $* " in
      */update-branch\ *) echo "$(cat "$dir/updated-head")" > "$dir/head"; echo CLEAN > "$dir/merge-state" ;;
      *merge_queue*) [ ! -e "$dir/queue-required" ] || echo merge_method=MERGE ;;
      */rules/branches/*) echo '[]' ;;
      */branches/*) echo '{"name":"main","protected":false,"protection":{"enabled":false,"required_status_checks":{"enforcement_level":"off","contexts":[],"checks":[]}}}' ;;
    esac ;;
esac
MOCK
  cat > "$dir/fakebin/glab" <<'MOCK'
#!/usr/bin/env bash
dir=${0%/fakebin/glab}
echo "glab $*" >> "$dir/forge.log"
case "${1:-} ${2:-}" in
  'mr view')
    state=opened
    [ ! -e "$dir/merged" ] || state=merged
    jq -n --arg state "$state" --arg head "$(cat "$dir/head")" '
      {iid: 7, state: $state, detailed_merge_status: "mergeable", has_conflicts: false,
       blocking_discussions_resolved: true, sha: $head, head_pipeline: {sha: $head, status: "success"},
       merge_when_pipeline_succeeds: false, merge_after: null}' ;;
  'mr merge') : > "$dir/merged" ;;
esac
MOCK
  cat > "$dir/fakebin/tea" <<'MOCK'
#!/usr/bin/env bash
dir=${0%/fakebin/tea}
echo "tea $*" >> "$dir/forge.log"
case " $* " in
  ' login list '*) echo '[{"name":"fixture","url":"https://forgejo.example","ssh_host":"","user":"","default":"false"}]' ;;
  *'/status?'*page=[2-9]*) echo '{"state":"","total_count":0,"statuses":[]}' ;;
  */status*) echo '{"state":"success","total_count":1,"statuses":[{"context":"ci","status":"success"}]}' ;;
  */merge\ *) : > "$dir/merged"; echo '{}' ;;
  *'/pulls/'*)
    merged=false
    [ ! -e "$dir/merged" ] || merged=true
    jq -n --argjson merged "$merged" --arg head "$(cat "$dir/head")" '
      {state: (if $merged then "closed" else "open" end), mergeable: ($merged | not), merged: $merged,
       draft: false, head: {sha: $head}}' ;;
  *) echo '{"default_merge_style":"merge"}' ;;
esac
MOCK
  cat > "$dir/fakebin/crew" <<'MOCK'
#!/usr/bin/env bash
dir=${0%/fakebin/crew}
echo "$*" >> "$dir/approval.log"
verdict=$(cat "$dir/verdict")
case "$verdict" in
  old) printf '%s\n' 'error: unknown command: approval' 'help: crew help' >&2; exit 2 ;;
  ambiguous) echo 'error: unknown command: approval check' >&2; exit 2 ;;
  signal) kill -TERM "$$" ;;
  timeout) exit 143 ;;
  *) echo "crew verdict $verdict" >&2; exit "$verdict" ;;
esac
MOCK
  chmod +x "$dir"/fakebin/*
  echo 0 > "$dir/verdict"
  printf '%s\n' "$dir"
}

write_task() {  # <case-dir> <recorded-project>
  fm_write_meta "$1/state/task-x1.meta" "window=fm-task-x1" "worktree=$1/wt" \
    "project=$2" "kind=ship" "mode=no-mistakes"
}

add_clone() {  # <dir> <origin>
  fm_git_init_commit "$1"
  git -C "$1" remote add origin "$2"
}

in_case() {  # <case-dir> <script> [args...]; runs the case's own checkout when it has one
  local dir=$1 script=$2 code_root=$ROOT
  [ ! -d "$dir/checkout" ] || code_root=$dir/checkout
  shift 2
  FM_ROOT_OVERRIDE="${NAMED_ROOT:-$code_root}" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" \
    HOME="$dir/user-home" PATH="$dir/fakebin:$PATH" "$code_root/bin/$script" "$@"
}

# The whole search path by symlink, except crew.
path_without_crew() {  # <dir>
  local bindir entry
  mkdir -p "$1"
  while IFS= read -r bindir; do
    for entry in "$bindir"/*; do
      [ -e "$entry" ] && [ "${entry##*/}" != crew ] && [ ! -e "$1/${entry##*/}" ] || continue
      ln -s "$entry" "$1/${entry##*/}" 2>/dev/null
    done
  done <<< "$(printf '%s\n' "$BASE_PATH" | tr ':' '\n')"
  ! PATH="$1" command -v crew >/dev/null 2>&1 || fail "the crew-free search path still resolved crew"
}

# A GNU timeout stand-in whose bound fires only for crew, recording the limit.
add_expiring_timeout() {  # <case-dir>
  cat > "$1/fakebin/timeout" <<'MOCK'
#!/usr/bin/env bash
bound=$3
shift 3
case " $* " in
  */fakebin/crew\ *) ;;
  *) exec "$@" ;;
esac
echo "$bound" > "${0%/fakebin/timeout}/crew-bound"
"$@"
exit 124
MOCK
  chmod +x "$1/fakebin/timeout"
}

assert_outcome() {  # <case-dir> <expected-rc> <rc> <label>
  expect_code "$2" "$3" "$4: $(cat "$1/output")"
  if [ "$2" = 0 ]; then
    [ -e "$1/merged" ] || fail "$4: nothing was merged"
  else
    [ ! -e "$1/merged" ] || fail "$4: a refused merge reached the forge"
  fi
}

assert_asked() {  # <case-dir> <label> <arguments>
  [ "$(cat "$1/approval.log")" = "approval check $3" ] \
    || fail "$2: wrong or repeated check: $(cat "$1/approval.log")"
}

test_only_exit_zero_merges() {
  local dir scenario url remote verdict expected rc args extra search_path
  for scenario in 0 3 1 2 127 signal timeout ambiguous gitlab forgejo attended repair no-recorded-project old absent; do
    dir=$(make_case "verdict-$scenario")
    url=$GITHUB_URL
    remote=$GITHUB_REMOTE
    verdict=3
    expected=1
    args=()
    extra='--kind new'
    search_path=$BASE_PATH
    case "$scenario" in
      gitlab) url=$GITLAB_URL; remote=$GITLAB_REMOTE ;;
      forgejo) url=$FORGEJO_URL; remote=$FORGEJO_REMOTE ;;
      attended) args=(--attended-override -- --auto --squash) ;;
      repair) args=(--kind repair --shown "$OTHER_SHA"); extra="--kind repair --shown $OTHER_SHA" ;;
      no-recorded-project)
        grep -v '^project=' "$dir/state/task-x1.meta" > "$dir/meta"
        mv "$dir/meta" "$dir/state/task-x1.meta"
        verdict=0; expected=0 ;;
      timeout) verdict=timeout; add_expiring_timeout "$dir" ;;
      absent) rm "$dir/fakebin/crew"; path_without_crew "$dir/no-crew"; search_path=$dir/no-crew; expected=0 ;;
      0|old) verdict=$scenario; expected=0 ;;
      *) verdict=$scenario ;;
    esac
    case "$scenario" in old|absent) ;; *) add_clone "$dir/home/projects/payments" "$remote" ;; esac
    echo "$verdict" > "$dir/verdict"
    rc=0
    PATH="$search_path" FM_PR_APPROVAL_TIMEOUT=--help in_case "$dir" fm-pr-merge.sh task-x1 "$url" \
      "${args[@]+"${args[@]}"}" > "$dir/output" 2>&1 || rc=$?
    assert_outcome "$dir" "$expected" "$rc" "verdict-$scenario"
    case "$scenario" in old|absent) continue ;; esac
    assert_asked "$dir" "verdict-$scenario" "$url --version $HEAD_SHA --project payments --task task-x1 $extra"
    case "$verdict" in
      timeout)
        [ "$(cat "$dir/crew-bound")" = 30 ] || fail "the limit was not the fixed 30 seconds: $(cat "$dir/crew-bound")"
        assert_grep '(exit 124)' "$dir/output" 'timeout not reported' ;;
      [0-9]*) assert_grep "crew verdict $verdict" "$dir/output" 'crew diagnostic lost' ;;
    esac
    [ "$verdict" != 3 ] || assert_grep "captain's yes has to be given on the questions page for this version" \
      "$dir/output" 'missing yes not explained'
  done
  pass "crew approval binds each forge merge and no option waives a missing yes"
}

test_repository_names_the_project() {
  local dir projects payments scenario expected rc
  for scenario in second-clone renamed-second-clone nested worktree symlink symlink-target upstream \
    origin-over-upstream two-origins two-upstreams aliases no-match wrong-host plain-folder bad-name old-no-match; do
    dir=$(make_case "project-$scenario")
    projects=$dir/home/projects
    payments=$projects/payments
    expected=0
    case "$scenario" in
      symlink*) add_clone "$dir/elsewhere/checkout" "$GITHUB_REMOTE"; ln -s "$dir/elsewhere/checkout" "$payments" ;;
      plain-folder) add_clone "$dir/home" "$GITHUB_REMOTE"; mkdir "$payments" ;;
      bad-name) add_clone "$projects/pay ments" "$GITHUB_REMOTE" ;;
      *) add_clone "$payments" "$GITHUB_REMOTE" ;;
    esac
    case "$scenario" in
      second-clone) add_clone "$dir/scratch/payments" "$GITHUB_REMOTE"; write_task "$dir" "$dir/scratch/payments" ;;
      renamed-second-clone) add_clone "$dir/scratch/review" "$GITHUB_REMOTE"; write_task "$dir" "$dir/scratch/review" ;;
      nested) mkdir "$payments/src"; write_task "$dir" "$payments/src" ;;
      worktree) git -C "$payments" worktree add -q --detach "$dir/slot"; write_task "$dir" "$dir/slot" ;;
      symlink-target) write_task "$dir" "$dir/elsewhere/checkout" ;;
      upstream)
        git -C "$payments" remote set-url origin git@github.com:contributor/repo.git
        git -C "$payments" remote add upstream git@github.com:Example/Repo.git ;;
      origin-over-upstream)
        add_clone "$projects/fork" https://github.com/contributor/repo.git
        git -C "$projects/fork" remote add upstream "$GITHUB_REMOTE" ;;
      two-origins) add_clone "$projects/billing" "$GITHUB_REMOTE"; expected=1 ;;
      two-upstreams)
        add_clone "$projects/billing" https://github.com/other/repo.git
        git -C "$projects/billing" remote add upstream "$GITHUB_REMOTE"
        git -C "$payments" remote rename origin upstream
        expected=1 ;;
      aliases) ln -s "$payments" "$projects/billing"; expected=1 ;;
      no-match) git -C "$payments" remote set-url origin https://github.com/example/unrelated.git; expected=1 ;;
      wrong-host) git -C "$payments" remote set-url origin https://git.example/example/repo.git; expected=1 ;;
      plain-folder|bad-name) expected=1 ;;
      old-no-match) git -C "$payments" remote set-url origin https://github.com/example/unrelated.git; echo old > "$dir/verdict" ;;
    esac
    rc=0
    in_case "$dir" fm-pr-merge.sh task-x1 "$GITHUB_URL" > "$dir/output" 2>&1 || rc=$?
    assert_outcome "$dir" "$expected" "$rc" "project-$scenario"
    [ "$expected" = 0 ] || assert_no_grep 'approval check' "$dir/approval.log" "project-$scenario: crew was asked about a guessed project"
    case "$scenario" in
      two-origins|two-upstreams|aliases) assert_grep 'billing, payments' "$dir/output" "project-$scenario: the candidates were not named" ;;
      no-match|wrong-host|plain-folder)
        assert_grep 'has a remote for github.com/example/repo' "$dir/output" "project-$scenario: the missing project was not explained" ;;
      bad-name) assert_grep 'no project named pay ments' "$dir/output" 'unusable name not explained' ;;
      old-no-match) assert_no_grep 'error:' "$dir/output" 'a crew without approval changed the merge' ;;
      *) assert_asked "$dir" "project-$scenario" "$GITHUB_URL --version $HEAD_SHA --project payments --task task-x1 --kind new" ;;
    esac
  done
  pass "the pull request's repository names the one registered project crew is asked about"
}

# payments is the pull request's project and fork only has it as upstream, so
# passing over an unreadable payments would ask crew about fork.
test_unreadable_clone_refuses_by_name() {
  local dir payments scenario expected rc
  for scenario in config head remote-list remote-url dangling old-config plain-folder no-remotes; do
    dir=$(make_case "unreadable-$scenario")
    payments=$dir/home/projects/payments
    add_clone "$dir/home" https://github.com/example/home.git
    add_clone "$payments" "$GITHUB_REMOTE"
    add_clone "$dir/home/projects/fork" https://github.com/contributor/repo.git
    git -C "$dir/home/projects/fork" remote add upstream "$GITHUB_REMOTE"
    expected=1
    case "$scenario" in
      config|old-config) echo '[broken' > "$payments/.git/config" ;;
      head) rm "$payments/.git/HEAD" ;;
      remote-list|remote-url)
        cat > "$dir/fakebin/git" <<MOCK
#!/usr/bin/env bash
case "$scenario \$*" in
  'remote-list -C $payments remote'|'remote-url -C $payments remote get-url '*) exit 128 ;;
esac
exec "$(type -P git)" "\$@"
MOCK
        chmod +x "$dir/fakebin/git" ;;
      dangling) rm -rf "$payments"; ln -s "$dir/unmounted/payments" "$payments" ;;
      plain-folder) mkdir "$dir/home/projects/notes"; expected=0 ;;
      no-remotes) fm_git_init_commit "$dir/home/projects/notes"; expected=0 ;;
    esac
    if [ "$scenario" = old-config ]; then echo old > "$dir/verdict"; expected=0; fi
    rc=0
    in_case "$dir" fm-pr-merge.sh task-x1 "$GITHUB_URL" > "$dir/output" 2>&1 || rc=$?
    assert_outcome "$dir" "$expected" "$rc" "unreadable-$scenario"
    case "$scenario" in
      old-config) assert_no_grep 'error:' "$dir/output" 'a crew without approval changed the merge' ;;
      plain-folder|no-remotes)
        assert_asked "$dir" "unreadable-$scenario" "$GITHUB_URL --version $HEAD_SHA --project payments --task task-x1 --kind new" ;;
      *)
        assert_grep "$payments looks like a clone but could not be read" "$dir/output" "unreadable-$scenario: the entry was not named"
        assert_no_grep 'approval check' "$dir/approval.log" "unreadable-$scenario: crew was asked about another project" ;;
    esac
  done
  pass "a registered clone that cannot be read refuses by name instead of yielding to another project"
}

# A home can work on firstmate itself without a clone of it in projects/. The
# checkout's directory name differs from the fixed project name on purpose.
test_own_checkout_is_the_firstmate_project() {
  local dir projects scenario project named_root expected reason rc
  for scenario in empty absent upstream unrelated-entry missing-yes unrelated-checkout nested-checkout \
    root-override entry-wins damaged-entry unlistable; do
    # Root can list any directory.
    if [ "$scenario" = unlistable ] && [ "$(id -u)" = 0 ]; then continue; fi
    dir=$(make_case "own-$scenario")
    projects=$dir/home/projects
    add_clone "$dir/checkout" "$GITHUB_REMOTE"
    cp -R "$ROOT/bin" "$dir/checkout/bin"
    project=firstmate
    named_root=
    expected=0
    reason=
    case "$scenario" in
      absent) rmdir "$projects" ;;
      upstream)
        git -C "$dir/checkout" remote set-url origin https://github.com/contributor/repo.git
        git -C "$dir/checkout" remote add upstream "$GITHUB_REMOTE" ;;
      unrelated-entry) add_clone "$projects/billing" https://github.com/example/unrelated.git ;;
      missing-yes) echo 3 > "$dir/verdict"; expected=1; reason='questions page' ;;
      unrelated-checkout|root-override)
        git -C "$dir/checkout" remote set-url origin https://github.com/example/unrelated.git
        project=; expected=1; reason='has a remote for github.com/example/repo' ;;
      nested-checkout)
        rm -rf "$dir/checkout/.git"
        add_clone "$dir" "$GITHUB_REMOTE"
        project=; expected=1; reason='has a remote for github.com/example/repo' ;;
      entry-wins)
        add_clone "$projects/payments" https://github.com/contributor/repo.git
        git -C "$projects/payments" remote add upstream "$GITHUB_REMOTE"
        project=payments ;;
      damaged-entry)
        add_clone "$projects/payments" "$GITHUB_REMOTE"
        echo '[broken' > "$projects/payments/.git/config"
        project=; expected=1; reason="$projects/payments looks like a clone but could not be read" ;;
      unlistable) chmod 311 "$projects"; project=; expected=1; reason="$projects could not be read" ;;
    esac
    if [ "$scenario" = root-override ]; then
      named_root=$dir/named-root
      add_clone "$named_root" "$GITHUB_REMOTE"
      cp -R "$ROOT/bin" "$named_root/bin"
    fi
    rc=0
    NAMED_ROOT=$named_root in_case "$dir" fm-pr-merge.sh task-x1 "$GITHUB_URL" > "$dir/output" 2>&1 || rc=$?
    [ "$scenario" != unlistable ] || chmod 755 "$projects"
    assert_outcome "$dir" "$expected" "$rc" "own-$scenario"
    [ -z "$reason" ] || assert_grep "$reason" "$dir/output" "own-$scenario: the refusal was not explained"
    if [ -n "$project" ]; then
      assert_asked "$dir" "own-$scenario" "$GITHUB_URL --version $HEAD_SHA --project $project --task task-x1 --kind new"
    else
      assert_no_grep 'approval check' "$dir/approval.log" "own-$scenario: crew was asked about a guessed project"
    fi
  done
  pass "firstmate's own checkout is the project firstmate only when projects/ holds no match"
}

test_adopted_pull_request_uses_the_registered_project() {
  local dir scenario project expected rc
  for scenario in nested second-clone no-match; do
    dir=$(make_case "adopted-$scenario")
    add_clone "$dir/home/projects/payments" "$GITHUB_REMOTE"
    mkdir "$dir/home/projects/payments/src"
    project=$dir/home/projects/payments/src
    expected=0
    case "$scenario" in
      second-clone) project=$dir/scratch/review; add_clone "$project" "$GITHUB_REMOTE" ;;
      no-match) git -C "$dir/home/projects/payments" remote set-url origin https://github.com/example/unrelated.git; expected=1 ;;
    esac
    rm "$dir/state/task-x1.meta"
    in_case "$dir" fm-pr-check.sh adopt ext-176 "$GITHUB_URL" --project "$project" \
      > "$dir/output" 2>&1 || fail "adopted-$scenario: adoption failed: $(cat "$dir/output")"
    rc=0
    in_case "$dir" fm-pr-merge.sh ext-176 "$GITHUB_URL" > "$dir/output" 2>&1 || rc=$?
    assert_outcome "$dir" "$expected" "$rc" "adopted-$scenario"
    [ "$expected" = 1 ] || assert_asked "$dir" "adopted-$scenario" \
      "$GITHUB_URL --version $HEAD_SHA --project payments --task ext-176 --kind new"
  done
  pass "an adopted pull request is checked as the registered project, whichever clone adopted it"
}

test_updated_head_is_checked_once() {
  local dir
  dir=$(make_case updated-head)
  add_clone "$dir/home/projects/payments" "$GITHUB_REMOTE"
  echo BEHIND > "$dir/merge-state"
  echo "$OTHER_SHA" > "$dir/updated-head"
  in_case "$dir" fm-pr-merge.sh task-x1 "$GITHUB_URL" --update-branch --kind ask-first -- --merge \
    > "$dir/output" 2>&1 || fail "updated-head: the merge failed: $(cat "$dir/output")"
  assert_asked "$dir" updated-head "$GITHUB_URL --version $OTHER_SHA --project payments --task task-x1 --kind ask-first"
  assert_grep "gh pr merge 63 --repo example/repo --match-head-commit $OTHER_SHA --merge" "$dir/forge.log" \
    'the merge was not bound to the approved head'
  pass "crew approval is asked once, about the head a branch update produced"
}

test_removed_approval_override_is_unknown() {
  local dir url forge verdict rc
  for forge in github forgejo; do
    for verdict in 0 3; do
      dir=$(make_case "removed-override-$forge-$verdict")
      add_clone "$dir/home/projects/payments" "$GITHUB_REMOTE"
      url=$GITHUB_URL
      [ "$forge" = github ] || url=$FORGEJO_URL
      echo "$verdict" > "$dir/verdict"
      rc=0
      in_case "$dir" fm-pr-merge.sh task-x1 "$url" --approval-override 'Merge this one now' > "$dir/output" 2>&1 || rc=$?
      assert_outcome "$dir" 1 "$rc" "removed-override-$forge-$verdict"
      case "$forge-$verdict" in
        github-0) assert_grep 'unknown flag: --approval-override' "$dir/output" 'removed option not named as unknown' ;;
        github-3) assert_grep 'questions page' "$dir/output" 'removed option hid the missing yes' ;;
        forgejo-*) assert_grep 'extra merge arguments are not yet supported' "$dir/output" 'removed option not refused' ;;
      esac
    done
  done
  pass "the removed approval override is an unknown option and merges nothing"
}

test_queue_retry_keeps_approval_arguments() {
  local dir rc=0
  dir=$(make_case queue-retry)
  add_clone "$dir/home/projects/payments" "$GITHUB_REMOTE"
  : > "$dir/queue-required"
  in_case "$dir" fm-pr-merge.sh task-x1 "$GITHUB_URL" --kind ask-first --shown "$OTHER_SHA" > "$dir/output" 2>&1 || rc=$?
  assert_outcome "$dir" 1 "$rc" queue-retry
  assert_grep "task-x1 $GITHUB_URL --kind ask-first --shown $OTHER_SHA --attended-override -- --auto --merge" \
    "$dir/output" "the retry command lost the approval arguments"
  pass "fm-pr-merge keeps the approval arguments in its merge queue retry"
}

test_only_exit_zero_merges
test_repository_names_the_project
test_unreadable_clone_refuses_by_name
test_own_checkout_is_the_firstmate_project
test_adopted_pull_request_uses_the_registered_project
test_updated_head_is_checked_once
test_removed_approval_override_is_unknown
test_queue_retry_keeps_approval_arguments
