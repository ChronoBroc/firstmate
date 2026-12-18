"""Background-loop classification controls for tests/session-owner.py.

Imported only by that file, which passes itself as the module whose fixture
helpers (make_home, loop, run, check, birth, start, malformed_births) and home
these controls use.
"""
import os
import shlex
import subprocess
import tempfile
import time
from pathlib import Path


def first_sight(so, variant):
    # Each first attempt runs in its own home: the spare's first session start
    # presents its own pid, the launcher pid it inherited, or no pid.
    h = Path(tempfile.mkdtemp(dir=so.home.parent))
    e = so.make_home(h)
    st = h / "state"
    cmd = '"$B/fm-lock.sh"'
    restart = "restart it as an ordinary foreground session"
    owned = 'bash -c \'. "$B/fm-session-lock-lib.sh"; fm_session_lock_owned_by_self "$FM_HOME/state"\''
    launcher = so.loop(e)
    # The truncated first sight cannot read the registered launcher above it.
    (h / "pshim").mkdir()
    (h / "pshim" / "ps").write_text('#!/bin/bash\nif [[ " $* " == *" comm= "* ]] && [ "${@: -1}" = "$FAIL_PID" ]; then\n'
                                    '  exit 1\nfi\nexec "$REAL_PS" "$@"\n')
    (h / "pshim" / "ps").chmod(0o755)
    first_cmd = {"self": "CLAUDE_PID=$$ " + cmd, "inherited": cmd, "none": "env -u CLAUDE_PID " + cmd,
                 "truncated": f'REAL_PS=$(command -v ps) PATH="$FM_HOME/pshim:$PATH" FAIL_PID={launcher.pid} '
                              "CLAUDE_PID=$$ " + cmd}[variant]
    try:
        assert so.run(launcher, cmd)[0] == 0
        fifo = h / "cin"
        os.mkfifo(fifo)
        _, out = so.run(launcher, '"$FM_HOME/claude" --norc --noprofile < "$FM_HOME/cin" > /dev/null 2>&1 & echo "pid=$!"')
        spare = int(out.split("pid=")[1].split()[0])
        with open(fifo, "w") as feed:
            def detached(command):
                done = h / "c.rc"
                if done.exists():
                    done.unlink()
                feed.write(f'{command} > "$FM_HOME/c.out" 2>&1; echo $? > "$FM_HOME/c.tmp"; mv "$FM_HOME/c.tmp" "$FM_HOME/c.rc"\n')
                feed.flush()
                for _ in range(1200):
                    if done.exists():
                        return int(done.read_text()), (h / "c.out").read_text()
                    time.sleep(0.05)
                raise RuntimeError("detached loop did not answer")
            first = detached(first_cmd)
            records = ((st / ".lock").read_bytes(), (st / ".lock-owner").read_bytes())
            launcher.stdin.close()
            launcher.wait()
            ppid = subprocess.check_output(["ps", "-o", "ppid=", "-p", str(spare)], text=True).strip()
            later = detached("CLAUDE_PID=$$ " + cmd)
            owned_later = detached("CLAUDE_PID=$$ " + owned)[0]
            wrapped_later = detached("CLAUDE_PID=$$ bash -c " + shlex.quote(owned + "; exit $?"))[0]
            unchanged = ((st / ".lock").read_bytes(), (st / ".lock-owner").read_bytes()) == records
            fresh_loop = so.loop(e)
            try:
                fresh = so.run(fresh_loop, cmd)[0]
                fresh_owner = (st / ".lock").read_text() == f"{fresh_loop.pid}\n"
            finally:
                fresh_loop.stdin.close()
                fresh_loop.wait()
            again = detached("CLAUDE_PID=$$ " + cmd)
            # A transient failure of the first process probe cannot skip the
            # classification and let a retried walk publish the marked loop.
            (st / ".lock").unlink()
            shim = h / "shim"
            shim.mkdir()
            (shim / "ps").write_text('#!/bin/bash\nif [[ " $* " == *" comm= "* ]] && mkdir "$FM_HOME/ps-failed" 2>/dev/null; then\n'
                                     '  exit 1\nfi\nexec "$REAL_PS" "$@"\n')
            (shim / "ps").chmod(0o755)
            retry = detached('REAL_PS=$(command -v ps) PATH="$FM_HOME/shim:$PATH" CLAUDE_PID=$$ ' + cmd)
            retry_held = (h / "ps-failed").exists() and not (st / ".lock").exists()
            # A publication naming the marked loop does not make its direct
            # children owners.
            reg = f"v1\t{st.resolve()}\t{spare}\t{so.birth(spare)}\ttoken"
            (st / ".main-sessions" / str(spare)).write_text(reg + "\n")
            (st / ".lock-owner").write_text(f"{reg}\t{spare}\t{so.birth(spare)}\tgen\n")
            (st / ".lock").write_text(f"{spare}\n")
            (st / ".lock-session").write_text(f"S1\nanchor={spare}\nanchor-start={so.start(spare)}\n")
            wrapper = "CLAUDE_PID=$$ bash -c " + shlex.quote(owned + "; exit $?")
            direct = detached("CLAUDE_PID=$$ " + owned)[0]
            wrapped = detached(wrapper)[0]
            marker = st / ".main-sessions" / f"{spare}.background"
            marked = marker.exists()
            damaged_marks = []
            if marked:
                # A damaged birth in the marker proves no pid reuse, so the
                # classified loop stays a non-owner.
                for bad in so.malformed_births(so.birth(spare)):
                    marker.write_text(f"v1\t{st.resolve()}\t{spare}\t{bad}\n")
                    damaged_marks.append(detached(wrapper)[0])
                marker.unlink()
            unmarked = detached(wrapper)[0]
        so.check(first[0] == 1 and restart in first[1] and ppid != str(launcher.pid) and later[0] == 1
              and restart in later[1] and owned_later == 1 and wrapped_later == 1 and unchanged,
              f"reparented background loop first seen with {variant} pid stays a non-owner")
        so.check(fresh == 0 and fresh_owner and again[0] == 1,
              f"a foreground session still acquires after the {variant} background loop is classified")
        so.check(retry[0] == 1 and retry_held, f"a failed first probe keeps the {variant} background loop off a missing lock")
        so.check(damaged_marks and set(damaged_marks) == {1},
              f"a damaged {variant} background marker birth does not release the classified loop")
        so.check(direct == 1 and wrapped == 1 and marked and unmarked == 0,
              f"direct and shell-wrapped readers under the {variant} background loop do not own its publication")
    finally:
        if launcher.poll() is None:
            launcher.stdin.close()
            launcher.wait()
