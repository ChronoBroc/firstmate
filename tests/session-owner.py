"""Process-level controls for fm-session-lock-twin.test.sh."""
import os
import pathlib
import pty
import select
import shutil
import subprocess
import sys
import tempfile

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


def loop():
    p = subprocess.Popen([home / "claude", "--norc", "--noprofile"],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, text=True, env=env)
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
        args = [str(bin_dir / "fm-lock.sh"), "recover", "--loop", str(pid), "--start", start(pid)]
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
        for path in state.glob(".*"):
            if path.is_dir():
                shutil.rmtree(path)
            else:
                path.unlink()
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
        for event in ("user-prompt-submit", "stop-failure", "session-end", "progress"):
            action = "progress" if event == "progress" else "apply"
            args = f" busy --source claude-hook --event {event}" if action == "apply" else ""
            call = f'{busy} {action} "$FM_HOME/parent" child{args} --gen {gen.strip()}'
            before = {p.name: p.read_bytes() for p in parent.iterdir()}
            rc, _ = run(b, call)
            check(rc == 1 and before == {p.name: p.read_bytes() for p in parent.iterdir()}, "refused " + event)
            assert run(a, call)[0] == 0
        ps = home / "ps"
        ps.write_text('#!/bin/bash\nif [[ -d "$FM_HOME/state/.lock.acquire" && "$*" == *"lstart="* && "$*" == *"$CLAUDE_PID"* ]]; then\n'
                      '  mkdir "$FM_HOME/stamp" 2>/dev/null || exit 1\nfi\nexec "$REAL_PS" "$@"\n')
        ps.chmod(0o755)
        fake = "old-start"
        side.write_text(f"S1\nanchor={a.pid}\nanchor-start={fake}\n")
        rc, out = run(a, 'REAL_PS=$(command -v ps) PATH="$FM_HOME:$PATH" FM_PROC_ROOT_OVERRIDE=/nonexistent ' + cmd)
        check(rc == 0 and fake not in side.read_text() and (home / "stamp").exists(), "disproved birth never republished")
        for path in state.glob(".*"):
            if path.is_dir():
                shutil.rmtree(path)
            else:
                path.unlink()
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
            check(run(b, call)[0] == 1 and run(a, call)[0] == 0, "registered progress after clear")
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
        home = Path(tmp)
        state = home / "state"
        state.mkdir()
        (home / "AGENTS.md").touch()
        (home / ".fm-secondmate-home").write_text("child\n")
        (home / "bin").symlink_to(bin_dir)
        (home / "claude").symlink_to("/bin/bash")
        env = dict(HOME=tmp, FM_HOME=tmp, FM_ROOT_OVERRIDE=tmp, B=str(bin_dir),
                   FM_GATE_REFUSE_BYPASS="0", PATH=os.environ["PATH"])
        front = os.getpid()
        exercise()
        if failures:
            sys.exit(1)
