# Working in this repo

The owner has no Mac. The only way to try a change on the iPhone is TestFlight, so the workflow is built
around that. Full description: "How changes ship" in README.md.

- Don't push to `main`: every change goes through a pull request so the owner can try it on the phone
  first. Commit on your session branch and push it.
- **Open a pull request as soon as the first commit is pushed** (title = what changes, in plain words).
  That's what builds the change and puts it on TestFlight. The owner has asked for this, so it counts as
  being asked to open a pull request. One pull request per change; keep pushing fixes to the same one.
- After a push, say that the build will be on TestFlight in roughly 15–25 minutes (CI, then Apple's
  processing), and what to try on the phone.
- **Merge only when the owner says it works on the phone.** Use a merge commit, not squash or rebase.
  If `main` moved on in the meantime, merge `main` into the branch first, let it build, and ask again if
  anything non-trivial changed.
- Documentation-only changes (`*.md`, `docs/`) don't build. They still go through a pull request, and can be
  merged without a phone test.
- `.github/scripts/` (`asc-key.sh`, `build-number.sh`, `testflight-notes.py`) is shared with the owner's
  other app repo (pmiquelm/quiosc). Keep the copies identical: change both or neither.
- `docs/AlgorithmEvolution.md`: the Commit column takes the commit id as it is on the branch; merge commits keep it valid on `main`.
- **Changes to `BaseballCam/Director/` need a bench run** before they merge: commit, run `Tools/Bench/run.sh`
  on the Mac with the clips, commit the updated `docs/TestResults.md`. CI (`test-ledger.yml`) fails the pull
  request otherwise. See `Tools/Bench/README.md`.
