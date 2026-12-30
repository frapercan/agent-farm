# The public instance follows develop

Decided by the author on 2026-11-30: the laptop's public PROTEA instance
follows `develop` and is deployed after every merge, migrations included.
Exposing the best of the development matters more than a quiet instance.
Releases tagged from `main` remain the archived versions (Zenodo, PyPI); they
are no longer what the public site runs.

`protea-follow-develop.sh` does it, one tick every five minutes, from a
systemd user timer on the laptop. It replaces the deploy by hand and the old
deploy-keeper (`protea_redeploy.sh`), which is obsolete and must not run
beside it.

## What a tick decides

A tick reads the tip of `develop` with `ls-remote`. When the tip is new it
follows by fast-forward only, past these gates; a gate that fails touches
nothing and the next tick asks again:

| Gate | Why |
|---|---|
| the tip is at least 10 minutes old | a burst of merges lands as one hop |
| every pull request of the hop is green on develop's required checks | develop's merge commits carry no checks, so they are read from each pull request's head |
| no message unacknowledged in the broker (every vhost when the hop migrates) | no worker is in the middle of anything; the door's consumers on the desktop write into the same database |
| no job QUEUED or RUNNING, when the hop changes what the API or a worker loads | a job must not change code halfway |
| 50 GB free for the backups and the tree | |

Three kinds of hop **stop and wait for the author**, reported in the deploy log:

- a migration that touches a table over 1 GiB, carries a data statement, or
  runs SQL the audit cannot read;
- a package that does not come from git moving in a lock (`poetry.lock`, and
  `apps/web/package-lock.json`);
- any change under `docker-compose*`, `docker/` or `deploy/systemd/`.

Everything else deploys alone, in this order: a catalog dump when the hop
carries migrations; the watchdog paused; the door and the API stopped and the
gates asked again; the workers stopped; `git checkout --detach`; each moved
sibling reinstalled with `pip --no-deps --force-reinstall` and all of them
verified by `direct_url.json`; every package installed from git that the new
lock does not name uninstalled, and `pip check` compared before and after
(see below); `alembic upgrade head` under a `lock_timeout`, then current must
equal head; the API and the door started and checked on
`/health`; `scripts/deploy-docs.sh`; `scripts/deploy-frontend.sh` when web
files changed; the declaration pull request in agent-farm (`coordinator` and
`schema-applied`), merged and fetched; the workers started (their guard now
passes); the watchdog resumed; then `/health`, `scripts/deploy-check.sh`, each
worker's start revision, a ping job and the public URL verified.

When something fails:

- **before the declaration** (siblings, uninstalls, `pip check`, migration,
  health): the old tree and pins come back, each package the hop uninstalled
  is reinstalled at the commit it was built from, the schema is downgraded
  when its downgrade is safe, every unit restarts on the old commit, and the
  commit is **blocked**;
- **the declaration does not merge**: the workers stay **down** and the
  follower is **held**, because their guard would refuse them anyway;
- **verification after the declaration**: the follower is **held**. A docs or
  frontend build that fails only keeps the previous build, and is reported;
- **a tick that dies mid-deploy** leaves `in-progress` behind, and the next
  tick holds instead of guessing what was left down.

## The environment holds what the lock holds

After the siblings match the new lock, every distribution whose
`direct_url.json` says it was installed from git, and which the lock names
nowhere, is uninstalled: a package the hop takes out of the lock, and any
that an earlier hop left behind. A package from an index is never removed,
because the follower runs no resolver. Taking a package away changes what the
API and the workers import, so such a hop waits for the jobs like a code
change. The dry run lists each uninstall and the declaration records them.

`pip check` runs before the siblings step changes anything and again after it.
A problem only the second run finds undoes the hop. A problem both runs find
was there before the hop, which cannot mend it without a resolver run, so it
is reported in the deploy log and the hop goes on.

A git package leaving the lock still stops the hop for the author, as every
package leaving it does; the stop now says that it came from git and that the
deploy uninstalls it.

## Install (the laptop session, on the author's word)

The scripts are installed and never run from the tree they move. Until this
is merged, read `origin/services/follow-develop` instead of `origin/main`.

```bash
FARM=~/Thesis-laptop/agent-farm
git -C "$FARM" fetch origin
mkdir -p ~/.local/lib/protea ~/.config/systemd/user
for f in protea-follow-develop.sh protea-follow-develop-checks.py \
         protea-database-dump.sh protea-baseline-dump.sh; do
  git -C "$FARM" show "origin/main:scripts/services/$f" > ~/.local/lib/protea/"$f"
done
chmod 755 ~/.local/lib/protea/protea-follow-develop.sh ~/.local/lib/protea/protea-baseline-dump.sh
for f in protea-follow-develop.service protea-follow-develop.timer; do
  git -C "$FARM" show "origin/main:scripts/services/$f" > ~/.config/systemd/user/"$f"
done
systemctl --user daemon-reload
~/.local/lib/protea/protea-follow-develop.sh --pause   # installed paused
```

The ping check needs an operator key that the author mints for the follower
from the admin page, saved as `~/.secrets/protea-follow-develop/operator-key`
(mode 600). It reaches curl on standard input, never on a command line.

## Baseline dump, then the first deploy by hand

```bash
L=~/.local/lib/protea
$L/protea-baseline-dump.sh --dry-run sobremesa:/home/xaxi/protea-backups/laptop/
$L/protea-baseline-dump.sh sobremesa:/home/xaxi/protea-backups/laptop/

$L/protea-follow-develop.sh --dry-run          # every gate, stop and step; acts on nothing
$L/protea-follow-develop.sh --once             # the first deploy, by hand, while paused
$L/protea-follow-develop.sh --status
```

If the dry run says the hop STOPS, read why, and when the author agrees:

```bash
$L/protea-follow-develop.sh --approve <sha> --dry-run   # the steps with the stop approved
$L/protea-follow-develop.sh --approve <sha> --once      # record the approval and deploy
```

An approval names one hop, from the commit deployed now to `<sha>`; a tip
past it is deployed up to `<sha>` and the rest is a new hop. No approval lifts
a gate or a refusal.

Then hand it to the timer:

```bash
systemctl --user enable --now protea-follow-develop.timer
$L/protea-follow-develop.sh --resume
```

## Operate

| Command | |
|---|---|
| `--status` | state, pause, hold, approval, blocked commits, the end of the deploy log |
| `--pause` / `--resume` | the `PAUSE` file: timer ticks do nothing while it exists; `--once` still acts |
| `--release` | clear a hold, after looking at what it says is down |
| `--unblock <sha>` | let a tick try a commit that failed before |
| `journalctl --user -u protea-follow-develop` | every tick; the deploy log gets each verdict once |

State lives in `~/.local/state/protea-follow-develop/` (`state`, `deploy.log`,
`hold`, `PAUSE`, `approved`, `blocked/`, `frontend-built-at`). Catalog dumps go
to `~/protea-backups/catalog/` with a `.sha256` beside each and a
`MANIFEST.tsv`; the newest five are kept. Every setting is an environment
variable named `PROTEA_FOLLOW_*`, listed at the top of the script, with the
laptop's values as defaults.

After a deploy that carries migrations, the door clone on the desktop
(`~/protea-universo/deploy/PROTEA`) must follow to the declared commit before
its workers start against the new schema; the declaration pull request says
so. The desktop's lab worker follows by itself through `protea-node-sync`.

## Tests

`tests/test_follow_develop.sh` runs every decision above against stand-ins
(`tests/fixtures/follow_develop/bin`) for git, gh, docker, pg_restore,
systemctl, journalctl and curl, in throwaway repositories, with no service
touched, and runs `protea-node-sync.sh` where it makes the same decisions about
an environment. `tests/test_follow_develop_checks.py` tests the helper that
reads the lockfiles, the installed packages, `pip check`, the migrations, the
check runs and the declaration.
