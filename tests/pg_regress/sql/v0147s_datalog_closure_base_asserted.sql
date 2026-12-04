-- pg_regress test: a recursive rule whose body atoms are all its head closes the
-- asserted rows plus the derived rows that closure lacks, not the whole stored
-- closure with itself (v0147s, FB-0507).
--
-- compile_recursive_rule read the head's own table as the base of the closure.
-- That table holds what earlier passes derived, so every pass joined the whole
-- closure with itself: on a production depends_on graph of 7,903 asserted edges
-- (947,174 derived rows) a pass took 27 s, and a pass with nothing new took as long
-- as the first.  The base is now the asserted rows (source = 0) and the stray rows:
-- stored derived rows the closure of the asserted ones does not produce.
--
-- The closure must not change.  What this test pins:
--   1. one rule set closes an asserted graph with cycles, and a second pass adds nothing;
--   2. a rule of the same set that derives the head from another predicate
--      (stray rows after its pass) is closed together with the asserted rows;
--   3. rows another rule set derived are closed too, and so is an asserted edge
--      that bridges them;
--   4. an edge asserted after the closure, in each of the three shapes, completes it;
--   5. the semi-naive path (infer_with_stats) reaches the same sets;
--   6. a graph variable in the rule keeps the graphs apart.
-- The expected sets come from a plain edge table (path doubling), independently of the
-- extension.  The predicate IRIs carry a per-run suffix so a second run in the same
-- database starts from the same state.

CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;
SET pg_ripple.rule_graph_scope = 'all';
SET statement_timeout = '30s';
SET temp_file_limit = '256MB';

SELECT substr(md5(random()::text), 1, 8) AS salt \gset

SELECT bool_and(pg_ripple.drop_rules(r) >= 0) AS rules_reset
FROM unnest(ARRAY['cb_one', 'cb_chain', 'cb_feed', 'cb_close', 'cb_semi']) AS r;
SELECT bool_and(pg_ripple.drop_graph('https://cb.test/g/' || g) >= 0) AS graphs_reset
FROM unnest(ARRAY['a', 'b']) AS g;

-- ── Asserted edges ────────────────────────────────────────────────────────────
-- Relations: one (closed alone), ch (closed after link feeds it), fd (fed by another
-- rule set, closed by a third), sm (closed by the semi-naive path).  Graphs a and b
-- share node names, so a closure that leaks across graphs shows.

CREATE TEMP TABLE cb_edge (p text NOT NULL, s text NOT NULL, o text NOT NULL, g text NOT NULL);
INSERT INTO cb_edge
-- one: a ring of 12 with chords (strongly connected) plus a tail, in graph a; a different shape in b
SELECT 'one', 'n' || i, 'n' || ((i + d) % 12), 'a' FROM generate_series(0, 11) AS i, (VALUES (1), (5)) AS v(d)
UNION ALL SELECT 'one', 'n11', 'n20', 'a'
UNION ALL SELECT 'one', 'n20', 'n21', 'a'
UNION ALL SELECT 'one', 'n' || i, 'n' || (i + 1), 'b' FROM generate_series(0, 8) AS i
UNION ALL SELECT 'one', 'n9', 'n3', 'b'
-- ch: asserted edges, and the link edges the chain rule copies into ch
UNION ALL SELECT 'ch', 'c0', 'c1', 'a'
UNION ALL SELECT 'ch', 'c1', 'c2', 'a'
UNION ALL SELECT 'link', 'c2', 'c3', 'a'
UNION ALL SELECT 'link', 'c3', 'c4', 'a'
UNION ALL SELECT 'link', 'c4', 'c1', 'a'
UNION ALL SELECT 'link', 'c0', 'c9', 'b'
UNION ALL SELECT 'link', 'c9', 'c8', 'b'
-- fd: edges of graph a that feed a different relation than the one asserted
UNION ALL SELECT 'fd', 'f0', 'f1', 'a'
UNION ALL SELECT 'feed', 'f1', 'f2', 'a'
UNION ALL SELECT 'feed', 'f2', 'f3', 'a'
UNION ALL SELECT 'feed', 'f5', 'f6', 'a'
-- sm
UNION ALL SELECT 'sm', 'm' || i, 'm' || ((i + 1) % 10), 'a' FROM generate_series(0, 9) AS i
UNION ALL SELECT 'sm', 'm3', 'm30', 'a'
UNION ALL SELECT 'sm', 'm0', 'm40', 'b';

SELECT p, g, count(*) AS edges FROM cb_edge GROUP BY p, g ORDER BY p, g;

SELECT pg_ripple.load_nquads(string_agg(
         format('<https://cb.test/%s> <https://cb.test/%s> <https://cb.test/%s> <https://cb.test/g/%s> .',
                s, p || :'salt', o, g),
         E'\n')) = count(*) AS edges_loaded
FROM cb_edge;

-- ── Expected closures, computed without the extension ────────────────────────
-- A rule over relation X derives into Y from edges of X (X = Y for a plain closure);
-- closure(p, g) is the transitive closure inside each graph of every edge that
-- reaches p: its own edges plus the edges of the relations that feed it.

CREATE TEMP TABLE cb_closure (p text, s text, o text, g text, PRIMARY KEY (p, s, o, g));
CREATE FUNCTION pg_temp.cb_close(target text, VARIADIC feeders text[]) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    added bigint;
BEGIN
    DELETE FROM cb_closure WHERE p = target;
    INSERT INTO cb_closure SELECT DISTINCT target, s, o, g FROM cb_edge WHERE p = ANY (feeders);
    LOOP
        INSERT INTO cb_closure
        SELECT DISTINCT target, a.s, b.o, a.g
        FROM cb_closure a JOIN cb_closure b ON b.p = target AND b.g = a.g AND b.s = a.o
        WHERE a.p = target
        ON CONFLICT DO NOTHING;
        GET DIAGNOSTICS added = ROW_COUNT;
        EXIT WHEN added = 0;
    END LOOP;
END $$;

-- The rows a graph holds, read through SPARQL, with the salt taken off.
CREATE TEMP TABLE cb_got (p text, s text, o text, g text);
CREATE FUNCTION pg_temp.cb_snapshot() RETURNS bigint LANGUAGE sql AS $$
    DELETE FROM cb_got;
    INSERT INTO cb_got
    SELECT regexp_replace(substring(t.r->>'p' FROM '^<https://cb[.]test/(.*)>$'), '[0-9a-f]{8}$', ''),
           substring(t.r->>'s' FROM '^<https://cb[.]test/(.*)>$'),
           substring(t.r->>'o' FROM '^<https://cb[.]test/(.*)>$'),
           v.g
    FROM (VALUES ('a'), ('b')) AS v(g),
         LATERAL pg_ripple.sparql('SELECT ?s ?p ?o WHERE { GRAPH <https://cb.test/g/' || v.g || '> { ?s ?p ?o } }') AS t(r);
    SELECT count(DISTINCT (p, s, o, g)) FROM cb_got;
$$;
-- missing / unexpected, for the closures of `rels` only
CREATE FUNCTION pg_temp.cb_check(VARIADIC rels text[]) RETURNS TABLE (rel text, missing bigint, unexpected bigint) LANGUAGE sql AS $$
    SELECT r,
           (SELECT count(*) FROM (SELECT s, o, g FROM cb_closure WHERE p = r
                                  EXCEPT SELECT s, o, g FROM cb_got WHERE p = r) x),
           (SELECT count(*) FROM (SELECT s, o, g FROM cb_got WHERE p = r
                                  EXCEPT SELECT s, o, g FROM cb_closure WHERE p = r) x)
    FROM unnest(rels) AS r ORDER BY r;
$$;

-- ── 1. One rule set closes an asserted graph with cycles ─────────────────────

SELECT pg_ripple.load_rules(
    replace('GRAPH ?g { ?x <https://cb.test/one> ?z } :-
               GRAPH ?g { ?x <https://cb.test/one> ?y },
               GRAPH ?g { ?y <https://cb.test/one> ?z } .',
            '/one>', '/one' || :'salt' || '>'),
    'cb_one') AS one_loaded;

-- The compiled rule reads the asserted rows, not the whole table, as its base.
SELECT count(*) AS rules,
       count(*) FILTER (WHERE r->>'sql' LIKE 'WITH RECURSIVE dl_all%') AS closes_asserted_rows,
       count(*) FILTER (WHERE r->>'sql' ~ 'CYCLE|is_cycle|cycle_path') AS with_cycle_clause
FROM jsonb_array_elements(pg_ripple.explain_datalog('cb_one')->'sql_per_rule') AS r;

SELECT pg_temp.cb_close('one', 'one');
SELECT pg_ripple.infer('cb_one') >= 0 AS first_pass;
SELECT pg_temp.cb_snapshot() > 0 AS read_back;
SELECT * FROM pg_temp.cb_check('one');
SELECT g, count(*) AS one_closure FROM cb_closure WHERE p = 'one' GROUP BY g ORDER BY g;

-- A second pass adds nothing.
SELECT pg_temp.cb_snapshot() AS before_second_pass \gset
SELECT pg_ripple.infer('cb_one') >= 0 AS second_pass;
SELECT pg_temp.cb_snapshot() - :before_second_pass AS rows_added_by_second_pass;
SELECT * FROM pg_temp.cb_check('one');

-- ── 2. A rule of the same set derives the head from another predicate ────────
-- After its pass the derived ch rows are stray (the closure of the asserted ch
-- rows lacks them); the closure rule has to chain through them and through the
-- asserted ones.  The rules run in stratum order: the deriving rule first.

SELECT pg_ripple.load_rules(
    replace(replace(
    'GRAPH ?g { ?x <https://cb.test/ch> ?y } :-
       GRAPH ?g { ?x <https://cb.test/link> ?y } .
     GRAPH ?g { ?x <https://cb.test/ch> ?z } :-
       GRAPH ?g { ?x <https://cb.test/ch> ?y },
       GRAPH ?g { ?y <https://cb.test/ch> ?z } .',
    '/ch>', '/ch' || :'salt' || '>'), '/link>', '/link' || :'salt' || '>'),
    'cb_chain') AS chain_loaded;

SELECT pg_temp.cb_close('ch', 'ch', 'link');
SELECT pg_ripple.infer('cb_chain') >= 0 AS chain_first_pass;
SELECT pg_ripple.infer('cb_chain') >= 0 AS chain_second_pass;
SELECT pg_temp.cb_snapshot() > 0 AS read_back;
SELECT * FROM pg_temp.cb_check('ch');
SELECT g, count(*) AS ch_closure FROM cb_closure WHERE p = 'ch' GROUP BY g ORDER BY g;

-- ── 3. Rows another rule set derived, and an asserted bridge ─────────────────

SELECT pg_ripple.load_rules(
    replace(replace(
    'GRAPH ?g { ?x <https://cb.test/fd> ?y } :-
       GRAPH ?g { ?x <https://cb.test/feed> ?y } .',
    '/fd>', '/fd' || :'salt' || '>'), '/feed>', '/feed' || :'salt' || '>'),
    'cb_feed') AS feed_loaded;
SELECT pg_ripple.load_rules(
    replace('GRAPH ?g { ?x <https://cb.test/fd> ?z } :-
               GRAPH ?g { ?x <https://cb.test/fd> ?y },
               GRAPH ?g { ?y <https://cb.test/fd> ?z } .',
            '/fd>', '/fd' || :'salt' || '>'),
    'cb_close') AS close_loaded;

SELECT pg_temp.cb_close('fd', 'fd', 'feed');
SELECT pg_ripple.infer('cb_feed') >= 0 AS feed_pass;
SELECT pg_ripple.infer('cb_close') >= 0 AS close_pass;
SELECT pg_ripple.infer('cb_close') >= 0 AS close_second_pass;
SELECT pg_temp.cb_snapshot() > 0 AS read_back;
SELECT * FROM pg_temp.cb_check('fd');
SELECT g, count(*) AS fd_closure FROM cb_closure WHERE p = 'fd' GROUP BY g ORDER BY g;

-- ── 4. An edge asserted after the closure completes it, in each shape ────────

INSERT INTO cb_edge VALUES ('one', 'n21', 'n0', 'b'), ('one', 'n21', 'n22', 'a'),
                           ('ch', 'c4', 'c7', 'a'),
                           ('fd', 'f3', 'f5', 'a');
SELECT pg_ripple.load_nquads(string_agg(
         format('<https://cb.test/%s> <https://cb.test/%s> <https://cb.test/%s> <https://cb.test/g/%s> .',
                s, p || :'salt', o, g),
         E'\n')) = 4 AS late_edges_loaded
FROM cb_edge
WHERE (p, s, o, g) IN (('one', 'n21', 'n0', 'b'), ('one', 'n21', 'n22', 'a'), ('ch', 'c4', 'c7', 'a'), ('fd', 'f3', 'f5', 'a'));

SELECT pg_temp.cb_close('one', 'one');
SELECT pg_temp.cb_close('ch', 'ch', 'link');
SELECT pg_temp.cb_close('fd', 'fd', 'feed');
SELECT pg_ripple.infer('cb_one') >= 0 AS one_again;
SELECT pg_ripple.infer('cb_chain') >= 0 AS chain_again;
SELECT pg_ripple.infer('cb_close') >= 0 AS close_again;
SELECT pg_temp.cb_snapshot() > 0 AS read_back;
SELECT * FROM pg_temp.cb_check('one', 'ch', 'fd');
SELECT p, count(*) AS closure FROM cb_closure WHERE p IN ('one', 'ch', 'fd') GROUP BY p ORDER BY p;

-- ── 5. The semi-naive path reaches the same sets ─────────────────────────────

SELECT pg_ripple.load_rules(
    replace('GRAPH ?g { ?x <https://cb.test/sm> ?z } :-
               GRAPH ?g { ?x <https://cb.test/sm> ?y },
               GRAPH ?g { ?y <https://cb.test/sm> ?z } .',
            '/sm>', '/sm' || :'salt' || '>'),
    'cb_semi') AS semi_loaded;
SELECT pg_temp.cb_close('sm', 'sm');
SELECT (pg_ripple.infer_with_stats('cb_semi')->>'derived')::bigint > 0 AS semi_first_pass;
SELECT pg_ripple.infer_with_stats('cb_semi')->>'derived' AS semi_second_pass_derived;
SELECT pg_temp.cb_snapshot() > 0 AS read_back;
SELECT * FROM pg_temp.cb_check('sm');
SELECT g, count(*) AS sm_closure FROM cb_closure WHERE p = 'sm' GROUP BY g ORDER BY g;

-- ── Clean up what the test planted ───────────────────────────────────────────

SELECT bool_and(pg_ripple.drop_rules(r) >= 0) AS rules_dropped
FROM unnest(ARRAY['cb_one', 'cb_chain', 'cb_feed', 'cb_close', 'cb_semi']) AS r;
SELECT bool_and(pg_ripple.drop_graph('https://cb.test/g/' || g) >= 0) AS graphs_dropped
FROM unnest(ARRAY['a', 'b']) AS g;
