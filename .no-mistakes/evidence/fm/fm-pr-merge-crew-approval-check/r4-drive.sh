#!/usr/bin/env bash
# Real bin/fm-pr-merge.sh + real crew CLI in a throwaway CREW_HOME; forge CLIs are stand-ins.
set -u
. "$PWD/tests/lib.sh"; fm_git_identity fmtest fmtest@example.invalid
ROOT=$PWD; TMP_ROOT=$ROOT/.lab/run
EV=~/.no-mistakes/evidence/01MB7PM4Z4AB0AFS853Z3J7Q84
A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
HEAD_SHA=$A; U=https://github.com/example/repo/pull/63; G=https://github.com/example/repo.git
GL=https://gitlab.example/group/sub/repo/-/merge_requests/7
. .lab/helpers.sh
unset TMUX TMUX_PANE CREW_NAME CREW_SESSION
say(){ printf '%s\n' "$*" | sed "s|$D|<case>|g" | tee -a "$LOG"; }
new(){ N=$1; rm -rf "$TMP_ROOT/$N"; D=$(make_case "$N"); LOG=$EV/r4-$N.log; : >"$LOG"; SRC=${2:-crew-src}
 mkdir -p "$D/crewhome/mates" "$D/tmux"; rm "$D/fakebin/crew"
 cat >"$D/fakebin/crew" <<X
#!/usr/bin/env bash
export CREW_HOME="$D/crewhome" TMUX_TMPDIR="$D/tmux" CREW_PROJECTS="$D/home/projects" HOME="$D/user-home"
exec "$ROOT/.lab/$SRC/bin/crew" "\$@"
X
 echo "projects_dir=$D/home/projects" >"$D/crewhome/config"; sed -i "" "1a\\
# crew-gh-stub
" "$D/fakebin/gh"
 chmod +x "$D/fakebin/crew"; say "# $N: $3"; }
c(){ local r=0 o; o=$(PATH="$D/fakebin:$PATH" "$D/fakebin/crew" "$@" 2>&1) || r=$?; say "\$ ${CREW_NAME:+CREW_NAME=$CREW_NAME }crew $*"; say "$o"; say "-> exit $r"; }
m(){ local want=$1 r=0 o res got=refuse; shift; rm -f "$D/merged"; : >"$D/forge.log"
 o=$(in_case "$D" fm-pr-merge.sh task-x1 "$@" 2>&1) || r=$?
 say ""; say "\$ fm-pr-merge.sh task-x1 $*"; say "$(grep -v "^●\|^WARNING:" <<<"$o")"; say "-> exit $r"; say "forge merge calls: $(grep -E ' (pr|mr) merge ' "$D/forge.log" || echo none)"
 [ $r = 0 ] && [ -e "$D/merged" ] && got=merge; [ $r != 0 ] && [ -e "$D/merged" ] && got=BYPASS
 res=FAIL; [ $got = $want ] && res=PASS; say "RESULT $res (wanted $want, got $got)"; echo "$N $res" >>"$TMP_ROOT/results"; }
P(){ add_clone "$D/home/projects/payments" "$G"; }
ask(){ CREW_NAME=firstmate c ask captain "Add the new page?" --pr $U --version $1 --option "Yes, add it" --option "No, change it"; }
: >"$TMP_ROOT/results"
( new nochoice crew-src "no stored choice"; P; m merge $U ) &
( new yes crew-src "missing yes, then yes"; P; c approval set payments result; m refuse $U; ask $A; c questions answer q1 --choice 1; m merge $U ) &
( new no crew-src "captain said no"; P; c approval set payments result; ask $A; c questions answer q1 --choice 2; m refuse $U --kind repair ) &
( new newver crew-src "yes for an older version"; P; c approval set payments result; ask $A; c questions answer q1 --choice 1; echo $B >"$D/head"; m refuse $U; m merge $U --shown $A ) &
( new update crew-src "branch update moves the head"; P; c approval set payments result; ask $A; c questions answer q1 --choice 1; echo BEHIND >"$D/merge-state"; echo $B >"$D/updated-head"; m refuse $U --update-branch ) &
( new attended crew-src "attended flags cannot waive"; P; c approval set payments everything; m refuse $U --attended-override; m refuse $U --attended-override -- --auto --squash; m refuse $U --approval-override "merge it now" ) &
( new kinds crew-src "repair passes, ask-first refuses"; P; c approval set payments result; m refuse $U --kind ask-first; m merge $U --kind repair ) &
( new unreadable crew-src "stored choice corrupted"; P; c approval set payments result; echo garbage >"$D/crewhome/approvals/choice/payments"; m refuse $U ) &
( new clone crew-src "task points at another clone"; P; add_clone "$D/scratch/review" "$G"; write_task "$D" "$D/scratch/review"; c approval set payments everything; m refuse $U ) &
( new old crew-old "crew from before approvals"; P; c approval; m merge $U ) &
( new self_old crew-old "firstmate's own repo, empty projects/, older crew"; add_clone "$D/firstmate" "$G"; write_task "$D" "$D/firstmate"; m merge $U ) &
( new self_new crew-src "firstmate's own repo, empty projects/, no stored choice"; add_clone "$D/firstmate" "$G"; write_task "$D" "$D/firstmate"; c approval check $U --version $A --project firstmate --task task-x1 --kind new; m merge $U ) &
( new gitlab_old crew-old "GitLab, older crew"; add_clone "$D/home/projects/payments" https://gitlab.example/group/sub/repo.git; m merge $GL ) &
( new gitlab_new crew-src "GitLab, no stored choice"; add_clone "$D/home/projects/payments" https://gitlab.example/group/sub/repo.git; m merge $GL ) &
( new forgejo_new crew-src "Forgejo, no stored choice"; add_clone "$D/home/projects/payments" https://forgejo.example/fixture/repo.git; m merge https://forgejo.example/fixture/repo/pulls/9 ) &
( new forgejo_old crew-old "Forgejo, older crew"; add_clone "$D/home/projects/payments" https://forgejo.example/fixture/repo.git; m merge https://forgejo.example/fixture/repo/pulls/9 ) &
( new broken crew-src "project clone unreadable while a fork also matches"; P; add_clone "$D/home/projects/fork" https://github.com/other/fork.git; git -C "$D/home/projects/fork" remote add upstream "$G"; c approval set payments everything; echo "[broken" >"$D/home/projects/payments/.git/config"; m refuse $U ) &
wait; sort "$TMP_ROOT/results"
