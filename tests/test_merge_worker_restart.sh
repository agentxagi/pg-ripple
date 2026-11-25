#!/usr/bin/env bash
# tests/test_merge_worker_restart.sh
#
# The merge worker skips a cycle while the shared-memory counter of unmerged
# delta rows (shmem::TOTAL_DELTA_ROWS) is zero.  That counter is zero after every
# restart whatever the delta tables hold, and it only moved for insert_triple and
# the bulk loaders, so a delta that already held rows, or that grew by inference,
# was merged only when some counted write happened to arrive (item 10 of
# docs/valorbrain/PENDENCIAS.md).
#
# Four cases against a real cluster with pg_ripple preloaded; each waits for the
# delta of one predicate to be merged into main:
#   sighup     restart with a high merge_threshold, then lower it and reload;
#   restart    restart with a low merge_threshold and a delta above it;
#   plain      pg_ripple.infer() fills the head's delta;
#   seminaive  pg_ripple.infer_with_stats() fills the head's delta.
#
# Usage: bash tests/test_merge_worker_restart.sh
#        (needs the extension installed into PG_CONFIG's PostgreSQL)

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/preload_cluster.sh
source "${HERE}/lib/preload_cluster.sh"
trap pc_cleanup EXIT

WAIT_SECS="${WAIT_SECS:-20}"
DB=mwr
T=https://mwr.test

pc_init mwr \
    "pg_ripple.worker_database = '${DB}'" \
    "pg_ripple.merge_interval_secs = 1" \
    "pg_ripple.merge_threshold = 1000000"
pc_start
pc_psql postgres -c "CREATE DATABASE ${DB}"
pc_psql "${DB}" -c "CREATE EXTENSION pg_ripple" 2>/dev/null

# Rows of a predicate's view / main / delta; -1 while it has no such table yet.
pc_psql "${DB}" -c "
CREATE FUNCTION public.mwr_rows(iri text, part text) RETURNS bigint LANGUAGE plpgsql AS \$\$
DECLARE pid bigint; n bigint;
BEGIN
  SELECT d.id INTO pid FROM _pg_ripple.dictionary d WHERE d.value = iri;
  IF pid IS NULL OR to_regclass(format('_pg_ripple.%I', 'vp_' || pid || part)) IS NULL THEN
    RETURN -1;
  END IF;
  EXECUTE format('SELECT count(*) FROM _pg_ripple.%I', 'vp_' || pid || part) INTO n;
  RETURN n;
END \$\$"

rows() { pc_psql "${DB}" -c "SELECT public.mwr_rows('${T}/$1', '$2')"; }
delta_is_zero() { [ "$(rows "$1" _delta)" = 0 ]; }

# load <pred> <n> <from> <subject prefix>: insert <n> triples <prefix><i> <pred> <o>
# (i from <from>) into one graph, promoting predicates at 100 triples.
load() {
    pc_psql "${DB}" -c "SET pg_ripple.vp_promotion_threshold = 100;
        SELECT count(*) FROM generate_series($3, $3 + $2 - 1) AS i
        WHERE pg_ripple.insert_triple('<${T}/$4' || i || '>', '<${T}/$1>', '<${T}/o>', '<${T}/g>') > 0" >/dev/null
}

# A case that does not merge is reported and the next one still runs, so a single
# run shows every case that fails.
FAILED=0
expect_merged() {
    local label=$1 pred=$2
    if pc_wait "${WAIT_SECS}" "${label}" delta_is_zero "${pred}"; then
        pc_ok "${label}: delta of ${pred} merged (main now $(rows "${pred}" _main) rows)"
    else
        FAILED=$((FAILED + 1))
        echo "[FAIL] ${label}: delta of ${pred} still has $(rows "${pred}" _delta) rows ${WAIT_SECS} s after the trigger; the worker did not evaluate it" >&2
    fi
}

# ── sighup: restart with a high threshold, then lower it ─────────────────────
pc_info "case sighup"
load p 250 1 s
pc_psql "${DB}" -c "SELECT pg_ripple.promote_rare_predicates()" >/dev/null
load p 150 1000 t
[ "$(rows p _delta)" -ge 100 ] || pc_fail "setup: delta of p has $(rows p _delta) rows, expected at least 100"
pc_restart                       # counter back to 0, delta untouched
sleep 3                          # first cycle after start: threshold 1,000,000, nothing to merge
[ "$(rows p _delta)" -ge 100 ] || pc_fail "setup: delta of p merged although merge_threshold is 1,000,000"
pc_psql "${DB}" -c "ALTER SYSTEM SET pg_ripple.merge_threshold = 100" -c "SELECT pg_reload_conf()" >/dev/null
expect_merged sighup p

# ── restart: low threshold already in the file, delta above it ───────────────
pc_info "case restart"
pc_psql "${DB}" -c "ALTER SYSTEM SET pg_ripple.merge_threshold = 1000000" -c "SELECT pg_reload_conf()" >/dev/null
sleep 2
load p 150 2000 u
[ "$(rows p _delta)" -ge 100 ] || pc_fail "setup: delta of p has $(rows p _delta) rows, expected at least 100"
pc_psql "${DB}" -c "ALTER SYSTEM SET pg_ripple.merge_threshold = 100" >/dev/null
pc_restart
expect_merged restart p

# ── inference ────────────────────────────────────────────────────────────────
# The worker only looks at predicates in its cache (reloaded on SIGHUP and every
# 60 s), so both heads are created, filled by a counted write and merged by hand
# first, and the cluster restarted: the cache then lists them and the counter is 0.
pc_info "inference setup"
load q1 150 1 w
load q2 150 1 v
pc_psql "${DB}" -c "SELECT pg_ripple.compact()" >/dev/null
[ "$(rows q1 _delta)" = 0 ] && [ "$(rows q2 _delta)" = 0 ] || pc_fail "setup: compact() left rows in the deltas of q1/q2"
pc_psql "${DB}" -c "SELECT pg_ripple.load_rules('?x <${T}/q1> ?y :- ?x <${T}/p> ?y .', 'mwr_plain')" >/dev/null
pc_psql "${DB}" -c "SELECT pg_ripple.load_rules('?x <${T}/q2> ?y :- ?x <${T}/p> ?y .', 'mwr_semi')" >/dev/null
pc_restart
sleep 3

pc_info "case plain"
pc_psql "${DB}" -c "SELECT pg_ripple.infer('mwr_plain')" >/dev/null
[ "$(rows q1 _delta)" -ge 100 ] || pc_fail "setup: inference left $(rows q1 _delta) rows in the delta of q1"
expect_merged plain q1

pc_info "case seminaive"
pc_psql "${DB}" -c "SELECT pg_ripple.infer_with_stats('mwr_semi')" >/dev/null
[ "$(rows q2 _delta)" -ge 100 ] || pc_fail "setup: inference left $(rows q2 _delta) rows in the delta of q2"
expect_merged seminaive q2

if [ "${FAILED}" -ne 0 ]; then
    pc_fail "${FAILED} merge worker case(s) did not merge their delta"
fi
echo "all merge worker cases passed"
