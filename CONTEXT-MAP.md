# Context map

Ownership and dependency boundaries for modules whose split is not obvious
from their names. Update the matching section when a module is added, moved
or split. [docs/scripts.md](docs/scripts.md) remains the per-script index.

## Session lock

The main-session lock decides which model loop owns a firstmate home.

| Module | Owns | Depends on | Sourced or run by |
|---|---|---|---|
| `bin/fm-lock.sh` | The only writer of `state/.lock`, `state/.lock-session`, `state/.lock-owner`, `state/.lock-format`, `state/.main-sessions/<pid>` registrations, `state/.lock-pending` and the `state/.lock-recover` grant; acquisition, publication with rollback, re-anchoring, `status`, `identify` and `recover` | `fm-session-lock-lib.sh` | `fm-session-start.sh`, operators |
| `bin/fm-session-lock-lib.sh` | The public entry point: harness identity, the ancestry walk, the trusted session id, the shared pid verdict, and the predicates callers use (`fm_session_lock_owned_by_self`, `fm_session_lock_foreign_owner_live`, inspection) | `fm-cursor-lib.sh`, `fm-omp-process-lib.sh`, `fm-wake-lib.sh`; sources the two libraries below | Every hook, guard and fleet script that checks ownership, including `fm-busy-event.sh` for secondmate lifecycle writes |
| `bin/fm-session-lock-main-lib.sh` | Readers of registered main-session records: process birth, the published owner and its registration, departure of a registered incarnation, durable `<pid>.background` classification (written here, and only under the established owner's loop), and damaged lock lines | Identity and ancestry from `fm-session-lock-lib.sh`; `fm-procinfo.py` when `ps` cannot execute | `fm-session-lock-lib.sh` only |
| `bin/fm-session-lock-decision-lib.sh` | Sidecar records, model-loop anchor classification, the one ownership decision and read-only lock inspection | Identity from `fm-session-lock-lib.sh`, records from `fm-session-lock-main-lib.sh` | `fm-session-lock-lib.sh` only |
| `bin/fm-lease-lib.sh` | Fleet write admission, service and worker scope, task lease and branch partition | `fm-session-lock-lib.sh` for the shared ownership verdict | Fleet commands including steering, landing, PR scans, promotion, wake drain and lease mutation |
| `bin/fm-procinfo.py` | ps-free process facts on macOS (ppid, comm, args, `--lstart` birth) | macOS kernel syscalls | `fm-session-lock-lib.sh`, `fm-session-lock-main-lib.sh` |

Rules that hold across these modules:

- Only `bin/fm-lock.sh` writes the lock records; the libraries read them,
  except the background classification marker.
- Callers source `bin/fm-session-lock-lib.sh` and never the two inner
  libraries directly; the inner libraries have no side effects on source.
- The ownership decision lives once, in `fm-session-lock-decision-lib.sh`;
  acquisition, hooks, lifecycle writers and inspection all consume it.
- A registration that never became the published owner carries no authority:
  it neither owns the home nor classifies a descendant as a background loop.

## Merge approval

The captain's recorded yes is asked of crew once, right before a forge merge.

| Module | Owns | Depends on | Sourced or run by |
|---|---|---|---|
| `bin/fm-merge-approval-lib.sh` | Naming the one `projects/` entry a pull request's repository belongs to, or the fixed project `firstmate` when only the running firstmate checkout matches, the single `crew approval check` call with its fixed limit, the recognition of a crew without that command, and every approval refusal | `fm-role-lib.sh` for remote identity, `fm-timeout-lib.sh` for the limit, `crew` on `PATH` | `fm-pr-merge.sh` only, which owns the `--kind` and `--shown` options and the verified head |
| `tests/fm-merge-approval.test.sh` | Approval behavior through the real `bin/fm-pr-merge.sh` on GitHub, GitLab and Forgejo, with its own forge and crew stand-ins | `tests/lib.sh`, `bin/fm-pr-merge.sh`, `bin/fm-pr-check.sh` for adoption | The test runner |

## Session ownership tests

| Module | Owns | Depends on | Sourced or run by |
|---|---|---|---|
| `tests/session-owner.py` | Process-level ownership controls against the real `bin/fm-lock.sh` and libraries, and the fixture helpers (`make_home`, `loop`, `run`, `check`, `birth`, `start`, `malformed_births`) | `bin/fm-lock.sh`, `bin/fm-session-lock-lib.sh` | `tests/fm-session-lock-twin.test.sh` |
| `tests/session_owner_background.py` | Background-loop classification controls: a reparented loop first seen with each pid form stays a non-owner, and a foreground session still acquires | The helpers of the module above, passed in | `tests/session-owner.py` only |

## Busy-state adapter tests

| Module | Owns | Depends on | Sourced or run by |
|---|---|---|---|
| `tests/fm-busy-adapter-wiring.test.sh` | Generated adapter wiring against the real spawn, busy writer and classifier, and the spawn and `drive_*` helpers that load each generated artifact | `tests/fixtures.sh`, `bin/fm-busy-lib.sh` | The test runner |
| `tests/busy-secondmate-ownership-helpers.sh` | Secondmate lifecycle ownership controls: each generated writer refused under a different live child-home holder and applied for the owner, including Pi stream progress and close against one accepted request | The suite above's spawn and `drive_*` helpers | `tests/fm-busy-adapter-wiring.test.sh` only |
