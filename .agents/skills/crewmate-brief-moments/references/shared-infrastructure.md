# Shared infrastructure

Never administer infrastructure that every lane shares. Two things are shared:

- The `no-mistakes` daemon - one instance serving every lane/home, so stopping, restarting, or updating it kills other lanes' in-flight pipeline runs; only firstmate manages the daemon.
  Before you append `blocked:` about the pipeline, run `no-mistakes daemon status` and `no-mistakes axi status`.
  If the daemon socket refuses connections or is missing, append `blocked [at=<epoch>]: {the daemon error}` and stop even when the local run record still says running or fixing, because that record can be stale after the daemon exits.
  A run record failed with a daemon error is also a real block.
  Only after ruling out socket refusal, if the run is still running or fixing, reattach and keep going.
  A drive-call error, timeout, slow read, or generic unreachability is NOT a daemon error: the daemon accepts `respond` immediately and runs the round in the background, so a killed or timed-out call was only waiting for a read while the run kept working.
- The worktree pool your own worktree came from, and the repository every lane's worktree shares.
  Never create, remove, return, prune, move, or reassign a worktree or pool slot, and never write into a sibling slot's directory.
  Your brief's rule about where you may write does not cover this: removing a worktree is administration rather than an edit outside your directory, and it lands on lanes that are running right now.
  The act is the rule and commands are only examples of it - `treehouse` get/return/remove/prune, the equivalent operations on any other worktree provider or runtime backend, and `git worktree add|remove|move|prune`.
  A slot that looks unused is not evidence that it is free, and returning your own worktree is firstmate's job at cleanup, not yours.

If you genuinely need a second checkout, another slot, or the daemon touched, append `blocked [at=<epoch>]: {what you need}` and stop; firstmate arranges it.
