-- pg_regress test: vacuum_vp_rare() removes the rows of a dead predicate
--
-- FB-0460.  vacuum_vp_rare() lists the predicates that have rows in vp_rare and no
-- live counter in _pg_ripple.predicates, and deletes those rows.  The DELETE ran
-- through a read-only SPI call, so with at least one dead predicate the function
-- ended in ERROR "DELETE is not allowed in a non-volatile function".  It also read
-- a predicate with NO catalog row as dead: those rows are live triples that a writer
-- put in vp_rare without registering the predicate (FB-0439, FB-0461), and the
-- function, once it ran, would have deleted them.  Dead now means: the catalog knows
-- the predicate and counts zero triples for it.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;

-- A live predicate, written the normal way (counter 1).
SELECT pg_ripple.load_ntriples(
  E'<http://v0147n.test/a> <http://v0147n.test/live> <http://v0147n.test/b> .\n'
) AS triples_loaded;

-- A dead predicate: the catalog counts zero, vp_rare still holds two stale rows.
-- A stray predicate: rows in vp_rare and NO catalog row (a writer that never registered it).
CREATE TEMP TABLE v0147n_ids AS
SELECT pg_ripple.encode_term('http://v0147n.test/dead', 0::smallint) AS dead_p,
       pg_ripple.encode_term('http://v0147n.test/stray', 0::smallint) AS stray_p,
       pg_ripple.encode_term('http://v0147n.test/x', 0::smallint) AS s1,
       pg_ripple.encode_term('http://v0147n.test/y', 0::smallint) AS s2;

INSERT INTO _pg_ripple.predicates (id, table_oid, triple_count)
SELECT dead_p, NULL, 0 FROM v0147n_ids
ON CONFLICT (id) DO UPDATE SET triple_count = 0, table_oid = NULL;
INSERT INTO _pg_ripple.vp_rare (p, s, o, g)
SELECT dead_p, s1, s2, 0 FROM v0147n_ids
UNION ALL SELECT dead_p, s2, s1, 0 FROM v0147n_ids
UNION ALL SELECT stray_p, s1, s2, 0 FROM v0147n_ids;
DELETE FROM _pg_ripple.predicates WHERE id = (SELECT stray_p FROM v0147n_ids);

SELECT (SELECT count(*) FROM _pg_ripple.vp_rare WHERE p = dead_p) AS dead_rows,
       (SELECT count(*) FROM _pg_ripple.vp_rare WHERE p = stray_p) AS stray_rows,
       (SELECT count(*) FROM _pg_ripple.predicates WHERE id = stray_p) AS stray_catalog_rows
FROM v0147n_ids;

-- The function runs, and reports the dead predicate and its two rows only.
SELECT d.value AS predicate, v.rows_removed
FROM pg_ripple.vacuum_vp_rare() v
JOIN _pg_ripple.dictionary d ON d.id = v.predicate_id
ORDER BY 1;

-- The dead rows are gone; the live predicate and the stray rows are not touched.
SELECT (SELECT count(*) FROM _pg_ripple.vp_rare WHERE p = dead_p) AS dead_rows_after,
       (SELECT count(*) FROM _pg_ripple.vp_rare WHERE p = stray_p) AS stray_rows_after,
       (SELECT count(*) FROM pg_ripple.sparql($$SELECT ?s ?o WHERE { ?s <http://v0147n.test/live> ?o }$$)) AS live_triples
FROM v0147n_ids;

-- A second run has nothing left to remove.
SELECT count(*) AS second_run FROM pg_ripple.vacuum_vp_rare();

-- Clean up what the test planted by hand.
DELETE FROM _pg_ripple.vp_rare WHERE p IN (SELECT stray_p FROM v0147n_ids);
DELETE FROM _pg_ripple.predicates WHERE id IN (SELECT dead_p FROM v0147n_ids);
