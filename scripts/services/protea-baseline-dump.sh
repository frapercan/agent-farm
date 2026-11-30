#!/usr/bin/env bash
# The baseline dump of the public instance's database, made once, kept on the
# laptop and copied to the desktop.
#
# Decided by the author on 2026-11-30, with the develop follower: before the
# public instance starts following develop, one dump of the database `protea`
# with its whole schema and every table's data except the computed bulk
# (sequence_embedding, go_prediction, protein_go_annotation, prediction_score).
# After it, the follower makes a catalog dump of the same shape before every
# deploy that carries migrations, and keeps the newest five.
#
# The dump is read back with pg_restore --list and recorded with its sha256
# before it is copied, and the copy is accepted only when sha256sum -c passes
# on the machine that received it. A copy nobody has checked is not a second
# copy.
#
# Usage: protea-baseline-dump.sh [--dry-run] DESTINATION
#
#   DESTINATION  where the copy goes: HOST:/directory/ over ssh (the desktop,
#                e.g. sobremesa:/home/xaxi/protea-backups/laptop/), or a local
#                directory. The directory is created when it is missing.
#
# Settings, shared with the follower: PROTEA_FOLLOW_BACKUP_DIR (default
# ~/protea-backups; the dump goes into its baseline/), PROTEA_FOLLOW_MIN_FREE_GB
# (50), PROTEA_FOLLOW_PG_CONTAINER, PROTEA_FOLLOW_DB_NAME, PROTEA_FOLLOW_DB_USER,
# PROTEA_FOLLOW_TREE, and PROTEA_FOLLOW_LOG (the follower's deploy log, where
# this records what it did).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${PROTEA_FOLLOW_STATE_DIR:-${XDG_STATE_HOME:-${HOME}/.local/state}/protea-follow-develop}"
LOG="${PROTEA_FOLLOW_LOG:-${STATE_DIR}/deploy.log}"
BACKUP_DIR="${PROTEA_FOLLOW_BACKUP_DIR:-${HOME}/protea-backups}"
MIN_FREE_GB="${PROTEA_FOLLOW_MIN_FREE_GB:-50}"
TREE="${PROTEA_FOLLOW_TREE:-${HOME}/Thesis-laptop/PROTEA}"
PG_CONTAINER="${PROTEA_FOLLOW_PG_CONTAINER:-protea-postgres-1}"
DB_NAME="${PROTEA_FOLLOW_DB_NAME:-protea}"
DB_USER="${PROTEA_FOLLOW_DB_USER:-protea}"

DRYRUN=0
if [[ "${1:-}" == --dry-run ]]; then DRYRUN=1; shift; fi
if [[ "${1:-}" == -h || "${1:-}" == --help || $# -ne 1 ]]; then
  sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"
  [[ "${1:-}" == -h || "${1:-}" == --help ]] && exit 0
  exit 2
fi
DESTINATION="$1"

say() { printf '%s baseline-dump: %s\n' "$(date -Is)" "$*" >&2; }
log() {
  say "$*"
  [[ "${DRYRUN}" == 1 ]] || { mkdir -p "$(dirname "${LOG}")"; printf '%s %s\n' "$(date -Is)" "$*" >> "${LOG}"; }
}

# shellcheck source-path=SCRIPTDIR source=protea-database-dump.sh
source "${HERE}/protea-database-dump.sh"

for tool in docker sha256sum df awk; do
  command -v "${tool}" >/dev/null 2>&1 || { say "CANNOT RUN: ${tool} is not on PATH"; exit 2; }
done

free="$(free_bytes "${BACKUP_DIR}")"
if [[ ! "${free}" =~ ^[0-9]+$ ]] || (( free < MIN_FREE_GB * 1000000000 )); then
  say "REFUSED: ${free:-unknown} bytes free for ${BACKUP_DIR}; a dump needs ${MIN_FREE_GB} GB free"
  exit 1
fi

schema="$(docker exec -e PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=60000" \
            "${PG_CONTAINER}" psql -X -q -A -t -U "${DB_USER}" -d "${DB_NAME}" \
            -c "SELECT version_num FROM alembic_version ORDER BY 1" | paste -sd- -)" \
  || { say "CANNOT RUN: the database ${DB_NAME} does not answer in ${PG_CONTAINER}"; exit 2; }
tree_revision="$(git -C "${TREE}" rev-parse HEAD 2>/dev/null || echo unknown)"
name="baseline-$(date -u +%Y%m%dT%H%M%SZ)-${schema:-noschema}.dump"
remote=0
[[ "${DESTINATION}" =~ ^[^/:]+: ]] && remote=1

if [[ "${DRYRUN}" == 1 ]]; then
  say "DRY RUN, nothing is changed. It would:"
  say "  dump ${DB_NAME} (alembic ${schema}, tree ${tree_revision:0:12}) into ${BACKUP_DIR}/baseline/${name}, without the data of ${DUMP_EXCLUDED_DATA[*]}"
  say "  read it back with pg_restore --list, write ${name}.sha256 and a line in ${BACKUP_DIR}/baseline/MANIFEST.tsv"
  if (( remote )); then
    say "  copy both with rsync to ${DESTINATION} and run sha256sum -c there over ssh ${DESTINATION%%:*}"
  else
    say "  copy both to ${DESTINATION} and run sha256sum -c there"
  fi
  exit 0
fi

dump="$(make_dump baseline "${BACKUP_DIR}/baseline" "${name}" "baseline of ${DB_NAME} at alembic ${schema}, tree ${tree_revision}")" \
  || { say "the dump failed; nothing was copied"; exit 1; }

if (( remote )); then
  host="${DESTINATION%%:*}"
  directory="${DESTINATION#*:}"
  rsync --times --partial --mkpath "${dump}" "${dump}.sha256" "${host}:${directory%/}/" \
    || { log "baseline copy FAILED: rsync to ${DESTINATION}; the dump stays at ${dump}"; exit 1; }
  # shellcheck disable=SC2029  # the paths are meant to expand here, quoted for the remote shell
  ssh -o BatchMode=yes "${host}" "cd $(printf '%q' "${directory}") && sha256sum -c $(printf '%q' "${name}.sha256")" >&2 \
    || { log "baseline copy FAILED its sha256 check on ${host}; the dump stays at ${dump}"; exit 1; }
else
  mkdir -p "${DESTINATION}"
  cp -p "${dump}" "${dump}.sha256" "${DESTINATION%/}/"
  ( cd "${DESTINATION}" && sha256sum -c "${name}.sha256" ) >&2 \
    || { log "baseline copy FAILED its sha256 check in ${DESTINATION}"; exit 1; }
fi
log "baseline ${dump} copied to ${DESTINATION} and checked there, sha256 $(awk '{print $1}' "${dump}.sha256")"
