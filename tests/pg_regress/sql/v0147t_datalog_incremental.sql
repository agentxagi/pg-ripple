-- pg_regress test: pg_ripple.infer derives only what the new rows bring, and gives
-- what the full pass gives (v0147t, FB-0517).
--
-- After FB-0507 a plain pass over the 7,903 asserted `depends_on` edges of production
-- still cost 4 s with one edge or none new.  A pass that finds the rows it saw last time
-- as it left them now derives from the rows added since (`_pg_ripple.infer_state` holds
-- a fingerprint of them); a deleted, late committed or rewritten row, or a changed rule
-- set, runs the full pass.
--
-- Two copies of the same graph are fed the same operations: `a` through rule set
-- inc_a with pg_ripple.infer_incremental on, `b` through inc_b with it off (the full pass
-- every time).  After each step the two must hold the same rows.  The rule sets are a
-- closure (`p(x,z) :- p(x,y), p(y,z)`) and a join of it with a second relation
-- (`r(x,z) :- ln(x,y), p(y,z)`), so recursion and a non-recursive rule are both covered.
-- The same expected closure, computed in plain SQL, checks the steps that only insert.

CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;
SET pg_ripple.rule_graph_scope = 'all';
SET statement_timeout = '180s';
SET temp_file_limit = '256MB';

SELECT substr(md5(random()::text), 1, 8) AS salt \gset

SELECT bool_and(pg_ripple.drop_rules(r) >= 0) AS rules_reset
FROM unnest(ARRAY['inc_a', 'inc_b']) AS r;
SELECT bool_and(pg_ripple.drop_graph('https://inc.test/g/' || g) >= 0) AS graphs_reset
FROM unnest(ARRAY['a', 'b']) AS g;
DO $$
BEGIN
    IF to_regclass('_pg_ripple.infer_state') IS NOT NULL THEN
        DELETE FROM _pg_ripple.infer_state WHERE rule_set IN ('inc_a', 'inc_b');
    END IF;
END $$;

-- ── Rules ─────────────────────────────────────────────────────────────────────

SELECT pg_ripple.load_rules(
    replace(
    'GRAPH ?g { ?x <https://inc.test/pa> ?z } :-
       GRAPH ?g { ?x <https://inc.test/pa> ?y },
       GRAPH ?g { ?y <https://inc.test/pa> ?z } .
     GRAPH ?g { ?x <https://inc.test/ra> ?z } :-
       GRAPH ?g { ?x <https://inc.test/lna> ?y },
       GRAPH ?g { ?y <https://inc.test/pa> ?z } .',
    '>', :'salt' || '>'),
    'inc_a') AS inc_a_loaded;
SELECT pg_ripple.load_rules(
    replace(
    'GRAPH ?g { ?x <https://inc.test/pb> ?z } :-
       GRAPH ?g { ?x <https://inc.test/pb> ?y },
       GRAPH ?g { ?y <https://inc.test/pb> ?z } .
     GRAPH ?g { ?x <https://inc.test/rb> ?z } :-
       GRAPH ?g { ?x <https://inc.test/lnb> ?y },
       GRAPH ?g { ?y <https://inc.test/pb> ?z } .',
    '>', :'salt' || '>'),
    'inc_b') AS inc_b_loaded;

-- ── Tools ─────────────────────────────────────────────────────────────────────

-- One operation on both copies.  Nodes are n0..n29, graphs g/a and g/b.
CREATE TEMP TABLE inc_edge (rel text NOT NULL, s text NOT NULL, o text NOT NULL, g text NOT NULL,
                            PRIMARY KEY (rel, s, o, g));
CREATE FUNCTION pg_temp.inc_add(p_rel text, p_s text, p_o text, p_g text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c text;
BEGIN
    FOREACH c IN ARRAY ARRAY['a', 'b'] LOOP
        PERFORM pg_ripple.insert_triple(
            format('<https://inc.test/%s>', p_s),
            format('<https://inc.test/%s%s%s>', p_rel, c, current_setting('inc.salt')),
            format('<https://inc.test/%s>', p_o),
            format('https://inc.test/g/%s', p_g));
    END LOOP;
    INSERT INTO inc_edge VALUES (p_rel, p_s, p_o, p_g) ON CONFLICT DO NOTHING;
END $$;
CREATE FUNCTION pg_temp.inc_del(p_rel text, p_s text, p_o text, p_g text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c text;
BEGIN
    FOREACH c IN ARRAY ARRAY['a', 'b'] LOOP
        PERFORM pg_ripple.delete_triple_from_graph(
            format('<https://inc.test/%s>', p_s),
            format('<https://inc.test/%s%s%s>', p_rel, c, current_setting('inc.salt')),
            format('<https://inc.test/%s>', p_o),
            format('https://inc.test/g/%s', p_g));
    END LOOP;
    DELETE FROM inc_edge e WHERE e.rel = p_rel AND e.s = p_s AND e.o = p_o AND e.g = p_g;
END $$;
SELECT set_config('inc.salt', :'salt', false) IS NOT NULL AS salt_set;

-- Both passes, `a` incremental and `b` in full.
CREATE FUNCTION pg_temp.inc_pass() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    SET LOCAL pg_ripple.infer_incremental = on;
    PERFORM pg_ripple.infer('inc_a');
    SET LOCAL pg_ripple.infer_incremental = off;
    PERFORM pg_ripple.infer('inc_b');
    SET LOCAL pg_ripple.infer_incremental = on;
END $$;

-- The rows of each copy, through SPARQL, with the salt and the copy letter taken off.
CREATE TEMP TABLE inc_got (c text, p text, s text, o text, g text);
CREATE FUNCTION pg_temp.inc_snapshot() RETURNS bigint LANGUAGE sql AS $$
    DELETE FROM inc_got;
    INSERT INTO inc_got
    SELECT right(regexp_replace(substring(t.r->>'p' FROM '^<https://inc[.]test/(.*)>$'), '[0-9a-f]{8}$', ''), 1),
           left(regexp_replace(substring(t.r->>'p' FROM '^<https://inc[.]test/(.*)>$'), '[0-9a-f]{8}$', ''), -1),
           substring(t.r->>'s' FROM '^<https://inc[.]test/(.*)>$'),
           substring(t.r->>'o' FROM '^<https://inc[.]test/(.*)>$'),
           v.g
    FROM (VALUES ('a'), ('b')) AS v(g),
         LATERAL pg_ripple.sparql('SELECT ?s ?p ?o WHERE { GRAPH <https://inc.test/g/' || v.g || '> { ?s ?p ?o } }') AS t(r);
    SELECT count(DISTINCT (c, p, s, o, g)) FROM inc_got;
$$;
-- Rows one copy has and the other lacks, for the derived relations and for the asserted ones.
CREATE FUNCTION pg_temp.inc_differ() RETURNS bigint LANGUAGE sql AS $$
    SELECT (SELECT count(*) FROM (SELECT p, s, o, g FROM inc_got WHERE c = 'a'
                                  EXCEPT SELECT p, s, o, g FROM inc_got WHERE c = 'b') x)
         + (SELECT count(*) FROM (SELECT p, s, o, g FROM inc_got WHERE c = 'b'
                                  EXCEPT SELECT p, s, o, g FROM inc_got WHERE c = 'a') x);
$$;

-- Expected closure of `p` and join `r`, from the asserted edges alone (path doubling).
CREATE TEMP TABLE inc_closure (p text, s text, o text, g text, PRIMARY KEY (p, s, o, g));
CREATE FUNCTION pg_temp.inc_expected() RETURNS void LANGUAGE plpgsql AS $$
DECLARE added bigint;
BEGIN
    DELETE FROM inc_closure;
    INSERT INTO inc_closure SELECT 'p', s, o, g FROM inc_edge WHERE rel = 'p';
    LOOP
        INSERT INTO inc_closure
        SELECT DISTINCT 'p', a.s, b.o, a.g FROM inc_closure a JOIN inc_closure b
          ON b.p = 'p' AND b.g = a.g AND b.s = a.o WHERE a.p = 'p'
        ON CONFLICT DO NOTHING;
        GET DIAGNOSTICS added = ROW_COUNT;
        EXIT WHEN added = 0;
    END LOOP;
    INSERT INTO inc_closure
    SELECT DISTINCT 'r', l.s, c.o, l.g FROM inc_edge l JOIN inc_closure c
      ON c.p = 'p' AND c.g = l.g AND c.s = l.o WHERE l.rel = 'ln';
END $$;
-- Rows of `a` in the derived relations against the expected ones (missing, unexpected).
CREATE FUNCTION pg_temp.inc_vs_expected() RETURNS TABLE (missing bigint, unexpected bigint) LANGUAGE sql AS $$
    SELECT (SELECT count(*) FROM (SELECT p, s, o, g FROM inc_closure
                                  EXCEPT SELECT p, s, o, g FROM inc_got WHERE c = 'a' AND p IN ('p', 'r')) x),
           (SELECT count(*) FROM (SELECT p, s, o, g FROM inc_got WHERE c = 'a' AND p IN ('p', 'r')
                                  EXCEPT SELECT p, s, o, g FROM inc_closure) x);
$$;

-- ── 1. A graph with cycles in two graphs; the second pass records what the rule set saw ──

SELECT count(pg_temp.inc_add('p', 'n' || i, 'n' || ((i + d) % 20), 'a')) AS added
FROM generate_series(0, 19) AS i, (VALUES (1), (3)) AS v(d);
SELECT count(pg_temp.inc_add('p', 'n' || i, 'n' || (i + 1), 'b')) AS added FROM generate_series(0, 12) AS i;
SELECT count(pg_temp.inc_add('ln', 'n' || (20 + i), 'n' || (i * 3), 'a')) AS added FROM generate_series(0, 5) AS i;
SELECT count(pg_temp.inc_add('ln', 'n21', 'n4', 'b')) AS added;

SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_snapshot() > 0 AS read_back;
SELECT pg_temp.inc_differ() AS differ_after_first_pass;
SELECT pg_temp.inc_expected();
SELECT * FROM pg_temp.inc_vs_expected();
-- The first pass derived rows, so no fixpoint was recorded yet.
SELECT count(*) AS marks_after_first_pass FROM _pg_ripple.infer_state WHERE rule_set = 'inc_a';
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_differ() AS differ_after_second_pass;
-- The second one found nothing to derive: the rule set is at its fixpoint, marks recorded
-- for the three predicates its rules mention.
SELECT count(*) AS marks_after_second_pass FROM _pg_ripple.infer_state WHERE rule_set = 'inc_a';
SELECT count(*) AS marks_of_the_full_copy FROM _pg_ripple.infer_state WHERE rule_set = 'inc_b';

-- ── 2. New rows: a leaf edge, a chain of two new edges, an edge that closes a cycle ──

SELECT w AS w_before FROM _pg_ripple.infer_state WHERE rule_set = 'inc_a' ORDER BY pred LIMIT 1 \gset
SELECT count(pg_temp.inc_add('p', 'n3', 'n40', 'a')) AS added;
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_snapshot() > 0 AS read_back;
SELECT pg_temp.inc_differ() AS differ_leaf_edge;
SELECT pg_temp.inc_expected();
SELECT * FROM pg_temp.inc_vs_expected();
-- The rows stayed marked (an incremental pass) and the mark moved past the new row.
SELECT count(*) AS marks_after_leaf FROM _pg_ripple.infer_state WHERE rule_set = 'inc_a';
SELECT bool_or(w > :w_before) AS mark_moved FROM _pg_ripple.infer_state WHERE rule_set = 'inc_a';

SELECT count(pg_temp.inc_add('p', 'n40', 'n41', 'a')) AS added;
SELECT count(pg_temp.inc_add('p', 'n41', 'n42', 'a')) AS added;
SELECT count(pg_temp.inc_add('p', 'n25', 'n3', 'a')) AS added;
SELECT count(pg_temp.inc_add('ln', 'n41', 'n6', 'a')) AS added;
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_snapshot() > 0 AS read_back;
SELECT pg_temp.inc_differ() AS differ_chain;
SELECT pg_temp.inc_expected();
SELECT * FROM pg_temp.inc_vs_expected();
SELECT count(*) AS marks_after_chain FROM _pg_ripple.infer_state WHERE rule_set = 'inc_a';

SELECT count(pg_temp.inc_add('p', 'n42', 'n40', 'a')) AS added;
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_snapshot() > 0 AS read_back;
SELECT pg_temp.inc_differ() AS differ_new_cycle;
SELECT pg_temp.inc_expected();
SELECT * FROM pg_temp.inc_vs_expected();

-- A pass with nothing new changes nothing.
SELECT pg_temp.inc_snapshot() AS rows_before \gset
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_snapshot() - :rows_before AS rows_added_by_empty_pass;
SELECT pg_temp.inc_differ() AS differ_after_empty_pass;

-- ── 3. An asserted row deleted: the full pass, and the same rows as the full copy ────

SELECT pg_temp.inc_del('p', 'n0', 'n1', 'a');
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_snapshot() > 0 AS read_back;
SELECT pg_temp.inc_differ() AS differ_after_delete;
SELECT count(pg_temp.inc_add('p', 'n0', 'n1', 'a')) AS added;          -- put it back
SELECT count(pg_temp.inc_add('p', 'n2', 'n45', 'a')) AS added;
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_snapshot() > 0 AS read_back;
SELECT pg_temp.inc_differ() AS differ_after_reinsert;

-- ── 4. A rule added to the set: the full pass, and the same rows as the full copy ────

SELECT pg_ripple.add_rule('inc_a',
    replace('GRAPH ?g { ?x <https://inc.test/sa> ?y } :- GRAPH ?g { ?x <https://inc.test/pa> ?y } .',
            '/pa>', '/pa' || :'salt' || '>') ) > 0 AS rule_added_to_a;
SELECT pg_ripple.add_rule('inc_b',
    replace('GRAPH ?g { ?x <https://inc.test/sb> ?y } :- GRAPH ?g { ?x <https://inc.test/pb> ?y } .',
            '/pb>', '/pb' || :'salt' || '>') ) > 0 AS rule_added_to_b;
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_snapshot() > 0 AS read_back;
SELECT pg_temp.inc_differ() AS differ_after_rule;
SELECT count(*) AS marks_after_rule FROM _pg_ripple.infer_state WHERE rule_set = 'inc_a';

-- ── 5. A random run: inserts and deletes in batches, a pass after each batch ─────────
-- Deterministic (setseed).  Every 5th step deletes an asserted edge; the others insert.
-- The pass after a step that inserted stays incremental (the marks are there at the end of it).

CREATE TEMP TABLE inc_log (step int, differ bigint, marked boolean);
DO $$
DECLARE
    step int; k int; r record; d bigint;
BEGIN
    PERFORM setseed(0.42);
    FOR step IN 1..30 LOOP
        IF step % 5 = 0 THEN
            SELECT rel, s, o, g INTO r FROM inc_edge WHERE rel = 'p' ORDER BY md5(s || o || g || step) LIMIT 1;
            IF r.rel IS NOT NULL THEN
                PERFORM pg_temp.inc_del(r.rel, r.s, r.o, r.g);
            END IF;
        ELSE
            FOR k IN 1..(1 + (random() * 3)::int) LOOP
                PERFORM pg_temp.inc_add(
                    CASE WHEN random() < 0.8 THEN 'p' ELSE 'ln' END,
                    'n' || (random() * 29)::int, 'n' || (random() * 29)::int,
                    CASE WHEN random() < 0.7 THEN 'a' ELSE 'b' END);
            END LOOP;
        END IF;
        PERFORM pg_temp.inc_pass();
        PERFORM pg_temp.inc_snapshot();
        d := pg_temp.inc_differ();
        INSERT INTO inc_log VALUES (step, d,
            EXISTS (SELECT 1 FROM _pg_ripple.infer_state WHERE rule_set = 'inc_a'));
    END LOOP;
    -- one more pass each: a rule set that needs several full passes to converge settles
    PERFORM pg_temp.inc_pass();
    PERFORM pg_temp.inc_pass();
END $$;
SELECT count(*) AS steps, count(*) FILTER (WHERE differ <> 0) AS steps_that_differ,
       count(*) FILTER (WHERE marked) > 10 AS mostly_incremental FROM inc_log;
SELECT pg_temp.inc_snapshot() > 0 AS read_back;
SELECT pg_temp.inc_differ() AS differ_at_the_end;

-- ── 6. A second rule derives the closure predicate: the generic variants, same rows ──
-- `p(x,z) :- p(x,y), p(y,z)` takes the closure step only when no other rule derives `p`.

SELECT pg_ripple.add_rule('inc_a',
    replace('GRAPH ?g { ?x <https://inc.test/pa> ?y } :- GRAPH ?g { ?x <https://inc.test/ma> ?y } .',
            '>', :'salt' || '>') ) > 0 AS mapping_rule_added_to_a;
SELECT pg_ripple.add_rule('inc_b',
    replace('GRAPH ?g { ?x <https://inc.test/pb> ?y } :- GRAPH ?g { ?x <https://inc.test/mb> ?y } .',
            '>', :'salt' || '>') ) > 0 AS mapping_rule_added_to_b;
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_pass();
SELECT count(pg_temp.inc_add('m', 'n4', 'n25', 'a')) AS added;
SELECT count(pg_temp.inc_add('m', 'n26', 'n3', 'a')) AS added;
SELECT count(pg_temp.inc_add('p', 'n25', 'n26', 'a')) AS added;
SELECT pg_temp.inc_pass();
SELECT pg_temp.inc_snapshot() > 0 AS read_back;
SELECT pg_temp.inc_differ() AS differ_generic_variants;
SELECT count(*) > 0 AS marks_after_generic FROM _pg_ripple.infer_state WHERE rule_set = 'inc_a';

-- ── Clean up ──────────────────────────────────────────────────────────────────

SELECT bool_and(pg_ripple.drop_rules(r) >= 0) AS rules_dropped
FROM unnest(ARRAY['inc_a', 'inc_b']) AS r;
SELECT bool_and(pg_ripple.drop_graph('https://inc.test/g/' || g) >= 0) AS graphs_dropped
FROM unnest(ARRAY['a', 'b']) AS g;
DELETE FROM _pg_ripple.infer_state WHERE rule_set IN ('inc_a', 'inc_b');
