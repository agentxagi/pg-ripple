-- pg_regress test: FB-0459 (SHACL sh:sparql), FB-0460 (vacuum_vp_rare DELETE),
-- and FB-0461 (vp_rare catalog counters for lattice + entity resolution).

SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET client_min_messages TO warning;
SET search_path TO pg_ripple, public;

-- ── Part 1 (FB-0460): vacuum_vp_rare() deletes dead vp_rare rows cleanly ──────

SELECT pg_ripple.insert_triple(
    '<http://v0147n.test/s1>',
    '<http://v0147n.test/orphan-pred>',
    '<http://v0147n.test/o1>'
) > 0 AS orphan_inserted;

-- Simulate a predicate whose catalog counter dropped to 0 while a vp_rare row remains.
UPDATE _pg_ripple.predicates
SET triple_count = 0
WHERE id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147n.test/orphan-pred');

SELECT rows_removed
FROM pg_ripple.vacuum_vp_rare()
WHERE predicate_id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147n.test/orphan-pred');

SELECT count(*) AS orphan_rows_remaining
FROM _pg_ripple.vp_rare
WHERE p = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147n.test/orphan-pred');

-- Second run is a clean no-op.
SELECT count(*) AS second_vacuum_rows
FROM pg_ripple.vacuum_vp_rare()
WHERE predicate_id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147n.test/orphan-pred');

-- ── Part 2 (FB-0461): infer_lattice() registers & counts vp_rare inserts ──────

SELECT pg_ripple.encode_term('http://v0147n.test/lat-head', 0::smallint) > 0 AS lat_head_encoded;
SELECT pg_ripple.encode_term('http://v0147n.test/lat-a', 0::smallint) > 0 AS lat_a_encoded;
SELECT pg_ripple.encode_term('http://v0147n.test/lat-b', 0::smallint) > 0 AS lat_b_encoded;
SELECT pg_ripple.encode_term('http://v0147n.test/lat-v1', 0::smallint) > 0 AS lat_v1_encoded;

-- Ensure lat-head is absent from _pg_ripple.predicates before inference.
SELECT count(*) AS lat_head_catalog_before
FROM _pg_ripple.predicates
WHERE id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147n.test/lat-head');

INSERT INTO _pg_ripple.rules (rule_set, rule_text, stratum, active)
VALUES (
    'v0147n_lat',
    'INSERT INTO _pg_ripple.vp_rare (p, s, o, g, source) '
    || 'SELECT (SELECT id FROM _pg_ripple.dictionary WHERE value = ''http://v0147n.test/lat-head''), '
    || '       d.id, '
    || '       (SELECT id FROM _pg_ripple.dictionary WHERE value = ''http://v0147n.test/lat-v1''), '
    || '       0, 1 '
    || 'FROM _pg_ripple.dictionary d '
    || 'WHERE d.value IN (''http://v0147n.test/lat-a'', ''http://v0147n.test/lat-b'') '
    || 'ON CONFLICT (p, s, o, g) DO NOTHING',
    0,
    true
);

SELECT (pg_ripple.infer_lattice('v0147n_lat', 'min'))->>'derived' AS lat_derived_first;

SELECT count(*) AS lat_catalog_rows, sum(triple_count) AS lat_counter, bool_and(table_oid IS NULL) AS lat_no_table
FROM _pg_ripple.predicates
WHERE id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147n.test/lat-head');

-- Re-running lattice fixpoint is idempotent and must not inflate triple_count.
SELECT (pg_ripple.infer_lattice('v0147n_lat', 'min'))->>'derived' AS lat_derived_second;
SELECT sum(triple_count) AS lat_counter_after_rerun
FROM _pg_ripple.predicates
WHERE id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147n.test/lat-head');

-- vacuum_vp_rare() must leave the live lattice rows untouched.
SELECT count(*) AS vacuumed_lat_head
FROM pg_ripple.vacuum_vp_rare()
WHERE predicate_id = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'http://v0147n.test/lat-head');

SELECT count(*) AS lat_sparql_count
FROM pg_ripple.sparql($$SELECT ?s ?o WHERE { ?s <http://v0147n.test/lat-head> ?o }$$);

-- ── Part 3 (FB-0461): resolve_entities() registers owl:sameAs & resolvedAt ────

SELECT pg_ripple.insert_triple(
    '<http://v0147n.test/schema>',
    '<http://www.w3.org/2002/07/owl#InverseFunctionalProperty>',
    '<http://v0147n.test/email>'
) > 0 AS ifp_declared;

SELECT pg_ripple.insert_triple(
    '<http://v0147n.test/e1>',
    '<http://v0147n.test/email>',
    '"shared@v0147n.test"',
    '<http://v0147n.test/g1>'
) > 0 AS e1_inserted;

SELECT pg_ripple.insert_triple(
    '<http://v0147n.test/e2>',
    '<http://v0147n.test/email>',
    '"shared@v0147n.test"',
    '<http://v0147n.test/g2>'
) > 0 AS e2_inserted;

SELECT (pg_ripple.resolve_entities(
    'http://v0147n.test/g1',
    'http://v0147n.test/g2',
    '{"dry_run": false}'::json
))->>'asserted' AS er_asserted_count;

SELECT d.value AS pred_iri, p.triple_count >= 1 AS counted
FROM _pg_ripple.predicates p
JOIN _pg_ripple.dictionary d ON d.id = p.id
WHERE d.value IN (
    'http://www.w3.org/2002/07/owl#sameAs',
    'http://pg-ripple.org/ns/resolvedAt'
)
ORDER BY d.value;

-- vacuum_vp_rare() must not remove live owl:sameAs or resolvedAt rows.
SELECT count(*) AS vacuumed_er_preds
FROM pg_ripple.vacuum_vp_rare() v
JOIN _pg_ripple.dictionary d ON d.id = v.predicate_id
WHERE d.value IN (
    'http://www.w3.org/2002/07/owl#sameAs',
    'http://pg-ripple.org/ns/resolvedAt'
);

-- ── Part 4 (FB-0459): SHACL sh:sparql executes end-to-end via SQL ─────────────

SELECT pg_ripple.load_ntriples(
    E'<http://v0147n.test/alice> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://v0147n.test/Account> .\n' ||
    E'<http://v0147n.test/alice> <http://v0147n.test/badFlag> "yes" .\n' ||
    E'<http://v0147n.test/alice> <http://v0147n.test/balance> "-50"^^<http://www.w3.org/2001/XMLSchema#integer> .\n' ||
    E'<http://v0147n.test/bob> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://v0147n.test/Account> .\n' ||
    E'<http://v0147n.test/bob> <http://v0147n.test/balance> "100"^^<http://www.w3.org/2001/XMLSchema#integer> .\n'
) AS shacl_data_loaded;

-- Load 3 shapes:
--  1. NodeShape with direct sh:sparql literal using SELECT $this + Turtle @prefix
--  2. NodeShape with W3C blank-node sh:sparql ([ sh:message ... ; sh:select """...""" ])
--  3. NodeShape with sh:property [ sh:path ... ; sh:sparql "..." ]
SELECT pg_ripple.load_shacl($SHACL$
@prefix sh:  <http://www.w3.org/ns/shacl#> .
@prefix ex:  <http://v0147n.test/> .

ex:NoBadFlagShape
    a sh:NodeShape ;
    sh:targetClass ex:Account ;
    sh:sparql "SELECT $this ?v WHERE { $this ex:badFlag ?v }" .

ex:NonNegativeBalanceNodeShape
    a sh:NodeShape ;
    sh:targetClass ex:Account ;
    sh:sparql [
        a sh:SPARQLConstraint ;
        sh:message "Negative balance forbidden" ;
        sh:select """
SELECT ?v WHERE {
    $this ex:balance ?v .
    FILTER(?v < 0)
}
"""
    ] .

ex:NonNegativeBalancePropShape
    a sh:NodeShape ;
    sh:targetClass ex:Account ;
    sh:property [
        sh:path ex:balance ;
        sh:sparql "SELECT ?v WHERE { $this ex:balance ?v . FILTER(?v < 0) }"
    ] .
$SHACL$) AS shapes_loaded;

-- Expect violations for alice only (3 total), zero for bob, and zero PT481 warnings.
SELECT
    v->>'focusNode' AS focus_node,
    v->>'shapeIRI' AS shape_iri,
    v->>'path' AS path,
    v->>'constraint' AS constraint_name,
    v->>'message' AS message
FROM pg_ripple.validate() AS report,
     jsonb_array_elements(report->'violations') AS v
WHERE v->>'shapeIRI' LIKE 'http://v0147n.test/%'
ORDER BY v->>'shapeIRI', v->>'focusNode';

-- Remove violating triples for alice and confirm all 3 shapes now pass cleanly.
SELECT pg_ripple.delete_triple('<http://v0147n.test/alice>', '<http://v0147n.test/badFlag>', '"yes"') >= 0 AS del_badflag;
SELECT pg_ripple.delete_triple('<http://v0147n.test/alice>', '<http://v0147n.test/balance>', '"-50"^^<http://www.w3.org/2001/XMLSchema#integer>') >= 0 AS del_balance;

SELECT count(*) AS violations_after_fix
FROM pg_ripple.validate() AS report,
     jsonb_array_elements(report->'violations') AS v
WHERE v->>'shapeIRI' LIKE 'http://v0147n.test/%';

-- ── Cleanup ───────────────────────────────────────────────────────────────────

SELECT pg_ripple.drop_shape('http://v0147n.test/NoBadFlagShape') >= 0 AS drop_s1;
SELECT pg_ripple.drop_shape('http://v0147n.test/NonNegativeBalanceNodeShape') >= 0 AS drop_s2;
SELECT pg_ripple.drop_shape('http://v0147n.test/NonNegativeBalancePropShape') >= 0 AS drop_s3;
DELETE FROM _pg_ripple.rules WHERE rule_set = 'v0147n_lat';
SELECT pg_ripple.delete_triple('<http://v0147n.test/lat-a>', '<http://v0147n.test/lat-head>', '<http://v0147n.test/lat-v1>') >= 0 AS del_lat_a;
SELECT pg_ripple.delete_triple('<http://v0147n.test/lat-b>', '<http://v0147n.test/lat-head>', '<http://v0147n.test/lat-v1>') >= 0 AS del_lat_b;
SELECT pg_ripple.delete_triple('<http://v0147n.test/alice>', '<http://www.w3.org/1999/02/22-rdf-syntax-ns#type>', '<http://v0147n.test/Account>') >= 0 AS del_alice;
SELECT pg_ripple.delete_triple('<http://v0147n.test/bob>', '<http://www.w3.org/1999/02/22-rdf-syntax-ns#type>', '<http://v0147n.test/Account>') >= 0 AS del_bob;
SELECT pg_ripple.delete_triple('<http://v0147n.test/bob>', '<http://v0147n.test/balance>', '"100"^^<http://www.w3.org/2001/XMLSchema#integer>') >= 0 AS del_bob_bal;
SELECT pg_ripple.delete_triple('<http://v0147n.test/schema>', '<http://www.w3.org/2002/07/owl#InverseFunctionalProperty>', '<http://v0147n.test/email>') >= 0 AS del_ifp;
SELECT pg_ripple.sparql_update('DROP SILENT GRAPH <http://v0147n.test/g1>') >= 0 AS drop_g1;
SELECT pg_ripple.sparql_update('DROP SILENT GRAPH <http://v0147n.test/g2>') >= 0 AS drop_g2;
