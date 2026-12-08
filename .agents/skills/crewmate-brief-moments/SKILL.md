---
name: crewmate-brief-moments
description: >-
  Load a file from this skill only when a firstmate ship or scout brief line points at it, at the moment that line names; it holds brief rules a worker needs only at one moment.
user-invocable: false
metadata:
  internal: true
---

# Crewmate brief moments

A ship or scout brief carries every rule a worker needs from the start inline.
A rule a worker needs only at one moment lives in `references/` here, and the brief keeps one line naming the moment and the file to read then.
Read a file only when its brief line says to, and follow it as part of your brief.
Where a file says "your brief", it means the brief that pointed you here, whose task-specific values (paths, task id, forge) apply.

- `references/shared-infrastructure.md` - the full rule against administering the no-mistakes daemon and the worktree pool, read before reporting the pipeline blocked or asking for another checkout.
- `references/ask-user-escalation.md` - how to escalate a no-mistakes ask-user gate.
- `references/no-mistakes-driving.md` - how to drive a no-mistakes run and what `--intent` may carry, with `references/no-mistakes-drive-background.md` or `references/no-mistakes-drive-foreground.md` for waiting on a drive call.
- `references/no-mistakes-ci-green.md` - what to do when a no-mistakes run reports CI green on its PR.
- `references/lavish-review.md` - the Lavish review loop for a scout's visual deliverable.
- `references/scout-completion.md` - the completion gate a scout passes before reporting done.
- `references/project-memory.md` - the bound on editing a project's `AGENTS.md` or `CLAUDE.md`.

`bin/fm-brief.sh` and `bin/fm-dod-lib.sh` own which brief carries which pointer.
