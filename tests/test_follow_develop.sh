#!/usr/bin/env bash
# The scenarios, and the helpers only they call, run by name from the loop at
# the end, which shellcheck cannot follow.
# shellcheck disable=SC2329
#
# tests/test_follow_develop.sh: the develop follower's decisions, end to end,
# against stand-ins, and the compute node's sync where it makes the same ones.
#
# Every scenario builds a world of its own in a temporary directory: a bare
# PROTEA origin whose develop the test moves, a deploy tree cloned from it
# with a fake virtual environment, a bare agent-farm origin with its clone
# and the declaration, and a protea-contracts origin for the docs step. git is
# the real one behind a recording stand-in; gh, docker (psql, pg_dump and
# rabbitmqctl inside it), pg_restore, systemctl, journalctl and curl are
# stand-ins from tests/fixtures/follow_develop/bin, which answer from files the
# scenario writes. No service, database or network is touched.
#
# Run from anywhere:   bash tests/test_follow_develop.sh [SCENARIO...]
# Discovered by pytest through tests/test_follow_develop_pyshim.py.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"
FOLLOWER="${REPO_ROOT}/scripts/services/protea-follow-develop.sh"
NODE_SYNC="${REPO_ROOT}/scripts/services/protea-node-sync.sh"
STANDINS="${HERE}/fixtures/follow_develop/bin"
REAL_GIT="$(command -v git)"
ORIGINAL_PATH="${PATH}"
ORIGINAL_HOME="${HOME}"
export REAL_GIT

PASS=0
FAIL=0
FAILED=()
WORLDS=()

ok() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); FAILED+=("${SCENARIO}: $1"); printf '  FAIL  %s\n' "$1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | sed 's/^/        | /' | head -40; }
expect_contains() { if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1 (missing: $2)" "$3"; fi; }
expect_missing() { if [[ "$3" != *"$2"* ]]; then ok "$1"; else bad "$1 (present: $2)" "$3"; fi; }
expect_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }
expect_file() { if [[ -e "$2" ]]; then ok "$1"; else bad "$1 (no $2)"; fi; }
expect_no_file() { if [[ ! -e "$2" ]]; then ok "$1"; else bad "$1 ($2 exists)"; fi; }
file_text() { cat "$1" 2>/dev/null || true; }

cleanup() {
  local world
  for world in "${WORLDS[@]}"; do rm -rf "${world}"; done
}
trap cleanup EXIT

# --- a world --------------------------------------------------------------------------
quiet_git() { "${REAL_GIT}" "$@" >/dev/null 2>&1; }

write_lock() {  # write_lock FILE METHOD_SHA CONTRACTS_SHA NUMPY_VERSION [RUNNERS_SHA]
  {
    write_packages "$@"
    [[ -z "${5:-}" ]] || cat <<EOF
[[package]]
name = "protea-runners"
version = "0.0.1"
description = ""
optional = false
python-versions = ">=3.11"
files = []

[package.source]
type = "git"
url = "${RUNNERS_URL}"
reference = "$5"
resolved_reference = "$5"

EOF
    cat <<EOF
[metadata]
lock-version = "2.1"
python-versions = ">=3.12"
content-hash = "fixture"
EOF
  } > "$1"
}

write_packages() {  # the packages every fixture lock names
  cat <<EOF
# This file is a fixture in the shape of poetry.lock.

[[package]]
name = "numpy"
version = "$4"
description = ""
optional = false
python-versions = ">=3.11"
files = [{file = "numpy-$4.tar.gz", hash = "sha256:00$4"}]

[[package]]
name = "protea-contracts"
version = "1.7.0"
description = ""
optional = false
python-versions = ">=3.11"
files = []

[package.source]
type = "git"
url = "${W}/origin-contracts.git"
reference = "$3"
resolved_reference = "$3"

[[package]]
name = "protea-method"
version = "0.3.1"
description = ""
optional = false
python-versions = ">=3.11"
files = []

[package.source]
type = "git"
url = "https://example.invalid/protea-method.git"
reference = "$2"
resolved_reference = "$2"

EOF
}

write_migration() {  # write_migration NUMBER REVISION DOWN UPGRADE_BODY DOWNGRADE_BODY
  local down="None"
  [[ "$3" == None ]] || down="\"$3\""
  mkdir -p "${W}/build/alembic/versions"
  cat > "${W}/build/alembic/versions/$1_step.py" <<EOF
"""A fixture migration."""
import sqlalchemy as sa

from alembic import op

revision = "$2"
down_revision = ${down}


def upgrade():
    $4


def downgrade():
    $5
EOF
}

install_sibling() {  # install_sibling NAME COMMIT [URL], into the environment SITE names
  local dist="${1//-/_}" site="${SITE}"
  rm -rf "${site}/${dist}"-*.dist-info
  mkdir -p "${site}/${dist}-0.0.0.dist-info"
  printf 'Metadata-Version: 2.1\nName: %s\nVersion: 0.0.0\n\n' "$1" > "${site}/${dist}-0.0.0.dist-info/METADATA"
  printf '{"url": "%s", "vcs_info": {"commit_id": "%s", "vcs": "git"}}' "${3:-x}" "$2" > "${site}/${dist}-0.0.0.dist-info/direct_url.json"
}

install_from_index() {  # install_from_index NAME: a distribution no direct_url.json ties to git
  local info="${SITE}/${1//-/_}-1.0.dist-info"
  mkdir -p "${info}"
  printf 'Metadata-Version: 2.1\nName: %s\nVersion: 1.0\n\n' "$1" > "${info}/METADATA"
}

installed_commit_of() {  # installed_commit_of NAME: the commit the environment holds NAME at, or nothing
  local info=("${SITE}/${1//-/_}"-*.dist-info)
  [[ -e "${info[0]}" ]] || return 0
  sed -n 's/.*"commit_id": "\([0-9a-f]*\)".*/\1/p' "${info[0]}/direct_url.json" 2>/dev/null || true
}

# commit_develop AGE_SECONDS TITLE: commit what the build clone holds and push
# it as develop's tip, with a merged pull request whose checks are green. The
# pull request numbers count in a file, because callers run this in $(...).
commit_develop() {
  local when sha number
  when="@$(( $(date +%s) - $1 )) +0000"
  quiet_git -C "${W}/build" add -A
  GIT_AUTHOR_DATE="${when}" GIT_COMMITTER_DATE="${when}" quiet_git -C "${W}/build" commit -m "$2"
  quiet_git -C "${W}/build" push origin HEAD:develop
  sha="$("${REAL_GIT}" -C "${W}/build" rev-parse HEAD)"
  number=$(( $(cat "${FAKE_ROOT}/pr-counter" 2>/dev/null || echo 1300) + 1 ))
  echo "${number}" > "${FAKE_ROOT}/pr-counter"
  printf '%s\t%s\t%s\n' "${number}" "${sha}" "$2" > "${FAKE_ROOT}/prs/${sha}"
  printf '%s\n' "${sha}"
}
pr_of() { cut -f1 "${FAKE_ROOT}/prs/$1"; }

new_world() {
  W="$(mktemp -d "${TMPDIR:-/tmp}/follow-develop-test.XXXXXX")"
  WORLDS+=("${W}")
  export FAKE_ROOT="${W}/fake"
  export FAKE_TREE="${W}/tree" FAKE_FARM="${W}/farm" FAKE_FARM_ORIGIN="${W}/origin-farm.git"
  export FAKE_API_URL="http://api.invalid" FAKE_DOOR_URL="http://door.invalid" FAKE_PUBLIC_URL="https://public.invalid/en/"
  export FAKE_API_UNIT="protea-api.service" FAKE_DOOR_UNIT="protea-puerta-sobremesa.service"
  mkdir -p "${FAKE_ROOT}"/{units,journal,prs,checks,db,mq} "${W}/home" "${W}/state" "${W}/backups"
  export HOME="${W}/home"
  export PATH="${STANDINS}:${ORIGINAL_PATH}"
  quiet_git config --global user.name "Follower Test"
  quiet_git config --global user.email "follower@example.invalid"
  quiet_git config --global init.defaultBranch main
  quiet_git config --global advice.detachedHead false

  # protea-contracts: two commits the lock can pin, cloned by the docs step.
  quiet_git init --bare "${W}/origin-contracts.git"
  quiet_git clone "${W}/origin-contracts.git" "${W}/contracts-build"
  echo one > "${W}/contracts-build/VERSION"
  quiet_git -C "${W}/contracts-build" add -A && quiet_git -C "${W}/contracts-build" commit -m one
  CONTRACTS_ONE="$("${REAL_GIT}" -C "${W}/contracts-build" rev-parse HEAD)"
  echo two > "${W}/contracts-build/VERSION"
  quiet_git -C "${W}/contracts-build" commit -am two
  CONTRACTS_TWO="$("${REAL_GIT}" -C "${W}/contracts-build" rev-parse HEAD)"
  quiet_git -C "${W}/contracts-build" push origin HEAD:main
  METHOD_ONE=1111111111111111111111111111111111111111
  METHOD_TWO=2222222222222222222222222222222222222222
  RUNNERS_ONE=3333333333333333333333333333333333333333
  RUNNERS_URL="https://example.invalid/protea-runners.git"

  # PROTEA: the deployed commit, two hours old.
  quiet_git init --bare "${W}/origin-protea.git"
  quiet_git clone "${W}/origin-protea.git" "${W}/build"
  mkdir -p "${W}/build/apps/web" "${W}/build/protea" "${W}/build/scripts" "${W}/build/docs/source"
  printf '.venv/\n__pycache__/\n' > "${W}/build/.gitignore"
  echo 'export default function Page() {}' > "${W}/build/apps/web/page.tsx"
  echo 'VALUE = 1' > "${W}/build/protea/core.py"
  echo 'services: {}' > "${W}/build/docker-compose.yml"
  echo 'Documentation.' > "${W}/build/docs/source/index.rst"
  write_lock "${W}/build/poetry.lock" "${METHOD_ONE}" "${CONTRACTS_ONE}" 2.0.0
  write_migration 0001 aaaa00000001 None 'op.create_table("job", sa.Column("id", sa.Integer))' 'op.drop_table("job")'
  cat > "${W}/build/scripts/deploy-docs.sh" <<'EOF'
#!/usr/bin/env bash
echo "docs SIBLINGS_DIR=${SIBLINGS_DIR:-}" >> "${FAKE_ROOT}/scripts.log"
[[ -e "${FAKE_ROOT}/docs-fail" ]] && exit 1
git -C "$(dirname "$0")/.." rev-parse HEAD > "${FAKE_ROOT}/docs-revision"
EOF
  cat > "${W}/build/scripts/deploy-frontend.sh" <<'EOF'
#!/usr/bin/env bash
echo "frontend" >> "${FAKE_ROOT}/scripts.log"
[[ ! -e "${FAKE_ROOT}/frontend-fail" ]]
EOF
  cat > "${W}/build/scripts/deploy-check.sh" <<'EOF'
#!/usr/bin/env bash
echo "check PROTEA_PROBE_PATH=${PROTEA_PROBE_PATH:-}" >> "${FAKE_ROOT}/scripts.log"
EOF
  BASE="$(commit_develop 7200 'The deployed commit')"

  # The deploy tree, detached at the deployed commit, with its environment.
  quiet_git clone "${W}/origin-protea.git" "${W}/tree"
  quiet_git -C "${W}/tree" checkout --detach "${BASE}"
  SITE="${W}/tree/.venv/lib/python3.12/site-packages"
  mkdir -p "${W}/tree/.venv/bin" "${SITE}/torch-2.11.0+cu128.dist-info"
  install_sibling protea-method "${METHOD_ONE}"
  install_sibling protea-contracts "${CONTRACTS_ONE}"
  # pip: install NAME @ git+URL@SHA writes the dist-info pip would; uninstall
  # removes it; check prints each problem of pip-check-problems whose package is
  # installed, a line "NAME<TAB>PROBLEM", or "NAME@COMMIT<TAB>PROBLEM" for a
  # problem only that commit has.
  cat > "${W}/tree/.venv/bin/pip" <<'EOF'
#!/usr/bin/env bash
echo "pip $*" >> "${FAKE_ROOT}/pip.log"
site="$(cd "$(dirname "$0")/.." && printf '%s\n' "${PWD}"/lib/python3*/site-packages)"
case "$1" in
  check)
    found=0
    while IFS=$'\t' read -r when problem; do
      info=("${site}/$(tr - _ <<<"${when%@*}")"-*.dist-info)
      [[ -e "${info[0]}" ]] || continue
      [[ "${when}" != *@* ]] || command grep -q "\"${when#*@}\"" "${info[0]}/direct_url.json" 2>/dev/null || continue
      printf '%s\n' "${problem}"; found=1
    done < <(cat "${FAKE_ROOT}/pip-check-problems" 2>/dev/null)
    (( found )) || echo "No broken requirements found."
    exit "${found}" ;;
  uninstall)
    name="${*: -1}"
    [[ -e "${FAKE_ROOT}/pip-fails-uninstall-${name}" ]] && exit 1
    rm -rf "${site}/${name//-/_}"-*.dist-info
    exit 0 ;;
esac
spec="${*: -1}"; name="${spec%% @ *}"; rest="${spec#* @ git+}"; url="${rest%@*}"; sha="${rest##*@}"
[[ -e "${FAKE_ROOT}/pip-fails-${name}" ]] && exit 1
dist="${name//-/_}"
rm -rf "${site}/${dist}"-*.dist-info; mkdir -p "${site}/${dist}-0.0.0.dist-info"
printf 'Metadata-Version: 2.1\nName: %s\nVersion: 0.0.0\n\n' "${name}" > "${site}/${dist}-0.0.0.dist-info/METADATA"
printf '{"url": "%s", "vcs_info": {"commit_id": "%s", "vcs": "git"}}' "${url}" "${sha}" > "${site}/${dist}-0.0.0.dist-info/direct_url.json"
EOF
  cat > "${W}/tree/.venv/bin/alembic" <<'EOF'
#!/usr/bin/env bash
echo "alembic $* PGOPTIONS=${PGOPTIONS:-}" >> "${FAKE_ROOT}/alembic.log"
db="${FAKE_ROOT}/db/current"
head_of_tree() { sed -n 's/^revision = "\(.*\)"/\1/p' "$(ls alembic/versions/*.py | sort | tail -1)"; }
case "$1" in
  upgrade) [[ -e "${FAKE_ROOT}/upgrade-fails" ]] && { echo "upgrade failed" >&2; exit 1; }; head_of_tree > "${db}" ;;
  current) echo "$(cat "${db}") (head)" ;;
  heads) echo "$(head_of_tree) (head)" ;;
  downgrade) echo "$2" > "${db}" ;;
esac
EOF
  chmod +x "${W}/tree/.venv/bin/pip" "${W}/tree/.venv/bin/alembic"
  echo aaaa00000001 > "${FAKE_ROOT}/db/current"
  echo "${BASE}" > "${FAKE_ROOT}/api-revision"
  echo "${BASE}" > "${FAKE_ROOT}/door-revision"
  echo "${BASE}" > "${FAKE_ROOT}/docs-revision"

  # agent-farm: the declaration names the deployed commit.
  quiet_git init --bare "${W}/origin-farm.git"
  quiet_git clone "${W}/origin-farm.git" "${W}/farm-build"
  mkdir -p "${W}/farm-build/plans"
  printf '# What the laptop'"'"'s workers are RUNNING.\n#\n# ---------------------------------------------------------------------------\ncoordinator %s\nschema-applied %s\n' \
    "${BASE}" "${BASE}" > "${W}/farm-build/plans/DECLARED-REVISION.txt"
  quiet_git -C "${W}/farm-build" add -A && quiet_git -C "${W}/farm-build" commit -m declaration
  quiet_git -C "${W}/farm-build" push origin HEAD:main
  quiet_git clone "${W}/origin-farm.git" "${W}/farm"

  # The laptop's units as they run.
  for unit in protea-api.service protea-puerta-sobremesa.service protea-vigila-consumidor.timer \
              protea-worker@protea.jobs.service protea-worker@protea.ping.service; do
    echo active > "${FAKE_ROOT}/units/${unit}"
  done
  echo inactive > "${FAKE_ROOT}/units/protea-vigila-consumidor.service"
  echo 'operator-key-for-tests' > "${W}/key"

  export PROTEA_FOLLOW_TREE="${W}/tree" PROTEA_FOLLOW_FARM="${W}/farm" PROTEA_FOLLOW_STATE_DIR="${W}/state"
  export PROTEA_FOLLOW_BACKUP_DIR="${W}/backups" PROTEA_FOLLOW_REPO="owner/protea" PROTEA_FOLLOW_FARM_REPO="owner/farm"
  export PROTEA_FOLLOW_MIN_FREE_GB=0 PROTEA_FOLLOW_POLL_SECONDS=0 PROTEA_FOLLOW_MERGE_WAIT_SECONDS=2
  export PROTEA_FOLLOW_START_WAIT_SECONDS=2 PROTEA_FOLLOW_HEALTH_WAIT_SECONDS=1 PROTEA_FOLLOW_PING_WAIT_SECONDS=1
  export PROTEA_FOLLOW_API_URL="${FAKE_API_URL}" PROTEA_FOLLOW_DOOR_URL="${FAKE_DOOR_URL}"
  export PROTEA_FOLLOW_PUBLIC_URL="${FAKE_PUBLIC_URL}" PROTEA_FOLLOW_FRONTEND_URL="http://frontend.invalid"
  export PROTEA_FOLLOW_API_KEY_FILE="${W}/key"
}

run_follower() {
  OUT="$(bash "${FOLLOWER}" "$@" 2>&1)"; RC=$?
  [[ -z "${FOLLOW_DEVELOP_TEST_VERBOSE:-}" ]] || printf '%s\n' "${OUT}" | sed 's/^/        > /'
}
# run_node_sync [NAME=VALUE...]: the compute node's sync, with this world's farm
# clone, the deploy tree as its slot and the node's own environment.
run_node_sync() {
  OUT="$(env -u XDG_CONFIG_HOME PROTEA_FARM="${W}/farm" PROTEA_REPO="${W}/tree" PROTEA_VENV="${W}/node-venv" \
           PROTEA_LOGDIR="${W}/node-logs" "$@" bash "${NODE_SYNC}" 2>&1)"; RC=$?
  [[ -z "${FOLLOW_DEVELOP_TEST_VERBOSE:-}" ]] || printf '%s\n' "${OUT}" | sed 's/^/        > /'
}
declare_in_farm() {  # declare_in_farm SHA: agent-farm main declares SHA, as a merged declaration does
  printf '# What the laptop'"'"'s workers are RUNNING.\n#\n# ---------------------------------------------------------------------------\ncoordinator %s\nschema-applied %s\n' \
    "$1" "$1" > "${W}/farm-build/plans/DECLARED-REVISION.txt"
  quiet_git -C "${W}/farm-build" commit -am "Declare $1"
  quiet_git -C "${W}/farm-build" push origin HEAD:main
}
state() { file_text "${W}/state/state"; }
tree_head() { "${REAL_GIT}" -C "${W}/tree" rev-parse HEAD; }
declared() { "${REAL_GIT}" -C "${W}/origin-farm.git" show main:plans/DECLARED-REVISION.txt | awk '$1=="coordinator"{print $2}'; }
web_change() { echo "export const changed = $RANDOM" >> "${W}/build/apps/web/page.tsx"; }
python_change() { echo "VALUE = $RANDOM" >> "${W}/build/protea/core.py"; }

# --- scenarios ------------------------------------------------------------------------------
scenario_in_sync() {
  run_follower
  expect_eq "exits 0" 0 "${RC}"
  expect_contains "the state says in-sync" "in-sync ${BASE}" "$(state)"
  expect_eq "no unit was touched" "" "$(file_text "${FAKE_ROOT}/systemctl.log")"
}

scenario_paused() {
  web_change; commit_develop 3600 'A web change' >/dev/null
  run_follower --pause
  run_follower
  expect_contains "a paused tick says so" "paused" "$(state)"
  expect_eq "the tree did not move" "${BASE}" "$(tree_head)"
  run_follower --status
  expect_contains "--status shows the pause" "PAUSED" "${OUT}"
}

scenario_young() {
  web_change; TARGET="$(commit_develop 30 'A fresh merge')"
  run_follower
  expect_contains "a tip younger than ten minutes defers" "deferred ${TARGET} young" "$(state)"
  expect_eq "the tree did not move" "${BASE}" "$(tree_head)"
}

scenario_dry_run_acts_on_nothing() {
  web_change; python_change; TARGET="$(commit_develop 3600 'A web and Python change')"
  : > "${FAKE_ROOT}/git.log"
  run_follower --dry-run
  expect_eq "exits 0" 0 "${RC}"
  expect_contains "prints the plan" "DRY RUN, nothing is changed" "${OUT}"
  expect_contains "names the checkout" "check ${TARGET} out" "${OUT}"
  expect_contains "names the frontend build" "rebuild the frontend" "${OUT}"
  expect_contains "names the declaration" "declare it: a pull request in owner/farm" "${OUT}"
  expect_contains "names the ping" "a ping job SUCCEEDS" "${OUT}"
  expect_eq "no unit was stopped or started" "" "$(file_text "${FAKE_ROOT}/systemctl.log")"
  expect_eq "the tree did not move" "${BASE}" "$(tree_head)"
  expect_missing "no checkout, commit, push or worktree" "checkout" "$(command grep -E '(^| )(checkout|commit|push|worktree)( |$)' "${FAKE_ROOT}/git.log" || true)"
  expect_eq "no pull request was created" "" "$(file_text "${FAKE_ROOT}/pr-created")"
  expect_eq "no state was written" "" "$(state)"
  expect_eq "no deploy log was written" "" "$(file_text "${W}/state/deploy.log")"
}

scenario_web_only_deploy() {
  web_change; TARGET="$(commit_develop 3600 'A web change')"
  printf 'RUNNING\tannotate\tprotea.jobs\t0123456789abcdef\n' > "${FAKE_ROOT}/db/jobs.tsv"
  run_follower
  expect_eq "exits 0" 0 "${RC}"
  expect_contains "deployed" "deployed ${TARGET}" "$(state)"
  expect_eq "the tree is at the tip" "${TARGET}" "$(tree_head)"
  expect_eq "the declaration names the tip" "${TARGET}" "$(declared)"
  expect_contains "schema-applied moved too" "schema-applied ${TARGET}" "$("${REAL_GIT}" -C "${W}/origin-farm.git" show main:plans/DECLARED-REVISION.txt)"
  expect_contains "the note is above the separator" "${BASE:0:12} -> ${TARGET:0:12}.
# Pull requests: #$(pr_of "${TARGET}")." "$("${REAL_GIT}" -C "${W}/origin-farm.git" show main:plans/DECLARED-REVISION.txt)"
  expect_contains "the separator still precedes the two lines" "# ---" \
    "$("${REAL_GIT}" -C "${W}/origin-farm.git" show main:plans/DECLARED-REVISION.txt | command grep -B1 '^coordinator' | head -1)"
  expect_contains "a job RUNNING does not hold a web-only hop" "gates passed:" "$(file_text "${W}/state/deploy.log")"
  expect_contains "and the log says why" "the hop changes nothing the workers load, so jobs may stay" "$(file_text "${W}/state/deploy.log")"
  local units; units="$(file_text "${FAKE_ROOT}/systemctl.log")"
  expect_contains "the watchdog was paused" "stop protea-vigila-consumidor.timer" "${units}"
  expect_contains "the API and the door were stopped" "stop protea-api.service protea-puerta-sobremesa.service" "${units}"
  expect_contains "the workers came back" "start protea-worker@protea.jobs.service protea-worker@protea.ping.service" "${units}"
  expect_contains "the watchdog resumed" "start protea-vigila-consumidor.timer" "${units}"
  expect_missing "no guard refused a worker" "guard refused" "${units}"
  expect_contains "the docs were rebuilt" "docs SIBLINGS_DIR=${W}/state/siblings" "$(file_text "${FAKE_ROOT}/scripts.log")"
  expect_contains "the frontend was rebuilt" "frontend" "$(file_text "${FAKE_ROOT}/scripts.log")"
  expect_contains "deploy-check ran on a live page" "check PROTEA_PROBE_PATH=/en/" "$(file_text "${FAKE_ROOT}/scripts.log")"
  expect_contains "a ping job was posted" "follow_develop" "$(file_text "${FAKE_ROOT}/ping-posted")"
  expect_missing "the key never reached a command line" "operator-key-for-tests" "$(file_text "${FAKE_ROOT}/curl.log")"
  expect_contains "the deploy log records it" "DEPLOYED ${TARGET:0:12}" "$(file_text "${W}/state/deploy.log")"
  expect_contains "the pull request body lists the merged pull request" "#$(pr_of "${TARGET}") A web change" "$(file_text "${FAKE_ROOT}/pr-body.md")"
  expect_eq "no siblings were installed" "" "$(file_text "${FAKE_ROOT}/pip.log")"
  expect_eq "no query ran outside a read-only transaction" "" "$(file_text "${FAKE_ROOT}/violations")"
  expect_missing "no attribution in the declaration commit" "Co-Authored-By" "$("${REAL_GIT}" -C "${W}/origin-farm.git" log -1 --format=%B main)"
  run_follower
  expect_contains "the next tick is in sync" "in-sync ${TARGET}" "$(state)"
}

scenario_jobs_hold_a_runtime_hop() {
  python_change; TARGET="$(commit_develop 3600 'A Python change')"
  printf 'QUEUED\tping\tprotea.ping\tabcdef0123456789\n' > "${FAKE_ROOT}/db/jobs.tsv"
  run_follower
  expect_contains "a QUEUED job defers a hop that changes Python" "deferred ${TARGET} jobs" "$(state)"
  expect_eq "nothing was stopped" "" "$(file_text "${FAKE_ROOT}/systemctl.log")"
  run_follower
  expect_eq "the same deferral is logged once" 1 "$(command grep -c 'deferred' "${W}/state/deploy.log")"
}

scenario_unacknowledged_messages() {
  web_change; TARGET="$(commit_develop 3600 'A web change')"
  echo '[{"name":"protea.predictions.batch","messages_unacknowledged":3}]' > "${FAKE_ROOT}/mq/queues-root.json"
  run_follower
  expect_contains "an unacknowledged message defers" "deferred ${TARGET} queues" "$(state)"
  expect_contains "and names the queue" "protea.predictions.batch=3" "$(file_text "${W}/state/deploy.log")"
}

scenario_checks_pending_and_red() {
  web_change; TARGET="$(commit_develop 3600 'A web change')"
  printf 'lint completed success\ntest in_progress none\n' > "${FAKE_ROOT}/checks/${TARGET}"
  run_follower
  expect_contains "a check still running defers" "deferred ${TARGET} checks-pending" "$(state)"
  printf 'lint completed success\ntest completed failure\n' > "${FAKE_ROOT}/checks/${TARGET}"
  run_follower
  expect_contains "a red check defers for the author" "deferred ${TARGET} checks-red" "$(state)"
  rm -f "${FAKE_ROOT}/prs/${TARGET}"
  run_follower
  expect_contains "a commit without a pull request defers too" "deferred ${TARGET} no-pull-request" "$(state)"
  expect_contains "and the log says why" "without a merged pull request" "$(file_text "${W}/state/deploy.log")"
}

scenario_infrastructure_stops_until_approved() {
  echo 'services: {db: {}}' > "${W}/build/docker-compose.yml"
  TARGET="$(commit_develop 3600 'Infrastructure')"
  run_follower
  expect_contains "a compose change stops" "stopped ${TARGET}" "$(state)"
  expect_contains "and says how to approve" "--approve ${TARGET}" "$(file_text "${W}/state/deploy.log")"
  expect_eq "the tree did not move" "${BASE}" "$(tree_head)"
  run_follower --approve "${TARGET}" --once
  expect_contains "approved, it deploys" "deployed ${TARGET}" "$(state)"
  expect_contains "the declaration records the approval" "Stops approved by the author" "$("${REAL_GIT}" -C "${W}/origin-farm.git" show main:plans/DECLARED-REVISION.txt)"
  expect_eq "the approval is used up" "" "$(file_text "${W}/state/approved")"
}

scenario_non_git_package_stops() {
  write_lock "${W}/build/poetry.lock" "${METHOD_ONE}" "${CONTRACTS_ONE}" 2.1.0
  TARGET="$(commit_develop 3600 'numpy moves')"
  run_follower
  expect_contains "a package that is not from git moving stops" "stopped ${TARGET}" "$(state)"
  expect_contains "and names it" "numpy moves 2.0.0 -> 2.1.0 in poetry.lock, and it does not come from git" "$(file_text "${W}/state/deploy.log")"
}

scenario_git_package_leaving_the_lock() {
  local first log pip
  # The hop before: protea-runners enters the lock from git and is installed.
  write_lock "${W}/build/poetry.lock" "${METHOD_ONE}" "${CONTRACTS_ONE}" 2.0.0 "${RUNNERS_ONE}"
  first="$(commit_develop 3600 'protea-runners enters the lock')"
  run_follower
  expect_contains "a git package entering the lock deploys alone" "deployed ${first}" "$(state)"
  expect_eq "and is installed from git" "${RUNNERS_ONE}" "$(installed_commit_of protea-runners)"
  # This hop: it leaves the lock, protea-method moves and protea-contracts stays.
  write_lock "${W}/build/poetry.lock" "${METHOD_TWO}" "${CONTRACTS_ONE}" 2.0.0
  TARGET="$(commit_develop 1800 'protea-runners leaves the lock')"
  : > "${FAKE_ROOT}/pip.log"
  run_follower
  log="$(file_text "${W}/state/deploy.log")"
  expect_contains "a git package leaving the lock still stops" "stopped ${TARGET}" "$(state)"
  expect_contains "the stop says it came from git" "protea-runners leaves poetry.lock; it came from git, so the deploy uninstalls it" "${log}"
  expect_missing "and never that it does not" "does not come from git" "${log}"
  expect_eq "a stopped hop touches no package" "" "$(file_text "${FAKE_ROOT}/pip.log")"
  run_follower --approve "${TARGET}" --dry-run
  expect_contains "the dry run names the uninstall" "pip uninstall protea-runners: installed from git at ${RUNNERS_ONE:0:12}" "${OUT}"
  expect_contains "and the pip check around it" "a problem only the second finds rolls the hop back (it finds now: no problem)" "${OUT}"
  expect_eq "and uninstalls nothing" "${RUNNERS_ONE}" "$(installed_commit_of protea-runners)"
  run_follower --approve "${TARGET}" --once
  expect_contains "approved, it deploys" "deployed ${TARGET}" "$(state)"
  pip="$(file_text "${FAKE_ROOT}/pip.log")"
  expect_contains "the package that left the lock was uninstalled" "pip uninstall --quiet --yes protea-runners" "${pip}"
  expect_eq "and is gone from the environment" "" "$(installed_commit_of protea-runners)"
  expect_eq "the sibling that moved is at the lock's commit" "${METHOD_TWO}" "$(installed_commit_of protea-method)"
  expect_eq "the sibling that stayed is where it was" "${CONTRACTS_ONE}" "$(installed_commit_of protea-contracts)"
  expect_missing "and was not reinstalled" "protea-contracts @" "${pip}"
  expect_eq "pip check had the last word" "pip check" "$(tail -n 1 <<<"${pip}")"
  expect_contains "the declaration records the uninstall" "| Uninstalled, as the lock does not name them | protea-runners ${RUNNERS_ONE:0:8} |" "$(file_text "${FAKE_ROOT}/pr-body.md")"
}

scenario_pip_check_problem_the_hop_brings_rolls_back() {
  install_sibling protea-runners "${RUNNERS_ONE}" "${RUNNERS_URL}"
  write_lock "${W}/build/poetry.lock" "${METHOD_TWO}" "${CONTRACTS_ONE}" 2.0.0
  TARGET="$(commit_develop 3600 'protea-method moves to a commit with a requirement nobody installed')"
  printf 'protea-method@%s\tprotea-method 0.0.0 requires foo, which is not installed.\n' "${METHOD_TWO}" \
    > "${FAKE_ROOT}/pip-check-problems"
  run_follower
  expect_contains "a requirement the hop broke rolls it back" "rolled-back ${TARGET}" "$(state)"
  expect_contains "and the log names it" "pip check finds what the hop broke: protea-method 0.0.0 requires foo, which is not installed" "$(file_text "${W}/state/deploy.log")"
  expect_eq "the tree is back" "${BASE}" "$(tree_head)"
  expect_eq "the sibling is back at its old commit" "${METHOD_ONE}" "$(installed_commit_of protea-method)"
  expect_eq "what the hop uninstalled is back at its commit" "${RUNNERS_ONE}" "$(installed_commit_of protea-runners)"
  expect_contains "from the repository it came from" "protea-runners @ git+${RUNNERS_URL}@${RUNNERS_ONE}" "$(file_text "${FAKE_ROOT}/pip.log")"
  expect_file "the commit is blocked" "${W}/state/blocked/${TARGET}"
  expect_eq "nothing is held: the rollback was clean" "" "$(file_text "${W}/state/hold")"
}

scenario_leftover_from_an_earlier_hop() {
  local log
  install_sibling protea-runners "${RUNNERS_ONE}" "${RUNNERS_URL}"
  install_from_index esm
  printf 'esm\tesm 3.2.1.post1 requires torchtext, which is not installed.\nprotea-runners\tprotea-runners 0.0.1 requires wandb, which is not installed.\n' \
    > "${FAKE_ROOT}/pip-check-problems"
  web_change; TARGET="$(commit_develop 3600 'A web change')"
  printf 'RUNNING\tannotate\tprotea.jobs\t0123456789abcdef\n' > "${FAKE_ROOT}/db/jobs.tsv"
  run_follower
  expect_contains "an uninstall waits for the jobs, as a code change does" "deferred ${TARGET} jobs" "$(state)"
  rm -f "${FAKE_ROOT}/db/jobs.tsv"
  run_follower
  log="$(file_text "${W}/state/deploy.log")"
  expect_contains "what an earlier hop left behind leaves at the next one, with no stop" "deployed ${TARGET}" "$(state)"
  expect_eq "it is gone from the environment" "" "$(installed_commit_of protea-runners)"
  expect_file "a package from an index stays" "${SITE}/esm-1.0.dist-info"
  expect_contains "the hop counts it" "git packages leaving 1" "${log}"
  expect_contains "pip check says what the uninstall mended" "pip check no longer finds: protea-runners 0.0.1 requires wandb, which is not installed" "${log}"
  expect_contains "and reports what was broken before without undoing the hop" "Reported: pip check: still broken from before the hop: esm 3.2.1.post1 requires torchtext, which is not installed." "${log}"
  expect_missing "no sibling was installed" "pip install" "$(file_text "${FAKE_ROOT}/pip.log")"
}

scenario_node_sync_uninstalls_what_the_lock_does_not_name() {
  local node="${W}/node-venv" want moved
  # The compute node's environment: a real interpreter, the stand-in pip, a torch that sees a card.
  python3 -m venv --without-pip "${node}" || { bad "python3 -m venv makes the node's environment"; return; }
  cp "${W}/tree/.venv/bin/pip" "${node}/bin/pip"
  SITE="$(printf '%s\n' "${node}"/lib/python3*/site-packages)"
  mkdir -p "${SITE}/torch" "${W}/node-logs"
  printf '__version__ = "2.11.0+cu128"\n\n\nclass version:\n    cuda = "12.8"\n\n\nclass cuda:\n    @staticmethod\n    def is_available():\n        return True\n' \
    > "${SITE}/torch/__init__.py"
  install_sibling protea-method "${METHOD_ONE}"
  install_sibling protea-contracts "${CONTRACTS_ONE}"
  install_sibling protea-runners "${RUNNERS_ONE}" "${RUNNERS_URL}"
  install_from_index esm
  printf 'esm\tesm 3.2.1.post1 requires torchtext, which is not installed.\nprotea-runners\tprotea-runners 0.0.1 requires wandb, which is not installed.\n' \
    > "${FAKE_ROOT}/pip-check-problems"
  # The declared commit carries the operation the sync imports to prove a revision.
  mkdir -p "${W}/build/protea/core/operations"
  touch "${W}/build/protea/core/__init__.py" "${W}/build/protea/core/operations/__init__.py" \
    "${W}/build/protea/core/operations/predict_go_terms.py"
  want="$(commit_develop 3600 'The operation the compute node imports')"
  declare_in_farm "${want}"
  run_node_sync PROTEA_SYNC_DRYRUN=1
  expect_contains "the drift names what the lock does not" "node-venv:protea-runners ${RUNNERS_ONE:0:12}->uninstalled" "${OUT}"
  expect_contains "a dry run says what it would uninstall" "would uninstall from ${node}, as the lock does not name them: protea-runners at ${RUNNERS_ONE:0:12}" "${OUT}"
  expect_eq "and uninstalls nothing" "${RUNNERS_ONE}" "$(installed_commit_of protea-runners)"
  run_node_sync
  expect_eq "the node syncs" "synced ${want} no-running-workers" "$(file_text "${W}/node-logs/node-sync.state")"
  expect_eq "what the lock does not name is gone" "" "$(installed_commit_of protea-runners)"
  expect_eq "a sibling staying is where it was" "${METHOD_ONE}" "$(installed_commit_of protea-method)"
  expect_file "a package from an index stays" "${SITE}/esm-1.0.dist-info"
  expect_contains "pip check says what the uninstall mended" "pip check no longer finds in ${node}: protea-runners 0.0.1 requires wandb" "${OUT}"
  expect_contains "and what was broken before" "pip check still finds in ${node}, as before the sync: esm 3.2.1.post1 requires torchtext" "${OUT}"
  # A requirement the sync breaks leaves the workers down.
  write_lock "${W}/build/poetry.lock" "${METHOD_TWO}" "${CONTRACTS_ONE}" 2.0.0
  moved="$(commit_develop 1800 'protea-method moves to a commit with a requirement nobody installed')"
  declare_in_farm "${moved}"
  printf 'protea-method@%s\tprotea-method 0.0.0 requires foo, which is not installed.\n' "${METHOD_TWO}" \
    >> "${FAKE_ROOT}/pip-check-problems"
  run_node_sync
  expect_eq "a requirement the sync broke fails its verification" "failed verification ${moved}" "$(file_text "${W}/node-logs/node-sync.state")"
  expect_contains "and says which" "pip check finds what the sync broke in ${node}: protea-method 0.0.0 requires foo" "${OUT}"
}

scenario_data_migration_stops() {
  write_migration 0002 aaaa00000002 aaaa00000001 'op.execute("UPDATE job SET id = id + 1")' 'pass'
  TARGET="$(commit_develop 3600 'A data migration')"
  run_follower
  expect_contains "a data statement stops" "stopped ${TARGET}" "$(state)"
  expect_contains "and says why" "carries a data statement" "$(file_text "${W}/state/deploy.log")"
}

scenario_large_table_stops() {
  write_migration 0002 aaaa00000002 aaaa00000001 'op.add_column("protein_go_annotation", sa.Column("flag", sa.Integer))' 'op.drop_column("protein_go_annotation", "flag")'
  TARGET="$(commit_develop 3600 'A column on a large table')"
  printf 'protein_go_annotation\t5368709120\njob\t1000\n' > "${FAKE_ROOT}/db/sizes.tsv"
  run_follower
  expect_contains "a table over 1 GiB stops" "stopped ${TARGET}" "$(state)"
  expect_contains "and names the table" "touches protein_go_annotation, 5.0 GiB" "$(file_text "${W}/state/deploy.log")"
}

seed_old_dumps() {
  local stamp
  mkdir -p "${W}/backups/catalog"
  for stamp in 20261101T000000Z 20261102T000000Z 20261103T000000Z 20261104T000000Z 20261105T000000Z; do
    echo old > "${W}/backups/catalog/catalog-${stamp}-x-y.dump"
  done
}

scenario_schema_migration_deploys() {
  write_migration 0002 aaaa00000002 aaaa00000001 'op.add_column("query_set", sa.Column("photo", sa.Integer))' 'op.drop_column("query_set", "photo")'
  write_lock "${W}/build/poetry.lock" "${METHOD_TWO}" "${CONTRACTS_TWO}" 2.0.0
  python_change
  TARGET="$(commit_develop 3600 'A schema change and two siblings')"
  printf 'query_set\t8192\n' > "${FAKE_ROOT}/db/sizes.tsv"
  seed_old_dumps
  run_follower
  expect_contains "deployed" "deployed ${TARGET}" "$(state)"
  local dumps manifest; dumps="$(find "${W}/backups/catalog" -name 'catalog-*.dump' -printf '%f\n' | sort)"
  expect_eq "five catalog dumps are kept" 5 "$(wc -l <<<"${dumps}")"
  expect_missing "the oldest was deleted" "20261101T000000Z" "${dumps}"
  expect_contains "the new dump is kept" "${BASE:0:12}-${TARGET:0:12}" "${dumps}"
  manifest="$(file_text "${W}/backups/catalog/MANIFEST.tsv")"
  expect_contains "its sha256 is recorded" "$(sha256sum "${W}/backups/catalog/"*"-${TARGET:0:12}.dump" | awk '{print $1}')" "${manifest}"
  expect_contains "the dump left out the four tables' data" "--exclude-table-data-and-children=public.protein_go_annotation" "$(file_text "${FAKE_ROOT}/docker.log")"
  expect_contains "the moved sibling was installed with --no-deps" "install --quiet --no-deps --force-reinstall protea-method @ git+https://example.invalid/protea-method.git@${METHOD_TWO}" "$(file_text "${FAKE_ROOT}/pip.log")"
  expect_contains "the migration ran under a lock_timeout" "alembic upgrade head PGOPTIONS=-c lock_timeout=30s" "$(file_text "${FAKE_ROOT}/alembic.log")"
  expect_eq "the database is at the new head" aaaa00000002 "$(file_text "${FAKE_ROOT}/db/current")"
  expect_contains "the docs were built against contracts at the lock's commit" "${CONTRACTS_TWO}" "$("${REAL_GIT}" -C "${W}/state/siblings/protea-contracts" rev-parse HEAD)"
  expect_contains "the pull request names the migration" "aaaa00000002" "$(file_text "${FAKE_ROOT}/pr-body.md")"
  expect_contains "and reminds the desktop's door clone" "door clone on the desktop must follow" "$(file_text "${FAKE_ROOT}/pr-body.md")"
  expect_missing "the frontend was not rebuilt" "frontend" "$(file_text "${FAKE_ROOT}/scripts.log")"
}

scenario_failed_migration_rolls_back() {
  write_migration 0002 aaaa00000002 aaaa00000001 'op.add_column("query_set", sa.Column("photo", sa.Integer))' 'op.drop_column("query_set", "photo")'
  write_lock "${W}/build/poetry.lock" "${METHOD_TWO}" "${CONTRACTS_ONE}" 2.0.0
  TARGET="$(commit_develop 3600 'A migration that fails')"
  touch "${FAKE_ROOT}/upgrade-fails"
  run_follower
  expect_contains "rolled back" "rolled-back ${TARGET}" "$(state)"
  expect_eq "the tree is back" "${BASE}" "$(tree_head)"
  expect_contains "the old pin is back" "protea-method @ git+https://example.invalid/protea-method.git@${METHOD_ONE}" "$(file_text "${FAKE_ROOT}/pip.log")"
  expect_eq "the declaration did not move" "${BASE}" "$(declared)"
  expect_eq "no pull request was created" "" "$(file_text "${FAKE_ROOT}/pr-created")"
  expect_contains "the workers run the old commit again" "start protea-worker@protea.jobs.service" "$(file_text "${FAKE_ROOT}/systemctl.log")"
  expect_eq "the API answers on the old commit" "${BASE}" "$(file_text "${FAKE_ROOT}/api-revision")"
  expect_file "the commit is blocked" "${W}/state/blocked/${TARGET}"
  expect_eq "nothing is held: the rollback was clean" "" "$(file_text "${W}/state/hold")"
  run_follower
  expect_contains "the next tick refuses the blocked commit" "refused ${TARGET} blocked" "$(state)"
  run_follower --unblock "${TARGET}"
  expect_no_file "--unblock forgets it" "${W}/state/blocked/${TARGET}"
}

scenario_failed_health_downgrades() {
  write_migration 0002 aaaa00000002 aaaa00000001 'op.add_column("query_set", sa.Column("photo", sa.Integer))' 'op.drop_column("query_set", "photo")'
  TARGET="$(commit_develop 3600 'A migration and an API that does not come up')"
  echo "${TARGET}" > "${FAKE_ROOT}/api-stuck"
  run_follower
  expect_contains "rolled back" "rolled-back ${TARGET}" "$(state)"
  expect_contains "the safe downgrade ran" "alembic downgrade aaaa00000001" "$(file_text "${FAKE_ROOT}/alembic.log")"
  expect_eq "the schema is back" aaaa00000001 "$(file_text "${FAKE_ROOT}/db/current")"
  expect_eq "the tree is back" "${BASE}" "$(tree_head)"
  expect_contains "the deploy log says why" "the API does not answer on ${TARGET:0:12}" "$(file_text "${W}/state/deploy.log")"
}

scenario_declaration_that_does_not_merge() {
  web_change; TARGET="$(commit_develop 3600 'A web change')"
  touch "${FAKE_ROOT}/farm-checks-fail"
  run_follower
  expect_contains "held for the author" "held ${TARGET}" "$(state)"
  expect_contains "the hold says the workers are down" "the workers (protea-worker@protea.jobs.service protea-worker@protea.ping.service) are DOWN" "$(file_text "${W}/state/hold")"
  expect_eq "the workers were not started" "inactive" "$(file_text "${FAKE_ROOT}/units/protea-worker@protea.jobs.service")"
  expect_eq "the watchdog stays paused" "inactive" "$(file_text "${FAKE_ROOT}/units/protea-vigila-consumidor.timer")"
  expect_eq "the declaration did not move" "${BASE}" "$(declared)"
  run_follower
  expect_contains "a held tick does nothing" "held" "$(state)"
  run_follower --release
  expect_eq "--release clears the hold" "" "$(file_text "${W}/state/hold")"
}

scenario_dump_that_does_not_verify() {
  write_migration 0002 aaaa00000002 aaaa00000001 'op.add_column("query_set", sa.Column("photo", sa.Integer))' 'op.drop_column("query_set", "photo")'
  TARGET="$(commit_develop 3600 'A migration')"
  touch "${FAKE_ROOT}/restore-shows-excluded-data"
  run_follower
  expect_contains "a dump that fails its check defers" "deferred ${TARGET} backup" "$(state)"
  expect_eq "nothing was stopped" "" "$(file_text "${FAKE_ROOT}/systemctl.log")"
  expect_eq "no dump is left behind" "" "$(find "${W}/backups" -name '*.dump*' -printf '%f\n')"
}

scenario_disk_and_dirty_tree() {
  web_change; TARGET="$(commit_develop 3600 'A web change')"
  PROTEA_FOLLOW_MIN_FREE_GB=999999999 run_follower
  expect_contains "too little free space defers" "deferred ${TARGET} disk" "$(state)"
  echo scribble >> "${W}/tree/protea/core.py"
  run_follower
  expect_contains "a dirty tree is refused" "refused ${TARGET} dirty" "$(state)"
}

scenario_declaration_disagrees() {
  web_change; TARGET="$(commit_develop 3600 'A web change')"
  sed -i "s/^coordinator .*/coordinator ${TARGET}/" "${W}/farm-build/plans/DECLARED-REVISION.txt"
  quiet_git -C "${W}/farm-build" commit -am 'moved by hand'; quiet_git -C "${W}/farm-build" push origin HEAD:main
  run_follower
  expect_contains "a declaration that names another commit is refused" "refused ${TARGET} declaration" "$(state)"
}

scenario_interrupted_deploy_holds() {
  web_change; commit_develop 3600 'A web change' >/dev/null
  printf 'have %s\ntarget x\nstep checkout\n' "${BASE}" > "${W}/state/in-progress"
  run_follower --dry-run
  expect_contains "a dry run says a real tick would hold" "was interrupted at step checkout" "${OUT}"
  expect_eq "and writes no hold" "" "$(file_text "${W}/state/hold")"
  run_follower
  expect_contains "an interrupted deploy is held" "was interrupted at step checkout" "$(file_text "${W}/state/hold")"
  expect_eq "nothing was touched" "" "$(file_text "${FAKE_ROOT}/systemctl.log")"
}

scenario_lock_is_respected() {
  web_change; commit_develop 3600 'A web change' >/dev/null
  mkdir -p "${W}/state"
  flock "${W}/state/lock" bash -c "touch '${W}/held'; sleep 5" &
  until [[ -e "${W}/held" ]]; do sleep 0.1; done
  run_follower
  wait
  expect_contains "a second run leaves the tick to the first" "another run holds" "${OUT}"
  expect_eq "and does nothing" "${BASE}" "$(tree_head)"
}

scenario_worker_on_the_wrong_revision() {
  web_change; TARGET="$(commit_develop 3600 'A web change')"
  FAKE_WORKER_REVISION=dddddddddddddddddddddddddddddddddddddddd run_follower
  expect_contains "deployed but not verified" "held ${TARGET}" "$(state)"
  expect_contains "the hold names the worker" "came back on dddddddddddd" "$(file_text "${W}/state/hold")"
  expect_eq "that worker was stopped" "inactive" "$(file_text "${FAKE_ROOT}/units/protea-worker@protea.jobs.service")"
}

scenario_dry_run_of_a_migrating_hop() {
  write_migration 0002 aaaa00000002 aaaa00000001 'op.execute("UPDATE job SET id = id + 1")' 'pass'
  write_lock "${W}/build/poetry.lock" "${METHOD_TWO}" "${CONTRACTS_TWO}" 2.0.0
  web_change
  TARGET="$(commit_develop 3600 'A data migration, two siblings and a web change')"
  run_follower --dry-run
  expect_contains "the dry run shows the stop" "a real tick STOPS here until: protea-follow-develop.sh --approve ${TARGET}" "${OUT}"
  expect_contains "and the dump it would make" "dump the catalog into ${W}/backups/catalog/catalog-" "${OUT}"
  expect_contains "and the sibling it would install" "protea-method @ git+https://example.invalid/protea-method.git@${METHOD_TWO}" "${OUT}"
  expect_contains "and that the downgrade is not safe" "downgrade NOT safe" "${OUT}"
  expect_eq "and leaves no dump" "" "$(find "${W}/backups" -type f -printf '%f\n')"
}

scenario_baseline_dump() {
  local baseline="${REPO_ROOT}/scripts/services/protea-baseline-dump.sh" dump name
  OUT="$(bash "${baseline}" --dry-run "desktop:${W}/desktop/" 2>&1)"; RC=$?
  expect_eq "the dry run exits 0" 0 "${RC}"
  expect_contains "the dry run says what it would copy" "copy both with rsync to desktop:${W}/desktop/" "${OUT}"
  expect_eq "the dry run writes nothing" "" "$(find "${W}/backups" -type f -printf '%f\n')"
  OUT="$(bash "${baseline}" "desktop:${W}/desktop/" 2>&1)"; RC=$?
  expect_eq "the baseline exits 0" 0 "${RC}"
  dump="$(find "${W}/backups/baseline" -name 'baseline-*.dump')"
  name="$(basename "${dump}")"
  expect_contains "the name carries the schema revision" "-aaaa00000001.dump" "${name}"
  expect_contains "it left out the data of the bulk tables" "--exclude-table-data-and-children=public.sequence_embedding" "$(file_text "${FAKE_ROOT}/docker.log")"
  expect_contains "its sha256 is in the manifest" "$(sha256sum "${dump}" | awk '{print $1}')" "$(file_text "${W}/backups/baseline/MANIFEST.tsv")"
  expect_eq "the desktop holds the same bytes" "$(sha256sum < "${dump}")" "$(sha256sum < "${W}/desktop/${name}")"
  expect_contains "the copy was checked on the desktop" "sha256sum -c" "$(file_text "${FAKE_ROOT}/ssh.log")"
  expect_contains "the deploy log records it" "copied to desktop:${W}/desktop/ and checked there" "$(file_text "${W}/state/deploy.log")"
  touch "${FAKE_ROOT}/restore-shows-excluded-data"
  OUT="$(bash "${baseline}" "${W}/local-copy" 2>&1)"; RC=$?
  expect_eq "a dump that fails its check is not copied" 1 "${RC}"
  expect_eq "and nothing reached the destination" "" "$(find "${W}/local-copy" -type f 2>/dev/null)"
}

ALL=(
  in_sync paused young dry_run_acts_on_nothing web_only_deploy jobs_hold_a_runtime_hop
  unacknowledged_messages checks_pending_and_red infrastructure_stops_until_approved
  non_git_package_stops git_package_leaving_the_lock pip_check_problem_the_hop_brings_rolls_back
  leftover_from_an_earlier_hop data_migration_stops large_table_stops schema_migration_deploys
  failed_migration_rolls_back failed_health_downgrades declaration_that_does_not_merge
  dump_that_does_not_verify disk_and_dirty_tree declaration_disagrees interrupted_deploy_holds
  lock_is_respected worker_on_the_wrong_revision dry_run_of_a_migrating_hop
  baseline_dump node_sync_uninstalls_what_the_lock_does_not_name
)
(( $# > 0 )) && ALL=("$@")

if bash -n "${FOLLOWER}"; then ok "the follower parses"; else bad "the follower parses"; fi
if bash -n "${NODE_SYNC}"; then ok "the compute node's sync parses"; else bad "the compute node's sync parses"; fi
for SCENARIO in "${ALL[@]}"; do
  printf '## %s\n' "${SCENARIO}"
  new_world
  "scenario_${SCENARIO}"
done
export HOME="${ORIGINAL_HOME}" PATH="${ORIGINAL_PATH}"

printf '\n%s passed, %s failed\n' "${PASS}" "${FAIL}"
if (( FAIL > 0 )); then
  printf '  %s\n' "${FAILED[@]}"
  exit 1
fi
exit 0
