# shellcheck shell=bash
# Dumps of the public instance's database, shared by the develop follower
# (a catalog dump before every deploy that carries migrations) and by the
# one-shot baseline dump. Sourced, never run.
#
# WHAT A DUMP HOLDS. The whole schema, and the data of every table except the
# four that hold the computed bulk: the embedding vectors, the predictions,
# the GO annotations and the prediction scores. Those are rebuilt from
# declared operations and their inputs; what cannot be rebuilt, or costs more
# to rebuild than to keep, is the catalog around them: proteins, sequences,
# photos, sets, windows, evaluations, users, keys, jobs. That is what a dump
# restores after a migration goes wrong, and it fits in a few gigabytes where
# the bulk does not fit on the disk twice.
#
# HOW IT IS MADE. pg_dump runs inside the database container, as the
# container's own superuser over its local socket, so no credential passes
# through this script and the client is always the server's own version. Its
# custom format streams to a file on the host.
#
# HOW IT IS CHECKED. A dump nobody has read back is a hope, not a backup. Each
# one is listed with pg_restore --list and must show the schema of all four
# excluded tables, the data of none of them, and the data of alembic_version,
# whose single row says which schema the dump belongs to. Then its sha256 is
# written beside it and into the manifest, so a copy elsewhere can be proved
# to be the same bytes.
#
# The caller provides: PG_CONTAINER, DB_NAME, DB_USER, and the functions
# `say` and `log` (log also appends to the deploy log).

#: The tables whose DATA a dump leaves out; their schema is always kept.
DUMP_EXCLUDED_DATA=(sequence_embedding go_prediction protein_go_annotation prediction_score)

#: The table whose data every dump must carry: one row, the schema revision.
DUMP_SENTINEL_TABLE=alembic_version

# dump_database FILE
# Writes a custom-format dump of the database to FILE. Returns non-zero, and
# removes FILE, if pg_dump fails.
dump_database() {
  local out="$1" args=() table
  for table in "${DUMP_EXCLUDED_DATA[@]}"; do
    args+=("--exclude-table-data-and-children=public.${table}")
  done
  if ! docker exec -i "${PG_CONTAINER}" pg_dump -U "${DB_USER}" -d "${DB_NAME}" \
       --format=custom --compress=6 "${args[@]}" > "${out}"; then
    rm -f "${out}"
    return 1
  fi
  [[ -s "${out}" ]] || { rm -f "${out}"; return 1; }
}

# list_dump FILE
# pg_restore --list of FILE. The host's client when there is one, otherwise
# the container's, reading the file on standard input.
list_dump() {
  if command -v pg_restore >/dev/null 2>&1; then
    pg_restore --list "$1"
  else
    docker exec -i "${PG_CONTAINER}" pg_restore --list < "$1"
  fi
}

# verify_dump FILE
# Prints the number of entries in the dump's table of contents. Returns
# non-zero, saying why, when the listing does not show what a dump must hold.
#
# Every check reads the listing from a here-string, never through a pipe.
# ``grep -q`` stops at its first match, so a pipe's writer is left with the
# rest of a 42 KB listing and dies of SIGPIPE; under ``set -o pipefail``, which
# both callers set, that exit 141 reads as "not found" and a sound dump is
# rejected. It fired on whichever table matched earliest, so it looked random:
# 21 of 30 runs on this machine.
verify_dump() {
  local file="$1" listing table entries
  listing="$(list_dump "${file}")" || { say "pg_restore cannot list ${file}"; return 1; }
  entries="$(command grep -cE '^[0-9]+;' <<< "${listing}" || true)"
  if ! command grep -qE "^[0-9]+; [0-9]+ [0-9]+ TABLE DATA public ${DUMP_SENTINEL_TABLE} " <<< "${listing}"; then
    say "${file} carries no data for ${DUMP_SENTINEL_TABLE}; it is not a dump of this database"
    return 1
  fi
  for table in "${DUMP_EXCLUDED_DATA[@]}"; do
    if ! command grep -qE "^[0-9]+; [0-9]+ [0-9]+ TABLE public ${table} " <<< "${listing}"; then
      say "${file} lacks the schema of ${table}"
      return 1
    fi
    if command grep -qE "^[0-9]+; [0-9]+ [0-9]+ TABLE DATA public ${table} " <<< "${listing}"; then
      say "${file} carries the data of ${table}, which a dump leaves out"
      return 1
    fi
  done
  printf '%s\n' "${entries}"
}

# make_dump KIND DIRECTORY NAME DESCRIPTION
# Dumps into DIRECTORY/NAME (through a .partial file that only a verified dump
# leaves), writes NAME.sha256 beside it and a line into DIRECTORY/MANIFEST.tsv.
# Prints the final path. Returns non-zero, leaving nothing but a log line,
# when any part fails.
make_dump() {
  local kind="$1" dir="$2" name="$3" description="$4" partial final entries digest bytes
  mkdir -p "${dir}"
  final="${dir}/${name}"
  partial="${final}.partial"
  rm -f "${partial}"
  say "dumping ${DB_NAME} into ${partial} (schema and data, without the data of ${DUMP_EXCLUDED_DATA[*]})"
  dump_database "${partial}" || { log "${kind} dump FAILED: pg_dump did not complete"; return 1; }
  if ! entries="$(verify_dump "${partial}")"; then
    log "${kind} dump FAILED verification; removed ${partial}"
    rm -f "${partial}"
    return 1
  fi
  digest="$(sha256sum "${partial}" | awk '{print $1}')"
  bytes="$(stat -c %s "${partial}")"
  mv "${partial}" "${final}"
  printf '%s  %s\n' "${digest}" "${name}" > "${final}.sha256"
  [[ -s "${dir}/MANIFEST.tsv" ]] \
    || printf 'written\tkind\tfile\tbytes\tsha256\ttoc_entries\tdescription\n' > "${dir}/MANIFEST.tsv"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -Is)" "${kind}" "${name}" "${bytes}" "${digest}" \
    "${entries}" "${description}" >> "${dir}/MANIFEST.tsv"
  log "${kind} dump ${final}: ${bytes} bytes, ${entries} entries listed, sha256 ${digest}"
  printf '%s\n' "${final}"
}

# keep_newest DIRECTORY GLOB COUNT
# Deletes all but the COUNT newest files matching GLOB (names sort by their
# UTC stamp), with their .sha256, logging each deletion.
keep_newest() {
  local dir="$1" glob="$2" count="$3" files old
  mapfile -t files < <(find "${dir}" -maxdepth 1 -type f -name "${glob}" -printf '%f\n' | sort)
  (( ${#files[@]} > count )) || return 0
  for old in "${files[@]:0:${#files[@]}-count}"; do
    rm -f "${dir}/${old}" "${dir}/${old}.sha256"
    log "deleted the old dump ${dir}/${old}; the newest ${count} are kept"
  done
}

# free_bytes PATH
# Bytes available to this user on the filesystem that holds PATH, or that
# will hold it: a directory not created yet is measured at its nearest parent.
free_bytes() {
  local path="$1"
  while [[ ! -e "${path}" && "${path}" != / ]]; do path="$(dirname "${path}")"; done
  df --output=avail -B1 "${path}" 2>/dev/null | awk 'NR==2{print $1}'
}
