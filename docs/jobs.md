# The job file

A merged fix is on disk, but a launchd job that is still running keeps the old code until something restarts it. The job file tells Pierless which job loads which code, so it can restart only the jobs a merge changed.

The file is `.pierless/jobs.json` in your repository. Pierless reads it from the checkout it just pulled. [jobs.schema.json](jobs.schema.json) is its schema; point an editor at it with a `$schema` field.

Today Pierless checks the file on every deploy, and `pierless plan` shows what it would do to each job. The step that restarts the jobs is not built yet: `restart`, `drain` and `proof` below describe what that step will do.

## Fields

Each entry of `jobs` is one launchd job:

- `label`: the launchd label of the job. A label appears once in the file.
- `paths`: the folders, files or globs the job loads, relative to the repository root. A change under any of them restarts the job. A `*` in a glob also matches across folders. A path that starts with `/` or `~`, or holds a `..` step, is refused.
- `mode`: `restart` ends the job and starts it now. `drain` sends a signal and lets the job finish its work first.
- `drain`: for `mode: drain` only. `signal` is the signal name (such as `TERM` or `USR2`), and `seconds` is the longest time the job may take to finish.
- `proof`: how Pierless reads the commit the job runs. Give `file`, a file the job writes its commit to, or `command`, a command that prints it. `seconds` is the longest wait for the new commit to show.
- `off`: optional. `true` means Pierless never restarts this job.

## Example

A made-up repository with a web server, a queue worker that must finish its current task, and a nightly report that is switched off for now:

```json
{
  "$schema": "https://raw.githubusercontent.com/oficiallyAkshay/pierless/main/docs/jobs.schema.json",
  "jobs": [
    {
      "label": "com.example.web",
      "paths": ["web", "shared/*.sh"],
      "mode": "restart",
      "proof": { "file": "run/web.commit", "seconds": 30 }
    },
    {
      "label": "com.example.queue",
      "paths": ["queue", "shared/*.sh"],
      "mode": "drain",
      "drain": { "signal": "TERM", "seconds": 600 },
      "proof": { "command": "queue/bin/version", "seconds": 660 }
    },
    {
      "label": "com.example.report",
      "paths": ["report"],
      "mode": "restart",
      "proof": { "file": "run/report.commit", "seconds": 30 },
      "off": true
    }
  ]
}
```

## When the file is wrong

A repository with no job file deploys as before. A job file that is wrong stops the deploy right after the pull, before any hook, reload or restart. The deploy exits 64 and logs the reason with the job it is about, for example:

```text
pierless: .pierless/jobs.json refused — job 2 (com.example.queue): mode drain needs drain.signal
```

Pierless refuses a file that is not valid JSON, names an unknown field, repeats a label, has a path that leaves the repository, or has `mode: drain` with no signal. Fix the file and merge again: every later deploy tries again until the file passes.

To read the file in your checkout yourself, run `bin/jobs.sh check <checkout>`. It prints one line per job, or the reason the file is refused.

## Plan

`bin/pierless plan <old commit> <new commit>` prints what a deploy between the two commits would do to each job, one line each. It changes nothing. It reads the checkout named by `PIERLESS_REPO`, or the current folder:

```text
com.example.web: restart
com.example.queue: drain (TERM, up to 600s)
com.example.report: leave: off in the file
```

A job whose paths hold no changed file prints `leave: no change under its paths`. To keep a job from restarting on one Mac without a change to the file, name its label in `PIERLESS_JOBS_OFF` (space-separated, or `all`); the plan prints `leave: switched off` for it.
