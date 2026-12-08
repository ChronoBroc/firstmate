# Reporting done after no-mistakes reports CI green

Read this after you have read the PR back from the forge as your brief's Definition of done says.
A draft cannot be merged, so a done report on one leaves the merge unasked.
Once the PR is confirmed not a draft, append `done [at=<epoch>]: PR {url} checks green` and stop. You are finished.
That CI-ready `done:` is accepted only when this copy's HEAD - your latest commit - is one the /no-mistakes run pushed, so commit nothing after the run; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append `paused [at=<epoch>]: {why the draft is held}` instead of done.
