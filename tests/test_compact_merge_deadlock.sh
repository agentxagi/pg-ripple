#!/usr/bin/env bash
# tests/test_compact_merge_deadlock.sh
#
# A manual pg_ripple.compact() and the merge background worker deadlocked with
# each other (item 1 of docs/valorbrain/PENDENCIAS.md).  Both run one
# transaction that takes ACCESS EXCLUSIVE on the view of every predicate it
# merges (held to commit) and then reads the views of ALL predicates to rebuild
# the subject/object patterns; one holding predicate A and waiting for the view
# of B, the other holding B and waiting for A, is a deadlock.  The user's
# compact() ended in ERROR and the worker's cycle panicked.
#
# The probe needs the worker, so it runs against a cluster with pg_ripple
# preloaded: three promoted predicates with 5,000 triples each, merge_threshold =
# 10 and merge_interval_secs = 1 so the worker keeps merging, and for DURATION
# seconds a writer inserting every 20 ms next to a compact() every 1.3 s.  Any
# "deadlock detected" in the server log, a failed compact() or a worker cycle lost
# on the swap lock fails the run.
#
# Usage: bash tests/test_compact_merge_deadlock.sh   (DURATION=45 by default)

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/preload_cluster.sh
source "${HERE}/lib/preload_cluster.sh"
trap pc_cleanup EXIT

DURATION="${DURATION:-45}"
ROWS="${ROWS:-5000}"           # triples per predicate; bigger tables hold the locks longer
DB=dlk
T=https://dlk.test

pc_init dlk \
    "pg_ripple.worker_database = '${DB}'" \
    "pg_ripple.merge_interval_secs = 1" \
    "pg_ripple.merge_threshold = 10" \
    "deadlock_timeout = 1s"
pc_start
pc_psql postgres -c "CREATE DATABASE ${DB}"
pc_psql "${DB}" -c "CREATE EXTENSION pg_ripple" 2>/dev/null

# Without these tables the worker's ER-monitoring prune raises an error after every
# merge cycle and the worker backs off, which hides the race being probed.
pc_psql "${DB}" -c "SELECT pg_ripple.enable_er_monitoring()" >/dev/null 2>&1

pc_info "loading 3 predicates x ${ROWS} triples"
pc_psql "${DB}" -c "SET pg_ripple.vp_promotion_threshold = 100;
    SELECT count(*) FROM generate_series(1, ${ROWS}) AS i, generate_series(1, 3) AS k
    WHERE pg_ripple.insert_triple('<${T}/s' || i || '>', '<${T}/p' || k || '>', '<${T}/o' || i || '>') > 0" >/dev/null
pc_psql "${DB}" -c "SELECT pg_ripple.promote_rare_predicates()" >/dev/null
promoted="$(pc_psql "${DB}" -c "SELECT count(*) FROM _pg_ripple.predicates WHERE htap")"
[ "${promoted}" -ge 3 ] || pc_fail "setup: only ${promoted} promoted predicates, expected at least 3"

ERRS="${PC_DIR}/compact.err"
: > "${ERRS}"
pc_info "stress for ${DURATION} s: insert_triple every 20 ms + compact() every 1.3 s"

# Writer: one autocommit statement every 20 ms.
(
    echo "SELECT pg_ripple.insert_triple('<${T}/w' || (random() * 1e9)::int || '>', '<${T}/p' || (1 + (random() * 2)::int) || '>', '<${T}/o' || (random() * 1e6)::int || '>') \\watch 0.02" |
        timeout "${DURATION}" "${PC_BINDIR}/psql" -h "${PC_DIR}" -p "${PC_PORT}" -U "${PC_SUPER}" -d "${DB}" -X -q -t -A >/dev/null 2>>"${PC_DIR}/writer.err" || true
) &
writer=$!

# compact() every 1.3 s; a failed call is recorded and the loop goes on.
compacts=0
end=$((SECONDS + DURATION))
while [ "${SECONDS}" -lt "${end}" ]; do
    pc_psql "${DB}" -c "SELECT pg_ripple.compact()" >/dev/null 2>>"${ERRS}" || true
    compacts=$((compacts + 1))
    sleep 1.3
done
wait "${writer}" || true

compact_errors="$(grep -c "ERROR" "${ERRS}" || true)"
log_deadlocks="$(grep -c "deadlock detected" "${PC_DIR}/log" || true)"
# The worker polls for its swap lock for merge_lock_timeout_ms (25 ms attempts, so
# the deadlock detector never sees it waiting) and then gives up: the same
# interference, ending in a lost cycle instead of a detected deadlock.
log_lock_giveups="$(grep -c "merge: could not lock" "${PC_DIR}/log" || true)"
grep -h "merge cycle panicked" "${PC_DIR}/log" | sed 's/panicked ([0-9]*)/panicked/' | sort | uniq -c | head -5 || true
pc_info "${compacts} compact() calls, ${compact_errors} failed; server log: ${log_deadlocks} deadlock(s), ${log_lock_giveups} lost worker cycle(s) on the swap lock"
if [ "${compact_errors}" -ne 0 ] || [ "${log_deadlocks}" -ne 0 ] || [ "${log_lock_giveups}" -ne 0 ]; then
    grep -h "ERROR" "${ERRS}" | sort | uniq -c | head -5 >&2 || true
    pc_fail "compact() and the merge worker interfered with each other"
fi
pc_ok "compact() and the merge worker never interfered"
