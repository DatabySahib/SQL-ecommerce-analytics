-- ============================================================================
-- 01_create_tables.sql
-- Online Retail II - landing (raw) layer
-- Target: PostgreSQL 13+
--
-- Creates the two schemas used throughout the project and the single landing
-- table that receives the CSV produced by scripts/xlsx_to_csv.py.
--
-- Design notes
--   * The landing table is deliberately permissive. It stores the source data
--     verbatim -- cancellations, negative quantities, orphan line items and the
--     rows duplicated across the two worksheets are all retained. Filtering
--     happens one layer up (02_clean_views.sql) so that every exclusion is
--     visible, reviewable and reversible in SQL.
--   * `invoice` and `stock_code` are TEXT, not numeric. The source mixes plain
--     numeric codes (85048) with alphanumeric ones (79323P, DCGS0003), and
--     cancellations are prefixed with 'C' (C489449). Storing them as numbers
--     would silently lose rows.
--   * `source_sheet` / `source_row_id` preserve lineage back to the workbook.
--     They are what makes the cross-worksheet de-duplication in the next layer
--     both possible and provable.
--
-- Run:  psql -d retail_analytics -f schema/01_create_tables.sql
-- ============================================================================

BEGIN;

CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS analytics;

COMMENT ON SCHEMA raw       IS 'Landing zone: source data stored verbatim, no filtering applied.';
COMMENT ON SCHEMA analytics IS 'Modelled layer: de-duplicated, cleaned and enriched views for analysis.';

-- ----------------------------------------------------------------------------
-- Landing table
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS raw.online_retail_raw CASCADE;

CREATE TABLE raw.online_retail_raw (
    invoice        text,           -- 6-digit order no.; 'C' prefix = cancellation
    stock_code     text,           -- product code; also service codes (POST, M, D)
    description    text,           -- product name; NULL on ~4.4k orphan rows
    quantity       integer,        -- negative on returns/adjustments
    invoice_date   timestamp,      -- transaction timestamp, no timezone in source
    price          numeric(12, 4), -- unit price in GBP; negative on adjustments
    customer_id    integer,        -- NULL on ~243k rows (guest / untracked sales)
    country        text,           -- customer's country of residence
    source_sheet   text NOT NULL,  -- 'Year 2009-2010' | 'Year 2010-2011'
    source_row_id  integer NOT NULL-- 1-based row ordinal within the worksheet
);

COMMENT ON TABLE raw.online_retail_raw IS
    'Verbatim landing table for the Online Retail II workbook (1,067,371 rows '
    'across two worksheets). Contains duplicates, cancellations and orphan '
    'rows by design; see analytics.v_sales_clean for the analysis-ready fact.';

COMMENT ON COLUMN raw.online_retail_raw.invoice IS
    'Order identifier. Values beginning with C denote a cancelled/returned order.';
COMMENT ON COLUMN raw.online_retail_raw.stock_code IS
    'Product identifier. Non-product service codes (POST, DOT, M, D, C2, BANK '
    'CHARGES, AMAZONFEE, ADJUST, ...) are filtered out in the cleaning layer.';
COMMENT ON COLUMN raw.online_retail_raw.customer_id IS
    'Nullable. NULL means the sale was not attributed to a registered customer '
    'and therefore cannot participate in cohort/RFM/CLV analysis.';
COMMENT ON COLUMN raw.online_retail_raw.source_sheet IS
    'Originating worksheet. Required for cross-sheet de-duplication: the two '
    'sheets overlap between 2010-12-01 and 2010-12-09.';

COMMIT;

-- ============================================================================
-- Load the data
-- ----------------------------------------------------------------------------
-- Step 1 (shell):  python scripts/xlsx_to_csv.py \
--                      --input  data/online_retail_II.xlsx \
--                      --output data/online_retail_II.csv
--
-- Step 2 (psql):   run the \copy below. \copy is a psql client-side command,
--                  so it reads the file with YOUR permissions and works against
--                  a remote server too. Server-side COPY would require the file
--                  to live on the database host and superuser rights.
--
--   \copy raw.online_retail_raw (invoice, stock_code, description, quantity, invoice_date, price, customer_id, country, source_sheet, source_row_id) FROM 'data/online_retail_II.csv' WITH (FORMAT csv, HEADER true, NULL '')
--
-- Expected result: COPY 1067371
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Indexes
-- ----------------------------------------------------------------------------
-- Created AFTER the bulk load: building them beforehand slows COPY down
-- considerably and yields a more fragmented index.
--
--   psql -d retail_analytics -f schema/03_indexes.sql
-- ----------------------------------------------------------------------------
