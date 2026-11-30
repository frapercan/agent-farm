---
name: public-instance-follows-develop
section: "4-infrastructure"
state: partial
owner: laptop, unattended
source:
  - scripts/services/protea-follow-develop.sh
  - scripts/services/protea-follow-develop-checks.py
  - scripts/services/protea-database-dump.sh
  - scripts/services/protea-baseline-dump.sh
  - scripts/services/protea-follow-develop.service
  - scripts/services/protea-follow-develop.timer
runbook: scripts/services/README-follow-develop.md
smoke: bash scripts/services/protea-follow-develop.sh --help
---

# public-instance-follows-develop

The laptop's public PROTEA instance follows `develop` and is deployed after
every merge, migrations included. The author decided it on 2026-11-30:
exposing the best of the development matters more than a quiet instance, and
releases tagged from `main` stay as archived versions.

It is partial because it is written and tested but not installed yet; the
laptop's session installs it on the author's word, following the runbook.

## Source coordinates

- `scripts/services/protea-follow-develop.sh`, one tick: the gates, the stops
  for the author, the deploy, the rollback before the declaration and the hold
  after it
- `scripts/services/protea-follow-develop-checks.py`, what a tick reads from
  files: the lockfile diff, the audit of the migrations alembic would run, the
  required checks of a pull request, `/health`, and the declaration edit
- `scripts/services/protea-database-dump.sh`, the dump both scripts take: the
  whole schema and every table's data except the computed bulk, read back with
  `pg_restore --list` and recorded with its sha256
- `scripts/services/protea-baseline-dump.sh`, the one-shot baseline dump,
  copied to the desktop and checked there
- `scripts/services/protea-follow-develop.service` and `.timer`, a oneshot on
  a five minute calendar timer
- `scripts/services/README-follow-develop.md`, what a tick decides and the
  runbook

## Relation to the other services

It moves `plans/DECLARED-REVISION.txt` by a pull request of its own, after the
API and the door answer on the new commit and before the laptop's workers
start, so their revision guard passes. The compute node then follows that
declaration through [node-revision-sync](node-revision-sync.md). The old
deploy-keeper is obsolete and must not run beside it.
