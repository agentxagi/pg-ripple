-- pg_regress test: register_endpoint does not swallow a PostgreSQL error from the stats refresh
--
-- FB-0377.  After it stores the endpoint, register_endpoint() fetches VoID
-- statistics for a real HTTP endpoint and upserts them into
-- _pg_ripple.endpoint_stats, inside std::panic::catch_unwind so that a failed
-- fetch does not undo the registration.  A PostgreSQL ERROR raised by that
-- upsert (a statement_timeout, pg_cancel_backend, a lock timeout, here a
-- trigger) is a pgrx panic too, and catch_unwind swallowed it: the SPI call
-- that raised it never closed its relation, snapshot and TupleDesc, so the
-- statement "succeeded" and the transaction ended with "resource was not
-- closed" warnings, the user's cancel lost.  The error now propagates and
-- aborts the registration, as it does anywhere else.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET client_min_messages TO warning;
SET search_path TO pg_ripple, public;
SET pg_ripple.federation_allow_private = true;

CREATE FUNCTION public.fb0377_boom() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'fb0377 boom';
END;
$$;
CREATE TRIGGER fb0377_boom BEFORE INSERT OR UPDATE ON _pg_ripple.endpoint_stats
  FOR EACH ROW EXECUTE FUNCTION public.fb0377_boom();

-- Nothing listens on this port: the VoID fetch fails and the stats upsert runs.
-- The upsert raises: the error reaches the caller and the registration is undone.
SELECT pg_ripple.register_endpoint('http://127.0.0.1:19999/fb0377');
SELECT count(*) AS registered_after_error
FROM _pg_ripple.federation_endpoints WHERE url = 'http://127.0.0.1:19999/fb0377';

-- The backend is sound afterwards: the same session runs queries and a clean
-- transaction ends without warnings.
SELECT count(*) AS sparql_after_error FROM pg_ripple.sparql('SELECT * WHERE { <http://v0147j.test/none> ?p ?o }');
BEGIN;
SELECT count(*) AS in_transaction FROM _pg_ripple.federation_endpoints WHERE url = 'http://127.0.0.1:19999/fb0377';
COMMIT;

-- Without the failing trigger the same call registers the endpoint.
DROP TRIGGER fb0377_boom ON _pg_ripple.endpoint_stats;
DROP FUNCTION public.fb0377_boom();
SELECT pg_ripple.register_endpoint('http://127.0.0.1:19999/fb0377');
SELECT count(*) AS registered_without_trigger
FROM _pg_ripple.federation_endpoints WHERE url = 'http://127.0.0.1:19999/fb0377';

-- Cleanup.
SELECT pg_ripple.remove_endpoint('http://127.0.0.1:19999/fb0377');
DELETE FROM _pg_ripple.endpoint_stats WHERE endpoint_url = 'http://127.0.0.1:19999/fb0377';
RESET pg_ripple.federation_allow_private;
