-- pg_regress test: a property path with an IRI the store has never seen, in a read-only transaction
--
-- FB-0462 (path end).  The path translator gave an IRI end that is not in the
-- dictionary an id with pg_ripple.encode_term(), a write: <ghost> <p>+ ?o and
-- ?s <p>* <ghost> failed with "cannot execute SELECT in a read-only transaction".
-- A read-only transaction now looks the IRI up when the SQL runs: it matches nothing
-- until it is stored, so a path that needs a step has no answer, and the dictionary
-- does not grow.  The zero-length case (p*, p?) still returns the IRI itself.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;

SELECT pg_ripple.load_ntriples(
  E'<http://v0147q.test/a> <http://v0147q.test/p> <http://v0147q.test/b> .\n' ||
  E'<http://v0147q.test/b> <http://v0147q.test/p> <http://v0147q.test/c> .\n'
) AS triples_loaded;

-- Each probe is its own read-only transaction: a failure aborts only that one.
-- A path that needs a step, from or to an IRI nobody stored: no answer, no error.
BEGIN READ ONLY;
SELECT count(*) AS plus_from_unknown FROM pg_ripple.sparql($$SELECT ?o WHERE { <http://v0147q.test/ghost> <http://v0147q.test/p>+ ?o }$$);
COMMIT;
BEGIN READ ONLY;
SELECT count(*) AS plus_to_unknown FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147q.test/p>+ <http://v0147q.test/ghost> }$$);
COMMIT;
BEGIN READ ONLY;
SELECT count(*) AS inverse_from_unknown FROM pg_ripple.sparql($$SELECT ?o WHERE { <http://v0147q.test/ghost> ^<http://v0147q.test/p>/<http://v0147q.test/p> ?o }$$);
COMMIT;
-- Zero length to an unknown IRI: the IRI itself is the one answer.
BEGIN READ ONLY;
SELECT count(*) AS star_to_unknown FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147q.test/p>* <http://v0147q.test/ghost> }$$);
COMMIT;
-- Known IRIs are not affected.
BEGIN READ ONLY;
SELECT count(*) AS plus_from_known FROM pg_ripple.sparql($$SELECT ?o WHERE { <http://v0147q.test/a> <http://v0147q.test/p>+ ?o }$$);
COMMIT;
BEGIN READ ONLY;
SELECT count(*) AS star_to_known FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147q.test/p>* <http://v0147q.test/c> }$$);
COMMIT;

-- None of the unknown IRIs reached the dictionary.
SELECT count(*) AS ghost_in_dictionary FROM _pg_ripple.dictionary WHERE value = 'http://v0147q.test/ghost';

-- A transaction that can write keeps the zero-length row (and stores the IRI, as before).
SELECT count(*) AS star_to_unknown_read_write FROM pg_ripple.sparql($$SELECT ?s WHERE { ?s <http://v0147q.test/p>* <http://v0147q.test/ghost> }$$);

-- Clean up: the read-write probe stored the IRI, no triple uses it.
DELETE FROM _pg_ripple.dictionary WHERE value = 'http://v0147q.test/ghost';
