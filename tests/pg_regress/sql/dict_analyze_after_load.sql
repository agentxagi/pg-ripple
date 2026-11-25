-- pg_regress test: the dictionary statistics refresh after a large load runs
-- inside the load's transaction.
-- Until 0.141.0 load_ntriples ran VACUUM ANALYZE on _pg_ripple.dictionary once
-- pg_ripple.dict_vacuum_threshold new terms were reached; VACUUM cannot run
-- inside a function, so the ERROR rolled the whole load back. A threshold of 3
-- makes a two-triple load (six new terms) cross it.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SET client_min_messages = DEFAULT;
SET search_path TO pg_ripple, public;

-- Warnings stay out: the encode-cache warning depends on what earlier tests
-- loaded. The failure this test guards against is an ERROR.
SET client_min_messages = error;
SET pg_ripple.dict_vacuum_threshold = 3;

SELECT pg_ripple.load_ntriples(
  '<https://dict-analyze.test/s1> <https://dict-analyze.test/p> <https://dict-analyze.test/o1> .' || E'\n' ||
  '<https://dict-analyze.test/s2> <https://dict-analyze.test/p> <https://dict-analyze.test/o2> .'
) AS loaded;

-- The load committed: both triples are visible.
SELECT count(*) AS visible
FROM pg_ripple.sparql('SELECT ?s WHERE { ?s <https://dict-analyze.test/p> ?o }');

-- ANALYZE ran: the dictionary has planner statistics.
SELECT reltuples >= 0 AS analyzed
FROM pg_class WHERE oid = '_pg_ripple.dictionary'::regclass;

-- Inside an explicit transaction block too.
BEGIN;
SELECT pg_ripple.load_ntriples(
  '<https://dict-analyze.test/s3> <https://dict-analyze.test/p> <https://dict-analyze.test/o3> .' || E'\n' ||
  '<https://dict-analyze.test/s4> <https://dict-analyze.test/p> <https://dict-analyze.test/o4> .'
) AS loaded_in_block;
COMMIT;

SELECT count(*) AS visible_after_block
FROM pg_ripple.sparql('SELECT ?s WHERE { ?s <https://dict-analyze.test/p> ?o }');

RESET pg_ripple.dict_vacuum_threshold;
RESET client_min_messages;
