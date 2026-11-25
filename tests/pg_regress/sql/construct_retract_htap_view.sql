-- pg_regress test: dropping a CONSTRUCT rule hides its rows in an HTAP head
-- whose view has no tombstone join (pendencia 6).
--
-- Regression for: construct_rules/retract.rs inserts tombstones for the rows
-- the rule owns in vp_{id}_main, but never told the view.  After a clean merge
-- a predicate with no tombstones has the tombstone-skip view (no LEFT JOIN on
-- vp_{id}_tombstones); the delete paths of insert_triple/delete_triple switch it
-- back to the tombstone-aware form when tombstone_count goes 0 -> n, the retract
-- path did not, so the retracted rows stayed visible through the view.
--
-- Layout: 150 source triples in one graph, a CONSTRUCT rule copying them to the
-- head <derived> (above the promotion threshold of 100, so the head gets a
-- dedicated HTAP table), compact() to move the rows into main and put the view in
-- the skip form, then drop_construct_rule(..., retract := true).

-- Deterministic output in the shared regress database: the lazy-load WARNING and
-- the NOTICEs that name predicate ids depend on what ran before.
SET client_min_messages TO error;

CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;
SET pg_ripple.vp_promotion_threshold = 100;

SELECT pg_ripple.drop_construct_rule('cr6_rule') IS NOT NULL AS rule_reset;
SELECT pg_ripple.drop_graph('https://cr6.test/src_g') >= 0 AS src_graph_reset;
SELECT pg_ripple.drop_graph('https://cr6.test/target') >= 0 AS target_graph_reset;

SELECT count(*) = 150 AS source_loaded
FROM generate_series(1, 150) AS i
WHERE pg_ripple.insert_triple(
        '<https://cr6.test/s' || i || '>',
        '<https://cr6.test/src>',
        '<https://cr6.test/o>',
        '<https://cr6.test/src_g>') > 0;

SELECT pg_ripple.create_construct_rule(
    'cr6_rule',
    'CONSTRUCT { ?s <https://cr6.test/derived> ?o } WHERE { GRAPH <https://cr6.test/src_g> { ?s <https://cr6.test/src> ?o } }',
    'https://cr6.test/target'
) IS NULL AS rule_created;

SELECT pg_ripple.promote_rare_predicates() >= 0 AS head_promoted;
SELECT pg_ripple.compact() >= 0 AS compacted;

-- Part counts and view shape of the head.
CREATE FUNCTION pg_temp.cr6_pid() RETURNS bigint LANGUAGE sql AS $$
  SELECT d.id FROM _pg_ripple.dictionary d WHERE d.value = 'https://cr6.test/derived'
$$;
CREATE FUNCTION pg_temp.cr6_rows(part text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  EXECUTE format('SELECT count(*) FROM _pg_ripple.%I', 'vp_' || pg_temp.cr6_pid() || part) INTO n;
  RETURN n;
END $$;
CREATE FUNCTION pg_temp.cr6_view_has_tombstone_join() RETURNS boolean LANGUAGE sql AS $$
  SELECT position('tombstones' IN pg_get_viewdef(to_regclass('_pg_ripple.vp_' || pg_temp.cr6_pid()), true)) > 0
$$;

SELECT (SELECT htap FROM _pg_ripple.predicates WHERE id = pg_temp.cr6_pid()) AS head_is_htap;
SELECT pg_temp.cr6_rows('') = 150 AS view_rows_before,
       pg_temp.cr6_rows('_main') = 150 AS main_rows_before,
       pg_temp.cr6_rows('_delta') = 0 AS delta_rows_before,
       pg_temp.cr6_rows('_tombstones') = 0 AS tombstones_before,
       NOT pg_temp.cr6_view_has_tombstone_join() AS view_in_skip_form_before;

SELECT pg_ripple.drop_construct_rule('cr6_rule', true) AS rule_dropped_with_retract;

-- The tombstones exist; the view must honour them.
SELECT pg_temp.cr6_rows('_tombstones') = 150 AS tombstones_written,
       (SELECT tombstone_count FROM _pg_ripple.predicates WHERE id = pg_temp.cr6_pid()) = 150
         AS tombstone_count_tracks_them,
       pg_temp.cr6_view_has_tombstone_join() AS view_is_tombstone_aware,
       pg_temp.cr6_rows('') = 0 AS retracted_rows_hidden;

-- Cleanup.
SELECT pg_ripple.drop_graph('https://cr6.test/src_g') >= 0 AS src_graph_dropped;
RESET pg_ripple.vp_promotion_threshold;
