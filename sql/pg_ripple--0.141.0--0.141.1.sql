-- Migration 0.141.0 → 0.141.1
--
-- CDC-LSN-01: _pg_ripple.cdc_lsn_watermark on databases installed directly
-- at a version that lacks it.
--
-- Defect: the table was created only by pg_ripple--0.80.0--0.81.0.sql.  A
-- CREATE EXTENSION at 0.81.0 or later runs the install script, which did not
-- create it, so a fresh database had no watermark table.  With
-- pg_ripple.replication_enabled = on the logical apply worker writes the
-- watermark after every batch (cdc::update_lsn_watermark); the INSERT failed
-- with "relation does not exist" and the ERROR killed the worker with FATAL.
--
-- Fix: the install script now creates the table (src/schema/tables.rs,
-- v0141_1_cdc_lsn_watermark), and this migration creates it for databases
-- that were installed in between.  IF NOT EXISTS keeps it a no-op on
-- databases that went through 0.81.0 and already have it.
--
-- Regression: tests/pg_regress/sql/schema_state.sql (fresh install),
--             tests/test_migration_chain.sh (this script on a database
--             without the table).

CREATE TABLE IF NOT EXISTS _pg_ripple.cdc_lsn_watermark (
    slot_name  TEXT PRIMARY KEY,
    last_lsn   PG_LSN NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
