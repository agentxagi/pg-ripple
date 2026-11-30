-- pg_regress test: unknown IRIs in VALUES and in two path forms, and !(<p>) inside GRAPH
--
-- FB-0291 (follow-up of v0147c).  pg_ripple.sparql() caches the generated SQL
-- per backend by query text, except when the translation saw an IRI that is not
-- stored yet: its pattern is FALSE now and wrong once the IRI is stored.  Three
-- places did not report that:
--   1. VALUES encoded its cells with a throwaway context, so an unknown IRI in
--      VALUES became id 0 and the translation was cached;
--   2. the confidence path (`pg:confPath`) looked its predicate up straight in
--      the dictionary, bypassing the path context's flag;
--   3. `!(<p>)` inside GRAPH generated SQL that refers to a column `g` that the
--      all-predicates subquery did not project ("column g does not exist").
-- Each query runs twice before the IRI is stored, then again after, on the same
-- connection and with the same text.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;

SELECT pg_ripple.load_ntriples_into_graph(
  E'<http://v0147i.test/s> <http://v0147i.test/likes> <http://v0147i.test/o> .\n' ||
  E'<http://v0147i.test/s> <http://v0147i.test/knows> <http://v0147i.test/o2> .\n' ||
  E'<http://v0147i.test/t> <http://v0147i.test/knows> <http://v0147i.test/o5> .\n' ||
  E'<http://v0147i.test/u> <http://v0147i.test/knows> <http://v0147i.test/o6> .\n',
  'http://v0147i.test/g'
) AS triples_loaded;

-- A fresh connection, as a pooled backend that has not seen these IRIs.
\c
SET client_min_messages TO error;
SET search_path TO pg_ripple, public;

-- VALUES with an IRI that is not stored yet.
SELECT count(*) AS values_before FROM pg_ripple.sparql($$SELECT ?o WHERE { VALUES ?s { <http://v0147i.test/s-late> } GRAPH <http://v0147i.test/g> { ?s <http://v0147i.test/likes> ?o } }$$);
SELECT count(*) AS values_before_cached FROM pg_ripple.sparql($$SELECT ?o WHERE { VALUES ?s { <http://v0147i.test/s-late> } GRAPH <http://v0147i.test/g> { ?s <http://v0147i.test/likes> ?o } }$$);

-- Confidence path whose predicate is not stored yet, next to one that is.
SELECT count(*) AS conf_before FROM pg_ripple.sparql($$SELECT ?o WHERE { GRAPH <http://v0147i.test/g> { <http://v0147i.test/t> (<http://pg-ripple.org/conf_path/http://v0147i.test/p-late/0.5>|<http://v0147i.test/knows>) ?o } }$$);
SELECT count(*) AS conf_before_cached FROM pg_ripple.sparql($$SELECT ?o WHERE { GRAPH <http://v0147i.test/g> { <http://v0147i.test/t> (<http://pg-ripple.org/conf_path/http://v0147i.test/p-late/0.5>|<http://v0147i.test/knows>) ?o } }$$);

-- !(<p>) inside GRAPH: with a graph IRI and with a graph variable.
SELECT count(*) AS negated_graph_iri FROM pg_ripple.sparql($$SELECT ?o WHERE { GRAPH <http://v0147i.test/g> { <http://v0147i.test/s> !(<http://v0147i.test/likes>) ?o } }$$);
SELECT count(*) AS negated_graph_iri_cached FROM pg_ripple.sparql($$SELECT ?o WHERE { GRAPH <http://v0147i.test/g> { <http://v0147i.test/s> !(<http://v0147i.test/likes>) ?o } }$$);
SELECT count(*) AS negated_graph_var FROM pg_ripple.sparql($$SELECT ?g ?o WHERE { GRAPH ?g { <http://v0147i.test/s> !(<http://v0147i.test/likes>) ?o } }$$);
SELECT count(*) AS negated_graph_var_cached FROM pg_ripple.sparql($$SELECT ?g ?o WHERE { GRAPH ?g { <http://v0147i.test/s> !(<http://v0147i.test/likes>) ?o } }$$);

-- !(<p>) inside GRAPH where <p> is not stored yet: the exclusion must start to
-- apply once it is.
SELECT count(*) AS negated_unknown_before FROM pg_ripple.sparql($$SELECT ?o WHERE { GRAPH <http://v0147i.test/g> { <http://v0147i.test/u> !(<http://v0147i.test/q-late>) ?o } }$$);
SELECT count(*) AS negated_unknown_before_cached FROM pg_ripple.sparql($$SELECT ?o WHERE { GRAPH <http://v0147i.test/g> { <http://v0147i.test/u> !(<http://v0147i.test/q-late>) ?o } }$$);

SELECT pg_ripple.load_ntriples_into_graph(
  E'<http://v0147i.test/s-late> <http://v0147i.test/likes> <http://v0147i.test/o> .\n' ||
  E'<http://v0147i.test/t> <http://v0147i.test/p-late> <http://v0147i.test/o3> .\n' ||
  E'<http://v0147i.test/u> <http://v0147i.test/q-late> <http://v0147i.test/o4> .\n',
  'http://v0147i.test/g'
) AS late_load;

-- Same connection, same query text: the stored IRIs now count.
SELECT count(*) AS values_after FROM pg_ripple.sparql($$SELECT ?o WHERE { VALUES ?s { <http://v0147i.test/s-late> } GRAPH <http://v0147i.test/g> { ?s <http://v0147i.test/likes> ?o } }$$);
SELECT count(*) AS conf_after FROM pg_ripple.sparql($$SELECT ?o WHERE { GRAPH <http://v0147i.test/g> { <http://v0147i.test/t> (<http://pg-ripple.org/conf_path/http://v0147i.test/p-late/0.5>|<http://v0147i.test/knows>) ?o } }$$);
SELECT count(*) AS negated_unknown_after FROM pg_ripple.sparql($$SELECT ?o WHERE { GRAPH <http://v0147i.test/g> { <http://v0147i.test/u> !(<http://v0147i.test/q-late>) ?o } }$$);

-- A VALUES query whose IRIs are all stored is still cached: a second run is a hit.
SELECT pg_ripple.plan_cache_reset();
SELECT count(*) AS known_first FROM pg_ripple.sparql($$SELECT ?o WHERE { VALUES ?s { <http://v0147i.test/s> } GRAPH <http://v0147i.test/g> { ?s <http://v0147i.test/likes> ?o } }$$);
SELECT count(*) AS known_second FROM pg_ripple.sparql($$SELECT ?o WHERE { VALUES ?s { <http://v0147i.test/s> } GRAPH <http://v0147i.test/g> { ?s <http://v0147i.test/likes> ?o } }$$);
SELECT hits >= 1 AS known_query_cached FROM pg_ripple.plan_cache_stats();

-- Cleanup.
SELECT pg_ripple.drop_graph('http://v0147i.test/g') >= 0 AS g_dropped;
