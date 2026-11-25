-- pg_regress test: a predicate that only received deletes is merged by compact(),
-- and a repeated drop_graph does not duplicate its tombstones (pendencia 5).
--
-- Regression for two defects on a promoted (HTAP) predicate whose rows live in
-- vp_{id}_main:
--   * merge_all() (compact()) merged only predicates with rows in the delta, so a
--     predicate that had received nothing but deletes kept its tombstones and the
--     dead rows in main until the next insert;
--   * drop_graph() and clear_graph_by_id() tombstoned the main rows of the graph
--     again on every call (the tombstone index is not unique, so ON CONFLICT DO
--     NOTHING never conflicts): 930 tombstones for 465 rows on one test, and a
--     triple_count decremented once per call.
--
-- Layout: <p> holds 150 triples in graph g1 and 50 in graph g2 (above the promotion
-- threshold of 100, so it has a dedicated HTAP table); compact() moves all 200 rows
-- into main.  g1 is then dropped twice.

SET client_min_messages TO error;

CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;
SET pg_ripple.vp_promotion_threshold = 100;

SELECT pg_ripple.drop_graph('https://tso.test/g1') >= 0 AS g1_reset;
SELECT pg_ripple.drop_graph('https://tso.test/g2') >= 0 AS g2_reset;
SELECT pg_ripple.compact() >= 0 AS compacted_clean;

SELECT count(*) = 150 AS g1_loaded
FROM generate_series(1, 150) AS i
WHERE pg_ripple.insert_triple('<https://tso.test/a' || i || '>', '<https://tso.test/p>',
                              '<https://tso.test/o>', '<https://tso.test/g1>') > 0;
SELECT count(*) = 50 AS g2_loaded
FROM generate_series(1, 50) AS i
WHERE pg_ripple.insert_triple('<https://tso.test/b' || i || '>', '<https://tso.test/p>',
                              '<https://tso.test/o>', '<https://tso.test/g2>') > 0;
SELECT pg_ripple.promote_rare_predicates() >= 0 AS promoted;
SELECT pg_ripple.compact() >= 0 AS compacted_loaded;

CREATE FUNCTION pg_temp.tso_pid() RETURNS bigint LANGUAGE sql AS $$
  SELECT d.id FROM _pg_ripple.dictionary d WHERE d.value = 'https://tso.test/p'
$$;
CREATE FUNCTION pg_temp.tso_rows(part text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  EXECUTE format('SELECT count(*) FROM _pg_ripple.%I', 'vp_' || pg_temp.tso_pid() || part) INTO n;
  RETURN n;
END $$;
CREATE FUNCTION pg_temp.tso_catalog() RETURNS bigint LANGUAGE sql AS $$
  SELECT triple_count FROM _pg_ripple.predicates WHERE id = pg_temp.tso_pid()
$$;

SELECT pg_temp.tso_rows('_main') = 200 AS main_rows,
       pg_temp.tso_rows('_delta') = 0 AS delta_rows,
       pg_temp.tso_rows('_tombstones') = 0 AS tombstones,
       pg_temp.tso_catalog() = 200 AS catalog_count;

-- The first drop tombstones the 150 rows of g1; the second finds them already
-- tombstoned and must neither add tombstones nor lower the counter again.
SELECT pg_ripple.drop_graph('https://tso.test/g1') = 150 AS first_drop_removed_150;
SELECT pg_ripple.drop_graph('https://tso.test/g1') = 0 AS second_drop_removed_0;
SELECT pg_temp.tso_rows('_tombstones') = 150 AS tombstones_not_doubled,
       pg_temp.tso_catalog() = 50 AS catalog_count_not_decremented_twice,
       pg_temp.tso_rows('') = 50 AS view_rows;

-- Only deletes happened since the last merge: compact() applies the tombstones.
SELECT pg_temp.tso_rows('_delta') = 0 AS delta_still_empty;
SELECT pg_ripple.compact() >= 0 AS compacted_deletes;
SELECT pg_temp.tso_rows('_main') = 50 AS dead_rows_left_main,
       pg_temp.tso_rows('_tombstones') = 0 AS tombstones_applied,
       pg_temp.tso_rows('') = 50 AS view_rows_after;

-- clear_graph_by_id (SPARQL CLEAR GRAPH) shares the tombstone insert: clearing a
-- graph twice behaves the same way.
SELECT pg_ripple.sparql_update('CLEAR GRAPH <https://tso.test/g2>') = 50 AS first_clear_removed_50;
SELECT pg_ripple.sparql_update('CLEAR GRAPH <https://tso.test/g2>') = 0 AS second_clear_removed_0;
SELECT pg_temp.tso_rows('_tombstones') = 50 AS clear_tombstones_not_doubled;
SELECT pg_ripple.compact() >= 0 AS compacted_clear;
SELECT pg_temp.tso_rows('_main') = 0 AS main_empty,
       pg_temp.tso_rows('_tombstones') = 0 AS tombstones_gone,
       pg_temp.tso_catalog() = 0 AS catalog_zero;

RESET pg_ripple.vp_promotion_threshold;
