"""Process-level controls for fm-session-lock-twin.test.sh."""
import os
import pathlib
import pty
import select
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

Path = pathlib.Path
bin_dir = Path(__file__).resolve().parents[1] / "bin"
failures = []


def check(ok, label):
    print("ok" if ok else "FAIL", label, flush=True)
    if not ok:
        failures.append(label)


def start(pid):
    return subprocess.check_output(
        ["bash", "-c", '. "$B/fm-wake-lib.sh"; fm_pid_start_time "$1"', "_", str(pid)],
        text=True, env=env).strip()


def birth(pid):
    return subprocess.check_output(
        ["bash", "-c", '. "$B/fm-session-lock-lib.sh"; fm_main_birth "$1"', "_", str(pid)],
        text=True, env=env).strip()


def earlier(stamp):
    # A birth of the same form that a different incarnation of the pid had.
    if stamp.startswith("proc-starttime="):
        return "proc-starttime=1@" + stamp.split("@", 1)[1]
    return "Mon Jan  1 00:00:00 2024"


def malformed_births(stamp):
    # Stamps of each supported provider's form that no real process birth can
    # have: a truncated or non-canonical boot UUID, a padded or empty tick
    # count, an impossible clock or calendar date, and a weekday that the date
    # (2024-01-01, a Monday) does not fall on.
    boot = stamp.split("@", 1)[1] if stamp.startswith("proc-starttime=") else "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"
    return ["garbage", "proc-starttime=123@a", "proc-starttime=0123@" + boot,
            "proc-starttime=123@" + boot.upper(), "proc-starttime=@" + boot, "win-ticks=", "win-ticks=0",
            "Foo Bar 39 29:59:69 2024", "Mon Jan  1 24:00:00 2024", "Thu Feb 30 00:00:00 2024",
            "Tue Jan  1 00:00:00 2024", "Mon Jan 01 00:00:00 2024"]


def reset():
    for path in state.glob(".*"):
        if path.is_dir():
            shutil.rmtree(path)
        else:
            path.unlink()


def register(loop_pid, stamp, line, line_stamp):
    # The v1 owner record format that fm-lock.sh publishes and status reads.
    reg = f"v1\t{state.resolve()}\t{loop_pid}\t{stamp}\ttoken"
    (state / ".main-sessions").mkdir(exist_ok=True)
    (state / ".main-sessions" / str(loop_pid)).write_text(reg + "\n")
    (state / ".lock-owner").write_text(f"{reg}\t{line}\t{line_stamp}\tgen\n")
    (state / ".lock-format").write_text("v1\n")
    (state / ".lock").write_text(f"{line}\n")


def make_home(path):
    (path / "state").mkdir()
    (path / "AGENTS.md").touch()
    (path / ".fm-secondmate-home").write_text("child\n")
    (path / "bin").symlink_to(bin_dir)
    (path / "claude").symlink_to("/bin/bash")
    return dict(HOME=str(path), FM_HOME=str(path), FM_ROOT_OVERRIDE=str(path), B=str(bin_dir),
                FM_GATE_REFUSE_BYPASS="0", PATH=os.environ["PATH"])


def loop(e=None):
    e = e or env
    p = subprocess.Popen([Path(e["FM_HOME"]) / "claude", "--norc", "--noprofile"],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, text=True, env=e)
    run(p, "export CLAUDE_PID=$$ CLAUDE_CODE_SESSION_ID=S1")
    return p


def run(p, command):
    p.stdin.write(command + '; echo "rc=$?"\n')
    p.stdin.flush()
    output = ""
    for line in p.stdout:
        if line.startswith("rc="):
            return int(line[3:]), output
        output += line
    raise RuntimeError(output)


def grant(pid):
    # A separate terminal represents the attending operator.
    master, slave = pty.openpty()
    try:
        # Reparent before exec so the operator does not descend from the fixture.
        r, w = os.pipe()
        stamp = subprocess.check_output([bin_dir / "fm-lock.sh", "identify", str(pid)], text=True, env=env).strip()
        args = [str(bin_dir / "fm-lock.sh"), "recover", "--loop", str(pid), "--start", stamp]
        os.set_inheritable(w, True)
        child = os.fork()
        if not child:
            os.close(r)
            if os.fork():
                os._exit(0)
            os.setsid()
            for fd in (0, 1, 2):
                os.dup2(slave, fd)
            os.execve("/bin/bash", ["bash", "-c", '"$@"; echo $? >&' + str(w), "_", *args], env)
        os.waitpid(child, 0)
        os.close(w)
        os.write(master, f"{state.resolve()} {front} {pid}\n".encode())
        with os.fdopen(r) as result:
            assert select.select([result], [], [], 60)[0], "operator did not finish"
            rc = int(result.read())
        if rc:
            print(os.read(master, 4096))
        return rc
    finally:
        os.close(slave)
        os.close(master)


def first_sight(variant):
    # Each first attempt runs in its own home: the spare's first session start
    # presents its own pid, the launcher pid it inherited, or no pid.
    h = Path(tempfile.mkdtemp(dir=home.parent))
    e = make_home(h)
    st = h / "state"
    cmd = '"$B/fm-lock.sh"'
    restart = "restart it as an ordinary foreground session"
    owned = 'bash -c \'. "$B/fm-session-lock-lib.sh"; fm_session_lock_owned_by_self "$FM_HOME/state"\''
    launcher = loop(e)
    # The truncated first sight cannot read the registered launcher above it.
    (h / "pshim").mkdir()
    (h / "pshim" / "ps").write_text('#!/bin/bash\nif [[ " $* " == *" comm= "* ]] && [ "${@: -1}" = "$FAIL_PID" ]; then\n'
                                    '  exit 1\nfi\nexec "$REAL_PS" "$@"\n')
    (h / "pshim" / "ps").chmod(0o755)
    first_cmd = {"self": "CLAUDE_PID=$$ " + cmd, "inherited": cmd, "none": "env -u CLAUDE_PID " + cmd,
                 "truncated": f'REAL_PS=$(command -v ps) PATH="$FM_HOME/pshim:$PATH" FAIL_PID={launcher.pid} '
                              "CLAUDE_PID=$$ " + cmd}[variant]
    try:
        assert run(launcher, cmd)[0] == 0
        fifo = h / "cin"
        os.mkfifo(fifo)
        _, out = run(launcher, '"$FM_HOME/claude" --norc --noprofile < "$FM_HOME/cin" > /dev/null 2>&1 & echo "pid=$!"')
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
            fresh_loop = loop(e)
            try:
                fresh = run(fresh_loop, cmd)[0]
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
            reg = f"v1\t{st.resolve()}\t{spare}\t{birth(spare)}\ttoken"
            (st / ".main-sessions" / str(spare)).write_text(reg + "\n")
            (st / ".lock-owner").write_text(f"{reg}\t{spare}\t{birth(spare)}\tgen\n")
            (st / ".lock").write_text(f"{spare}\n")
            (st / ".lock-session").write_text(f"S1\nanchor={spare}\nanchor-start={start(spare)}\n")
            wrapper = "CLAUDE_PID=$$ bash -c " + shlex.quote(owned + "; exit $?")
            direct = detached("CLAUDE_PID=$$ " + owned)[0]
            wrapped = detached(wrapper)[0]
            marker = st / ".main-sessions" / f"{spare}.background"
            marked = marker.exists()
            damaged_marks = []
            if marked:
                # A damaged birth in the marker proves no pid reuse, so the
                # classified loop stays a non-owner.
                for bad in malformed_births(birth(spare)):
                    marker.write_text(f"v1\t{st.resolve()}\t{spare}\t{bad}\n")
                    damaged_marks.append(detached(wrapper)[0])
                marker.unlink()
            unmarked = detached(wrapper)[0]
        check(first[0] == 1 and restart in first[1] and ppid != str(launcher.pid) and later[0] == 1
              and restart in later[1] and owned_later == 1 and wrapped_later == 1 and unchanged,
              f"reparented background loop first seen with {variant} pid stays a non-owner")
        check(fresh == 0 and fresh_owner and again[0] == 1,
              f"a foreground session still acquires after the {variant} background loop is classified")
        check(retry[0] == 1 and retry_held, f"a failed first probe keeps the {variant} background loop off a missing lock")
        check(damaged_marks and set(damaged_marks) == {1},
              f"a damaged {variant} background marker birth does not release the classified loop")
        check(direct == 1 and wrapped == 1 and marked and unmarked == 0,
              f"direct and shell-wrapped readers under the {variant} background loop do not own its publication")
    finally:
        if launcher.poll() is None:
            launcher.stdin.close()
            launcher.wait()


def exercise():
    a, b = loop(), loop()
    a_start = start(a.pid)
    lock = state / ".lock"
    side = state / ".lock-session"
    owner = state / ".lock-owner"
    cmd = '"$B/fm-lock.sh"'
    try:
        lock.write_text("999999999\n")
        with lock.open() as previous:
            rc, out = run(a, cmd)
            assert rc == 0, out
            check(previous.read() == "999999999\n", "atomic PID publication")
        reset()
        refused = [run(p, "env -u CLAUDE_PID " + cmd)[0] for p in (a, b)]
        check(refused == [1, 1] and not lock.exists() and not owner.exists(),
              "shared launcher without a listed loop acquires nothing")
        for name, text in (("absent", ""), ("launcher", f"S1\nanchor={front}\nanchor-start={start(front)}\n")):
            lock.write_text(f"{front}\n")
            if text:
                side.write_text(text)
            check(run(b, cmd)[0] == 1 and not owner.exists(), f"duplicate first with {name} anchor")
        side.write_text("S1\n")
        shim = home / "cat"
        shim.write_text('#!/bin/bash\nif [[ $1 == */.lock-session ]]; then\n'
                        '  mkdir "$FM_HOME/read" 2>/dev/null || exit 1\nfi\nexec "$REAL_CAT" "$@"\n')
        shim.chmod(0o755)
        rc, _ = run(b, 'REAL_CAT=$(command -v cat) PATH="$FM_HOME:$PATH" bash -c '
                    '\'. "$B/fm-session-lock-lib.sh"; fm_session_lock_owned_by_self "$FM_HOME/state"\'')
        check(rc == 1 and (home / "read").exists(), "legacy read failure")
        shim.unlink()
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={start(a.pid)}\n")
        for source in ("resume", "reload", "fork"):
            rc, out = run(b, f'"$B/fm-sessionstart-run.sh" --source {source}')
            check(rc == 0 and "fm-session-start.sh" in out, "nudge " + source)
        parent = home / "parent"
        parent.mkdir()
        (parent / "child.meta").write_text(f"kind=secondmate\nworktree={home}\n")
        busy = '"$B/fm-busy-event.sh"'
        rc, gen = run(a, busy + ' arm "$FM_HOME/parent" child')
        assert not rc
        # Writer calls for each lifecycle event shape. Only the Claude apply
        # calls name the child home; the rest bind it from the parent's task
        # metadata, as an older hook without --session-home does.
        writers = [(f"claude-hook {e}", f"apply {v} --source claude-hook --event {e} --session-home \"$FM_HOME\"")
                   for e, v in (("user-prompt-submit", "busy"), ("stop-failure", "idle"), ("session-end", "idle"))]
        writers += [("claude-hook progress", "progress"),
                    ("opencode-plugin", "apply busy --source opencode-plugin --event session.status"),
                    ("pi-ext", "apply busy --source pi-ext --event agent_start"),
                    ("pi-ext stream open", "stream open --request 1"),
                    ("pi-ext stream progress", "stream progress --request 1"),
                    ("pi-ext stream close", "stream close --request 1"),
                    ("omp-ext", "apply idle --source omp-ext --event agent_end")]
        for name, argv in writers:
            action, _, rest = argv.partition(" ")
            call = f'{busy} {action} "$FM_HOME/parent" child {rest} --gen {gen.strip()}'
            before = {p.name: p.read_bytes() for p in parent.iterdir()}
            rc, _ = run(b, call)
            check(rc == 1 and before == {p.name: p.read_bytes() for p in parent.iterdir()}, "refused " + name)
            check(run(a, call)[0] == 0, "owner " + name)
        # A recorded anchor whose start is disproved no longer identifies the
        # loop under the shared front-end, so nothing is published.
        old_start = "proc-starttime=1" if a_start.startswith("proc-starttime=") else "Mon Jan  1 00:00:00 2024"
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={old_start}\n")
        sidecar = side.read_bytes()
        rc, out = run(a, cmd)
        check(rc == 1 and side.read_bytes() == sidecar and not owner.exists(), "disproved anchor owns nothing")
        # A malformed recorded start proves nothing about the live original
        # the sidecar names, so a duplicate cannot take its missing lock.
        for bad in ["proc-starttime=", "proc-starttime=01", "proc-starttime=1@a", "garbage",
                    "Foo Bar 39 29:59:69 2024", "Tue Jan  1 00:00:00 2024", "Thu Feb 30 00:00:00 2024"]:
            reset()
            side.write_text(f"S1\nanchor={a.pid}\nanchor-start={bad}\n")
            seen = run(b, '"$B/fm-lock.sh" status')[1]
            rc, out = run(b, cmd)
            check(rc == 1 and not lock.exists() and not owner.exists()
                  and seen == f"lock: unknown (recorded model-loop anchor pid {a.pid} has not been shown to have"
                              " exited, but its identity cannot be verified)\n",
                  f"a malformed sidecar start {bad!r} does not release a live original: {seen!r}")
        reset()
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={a_start}\n")
        # A registration an earlier attempt left with an extra field is not
        # reused: the publication must stay one the owner can read back.
        (state / ".main-sessions").mkdir()
        (state / ".main-sessions" / str(a.pid)).write_text(
            f"v1\t{state.resolve()}\t{a.pid}\t{birth(a.pid)}\ttoken\textra\n")
        seen = run(b, '"$B/fm-lock.sh" status')[1]
        check(seen == f"lock: held by live harness pid {a.pid}\n" and run(b, cmd)[0] == 1
              and run(a, cmd)[0] == 0 and lock.read_text() == f"{a.pid}\n",
              f"a well-formed matching sidecar start still identifies the original: {seen!r}")
        check(run(a, cmd)[0] == 0 and run(b, cmd)[0] == 1 and "\textra" not in owner.read_text(),
              "a malformed leftover registration is replaced by one the owner reads back")
        reset()
        lock.write_text(f"{front}\n")
        side.write_text("S1\n")
        check(run(b, cmd)[0] == 1, "ambiguous legacy refusal")
        check((state / ".main-sessions").exists() and grant(a.pid) == 0 and run(b, cmd)[0] == 1 and run(a, cmd)[0] == 0,
              "operator-selected recovery")
        check(owner.exists() and (state / ".main-sessions").is_dir(), "durable process identity")
        if owner.exists():
            lock.unlink()
            check(run(b, cmd)[0] == 1 and run(a, cmd)[0] == 0, "missing lock preserves owner")
            check(run(a, "export CLAUDE_CODE_SESSION_ID=S2; " + cmd)[0] == 0, "clear")
            check(run(b, call)[0] == 1 and run(a, call)[0] == 0, "registered lifecycle write after clear")
        a_birth = birth(a.pid)
        sleeper = subprocess.Popen(["sleep", "120"])
        try:
            reset()
            register(sleeper.pid, earlier(birth(sleeper.pid)), sleeper.pid, earlier(birth(sleeper.pid)))
            rc, out = run(b, cmd)
            check(rc == 0 and lock.read_text() == f"{b.pid}\n", "registered pid reused by a non-harness")
        finally:
            sleeper.kill()
            sleeper.wait()
        for name, text in (("live", f"{a.pid}\n"), ("missing", None), ("damaged", "garbage\n")):
            for sidecar in ("", f"S1\nanchor={a.pid}\n"):
                reset()
                register(a.pid, earlier(a_birth), a.pid, earlier(a_birth))
                if sidecar:
                    side.write_text(sidecar)
                if text is None:
                    lock.unlink()
                else:
                    lock.write_text(text)
                rc, out = run(b, cmd)
                beside = " beside a startless sidecar" if sidecar else ""
                check(rc == 0 and lock.read_text() == f"{b.pid}\n",
                      f"registered pid reused by a harness, {name} lock{beside}")
        # The registered loop and its front-end both exit, and an unrelated
        # live harness now has the front-end pid.
        reset()
        gone = subprocess.Popen(["true"])
        gone.wait()
        register(gone.pid, earlier(a_birth), a.pid, earlier(a_birth))
        stale = run(b, '"$B/fm-lock.sh" status')[1]
        rc, out = run(b, cmd)
        check(stale.startswith("lock: stale") and rc == 0 and lock.read_text() == f"{b.pid}\n",
              "a reused departed front-end pid does not block reclaim")
        other = subprocess.Popen(["true"])
        other.wait()
        status = '"$B/fm-lock.sh" status'
        # The departed loop's pid is reused by a live harness and written on
        # line 1 while the registered front-end survives.
        b_birth = birth(b.pid)
        for front_birth, held in ((a_birth, True), (earlier(a_birth), False)):
            reset()
            register(b.pid, earlier(b_birth), a.pid, front_birth)
            lock.write_text(f"{b.pid}\n")
            seen = run(b, status)[1]
            rc, out = run(b, cmd)
            if held:
                check(rc == 1 and lock.read_text() == f"{b.pid}\n" and f"pid {a.pid}" in out
                      and seen == f"lock: held by live harness pid {a.pid}\n",
                      "a reused loop pid on line 1 does not bypass the surviving front-end")
            else:
                check(rc == 0 and lock.read_text() == f"{b.pid}\n" and seen.startswith("lock: stale"),
                      "a reused loop pid on line 1 is reclaimable once the front-end departs")
        # A malformed birth in the publication proves nothing about the live
        # process it names: a departed loop beside a live front-end, or a live
        # loop beside a departed front-end, is an unreadable registration that
        # is neither reclaimed nor reported stale.
        cases = [(other.pid, earlier(b_birth), a.pid, bad, "front-end", bad) for bad in malformed_births(a_birth)]
        cases += [(a.pid, bad, other.pid, earlier(a_birth), "loop", bad) for bad in malformed_births(a_birth)]
        for loop_pid, loop_birth, line, line_birth, which, bad in cases:
            for damaged in (False, True):
                reset()
                register(loop_pid, loop_birth, line, line_birth)
                if damaged:
                    lock.write_text("garbage\n")
                before = lock.read_text()
                seen = run(b, status)[1]
                rc, out = run(b, cmd)
                check(rc == 1 and lock.read_text() == before and seen == "lock: unreadable\n",
                      f"a malformed live {which} birth {bad!r} does not prove departure"
                      f" ({'damaged' if damaged else 'intact'} lock): {seen!r}")
        # Line 1 names another live harness that exits right after one of its
        # identity probes, so the line turns damaged between checks. Neither
        # acquisition nor inspection may then bypass the live registered loop,
        # or, once that loop departed, its surviving front-end.
        kshim = home / "kshim"
        kshim.mkdir(exist_ok=True)
        (kshim / "ps").write_text(
            '#!/bin/bash\nout=$("$REAL_PS" "$@"); rc=$?\n'
            'if [[ " $* " == *" args= "* && " $* " == *" -p $KILL_PID "* ]]; then echo >> "$FM_HOME/probes"; fi\n'
            'if [ "$(wc -l < "$FM_HOME/probes" 2>/dev/null)" -eq "$KILL_AFTER" ] && mkdir "$FM_HOME/killed" 2>/dev/null; then\n'
            '  kill "$KILL_PID"\n'
            '  for _ in $(seq 100); do\n'
            '    kill -0 "$KILL_PID" 2>/dev/null || break\n'
            '    [[ $("$REAL_PS" -o stat= -p "$KILL_PID") == Z* ]] && break\n'
            '    sleep 0.05\n'
            '  done\n'
            'fi\nprintf "%s\\n" "$out"; exit $rc\n')
        (kshim / "ps").chmod(0o755)
        departed = subprocess.Popen(["true"])
        departed.wait()
        for which, loop_pid, loop_birth in (("live loop", a.pid, a_birth),
                                            ("surviving front-end", departed.pid, earlier(a_birth))):
            for probe, after in [(p, k) for p in ("status", "acquire") for k in range(1, 6)]:
                reset()
                register(loop_pid, loop_birth, a.pid, a_birth)
                named = subprocess.Popen([str(home / "claude"), "-c", "sleep 60; :"], stdout=subprocess.DEVNULL,
                                         stderr=subprocess.DEVNULL, start_new_session=True)
                try:
                    lock.write_text(f"{named.pid}\n")
                    records = (lock.read_bytes(), owner.read_bytes())
                    shutil.rmtree(home / "killed", ignore_errors=True)
                    (home / "probes").unlink(missing_ok=True)
                    shimmed = (f'REAL_PS=$(command -v ps) PATH="$FM_HOME/kshim:$PATH" KILL_PID={named.pid} '
                               f'KILL_AFTER={after} ')
                    if probe == "status":
                        _, seen = run(b, shimmed + status)
                        check(seen == f"lock: held by live harness pid {a.pid}\n",
                              f"inspection of a line that turns damaged after probe {after} keeps the {which}: {seen!r}")
                    else:
                        rc, out = run(b, shimmed + cmd)
                        check(rc == 1 and (lock.read_bytes(), owner.read_bytes()) == records,
                              f"a line that turns damaged after probe {after} of acquisition"
                              f" does not bypass the {which}: {out!r}")
                finally:
                    try:
                        os.killpg(named.pid, 9)
                    except ProcessLookupError:
                        pass
                    named.wait()
        # The identity report trusts inspection's unreadable verdict instead
        # of reopening a lock that is not a regular file, and names an
        # interrupted publication even when its marker is a dangling link.
        for kind in ("fifo", "directory", "dangling", "pending"):
            reset()
            side.write_text(f"S1\nanchor={a.pid}\nanchor-start={a_start}\n")
            if kind == "fifo":
                os.mkfifo(lock)
            elif kind == "directory":
                lock.mkdir()
            elif kind == "dangling":
                lock.symlink_to(state / "missing")
            else:
                (state / ".lock-pending").symlink_to(state / "missing")
            try:
                seen = subprocess.run([str(bin_dir / "fm-lock.sh"), "status", "--identity"], env=env,
                                      capture_output=True, text=True, timeout=30).stdout
            except subprocess.TimeoutExpired:
                seen = "timed out"
            expected = ("identity: publication interrupted or in progress\n" if kind == "pending"
                        else "identity: session lock unreadable, resolve it before recovery\n") + "lock: unreadable\n"
            check(seen == expected, f"identity status reports a {kind} lock record as unreadable: {seen!r}")
        # A missing legacy lock beside a live recorded anchor is that loop's
        # publication, not an absent one.
        reset()
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={a_start}\n")
        seen = run(b, '"$B/fm-lock.sh" status --identity')[1]
        check(seen == f"identity: legacy loop anchor\nlock: held by live harness pid {a.pid}\n",
              f"identity status names the live anchor of a missing legacy lock: {seen!r}")
        reset()
        # A damaged line naming another process born with the front-end's
        # recorded birth is not the front-end.
        sleeper = subprocess.Popen(["sleep", "120"])
        try:
            reset()
            register(a.pid, a_birth, front, birth(sleeper.pid))
            lock.write_text(f"{sleeper.pid}\n")
            seen = run(b, status)[1]
            check(seen == f"lock: held by live harness pid {a.pid}\n",
                  "inspection names the registered loop, not a process sharing the front-end birth")
        finally:
            sleeper.kill()
            sleeper.wait()
        shapes = (("intact", f"{a.pid}\n"), ("missing", None), ("damaged", "garbage\n"), ("zero", "0\n"),
                  ("double zero", "00\n"), ("dead loop", f"{gone.pid}\n"), ("dead", f"{other.pid}\n"))
        for name, text in shapes:
            for front_birth, held in ((a_birth, True), (earlier(a_birth), False)):
                reset()
                register(gone.pid, earlier(a_birth), a.pid, front_birth)
                if text is None:
                    lock.unlink()
                else:
                    lock.write_text(text)
                records = owner.read_bytes()
                seen = run(b, status)[1]
                rc, out = run(b, cmd)
                if held:
                    check(rc == 1 and (lock.read_text() if lock.exists() else None) == text
                          and owner.read_bytes() == records and f"pid {a.pid}" in out
                          and seen == f"lock: held by live harness pid {a.pid}\n",
                          f"a surviving recorded front-end still blocks reclaim, {name} lock")
                else:
                    check(rc == 0 and lock.read_text() == f"{b.pid}\n" and seen.startswith("lock: stale"),
                          f"a departed recorded front-end allows reclaim, {name} lock")
            reset()
            register(gone.pid, earlier(a_birth), gone.pid, earlier(a_birth))
            side.write_text(f"S1\nanchor={a.pid}\nanchor-start={start(a.pid)}\n")
            if text is None:
                lock.unlink()
            else:
                lock.write_text(text)
            seen = run(b, status)[1]
            rc, out = run(b, cmd)
            check(rc == 1 and (lock.read_text() if lock.exists() else None) == text and f"pid {a.pid}" in out
                  and seen == f"lock: held by live harness pid {a.pid}\n",
                  f"a conflicting live sidecar anchor blocks reclaim, {name} lock")
            # The surviving original keeps the home and repairs the line.
            reset()
            register(a.pid, a_birth, front, birth(front))
            side.write_text(f"S1\nanchor={a.pid}\nanchor-start={start(a.pid)}\n")
            if text is None:
                lock.unlink()
            else:
                lock.write_text(text)
            seen = run(b, status)[1]
            rc_b, _ = run(b, cmd)
            rc_a, _ = run(a, cmd)
            check(seen == f"lock: held by live harness pid {a.pid}\n" and rc_b == 1 and rc_a == 0
                  and lock.read_text() == f"{a.pid}\n",
                  f"the surviving original holds and repairs a {name} lock")
        nested = '"$FM_HOME/claude" --norc --noprofile -c \'CLAUDE_PID=$$ "$B/fm-lock.sh"; exit $?\''
        for name, line, line_birth in (("both registered processes departed", gone.pid, earlier(a_birth)),
                                       ("a surviving shared front-end", front, birth(front))):
            reset()
            register(gone.pid, earlier(a_birth), line, line_birth)
            side.write_text(f"S1\nanchor={a.pid}\nanchor-start={start(a.pid)}\n")
            sidecar, records = side.read_bytes(), owner.read_bytes()
            rc, out = run(a, nested)
            check(rc == 1 and lock.read_text() == f"{line}\n" and side.read_bytes() == sidecar
                  and owner.read_bytes() == records and f"pid {a.pid}" in out,
                  f"a duplicate nested under the live sidecar anchor cannot reclaim, {name}")
            rc, _ = run(a, cmd)
            check(rc == 0 and f"anchor={a.pid}\n" in side.read_text(),
                  f"the live sidecar anchor itself takes over, {name}")
        # Either registration indicator alone is an incomplete publication.
        for kept, dropped in ((".lock-owner", ".lock-format"), (".lock-format", ".lock-owner")):
            for name, text in (("malformed", "garbage\n"), ("zero", "0\n"), ("missing", None),
                               ("dead", f"{gone.pid}\n"), ("intact", f"{a.pid}\n")):
                reset()
                register(a.pid, a_birth, a.pid, a_birth)
                (state / dropped).unlink()
                if text is None:
                    lock.unlink()
                else:
                    lock.write_text(text)
                records = sorted((p.name, p.read_bytes()) for p in state.rglob("*")
                                 if p.is_file() and p.name.split(".")[0] != str(b.pid))
                seen = run(b, status)[1]
                rc, _ = run(b, cmd)
                check(rc == 1 and seen == "lock: unreadable\n"
                      and sorted((p.name, p.read_bytes()) for p in state.rglob("*")
                          if p.is_file() and p.name.split(".")[0] != str(b.pid)) == records,
                      f"only {kept} beside a {name} lock refuses takeover and reads as unreadable")
        reset()
        register(a.pid, earlier(a_birth), a.pid, earlier(a_birth))
        record = state / ".main-sessions" / str(a.pid)
        before = record.read_bytes()
        # Fail only the atomic rename onto the owner record, whatever the user.
        shim = home / "shim"
        shim.mkdir(exist_ok=True)
        (shim / "mv").write_text('#!/bin/bash\nfor last; do :; done\n'
                                 'case "$last" in */.lock-owner) exit 1 ;; esac\nexec "$REAL_MV" "$@"\n')
        (shim / "mv").chmod(0o755)
        owner_before = owner.read_bytes()
        rc, _ = run(a, 'REAL_MV=$(command -v mv) PATH="$FM_HOME/shim:$PATH" ' + cmd)
        rc = rc if owner.read_bytes() == owner_before else -1
        _, ident = run(a, '"$B/fm-lock.sh" status --identity')
        check(rc == 1 and record.read_bytes() == before and f"identity: registered loop {a.pid} " in ident,
              "failed publication restores the registration")
        reset()
        register(a.pid, earlier(a_birth), a.pid, earlier(a_birth))
        side.write_text(f"S1\nanchor={a.pid}\n")
        rc, out = run(b, cmd)
        check(rc == 0 and lock.read_text() == f"{b.pid}\n", "registered reuse beside a sidecar without a start")

        reset()
        register(a.pid, earlier(a_birth), a.pid, earlier(a_birth))
        reused = run(b, status)[1]
        gone = subprocess.Popen(["true"])
        gone.wait()
        reset()
        register(gone.pid, earlier(a_birth), front, birth(front))
        departed = run(b, status)[1]
        reset()
        register(a.pid, a_birth, a.pid, a_birth)
        live = run(b, status)[1]
        check(reused.startswith("lock: stale") and departed == f"lock: held by live harness pid {front}\n"
              and live == f"lock: held by live harness pid {a.pid}\n", "inspection checks the registered incarnation")

        for name, text in (("missing", None), ("damaged", "garbage\n")):
            reset()
            register(a.pid, a_birth, front, birth(front))
            (state / ".lease-t1").write_text(f"main\t{front}\t{int(time.time())}\n")
            if text is None:
                lock.unlink()
            else:
                lock.write_text(text)
            rc, out = run(a, cmd)
            held = run(a, '"$B/fm-lease.sh" check t1')[1].split()
            check(rc == 0 and lock.read_text() == f"{a.pid}\n" and held[:2] == ["main", str(a.pid)],
                  f"{name} lock repair moves the front-end lease")

        reset()
        acquired = subprocess.run([bin_dir / "fm-lock.sh"], env=env, capture_output=True, text=True)
        records = (lock.read_bytes(), owner.read_bytes())
        restart = "restart it as an ordinary foreground session"
        attempts = [run(a, f"CLAUDE_PID={front} " + cmd), run(b, "env -u CLAUDE_PID " + cmd)]
        attempts += [run(p, cmd) for p in (b, a)]
        check(acquired.returncode == 0 and all(rc != 0 and restart in out for rc, out in attempts)
              and (lock.read_bytes(), owner.read_bytes()) == records and not side.exists(),
              "background loop under the registered front-end stays read-only")
        again = subprocess.run([bin_dir / "fm-lock.sh"], env=env, capture_output=True, text=True)
        check(again.returncode == 0 and lock.read_text() == f"{front}\n", "registered foreground session still confirms")

        # A legacy original loop on a shared front-end, and a second loop
        # started beneath it: with its own pid or the inherited original pid
        # the nested loop is not the recorded loop and owns nothing.
        reset()
        lock.write_text(f"{front}\n")
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={start(a.pid)}\n")
        sidecar = side.read_bytes()
        nested = '"$FM_HOME/claude" --norc --noprofile -c \'{}; exit $?\''
        self_rc, _ = run(a, nested.format('CLAUDE_PID=$$ "$B/fm-lock.sh"'))
        inherited_rc, _ = run(a, nested.format('"$B/fm-lock.sh"'))
        nested_owned, _ = run(a, nested.format('CLAUDE_PID=$$; . "$B/fm-session-lock-lib.sh"; '
                                               'fm_session_lock_owned_by_self "$FM_HOME/state"'))
        original_owned, _ = run(a, 'bash -c \'. "$B/fm-session-lock-lib.sh"; fm_session_lock_owned_by_self "$FM_HOME/state"\'')
        check([self_rc, inherited_rc, nested_owned, original_owned] == [1, 1, 1, 0]
              and lock.read_text() == f"{front}\n" and side.read_bytes() == sidecar and not owner.exists(),
              "nested duplicate under a legacy original owns nothing")

        # A launcher refused over its live recorded child leaves that child owner.
        reset()
        lock.write_text(f"{front}\n")
        sid = run(a, 'echo "$CLAUDE_CODE_SESSION_ID"')[1].strip()
        side.write_text(f"{sid}\nanchor={a.pid}\nanchor-start={start(a.pid)}\n")
        refused = subprocess.run([bin_dir / "fm-lock.sh"], env=env, capture_output=True, text=True)
        owned_rc, _ = run(a, 'bash -c \'. "$B/fm-session-lock-lib.sh"; fm_session_lock_owned_by_self "$FM_HOME/state"\'')
        rc, _ = run(a, cmd)
        again, _ = run(a, cmd)
        check(refused.returncode == 1 and owned_rc == 0 and rc == 0 and again == 0
              and owner.exists() and owner.read_text().split("\t")[2] == str(a.pid)
              and not (state / ".main-sessions" / f"{a.pid}.background").exists(),
              "refused legacy launcher leaves its live recorded child owner")

        # The legacy front-end exits while the original loop survives.
        reset()
        gone = subprocess.Popen(["true"])
        gone.wait()
        lock.write_text(f"{gone.pid}\n")
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={start(a.pid)}\n")
        sidecar = side.read_bytes()
        reader = 'CLAUDE_PID=$$; . "$B/fm-session-lock-lib.sh"; fm_session_lock_{} "$FM_HOME/state"'
        nested_rc, _ = run(a, nested.format('CLAUDE_PID=$$ "$B/fm-lock.sh"'))
        nested_owned, _ = run(a, nested.format(reader.format("owned_by_self")))
        nested_live, _ = run(a, nested.format(reader.format("foreign_owner_live")))
        check([nested_rc, nested_owned, nested_live] == [1, 1, 0] and lock.read_text() == f"{gone.pid}\n"
              and side.read_bytes() == sidecar and not owner.exists(),
              "nested duplicate cannot reclaim after the legacy front-end exits")
        rc, _ = run(a, cmd)
        check(rc == 0 and lock.read_text() == f"{a.pid}\n", "the surviving original reclaims after its front-end exits")

        # An interrupted pre-upgrade pid write leaves an empty legacy lock.
        reset()
        lock.write_text("")
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={start(a.pid)}\n")
        sidecar = side.read_bytes()
        rc_b, out_b = run(b, cmd)
        live_b, _ = run(b, 'bash -c \'. "$B/fm-session-lock-lib.sh"; fm_session_lock_foreign_owner_live "$FM_HOME/state"\'')
        check(rc_b == 1 and live_b == 0 and lock.read_text() == "" and side.read_bytes() == sidecar
              and not owner.exists(), "damaged legacy lock keeps its surviving anchor")
        rc_a, _ = run(a, cmd)
        check(rc_a == 0 and lock.read_text() == f"{a.pid}\n", "the surviving anchor repairs its damaged legacy lock")
        reset()
        lock.write_text("")
        side.write_text(f"S1\nanchor={gone.pid}\nanchor-start={start(a.pid)}\n")
        rc_b, _ = run(b, cmd)
        check(rc_b == 0 and lock.read_text() == f"{b.pid}\n", "damaged legacy lock without a surviving anchor is reclaimed")

        # A missing legacy lock beside a surviving anchor is held, not free.
        live = 'bash -c \'. "$B/fm-session-lock-lib.sh"; fm_session_lock_foreign_owner_live "$FM_HOME/state"\''
        reset()
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={start(a.pid)}\n")
        held = run(b, '"$B/fm-lock.sh" status')[1]
        check(run(b, live)[0] == 0 and held == f"lock: held by live harness pid {a.pid}\n" and not lock.exists(),
              "missing legacy lock keeps its surviving anchor")
        side.write_text(f"S1\nanchor={gone.pid}\nanchor-start={start(a.pid)}\n")
        check(run(b, live)[0] == 1 and run(b, '"$B/fm-lock.sh" status')[1] == "lock: free\n",
              "missing legacy lock without a surviving anchor is free")
        # A legacy sidecar that records only the session id names no anchor.
        for name, text in (("missing", None), ("damaged", "garbage\n")):
            reset()
            if text is not None:
                lock.write_text(text)
            side.write_text("S1\n")
            rc, out = run(b, cmd)
            check(rc == 0 and lock.read_text() == f"{b.pid}\n", f"{name} legacy lock beside an id-only sidecar is reclaimed")

        # ps fails for chosen processes: every read of a process whose
        # arguments contain FAIL_ARGS, or with FAIL_AFTER_FIRST every read
        # after the first.
        pshim = home / "pshim"
        pshim.mkdir(exist_ok=True)
        (pshim / "ps").write_text(
            '#!/bin/bash\nif [[ " $* " == *" comm= "* ]]; then\n  target=${@: -1}\n'
            '  case "$("$REAL_PS" -o args= -p "$target" 2>/dev/null)" in\n    *"$FAIL_ARGS"*)\n'
            '      if [ -z "${FAIL_AFTER_FIRST:-}" ] || [ -e "$FM_HOME/seen-$target" ]; then exit 1; fi\n'
            '      : > "$FM_HOME/seen-$target" ;;\n  esac\nfi\nexec "$REAL_PS" "$@"\n')
        (pshim / "ps").chmod(0o755)
        shimmed = 'REAL_PS=$(command -v ps) PATH="$FM_HOME/pshim:$PATH" '
        (home / "engine.sh").write_text('#!/bin/bash\nunset CLAUDE_PID\n'
                                        '"$FM_HOME/claude" --norc --noprofile -c \'"$B/fm-lock.sh"; exit $?\'\nexit $?\n')
        # A Claude process whose launcher cannot be read is no direct engine.
        reset()
        rc, out = run(b, shimmed + 'FAIL_ARGS=engine.sh bash "$FM_HOME/engine.sh"')
        check(rc == 1 and not lock.exists() and not owner.exists(), "truncated walk is no direct engine")
        reset()
        rc, out = run(b, 'bash "$FM_HOME/engine.sh"')
        check(rc == 0 and lock.exists(), "a complete singleton direct engine still acquires")

        # A failed later probe cannot bypass the surviving registered loop.
        reset()
        register(a.pid, a_birth, gone.pid, earlier(a_birth))
        for f in home.glob("seen-*"):
            f.unlink()
        rc, out = run(b, shimmed + 'FAIL_ARGS=fm-lock.sh FAIL_AFTER_FIRST=1 ' + cmd)
        check(rc == 1 and lock.read_text() == f"{gone.pid}\n" and f"pid {a.pid}" in out,
              "acquisition decides on its one classified snapshot")

        for variant in ("inherited", "none", "self", "truncated"):
            first_sight(variant)

        # A front-end that exited unreaped is no longer the published line.
        reset()
        z = loop()
        register(a.pid, a_birth, z.pid, birth(z.pid))
        z.stdin.close()
        assert os.read(z.stdout.fileno(), 1) == b""
        zombie = "Z" in subprocess.check_output(["ps", "-p", str(z.pid), "-o", "stat="], text=True)
        held = run(b, '"$B/fm-lock.sh" status')[1]
        rc, out = run(a, cmd)
        check(zombie and held == f"lock: held by live harness pid {a.pid}\n"
              and rc == 0 and lock.read_text() == f"{a.pid}\n", "zombie front-end is not the published line")
        z.wait()

        reset()
        gone = subprocess.Popen(["true"])
        gone.wait()
        register(a.pid, a_birth, gone.pid, earlier(a_birth))
        rc, out = run(a, cmd)
        check(rc == 0 and lock.read_text() == f"{a.pid}\n" and run(b, cmd)[0] == 1,
              "surviving loop reanchors off a departed front-end")
        a.stdin.close()
        assert os.read(a.stdout.fileno(), 1) == b""
        assert "Z" in subprocess.check_output(["ps", "-p", str(a.pid), "-o", "stat="], text=True)
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={a_start}\n")
        check(run(b, cmd)[0] == 0, "unreaped original")
    finally:
        for p in a, b:
            p.stdin.close()
            p.wait()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=sys.argv[1]) as tmp:
        home = Path(tmp) / "main"
        home.mkdir()
        state = home / "state"
        env = make_home(home)
        front = os.getpid()
        exercise()
        if failures:
            sys.exit(1)
