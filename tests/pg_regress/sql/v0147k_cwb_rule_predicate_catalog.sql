-- pg_regress test: a CONSTRUCT writeback rule registers the predicate it writes
--
-- FB-0439.  A rule writes its derived triples straight into vp_rare, and did not
-- give a predicate that is new to the store a row in _pg_ripple.predicates.  The
-- translator read "no catalog row" as "no storage" and compiled a bound-predicate
-- pattern to an empty scan: GRAPH <out> { ?s <q-new> ?o } found nothing while
-- GRAPH <out> { ?s ?p ?o } found the triple.  And vacuum_vp_rare(), which counts
-- the rows of a predicate with no live counter as dead, listed them for removal.
-- The writer registers the predicate and keeps its counter (retract lowers it);
-- the resolvers read a predicate with no catalog row as rare.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;

SELECT pg_ripple.load_ntriples(
  E'<http://v0147k.test/a> <http://v0147k.test/p1> <http://v0147k.test/b> .\n' ||
  E'<http://v0147k.test/c> <http://v0147k.test/p1> <http://v0147k.test/d> .\n'
) AS triples_loaded;

-- <q-new> is a predicate the store has never seen.
SELECT pg_ripple.create_construct_rule(
  'v0147k_rule',
  'CONSTRUCT { ?s <http://v0147k.test/q-new> ?o } WHERE { ?s <http://v0147k.test/p1> ?o }',
  'http://v0147k.test/out'
) IS NULL AS rule_created;

-- Run twice on this connection: no stale empty plan either.
SELECT count(*) AS bound_predicate FROM pg_ripple.sparql($$SELECT ?s ?o WHERE { GRAPH <http://v0147k.test/out> { ?s <http://v0147k.test/q-new> ?o } }$$);
SELECT count(*) AS bound_predicate_again FROM pg_ripple.sparql($$SELECT ?s ?o WHERE { GRAPH <http://v0147k.test/out> { ?s <http://v0147k.test/q-new> ?o } }$$);
SELECT count(*) AS free_predicate FROM pg_ripple.sparql($$SELECT ?s ?p ?o WHERE { GRAPH <http://v0147k.test/out> { ?s ?p ?o } }$$);
-- The path translator resolves the predicate the same way.
SELECT count(*) AS path_plus FROM pg_ripple.sparql($$SELECT ?s ?o WHERE { GRAPH <http://v0147k.test/out> { ?s <http://v0147k.test/q-new>+ ?o } }$$);

-- The predicate is in the catalog, counted, with no table of its own.
SELECT count(*) AS catalog_rows, sum(triple_count) AS counter, bool_and(table_oid IS NULL) AS no_table
FROM _pg_ripple.predicates
WHERE id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147k.test/q-new');

-- vacuum_vp_rare() must not list the rows of a predicate with a live counter as dead.
SELECT count(*) AS vacuumed_q_new FROM pg_ripple.vacuum_vp_rare()
WHERE predicate_id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147k.test/q-new');
SELECT count(*) AS still_bound FROM pg_ripple.sparql($$SELECT ?s ?o WHERE { GRAPH <http://v0147k.test/out> { ?s <http://v0147k.test/q-new> ?o } }$$);

-- A full recompute clears the derived rows and writes them again: the counter
-- follows, it does not grow on every refresh.
SELECT pg_ripple.refresh_construct_rule('v0147k_rule') AS refreshed;
SELECT pg_ripple.refresh_construct_rule('v0147k_rule') AS refreshed_again;
SELECT sum(triple_count) AS counter_after_refreshes
FROM _pg_ripple.predicates
WHERE id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147k.test/q-new');

-- Dropping the rule retracts its triples and brings the counter to 0.
SELECT pg_ripple.drop_construct_rule('v0147k_rule') AS rule_dropped;
SELECT sum(triple_count) AS counter_after_drop
FROM _pg_ripple.predicates
WHERE id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147k.test/q-new');
SELECT count(*) AS bound_after_drop FROM pg_ripple.sparql($$SELECT ?s ?o WHERE { GRAPH <http://v0147k.test/out> { ?s <http://v0147k.test/q-new> ?o } }$$);

-- Cleanup.
SELECT pg_ripple.delete_triple('<http://v0147k.test/a>', '<http://v0147k.test/p1>', '<http://v0147k.test/b>') >= 0 AS deleted_a;
SELECT pg_ripple.delete_triple('<http://v0147k.test/c>', '<http://v0147k.test/p1>', '<http://v0147k.test/d>') >= 0 AS deleted_c;
