#!/usr/bin/env bash
# Drive the real bin/fm-control.sh relaunch against a real private tmux server
# and a disposable marked lab home. The agent is a synthetic compiled process
# named "claude" (NOT Claude Code): it draws an empty composer, and on /exit its
# foreground process leaves at once while its worker child lingers in the
# worktree for LINGER seconds.
# usage: real-tmux-relaunch.sh <worktree> <code-root> <denied|available> <linger> <exit-wait> <label> <outdir> [busy]
# busy: record a busy turn, so relaunch interrupts first and the agent exits on
# that Escape (the interrupt completion path) instead of on /exit.
set -u
WTREE=$1 CODE=$2 PSMODE=$3 LINGER=$4 EXITWAIT=$5 LABEL=$6 OUT=$7/real-tmux-$6.txt BUSY=${8:-}
D=$(cd "$(mktemp -d /tmp/fml.XXXXXX)" && pwd -P)
ID=rt$LABEL$$
S=$D/sock
cleanup() {
  [ ! -S "$S" ] || env -u TMUX tmux -S "$S" kill-server 2>/dev/null
  pkill -f "^$D/agentbin/claude" 2>/dev/null
  chmod -R u+w "$D"
  rm -rf "$D" "/tmp/fm-$ID" "/tmp/fm-$ID+"*
}
trap cleanup EXIT
mkdir -p "$D/agentbin" "$D/shim" "$D/user"
"$WTREE/bin/fm-lab-home.sh" create "$D/home" >/dev/null || exit 1
cat > "$D/agent.c" <<'C'
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
static void logline(const char *m, int pid) {
  FILE *f = fopen(getenv("AGENT_LOG"), "a");
  if (f) { fprintf(f, "%ld %s pid=%d\n", (long)time(0), m, pid); fclose(f); }
}
int main(void) {
  int p[2]; char b[4096], path[1024]; int old = 0; FILE *f;
  if (pipe(p)) return 1;
  signal(SIGHUP, SIG_IGN);
  snprintf(path, sizeof path, "%s.worker", getenv("AGENT_LOG"));
  if ((f = fopen(path, "r"))) {
    if (fscanf(f, "%d", &old) == 1)
      logline(kill(old, 0) == 0 ? "REPLACEMENT started, previous worker STILL RUNNING" : "REPLACEMENT started, previous worker gone", old);
    fclose(f);
  }
  pid_t c = fork();
  if (c == 0) {
    setpgid(0, 0); close(p[1]);
    while (read(p[0], b, 1) > 0) {}
    logline("foreground agent left; worker still shutting down", getpid());
    sleep(atoi(getenv("AGENT_LINGER")));
    logline("worker exited", getpid());
    return 0;
  }
  close(p[0]);
  if ((f = fopen(path, "w"))) { fprintf(f, "%d\n", (int)c); fclose(f); }
  logline("agent started, worker", c);
  printf("\033[2J\033[H\n\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\n\xe2\x9d\xaf \n\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\n\033[3;3H");
  fflush(stdout);
  if (getenv("AGENT_ESC")) { int ch; system("stty -icanon"); while ((ch = getchar()) != EOF) if (ch == 27) { logline("Escape received", getpid()); printf("\033[2J\033[H"); fflush(stdout); system("stty icanon"); return 0; } }
  while (fgets(b, sizeof b, stdin)) if (strstr(b, "/exit")) { printf("\033[2J\033[H"); return 0; }
  return 0;
}
C
cc -o "$D/agentbin/claude" "$D/agent.c" || exit 1
if [ "$PSMODE" = denied ]; then
  # Every ps call is denied except one about pid 1 (launchd): the pre-existing
  # caller-ownership walk of a plain terminal reads up to it, and refuses
  # before touching the agent when it cannot. No stop-wait read concerns pid 1.
  cat > "$D/shim/ps" <<'PS'
#!/bin/sh
case " $* " in *" -p 1 "*) exec /bin/ps "$@" ;; esac
echo "ps: Operation not permitted" >&2
exit 126
PS
  chmod +x "$D/shim/ps"
fi
G="git -c user.name=lab -c user.email=lab@example.invalid"
git init -q -b main "$D/proj" && $G -C "$D/proj" commit -q --allow-empty -m init
$G -C "$D/proj" worktree add -q -b "fm/$ID" "$D/wt"
mkdir -p "$D/home/data/$ID"
printf '# Task\n## Captain'"'"'s intent\nExercise relaunch.\n\n## Firstmate spec\nKeep the task.\n' > "$D/home/data/$ID/brief.md"
printf '%s\n' "window=lab:fm-$ID" "endpoint_task_id=$ID" "worktree=$D/wt" "project=$D/proj" harness=claude kind=ship \
  mode=no-mistakes yolo=off "tasktmp=/tmp/fm-$ID" model=default effort=default > "$D/home/state/$ID.meta"
if [ -n "$BUSY" ]; then
  export AGENT_ESC=1
  gen=$("$CODE/bin/fm-busy-event.sh" arm "$D/home/state" "$ID") && printf 'busy_gen=%s\n' "$gen" >> "$D/home/state/$ID.meta"
fi
T="env -u TMUX tmux -S $S"
env -u TMUX -u NO_MISTAKES_GATE -u CLAUDECODE -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID -u CLAUDE_CODE_CHILD_SESSION \
  HOME="$D/user" CLAUDE_CONFIG_DIR='' AGENT_LOG="$D/agent.log" AGENT_LINGER="$LINGER" PATH="$D/agentbin:$PATH" \
  tmux -S "$S" -f /dev/null new-session -d -x 160 -y 40 -s lab -n "fm-$ID" -c "$D/wt" "bash --norc"
$T send-keys -t "lab:fm-$ID" claude Enter
for _ in $(seq 50); do [ -s "$D/agent.log" ] && break; sleep 0.1; done
sleep 0.5
cat > "$D/captain.sh" <<SH
cd "$CODE"
export PATH="$D/shim:\$PATH" FM_HOME="$D/home" FM_SPAWN_NO_GUARD=1 FM_CONTROL_POLL=0.2 FM_CONTROL_EXIT_WAIT=$EXITWAIT FM_CONTROL_LAUNCH_WAIT=8
echo "\\\$ ps -o stat= -p \\\$\\\$"; ps -o stat= -p \$\$; echo "ps exit=\$?"
echo "\\\$ bin/fm-control.sh $ID relaunch --note 'stopped mid-refactor'"
bin/fm-control.sh $ID relaunch --note "stopped mid-refactor"
echo "relaunch exit=\$?"
SH
$T new-window -d -t lab -n captain -c "$CODE" "bash $D/captain.sh > $D/captain.out 2>&1; touch $D/done; sleep 60"
for _ in $(seq 100); do [ -e "$D/done" ] && break; sleep 0.5; done
{
  echo "scenario=$LABEL ps=$PSMODE worker-linger=${LINGER}s exit-wait=${EXITWAIT}s"
  echo "--- operator terminal"; cat "$D/captain.out"
  echo "--- agent process log (epoch seconds)"; cat "$D/agent.log"
  echo "--- task window"; $T capture-pane -p -t "lab:fm-$ID" | grep -v '^$' | head -12
} > "$OUT" 2>&1
