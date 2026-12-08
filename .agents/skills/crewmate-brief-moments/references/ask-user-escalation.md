# Escalating a no-mistakes ask-user gate

For a no-mistakes ask-user gate specifically, escalate all ask-user findings as one event plus one snapshot file, using that same shape even when the gate holds only a single ask-user finding: write only the ask-user findings, verbatim and unparaphrased (id, severity, file, line, description, authority), to the snapshot file your brief names (`nm-<run>-findings.txt` in your task's data directory), then report the gate with
`needs-decision [at=<epoch>] [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,... file=<that snapshot file's full path>`
naming every ask-user finding id from that gate.
The status line only points at the file; it never restates or summarizes a finding's content.
Then stop: ask-user findings are never yours to answer, and `no-mistakes-driving.md` beside this file says how the decision comes back.
