-- pg_regress test: a rule whose body mentions its head predicate is compiled by the
-- closure compiler only when it is a closure (FB-0510).
--
-- The closure compiler reads the predicate of each body atom and nothing else, so
-- `?c a <Collection> :- ?c a <Ordered>` derived the head for every subject that had
-- any `a` row, and `?y r ?x :- ?x r ?y` (symmetry) derived the transitive closure.
-- Namespace: https://fb0510.test/

CREATE EXTENSION IF NOT EXISTS pg_ripple;
SET search_path TO pg_ripple, public;
SET pg_ripple.rule_graph_scope = 'all';

SELECT bool_and(pg_ripple.drop_rules(r) >= 0) AS rules_reset
FROM unnest(ARRAY['fb0510_const', 'fb0510_sym']) AS r;
SELECT pg_ripple.drop_graph('https://fb0510.test/g') >= 0 AS graph_reset;
DO $$
BEGIN
    IF to_regclass('_pg_ripple.infer_state') IS NOT NULL THEN
        DELETE FROM _pg_ripple.infer_state WHERE rule_set IN ('fb0510_const', 'fb0510_sym');
    END IF;
END $$;

-- Two triples with the same predicate and different objects, and a second predicate whose
-- rows are the subject-constant case.
SELECT count(pg_ripple.insert_triple(s, p, o, 'https://fb0510.test/g')) AS loaded
FROM (VALUES
    ('<https://fb0510.test/a>', '<https://fb0510.test/type>', '<https://fb0510.test/B>'),
    ('<https://fb0510.test/c>', '<https://fb0510.test/type>', '<https://fb0510.test/Ordered>'),
    ('<https://fb0510.test/J>', '<https://fb0510.test/rel2>', '<https://fb0510.test/y1>'),
    ('<https://fb0510.test/M>', '<https://fb0510.test/rel2>', '<https://fb0510.test/y2>'),
    ('<https://fb0510.test/m>', '<https://fb0510.test/rel>', '<https://fb0510.test/n>'),
    ('<https://fb0510.test/n>', '<https://fb0510.test/rel>', '<https://fb0510.test/o>')
) AS v(s, p, o);

-- Rows of a predicate in the test graph, as `s o`, with the namespace taken off.  A head
-- predicate that gets its own table while its asserted rows are still in the shared table
-- reads without them, so the checks below look at the derived rows only.
CREATE FUNCTION pg_temp.fb0510_rows(p text) RETURNS TABLE (s text, o text) LANGUAGE sql AS $$
    SELECT replace(replace(t.r->>'s', '<https://fb0510.test/', ''), '>', ''),
           replace(replace(t.r->>'o', '<https://fb0510.test/', ''), '>', '')
    FROM pg_ripple.sparql('SELECT ?s ?o WHERE { GRAPH <https://fb0510.test/g> { ?s <https://fb0510.test/' || p || '> ?o } }') AS t(r)
    ORDER BY 1, 2
$$;

-- ── 1. A constant in the object, and a constant in the subject ───────────────────────

SELECT pg_ripple.load_rules(
    'GRAPH ?g { ?x <https://fb0510.test/type> <https://fb0510.test/Coll> } :-
       GRAPH ?g { ?x <https://fb0510.test/type> <https://fb0510.test/Ordered> } .
     GRAPH ?g { <https://fb0510.test/K> <https://fb0510.test/rel2> ?y } :-
       GRAPH ?g { <https://fb0510.test/J> <https://fb0510.test/rel2> ?y } .',
    'fb0510_const') AS rules_loaded;
SELECT pg_ripple.infer('fb0510_const') >= 0 AS infer_ran;
SELECT * FROM pg_temp.fb0510_rows('type') WHERE o = 'Coll';
SELECT * FROM pg_temp.fb0510_rows('rel2') WHERE s = 'K';

-- ── 2. A symmetric rule swaps the rows and does not close them ───────────────────────

SELECT pg_ripple.load_rules(
    'GRAPH ?g { ?y <https://fb0510.test/rel> ?x } :- GRAPH ?g { ?x <https://fb0510.test/rel> ?y } .',
    'fb0510_sym') AS rules_loaded;
SELECT pg_ripple.infer('fb0510_sym') >= 0 AS infer_ran;
SELECT * FROM pg_temp.fb0510_rows('rel') WHERE (s, o) NOT IN (('m', 'n'), ('n', 'o'));

-- ── 3. The incremental pass: a second pass records the marks, new rows come after ────

SELECT pg_ripple.infer('fb0510_const') >= 0 AS infer_ran;
SELECT count(*) = 2 AS marks_recorded FROM _pg_ripple.infer_state WHERE rule_set = 'fb0510_const';
SELECT count(pg_ripple.insert_triple(s, p, o, 'https://fb0510.test/g')) AS loaded
FROM (VALUES
    ('<https://fb0510.test/d>', '<https://fb0510.test/type>', '<https://fb0510.test/Ordered>'),
    ('<https://fb0510.test/e>', '<https://fb0510.test/type>', '<https://fb0510.test/B>'),
    ('<https://fb0510.test/J>', '<https://fb0510.test/rel2>', '<https://fb0510.test/y3>'),
    ('<https://fb0510.test/M>', '<https://fb0510.test/rel2>', '<https://fb0510.test/y4>')
) AS v(s, p, o);
SELECT pg_ripple.infer('fb0510_const') >= 0 AS infer_ran;
SELECT count(*) = 2 AS marks_kept FROM _pg_ripple.infer_state WHERE rule_set = 'fb0510_const';
SELECT * FROM pg_temp.fb0510_rows('type') WHERE o = 'Coll';
SELECT * FROM pg_temp.fb0510_rows('rel2') WHERE s = 'K';

-- The full pass gives the same rows.
SET pg_ripple.infer_incremental = off;
SELECT pg_ripple.infer('fb0510_const') >= 0 AS infer_ran;
RESET pg_ripple.infer_incremental;
SELECT * FROM pg_temp.fb0510_rows('type') WHERE o = 'Coll';
SELECT * FROM pg_temp.fb0510_rows('rel2') WHERE s = 'K';

-- ── Clean up ─────────────────────────────────────────────────────────────────

SELECT bool_and(pg_ripple.drop_rules(r) >= 0) AS rules_dropped
FROM unnest(ARRAY['fb0510_const', 'fb0510_sym']) AS r;
SELECT pg_ripple.drop_graph('https://fb0510.test/g') >= 0 AS graph_dropped;
DELETE FROM _pg_ripple.infer_state WHERE rule_set IN ('fb0510_const', 'fb0510_sym');
