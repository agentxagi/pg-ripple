#!/usr/bin/env bash
# tests/test_dictionary_cache.sh
#
# The shared-memory encode cache (hash of a term -> dictionary id) and the per-backend
# caches in front of it only exist, or only matter across backends, in a cluster with
# pg_ripple preloaded, so pg_regress cannot reach them.  Two checks (FB-0510):
#
# 1. The shared cache is scoped by database.  The same IRIs get different ids in two
#    databases of one cluster (inserted in opposite orders); every triple still decodes to
#    the IRIs it was inserted with.  A cache keyed by the term alone would hand the first
#    database's id to the second and the triple would decode as another term.
#
# 2. Deleting dictionary rows (`vacuum_dictionary()`, `erase_subject()`) drops the cached
#    ids of the deleted terms, in the backend that deleted, in the shared cache and in
#    the other backends.  Before, the next insert of the same IRI got the cached id of the
#    deleted row, stored a triple that pointed at it and decoded as an empty term ("dictionary
#    entry missing ... possible dictionary corruption") with no error at the insert.  A
#    second session that already holds the term in its own cache does the second insert.
#
# Usage: bash tests/test_dictionary_cache.sh

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/preload_cluster.sh
source "${HERE}/lib/preload_cluster.sh"
trap pc_cleanup EXIT

T=https://dc.test
G=https://dc.test/g

pc_init dictcache "pg_ripple.worker_database = 'dc1'"
pc_start
pc_psql postgres -c "CREATE DATABASE dc1" -c "CREATE DATABASE dc2"
for db in dc1 dc2; do
    pc_psql "${db}" -c "CREATE EXTENSION pg_ripple" 2>/dev/null
done

# ── 1. Two databases, opposite insertion order ───────────────────────────────

ins() { # db subject object
    pc_psql "$1" -c "SELECT pg_ripple.insert_triple('<${T}/$2>', '<${T}/p>', '<${T}/$3>', '${G}')" >/dev/null 2>&1
}
for pair in "X a" "Y b" "Z c"; do ins dc1 ${pair}; done
for pair in "Z c" "Y b" "X a"; do ins dc2 ${pair}; done

decoded() { # db -> "X>a,Y>b,Z>c"
    pc_psql "$1" -c "SELECT string_agg(replace(replace(r->>'s', '<${T}/', ''), '>', '') || '>' ||
                            replace(replace(r->>'o', '<${T}/', ''), '>', ''), ',' ORDER BY r->>'s')
                     FROM pg_ripple.sparql('SELECT ?s ?o WHERE { GRAPH <${G}> { ?s <${T}/p> ?o } }') AS t(r)" 2>/dev/null
}
for db in dc1 dc2; do
    got="$(decoded "${db}")"
    [ "${got}" = "X>a,Y>b,Z>c" ] || pc_fail "database ${db} decodes its triples as '${got}', expected 'X>a,Y>b,Z>c'"
done
x1="$(pc_psql dc1 -c "SELECT id FROM _pg_ripple.dictionary WHERE value = '${T}/X'" 2>/dev/null)"
x2="$(pc_psql dc2 -c "SELECT id FROM _pg_ripple.dictionary WHERE value = '${T}/X'" 2>/dev/null)"
[ "${x1}" != "${x2}" ] || pc_fail "setup: the two databases gave the same id (${x1}) to the same IRI, the check proves nothing"
pc_ok "two databases, one cluster: ids ${x1} and ${x2} for the same IRI, every triple decodes"

# ── 2. Deleted dictionary rows leave no cached ids behind ────────────────────

# One session that stays open (and keeps its own cache) between the deletion and the second insert.
FIFO="${PC_DIR}/session.fifo"
OUT="${PC_DIR}/session.out"
mkfifo "${FIFO}"
: > "${OUT}"
pc_psql dc1 < "${FIFO}" > "${OUT}" 2>&1 &
session=$!
exec 7> "${FIFO}"
say() { printf '%s\n' "$1" >&7; }
await() { pc_wait 20 "$1" grep -q "^$1\$" "${OUT}" || { cat "${OUT}" >&2; pc_fail "the open session never printed $1"; }; }

say "SELECT pg_ripple.insert_triple('<${T}/s1>', '<${T}/q>', '<${T}/Ghost>', '${G}') > 0;"
say "SELECT 'first-insert-done';"
await first-insert-done

# Another session deletes the triple and vacuums the dictionary: the IRI's row is gone.
pc_psql dc1 -c "SELECT pg_ripple.delete_triple_from_graph('<${T}/s1>', '<${T}/q>', '<${T}/Ghost>', '${G}')" >/dev/null 2>&1
vacuumed="$(pc_psql dc1 -c "SELECT pg_ripple.vacuum_dictionary()" 2>/dev/null)"
[ "${vacuumed}" -ge 1 ] || pc_fail "vacuum_dictionary() removed ${vacuumed} rows, expected at least the deleted IRI"
rows="$(pc_psql dc1 -c "SELECT count(*) FROM _pg_ripple.dictionary WHERE value = '${T}/Ghost'" 2>/dev/null)"
[ "${rows}" = 0 ] || pc_fail "setup: the dictionary still has ${rows} row(s) for the vacuumed IRI"

# The open session, which cached the IRI, inserts it again, and so does a new session.
say "SELECT pg_ripple.insert_triple('<${T}/s2>', '<${T}/q>', '<${T}/Ghost>', '${G}') > 0;"
say "SELECT 'second-insert-done';"
await second-insert-done
pc_psql dc1 -c "SELECT pg_ripple.insert_triple('<${T}/s3>', '<${T}/q>', '<${T}/Ghost>', '${G}')" >/dev/null 2>&1
exec 7>&-
wait "${session}" || true

rows="$(pc_psql dc1 -c "SELECT count(*) FROM _pg_ripple.dictionary WHERE value = '${T}/Ghost'" 2>/dev/null)"
[ "${rows}" = 1 ] || pc_fail "after vacuum_dictionary() the IRI has ${rows} dictionary row(s), expected 1: the inserts used a cached id of the deleted row"
got="$(pc_psql dc1 -c "SELECT string_agg((r->>'s') || ' ' || coalesce(nullif(r->>'o', ''), 'EMPTY'), ',' ORDER BY r->>'s')
                       FROM pg_ripple.sparql('SELECT ?s ?o WHERE { GRAPH <${G}> { ?s <${T}/q> ?o } }') AS t(r)" 2>/dev/null)"
want="<${T}/s2> <${T}/Ghost>,<${T}/s3> <${T}/Ghost>"
[ "${got}" = "${want}" ] || pc_fail "the triples inserted after vacuum_dictionary() decode as '${got}', expected '${want}'"
pc_ok "vacuum_dictionary(): the next inserts of the same IRI, from the session that cached it and from a new one, create the row again and decode"

# erase_subject() deletes the dictionary row of the subject the same way.
pc_psql dc1 -c "SELECT pg_ripple.insert_triple('<${T}/Erased>', '<${T}/q>', '<${T}/o1>', '${G}')" >/dev/null 2>&1
pc_psql dc1 -c "SELECT count(*) FROM pg_ripple.erase_subject('${T}/Erased')" >/dev/null 2>&1
pc_psql dc1 -c "SELECT pg_ripple.insert_triple('<${T}/Erased>', '<${T}/q>', '<${T}/o2>', '${G}')" >/dev/null 2>&1
rows="$(pc_psql dc1 -c "SELECT count(*) FROM _pg_ripple.dictionary WHERE value = '${T}/Erased'" 2>/dev/null)"
[ "${rows}" = 1 ] || pc_fail "after erase_subject() the subject has ${rows} dictionary row(s), expected 1"
pc_ok "erase_subject(): inserting the erased IRI again creates its row again"
