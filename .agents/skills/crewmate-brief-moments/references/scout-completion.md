# Scout completion gate

Before reporting done, read and follow the `captain-hold-lifecycle` skill (`.agents/skills/captain-hold-lifecycle/SKILL.md` in the same firstmate code root as this file) and pass its shared completion gate for the report and any visual review.
Only when the reviewed inventory is empty, run the `fm-captain-hold.sh complete <task-id> --none` attestation command your brief's Definition of done spells out.
This exception permits only that command, not direct metadata edits, another task, or any backlog write.
If any captain call remains, ask firstmate to register the inventory and attest completion before you report done.
If the command refuses, report the refusal to firstmate and stop rather than bypassing the completion gate.
