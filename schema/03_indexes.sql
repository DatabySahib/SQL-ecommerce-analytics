-- ============================================================================
-- 03_indexes.sql
-- Online Retail II - indexing and statistics
-- Target: PostgreSQL 13+
--
-- Run AFTER the bulk COPY and AFTER 02_clean_views.sql has materialised
-- analytics.mv_sales_clean. Building indexes before a bulk load slows the load
-- and produces a more fragmented index.
--
--   psql -d retail_analytics -f schema/03_indexes.sql
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- Landing table
-- ----------------------------------------------------------------------------
-- The de-duplication window in 02_clean_views.sql partitions by the full
-- natural key and orders by source_row_id. This index lets the planner feed the
-- window function pre-sorted input instead of spilling a 1M-row sort to disk.
CREATE INDEX IF NOT EXISTS idx_raw_dedup_key
    ON raw.online_retail_raw (invoice, stock_code, invoice_date, source_sheet, source_row_id);

CREATE INDEX IF NOT EXISTS idx_raw_stock_code
    ON raw.online_retail_raw (stock_code);

-- ----------------------------------------------------------------------------
-- Analysis-ready fact table
-- ----------------------------------------------------------------------------
-- A UNIQUE index is required for REFRESH MATERIALIZED VIEW CONCURRENTLY (which
-- refreshes without taking an exclusive lock).
--
-- Note the key is the LINEAGE pair, not the business columns. There is no
-- unique combination of business columns available: invoice 489517 carries the
-- line (21491, qty 1, GBP 1.95, 2009-12-01 11:34) twice, and roughly 12,000
-- such genuine repeat lines exist across the dataset. The de-duplication in
-- 02_clean_views.sql deliberately preserves them, so any UNIQUE index over
-- (invoice, stock_code, invoice_date, quantity, price) fails to build.
-- (source_sheet, source_row_id) identifies a physical source row and is unique
-- by construction.
CREATE UNIQUE INDEX IF NOT EXISTS uq_sales_clean_source_row
    ON analytics.mv_sales_clean (source_sheet, source_row_id);

-- Customer-grain lookups: every one of the four analytical queries groups by
-- customer_id, usually alongside the date.
CREATE INDEX IF NOT EXISTS idx_sales_clean_customer
    ON analytics.mv_sales_clean (customer_id, invoice_date);

-- Time-series scans: cohort and CLV aggregate by month.
CREATE INDEX IF NOT EXISTS idx_sales_clean_month
    ON analytics.mv_sales_clean (invoice_month);

CREATE INDEX IF NOT EXISTS idx_sales_clean_invoice
    ON analytics.mv_sales_clean (invoice);

CREATE INDEX IF NOT EXISTS idx_sales_clean_country
    ON analytics.mv_sales_clean (country);

COMMIT;

-- ----------------------------------------------------------------------------
-- Refresh planner statistics
-- ----------------------------------------------------------------------------
-- ANALYZE cannot run inside a transaction block that also creates the indexes
-- it depends on being visible, so it sits after COMMIT. Without accurate
-- statistics the planner routinely mis-estimates the NTILE and LAG queries and
-- falls back to nested loops over ~800k rows.
ANALYZE raw.online_retail_raw;
ANALYZE analytics.mv_sales_clean;
