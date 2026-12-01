-- pg_regress test: bulk_update_confidence keeps going after one triple fails, and
-- does not swallow a cancel
--
-- FB-0447 (sister of FB-0377).  The bulk update ran each triple inside
-- std::panic::catch_unwind and went on after a failure, which also caught the
-- pgrx panic of an ERROR raised from C inside SPI.  The SPI call that raised it
-- never closed its relation, snapshot and TupleDesc, so the call "succeeded" and
-- the transaction ended with "resource was not closed" warnings (an abort on a
-- PostgreSQL built with assertions), and a statement_timeout or a
-- pg_cancel_backend was lost.  Each triple now runs in a subtransaction: a
-- failure rolls back what it held and the next triple runs; a cancel ends the call.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET client_min_messages TO warning;
SET search_path TO pg_ripple, public;

SELECT pg_ripple.load_ntriples(
  E'<http://v0147m.test/a> <http://v0147m.test/knows> <http://v0147m.test/b> .\n' ||
  E'<http://v0147m.test/a> <http://v0147m.test/knows> <http://v0147m.test/c> .\n' ||
  E'<http://v0147m.test/a> <http://v0147m.test/knows> <http://v0147m.test/d> .\n'
) AS triples_loaded;

-- Creates _pg_ripple.evidence_log, which the trigger below goes on.
SELECT pg_ripple.bulk_update_confidence('', 'csv') AS empty_batch;

-- A likelihood ratio of 7 makes the evidence_log INSERT fail (an ERROR raised
-- from C, inside SPI); 9 stalls it long enough for a statement_timeout.
CREATE FUNCTION public.v0147m_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.likelihood_ratio = 7 THEN RAISE EXCEPTION 'v0147m boom'; END IF;
  IF NEW.likelihood_ratio = 9 THEN PERFORM pg_sleep(2); END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER v0147m_guard BEFORE INSERT ON _pg_ripple.evidence_log
  FOR EACH ROW EXECUTE FUNCTION public.v0147m_guard();

-- Four rows: fine, a failure inside SPI, a failure in Rust (the triple does not
-- exist), fine.  The two that work are counted, the two that fail are skipped.
SELECT pg_ripple.bulk_update_confidence(
  E'http://v0147m.test/a,http://v0147m.test/knows,http://v0147m.test/b,v0147m-src,2\n' ||
  E'http://v0147m.test/a,http://v0147m.test/knows,http://v0147m.test/c,v0147m-src,7\n' ||
  E'http://v0147m.test/a,http://v0147m.test/knows,http://v0147m.test/missing,v0147m-src,2\n' ||
  E'http://v0147m.test/a,http://v0147m.test/knows,http://v0147m.test/d,v0147m-src,3\n',
  'csv'
) AS updated;

-- Only the two that worked are in the evidence log, and the session is sound.
SELECT likelihood_ratio FROM _pg_ripple.evidence_log
WHERE source_iri = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'v0147m-src')
ORDER BY likelihood_ratio;
SELECT 1 AS session_sound;

-- A statement_timeout is not a failed triple: it ends the call.
SET statement_timeout = '300ms';
SELECT pg_ripple.bulk_update_confidence(
  E'http://v0147m.test/a,http://v0147m.test/knows,http://v0147m.test/b,v0147m-src,9\n',
  'csv'
) AS updated_under_timeout;
RESET statement_timeout;
SELECT 1 AS session_sound_after_timeout;

-- The same for the JSON-lines format.
SELECT pg_ripple.bulk_update_confidence(
  '{"subject":"http://v0147m.test/a","predicate":"http://v0147m.test/knows","object":"http://v0147m.test/c","source":"v0147m-src","likelihood_ratio":7}' || E'\n' ||
  '{"subject":"http://v0147m.test/a","predicate":"http://v0147m.test/knows","object":"http://v0147m.test/d","source":"v0147m-src","likelihood_ratio":4}',
  'json'
) AS updated_jsonl;

-- A batch larger than one subtransaction chunk: 70 good triples with one failure
-- among them.  The triples run in subtransactions of up to 32, so the backend
-- does not overflow its 64 subtransaction ids (past that every visibility check
-- of the rest of the transaction goes through pg_subtrans).
SELECT pg_ripple.load_ntriples(string_agg(format('<http://v0147m.test/m%s> <http://v0147m.test/knows> <http://v0147m.test/d> .', i), E'\n')) AS big_loaded
FROM generate_series(1, 70) i;
BEGIN;
SELECT pg_ripple.bulk_update_confidence(
  (SELECT string_agg(format('http://v0147m.test/m%s,http://v0147m.test/knows,http://v0147m.test/d,v0147m-src,%s', i, CASE WHEN i = 40 THEN 7 ELSE 2 END), E'\n') FROM generate_series(1, 70) i),
  'csv'
) AS updated_big;
SELECT NOT (pg_stat_get_backend_subxact(i)).subxact_overflowed AS no_subxact_overflow
FROM pg_stat_get_backend_idset() i WHERE pg_stat_get_backend_pid(i) = pg_backend_pid();
COMMIT;
SELECT count(*) AS evidence_rows_big FROM _pg_ripple.evidence_log
WHERE source_iri = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'v0147m-src') AND likelihood_ratio = 2;

-- Cleanup.
SELECT bool_and(pg_ripple.delete_triple(format('<http://v0147m.test/m%s>', i), '<http://v0147m.test/knows>', '<http://v0147m.test/d>') >= 0) AS big_cleaned FROM generate_series(1, 70) i;
DROP TRIGGER v0147m_guard ON _pg_ripple.evidence_log;
DROP FUNCTION public.v0147m_guard();
DELETE FROM _pg_ripple.evidence_log
WHERE source_iri = (SELECT id FROM _pg_ripple.dictionary WHERE value = 'v0147m-src');
SELECT pg_ripple.delete_triple('<http://v0147m.test/a>', '<http://v0147m.test/knows>', '<http://v0147m.test/b>') >= 0 AS deleted_b;
SELECT pg_ripple.delete_triple('<http://v0147m.test/a>', '<http://v0147m.test/knows>', '<http://v0147m.test/c>') >= 0 AS deleted_c;
SELECT pg_ripple.delete_triple('<http://v0147m.test/a>', '<http://v0147m.test/knows>', '<http://v0147m.test/d>') >= 0 AS deleted_d;
