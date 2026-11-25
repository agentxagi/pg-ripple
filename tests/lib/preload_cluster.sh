#!/usr/bin/env bash
# tests/lib/preload_cluster.sh
#
# Helpers for integration tests that need a throwaway PostgreSQL 18 cluster with
# `shared_preload_libraries = 'pg_ripple'`: the merge background workers, the
# shared-memory counters and the logical apply worker only exist there, so
# pg_regress and #[pg_test] (no preload) cannot reach them.
#
# Source it, then call `pc_init`, `pc_start`, ...  The cluster lives in a
# temporary directory (unix socket only, no TCP) that `pc_cleanup` removes.
#
# Environment:
#   PG_CONFIG  pg_config of the PostgreSQL the extension is installed into
#              (default: the newest ~/.pgrx/18.*/pgrx-install/bin/pg_config)
#   RUN_AS     user to run initdb/pg_ctl as when the script runs as root
#              (PostgreSQL refuses to start as root); the .so must be readable
#              by that user
#   TMPDIR     where the cluster directory is created

pc_fail() { echo "[FAIL] $*" >&2; exit 1; }
pc_info() { echo "[info] $*"; }
pc_ok()   { echo "[  ok] $*"; }

PG_CONFIG="${PG_CONFIG:-$(ls -d "${HOME}"/.pgrx/18.*/pgrx-install/bin/pg_config 2>/dev/null | sort -V | tail -n 1)}"
[ -x "${PG_CONFIG:-}" ] || pc_fail "pg_config not found; set PG_CONFIG to the PostgreSQL 18 the extension is installed into"
PC_BINDIR="$("${PG_CONFIG}" --bindir)"
PC_RUN_AS="${RUN_AS:-}"
PC_SUPER="${PC_RUN_AS:-$(id -un)}"

pc_as() { if [ -n "${PC_RUN_AS}" ]; then runuser -u "${PC_RUN_AS}" -- "$@"; else "$@"; fi; }

# pc_init <name> [postgresql.conf line]...   creates the data directory
pc_init() {
    PC_DIR="$(mktemp -d)/${1}"
    shift
    mkdir -p "${PC_DIR}"
    [ -z "${PC_RUN_AS}" ] || chown -R "${PC_RUN_AS}" "$(dirname "${PC_DIR}")"
    PC_PORT="${PC_PORT:-$((20000 + RANDOM % 20000))}"
    pc_as "${PC_BINDIR}/initdb" -D "${PC_DIR}/data" -A trust -E UTF8 --no-locale >/dev/null
    {
        echo "port = ${PC_PORT}"
        echo "unix_socket_directories = '${PC_DIR}'"
        echo "listen_addresses = ''"
        echo "fsync = off"
        echo "allow_system_table_mods = on"
        echo "shared_preload_libraries = 'pg_ripple'"
        for line in "$@"; do echo "${line}"; done
    } >> "${PC_DIR}/data/postgresql.conf"
}

pc_start()   { pc_as "${PC_BINDIR}/pg_ctl" -D "${PC_DIR}/data" -l "${PC_DIR}/log" -w start >/dev/null; }
pc_restart() { pc_as "${PC_BINDIR}/pg_ctl" -D "${PC_DIR}/data" -l "${PC_DIR}/log" -w restart >/dev/null; }
pc_stop()    { pc_as "${PC_BINDIR}/pg_ctl" -D "${PC_DIR}/data" -m immediate stop >/dev/null 2>&1 || true; }

# pc_psql <db> psql-args...   tuples only, unaligned, stops at the first error
pc_psql() {
    local db=$1; shift
    "${PC_BINDIR}/psql" -h "${PC_DIR}" -p "${PC_PORT}" -U "${PC_SUPER}" -d "${db}" \
        -X -q -A -t -v ON_ERROR_STOP=1 "$@"
}

# pc_wait <seconds> <description> <command...>   polls a command until it succeeds
pc_wait() {
    local limit=$1 what=$2; shift 2
    local i
    for ((i = 0; i < limit * 4; i++)); do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 0.25
    done
    return 1
}

# pc_cleanup   stops the cluster and removes it; call it from an EXIT trap
pc_cleanup() {
    [ -z "${PC_DIR:-}" ] || { pc_stop; rm -rf "$(dirname "${PC_DIR}")"; }
}
