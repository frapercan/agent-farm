# The compute-node worker, as a service

The project runs on two machines. The laptop is the persistent server and owns
all state: the database, the object store, the broker, the job registry. The
desktop is a compute node that holds no state, joins the server's queues,
computes, and publishes results back.

That split already survives a reboot of the compute node without losing work,
because the server owns everything. What it did not survive, until this unit
existed, was the node coming back: a worker started by hand dies with the
terminal that started it, and **the compute node is also somebody's personal
machine, so it gets rebooted.** On 2026-07-29 that cost about an hour of
compute, because the queue ran with one consumer instead of two until somebody
noticed.

This unit removes that failure. Nothing else about the topology changes.

## Install

```bash
mkdir -p ~/.config/systemd/user ~/.local/lib/protea ~/Thesis2/storage/logs
install -m 755 scripts/services/protea-lab-worker.sh    ~/.local/lib/protea/
install -m 644 scripts/services/protea-lab-worker@.service ~/.config/systemd/user/
systemctl --user daemon-reload
```

The wrapper is installed rather than run out of the checkout, so a branch
switch, a rebase or a removed worktree cannot stop a node that is mid-run. The
repository is still the source of truth: after pulling a change to either file,
repeat the two `install` lines and then

```bash
systemctl --user daemon-reload
systemctl --user restart 'protea-lab-worker@*'
```

**Enable lingering, or the service stops when you log out.** A user service is
bound to the user's session unless lingering is on, which defeats the purpose on
a machine you log out of.

```bash
sudo loginctl enable-linger "$USER"
loginctl show-user "$USER" | grep Linger    # expect Linger=yes
```

Then enable the queue this node should consume. The instance name is the queue
name:

```bash
systemctl --user enable --now protea-lab-worker@protea.embeddings.batch.service
```

## Operate

```bash
systemctl --user status  protea-lab-worker@protea.embeddings.batch.service
systemctl --user restart protea-lab-worker@protea.embeddings.batch.service
systemctl --user stop    protea-lab-worker@protea.embeddings.batch.service
journalctl --user -u 'protea-lab-worker@*' -f
```

Per-batch timings, which the throughput analysis reads, go to
`~/Thesis2/storage/logs/protea-lab-worker-<queue>.log`. That path is deliberate:
the first version of this logged to `/tmp` and a reboot erased fourteen hours of
timings.

**The format is JSON, not text.** The platform's own default is json and a text
line is invisible to any pipeline that filters on structure: a Loki rule written
as `| json | level="error"` never matches one. The first version of this script
passed `--log-format text`, which would have made the compute node the one
machine whose failures no dashboard could see.

**Rotation is not automatic.** `append:` does not rotate and these files grow for
as long as the node runs. `protea-lab-worker.logrotate` in this directory is a
user-level rotation that needs no root; wire it into your own crontab. It uses
`copytruncate` on purpose, because the worker holds the file open through systemd
and a rename would leave it writing to an unlinked inode.

## More than one worker on a queue

One worker process runs one job at a time, in one Python thread. For a queue
whose jobs are long and single threaded, such as the GOA release loads on
`protea.jobs`, the node runs extra workers beside the first one:

```bash
install -m 644 scripts/services/protea-lab-worker-extra@.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now protea-lab-worker-extra@{2..8}.service   # eight workers in all
```

**Enable them, do not just start them.** Each extra is `PartOf=` the
`protea-lab-worker@protea.jobs` unit, so stopping or restarting that unit stops
or restarts every extra, and `WantedBy=` it, so starting that unit starts them
again. That is what lets `protea-node-sync` move all of them across a revision
with the one stop and the one start it already does. An extra started without
`enable` has no `.wants` link and stays down after the first sync.

Each extra logs to `protea-lab-worker-protea.jobs@<n>.log`, one file per
process, because the sync's in-flight check reads the order of the lines in each
log and two processes appending to one file interleave. The extras run at
`Nice=10` with `SCHED_BATCH`, because this node is also somebody's personal
machine.

How many is a measurement, not a guess. On 2026-10-08 one GOA load on this node
used 43 per cent of a core and spent 54 per cent of its time waiting on round
trips to the server's database, so the count is bounded by the link and by the
server rather than by the CPU here. Tell the server the total: its campaign
driver keeps a fixed number of loads in flight, and workers beyond that number
take jobs away from faster consumers instead of adding any.

At the end of the campaign:

```bash
systemctl --user disable --now protea-lab-worker-extra@{2..8}.service
```

## What it assumes

- `~/.secrets/protea-lab.env` defines `PROTEA_DB_URL` and `PROTEA_AMQP_URL`
  pointing at the server. The wrapper sources it as shell, so `export` prefixes
  are fine, which is why `EnvironmentFile=` is not used.
- A PROTEA checkout at `~/Thesis2/repositories/PROTEA` with dependencies
  installed, and poetry at `~/.local/bin/poetry`. All three are overridable
  through `PROTEA_LAB_ENV`, `PROTEA_REPO` and `POETRY_BIN`.
- Paths use systemd's `%h` rather than a literal home directory. The other unit
  in this directory hardcodes one, and every hardcoded home in this project
  broke when the username changed.

## Restart behaviour, and why it is shaped this way

`Restart=always` with `RestartSec=30`, and the start rate limiter disabled. The
server can be unreachable for hours; the node should keep trying rather than
give up and need a human.

`RestartPreventExitStatus=78` is the exception. The wrapper exits 78 for
configuration problems: a missing environment file, a missing checkout, no
poetry, no connection settings. Those do not fix themselves, so the unit stops
and says so instead of looping every thirty seconds.

Stopping sends SIGINT and waits up to two minutes, so an in-flight batch can
finish. A batch killed mid-flight is not lost, because the broker redelivers
anything unacknowledged; the wait only avoids computing it twice.

## The clock gate

The node dual-boots, and Windows writes local time to the hardware clock. After
a Windows session the Linux kernel reads that clock as UTC, so the system clock
comes up exactly two hours fast and stays that way until chronyd steps it back.
On 2026-08-29:

```
05:46:04  kernel sets the system clock from the RTC   (two hours fast)
05:46:11  systemd starts the worker unit              (worker alive, clock wrong)
05:46:20  worker consumes a job and writes three events with the skewed clock
05:46:23  chronyd steps the clock by -7199.5 seconds
```

Twelve seconds of exposure, and the worker took its job with three seconds to
spare. Those rows are stamped two hours in the future and nothing downstream can
tell them from real ones: a job event carries the clock of the machine that
emitted it, so a compute node that starts early does not merely mislabel its own
work, it writes fiction into the stream both machines read. 2026-08-11 has the
same shape. Two episodes in 798,081 events, both on this node.

The wrapper now waits for `timedatectl show -p NTPSynchronized --value` to say
`yes` before it execs the worker, for up to 120 seconds, overridable with
`PROTEA_LAB_CLOCK_WAIT` and capped at 600. That property is the kernel's own
sync flag read through adjtimex, so it is the same clock the worker will stamp
events with and it does not care which daemon clears it.

**The gate cannot keep the node down.** When the budget runs out it starts
anyway. A permanently broken NTP behaves exactly as this node behaved the day
before the gate existed, two minutes later and with a loud warning, and never as
a queue whose only consumer has quietly decided not to consume. That direction
is deliberate: a node that is up, looks healthy and computes nothing is the
failure this project is worst at noticing, and it once cost 110 minutes.

The cap exists for the same reason. The budget is read from the environment
file, and it is the one number here that can hold the node off its queue: 1200
is a plausible "give NTP plenty of time" and it buys twenty minutes of a unit
sitting in `active (running)`, absent from `--failed`, silent in the log,
consuming nothing.

The budget is also paid at most once per boot **per queue**, because a give-up
leaves a marker in `$XDG_RUNTIME_DIR`, which is tmpfs. Without it a node with
broken NTP would add the budget to every one of the thirty-second restarts the
unit performs while the server is unreachable, and take 150 seconds rather than
30 to notice it come back. The marker is per queue and not per boot because this
node runs several instances of the template at once, and an unscoped marker lets
the first instance to give up disarm the gate for all the others on a boot where
the clock is still wrong. Note the consequence: after a give-up, a restart of
that same queue during a still-skewed window will not hold. The marker can only
ever cause less waiting, never more, and it is deleted the moment any start for
that queue sees a synchronised clock.

**It is not in the unit file, and it cannot be.** These are user units and a
user manager cannot order against a system target:

```bash
systemctl --user show time-sync.target -p LoadState   # LoadState=not-found
```

So `After=time-sync.target` would order against nothing while reading as a gate.
The `After=network-online.target` and `Wants=network-online.target` this unit
used to carry were inert for exactly that reason, which is why the worker could
start before the network was up, and they have been removed rather than
commented.

Two traps in checking any of this, and they point in opposite directions.
`systemctl --user show <unit> -p After` lists ordering names even for units that
do not exist, so it reports what was asked for rather than what will happen, and
grepping it proves nothing about whether a gate fires. And `LoadState` answers
only for unit types that need a unit file: measured here, an invented
`.service` and an invented `.target` both report `not-found`, but an invented
`.slice` reports `loaded`, because slices are implicit units systemd
synthesises on demand. So `LoadState` carries no information about a slice in
either direction, and the check above is sound only because it is asked of a
target. Confirm existence with `list-units --all`, not with `LoadState`.

Three other stock answers were checked and rejected.
`systemd-time-wait-sync.service` is not installed here at all, because the node
runs chrony rather than systemd-timesyncd, and `timedatectl timesync-status`
needs timesyncd for the same reason.
`ConditionPathExists=/run/systemd/timesync/synchronized` is worse than useless:
that path never exists on this machine, and a unit skipped by an unmet condition
reports `ActiveState=inactive` with `Result=success`, never appears in
`systemctl --user list-units --failed`, and makes `systemctl --user start` exit
0. That is a node that is up, looks healthy, and consumes nothing. An
`ExecStartPre=` was rejected too: the failure-tolerating `-` prefix does not
protect against `TimeoutStartSec`, so a dash-prefixed wait that outran the
timeout still failed the unit and looped with `ExecStart` never running.

### Reading the log afterwards

`StandardError=inherit` duplicates stdout, so every clock line lands in the same
file as the events. The verdict rides on the line that already anchors every
per-batch timing, so a normal start adds no line at all:

```
protea-lab-worker: starting queue=protea.embeddings.batch repo=... at 2026-08-29T14:30:05+02:00 clock=ok
```

and a skew episode reads

```
protea-lab-worker: clock NOT synchronised (up 7s, reads 2026-08-29T05:46:11+02:00); holding this worker off queue=protea.embeddings.batch for up to 120s rather than stamp events with a clock that is about to move
protea-lab-worker: clock synchronised after 12s of waiting
protea-lab-worker: the system clock STEPPED by -7199s during this startup. Lines above this one carry the old clock, lines below the corrected one.
protea-lab-worker: a step of 2h is the dual boot: Windows leaves LOCAL time in the hardware clock and Linux reads it as UTC.
protea-lab-worker: starting queue=protea.embeddings.batch repo=... at 2026-08-29T03:46:23+02:00 clock=ok
```

The step is measured as the difference between how far the wall clock moved and
how far the monotonic clock moved, because `hwclock` is not installed here: only
its manual page, a unit stub and a completion file survive. So `grep clock=` and
`grep STEPPED` over the logs answer in one line the question that twice took a
day.

### Proving the gate gates

That the line is present in the file proves nothing, which is the defect this
whole change is about. Run it where it MUST fire and require the behaviour:

```bash
PATH="/tmp/stub:${PATH}" \
PROTEA_LAB_CLOCK_WAIT=3 \
  bash scripts/services/protea-lab-worker.sh q.test
```

with `/tmp/stub/timedatectl` a two-line script that prints `no`. Require: the
holding line appears, the run takes three seconds and not zero, the warning
names the dual boot, and the anchor line ends `clock=unsynced`. Then flip the
stub to print `yes` after two probes and require `clock synchronised after 2s`
and `clock=ok`. A run of the unpatched wrapper against the same stub is the
control: it starts immediately and says nothing.

## Which queues belong here

One instance per queue, and only the compute-bound stages. The embeddings batch
stage belongs on the node; the write stage stays on the server, which is the
split the queue layout already encoded and the reason both machines are useful
at once.

## Following the server, without being told

The worker above will consume anything the queue hands it, on whatever code the
deploy slot happens to hold. That is fine while somebody is watching. It stops
being fine the moment the server moves, because the two machines share no state
and nothing here pulls: an instruction committed on the laptop sits unseen on
the node until a person carries it across.

That gap is not hypothetical. The revision guard means a worker on the wrong
commit does not compute wrong answers, it refuses every batch, which on the
server side looks exactly like a queue with no consumer. On 2026-08-30 a single
internal dependency moved, `protea-method`, while its version string stayed at
`0.3.1` on both commits, so no version check anywhere could see it and the only
witness was `direct_url.json` inside the dist-info.

`protea-node-sync.sh` closes it. Install it beside the worker wrapper and give
it a timer:

```bash
install -m 755 scripts/services/protea-node-sync.sh    ~/.local/lib/protea/
install -m 644 scripts/services/protea-node-sync.service ~/.config/systemd/user/
install -m 644 scripts/services/protea-node-sync.timer   ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now protea-node-sync.timer
```

### What the server declares, and what it means

`plans/DECLARED-REVISION.txt`, in this repository, because it is the only
repository both machines clone. The node reads it with
`git show origin/main:plans/DECLARED-REVISION.txt`, so it never checks anything
out and cannot disturb a tree somebody is using.

One line is enough:

```
coordinator bc7c4237307fd0f15c709af63c4e920fc55b974d
```

**Every sibling package is derived from that commit's own `poetry.lock`.** A
second list would be a second thing to disagree with, and the lockfile is
already the authority. An override line, one per package, wins over the lock for
that package alone, and exists only for the case where the server is knowingly
ahead of it.

The line names **what the workers are running**, not what a tree is checked out
at. Those are two quantities, and the day this file was written they differed:
a branch was checked out in the server's deploy tree while a twelve-arm sweep
was live, the workers had loaded their code hours earlier and never reloaded,
and two arms recorded a revision no process ever held.

### It refuses rather than guesses

Every path that would change the node is gated on the check in front of it, and
a check that cannot run is a refusal. In order:

| Condition | What happens |
|---|---|
| no declaration file yet | nothing, and it says so |
| declared sha absent from the clone | refuses |
| declared sha not an ancestor of `origin/develop` | refuses |
| declared sha changes `alembic/versions/` | refuses unless the declaration also carries `schema-applied <same sha>` |
| deploy slot has uncommitted changes | refuses |
| an environment a worker of the slot uses has neither pip nor uv | refuses, before anything is stopped |
| a batch in flight on any running worker of the slot, its log moved within 1500 s | defers a tick; past that the silence is a stall and the sync goes ahead |
| a job in flight on any running worker of the slot, dispatched less than 6 h ago | defers a tick; only past 6 h is it a stall |
| an install fails, or leaves a sibling wrong, in any environment | workers stay **down** |
| a package installed from git that the declared commit's lock does not name | uninstalled after the installs, in every environment; one still installed, or an uninstall that fails, leaves the workers **down** |
| `pip check` (`uv pip check` without pip) finds a problem it did not find before the sync | workers stay **down**; a problem it found before is only reported |
| torch changes in any environment, the card's environment loses CUDA, or the operation does not import | workers stay **down** |
| a worker comes back on a revision other than the declared one | that worker is stopped, and the state says `failed start-revision` |
| a worker writes no start line within 240 s | reported in the state as `no-start-line` |

The install and verification rows are the point. A silent wrong consumer is
worse than no consumer, because the queue drains into refusals or into answers
nobody asked for, and both look like progress from the other machine.

### Every worker of the slot, in every environment it uses

Every worker on a node runs out of the same deploy slot, so moving the slot
moves all of them, whether they are restarted or not. Until 2026-11-04 the
script stopped and started one unit, `protea-lab-worker@${PROTEA_QUEUE}`. The
others kept the modules they had already imported and would have read any later
import from the new tree, which is a revision nobody declared. That day a deploy
left the methods worker on `6f7e1856` under a tree at `96354170`, and the
predictions, evaluations and training workers were restarted by hand after both
deploys.

So the units are derived, not listed: every `protea-lab-worker@` instance whose
`WorkingDirectory` is the slot. Instance names come from two places, because
either alone misses workers: the units the user manager has loaded, and the
drop-in directories under `~/.config/systemd/user`. After a reboot with the
workers disabled, the manager has loaded none of them. The workers that were
running are stopped together and started together. Those that were stopped on
purpose stay stopped. That is a change too: the old script started its unit even
when it had been stopped. On 2026-11-03 at 02:15 it started the card's worker,
stopped since 2026-10-31 10:25, because the declaration moved.

Each unit's environment is the `VIRTUAL_ENV` in its own environment, which is
what the wrapper hands poetry, or `PROTEA_VENV` when it sets none. Every
distinct environment is checked against the lockfile and synced, with its own
`pip` when it has one and with `uv pip` when it does not. The node's Python 3.12
environment was made with uv and has no pip. torch must read the same in every
environment before and after, and the card's environment must keep CUDA.

Each environment then holds what the lockfile holds: a distribution installed
from git, by its `direct_url.json`, that the lockfile names nowhere is
uninstalled after the installs. Such a package is drift like a sibling at the
wrong commit, so a node that still has one syncs at the next tick even when the
declaration has not moved. A package from an index is never removed, because
the sync runs no resolver. `pip check` runs in every environment before the
sync changes anything and again after it; only a problem the second run alone
finds keeps the workers down. A problem both runs find was there before, and
the sync cannot mend it, so it is reported in the journal: on 2026-12-11 the
Python 3.14 environment had one, `esm 3.2.1.post1 requires torchtext`.

A unit that starts is not a worker on the new revision. Each worker stamps the
revision it imported on its own `Worker started. queue=... revision=...` line.
The sync reads that line, past where each log ended before the start, and
stops any worker that came back on something else. The journal only says the
unit started, not what it loaded.

The in-flight rows read every log of each running queue: the first worker's and each
extra's (see "More than one worker on a queue"). A log is in flight when its
last `Dispatching job.` or `Dispatching operation.` line comes after its last
end line: `Job finished.`, `Job failed.`, `Job will retry`, `Job re-published.`,
`Operation acked.`, `Operation failed.`, `Operation requested retry`, or a
`Worker started.` / `Worker stopped.` that ended whatever was running. `Job
acked.` is neither, because PROTEA#997 moved it from the start of a job to the
end. Jobs and batches get different stall rules because they log differently. A
batch consumer writes a line per batch, so a quiet log means a stuck batch. A
job consumer writes nothing between dispatch and finish, by design, and a GOA
release load is quiet for close to two hours. Until 2026-10-08 the check looked
for `Dispatching operation` alone. It never saw a job, so a declaration move
would have stopped a release load wherever it happened to be.

To move the declaration during a job campaign without waiting on the in-flight
rows, stop the server's dispatcher from refilling first. The loads in flight
then finish on their own, the node syncs at the first tick after the last one,
and the dispatcher resumes once the node reports the new revision.

The migration row deserves its own note. A revision can be correct code against
a database that has not been migrated to it: the code sets the new columns and
every insert fails. The node cannot see that, because the schema lives on the
other machine, and it deliberately does not look: reading the applied revision
off the live server is exactly the access a compute node should not have. So the
check is a local diff of the migration directory, which detects "this revision
changes the schema" rather than "the schema is behind", and the acknowledgement
line is the server asserting the rest. Move the two lines in one commit and
there is never a window where the file says go and the schema says no.

### Asking without moving

```bash
PROTEA_SYNC_DRYRUN=1 ~/.local/lib/protea/protea-node-sync.sh
```

reports what it would do and touches nothing. It runs every check a real tick
runs, the dirty slot, the migrations and the in-flight logs, and stops only
where a real tick would act, so its answer is the tick's answer: refuse, defer,
or the units it would stop, the environments it would sync and the units it
would leave stopped. It writes no state past the drift check, because a
rehearsal is not the node's verdict.

To rehearse a move nobody has declared, point `PROTEA_DECL_FILE` at a local
file in the declaration's format:

```bash
printf 'coordinator <sha>\nschema-applied <sha>\n' > /tmp/decl.txt
PROTEA_DECL_FILE=/tmp/decl.txt ~/.local/lib/protea/protea-node-sync.sh
```

A local declaration always runs as a dry run, and it never writes the state: a
declaration nobody committed is not a declaration.

`node-sync.state` in the log directory carries the last verdict, and it is
written on every path of a real tick, including the ones that do nothing,
because a state file left over from an earlier run reads as a current one.
`PROTEA_LOGDIR` points the logs and the state somewhere else, which is how the
in-flight rows can be rehearsed against fixture logs.

## The throughput sampler, retired 2026-09-04

`protea-lab-sampler.service` is stopped and disabled on the compute node. It is
described here rather than deleted quietly, because a removal that nothing
records is the defect this project keeps finding in its own history.

**What it was.** A one minute poll that queried Prometheus for the queue depth,
the consumer count and the acknowledged batch total, read the card with
`nvidia-smi`, and appended a row to a tab separated file under
`storage/throughput/`. It produced 34,429 samples between 2026-07-29 and
2026-09-04 across four files, one per backbone. Those files are left in place,
frozen. Nothing reads them: a search across the plan store, the deploy tree and
the lab returns no reference to the directory, the script or any of the files.

**Why it is retired, and any one of these would be enough.**

It counts acknowledged batches. The quantity the campaign needs is residues per
second, because sequence length spans 113x from the median to the longest and
the layer grid compares four lineages with different tokenizers, so a batch of
256 short sequences and a batch of 256 long ones are two different jobs under
one name. A sampler polling a counter cannot recover that.

Its label froze. The run label comes from a `CURRENT_RUN` file that has read
`ankh_large-2026-07-29` since 2026-07-30, so five weeks of samples from other
work were appended under the name of a run that had ended. The mechanism for
labelling by backbone exists and the four files show it working; what stopped
was the file that says which one is current.

It lives under `storage/`, and the systemd unit executes it from there. That is
the campaign invariant's named failure mode, with an extra turn of the screw: a
procedure that exists only as a script under `storage/` is a capability that
dies with the disk, and here a wipe of `storage/` would also break a running
service rather than merely losing an output.

**What replaces it, and why the replacement is better rather than equal.**
PROTEA#938 puts `residues_available`, `residues_processed` and
`residues_truncated` into the fields of `compute_embeddings_batch.done`, the
event that already carries the clock. Cost then comes from the worker's own
event, per batch and per configuration, in the platform, with no second source
of truth for the same quantity. The three fields differ because the tokenizer
truncates at `max_length` without chunking: measured on the live corpus, 6.93
per cent of residues never reach the model, concentrated on the 4.4 per cent of
sequences above the limit, which lose 624 residues each on average. Length is
one of the campaign's stratification axes, so without those fields a finding
that long proteins score worse could not be separated from the model having
seen less of them.
