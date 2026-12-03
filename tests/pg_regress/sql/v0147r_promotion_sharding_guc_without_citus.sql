-- pg_regress test: promoting a predicate with pg_ripple.citus_sharding_enabled = on and no Citus
--
-- With the GUC on and the Citus extension not installed, the promotion of a predicate to a
-- table of its own called create_distributed_table() and the load that crossed the
-- promotion threshold ended in ERROR "function create_distributed_table(unknown,
-- unknown, colocate_with => unknown) does not exist" (the Datalog convergence suite of the CI,
-- which loads schema.org triples, hit it).  The distribution path now runs only when
-- the extension is installed: the predicate is promoted and stays a local table.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;

SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'citus') AS citus_installed;

SET pg_ripple.vp_promotion_threshold = 100;
SET pg_ripple.citus_sharding_enabled = on;

-- 100 distinct triples of one predicate cross the threshold at the end of the load.
SELECT pg_ripple.load_nquads(
    (SELECT string_agg(format(
        '<https://v0147r.test/s%s> <https://v0147r.test/p> "x" <https://v0147r.test/g> .', i),
        E'\n')
     FROM generate_series(1, 100) i), false) = 100 AS load_100_distinct;

-- The predicate got its own table, and no error stopped the load.
SELECT EXISTS (
    SELECT 1 FROM _pg_ripple.predicates p
    JOIN _pg_ripple.dictionary d ON d.id = p.id
    WHERE d.value = 'https://v0147r.test/p' AND p.table_oid IS NOT NULL
) AS promoted;

SELECT count(*) AS triples_found
FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <https://v0147r.test/p> "x" }$$);

RESET pg_ripple.citus_sharding_enabled;
RESET pg_ripple.vp_promotion_threshold;

-- Clean up.
SELECT pg_ripple.sparql_update('CLEAR GRAPH <https://v0147r.test/g>') >= 0 AS graph_cleared;
