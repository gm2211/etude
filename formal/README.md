# Formal models

Run `./formal/specify guide` from the project root for current usage.

## Gate run records

Every `./formal/specify gate` run records its result as a Git note under `refs/notes/specify-gate`,
and `formal/specify.json` sets `gate.pushRecords`, so runs are shared through `origin`. In CI the
`formal` job grants `contents: write` only so the reusable workflow's `records` job can push those
notes; the job that runs the gate keeps a read-only token.

To have `git fetch` bring the notes in without overwriting unpushed ones, run this once per clone:

```sh
git config --add remote.origin.fetch '+refs/notes/specify-gate*:refs/notes/remotes/origin/specify-gate*'
```

`./formal/specify gate-stats` reports pass rates and timings from the notes.
