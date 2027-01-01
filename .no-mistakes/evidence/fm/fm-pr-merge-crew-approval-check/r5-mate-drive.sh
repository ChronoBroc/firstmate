#!/usr/bin/env bash
# Real bin/fm-pr-merge.sh + real crew CLI in a throwaway CREW_HOME; forge CLIs are stand-ins.
set -u
. "$PWD/tests/lib.sh"; fm_git_identity fmtest fmtest@example.invalid
ROOT=$PWD; TMP_ROOT=$ROOT/.lab/run2
EV=~/.no-mistakes/evidence/01MB7PM4Z4AB0AFS853Z3J7Q84
A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
HEAD_SHA=$A; U=https://github.com/example/repo/pull/63; G=https://github.com/example/repo.git
GL=https://gitlab.example/group/sub/repo/-/merge_requests/7
. .lab/helpers.sh
unset TMUX TMUX_PANE CREW_NAME CREW_SESSION
say(){ printf '%s\n' "$*" | sed "s|$D|<case>|g" | tee -a "$LOG"; }
new(){ N=$1; rm -rf "$TMP_ROOT/$N"; D=$(make_case "$N"); LOG=$EV/r5-$N.log; : >"$LOG"; SRC=${2:-crew-src}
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
mkdir -p "$TMP_ROOT"
own(){ add_clone "$D/checkout" "${1:-$G}"; cp -R "$ROOT/bin" "$D/checkout/bin"; write_task "$D" "$D/checkout"; }

mate(){ mkdir -p "$D/crewhome/mates/payments"; echo payments >"$D/crewhome/mates/payments/.crew-project"; export CREW_NAME=mate-payments; }
( new mate_own crew-src "payments' own first mate merges a payments PR, no stored choice"; P; mate; m merge $U ) &
( new mate_fm crew-src "payments' own first mate merges firstmate's own PR, no stored choice"; own; mate; m merge $U ) &
( new mate_fm_old crew-old "same as mate_fm, older crew"; own; mate; m merge $U ) &
wait
