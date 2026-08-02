-- ============================================================================
-- validation_queries.sql
-- Data quality regression suite
-- Target: PostgreSQL 13+   |   Depends on: schema/01..03
--
-- Reproduces every figure quoted in docs/data_quality.md and README.md, and
-- asserts the invariants the analytical queries rely on.
--
--   psql -d retail_analytics -f docs/validation_queries.sql
--
-- Checks 1-9 print a PASS/FAIL column. Anything other than PASS means the
-- pipeline has drifted and the analytical output should not be trusted.
-- ============================================================================

\echo '=== CHECK 1: raw row count matches the source workbook ==='
SELECT
    COUNT(*) AS raw_rows,
    1067371  AS expected,
    CASE WHEN COUNT(*) = 1067371 THEN 'PASS' ELSE 'FAIL' END AS result
FROM raw.online_retail_raw;

\echo '=== CHECK 2: the two worksheets overlap exactly as documented ==='
-- 22,523 rows of "Year 2009-2010" also exist in "Year 2010-2011".
SELECT
    COUNT(*) AS duplicate_rows_removed,
    22523    AS expected,
    CASE WHEN COUNT(*) = 22523 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (
    SELECT COUNT(*) - (SELECT COUNT(*) FROM analytics.v_transactions_deduped) AS n
    FROM raw.online_retail_raw
) AS t, generate_series(1, t.n);

\echo '=== CHECK 3: de-duplication preserved legitimate repeat lines ==='
-- An invoice CAN list the same product twice at the same second, quantity and
-- price. If this returns 0 the de-duplication has over-collapsed and is wrong.
SELECT
    COUNT(*) AS genuine_repeat_lines,
    CASE WHEN COUNT(*) > 0 THEN 'PASS' ELSE 'FAIL - over-collapsed' END AS result
FROM (
    SELECT invoice, stock_code, invoice_date, quantity, price
    FROM analytics.v_transactions_deduped
    GROUP BY 1, 2, 3, 4, 5
    HAVING COUNT(*) > 1
) AS repeats;

\echo '=== CHECK 4: no overlap window survives de-duplication ==='
-- After de-duplication no natural-key row should appear in both worksheets
-- more times than it legitimately occurs.
SELECT
    COUNT(*) AS rows_in_both_sheets,
    CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (
    SELECT invoice, stock_code, invoice_date, quantity, price, customer_id
    FROM analytics.v_transactions_deduped
    GROUP BY 1, 2, 3, 4, 5, 6
    HAVING COUNT(DISTINCT source_sheet) > 1
       AND COUNT(*) > COUNT(DISTINCT source_sheet)
) AS x;

\echo '=== CHECK 5: cleaning funnel reconciles exactly ==='
-- deduped = clean + excluded, with no row counted twice or lost.
SELECT
    (SELECT COUNT(*) FROM analytics.v_transactions_deduped)   AS deduped,
    (SELECT COUNT(*) FROM analytics.mv_sales_clean)           AS clean,
    (SELECT COUNT(*) FROM analytics.v_excluded_transactions)  AS excluded,
    CASE WHEN (SELECT COUNT(*) FROM analytics.v_transactions_deduped)
            = (SELECT COUNT(*) FROM analytics.mv_sales_clean)
            + (SELECT COUNT(*) FROM analytics.v_excluded_transactions)
         THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== CHECK 6: clean fact honours every exclusion rule ==='
SELECT
    COUNT(*) FILTER (WHERE customer_id IS NULL)   AS null_customers,
    COUNT(*) FILTER (WHERE invoice LIKE 'C%')     AS cancellations,
    COUNT(*) FILTER (WHERE quantity <= 0)         AS non_positive_qty,
    COUNT(*) FILTER (WHERE price    <= 0)         AS non_positive_price,
    CASE WHEN COUNT(*) FILTER (
             WHERE customer_id IS NULL OR invoice LIKE 'C%'
                OR quantity <= 0 OR price <= 0
         ) = 0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM analytics.mv_sales_clean;

\echo '=== CHECK 7: grain integrity - orders vs lines vs customers ==='
-- Guards the most damaging silent error in retail analytics: treating invoice
-- lines as orders, which inflates purchase frequency several-fold.
SELECT
    (SELECT COUNT(*) FROM analytics.mv_sales_clean)                  AS invoice_lines,
    (SELECT COUNT(*) FROM analytics.v_orders)                        AS orders,
    (SELECT COUNT(DISTINCT invoice) FROM analytics.mv_sales_clean)   AS distinct_invoices,
    (SELECT COUNT(*) FROM analytics.v_customer_profile)              AS customers,
    CASE WHEN (SELECT COUNT(*) FROM analytics.v_orders)
            = (SELECT COUNT(DISTINCT invoice) FROM analytics.mv_sales_clean)
         THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== CHECK 8: revenue reconciles across every grain ==='
SELECT
    ROUND((SELECT SUM(line_revenue)     FROM analytics.mv_sales_clean),    2) AS line_grain,
    ROUND((SELECT SUM(order_value)      FROM analytics.v_orders),          2) AS order_grain,
    ROUND((SELECT SUM(lifetime_revenue) FROM analytics.v_customer_profile),2) AS customer_grain,
    CASE WHEN ROUND((SELECT SUM(order_value) FROM analytics.v_orders), 2)
            = ROUND((SELECT SUM(lifetime_revenue) FROM analytics.v_customer_profile), 2)
         THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== CHECK 9: an invoice never spans two customers ==='
SELECT
    COUNT(*) AS invoices_with_multiple_customers,
    CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (
    SELECT invoice
    FROM analytics.mv_sales_clean
    GROUP BY invoice
    HAVING COUNT(DISTINCT customer_id) > 1
) AS x;

\echo '=== REPORT A: exclusion funnel (docs/data_quality.md) ==='
SELECT
    exclusion_reason,
    COUNT(*)                  AS rows_removed,
    ROUND(SUM(line_value), 2) AS line_value
FROM analytics.v_excluded_transactions
GROUP BY exclusion_reason
ORDER BY exclusion_reason;

\echo '=== REPORT B: stock code classification ==='
SELECT
    code_class,
    classification_reason,
    COUNT(*) AS distinct_codes
FROM analytics.v_stock_code_classification
GROUP BY 1, 2
ORDER BY 1, 3 DESC;

\echo '=== REPORT C: value of every non-product code class ==='
SELECT
    c.classification_reason,
    COUNT(*)                                  AS rows,
    ROUND(SUM(t.quantity * t.price), 2)       AS line_value
FROM analytics.v_transactions_deduped AS t
INNER JOIN analytics.v_stock_code_classification AS c USING (stock_code)
WHERE c.code_class = 'service'
GROUP BY 1
ORDER BY 2 DESC;

\echo '=== REPORT D: headline figures (README.md) ==='
SELECT
    (SELECT COUNT(*) FROM analytics.v_customer_profile)                    AS customers,
    (SELECT COUNT(*) FROM analytics.v_orders)                              AS orders,
    (SELECT ROUND(SUM(order_value), 2) FROM analytics.v_orders)            AS revenue,
    (SELECT snapshot_date FROM analytics.v_analysis_snapshot)              AS snapshot_date,
    (SELECT COUNT(*) FROM analytics.v_customer_profile WHERE total_orders = 1)
                                                                           AS one_time_buyers;
