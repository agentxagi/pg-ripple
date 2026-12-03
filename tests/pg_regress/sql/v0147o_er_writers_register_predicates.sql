-- pg_regress test: entity resolution registers the predicates it writes into vp_rare
--
-- FB-0461.  resolve_entities() writes its owl:sameAs triples (stage 1) and its
-- resolvedAt provenance triples (stage 5) straight into vp_rare, and did not give
-- the predicates a row in _pg_ripple.predicates nor count the rows: the promotion
-- to a table of its own never fired for them and, with vacuum_vp_rare() working,
-- they would be read as dead.  The writers now register the predicate and add the
-- rows they really inserted to its counter, like insert_triple.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;
SET pg_ripple.sameas_reasoning = off;

-- Stage 1 reads the declaration "<x> owl:InverseFunctionalProperty <ssn>", then the
-- subjects of the two graphs that share a value of <ssn>.
SELECT pg_ripple.load_ntriples(
  E'<http://v0147o.test/decl> <http://www.w3.org/2002/07/owl#InverseFunctionalProperty> <http://v0147o.test/ssn> .\n'
) AS declared;
SELECT pg_ripple.load_ntriples_into_graph(
  E'<http://v0147o.test/a1> <http://v0147o.test/ssn> <http://v0147o.test/n1> .\n' ||
  E'<http://v0147o.test/a2> <http://v0147o.test/ssn> <http://v0147o.test/n2> .\n',
  'http://v0147o.test/gA'
) AS source_loaded;
SELECT pg_ripple.load_ntriples_into_graph(
  E'<http://v0147o.test/b1> <http://v0147o.test/ssn> <http://v0147o.test/n1> .\n' ||
  E'<http://v0147o.test/b2> <http://v0147o.test/ssn> <http://v0147o.test/n2> .\n',
  'http://v0147o.test/gB'
) AS target_loaded;

-- The counters before the run (what other tests left, or 0 when there is no row).
CREATE TEMP TABLE v0147o_ids AS
SELECT pg_ripple.encode_term('http://www.w3.org/2002/07/owl#sameAs', 0::smallint) AS same_p,
       pg_ripple.encode_term('http://pg-ripple.org/ns/resolvedAt', 0::smallint) AS at_p,
       pg_ripple.encode_term('http://v0147o.test/gA', 0::smallint) AS g_a;
CREATE TEMP TABLE v0147o_before AS
SELECT i.same_p, i.at_p,
       coalesce((SELECT triple_count FROM _pg_ripple.predicates WHERE id = i.same_p), 0) AS same_count,
       coalesce((SELECT triple_count FROM _pg_ripple.predicates WHERE id = i.at_p), 0) AS at_count,
       (SELECT count(*) FROM _pg_ripple.predicates WHERE id IN (i.same_p, i.at_p) AND table_oid IS NOT NULL) AS promoted
FROM v0147o_ids i;

SELECT (pg_ripple.resolve_entities('http://v0147o.test/gA', 'http://v0147o.test/gB'))::jsonb ->> 'asserted' AS asserted;

-- Two owl:sameAs rows and two provenance rows were written, in vp_rare.
SELECT (SELECT count(*) FROM _pg_ripple.vp_rare WHERE p = i.same_p AND g = i.g_a) AS sameas_rows,
       (SELECT count(*) FROM _pg_ripple.vp_rare WHERE p = i.at_p AND g = i.g_a) AS provenance_rows
FROM v0147o_ids i;

-- Both predicates are in the catalog and their counters grew by exactly the rows the run
-- inserted.  When an earlier test of the suite left owl:sameAs promoted to a table of its
-- own, its counter is the table's and the writer must leave it alone (the same rule as the
-- CONSTRUCT writer), so the check reads "promoted, or grew by two".
SELECT (SELECT count(*) FROM _pg_ripple.predicates p WHERE p.id IN (i.same_p, i.at_p)) AS catalog_rows,
       (b.promoted > 0
        OR (SELECT triple_count FROM _pg_ripple.predicates WHERE id = i.same_p) - b.same_count = 2) AS sameas_counter_ok,
       (SELECT triple_count FROM _pg_ripple.predicates WHERE id = i.at_p) - b.at_count = 2 AS provenance_counter_ok
FROM v0147o_ids i, v0147o_before b;

-- vacuum_vp_rare() does not list them.
SELECT count(*) AS vacuumed
FROM pg_ripple.vacuum_vp_rare() v, v0147o_ids i
WHERE v.predicate_id IN (i.same_p, i.at_p);

-- Clearing the graphs takes the rows out through the normal delete path, which lowers the
-- counters by the same amount: the catalog stays consistent and the test can run again.
SELECT pg_ripple.sparql_update('CLEAR GRAPH <http://v0147o.test/gA>') >= 0 AS source_cleared;
SELECT pg_ripple.sparql_update('CLEAR GRAPH <http://v0147o.test/gB>') >= 0 AS target_cleared;
SELECT pg_ripple.sparql_update('DELETE DATA { <http://v0147o.test/decl> <http://www.w3.org/2002/07/owl#InverseFunctionalProperty> <http://v0147o.test/ssn> }') >= 0 AS declaration_removed;
SELECT (b.promoted > 0
        OR (SELECT triple_count FROM _pg_ripple.predicates WHERE id = i.same_p) = b.same_count) AS sameas_counter_restored,
       (SELECT triple_count FROM _pg_ripple.predicates WHERE id = i.at_p) = b.at_count AS provenance_counter_restored
FROM v0147o_ids i, v0147o_before b;
