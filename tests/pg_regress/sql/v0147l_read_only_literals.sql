-- pg_regress test: a literal that is not stored yet does not write the dictionary
--
-- FB-0441.  A literal in a VALUES cell, as the end of a property path, or as a
-- side of a FILTER comparison (=, !=, IN) was encoded with Ctx::encode_literal,
-- which inserts it into the dictionary: the query failed in a read-only
-- transaction ("cannot execute SELECT in a read-only transaction") and every new
-- literal made the dictionary grow.  FB-0278 fixed the triple-pattern case; the
-- path end and the FILTER comparison against a stored term now read like it: a
-- literal that is not stored matches nothing, and is found when the SQL runs
-- once it is stored (a cached plan keeps working).  A VALUES cell is data as
-- well (GROUP_CONCAT over VALUES returns it), so in a read-write transaction its
-- literal still gets an id; in a read-only one it is looked up like the others.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;

SELECT pg_ripple.load_ntriples(
  E'<http://v0147l.test/s1> <http://v0147l.test/p> "v0147l known" .\n' ||
  E'<http://v0147l.test/s2> <http://v0147l.test/p> <http://v0147l.test/s1> .\n'
) AS triples_loaded;

-- A fresh connection, as a pooled backend that has not seen these literals.
\c
SET client_min_messages TO error;
SET search_path TO pg_ripple, public;

-- In VALUES (read-write): plain, language-tagged and typed literals that are not stored.
SELECT count(*) AS values_plain FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "v0147l never stored" } ?s <http://v0147l.test/p> ?o }$$);
SELECT count(*) AS values_lang FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "v0147l never stored"@en } ?s <http://v0147l.test/p> ?o }$$);
SELECT count(*) AS values_typed FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "2026-11-30"^^<http://www.w3.org/2001/XMLSchema#date> } ?s <http://v0147l.test/p> ?o }$$);
-- One unknown next to one stored: the stored one still matches (id 0, not UNDEF).
SELECT count(*) AS values_mixed FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "v0147l never stored" "v0147l known" } ?s <http://v0147l.test/p> ?o }$$);
-- VALUES is data: GROUP_CONCAT over it returns the literal, which needs an id.
SELECT result::text AS values_as_data FROM pg_ripple.sparql($$ASK { { SELECT (GROUP_CONCAT(?o) AS ?g) WHERE { VALUES ?o { "v0147l concat"@en } } } FILTER(?g = "v0147l concat") }$$);

CREATE TEMP TABLE v0147l_dict AS SELECT count(*) AS n FROM _pg_ripple.dictionary;

-- A literal on one side of a FILTER comparison.
SELECT count(*) AS filter_equal FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p> ?o . FILTER(?o = "v0147l filter never stored") }$$);
-- A literal at the end of a property path.
SELECT count(*) AS path_end_literal FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p>+ "v0147l path never stored" }$$);

-- The path end and the FILTER comparison did not grow the dictionary.
SELECT (SELECT count(*) FROM _pg_ripple.dictionary) = (SELECT n FROM v0147l_dict) AS dictionary_unchanged;

-- Literals not stored yet, in a read-only transaction: no INSERT may be tried.
BEGIN READ ONLY;
SELECT count(*) AS ro_values_plain FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "v0147l ro never stored" } ?s <http://v0147l.test/p> ?o }$$);
SELECT count(*) AS ro_values_lang FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "v0147l ro never stored"@en } ?s <http://v0147l.test/p> ?o }$$);
SELECT count(*) AS ro_path_end_literal FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p>+ "v0147l ro path never stored" }$$);
SELECT count(*) AS ro_filter_equal FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p> ?o . FILTER(?o = "v0147l ro filter never stored") }$$);
SELECT count(*) AS ro_filter_not_equal FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p> ?o . FILTER(?o != "v0147l ro filter never stored") }$$);
SELECT count(*) AS ro_filter_in FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p> ?o . FILTER(?o IN ("v0147l ro filter never stored", "v0147l known")) }$$);
COMMIT;

-- The literals are stored later: the same text, on the same connection, finds them.
SELECT pg_ripple.load_ntriples(
  E'<http://v0147l.test/s3> <http://v0147l.test/p> "v0147l never stored" .\n' ||
  E'<http://v0147l.test/s4> <http://v0147l.test/p> "v0147l never stored"@en .\n' ||
  E'<http://v0147l.test/s5> <http://v0147l.test/p> "v0147l path never stored" .\n' ||
  E'<http://v0147l.test/s6> <http://v0147l.test/p> "v0147l ro never stored" .\n' ||
  E'<http://v0147l.test/s7> <http://v0147l.test/p> "v0147l ro never stored"@en .\n' ||
  E'<http://v0147l.test/s8> <http://v0147l.test/p> "v0147l ro path never stored" .\n' ||
  E'<http://v0147l.test/s9> <http://v0147l.test/p> "v0147l ro filter never stored" .\n' ||
  E'<http://v0147l.test/s10> <http://v0147l.test/p> "v0147l filter never stored" .\n'
) AS late_load;
SELECT count(*) AS values_plain_after FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "v0147l never stored" } ?s <http://v0147l.test/p> ?o }$$);
SELECT count(*) AS values_lang_after FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "v0147l never stored"@en } ?s <http://v0147l.test/p> ?o }$$);
SELECT count(*) AS path_end_literal_after FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p>+ "v0147l path never stored" }$$);
SELECT count(*) AS ro_values_plain_after FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "v0147l ro never stored" } ?s <http://v0147l.test/p> ?o }$$);
SELECT count(*) AS ro_values_lang_after FROM pg_ripple.sparql($$SELECT ?s WHERE { VALUES ?o { "v0147l ro never stored"@en } ?s <http://v0147l.test/p> ?o }$$);
SELECT count(*) AS filter_equal_after FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p> ?o . FILTER(?o = "v0147l filter never stored") }$$);
SELECT count(*) AS ro_filter_equal_after FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p> ?o . FILTER(?o = "v0147l ro filter never stored") }$$);
SELECT count(*) AS ro_filter_in_after FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p> ?o . FILTER(?o IN ("v0147l ro filter never stored", "v0147l known")) }$$);
SELECT count(*) AS ro_path_end_literal_after FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147l.test/p>+ "v0147l ro path never stored" }$$);

-- Cleanup.
DROP TABLE v0147l_dict;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s1>', '<http://v0147l.test/p>', '"v0147l known"') >= 0 AS deleted_s1;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s2>', '<http://v0147l.test/p>', '<http://v0147l.test/s1>') >= 0 AS deleted_s2;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s3>', '<http://v0147l.test/p>', '"v0147l never stored"') >= 0 AS deleted_s3;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s4>', '<http://v0147l.test/p>', '"v0147l never stored"@en') >= 0 AS deleted_s4;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s5>', '<http://v0147l.test/p>', '"v0147l path never stored"') >= 0 AS deleted_s5;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s6>', '<http://v0147l.test/p>', '"v0147l ro never stored"') >= 0 AS deleted_s6;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s7>', '<http://v0147l.test/p>', '"v0147l ro never stored"@en') >= 0 AS deleted_s7;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s8>', '<http://v0147l.test/p>', '"v0147l ro path never stored"') >= 0 AS deleted_s8;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s9>', '<http://v0147l.test/p>', '"v0147l ro filter never stored"') >= 0 AS deleted_s9;
SELECT pg_ripple.delete_triple('<http://v0147l.test/s10>', '<http://v0147l.test/p>', '"v0147l filter never stored"') >= 0 AS deleted_s10;
