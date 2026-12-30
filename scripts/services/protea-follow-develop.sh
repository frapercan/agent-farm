#!/usr/bin/env bash
# Keep the laptop's public PROTEA instance on the tip of develop.
#
# THE POLICY, decided by the author on 2026-11-30. The public instance follows
# develop and is deployed after every merge, migrations included: exposing the
# best of the development matters more than a quiet instance. Releases tagged
# from main stay what they were, archived versions for Zenodo and PyPI; they
# are no longer what the public site runs.
#
# WHAT A TICK DOES. A timer runs this every five minutes. It reads the tip of
# develop with ls-remote and, when the tip is new, follows it by fast-forward
# only, and only past these gates:
#   - the tip is at least ten minutes old, so a burst of merges lands as one hop;
#   - every pull request of the hop is green on develop's required checks, read
#     from the pull request's head, because develop's own merge commits carry
#     no checks;
#   - no message is unacknowledged in the laptop's broker, so no worker is in
#     the middle of anything (every vhost when the hop migrates, because the
#     door's consumers on the desktop write into the same database);
#   - when the hop changes what the API or a worker loads, no job is QUEUED or
#     RUNNING;
#   - at least 50 GB stay free.
# A gate that fails touches nothing, and the next tick asks again.
#
# WHAT WAITS FOR THE AUTHOR. Three kinds of hop are reported and wait for
# `--approve <sha>`: a migration that touches a table over 1 GiB or carries a
# data statement; a package that does not come from git moving in a lock; any
# change under docker-compose*, docker/ or deploy/systemd. Everything else
# deploys alone and is reported, in the deploy log and in the declaration.
#
# THE ORDER OF A DEPLOY, and why it is this one:
#   1. a catalog dump when the hop carries migrations, read back and recorded;
#   2. the watchdog paused, the door and the API stopped so nothing new arrives,
#      the gates asked again, then the workers stopped;
#   3. the tree checked out at the new commit (a dirty tree is refused), each
#      moved sibling reinstalled with --no-deps and all of them verified, then
#      every package installed from git that the new lock does not name
#      uninstalled, and pip check asked whether the hop broke a requirement;
#   4. alembic upgrade head under a lock_timeout, then current must equal head;
#   5. the API and the door started and asked, on /health, which code they run;
#   6. the documentation rebuilt; the frontend rebuilt when web files changed;
#   7. the declaration moved by a pull request in agent-farm, merged, fetched;
#   8. only then the workers started, because their guard reads the declaration;
#   9. the watchdog resumed, and the whole instance verified.
# Up to step 6 a failure is undone: the old tree and pins, the old schema when
# its downgrade is safe, everything restarted, and the commit blocked. From
# step 7 on the declaration names the new commit, so a failure is HELD for the
# author instead. A declaration that does not merge leaves the workers DOWN:
# their guard would refuse them anyway, and a silent wrong consumer is worse
# than no consumer.
#
# IT NEVER RUNS FROM THE TREE IT MOVES. It is installed into ~/.local/lib/protea
# with its helper and its dump library, like the compute node's sync, so a
# checkout cannot replace it halfway through a deploy.
#
# Usage, settings and the runbook: README-follow-develop.md beside this file.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECKS="${HERE}/protea-follow-develop-checks.py"
DUMP_LIBRARY="${HERE}/protea-database-dump.sh"

# --- settings: the laptop's values by default, every one overridable --------
TREE="${PROTEA_FOLLOW_TREE:-${HOME}/Thesis-laptop/PROTEA}"
FARM="${PROTEA_FOLLOW_FARM:-${HOME}/Thesis-laptop/agent-farm}"
REPO="${PROTEA_FOLLOW_REPO:-frapercan/PROTEA}"
FARM_REPO="${PROTEA_FOLLOW_FARM_REPO:-frapercan/agent-farm}"
BRANCH="${PROTEA_FOLLOW_BRANCH:-develop}"
DECL_PATH="${PROTEA_FOLLOW_DECL_PATH:-plans/DECLARED-REVISION.txt}"
STATE_DIR="${PROTEA_FOLLOW_STATE_DIR:-${XDG_STATE_HOME:-${HOME}/.local/state}/protea-follow-develop}"
LOG="${PROTEA_FOLLOW_LOG:-${STATE_DIR}/deploy.log}"
BACKUP_DIR="${PROTEA_FOLLOW_BACKUP_DIR:-${HOME}/protea-backups}"
MIN_FREE_GB="${PROTEA_FOLLOW_MIN_FREE_GB:-50}"
MIN_AGE="${PROTEA_FOLLOW_MIN_AGE_SECONDS:-600}"
KEEP_DUMPS="${PROTEA_FOLLOW_KEEP_DUMPS:-5}"
LOCK_TIMEOUT="${PROTEA_FOLLOW_LOCK_TIMEOUT:-30s}"
SIZE_LIMIT="${PROTEA_FOLLOW_SIZE_LIMIT_BYTES:-1073741824}"
API_URL="${PROTEA_FOLLOW_API_URL:-http://127.0.0.1:8000}"
DOOR_URL="${PROTEA_FOLLOW_DOOR_URL:-http://100.124.245.1:8002}"
FRONTEND_URL="${PROTEA_FOLLOW_FRONTEND_URL:-http://127.0.0.1:3000}"
PUBLIC_URL="${PROTEA_FOLLOW_PUBLIC_URL:-https://protea.ngrok.app/en/}"
PROBE_PATH="${PROTEA_FOLLOW_PROBE_PATH:-/en/}"
API_KEY_FILE="${PROTEA_FOLLOW_API_KEY_FILE:-${HOME}/.secrets/protea-follow-develop/operator-key}"
API_UNIT="${PROTEA_FOLLOW_API_UNIT:-protea-api.service}"
DOOR_UNIT="${PROTEA_FOLLOW_DOOR_UNIT:-protea-puerta-sobremesa.service}"
WATCHDOG_TIMER="${PROTEA_FOLLOW_WATCHDOG_TIMER:-protea-vigila-consumidor.timer}"
WATCHDOG_SERVICE="${PROTEA_FOLLOW_WATCHDOG_SERVICE:-protea-vigila-consumidor.service}"
WORKER_PATTERN="${PROTEA_FOLLOW_WORKER_PATTERN:-protea-worker@*.service}"
PG_CONTAINER="${PROTEA_FOLLOW_PG_CONTAINER:-protea-postgres-1}"
MQ_CONTAINER="${PROTEA_FOLLOW_MQ_CONTAINER:-protea-rabbitmq-1}"
DB_NAME="${PROTEA_FOLLOW_DB_NAME:-protea}"
DB_USER="${PROTEA_FOLLOW_DB_USER:-protea}"
MERGE_WAIT="${PROTEA_FOLLOW_MERGE_WAIT_SECONDS:-1200}"
START_WAIT="${PROTEA_FOLLOW_START_WAIT_SECONDS:-240}"
HEALTH_WAIT="${PROTEA_FOLLOW_HEALTH_WAIT_SECONDS:-90}"
PING_WAIT="${PROTEA_FOLLOW_PING_WAIT_SECONDS:-180}"
POLL="${PROTEA_FOLLOW_POLL_SECONDS:-15}"

# A user unit gets a bare PATH; uv, which deploy-docs.sh needs, lives here.
PATH="${HOME}/.local/bin:${PATH}"

usage() {
  cat <<'EOF'
Usage: protea-follow-develop.sh [OPTION]

  (no option)       one tick, as the timer runs it; does nothing while paused
  --once            one tick by hand; acts even while paused
  --dry-run         print every check and every step of the tick, act on nothing
  --approve SHA     approve the stops of the hop from the deployed commit to SHA;
                    with --once or --dry-run, run that tick at once
  --status          print the state, the hold, approvals, blocks and the last log
  --pause           create the PAUSE file: ticks do nothing until --resume
  --resume          remove the PAUSE file
  --release         clear a hold, once the author has looked
  --unblock SHA     forget that SHA failed, so a tick may try it again
  -h, --help        this text

Settings are environment variables (PROTEA_FOLLOW_*); see README-follow-develop.md.
EOF
}

DRYRUN=0
ONCE=0
ACTION=tick
APPROVE=""
UNBLOCK=""
HAVE=""
TARGET=""
ACTIVE_WORKERS=()
WATCHDOG_WAS_ACTIVE=0
while (( $# > 0 )); do
  case "$1" in
    --dry-run) DRYRUN=1 ;;
    --once) ONCE=1 ;;
    --approve) APPROVE="${2:-}"; shift ;;
    --status) ACTION=status ;;
    --pause) ACTION=pause ;;
    --resume) ACTION=resume ;;
    --release) ACTION=release ;;
    --unblock) ACTION=unblock; UNBLOCK="${2:-}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

# --- reporting ----------------------------------------------------------------
# Everything human goes to stderr, which the unit sends to the journal, so a
# function's stdout is free to carry the value its caller captures.
say() { printf '%s follow-develop: %s\n' "$(date -Is)" "$*" >&2; }
# log also appends to the deploy log; a dry run writes nothing anywhere.
log() {
  say "$*"
  [[ "${DRYRUN}" == 1 ]] || printf '%s %s\n' "$(date -Is)" "$*" >> "${LOG}"
}
die_config() { say "CANNOT RUN: $*"; exit 2; }
# The state is this instance's verdict, rewritten on every path of a tick,
# because a state left over from an earlier tick reads as a current one.
put_state() { [[ "${DRYRUN}" == 1 ]] || printf '%s %s\n' "$(date -Is)" "$*" > "${STATE_DIR}/state"; }
# The journal gets every tick; the deploy log gets a verdict once, when it
# changes, so a deferral repeated every five minutes is one line, not a page.
report_once() {
  local key="$1"; shift
  if [[ "${DRYRUN}" == 1 ]]; then say "$*"; return 0; fi
  if [[ "$(cat "${STATE_DIR}/last-report" 2>/dev/null || true)" == "${key}" ]]; then
    say "$* (unchanged since it was reported)"
  else
    log "$*"
    printf '%s\n' "${key}" > "${STATE_DIR}/last-report"
  fi
}

STEP_NUMBER=0
plan() { STEP_NUMBER=$(( STEP_NUMBER + 1 )); printf '  %2d. %s\n' "${STEP_NUMBER}" "$*"; }
dry() { [[ "${DRYRUN}" == 1 ]]; }

helper() { python3 -I "${CHECKS}" "$@"; }

# --- the outcomes of a tick -----------------------------------------------------
# Every reason is a sentence for the author and a kind for the report key.
DEFER=(); DEFER_KINDS=(); STOPS=(); REFUSE=(); REFUSE_KINDS=(); GATES=()
defer() { DEFER_KINDS+=("$1"); shift; DEFER+=("$*"); GATES+=("DEFER  $*"); }
gate_ok() { GATES+=("ok     $*"); }
stop_for_author() { STOPS+=("$*"); }
refuse() { REFUSE_KINDS+=("$1"); shift; REFUSE+=("$*"); }
# joined SEPARATOR ITEM...: the items with SEPARATOR between them, whatever its length.
joined() {
  local separator="$1" item first=1
  shift
  for item in "$@"; do
    (( first )) || printf '%s' "${separator}"
    printf '%s' "${item}"
    first=0
  done
}

# --- state files ----------------------------------------------------------------
mark_progress() {
  dry && return 0
  printf 'have %s\ntarget %s\nstep %s\nworkers %s\nwatchdog-was-active %s\n' \
    "${HAVE}" "${TARGET}" "$1" "${ACTIVE_WORKERS[*]:-none}" "${WATCHDOG_WAS_ACTIVE:-0}" \
    > "${STATE_DIR}/in-progress"
}
clear_progress() { rm -f "${STATE_DIR}/in-progress"; }

# A hold stops every later tick until the author runs --release. It is written
# for a failure that left something down or on the wrong revision.
hold() {
  if dry; then say "would HOLD: $*"; return 0; fi
  { date -Is; printf '%s\n' "$*"; } > "${STATE_DIR}/hold"
  log "HELD for the author: $*"
  put_state "held ${TARGET:-?}"
}

WORK=""
FARM_WORKTREE=""
# shellcheck disable=SC2329  # run by the EXIT trap
on_exit() {
  local status=$?
  if [[ -n "${FARM_WORKTREE}" && -d "${FARM_WORKTREE}" ]]; then
    git -C "${FARM}" worktree remove --force "${FARM_WORKTREE}" >/dev/null 2>&1 || true
  fi
  [[ -n "${WORK}" && -d "${WORK}" ]] && rm -rf "${WORK}"
  if [[ "${DRYRUN}" != 1 && -e "${STATE_DIR}/in-progress" ]]; then
    local step
    step="$(awk '$1=="step"{print $2}' "${STATE_DIR}/in-progress")"
    hold "the deploy ${HAVE:0:12} -> ${TARGET:0:12} stopped unexpectedly (exit ${status}) at step ${step}. What it had stopped is listed in ${STATE_DIR}/in-progress; look at the units before --release."
  fi
}

# --- the database and the broker, inside their containers ----------------------
# Every query is read-only and bounded: the rule for anything that reads the
# serving database without being the platform.
db_query() {
  docker exec -e PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=60000" \
    "${PG_CONTAINER}" psql -X -q -A -t -F $'\t' -v ON_ERROR_STOP=1 -U "${DB_USER}" -d "${DB_NAME}" -c "$1"
}
# rabbitmqctl as JSON rows: its table output carries banner lines that a
# change of version can add to, a JSON array does not.
mq_rows() {  # mq_rows COMMAND [ARGS...] -- KEYS...
  local args=()
  while [[ "$1" != -- ]]; do args+=("$1"); shift; done
  shift
  docker exec "${MQ_CONTAINER}" rabbitmqctl -q "${args[@]}" --formatter json | helper json-rows "$@"
}

# --- the units ----------------------------------------------------------------------
unit_state() { systemctl --user is-active "$1" 2>/dev/null || true; }
running_workers() {
  systemctl --user list-units --plain --no-legend --state=active,activating,reloading \
    "${WORKER_PATTERN}" 2>/dev/null | awk '{print $1}'
}

# --- the environment the workers and the API import from ---------------------------
site_packages() {
  local found=("${TREE}"/.venv/lib/python3*/site-packages)
  [[ ${#found[@]} -eq 1 && -d "${found[0]}" ]] || return 1
  printf '%s\n' "${found[0]}"
}
installed_commit() {  # installed_commit NAME, compared as PEP 503 normalises it
  local key="${1,,}"
  key="${key//_/-}"
  key="${key//./-}"
  awk -F'\t' -v k="${key}" '$1==k{print $2; exit}' "${WORK}/installed.tsv"
}
read_installed() { helper installed "$(site_packages)" > "${WORK}/installed.tsv"; }
torch_identity() {
  local found=("$(site_packages)"/torch-*.dist-info)
  [[ -e "${found[0]}" ]] && basename "${found[0]}" .dist-info || echo "no torch"
}
pip_install() {  # pip_install NAME URL COMMIT
  "${TREE}/.venv/bin/pip" install --quiet --no-deps --force-reinstall "$1 @ git+$2@$3"
}
pip_uninstall() { "${TREE}/.venv/bin/pip" uninstall --quiet --yes "$1"; }
# pip check exits 1 when it finds a problem. That is its answer, not a failure:
# the caller compares what it finds before a change and after it.
pip_check() { "${TREE}/.venv/bin/pip" check 2>&1 || true; }

alembic_in_tree() { ( cd "${TREE}" && PGOPTIONS="-c lock_timeout=${LOCK_TIMEOUT}" "${TREE}/.venv/bin/alembic" "$@" ); }
alembic_revisions() {  # alembic_revisions current|heads -> comma separated, sorted
  alembic_in_tree "$1" 2>/dev/null | awk 'NF && $1 ~ /^[0-9a-f]+$/ {print $1}' | sort | paste -sd, -
}

# --- health -----------------------------------------------------------------------------
# wait_health URL EXPECTED [--declared] [--docs]: up to HEALTH_WAIT seconds for
# URL/health to name EXPECTED. Prints the last problems when it never does.
wait_health() {
  local url="$1" expected="$2" body problems="" deadline
  shift 2
  deadline=$(( $(date +%s) + HEALTH_WAIT ))
  while :; do
    if body="$(curl -sf -m 10 "${url}/health" 2>/dev/null)"; then
      if problems="$(helper health "${expected}" "$@" <<<"${body}")"; then
        return 0
      fi
    else
      problems="no answer from ${url}/health"
    fi
    (( $(date +%s) < deadline )) || break
    sleep "${POLL}"
  done
  printf '%s\n' "${problems}" | paste -sd ';' - | sed 's/;/; /g'
  return 1
}

# ==========================================================================================
# The actions that are not a tick
# ==========================================================================================
mkdir -p "${STATE_DIR}" "${STATE_DIR}/blocked"

show_status() {
  printf 'state      %s\n' "$(cat "${STATE_DIR}/state" 2>/dev/null || echo 'none yet')"
  printf 'tree       %s at %s\n' "${TREE}" "$(git -C "${TREE}" rev-parse HEAD 2>/dev/null || echo '?')"
  [[ -e "${STATE_DIR}/PAUSE" ]] && printf 'PAUSED     %s\n' "$(head -1 "${STATE_DIR}/PAUSE")"
  if [[ -e "${STATE_DIR}/hold" ]]; then
    printf 'HELD       (release with --release once looked at)\n'
    sed 's/^/           /' "${STATE_DIR}/hold"
  fi
  [[ -e "${STATE_DIR}/in-progress" ]] && { printf 'in progress\n'; sed 's/^/           /' "${STATE_DIR}/in-progress"; }
  [[ -e "${STATE_DIR}/approved" ]] && printf 'approved   %s\n' "$(cat "${STATE_DIR}/approved")"
  local blocked
  blocked="$(find "${STATE_DIR}/blocked" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort | paste -sd' ' -)"
  [[ -z "${blocked}" ]] || printf 'blocked    %s\n' "${blocked}"
  printf 'deploy log %s\n' "${LOG}"
  [[ ! -s "${LOG}" ]] || tail -n 20 "${LOG}" | sed 's/^/           /'
}

case "${ACTION}" in
  status) show_status; exit 0 ;;
  pause)
    printf '%s paused by hand\n' "$(date -Is)" > "${STATE_DIR}/PAUSE"
    log "paused: ticks do nothing until --resume"; exit 0 ;;
  resume)
    rm -f "${STATE_DIR}/PAUSE"; log "resumed: the next tick follows develop again"; exit 0 ;;
  release)
    if [[ -e "${STATE_DIR}/hold" ]]; then
      log "released by hand; the hold was: $(tail -n +2 "${STATE_DIR}/hold" | paste -sd' ' -)"
      rm -f "${STATE_DIR}/hold" "${STATE_DIR}/in-progress" "${STATE_DIR}/last-report"
    else
      say "no hold to release"
    fi
    exit 0 ;;
  unblock)
    [[ "${UNBLOCK}" =~ ^[0-9a-f]{40}$ ]] || die_config "--unblock needs a full 40 character sha"
    rm -f "${STATE_DIR}/blocked/${UNBLOCK}"; log "unblocked ${UNBLOCK:0:12}"; exit 0 ;;
esac

# ==========================================================================================
# A tick
# ==========================================================================================
for tool in git gh docker systemctl journalctl curl python3 flock sha256sum df awk sed tar fold; do
  command -v "${tool}" >/dev/null 2>&1 || die_config "${tool} is not on PATH (${PATH})"
done
[[ -f "${CHECKS}" ]] || die_config "the helper ${CHECKS} is missing; install it beside this script"
[[ -f "${DUMP_LIBRARY}" ]] || die_config "the dump library ${DUMP_LIBRARY} is missing; install it beside this script"
# shellcheck source-path=SCRIPTDIR source=protea-database-dump.sh
source "${DUMP_LIBRARY}"
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' \
  || die_config "python3 is older than 3.11 and has no tomllib"
git -C "${TREE}" rev-parse --git-dir >/dev/null 2>&1 || die_config "${TREE} is not a git clone"
git -C "${FARM}" rev-parse --git-dir >/dev/null 2>&1 || die_config "${FARM} is not a git clone"
[[ -x "${TREE}/.venv/bin/pip" && -x "${TREE}/.venv/bin/alembic" ]] \
  || die_config "${TREE}/.venv has no pip or no alembic"
site_packages >/dev/null || die_config "cannot find exactly one site-packages under ${TREE}/.venv"

exec 9>>"${STATE_DIR}/lock"
if ! flock -n 9; then
  say "another run holds ${STATE_DIR}/lock; leaving this tick to it"
  exit 0
fi
WORK="$(mktemp -d "${STATE_DIR}/work.XXXXXX")"
trap on_exit EXIT

HAVE="$(git -C "${TREE}" rev-parse --verify HEAD 2>/dev/null)" || die_config "cannot read HEAD of ${TREE}"

# An approval is recorded whatever the state, paused and held included: it
# names one hop, from the commit deployed now to the commit approved, and a
# tick uses it only while the instance is still at that first commit.
if [[ -n "${APPROVE}" ]]; then
  git -C "${TREE}" fetch --quiet --no-tags origin "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}" \
    || die_config "cannot fetch ${BRANCH} to resolve ${APPROVE}"
  APPROVE="$(git -C "${TREE}" rev-parse --verify --quiet "${APPROVE}^{commit}")" \
    || die_config "--approve names no commit this clone knows"
  { git -C "${TREE}" merge-base --is-ancestor "${HAVE}" "${APPROVE}" && [[ "${APPROVE}" != "${HAVE}" ]]; } \
    || die_config "--approve ${APPROVE:0:12} is not ahead of the deployed ${HAVE:0:12}"
  git -C "${TREE}" merge-base --is-ancestor "${APPROVE}" "refs/remotes/origin/${BRANCH}" \
    || die_config "--approve ${APPROVE:0:12} is not on ${BRANCH}"
  if dry; then
    say "approving ${HAVE:0:12} -> ${APPROVE:0:12} for this dry run only"
  else
    printf '%s %s %s\n' "${HAVE}" "${APPROVE}" "$(date -Is)" > "${STATE_DIR}/approved"
    rm -f "${STATE_DIR}/last-report"
    log "the author approved the stops of the hop ${HAVE:0:12} -> ${APPROVE:0:12}"
    (( ONCE == 1 )) || exit 0
  fi
fi

if [[ -e "${STATE_DIR}/in-progress" ]] && dry; then
  say "a deploy was interrupted at step $(awk '$1=="step"{print $2}' "${STATE_DIR}/in-progress") (${STATE_DIR}/in-progress); a real tick would hold for the author"
elif [[ -e "${STATE_DIR}/in-progress" ]]; then
  # Nobody else holds the lock, so whoever wrote this is gone.
  HAVE="$(awk '$1=="have"{print $2}' "${STATE_DIR}/in-progress")"
  TARGET="$(awk '$1=="target"{print $2}' "${STATE_DIR}/in-progress")"
  [[ -e "${STATE_DIR}/hold" ]] || hold "a deploy ${HAVE:0:12} -> ${TARGET:0:12} was interrupted at step $(awk '$1=="step"{print $2}' "${STATE_DIR}/in-progress"); the units it had stopped are listed in ${STATE_DIR}/in-progress"
  rm -f "${STATE_DIR}/in-progress"
fi
if [[ -e "${STATE_DIR}/hold" ]]; then
  if dry; then
    say "HELD: $(tail -n +2 "${STATE_DIR}/hold" | paste -sd' ' -); a real tick would do nothing. Showing what it would do once released."
  else
    put_state "held $(awk 'NR==2' "${STATE_DIR}/hold" | cut -c1-200)"
    say "held for the author: $(tail -n +2 "${STATE_DIR}/hold" | paste -sd' ' -); release with --release"
    exit 0
  fi
fi
if [[ -e "${STATE_DIR}/PAUSE" ]]; then
  if (( ONCE == 0 && DRYRUN == 0 )); then
    put_state "paused"
    say "paused ($(head -1 "${STATE_DIR}/PAUSE")); --resume to follow again, --once to act by hand"
    exit 0
  fi
  say "PAUSE is present; acting anyway because this run was started by hand"
fi

# --- where develop is ---------------------------------------------------------------------
REMOTE=""
if ! REMOTE="$(git -C "${TREE}" ls-remote --exit-code origin "refs/heads/${BRANCH}" 2>/dev/null)"; then
  put_state "unreachable ${HAVE}"
  say "cannot read ${BRANCH} from origin; the instance stays at ${HAVE:0:12}"
  exit 0
fi
TIP="$(awk 'NR==1{print $1}' <<<"${REMOTE}")"
[[ "${TIP}" =~ ^[0-9a-f]{40}$ ]] || { put_state "unreachable ${HAVE}"; say "ls-remote gave no sha for ${BRANCH}"; exit 0; }

APPROVED=""
if dry && [[ -n "${APPROVE}" ]]; then
  APPROVED="${APPROVE}"
elif [[ -s "${STATE_DIR}/approved" ]]; then
  read -r approved_have approved_target _ < "${STATE_DIR}/approved"
  if [[ -e "${STATE_DIR}/blocked/${approved_target}" ]]; then
    # Belt and braces for an approval written before the block below dropped it:
    # one naming a blocked target is spent, and honouring it would pin the hop to
    # a commit that cannot run, for ever.
    rm -f "${STATE_DIR}/approved"
    say "the approval named ${approved_target:0:12}, which is blocked; it is spent and dropped"
  elif [[ "${approved_have}" == "${HAVE}" ]]; then
    APPROVED="${approved_target}"
  else
    say "the approval on file was given at ${approved_have:0:12}, not at the deployed ${HAVE:0:12}; ignoring it"
  fi
fi

if [[ "${TIP}" == "${HAVE}" ]]; then
  put_state "in-sync ${HAVE}"
  say "in sync: ${BRANCH} and the instance are both at ${HAVE:0:12}"
  exit 0
fi

if ! git -C "${TREE}" fetch --quiet --no-tags origin "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}"; then
  put_state "unreachable ${HAVE}"
  say "cannot fetch ${BRANCH}; the instance stays at ${HAVE:0:12}"
  exit 0
fi
git -C "${TREE}" cat-file -e "${TIP}^{commit}" 2>/dev/null \
  || { put_state "unreachable ${HAVE}"; say "fetched ${BRANCH} but ${TIP:0:12} is not in the clone"; exit 0; }

finish_refused() {
  put_state "refused ${TARGET:-${TIP}} $(joined , "${REFUSE_KINDS[@]}")"
  report_once "refused ${TARGET:-${TIP}} $(joined , "${REFUSE_KINDS[@]}")" \
    "REFUSED ${HAVE:0:12} -> ${TARGET:-${TIP}}: $(joined ' | ' "${REFUSE[@]}")"
  exit 0
}

if ! git -C "${TREE}" merge-base --is-ancestor "${HAVE}" "${TIP}"; then
  refuse rewritten "${BRANCH} at ${TIP:0:12} no longer contains the deployed ${HAVE:0:12}; the follower moves by fast-forward only, so the author decides"
  finish_refused
fi

TARGET="${TIP}"
if [[ -n "${APPROVED}" ]] && git -C "${TREE}" merge-base --is-ancestor "${APPROVED}" "${TIP}"; then
  TARGET="${APPROVED}"
  [[ "${TARGET}" == "${TIP}" ]] || say "an approval names ${TARGET:0:12}, behind the tip ${TIP:0:12}; this hop stops there"
fi

COMMITS="$(git -C "${TREE}" rev-list --count "${HAVE}..${TARGET}")"
say "${HAVE:0:12} -> ${TARGET:0:12}: ${COMMITS} commits"

# --- refusals: what no approval can lift ---------------------------------------------------
[[ -e "${STATE_DIR}/blocked/${TARGET}" ]] \
  && refuse blocked "${TARGET:0:12} failed before: $(cat "${STATE_DIR}/blocked/${TARGET}"); --unblock it to let a tick try again"
DIRTY="$(git -C "${TREE}" status --porcelain 2>/dev/null | head -5 || true)"
[[ -z "${DIRTY}" ]] \
  || refuse dirty "the tree ${TREE} has changes a checkout would lose ($(paste -sd' ' - <<<"${DIRTY}")); work in a worktree or another clone"
if ! git -C "${FARM}" fetch --quiet origin main; then
  put_state "unreachable ${HAVE}"
  say "cannot fetch agent-farm; the instance stays at ${HAVE:0:12}"
  exit 0
fi
if ! git -C "${FARM}" show "origin/main:${DECL_PATH}" > "${WORK}/declaration.txt" 2>/dev/null; then
  refuse declaration "cannot read ${DECL_PATH} at agent-farm origin/main"
elif ! problem="$(helper declare "${WORK}/declaration.txt" "${HAVE}")"; then
  refuse declaration "${problem#error$'\t'}"
fi
API_STATE="$(unit_state "${API_UNIT}")"
[[ "${API_STATE}" == active ]] \
  || refuse api "${API_UNIT} is ${API_STATE:-unknown}; the follower deploys a running instance and does not start one"
(( ${#REFUSE[@]} == 0 )) || finish_refused

# --- the hop: what it changes ---------------------------------------------------------------
mapfile -t CHANGED < <(git -C "${TREE}" diff --name-only "${HAVE}" "${TARGET}")
RUNTIME_CHANGED=()
INFRA_CHANGED=()
MIGRATION_FILES=()
for path in "${CHANGED[@]}"; do
  case "${path}" in
    apps/web/*|docs/*|tests/*|.github/*|*.md) ;;
    *) RUNTIME_CHANGED+=("${path}") ;;
  esac
  case "${path}" in
    docker-compose*|docker/*|deploy/systemd/*) INFRA_CHANGED+=("${path}") ;;
  esac
  case "${path}" in
    alembic/versions/*.py) MIGRATION_FILES+=("${path}") ;;
  esac
done
RUNTIME=0
(( ${#RUNTIME_CHANGED[@]} == 0 )) || RUNTIME=1
(( ${#INFRA_CHANGED[@]} == 0 )) \
  || stop_for_author "the hop changes the infrastructure: $(joined ' ' "${INFRA_CHANGED[@]}")"

# The frontend is rebuilt when web files changed since the build it serves, not
# since the deployed commit: a build that failed once is retried by the next hop.
FRONTEND_BUILT_AT="$(cat "${STATE_DIR}/frontend-built-at" 2>/dev/null || true)"
git -C "${TREE}" cat-file -e "${FRONTEND_BUILT_AT:-0000}^{commit}" 2>/dev/null || FRONTEND_BUILT_AT="${HAVE}"
WEB_FILES="$(git -C "${TREE}" diff --name-only "${FRONTEND_BUILT_AT}" "${TARGET}" -- apps/web | wc -l)"
NPM_LOCK_MOVED=0
git -C "${TREE}" diff --quiet "${FRONTEND_BUILT_AT}" "${TARGET}" -- apps/web/package-lock.json || NPM_LOCK_MOVED=1
git -C "${TREE}" diff --quiet "${HAVE}" "${TARGET}" -- apps/web/package-lock.json \
  || stop_for_author "packages move in apps/web/package-lock.json; the frontend would need npm ci"

# The Python lock: every git sibling, and anything else that moves.
git -C "${TREE}" show "${HAVE}:poetry.lock" > "${WORK}/lock.have"
git -C "${TREE}" show "${TARGET}:poetry.lock" > "${WORK}/lock.target"
helper lock-diff "${WORK}/lock.have" "${WORK}/lock.target" > "${WORK}/lock-diff.tsv" \
  || die_config "cannot compare the lockfiles: $(cat "${WORK}/lock-diff.tsv")"
SIBLING_NAMES=(); SIBLING_WAS=(); SIBLING_WANT=(); SIBLING_URLS=(); SIBLINGS_MOVED=()
while IFS=$'\t' read -r kind name a b url; do
  case "${kind}" in
    sibling)
      SIBLING_NAMES+=("${name}"); SIBLING_WAS+=("${a}"); SIBLING_WANT+=("${b}"); SIBLING_URLS+=("${url}")
      [[ "${a}" == "${b}" ]] || SIBLINGS_MOVED+=("${name} ${a:0:8} -> ${b:0:8}") ;;
    # The helper writes the whole reason: only it knows where the package comes from.
    stop) stop_for_author "${name} ${a}" ;;
    # A line this script cannot read may be a stop, so it is never skipped.
    *) die_config "the lock comparison printed a line this follower does not read: ${kind} ${name}" ;;
  esac
done < "${WORK}/lock-diff.tsv"

# Every package installed from git that the target's lock names nowhere: those
# the hop takes out of the lock, and any an earlier hop left behind. The
# siblings step uninstalls them, so the environment holds what the lock holds.
LEAVING_NAMES=(); LEAVING_COMMITS=(); LEAVING_URLS=()
helper left-the-lock "$(site_packages)" "${WORK}/lock.target" > "${WORK}/left-the-lock.tsv" \
  || die_config "cannot list the packages installed from git: $(cat "${WORK}/left-the-lock.tsv")"
while IFS=$'\t' read -r name commit url; do
  LEAVING_NAMES+=("${name}"); LEAVING_COMMITS+=("${commit}"); LEAVING_URLS+=("${url}")
done < "${WORK}/left-the-lock.tsv"
# Taking a package away changes what the API and the workers import, as a moved file does.
(( ${#LEAVING_NAMES[@]} == 0 )) || RUNTIME=1

# The migrations: what the database would run, read from the target's files
# against the revision the database is at.
mkdir -p "${WORK}/target"
git -C "${TREE}" archive "${TARGET}" alembic/versions | tar -x -C "${WORK}/target"
PENDING=(); PENDING_FILES=(); MIGRATION_INFO=(); TOUCHED=(); UNSAFE_DOWNGRADES=()
HEAD_REVISION=""
CURRENT_BEFORE=""
DOWNGRADE_SAFE=0
if ! CURRENT_BEFORE="$(db_query "SELECT version_num FROM alembic_version ORDER BY 1" | paste -sd, -)"; then
  defer database "cannot read alembic_version from ${DB_NAME}"
elif ! db_query "SELECT c.relname, (SELECT coalesce(sum(pg_total_relation_size(t.relid)), 0) FROM pg_partition_tree(c.oid) t) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'm') AND NOT c.relispartition" > "${WORK}/sizes.tsv"; then
  defer database "cannot read the table sizes from ${DB_NAME}"
else
  if ! helper migrations --versions "${WORK}/target/alembic/versions" --current "${CURRENT_BEFORE}" \
       --sizes "${WORK}/sizes.tsv" --limit "${SIZE_LIMIT}" \
       --changed "$(joined , "${MIGRATION_FILES[@]}")" > "${WORK}/migrations.tsv"; then
    refuse migrations "the migrations of ${TARGET:0:12} cannot be read: $(cut -f2- "${WORK}/migrations.tsv")"
    finish_refused
  fi
  DOWNGRADE_SAFE=1
  while IFS=$'\t' read -r kind revision a b; do
    case "${kind}" in
      head) HEAD_REVISION="${revision}" ;;
      pending) PENDING+=("${revision}"); PENDING_FILES+=("${a}") ;;
      touch) TOUCHED+=("${revision}:${a}=$(( b / 1048576 ))MiB") ;;
      stop) stop_for_author "migration ${revision} ${a}" ;;
      info) MIGRATION_INFO+=("${a}") ;;
      downgrade) [[ "${a}" == safe ]] || { DOWNGRADE_SAFE=0; UNSAFE_DOWNGRADES+=("${revision}: ${b}"); } ;;
    esac
  done < "${WORK}/migrations.tsv"
fi
for info in "${MIGRATION_INFO[@]}"; do say "note: ${info}"; done

# --- gates: what the next tick may find different --------------------------------------------
AGE=$(( $(date +%s) - $(git -C "${TREE}" show -s --format=%ct "${TARGET}") ))
if (( AGE < MIN_AGE )); then
  defer young "${TARGET:0:12} was committed ${AGE} s ago; a hop waits ${MIN_AGE} s so a burst of merges lands as one"
else
  gate_ok "${TARGET:0:12} is ${AGE} s old"
fi

PRS=()
check_pull_requests() {
  local branch_json="${WORK}/branch.json" required="${WORK}/required.tsv" commit line number head title
  local runs verdict cache before=${#DEFER[@]}
  if ! gh api "repos/${REPO}/branches/${BRANCH}" > "${branch_json}" 2>/dev/null; then
    defer github "cannot read the protection of ${BRANCH} from GitHub"; return 0
  fi
  if ! helper required-checks "${branch_json}" > "${required}"; then
    defer github "$(cut -f2- "${required}")"; return 0
  fi
  mkdir -p "${STATE_DIR}/green"
  while read -r commit; do
    cache="${STATE_DIR}/green/${commit}"
    if [[ -s "${cache}" ]]; then PRS+=("$(cat "${cache}")"); continue; fi
    if ! gh api "repos/${REPO}/commits/${commit}/pulls" > "${WORK}/pulls.json" 2>/dev/null; then
      defer github "cannot read the pull request of ${commit:0:12} from GitHub"; continue
    fi
    if ! line="$(helper pull-request "${WORK}/pulls.json" "${commit}" "${BRANCH}")"; then
      defer no-pull-request "${commit:0:12} reached ${BRANCH} without a merged pull request, so no check can be read for it; the author decides"
      continue
    fi
    IFS=$'\t' read -r number head title <<<"${line}"
    runs="${WORK}/runs-${number}.json"
    if ! gh api --paginate "repos/${REPO}/commits/${head}/check-runs?per_page=100" > "${runs}" 2>/dev/null; then
      defer github "cannot read the checks of pull request #${number}"; continue
    fi
    verdict="$(helper check-runs "${required}" "${runs}" --missing red)" \
      || { defer github "cannot evaluate the checks of #${number}: ${verdict}"; continue; }
    case "$(awk -F'\t' '$1=="verdict"{print $2}' <<<"${verdict}")" in
      green)
        PRS+=("${number}"$'\t'"${title}")
        dry || printf '%s\t%s\n' "${number}" "${title}" > "${cache}" ;;
      pending)
        defer checks-pending "pull request #${number} still runs $(awk -F'\t' '$1=="pending"{printf "%s%s", s, $2; s=", "}' <<<"${verdict}")" ;;
      *)
        defer checks-red "pull request #${number} is not green on ${BRANCH}'s required checks ($(awk -F'\t' '$1=="red"{printf "%s%s: %s", s, $2, $3; s=", "}' <<<"${verdict}")); re-run them on its head, or the author decides" ;;
    esac
  done < <(git -C "${TREE}" rev-list --first-parent --reverse "${HAVE}..${TARGET}")
  (( ${#DEFER[@]} > before )) \
    || gate_ok "${#PRS[@]} pull requests green on the $(wc -l < "${required}") required checks of ${BRANCH}"
}

check_queues() {  # check_queues [every-vhost]
  local vhosts=("/") vhost out busy before=${#DEFER[@]}
  if [[ "${1:-}" == every-vhost ]]; then
    if ! out="$(mq_rows list_vhosts name -- name 2>/dev/null)"; then
      defer broker "cannot list the vhosts of the broker"; return 0
    fi
    mapfile -t vhosts < <(awk -F'\t' 'NF{print $1}' <<<"${out}")
  fi
  for vhost in "${vhosts[@]}"; do
    if ! out="$(mq_rows list_queues -p "${vhost}" name messages_unacknowledged -- name messages_unacknowledged 2>/dev/null)"; then
      defer broker "cannot read the queues of vhost ${vhost}"; continue
    fi
    busy="$(awk -F'\t' '$2 ~ /^[0-9]+$/ && $2 > 0 {printf "%s%s=%s", s, $1, $2; s=", "}' <<<"${out}")"
    [[ -z "${busy}" ]] || defer queues "messages unacknowledged in vhost ${vhost}: ${busy}"
  done
  (( ${#DEFER[@]} > before )) || gate_ok "no message unacknowledged in vhost $(joined ' ' "${vhosts[@]}")"
}

check_jobs() {
  local out count
  if ! out="$(db_query "SELECT status, operation, queue_name, id FROM job WHERE status IN ('QUEUED', 'RUNNING') ORDER BY created_at")"; then
    defer database "cannot count the QUEUED and RUNNING jobs"; return 0
  fi
  if [[ -z "${out}" ]]; then
    gate_ok "no job QUEUED or RUNNING"; return 0
  fi
  count="$(wc -l <<<"${out}")"
  defer jobs "${count} jobs QUEUED or RUNNING and the hop changes what the workers load, e.g. $(head -3 <<<"${out}" | awk -F'\t' '{printf "%s%s %s on %s (%s)", s, $1, $2, $3, substr($4, 1, 8); s="; "}')"
}

check_disk() {
  local path free need=$(( MIN_FREE_GB * 1000000000 )) before=${#DEFER[@]}
  for path in "${BACKUP_DIR}" "${TREE}"; do
    free="$(free_bytes "${path}")"
    if [[ ! "${free}" =~ ^[0-9]+$ ]]; then
      defer disk "cannot measure the free space for ${path}"
    elif (( free < need )); then
      defer disk "$(( free / 1000000000 )) GB free for ${path}; a deploy needs ${MIN_FREE_GB} GB"
    fi
  done
  (( ${#DEFER[@]} > before )) || gate_ok "at least ${MIN_FREE_GB} GB free for the backups and the tree"
}

MIGRATING=0
(( ${#PENDING[@]} == 0 )) || MIGRATING=1
check_pull_requests
if (( MIGRATING )); then check_queues every-vhost; else check_queues; fi
if (( RUNTIME )); then check_jobs; else gate_ok "the hop changes nothing the workers load, so jobs may stay"; fi
check_disk

# The workers, the door and the watchdog, as they are now, which is how they
# will be left.
mapfile -t ACTIVE_WORKERS < <(running_workers)
DOOR_WAS_ACTIVE=0
[[ "$(unit_state "${DOOR_UNIT}")" == active ]] && DOOR_WAS_ACTIVE=1
[[ "$(unit_state "${WATCHDOG_TIMER}")" == active ]] && WATCHDOG_WAS_ACTIVE=1

summary() {
  printf 'hop %s -> %s: %s commits, %s pull requests; runtime %s, web files %s, migrations %s, siblings moving %s, git packages leaving %s\n' \
    "${HAVE:0:12}" "${TARGET:0:12}" "${COMMITS}" "${#PRS[@]}" \
    "$( (( RUNTIME )) && echo changes || echo unchanged)" "${WEB_FILES}" "${#PENDING[@]}" "${#SIBLINGS_MOVED[@]}" \
    "${#LEAVING_NAMES[@]}"
}

APPROVED_STOPS=0
if (( ${#STOPS[@]} > 0 )); then
  if [[ "${APPROVED}" == "${TARGET}" ]]; then
    APPROVED_STOPS=1
    say "the author approved this hop's stops: $(joined ' | ' "${STOPS[@]}")"
  fi
fi

if dry; then
  printf '\nDRY RUN, nothing is changed. %s' "$(summary)"
  printf '\n'
  for line in "${GATES[@]}"; do printf '  gate %s\n' "${line}"; done
  for line in "${STOPS[@]}"; do printf '  stop %s\n' "${line}"; done
  (( ${#STOPS[@]} == 0 )) || printf '  %s\n' \
    "$( (( APPROVED_STOPS )) && echo "the stops above are approved" || echo "a real tick STOPS here until: protea-follow-develop.sh --approve ${TARGET}")"
  (( ${#DEFER[@]} == 0 )) || printf '  a real tick DEFERS here until the gates marked DEFER clear\n'
  printf '\nOnce it may go, a deploy does this, in order:\n'
else
  if (( ${#STOPS[@]} > 0 && APPROVED_STOPS == 0 )); then
    put_state "stopped ${TARGET}"
    report_once "stopped ${TARGET}" \
      "STOPPED for the author, $(summary): $(joined ' | ' "${STOPS[@]}"). To deploy it: protea-follow-develop.sh --approve ${TARGET} --once"
    exit 0
  fi
  if (( ${#DEFER[@]} > 0 )); then
    put_state "deferred ${TARGET} $(joined , "${DEFER_KINDS[@]}")"
    report_once "deferred ${TARGET} $(printf '%s\n' "${DEFER_KINDS[@]}" | sort -u | paste -sd, -)" \
      "deferred ${HAVE:0:12} -> ${TARGET:0:12}: $(joined ' | ' "${DEFER[@]}")"
    exit 0
  fi
  log "DEPLOYING $(summary)"
  log "gates passed: $(joined ' | ' "${GATES[@]#ok     }")"
fi

# ==========================================================================================
# The deploy. In a dry run every step prints what it would do instead.
# ==========================================================================================
SOFT=()   # reported, nothing held: the docs and the frontend keep their previous build
HARD=()   # held for the author: something that runs code is down or wrong
DUMP_FILE=""
DUMP_SHA=""

finish_deferred_now() {  # after something was paused or stopped and put back
  clear_progress
  put_state "deferred ${TARGET} $1"
  report_once "deferred ${TARGET} $1" "deferred ${HAVE:0:12} -> ${TARGET:0:12}: $2"
  exit 0
}

start_units() { (( $# == 0 )) || systemctl --user start "$@"; }
restart_watchdog() { (( WATCHDOG_WAS_ACTIVE == 0 )) || systemctl --user start "${WATCHDOG_TIMER}" || true; }
intake_units() { printf '%s\n' "${API_UNIT}"; (( DOOR_WAS_ACTIVE == 0 )) || printf '%s\n' "${DOOR_UNIT}"; }

#: A worker unit that is not a queue consumer, and the line its own process
#: writes instead. The reaper is a periodic task, not a consumer: it has never
#: written a consumer start line (zero in 30 days), so demanding one held a
#: sound deploy. Its witness is its own line -- proof the process really ran --
#: together with the guard's, which names the tree it was about to import. The
#: guard's line alone would be unsound: the guard runs before exec, so it
#: outlives a process that died right after it.
declare -A NON_CONSUMER_START_LINE=(
  ["protea-worker@reaper.service"]="StaleJobReaper started."
)

# worker_start_line UNIT SINCE_EPOCH: the revision the worker stamped on its
# own start line, the only witness of what that process imported. For a unit in
# NON_CONSUMER_START_LINE, the pair of its own line and the guard's says the
# same thing. The journal is read once and matched in the shell: a pipe into
# ``grep -q`` would report 141 under pipefail when it DID match.
worker_start_revision() {
  local unit="$1" since="$2" lines rev="" marker
  lines="$(journalctl --user -u "${unit}" --since "@${since}" -o cat --no-pager 2>/dev/null || true)"
  rev="$(command grep -ao 'Worker started\. queue=[^ "]* revision=[0-9a-f]*' <<< "${lines}" \
         | tail -1 | sed 's/.* revision=//' || true)"
  marker="${NON_CONSUMER_START_LINE[${unit}]:-}"
  if [[ -z "${rev}" && -n "${marker}" && "${lines}" == *"${marker}"* ]]; then
    rev="$(command grep -ao 'deploy tree is at [0-9a-f]*' <<< "${lines}" | tail -1 | sed 's/.* at //' || true)"
    # The guard abbreviates to 12 characters and the caller compares whole
    # shas, so a short witness would read as "came back on another revision"
    # and the unit would be stopped. Resolve it in the tree it names.
    [[ -z "${rev}" ]] \
      || rev="$(git -C "${TREE}" rev-parse --verify --quiet "${rev}^{commit}" 2>/dev/null || printf '%s' "${rev}")"
  fi
  printf '%s\n' "${rev}"
}

# start_workers_on SHA: start the recorded workers and prove each one imported SHA.
start_workers_on() {
  local want="$1" since unit rev deadline pending=() still=() problems=()
  (( ${#ACTIVE_WORKERS[@]} > 0 )) || return 0
  since="$(date +%s)"
  systemctl --user start "${ACTIVE_WORKERS[@]}" || problems+=("systemctl could not start every worker")
  pending=("${ACTIVE_WORKERS[@]}")
  deadline=$(( since + START_WAIT ))
  while (( ${#pending[@]} > 0 )); do
    still=()
    for unit in "${pending[@]}"; do
      rev="$(worker_start_revision "${unit}" "${since}")"
      if [[ -z "${rev}" ]]; then
        still+=("${unit}")
      elif [[ "${rev}" != "${want}" ]]; then
        systemctl --user stop "${unit}" || true
        problems+=("${unit} came back on ${rev:0:12}, not ${want:0:12}, and was stopped")
      fi
    done
    pending=("${still[@]}")
    (( ${#pending[@]} > 0 )) || break
    (( $(date +%s) < deadline )) || break
    sleep "${POLL}"
  done
  for unit in "${pending[@]}"; do problems+=("${unit} wrote no start line within ${START_WAIT} s"); done
  (( ${#problems[@]} == 0 )) && return 0
  printf '%s\n' "${problems[@]}"
  return 1
}

# rollback REASON: everything back to HAVE, the commit blocked. Called before
# the declaration moves, so the declaration still names HAVE and the workers'
# guard lets them start on it.
rollback() {
  local reason="$1" problem="" now_rev i got
  log "ROLLING BACK ${HAVE:0:12} -> ${TARGET:0:12}: ${reason}"
  mark_progress rollback
  # shellcheck disable=SC2046
  systemctl --user stop $(intake_units) 2>/dev/null || true
  now_rev="$(alembic_revisions current || true)"
  if [[ -z "${now_rev}" ]]; then
    problem="alembic current cannot be read, so the schema was not checked"
  elif [[ "${now_rev}" != "${CURRENT_BEFORE}" ]]; then
    if (( DOWNGRADE_SAFE )) && [[ -n "${CURRENT_BEFORE}" && "${CURRENT_BEFORE}" != *,* ]]; then
      log "downgrading the schema ${now_rev} -> ${CURRENT_BEFORE}"
      alembic_in_tree downgrade "${CURRENT_BEFORE}" || problem="alembic downgrade to ${CURRENT_BEFORE} failed"
      [[ "$(alembic_revisions current || true)" == "${CURRENT_BEFORE}" ]] \
        || problem="${problem:-after the downgrade alembic current is not ${CURRENT_BEFORE}}"
    else
      problem="the schema stays at ${now_rev}: its downgrade is not safe ($(joined '; ' "${UNSAFE_DOWNGRADES[@]}")), so ${HAVE:0:12} runs on the newer schema"
    fi
  fi
  if ! git -C "${TREE}" checkout --quiet --detach "${HAVE}"; then
    hold "ROLLBACK FAILED: cannot check ${HAVE:0:12} out again after: ${reason}. The API, the door and the workers are stopped."
    clear_progress; exit 0
  fi
  read_installed || true
  for i in "${!SIBLING_NAMES[@]}"; do
    [[ "${SIBLING_WAS[$i]}" != - ]] || continue
    got="$(installed_commit "${SIBLING_NAMES[$i]}")"
    [[ "${got}" == "${SIBLING_WAS[$i]}" ]] && continue
    pip_install "${SIBLING_NAMES[$i]}" "${SIBLING_URLS[$i]}" "${SIBLING_WAS[$i]}" \
      || problem="${problem:+${problem}; }reinstalling ${SIBLING_NAMES[$i]} at ${SIBLING_WAS[$i]:0:12} failed"
  done
  # What the siblings step uninstalled comes back at the commit it was built
  # from: the old commit may still import it.
  for i in "${!LEAVING_NAMES[@]}"; do
    got="$(installed_commit "${LEAVING_NAMES[$i]}")"
    [[ "${got}" == "${LEAVING_COMMITS[$i]}" ]] && continue
    pip_install "${LEAVING_NAMES[$i]}" "${LEAVING_URLS[$i]}" "${LEAVING_COMMITS[$i]}" \
      || problem="${problem:+${problem}; }reinstalling ${LEAVING_NAMES[$i]} at ${LEAVING_COMMITS[$i]:0:12} failed"
  done
  read_installed || true
  for i in "${!SIBLING_NAMES[@]}"; do
    [[ "${SIBLING_WAS[$i]}" != - ]] || continue
    got="$(installed_commit "${SIBLING_NAMES[$i]}")"
    [[ "${got}" == "${SIBLING_WAS[$i]}" ]] \
      || problem="${problem:+${problem}; }${SIBLING_NAMES[$i]} is at ${got:-nothing}, not ${SIBLING_WAS[$i]:0:12}"
  done
  for i in "${!LEAVING_NAMES[@]}"; do
    got="$(installed_commit "${LEAVING_NAMES[$i]}")"
    [[ "${got}" == "${LEAVING_COMMITS[$i]}" ]] \
      || problem="${problem:+${problem}; }${LEAVING_NAMES[$i]} is at ${got:-nothing}, not ${LEAVING_COMMITS[$i]:0:12}"
  done
  got=""
  # shellcheck disable=SC2046
  if ! systemctl --user start $(intake_units) || ! got="$(wait_health "${API_URL}" "${HAVE}")"; then
    problem="${problem:+${problem}; }the API does not answer on ${HAVE:0:12}: ${got:-no start}"
  fi
  got="$(start_workers_on "${HAVE}")" || problem="${problem:+${problem}; }$(paste -sd';' - <<<"${got}")"
  restart_watchdog
  printf '%s %s\n' "$(date -Is)" "${reason}" > "${STATE_DIR}/blocked/${TARGET}"
  # An approval names ONE hop. Once its target is blocked that hop will never
  # run, and an approval left on file pins every later tick to the blocked sha
  # instead of the tip: the instance then refuses for ever, reporting only that
  # the commit failed before, with nothing saying the approval is why. Measured
  # here on 2026-11-30: a rollback at 11:58 left the 11:10 approval on file and
  # every tick until 13:35 refused a tip that had moved on fifteen commits.
  [[ ! -s "${STATE_DIR}/approved" ]] \
    || [[ "$(awk '{print $2}' "${STATE_DIR}/approved")" != "${TARGET}" ]] \
    || { rm -f "${STATE_DIR}/approved"; log "the approval of ${TARGET:0:12} is dropped with the block"; }
  clear_progress
  if [[ -n "${problem}" ]]; then
    hold "rolled ${TARGET:0:12} back after: ${reason}. But: ${problem}"
  else
    put_state "rolled-back ${TARGET}"
    log "rolled back to ${HAVE:0:12} and blocked ${TARGET:0:12}: ${reason}"
  fi
  exit 0
}

step_dump() {
  if (( ! MIGRATING )); then
    dry && plan "no migration is pending, so no catalog dump"
    return 0
  fi
  local name
  name="catalog-$(date -u +%Y%m%dT%H%M%SZ)-${HAVE:0:12}-${TARGET:0:12}.dump"
  if dry; then
    plan "dump the catalog into ${BACKUP_DIR}/catalog/${name}: the schema and every table's data but ${DUMP_EXCLUDED_DATA[*]}; read it back with pg_restore --list, record its sha256, keep the newest ${KEEP_DUMPS}"
    DUMP_FILE="${BACKUP_DIR}/catalog/${name}"
    DUMP_SHA="(computed when it is written)"
    return 0
  fi
  mark_progress dump
  if ! DUMP_FILE="$(make_dump catalog "${BACKUP_DIR}/catalog" "${name}" "before ${HAVE:0:12} -> ${TARGET:0:12}, alembic ${CURRENT_BEFORE} -> ${HEAD_REVISION}")"; then
    finish_deferred_now backup "the catalog dump failed, so nothing was touched"
  fi
  DUMP_SHA="$(awk '{print $1}' "${DUMP_FILE}.sha256")"
  keep_newest "${BACKUP_DIR}/catalog" 'catalog-*.dump' "${KEEP_DUMPS}"
  local free
  free="$(free_bytes "${BACKUP_DIR}")"
  (( free >= MIN_FREE_GB * 1000000000 )) \
    || finish_deferred_now disk "after the dump only $(( free / 1000000000 )) GB are free, under ${MIN_FREE_GB}; the dump is kept, nothing else was touched"
}

step_pause_watchdog() {
  if dry; then
    plan "pause the watchdog: stop ${WATCHDOG_TIMER} ($( (( WATCHDOG_WAS_ACTIVE )) && echo active || echo 'not active, stays so')) and let a running ${WATCHDOG_SERVICE} end"
    return 0
  fi
  mark_progress pause-watchdog
  if (( WATCHDOG_WAS_ACTIVE )); then
    systemctl --user stop "${WATCHDOG_TIMER}" || finish_deferred_now watchdog "could not stop ${WATCHDOG_TIMER}"
  fi
  local deadline=$(( $(date +%s) + 150 ))
  while [[ "$(unit_state "${WATCHDOG_SERVICE}")" =~ ^(active|activating|deactivating)$ ]] && (( $(date +%s) < deadline )); do
    sleep "${POLL}"
  done
  if [[ "$(unit_state "${WATCHDOG_SERVICE}")" =~ ^(active|activating)$ ]]; then
    systemctl --user stop "${WATCHDOG_SERVICE}" || true
  fi
}

step_stop_intake() {
  if dry; then
    plan "stop $(intake_units | paste -sd' ' -) so no job arrives while the gates are asked again$( (( DOOR_WAS_ACTIVE )) || echo "; ${DOOR_UNIT} is not active and stays so")"
    return 0
  fi
  mark_progress stop-intake
  # shellcheck disable=SC2046
  if ! systemctl --user stop $(intake_units); then
    # shellcheck disable=SC2046
    systemctl --user start $(intake_units) || true
    restart_watchdog
    finish_deferred_now units "could not stop the API and the door; started them again"
  fi
}

step_recheck() {
  if dry; then
    plan "ask again, with nothing arriving: no message unacknowledged$( (( MIGRATING )) && echo ' in any vhost')$( (( RUNTIME )) && echo ', no job QUEUED or RUNNING')"
    return 0
  fi
  DEFER=(); DEFER_KINDS=()
  if (( MIGRATING )); then check_queues every-vhost; else check_queues; fi
  (( RUNTIME == 0 )) || check_jobs
  if (( ${#DEFER[@]} > 0 )); then
    # shellcheck disable=SC2046
    systemctl --user start $(intake_units) || true
    restart_watchdog
    finish_deferred_now "$(joined , "${DEFER_KINDS[@]}")" "with the API stopped: $(joined ' | ' "${DEFER[@]}"); the API and the door are back"
  fi
}

step_stop_workers() {
  if dry; then
    plan "stop the workers that run: ${ACTIVE_WORKERS[*]:-none}"
    return 0
  fi
  mark_progress stop-workers
  (( ${#ACTIVE_WORKERS[@]} > 0 )) || return 0
  if ! systemctl --user stop "${ACTIVE_WORKERS[@]}"; then
    start_units "${ACTIVE_WORKERS[@]}" || true
    # shellcheck disable=SC2046
    systemctl --user start $(intake_units) || true
    restart_watchdog
    finish_deferred_now units "could not stop every worker; started everything again"
  fi
}

step_checkout() {
  if dry; then
    plan "check ${TARGET} out, detached, in ${TREE} (refused if the tree is dirty by then)"
    return 0
  fi
  mark_progress checkout
  if [[ -n "$(git -C "${TREE}" status --porcelain)" ]] || ! git -C "${TREE}" checkout --quiet --detach "${TARGET}"; then
    start_units "${ACTIVE_WORKERS[@]}" || true
    # shellcheck disable=SC2046
    systemctl --user start $(intake_units) || true
    restart_watchdog
    clear_progress
    hold "the checkout of ${TARGET:0:12} was refused or failed (a dirty tree?); everything was started again on ${HAVE:0:12}"
    exit 0
  fi
  log "the tree is at ${TARGET:0:12}"
}

# packages_to_change: how many packages the siblings step installs or
# uninstalls, against the installed.tsv read last.
packages_to_change() {
  local i count=${#LEAVING_NAMES[@]}
  for i in "${!SIBLING_NAMES[@]}"; do
    [[ "$(installed_commit "${SIBLING_NAMES[$i]}")" == "${SIBLING_WANT[$i]}" ]] || count=$(( count + 1 ))
  done
  printf '%s\n' "${count}"
}

# problems_of KIND: the problems of that kind in the last pip check comparison,
# joined, each without the full stop pip ends it with.
problems_of() {
  awk -F'\t' -v k="$1" '$1 == k {sub(/\.$/, "", $2); printf "%s%s", s, $2; s = "; "} END {if (s != "") print ""}' \
    "${WORK}/pip-check.tsv"
}

step_siblings() {
  local i got torch_before changing now broken
  if dry; then
    read_installed || true
    changing="$(packages_to_change)"
    for i in "${!SIBLING_NAMES[@]}"; do
      got="$(installed_commit "${SIBLING_NAMES[$i]}")"
      [[ "${got}" == "${SIBLING_WANT[$i]}" ]] && continue
      plan "pip install --no-deps --force-reinstall '${SIBLING_NAMES[$i]} @ git+${SIBLING_URLS[$i]}@${SIBLING_WANT[$i]}' (installed: ${got:-nothing})"
    done
    plan "verify all ${#SIBLING_NAMES[@]} siblings by their direct_url.json, and that torch ($(torch_identity)) did not move"
    for i in "${!LEAVING_NAMES[@]}"; do
      plan "pip uninstall ${LEAVING_NAMES[$i]}: installed from git at ${LEAVING_COMMITS[$i]:0:12}, and the lock of ${TARGET:0:12} does not name it; then verify it is gone"
    done
    if (( changing > 0 )); then
      pip_check > "${WORK}/pip-check.after"
      helper pip-check /dev/null "${WORK}/pip-check.after" > "${WORK}/pip-check.tsv" || true
      now="$(problems_of new)"
      plan "pip check before and after these changes; a problem only the second finds rolls the hop back (it finds now: ${now:-no problem})"
    fi
    return 0
  fi
  mark_progress siblings
  torch_before="$(torch_identity)"
  read_installed || rollback "cannot read the installed siblings"
  changing="$(packages_to_change)"
  (( changing == 0 )) || pip_check > "${WORK}/pip-check.before"
  for i in "${!SIBLING_NAMES[@]}"; do
    got="$(installed_commit "${SIBLING_NAMES[$i]}")"
    [[ "${got}" == "${SIBLING_WANT[$i]}" ]] && continue
    log "installing ${SIBLING_NAMES[$i]} ${got:0:12} -> ${SIBLING_WANT[$i]:0:12}"
    pip_install "${SIBLING_NAMES[$i]}" "${SIBLING_URLS[$i]}" "${SIBLING_WANT[$i]}" \
      || rollback "installing ${SIBLING_NAMES[$i]} at ${SIBLING_WANT[$i]:0:12} failed"
  done
  read_installed || rollback "cannot read the installed siblings after installing"
  for i in "${!SIBLING_NAMES[@]}"; do
    got="$(installed_commit "${SIBLING_NAMES[$i]}")"
    [[ "${got}" == "${SIBLING_WANT[$i]}" ]] \
      || rollback "${SIBLING_NAMES[$i]} is at ${got:-nothing} after installing, not ${SIBLING_WANT[$i]:0:12}"
  done
  for i in "${!LEAVING_NAMES[@]}"; do
    log "uninstalling ${LEAVING_NAMES[$i]} ${LEAVING_COMMITS[$i]:0:12}: the lock of ${TARGET:0:12} does not name it"
    pip_uninstall "${LEAVING_NAMES[$i]}" || rollback "uninstalling ${LEAVING_NAMES[$i]} failed"
  done
  if (( ${#LEAVING_NAMES[@]} > 0 )); then
    read_installed || rollback "cannot read the installed packages after uninstalling"
    for i in "${!LEAVING_NAMES[@]}"; do
      got="$(installed_commit "${LEAVING_NAMES[$i]}")"
      [[ -z "${got}" ]] || rollback "${LEAVING_NAMES[$i]} is still installed, at ${got:0:12}, after uninstalling it"
    done
  fi
  if (( changing > 0 )); then
    pip_check > "${WORK}/pip-check.after"
    helper pip-check "${WORK}/pip-check.before" "${WORK}/pip-check.after" > "${WORK}/pip-check.tsv" \
      || rollback "cannot compare what pip check found before and after: $(cut -f2- "${WORK}/pip-check.tsv")"
    broken="$(problems_of new)"
    [[ -z "${broken}" ]] || rollback "pip check finds what the hop broke: ${broken}"
    [[ -z "$(problems_of gone)" ]] || log "pip check no longer finds: $(problems_of gone)"
    [[ -z "$(problems_of kept)" ]] || SOFT+=("pip check: still broken from before the hop: $(problems_of kept)")
  fi
  [[ "$(torch_identity)" == "${torch_before}" ]] \
    || rollback "torch moved from ${torch_before} to $(torch_identity) while installing the siblings"
  log "all ${#SIBLING_NAMES[@]} siblings match the lock of ${TARGET:0:12}$( (( ${#LEAVING_NAMES[@]} == 0 )) || echo ", and the ${#LEAVING_NAMES[@]} packages from git it does not name are uninstalled")"
}

step_migrate() {
  if dry; then
    if (( MIGRATING )); then
      plan "alembic upgrade head with lock_timeout=${LOCK_TIMEOUT}, in one transaction: ${PENDING[*]} (${CURRENT_BEFORE} -> ${HEAD_REVISION}); touches $(joined ' ' "${TOUCHED[@]}"); downgrade $( (( DOWNGRADE_SAFE )) && echo safe || echo "NOT safe: $(joined '; ' "${UNSAFE_DOWNGRADES[@]}")")"
    fi
    plan "check that alembic current equals alembic heads (${HEAD_REVISION:-?})"
    return 0
  fi
  if (( MIGRATING )); then
    mark_progress migrate
    log "migrating ${CURRENT_BEFORE} -> ${HEAD_REVISION}: ${PENDING[*]}"
    alembic_in_tree upgrade head || rollback "alembic upgrade head failed; its transaction rolled back"
  fi
  local current heads
  current="$(alembic_revisions current || true)"
  heads="$(alembic_revisions heads || true)"
  [[ -n "${current}" && "${current}" == "${heads}" ]] \
    || rollback "alembic current is '${current}' and heads is '${heads}'"
  (( MIGRATING == 0 )) || log "the database is at ${current}"
}

step_start_intake() {
  local problems
  if dry; then
    plan "start $(intake_units | paste -sd' ' -); /health must report code_revision ${TARGET:0:12} within ${HEALTH_WAIT} s, /health/ready must answer"
    return 0
  fi
  mark_progress start-intake
  # shellcheck disable=SC2046
  systemctl --user start $(intake_units) || rollback "the API or the door would not start on ${TARGET:0:12}"
  problems="$(wait_health "${API_URL}" "${TARGET}")" \
    || rollback "the API does not answer on ${TARGET:0:12}: ${problems}"
  curl -sf -m 30 "${API_URL}/health/ready" >/dev/null \
    || rollback "the API answers but /health/ready does not: the database, the broker or the store"
  if (( DOOR_WAS_ACTIVE )); then
    problems="$(wait_health "${DOOR_URL}" "${TARGET}")" \
      || rollback "the door does not answer on ${TARGET:0:12}: ${problems}"
  fi
  log "the API$( (( DOOR_WAS_ACTIVE )) && echo ' and the door') answer on ${TARGET:0:12}"
}

contracts_commit() {
  local i
  for i in "${!SIBLING_NAMES[@]}"; do
    [[ "${SIBLING_NAMES[$i]}" == protea-contracts ]] && { printf '%s %s\n' "${SIBLING_WANT[$i]}" "${SIBLING_URLS[$i]}"; return 0; }
  done
  return 1
}

step_docs() {
  local contracts want url siblings="${STATE_DIR}/siblings"
  contracts="$(contracts_commit || true)"
  read -r want url <<<"${contracts:-- -}"
  if dry; then
    plan "rebuild the documentation of ${TARGET:0:12} with scripts/deploy-docs.sh, against protea-contracts at ${want:0:12} in ${siblings}"
    return 0
  fi
  mark_progress docs
  if [[ "${want}" != - ]]; then
    if { [[ -d "${siblings}/protea-contracts/.git" ]] || git clone --quiet "${url}" "${siblings}/protea-contracts"; } \
       && git -C "${siblings}/protea-contracts" fetch --quiet origin \
       && git -C "${siblings}/protea-contracts" checkout --quiet --detach "${want}"; then
      :
    else
      SOFT+=("docs: cannot place protea-contracts at ${want:0:12} for the build")
      return 0
    fi
  fi
  if SIBLINGS_DIR="${siblings}" bash "${TREE}/scripts/deploy-docs.sh" >&2; then
    log "the documentation is built from ${TARGET:0:12}"
  else
    SOFT+=("docs: deploy-docs.sh failed and kept the previous build")
  fi
}

step_frontend() {
  if dry; then
    if (( WEB_FILES > 0 )); then
      plan "rebuild the frontend with scripts/deploy-frontend.sh: ${WEB_FILES} web files changed since ${FRONTEND_BUILT_AT:0:12}$( (( NPM_LOCK_MOVED )) && echo ', after npm ci')"
    else
      plan "keep the frontend build: no web file changed since ${FRONTEND_BUILT_AT:0:12}"
    fi
    return 0
  fi
  [[ -s "${STATE_DIR}/frontend-built-at" ]] || printf '%s\n' "${FRONTEND_BUILT_AT}" > "${STATE_DIR}/frontend-built-at"
  (( WEB_FILES > 0 )) || return 0
  mark_progress frontend
  if (( NPM_LOCK_MOVED )) && ! ( cd "${TREE}/apps/web" && npm ci --no-audit --no-fund >&2 ); then
    SOFT+=("frontend: npm ci failed, so the frontend was not rebuilt")
    return 0
  fi
  if bash "${TREE}/scripts/deploy-frontend.sh" >&2; then
    printf '%s\n' "${TARGET}" > "${STATE_DIR}/frontend-built-at"
    log "the frontend is built from ${TARGET:0:12}"
  else
    SOFT+=("frontend: deploy-frontend.sh failed and kept serving the previous build")
  fi
}

# The backticks below are Markdown for the pull request body, not shell.
# shellcheck disable=SC2016
compose_declaration() {
  local numbers moved uninstalled i line lines=() leaving=()
  numbers="$(for pr in "${PRS[@]}"; do printf '#%s\n' "${pr%%$'\t'*}"; done | paste -sd' ' -)"
  moved="$(joined ', ' "${SIBLINGS_MOVED[@]}")"
  for i in "${!LEAVING_NAMES[@]}"; do leaving+=("${LEAVING_NAMES[$i]} ${LEAVING_COMMITS[$i]:0:8}"); done
  uninstalled="$(joined ', ' "${leaving[@]}")"
  lines+=("$(date '+%Y-%m-%d %H:%M %Z'), the develop follower: ${HAVE:0:12} -> ${TARGET:0:12}.")
  lines+=("Pull requests: ${numbers:-none}.")
  if (( MIGRATING )); then
    lines+=("Migrations applied: ${PENDING[*]}; catalog dump $(basename "${DUMP_FILE:-none}"), sha256 ${DUMP_SHA:-none}.")
  else
    lines+=("Migrations applied: none.")
  fi
  lines+=("Siblings moved: ${moved:-none}.")
  [[ -z "${uninstalled}" ]] || lines+=("Uninstalled, as the lock does not name them: ${uninstalled}.")
  (( APPROVED_STOPS == 0 )) || lines+=("Stops approved by the author: $(joined '; ' "${STOPS[@]}").")
  lines+=("Checked before this line moved: the API$( (( DOOR_WAS_ACTIVE )) && echo ' and the door') answer on ${TARGET:0:12}, and alembic current equals head ${HEAD_REVISION}.")
  for line in "${lines[@]}"; do
    printf '%s\n' "${line}" | fold -s -w 74 | sed -e 's/ *$//' -e '2,$s/^/  /'
  done > "${WORK}/note.txt"
  {
    printf 'Declare %s: the public instance follows develop\n\n' "${TARGET:0:12}"
    cat "${WORK}/note.txt"
  } > "${WORK}/message.txt"
  {
    printf 'The develop follower on the laptop moved the public instance from `%s` to `%s` and declares it here, so the workers can start: their revision guard reads this file.\n\n' "${HAVE}" "${TARGET}"
    printf '| | |\n|---|---|\n'
    printf '| Migrations | %s |\n' "$( (( MIGRATING )) && echo "${PENDING[*]}, alembic head \`${HEAD_REVISION}\`" || echo none)"
    (( MIGRATING == 0 )) || printf '| Catalog dump | `%s`, sha256 `%s` |\n' "$(basename "${DUMP_FILE}")" "${DUMP_SHA}"
    printf '| Siblings moved | %s |\n' "${moved:-none}"
    [[ -z "${uninstalled}" ]] || printf '| Uninstalled, as the lock does not name them | %s |\n' "${uninstalled}"
    (( APPROVED_STOPS == 0 )) || printf '| Stops approved by the author | %s |\n' "$(joined '; ' "${STOPS[@]}")"
    printf '\nPull requests in this hop, each green on the required checks of `%s`:\n\n' "${BRANCH}"
    for pr in "${PRS[@]}"; do printf -- '- #%s %s\n' "${pr%%$'\t'*}" "${pr#*$'\t'}"; done
    printf '\nChecked before declaring: the API%s answer on `%s`, and alembic current equals head `%s`.\n' \
      "$( (( DOOR_WAS_ACTIVE )) && echo ' and the door')" "${TARGET:0:12}" "${HEAD_REVISION}"
    (( MIGRATING == 0 )) || printf '\nThe door clone on the desktop must follow to `%s` before its workers start against this schema.\n' "${TARGET:0:12}"
  } > "${WORK}/body.md"
}

# declaration_merged NUMBER: wait for the pull request's required checks, merge it.
merge_declaration() {
  local number="$1" deadline head verdict state
  if ! gh api "repos/${FARM_REPO}/branches/main" > "${WORK}/farm-branch.json" 2>/dev/null \
     || ! helper required-checks "${WORK}/farm-branch.json" > "${WORK}/farm-required.tsv"; then
    echo "cannot read the required checks of agent-farm main"; return 1
  fi
  deadline=$(( $(date +%s) + MERGE_WAIT ))
  while :; do
    head="$(gh pr view "${number}" --repo "${FARM_REPO}" --json headRefOid --jq .headRefOid 2>/dev/null || true)"
    if [[ -n "${head}" ]] && gh api --paginate "repos/${FARM_REPO}/commits/${head}/check-runs?per_page=100" > "${WORK}/farm-runs.json" 2>/dev/null; then
      verdict="$(helper check-runs "${WORK}/farm-required.tsv" "${WORK}/farm-runs.json" --missing pending | awk -F'\t' '$1=="verdict"{print $2}')"
      case "${verdict}" in
        green) break ;;
        red) echo "a required check of agent-farm #${number} failed"; return 1 ;;
      esac
    fi
    (( $(date +%s) < deadline )) || { echo "agent-farm #${number} was not green within ${MERGE_WAIT} s"; return 1; }
    sleep "${POLL}"
  done
  gh pr merge "${number}" --repo "${FARM_REPO}" --squash >/dev/null 2>&1 \
    || { echo "gh pr merge ${number} refused"; return 1; }
  state="$(gh pr view "${number}" --repo "${FARM_REPO}" --json state --jq .state 2>/dev/null || true)"
  [[ "${state}" == MERGED ]] || { echo "agent-farm #${number} is ${state:-unknown}, not MERGED"; return 1; }
}

step_declare() {
  local branch="follow-develop/declare-${TARGET:0:12}" base url number problem declared
  compose_declaration
  if dry; then
    plan "declare it: a pull request in ${FARM_REPO} from ${branch} moving coordinator and schema-applied to ${TARGET:0:12}, merged once its required checks pass (up to ${MERGE_WAIT} s), then fetch ${FARM}. The note it adds:"
    sed 's/^/          # /' "${WORK}/note.txt"
    return 0
  fi
  mark_progress declare
  declaration_failed() {
    hold "the declaration of ${TARGET:0:12} did not merge: $1. The instance runs ${TARGET:0:12} with the API$( (( DOOR_WAS_ACTIVE )) && echo ' and the door') up; the workers (${ACTIVE_WORKERS[*]:-none}) are DOWN and the watchdog is paused, because their guard would refuse them against the old declaration. Merge the declaration, fetch ${FARM}, start them and ${WATCHDOG_TIMER}, then --release."
    clear_progress
    exit 0
  }
  git -C "${FARM}" fetch --quiet origin main || declaration_failed "cannot fetch agent-farm"
  base="$(git -C "${FARM}" rev-parse --verify origin/main)" || declaration_failed "agent-farm has no origin/main"
  FARM_WORKTREE="${WORK}/farm"
  git -C "${FARM}" worktree add --quiet --detach "${FARM_WORKTREE}" "${base}" \
    || declaration_failed "cannot add a worktree of ${FARM}"
  helper declare "${FARM_WORKTREE}/${DECL_PATH}" "${HAVE}" "${TARGET}" --note "${WORK}/note.txt" > "${WORK}/declaration.new" \
    || declaration_failed "$(cut -f2- "${WORK}/declaration.new")"
  mv "${WORK}/declaration.new" "${FARM_WORKTREE}/${DECL_PATH}"
  if ! git -C "${FARM_WORKTREE}" add -- "${DECL_PATH}" \
     || ! git -C "${FARM_WORKTREE}" commit --quiet -F "${WORK}/message.txt"; then
    declaration_failed "cannot commit the declaration"
  fi
  git -C "${FARM_WORKTREE}" push --quiet --force origin "HEAD:refs/heads/${branch}" \
    || declaration_failed "cannot push ${branch}"
  number="$(gh pr list --repo "${FARM_REPO}" --head "${branch}" --state open --json number --jq '.[0].number' 2>/dev/null || true)"
  if [[ -z "${number}" ]]; then
    url="$(gh pr create --repo "${FARM_REPO}" --base main --head "${branch}" \
             --title "Declare ${TARGET:0:12}: the public instance follows develop" --body-file "${WORK}/body.md")" \
      || declaration_failed "gh pr create refused"
    number="${url##*/}"
  fi
  [[ "${number}" =~ ^[0-9]+$ ]] || declaration_failed "no pull request number for ${branch}"
  log "declaration pull request ${FARM_REPO}#${number}"
  problem="$(merge_declaration "${number}")" || declaration_failed "${problem}"
  git -C "${FARM}" fetch --quiet origin || declaration_failed "merged, but cannot fetch agent-farm afterwards"
  declared="$(git -C "${FARM}" show "origin/main:${DECL_PATH}" 2>/dev/null | awk '$1=="coordinator" || $1=="schema-applied" {print $1 "=" $2}' | sort | paste -sd' ' -)"
  [[ "${declared}" == "coordinator=${TARGET} schema-applied=${TARGET}" ]] \
    || declaration_failed "merged, but origin/main declares ${declared}"
  git -C "${FARM}" worktree remove --force "${FARM_WORKTREE}" >/dev/null 2>&1 || true
  FARM_WORKTREE=""
  log "declared ${TARGET:0:12} in ${FARM_REPO}#${number}"
}

step_start_workers() {
  local problems
  if dry; then
    plan "start the workers again (${#ACTIVE_WORKERS[@]}); each must write 'Worker started ... revision=${TARGET:0:12}' within ${START_WAIT} s, and one on another revision is stopped"
    return 0
  fi
  mark_progress start-workers
  problems="$(start_workers_on "${TARGET}")" || while read -r line; do HARD+=("worker: ${line}"); done <<<"${problems}"
}

step_resume_watchdog() {
  if dry; then
    (( WATCHDOG_WAS_ACTIVE == 0 )) || plan "resume the watchdog: start ${WATCHDOG_TIMER}"
    return 0
  fi
  if (( WATCHDOG_WAS_ACTIVE )); then
    systemctl --user start "${WATCHDOG_TIMER}" || HARD+=("watchdog: ${WATCHDOG_TIMER} would not start")
  fi
}

ping_job() {
  local key id status deadline answer
  [[ -r "${API_KEY_FILE}" ]] || { echo "no operator key at ${API_KEY_FILE}"; return 1; }
  key="$(tr -d '[:space:]' < "${API_KEY_FILE}")"
  # The key reaches curl on its standard input, never on a command line.
  answer="$(printf 'header = "X-Api-Key: %s"\n' "${key}" | curl -sS -m 20 --config - -X POST \
              -H 'Content-Type: application/json' \
              --data "{\"operation\":\"ping\",\"queue_name\":\"protea.ping\",\"payload\":{\"follow_develop\":\"${TARGET}\",\"at\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}" \
              "${API_URL}/v1/jobs" 2>&1)" || { echo "POST /v1/jobs failed: ${answer}"; return 1; }
  id="$(helper json-field id <<<"${answer}" 2>/dev/null || true)"
  [[ -n "${id}" ]] || { echo "POST /v1/jobs gave no job id: $(cut -c1-200 <<<"${answer}")"; return 1; }
  deadline=$(( $(date +%s) + PING_WAIT ))
  while :; do
    status="$(curl -sf -m 10 "${API_URL}/v1/jobs/${id}" 2>/dev/null | helper json-field status 2>/dev/null || true)"
    case "${status}" in
      SUCCEEDED) return 0 ;;
      FAILED|CANCELLED) echo "ping ${id} ended ${status}"; return 1 ;;
    esac
    (( $(date +%s) < deadline )) || { echo "ping ${id} is ${status:-unreadable} after ${PING_WAIT} s"; return 1; }
    sleep "${POLL}"
  done
}

step_verify() {
  local problems code attempt
  if dry; then
    plan "verify: /health of the API and the door name ${TARGET:0:12} as code, declaration and docs with both flags true; scripts/deploy-check.sh with PROTEA_PROBE_PATH=${PROBE_PATH}; a ping job SUCCEEDS; ${PUBLIC_URL} answers 200"
    [[ -r "${API_KEY_FILE}" ]] \
      || printf '      WARNING: there is no operator key at %s, so the ping check would fail and hold the deploy\n' "${API_KEY_FILE}"
    plan "append the outcome to ${LOG}"
    return 0
  fi
  mark_progress verify
  problems="$(wait_health "${API_URL}" "${TARGET}" --declared)" || HARD+=("API /health: ${problems}")
  problems="$(wait_health "${API_URL}" "${TARGET}" --docs)" || SOFT+=("API /health: ${problems}")
  if (( DOOR_WAS_ACTIVE )); then
    problems="$(wait_health "${DOOR_URL}" "${TARGET}" --declared)" || HARD+=("door /health: ${problems}")
  fi
  if ! problems="$(PROTEA_PROBE_PATH="${PROBE_PATH}" PROTEA_FRONTEND_URL="${FRONTEND_URL}" PROTEA_API_URL="${API_URL}" \
                   bash "${TREE}/scripts/deploy-check.sh" 2>&1)"; then
    SOFT+=("deploy-check: $(command grep -E '^\s+FAIL' <<<"${problems}" | sed 's/^ *FAIL *//' | paste -sd';' - | cut -c1-400)")
  fi
  problems="$(ping_job)" || HARD+=("ping: ${problems}")
  for attempt in 1 2 3 4 5; do
    code="$(curl -s -o /dev/null -w '%{http_code}' -m 30 "${PUBLIC_URL}" 2>/dev/null || true)"
    [[ "${code}" == 200 ]] && break
    (( attempt == 5 )) || sleep "${POLL}"
  done
  [[ "${code}" == 200 ]] || HARD+=("public: ${PUBLIC_URL} answers ${code:-nothing}")
}

finish_deploy() {
  dry && return 0
  clear_progress
  [[ ! -s "${STATE_DIR}/approved" ]] || [[ "$(awk '{print $2}' "${STATE_DIR}/approved")" != "${TARGET}" ]] \
    || rm -f "${STATE_DIR}/approved"
  local soft=""
  (( ${#SOFT[@]} == 0 )) || soft=" Reported: $(joined ' | ' "${SOFT[@]}")."
  if (( ${#HARD[@]} > 0 )); then
    put_state "deployed-unverified ${TARGET}"
    hold "deployed ${TARGET:0:12} and declared it, but verification failed: $(joined ' | ' "${HARD[@]}").${soft}"
  else
    put_state "deployed ${TARGET}"
    log "DEPLOYED ${TARGET:0:12}: $(summary | sed 's/^hop //').${soft}"
  fi
  rm -f "${STATE_DIR}/last-report"
}

step_dump
step_pause_watchdog
step_stop_intake
step_recheck
step_stop_workers
step_checkout
step_siblings
step_migrate
step_start_intake
step_docs
step_frontend
step_declare
step_start_workers
step_resume_watchdog
step_verify
finish_deploy
exit 0
