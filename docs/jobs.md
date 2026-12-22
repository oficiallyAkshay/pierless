# The job file

A merged fix is on disk, but a launchd job that is still running keeps the old code until something restarts it. The job file tells Pierless which job loads which code, so it can restart only the jobs a merge changed.

The file is `.pierless/jobs.json` in your repository. Pierless reads it from the checkout it just pulled. [jobs.schema.json](jobs.schema.json) is its schema; point an editor at it with a `$schema` field.

Pierless checks the file on every deploy, and after the pull and its hooks it restarts the jobs in `restart` mode whose code changed and sends the jobs in `drain` mode their signal. Then it waits for each restarted job to prove that it runs the new commit. `pierless plan` shows what a deploy would do to each job.

## Start in five minutes

You need a repository that Pierless already deploys, and one or more launchd jobs that run code from its checkout. The names below are made up: put your own labels and folders in their place. A test (`tests/jobs.test.sh`, "quick start") runs these steps.

1. **Write the file.** Add `.pierless/jobs.json` with one entry for each job:

   ```text
   {
     "undo": true,
     "jobs": [
       {"label": "com.example.app", "paths": ["app"], "mode": "restart",
        "proof": {"file": "run/app.commit", "seconds": 30}},
       {"label": "com.example.worker", "paths": ["worker"], "mode": "drain",
        "drain": {"signal": "TERM", "seconds": 600}}
     ]
   }
   ```

2. **Pick a mode for each job.** `restart` ends the job and starts it again at once: use it for a server or a loop that can stop at any time. `drain` sends a signal and lets the job finish its work first: use it for a worker in a long task, and give that job `KeepAlive` in its plist. See [Restarts](#restarts) and [Drain](#drain).

3. **Let each job prove its commit.** When the job starts, it writes the commit it runs, for example `git rev-parse HEAD > run/app.commit`. Add `run/` to `.gitignore`. A job with no `proof` is only checked to be running again. See [Proof](#proof).

4. **Check the file and see the plan.** In your checkout, run `<pierless>/bin/jobs.sh check .`, where `<pierless>` is your clone of Pierless. It prints one line for each job, or the reason it refuses the file. Then commit the file and run `PIERLESS_REPO=. <pierless>/bin/pierless plan HEAD~1 HEAD` for a dry run. It prints what a deploy between the two commits would do to each job and changes nothing. See [Plan](#plan).

5. **Merge.** The first deploy with the file restarts nothing. From the next merge on, each job whose `paths` changed is restarted or drained, and each restarted job must prove the new commit. With `"undo": true`, a job that does not prove it puts the checkout back on the last good commit, and the log names the `git revert` to run. The undo has limits: read [Undo](#undo) and its [Limits](#limits) before you turn it on.

## Fields

Each entry of `jobs` is one launchd job:

- `label`: the launchd label of the job. A label appears once in the file.
- `paths`: the folders, files or globs the job loads, relative to the repository root. A change under any of them restarts the job. A `*` in a glob also matches across folders. A path that starts with `/` or `~`, or holds a `..` step, is refused.
- `mode`: `restart` ends the job and starts it now. `drain` sends a signal and lets the job finish its work first.
- `drain`: for `mode: drain` only. `signal` is the signal name (such as `TERM` or `USR2`), and `seconds` is the longest time the job may take to finish.
- `proof`: optional. How Pierless reads the commit the job runs. Give `file`, a file the job writes its commit to, or `command`, a command that prints it. `seconds` is the longest wait for the new commit to show. See [Proof](#proof).
- `off`: optional. `true` means Pierless never restarts this job.

One more field sits at the top level, beside `jobs`:

- `undo`: optional, `false` by default. `true` puts the checkout back on its last good commit when a restarted job is not proven. See [Undo](#undo).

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

Pierless refuses a file that is not valid JSON, names an unknown field, repeats a label, has a path that leaves the repository, has `mode: drain` with no signal, or has a `proof` with neither `file` nor `command`. Fix the file and merge again: every later deploy tries again until the file passes.

To read the file in your checkout yourself, run `bin/jobs.sh check <checkout>`. It prints one line per job, or the reason the file is refused.

## Restarts

After a pull and its hooks, Pierless lists the files that changed between the commit the checkout was on and the commit it is on now. A job is due when a changed file is under one of its paths, or when its own definition file, `<label>.plist` in the folder `PIERLESS_SERVICES_DIR` names, changed. A due job in `restart` mode is ended and started again with `launchctl kickstart -k`. A due job in `drain` mode gets its signal instead (see [Drain](#drain)). A job whose definition file changed was already restarted by the reload of that file, so it is not restarted a second time.

Each job is restarted at most once for each commit. Before a restart, Pierless writes a marker for the job and the commit in the `restarted` folder of its state folder (`~/.pierless` by default), outside every checkout. A deploy that runs again for the same commit, such as a retry or a resumed deploy, finds the marker and leaves the job alone. A restart that fails removes its marker, so the next run tries again. Markers older than 30 days are removed.

Pierless never loads or enables a job here. A job that is not loaded, or that is disabled, is left alone. So is a job marked `off`, and a job named in `PIERLESS_JOBS_OFF`.

The first deploy after the job file appears has no earlier commit to compare with. It restarts nothing and writes a marker for each job.

Each deploy logs one line for each job:

```text
apply: com.example.web: restarted
apply: com.example.queue: drain: signalled (SIGUSR2)
apply: com.example.report: left: off in the file
apply: com.example.cache: left: switched off (not loaded)
apply: com.example.api: failed: launchctl kickstart -k: <the error>
```

A failed restart fails the deploy step with exit 2, like a failed hook.

## Drain

Some jobs must not be ended in the middle of their work: a worker that holds a half-written branch, or a queue consumer in a long task. Give such a job `mode: drain`. A due drain job is not ended. Pierless sends it the signal in `drain.signal` with `launchctl kill`, and the job finishes its current work and exits. launchd then starts it again on the new code, so give the job `KeepAlive` in its plist.

Pierless keeps one drain record for each job in the `drains` folder of its state folder, outside every checkout: the job, the commit, the time it started, and the process it signalled. The deploy and its undo share that record. Every deploy checks an open drain, also a deploy that changes only other jobs. The record goes when the job reports the new commit: a new process runs under the label, or the proof file shows the newest commit. That deploy then reads the job's proof.

While a drain is open, a later deploy sends no second signal and does not end the job. It records that the job will come up on the newer commit and moves on. So merges that arrive faster than the job drains never end the drain by force.

`drain.seconds` is the safety net. When a deploy finds a drain older than that, it ends the job with `launchctl kickstart -k` and removes the record. Pierless checks only when it deploys, so the job is ended by the first deploy after that time.

A drain job that is not running is started with `launchctl kickstart`, without a signal.

Each deploy logs one line for a due drain job:

```text
apply: com.example.queue: drain: signalled (SIGUSR2)
apply: com.example.queue: drain: still open since 2026-01-05 14:02 UTC, it comes up on <commit>
apply: com.example.queue: drain: forced after 612s
apply: com.example.queue: drain: started, it was not running
```

A job that does not handle the signal gets the signal's default action:

- `TERM`, `USR1`, `USR2` and most other signals end the job at once. The drain is then a plain restart, and the work in hand is lost. The next deploy sees a new process and closes the record.
- A job that ignores the signal, or that blocks it, keeps running on the old code. The first deploy after `drain.seconds` ends it by force and logs `drain: forced after <time>`.

## A job that handles the signal

Catch the signal, stop taking new work, finish the task in hand, and exit 0. Two made-up workers that take one task at a time and use `drain.signal` `USR2`, in shell and in Node. A test runs both.

```sh
#!/bin/sh
# A made-up worker that takes one task at a time. On SIGUSR2 it finishes
# the task in hand, then exits 0; launchd starts it again on the new code.
draining=no
trap 'draining=yes' USR2

work_one_task() {
  sleep 1 # stands in for real work: one task from the queue
}

echo "worker $$ up"
while [ "$draining" = no ]; do
  work_one_task
done
echo "worker $$ finished the task in hand, exiting"
exit 0
```

The shell runs the trap only after the command in front of it ends, so a task is never cut off.

```js
// A made-up worker that takes one task at a time. On SIGUSR2 it finishes
// the task in hand, then exits 0; launchd starts it again on the new code.
let draining = false;
process.on("SIGUSR2", () => {
  draining = true;
});

// Stands in for real work: one task from the queue.
const workOneTask = () => new Promise((done) => setTimeout(done, 1000));

async function main() {
  console.log(`worker ${process.pid} up`);
  while (!draining) await workOneTask();
  console.log(`worker ${process.pid} finished the task in hand, exiting`);
}

main();
```

## Proof

A restart command that returns zero does not prove that the job runs the new code. The job can fail to start, crash in a loop, or start from a stale path. So after the restarts, Pierless reads each restarted job's proof check until it gives the new commit.

- `file`: the job writes the commit it runs to this file when it starts. A relative path is read from the repository root; a path that starts with `/` or `~/` is read as it is. Pierless reads the first line. Keep a file inside the checkout out of git (list it in `.gitignore`): an untracked file there would be parked by the next deploy.
- `command`: Pierless runs the command in the repository root and reads the first line it prints. The command must return at once; it asks the job, it does not wait for it.

The value proves the job when it is the full new commit, or a prefix of it of at least 7 characters. Spaces are ignored. Each job waits up to its own `proof.seconds` from its restart. All restarted jobs share one wait, which reads them about once a second and ends as soon as the last one is read.

A made-up job that writes its commit at start. Its launchd job runs `web/start.sh` with the checkout as its working folder:

```sh
#!/bin/sh
# web/start.sh: record the commit this process runs, then start the server.
mkdir -p run
git rev-parse HEAD > run/web.commit
exec ./web/server
```

Its entry in the job file, with `run/` in `.gitignore`:

```text
{"label": "com.example.web", "paths": ["web"], "mode": "restart", "proof": {"file": "run/web.commit", "seconds": 30}}
```

A job with no `proof` is checked the plain way: launchd must report it running, under a process id other than the one before the restart, and the job must keep that process id for a short settle time (5 seconds). It waits up to 30 seconds. This proof is weaker, so its line says so.

A `drain` job with an open drain is not read and does not fail the deploy: its line says `draining`. Its proof is read when the drain ends, on a later deploy, whichever jobs that deploy changes: the deploy that sees the new process, or the one that ends the drain by force. A job that reports the commit it drained for, or the deploy's commit, is proven. The proof wait counts from the deploy that saw the drain close, so a job that comes back late is not failed early. A job not proven fails the deploy and leads to the undo, but it is blamed on the commit the drain was for, not on the deploy's commit: its line ends `; drained for <commit>`.

Each deploy logs one line for each restarted job, then one summary line:

```text
proof: com.example.web: proven 3f1c2a9e5b7d4c6a8e0f1b2c3d4e5f6a7b8c9d0e
proof: com.example.cache: running (no commit proof)
proof: com.example.queue: draining
proof: com.example.api: not proven: 9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b, expected 3f1c2a9e5b7d4c6a8e0f1b2c3d4e5f6a7b8c9d0e
proof: 4 job(s): 1 proven, 1 running (no commit proof), 1 draining, 1 not proven
```

A job that is not proven fails the deploy step with exit 2, like a failed hook. Pierless does not restart it again for that commit, and does not undo the deploy unless the file turns on [Undo](#undo). A later deploy of the same commit reads its proof again; a proven job is not read again.

The same result is written as JSON to `proof.json` in the state folder (`~/.pierless` by default), outside every checkout, so a status page or a later step can read it. [proof.schema.json](proof.schema.json) is its schema. It holds the commit, the time, `ok` (false when a job is not proven), and one entry for each job with its `result`, the kind of `proof`, and what was `read`. A deploy that restarts no job leaves the file as it was.

`PIERLESS_PROOF_WAIT` (default 30), `PIERLESS_PROOF_SETTLE` (default 5) and `PIERLESS_PROOF_POLL` (default 1) set the wait of a job with no proof check, its settle time, and the seconds between two reads.

## Undo

A job that does not come back on the new commit leaves the Mac with new code on disk and a job that is down or in a crash loop. With `"undo": true` at the top level of the job file, Pierless puts the checkout back on the last commit that was proven good, and you revert the bad change in the repository.

```text
{"undo": true, "jobs": [{"label": "com.example.web", "paths": ["web"], "mode": "restart", "proof": {"file": "run/web.commit", "seconds": 30}}]}
```

The undo is off when the field is missing or `false`: a job that is not proven then only fails the deploy, and the checkout stays on the new commit.

The last good commit is the commit of the last deploy whose hooks passed and whose restarted jobs were all proven (with no job file, the last deploy that succeeded). It does not move past a commit while a drain for that commit is open: when the drain closes and its job is proven, it moves to that commit, or to the deploy's commit when that deploy is clean too. Pierless records it in `last-good-sha` in the state folder (`~/.pierless` by default), outside every checkout.

When the proof step reports a job `not proven`, Pierless:

1. Resets the checkout to the last good commit.
2. Runs the hooks for that commit, as a normal deploy does.
3. Restarts the jobs whose code changed, and proves them on the last good commit. Their lines start with `undo proof:`, and the result is in `undo-proof.json`.
4. Holds the checkout there. A later deploy of the same failed commit does nothing and logs `HELD:` with the reason. A newer commit on the branch clears the hold and deploys as usual. The hold is the file `held` in the state folder.

A drain job not proven when its drain closes blames the commit the drain was for, which can be older than the deploy's commit. Then the block names that commit, the revert line ends at it, and the deploy's commit is not held, since it did not fail:

```text
UNDO: 5d4e3f2a failed its proof, when its drain closed on 3f1c2a9e; not proven: com.example.queue
UNDO: the checkout is on 9a8b7c6d, the last good commit; its hooks passed and its jobs are proven
UNDO: revert it in the repository: git revert --no-edit 9a8b7c6d..5d4e3f2a
```

The deploy step still fails with exit 2, so the workflow run is red. The log holds one block, and its last line, which the action passes to `on_failure` as `PIERLESS_REASON`, holds all of it:

```text
UNDO: 3f1c2a9e failed its proof; not proven: com.example.web
UNDO: the checkout is on 9a8b7c6d, the last good commit; its hooks passed and its jobs are proven
UNDO: held: a later deploy of 3f1c2a9e does nothing; a newer commit deploys as usual
UNDO: revert it in the repository: git revert --no-edit 9a8b7c6d..3f1c2a9e
EXIT 2: 3f1c2a9e undone (not proven: com.example.web); the checkout is on 9a8b7c6d; revert it: git revert --no-edit 9a8b7c6d..3f1c2a9e
```

The log gives full commits; they are cut short here. Run the `git revert` line in a clone of the repository and merge the result: that is the newer commit that clears the hold. When the range holds a merge, the line reverts each commit of the branch one at a time, newest first, with `-m 1` for a merge. Pierless does not revert in the repository, open an issue or send a message.

### Limits

Pierless never moves the checkout forward or to another branch: the last good commit must be an older commit of the failed one. In each case below there is no undo. The block says why (`UNDO: no undo, <reason>`), the checkout stays on the failed commit, and the step fails:

- No last good commit is recorded: the first deploy of the checkout.
- The last good commit is not an older commit of each failed one.
- The checkout has uncommitted edits that Pierless did not just stash. Edits it parked before the pull stay in the stash and do not stop the undo.
- The checkout has diverged: it is no longer on the failed commit of `origin/<branch>`, for example because a hook made a commit.

When the undo itself is not proven, Pierless stops. The checkout stays on the last good commit, held, nothing more changes, and the block and the last line name both failures.

### Send your own alert

The `on_failure` command runs on every failed deploy, with the last line in `PIERLESS_REASON`. A command that acts only on an undo looks for the revert line. This one opens an issue with it:

```sh
#!/bin/sh
# bin/on-undo.sh: the on_failure command; opens an issue when Pierless undid a deploy.
case "$PIERLESS_REASON" in
  *"revert it: "*)
    gh issue create --title "Deploy $PIERLESS_TO_SHA undone on the Mac" \
      --body "$PIERLESS_REASON

Run: $PIERLESS_RUN_URL" ;;
esac
```

Name it in the deploy job as `on_failure`, by its absolute path on the Mac. The examples `on-failure-*.sh` send the same line to Slack, ntfy or mail.

## Plan

`bin/pierless plan <old commit> <new commit>` prints what a deploy between the two commits would do to each job, one line each. It changes nothing. It reads the checkout named by `PIERLESS_REPO`, or the current folder:

```text
com.example.web: restart
com.example.queue: drain (TERM, up to 600s)
com.example.report: leave: off in the file
```

A job whose paths hold no changed file prints `leave: no change under its paths`. To keep a job from restarting on one Mac without a change to the file, name its label in `PIERLESS_JOBS_OFF` (space-separated, or `all`); the plan prints `leave: switched off` for it.
