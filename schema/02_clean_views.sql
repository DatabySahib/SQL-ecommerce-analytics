-- ============================================================================
-- 02_clean_views.sql
-- Online Retail II - modelled / analysis-ready layer
-- Target: PostgreSQL 13+
--
-- Turns the permissive landing table into a trustworthy fact table plus the
-- customer-grain helpers every downstream query builds on.
--
--   raw.online_retail_raw                (1,067,371 rows, verbatim)
--        |
--        +-- v_transactions_deduped      removes the cross-worksheet overlap
--             |
--             +-- v_stock_code_classification   product vs. service codes
--             +-- v_excluded_transactions       audit trail of what was dropped
--             +-- mv_sales_clean          <-- THE analysis-ready fact table
--                   |
--                   +-- v_orders          one row per invoice
--                   +-- v_customer_profile one row per customer
--                   +-- v_analysis_snapshot the "as of" date for the dataset
--
-- Run:  psql -d retail_analytics -f schema/02_clean_views.sql
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. Cross-worksheet de-duplication
-- ----------------------------------------------------------------------------
-- The workbook ships two worksheets whose date ranges OVERLAP:
--
--     Year 2009-2010   2009-12-01 07:45  ->  2010-12-09 20:01
--     Year 2010-2011   2010-12-01 08:26  ->  2011-12-09 12:50
--                      ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ 22,523 rows
--                                                             duplicated
--
-- Every row in 'Year 2009-2010' dated on/after 2010-12-01 08:26 also appears in
-- 'Year 2010-2011', with identical multiplicity. Concatenating the sheets
-- naively double-counts that window -- roughly 2x revenue for the first nine
-- days of December 2010, which silently corrupts cohort, CLV and churn output.
--
-- The fix is data-driven rather than a hard-coded cut-off date:
--
--   Step 1  Number the identical rows WITHIN each worksheet. A genuine order
--           can legitimately list the same product twice at the same second and
--           price, so we must preserve that multiplicity rather than collapse
--           it with DISTINCT.
--   Step 2  Number those (row, occurrence) pairs ACROSS worksheets and keep the
--           first. A pair seen in both sheets survives exactly once; a pair
--           unique to one sheet is untouched.
--
-- Note PARTITION BY treats NULLs as equal, so rows with a NULL customer_id or
-- description de-duplicate correctly without COALESCE gymnastics.
-- ============================================================================
CREATE OR REPLACE VIEW analytics.v_transactions_deduped AS
WITH occurrence_ranked AS (
    SELECT
        r.invoice,
        r.stock_code,
        r.description,
        r.quantity,
        r.invoice_date,
        r.price,
        r.customer_id,
        r.country,
        r.source_sheet,
        r.source_row_id,
        ROW_NUMBER() OVER (
            PARTITION BY r.source_sheet, r.invoice, r.stock_code, r.quantity,
                         r.invoice_date, r.price, r.customer_id, r.country
            ORDER BY r.source_row_id
        ) AS occurrence_no
    FROM raw.online_retail_raw AS r
),
cross_sheet_ranked AS (
    SELECT
        o.*,
        ROW_NUMBER() OVER (
            PARTITION BY o.invoice, o.stock_code, o.quantity, o.invoice_date,
                         o.price, o.customer_id, o.country, o.occurrence_no
            ORDER BY o.source_sheet, o.source_row_id
        ) AS sheet_rank
    FROM occurrence_ranked AS o
)
SELECT
    invoice,
    stock_code,
    description,
    quantity,
    invoice_date,
    price,
    customer_id,
    country,
    source_sheet,
    source_row_id
FROM cross_sheet_ranked
WHERE sheet_rank = 1;

COMMENT ON VIEW analytics.v_transactions_deduped IS
    'Landing table with the 22,523 rows duplicated across the two worksheets '
    'removed. Still contains cancellations, returns and orphan rows.';


-- ============================================================================
-- 2. Stock code classification
-- ----------------------------------------------------------------------------
-- Not every line on an invoice is merchandise. The source mixes real products
-- with postage, bank charges, manual adjustments, bad-debt write-offs and
-- Amazon marketplace fees. Leaving these in inflates "revenue" and pollutes
-- basket metrics; silently dropping them with an unexplained WHERE clause is
-- worse. This view makes the rule explicit and auditable -- you can query it to
-- see exactly what was classified as what, and why.
--
-- Real product codes follow a 5-digit pattern with an optional letter suffix:
--   85048, 79323P, 84406B, 85123A, 22423
-- Anything else is an operational/service line.
-- ============================================================================
CREATE OR REPLACE VIEW analytics.v_stock_code_classification AS
SELECT
    stock_code,
    CASE
        WHEN stock_code ~ '^[0-9]{5}[A-Za-z]*$' THEN 'product'
        ELSE 'service'
    END AS code_class,
    CASE
        WHEN stock_code ~ '^[0-9]{5}[A-Za-z]*$'      THEN 'Standard product code'
        WHEN upper(stock_code) IN ('POST', 'DOT', 'C2', 'C3')
                                                     THEN 'Postage / carriage'
        WHEN upper(stock_code) = 'M'                 THEN 'Manual adjustment'
        WHEN upper(stock_code) LIKE 'ADJUST%'        THEN 'Stock-level adjustment'
        WHEN upper(stock_code) = 'D'                 THEN 'Discount'
        WHEN upper(stock_code) = 'S'                 THEN 'Samples'
        WHEN upper(stock_code) = 'B'                 THEN 'Bad debt adjustment'
        WHEN upper(stock_code) = 'BANK CHARGES'      THEN 'Bank charges'
        WHEN upper(stock_code) = 'AMAZONFEE'         THEN 'Amazon marketplace fee'
        WHEN upper(stock_code) = 'CRUK'              THEN 'Charity donation'
        WHEN upper(stock_code) = 'PADS'              THEN 'Packaging'
        WHEN upper(stock_code) LIKE 'GIFT%'
          OR lower(stock_code) LIKE 'gift[_]%' ESCAPE '['
                                                     THEN 'Gift voucher'
        WHEN upper(stock_code) LIKE 'DCGS%'          THEN 'Discount gift set / non-standard SKU'
        ELSE 'Unrecognised non-product code'
    END AS classification_reason
FROM (
    SELECT DISTINCT stock_code
    FROM analytics.v_transactions_deduped
    WHERE stock_code IS NOT NULL
) AS codes;

COMMENT ON VIEW analytics.v_stock_code_classification IS
    'One row per distinct stock code, labelled product vs. service with a '
    'human-readable reason. Join target for the cleaning filter; query it '
    'directly to audit which codes were excluded from revenue.';


-- ============================================================================
-- 3. THE analysis-ready fact table
-- ----------------------------------------------------------------------------
-- Exclusion rules, all of which are required by the downstream analytics:
--
--   customer_id IS NOT NULL   Cohort/RFM/CLV/churn are all customer-grain. An
--                             unattributed sale cannot be assigned to anyone.
--   invoice NOT LIKE 'C%'     Cancellations are negative mirror images of an
--                             earlier sale; counting them as orders would
--                             corrupt frequency and recency.
--   quantity > 0              Returns and write-offs.
--   price > 0                 Freebies, zero-value adjustments and the handful
--                             of negative-price bad-debt rows.
--   code_class = 'product'    Postage, fees and manual adjustments are not
--                             merchandise revenue.
--
-- MATERIALIZED because ~800k rows feed four analytical queries that each scan
-- it several times; materialising once and indexing it (03_indexes.sql) turns
-- repeated sequential scans into index scans. Refresh with:
--
--     REFRESH MATERIALIZED VIEW analytics.mv_sales_clean;
-- ============================================================================
DROP MATERIALIZED VIEW IF EXISTS analytics.mv_sales_clean CASCADE;

CREATE MATERIALIZED VIEW analytics.mv_sales_clean AS
SELECT
    t.invoice,
    t.stock_code,
    t.description,
    t.quantity,
    t.invoice_date,
    t.invoice_date::date                        AS invoice_day,
    DATE_TRUNC('month', t.invoice_date)::date   AS invoice_month,
    t.price,
    ROUND(t.quantity * t.price, 2)              AS line_revenue,
    t.customer_id,
    t.country,
    -- Lineage, carried through deliberately. (source_sheet, source_row_id) is
    -- the only genuine unique key available: the business columns are NOT
    -- unique, because an invoice can legitimately list the same product twice
    -- at the same timestamp, quantity and price. 03_indexes.sql relies on this
    -- pair for the UNIQUE index that REFRESH ... CONCURRENTLY requires.
    t.source_sheet,
    t.source_row_id
FROM analytics.v_transactions_deduped AS t
INNER JOIN analytics.v_stock_code_classification AS c
        ON c.stock_code = t.stock_code
WHERE t.customer_id IS NOT NULL
  AND t.invoice NOT LIKE 'C%'
  AND t.quantity > 0
  AND t.price    > 0
  AND c.code_class = 'product';

COMMENT ON MATERIALIZED VIEW analytics.mv_sales_clean IS
    'Analysis-ready sales fact at invoice-line grain. Registered customers, '
    'completed orders, positive quantity and price, merchandise only. This is '
    'the single source of truth for every query in queries/.';


-- ============================================================================
-- 4. Audit trail: what did we drop, and what was it worth?
-- ----------------------------------------------------------------------------
-- A cleaning layer you cannot interrogate is a liability. This view reports
-- every excluded row with the FIRST rule it violated, so the exclusions
-- reconcile exactly against the de-duplicated row count.
-- ============================================================================
CREATE OR REPLACE VIEW analytics.v_excluded_transactions AS
SELECT
    t.invoice,
    t.stock_code,
    t.quantity,
    t.invoice_date,
    t.price,
    t.customer_id,
    t.country,
    ROUND(t.quantity * t.price, 2) AS line_value,
    CASE
        WHEN t.customer_id IS NULL      THEN '1. Missing customer ID'
        WHEN t.invoice LIKE 'C%'        THEN '2. Cancelled order'
        WHEN t.quantity <= 0            THEN '3. Non-positive quantity (return/write-off)'
        WHEN t.price    <= 0            THEN '4. Non-positive price (freebie/adjustment)'
        WHEN c.code_class <> 'product'  THEN '5. Non-product line: ' || c.classification_reason
    END AS exclusion_reason
FROM analytics.v_transactions_deduped AS t
LEFT JOIN analytics.v_stock_code_classification AS c
       ON c.stock_code = t.stock_code
WHERE t.customer_id IS NULL
   OR t.invoice LIKE 'C%'
   OR t.quantity <= 0
   OR t.price    <= 0
   OR c.code_class IS DISTINCT FROM 'product';

COMMENT ON VIEW analytics.v_excluded_transactions IS
    'Every row removed by the cleaning layer, tagged with the first rule it '
    'violated. Use for data-quality reporting and reconciliation.';


-- ============================================================================
-- 5. Analysis snapshot date
-- ----------------------------------------------------------------------------
-- The dataset ends 2011-12-09. Anchoring recency/churn to CURRENT_DATE would
-- report every customer as ~14 years dormant and make the analysis worthless.
-- Every downstream query anchors to this view instead, so the results are
-- reproducible today and in five years' time.
--
-- The +1 day convention means the most recent purchase scores recency = 1 day
-- rather than 0, which keeps ratio-based metrics free of divide-by-zero.
-- ============================================================================
CREATE OR REPLACE VIEW analytics.v_analysis_snapshot AS
SELECT
    MAX(invoice_date)                        AS last_transaction_at,
    (MAX(invoice_date)::date + INTERVAL '1 day')::date AS snapshot_date,
    MIN(invoice_date)                        AS first_transaction_at,
    COUNT(*)                                 AS clean_line_items,
    COUNT(DISTINCT invoice)                  AS clean_orders,
    COUNT(DISTINCT customer_id)              AS clean_customers
FROM analytics.mv_sales_clean;

COMMENT ON VIEW analytics.v_analysis_snapshot IS
    'Single-row view defining the "as of" date for all recency-based analysis. '
    'Anchored to the data, never to CURRENT_DATE, so results are reproducible.';


-- ============================================================================
-- 6. Order grain (one row per invoice)
-- ----------------------------------------------------------------------------
-- An invoice spans many lines. Frequency, average order value and the
-- inter-purchase gaps in 03_churn_detection.sql are all order-grain concepts,
-- so collapsing to this grain once avoids repeating the aggregation four times.
-- ============================================================================
CREATE OR REPLACE VIEW analytics.v_orders AS
SELECT
    s.invoice,
    s.customer_id,
    MIN(s.invoice_date)                 AS ordered_at,
    MIN(s.invoice_date)::date           AS order_date,
    DATE_TRUNC('month', MIN(s.invoice_date))::date AS order_month,
    MIN(s.country)                      AS country,
    COUNT(*)                            AS line_items,
    SUM(s.quantity)                     AS total_units,
    ROUND(SUM(s.line_revenue), 2)       AS order_value
FROM analytics.mv_sales_clean AS s
GROUP BY s.invoice, s.customer_id;

COMMENT ON VIEW analytics.v_orders IS
    'Invoice-grain view: one row per completed order with its value and size.';


-- ============================================================================
-- 7. Customer grain (one row per customer)
-- ----------------------------------------------------------------------------
-- The shared spine for cohort, RFM, churn and CLV. Computing first/last
-- purchase and lifetime totals once here keeps the analytical queries focused
-- on their actual logic rather than on re-deriving the same aggregates.
-- ============================================================================
CREATE OR REPLACE VIEW analytics.v_customer_profile AS
SELECT
    o.customer_id,
    MIN(o.country)                                   AS country,
    MIN(o.order_date)                                AS first_purchase_date,
    MAX(o.order_date)                                AS last_purchase_date,
    DATE_TRUNC('month', MIN(o.ordered_at))::date     AS cohort_month,
    COUNT(*)                                         AS total_orders,
    ROUND(SUM(o.order_value), 2)                     AS lifetime_revenue,
    ROUND(AVG(o.order_value), 2)                     AS avg_order_value,
    SUM(o.total_units)                               AS lifetime_units,
    (MAX(o.order_date) - MIN(o.order_date))          AS customer_tenure_days
FROM analytics.v_orders AS o
GROUP BY o.customer_id;

COMMENT ON VIEW analytics.v_customer_profile IS
    'Customer-grain spine: acquisition cohort, order count, lifetime revenue '
    'and tenure. Shared by all four analytical queries.';

COMMIT;
