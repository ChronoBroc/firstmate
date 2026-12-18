"""Exercise the actual fleet entry points from two independent process trees."""
import os
from pathlib import Path
import shlex
import subprocess
import sys

home = Path(sys.argv[1]).resolve()
bin_dir = Path(__file__).resolve().parents[1] / "bin"
state = home / "state"
state.mkdir()
(home / "claude").symlink_to("/bin/bash")
env = dict(PATH=os.environ["PATH"], HOME=str(home), FM_HOME=str(home),
           FM_ROOT_OVERRIDE=str(home), FM_GATE_REFUSE_BYPASS="0")
sessions = []


def invoke(proc, command, expected=0, prefix=""):
    script, *args = shlex.split(command)
    line = " ".join(shlex.quote(str(s)) for s in [bin_dir / ("fm-" + script + ".sh"), *args])
    proc.stdin.write(prefix + " " + line + '; echo "EXIT=$?"\n')
    proc.stdin.flush()
    output = ""
    for row in proc.stdout:
        if row.startswith("EXIT="):
            if expected is None:
                assert int(row[5:]) != 7, (command, row, output)
                return output
            assert int(row[5:]) == expected, (command, row, output)
            if expected == 7:
                assert "read-only" in output and "reacquire" in output, output
            return output
        output += row
    raise AssertionError(output)


def session():
    p = subprocess.Popen([home / "claude", "--noprofile", "--norc"],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, text=True, env=env, cwd=home)
    sessions.append(p)
    return p


def stop(p):
    if p.poll() is None:
        p.stdin.close()
        p.wait(timeout=10)


def snapshot():
    return {f.relative_to(state): f.read_bytes() for f in state.rglob("*") if f.is_file()}


try:
    a, b = session(), session()
    invoke(a, "lock")
    invoke(a, "lease claim original")
    invoke(b, "lease sweep", 7)
    invoke(b, "lock", 1)
    # Model a displacement without racing acquisitions. Keep A's registration.
    for name in (".lock", ".lock-owner", ".lock-format", ".lock-session"):
        if (state / name).exists():
            (state / name).rename(home / name)
    invoke(b, "lock", prefix="CLAUDE_PID=$$ CLAUDE_CODE_SESSION_ID=initial")
    invoke(b, "lock", prefix="CLAUDE_PID=$$ CLAUDE_CODE_SESSION_ID=cleared")
    assert (state / ".lock-session").read_text().splitlines()[0] == "cleared"
    invoke(a, "lock", 1)
    invoke(b, "lease claim live")
    child = home / "background"
    child.write_text('"$@"\nexit $?\n')
    invoke(b, "lease claim spare", 7, 'CLAUDE_PID=$$ "$FM_HOME/claude" "$FM_HOME/background"')
    assert not (state / ".lease-spare").exists()
    assert list((state / ".main-sessions").glob("*.background"))
    print("# a background model loop cannot act under the registered owner")
    invoke(b, "lease sweep", 7, "FM_STATE_OVERRIDE=$FM_HOME/other")
    assert not (home / "other").exists()
    ps = home / "ps"
    ps.write_text("#!/bin/sh\nexit 1\n")
    ps.chmod(0o700)
    invoke(b, "lease sweep", 7, "PATH=$FM_HOME:$PATH")
    invoke(a, "lease sweep", 7, "PATH=$FM_HOME:$PATH")
    registry = state / ".main-sessions" / str(b.pid)
    registry.rename(home / "saved")
    invoke(b, "lease sweep", 7)
    (home / "saved").rename(registry)
    print("# unreadable process, missing registration and wrong home refuse")
    for service, cmd in [("fm-watch.sh", "pr-check scan"), ("fm-supervise-daemon.sh", "wake-drain")]:
        wrapper = home / service
        wrapper.write_text('export FM_FLEET_SERVICE_PID=$$ FM_FLEET_SERVICE_STATE="$FM_HOME/state"\n'
                           '"$@"\nexit $?\n')
        invoke(a, cmd, prefix='bash "$FM_HOME/' + service + '"')
    print("# watcher and daemon provenance survives a harness ancestor")
    for cmd in ["spawn --relaunch demo", "control demo interrupt", "send demo message"]:
        out = invoke(a, cmd, None, 'bash "$FM_HOME/fm-watch.sh"')
        assert "read-only" not in out, (cmd, out)
        invoke(a, cmd, 7, 'bash "$FM_HOME/fm-supervise-daemon.sh"')
    print("# watcher recovery, idle stop and reconcile keep their provenance; the daemon's does not extend")
    ssh = home / "ssh"
    ssh.write_text('#!/bin/sh\ntouch "$FM_HOME/ssh-called"\nexit 0\n')
    ssh.chmod(0o700)
    (state / "remote.meta").write_text("kind=secondmate\nremote_host=elsewhere\nharness=claude\n")
    for prefix in ["", 'bash "$FM_HOME/fm-watch.sh"']:
        invoke(a, "remote-secondmate-relaunch remote codex default default", 7,
               "FM_SSH_BIN=$FM_HOME/ssh " + prefix)
    assert not (home / "ssh-called").exists()
    assert (state / "remote.meta").read_text() == "kind=secondmate\nremote_host=elsewhere\nharness=claude\n"
    (state / "remote.meta").unlink()
    print("# a displaced primary cannot relaunch a remote secondmate")
    (state / ".lease-stale").write_text("main\t999999999\t1\n")
    before = snapshot()
    for command in [
        "lease claim collision", "lease release live", "lease release-actor --actor main",
        "lease sweep", "pr-check scan", "pr-check demo invalid", "promote demo",
        "send tmux:missing message", "spawn --relaunch demo", "spawn demo",
        "control demo interrupt", "teardown demo", "approval-failover apply demo",
        "merge-local demo", "pr-merge demo invalid", "wake-drain",
        "wake-drain --ack-through 1 --recovery-generation generation",
    ]:
        invoke(a, command, 7, "FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=" + str(b.pid))
        assert snapshot() == before, command
    invoke(a, "lease check live")
    invoke(a, "lease claim branch --actor branch", prefix="FM_SUPERVISION_ACTOR=branch")
    invoke(a, "pr-check scan", prefix="FM_TASK_ID=demo FM_TASK_INBOX=$FM_HOME/state/demo.inbox")
    invoke(a, "pr-check scan", 7, "FM_PR_CHECK_SCAN=1")
    invoke(a, "wake-drain", 7, "FM_WAKE_DRAIN_AUDIENCE=daemon")
    print("# displaced, ID-less caller, re-key, exempt actors and read-only inspection")
    (state / ".lock").unlink()
    invoke(a, "lease claim missing", 7)
    invoke(b, "lease claim missing", 7)
    invoke(b, "lock")
    (state / ".lock-pending").mkdir()
    invoke(b, "lease sweep", 7)
    (state / ".lock-pending").rmdir()
    stop(b)
    invoke(a, "lease release live", 7)
    invoke(a, "lock")
    invoke(a, "lease claim repaired")
    assert (state / ".lease-repaired").read_text().split()[1] == str(a.pid)
    print("# missing, pending, dead replacement and explicit reacquisition")
finally:
    for session_process in sessions:
        stop(session_process)
