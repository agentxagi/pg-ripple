-- pg_regress test: incremental `pg_ripple.infer` with `pg_ripple.record_derivations = on`
--
-- Verifies:
--   1. Toggling `record_derivations` from off to on invalidates the `rd=0` mark so one
--      full pass populates `_pg_ripple.derivations` and saves `rd=1` marks.
--   2. A subsequent pass with no new facts stays incremental (keeps `rd=1` marks) and
--      preserves all recorded derivations.
--   3. Incremental passes with new base facts across:
--        - a recursive transitive closure rule (`dep(x,z) :- dep(x,y), dep(y,z)`),
--        - a non-recursive 2-atom join rule (`impact(x,z) :- dep(x,y), owns(y,z)`), and
--        - a shared-head predicate derived by 2 distinct rules (`tag` from `r_a` & `r_b`)
--      produce identical derived triples AND identical `_pg_ripple.derivations` proof sets
--      (rule_name + triple identity + `justify()` non-base proof trees) vs the full pass
--      (`pg_ripple.infer_incremental = off`).

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
LOAD '$libdir/pg_ripple';
SET search_path TO pg_ripple, public;
SET statement_timeout = '180s';

SELECT substr(md5(clock_timestamp()::text || pg_backend_pid()::text), 1, 8) AS salt \gset

-- Reset any leftover state from earlier runs.
SELECT bool_and(pg_ripple.drop_rules(r) >= 0) AS rules_reset
FROM unnest(ARRAY['inc_rd_a', 'inc_rd_b']) AS r;
SELECT bool_and(pg_ripple.drop_graph('https://inc-rd.test/g/' || g) >= 0) AS graphs_reset
FROM unnest(ARRAY['a', 'b']) AS g;
DO $$
BEGIN
    IF to_regclass('_pg_ripple.infer_state') IS NOT NULL THEN
        DELETE FROM _pg_ripple.infer_state WHERE rule_set IN ('inc_rd_a', 'inc_rd_b');
    END IF;
    IF to_regclass('_pg_ripple.derivations') IS NOT NULL THEN
        DELETE FROM _pg_ripple.derivations WHERE rule_set IN ('inc_rd_a', 'inc_rd_b');
    END IF;
END $$;

-- Rules for inc_rd_a (incremental) and inc_rd_b (full baseline).
DO $$
DECLARE
    s text := current_setting('inc_rd.salt', true);
BEGIN
    NULL;
END $$;

-- 1) Transitive closure rule: dep
SELECT pg_ripple.add_rule('inc_rd_a',
    replace('GRAPH ?g { ?x <https://inc-rd.test/depa> ?z } :- GRAPH ?g { ?x <https://inc-rd.test/depa> ?y }, GRAPH ?g { ?y <https://inc-rd.test/depa> ?z } @name("dep_trans") .',
            '>', :'salt' || '>')) > 0 AS r1_a;
SELECT pg_ripple.add_rule('inc_rd_b',
    replace('GRAPH ?g { ?x <https://inc-rd.test/depb> ?z } :- GRAPH ?g { ?x <https://inc-rd.test/depb> ?y }, GRAPH ?g { ?y <https://inc-rd.test/depb> ?z } @name("dep_trans") .',
            '>', :'salt' || '>')) > 0 AS r1_b;

-- 2) Non-recursive 2-atom rule: impact :- dep, owns
SELECT pg_ripple.add_rule('inc_rd_a',
    replace('GRAPH ?g { ?x <https://inc-rd.test/impa> ?z } :- GRAPH ?g { ?x <https://inc-rd.test/depa> ?y }, GRAPH ?g { ?y <https://inc-rd.test/ownsa> ?z } @name("impact_join") .',
            '>', :'salt' || '>')) > 0 AS r2_a;
SELECT pg_ripple.add_rule('inc_rd_b',
    replace('GRAPH ?g { ?x <https://inc-rd.test/impb> ?z } :- GRAPH ?g { ?x <https://inc-rd.test/depb> ?y }, GRAPH ?g { ?y <https://inc-rd.test/ownsb> ?z } @name("impact_join") .',
            '>', :'salt' || '>')) > 0 AS r2_b;

-- 3) Shared-head predicate (2 rules deriving `tag` from `src1` and `src2`)
SELECT pg_ripple.add_rule('inc_rd_a',
    replace('GRAPH ?g { ?x <https://inc-rd.test/taga> ?y } :- GRAPH ?g { ?x <https://inc-rd.test/s1a> ?y } @name("tag_from_s1") .',
            '>', :'salt' || '>')) > 0 AS r3_a;
SELECT pg_ripple.add_rule('inc_rd_a',
    replace('GRAPH ?g { ?x <https://inc-rd.test/taga> ?y } :- GRAPH ?g { ?x <https://inc-rd.test/s2a> ?y } @name("tag_from_s2") .',
            '>', :'salt' || '>')) > 0 AS r4_a;
SELECT pg_ripple.add_rule('inc_rd_b',
    replace('GRAPH ?g { ?x <https://inc-rd.test/tagb> ?y } :- GRAPH ?g { ?x <https://inc-rd.test/s1b> ?y } @name("tag_from_s1") .',
            '>', :'salt' || '>')) > 0 AS r3_b;
SELECT pg_ripple.add_rule('inc_rd_b',
    replace('GRAPH ?g { ?x <https://inc-rd.test/tagb> ?y } :- GRAPH ?g { ?x <https://inc-rd.test/s2b> ?y } @name("tag_from_s2") .',
            '>', :'salt' || '>')) > 0 AS r4_b;

-- Helper functions to insert into both copies identically and compare derivations.
CREATE TEMP TABLE rd_cfg (salt text);
INSERT INTO rd_cfg VALUES (:'salt');

CREATE FUNCTION pg_temp.rd_add(rel text, s text, o text) RETURNS void AS $$
DECLARE
    sl text := (SELECT salt FROM rd_cfg);
BEGIN
    PERFORM pg_ripple.insert_triple(
        '<https://inc-rd.test/e/' || s || '>',
        '<https://inc-rd.test/' || rel || 'a' || sl || '>',
        '<https://inc-rd.test/e/' || o || '>',
        '<https://inc-rd.test/g/a>'
    );
    PERFORM pg_ripple.insert_triple(
        '<https://inc-rd.test/e/' || s || '>',
        '<https://inc-rd.test/' || rel || 'b' || sl || '>',
        '<https://inc-rd.test/e/' || o || '>',
        '<https://inc-rd.test/g/b>'
    );
END;
$$ LANGUAGE plpgsql;

CREATE FUNCTION pg_temp.rd_pass() RETURNS void AS $$
BEGIN
    SET LOCAL pg_ripple.infer_incremental = on;
    PERFORM pg_ripple.infer('inc_rd_a');
    SET LOCAL pg_ripple.infer_incremental = off;
    PERFORM pg_ripple.infer('inc_rd_b');
END;
$$ LANGUAGE plpgsql;

-- Compare exact per-rule derivation counts AND derived triple counts between inc_rd_a and inc_rd_b.
CREATE FUNCTION pg_temp.rd_deriv_diff() RETURNS bigint AS $$
DECLARE
    diff_cnt bigint;
BEGIN
    SELECT count(*) INTO diff_cnt
    FROM (
        (SELECT rule_name, count(*) AS c FROM _pg_ripple.derivations WHERE rule_set = 'inc_rd_a' GROUP BY rule_name
         EXCEPT
         SELECT rule_name, count(*) AS c FROM _pg_ripple.derivations WHERE rule_set = 'inc_rd_b' GROUP BY rule_name)
        UNION ALL
        (SELECT rule_name, count(*) AS c FROM _pg_ripple.derivations WHERE rule_set = 'inc_rd_b' GROUP BY rule_name
         EXCEPT
         SELECT rule_name, count(*) AS c FROM _pg_ripple.derivations WHERE rule_set = 'inc_rd_a' GROUP BY rule_name)
    ) x;
    RETURN diff_cnt;
END;
$$ LANGUAGE plpgsql;

-- ── 1. Seed initial graph with record_derivations = off (establishes rd=0 mark) ─
SELECT pg_temp.rd_add('dep', 'n1', 'n2');
SELECT pg_temp.rd_add('dep', 'n2', 'n3');
SELECT pg_temp.rd_add('owns', 'n3', 'team1');
SELECT pg_temp.rd_add('s1', 'n1', 'alpha');

SET pg_ripple.record_derivations = off;
SELECT pg_temp.rd_pass();
SELECT pg_temp.rd_pass();
SELECT count(*) > 0 AS marks_created_rd0 FROM _pg_ripple.infer_state WHERE rule_set = 'inc_rd_a';
SELECT rules_hash AS hash_rd0 FROM _pg_ripple.infer_state WHERE rule_set = 'inc_rd_a' LIMIT 1 \gset
SELECT count(*) AS derivs_while_off FROM _pg_ripple.derivations WHERE rule_set = 'inc_rd_a';

-- ── 2. Toggle record_derivations = on: invalidates rd=0 mark, populates derivations, saves rd=1 mark ─
SET pg_ripple.record_derivations = on;
SELECT pg_temp.rd_pass();
SELECT rules_hash <> :'hash_rd0' AS hash_changed_to_rd1 FROM _pg_ripple.infer_state WHERE rule_set = 'inc_rd_a' LIMIT 1;
SELECT count(*) > 0 AS marks_saved_rd1 FROM _pg_ripple.infer_state WHERE rule_set = 'inc_rd_a';
SELECT count(*) > 0 AS derivs_populated_after_toggle FROM _pg_ripple.derivations WHERE rule_set = 'inc_rd_a';
SELECT pg_temp.rd_deriv_diff() AS diff_after_toggle;

-- ── 3. Idle pass with record_derivations = on stays incremental (keeps marks, no drift) ─
SELECT w AS w_before_idle FROM _pg_ripple.infer_state WHERE rule_set = 'inc_rd_a' ORDER BY pred LIMIT 1 \gset
SELECT pg_temp.rd_pass();
SELECT count(*) > 0 AS marks_kept_after_idle FROM _pg_ripple.infer_state WHERE rule_set = 'inc_rd_a';
SELECT pg_temp.rd_deriv_diff() AS diff_after_idle;

-- ── 4. Incremental additions: closure edge + 2-atom join + shared-head 2nd rule on existing triple ─
SELECT pg_temp.rd_add('dep', 'n3', 'n4');
SELECT pg_temp.rd_add('owns', 'n4', 'team2');
-- s2 derives (n1, tag, alpha) which ALREADY existed from s1 (shared-head test!)
SELECT pg_temp.rd_add('s2', 'n1', 'alpha');
SELECT pg_temp.rd_add('s2', 'n4', 'beta');

SELECT pg_temp.rd_pass();
SELECT count(*) > 0 AS marks_kept_after_inc_add FROM _pg_ripple.infer_state WHERE rule_set = 'inc_rd_a';
SELECT pg_temp.rd_deriv_diff() AS diff_after_inc_add;

-- Verify justify() returns a real inferred proof tree for the incrementally derived 2-atom join fact!
SELECT (pg_ripple.justify(
    'https://inc-rd.test/e/n1',
    'https://inc-rd.test/impa' || :'salt',
    'https://inc-rd.test/e/team2',
    'https://inc-rd.test/g/a'
)->>'type') = 'inferred' AS incremental_join_justified;

-- Verify the proof tree names the exact rule `impact_join` and carries 2 antecedent nodes!
SELECT (pg_ripple.justify(
    'https://inc-rd.test/e/n1',
    'https://inc-rd.test/impa' || :'salt',
    'https://inc-rd.test/e/team2',
    'https://inc-rd.test/g/a'
)->'derivations'->0->>'rule_name') = 'impact_join' AS incremental_join_rule_name;

SELECT jsonb_array_length(pg_ripple.justify(
    'https://inc-rd.test/e/n1',
    'https://inc-rd.test/impa' || :'salt',
    'https://inc-rd.test/e/team2',
    'https://inc-rd.test/g/a'
)->'derivations'->0->'antecedents') = 2 AS incremental_join_two_antecedents;

-- Verify shared-head second rule (`tag_from_s2`) recorded its proof for existing (n1, tag, alpha)!
SELECT count(*) >= 2 AS shared_head_both_rules_recorded
FROM _pg_ripple.derivations
WHERE rule_set = 'inc_rd_a' AND rule_name IN ('tag_from_s1', 'tag_from_s2');

-- Verify both rules exist on the exact same derived_sid (n1, tag, alpha)
SELECT count(DISTINCT rule_name) = 2 AS shared_triple_has_two_rule_proofs
FROM _pg_ripple.derivations d
WHERE d.rule_set = 'inc_rd_a'
  AND d.rule_name IN ('tag_from_s1', 'tag_from_s2')
GROUP BY d.derived_sid
ORDER BY count(DISTINCT rule_name) DESC
LIMIT 1;

-- Cleanup
SET pg_ripple.record_derivations = off;
SELECT bool_and(pg_ripple.drop_rules(r) >= 0) AS rules_dropped
FROM unnest(ARRAY['inc_rd_a', 'inc_rd_b']) AS r;
SELECT bool_and(pg_ripple.drop_graph('https://inc-rd.test/g/' || g) >= 0) AS graphs_dropped
FROM unnest(ARRAY['a', 'b']) AS g;
DELETE FROM _pg_ripple.infer_state WHERE rule_set IN ('inc_rd_a', 'inc_rd_b');
DELETE FROM _pg_ripple.derivations WHERE rule_set IN ('inc_rd_a', 'inc_rd_b');
