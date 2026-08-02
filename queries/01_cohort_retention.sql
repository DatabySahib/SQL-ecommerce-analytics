-- ============================================================================
-- 01_cohort_retention.sql
-- Monthly Cohort Retention Analysis
-- Target: PostgreSQL 13+   |   Depends on: schema/02_clean_views.sql
--
-- BUSINESS QUESTION
--   Of the customers we acquired in a given month, how many are still buying
--   one, three, six months later -- and is our retention improving over time?
--
-- WHY IT MATTERS
--   Headline revenue hides the difference between a healthy business and a
--   leaky bucket. Two months can post identical sales while one is compounding
--   a loyal base and the other is burning through one-time buyers. Cohort
--   retention separates the two, and it is the single most reliable early
--   indicator of whether acquisition spend is paying back.
--
-- METHOD
--   1. Assign every customer to the month of their FIRST purchase (the cohort).
--   2. Record every month in which they were subsequently active.
--   3. Express activity as a month offset from acquisition (M0, M1, M2 ...).
--   4. Divide active customers at each offset by the cohort's original size.
--
-- KEY METRICS
--   cohort_size        customers acquired in that month
--   retention_pct      % of the cohort active at offset N
--   revenue_retention_pct  % of the cohort's M0 revenue earned at offset N
--                          (can exceed 100% -- survivors often spend more)
--
-- NOTE ON THE FINAL COHORT
--   The dataset ends 2011-12-09. Late cohorts have had almost no time to come
--   back, so their retention curve is truncated rather than genuinely bad.
--   Query 4 flags how many months of observation each cohort actually has.
-- ============================================================================


-- ============================================================================
-- QUERY 1  |  Retention curve in long format
-- ----------------------------------------------------------------------------
-- One row per (cohort, month offset). This is the tidy shape you would feed to
-- a BI tool or a heatmap. LAG() adds the month-over-month drop so the steepest
-- part of the curve is visible without post-processing.
-- ============================================================================
WITH monthly_activity AS (
    -- DISTINCT collapses many invoices in a month down to "was active".
    SELECT DISTINCT
        customer_id,
        invoice_month AS activity_month
    FROM analytics.mv_sales_clean
),
cohort_activity AS (
    SELECT
        p.cohort_month,
        a.activity_month,
        a.customer_id,
        -- Whole months between acquisition and activity. Computed from the year
        -- and month parts rather than dividing a day count, which would drift
        -- across months of unequal length.
        (   (DATE_PART('year',  a.activity_month) - DATE_PART('year',  p.cohort_month)) * 12
          + (DATE_PART('month', a.activity_month) - DATE_PART('month', p.cohort_month))
        )::int AS month_offset
    FROM analytics.v_customer_profile AS p
    INNER JOIN monthly_activity AS a
            ON a.customer_id = p.customer_id
),
cohort_sizes AS (
    SELECT
        cohort_month,
        COUNT(DISTINCT customer_id) AS cohort_size
    FROM cohort_activity
    WHERE month_offset = 0          -- everyone is active in their own first month
    GROUP BY cohort_month
),
retention AS (
    SELECT
        cohort_month,
        month_offset,
        COUNT(DISTINCT customer_id) AS active_customers
    FROM cohort_activity
    GROUP BY cohort_month, month_offset
)
SELECT
    r.cohort_month,
    s.cohort_size,
    r.month_offset,
    r.active_customers,
    ROUND(100.0 * r.active_customers / s.cohort_size, 2) AS retention_pct,
    -- Change in retention versus the previous offset for the same cohort:
    -- where the curve actually breaks.
    ROUND(
        100.0 * r.active_customers / s.cohort_size
      - LAG(100.0 * r.active_customers / s.cohort_size)
            OVER (PARTITION BY r.cohort_month ORDER BY r.month_offset),
    2) AS retention_change_pp
FROM retention AS r
INNER JOIN cohort_sizes AS s
        ON s.cohort_month = r.cohort_month
ORDER BY r.cohort_month, r.month_offset;


-- ============================================================================
-- QUERY 2  |  Classic retention triangle (pivoted, M0 - M12)
-- ----------------------------------------------------------------------------
-- The same data reshaped into the triangular matrix analysts expect to read at
-- a glance. FILTER is the PostgreSQL-idiomatic pivot -- clearer and faster than
-- a stack of CASE expressions inside COUNT(DISTINCT ...).
-- ============================================================================
WITH monthly_activity AS (
    SELECT DISTINCT customer_id, invoice_month AS activity_month
    FROM analytics.mv_sales_clean
),
cohort_activity AS (
    SELECT
        p.cohort_month,
        a.customer_id,
        (   (DATE_PART('year',  a.activity_month) - DATE_PART('year',  p.cohort_month)) * 12
          + (DATE_PART('month', a.activity_month) - DATE_PART('month', p.cohort_month))
        )::int AS month_offset
    FROM analytics.v_customer_profile AS p
    INNER JOIN monthly_activity AS a
            ON a.customer_id = p.customer_id
),
matrix AS (
    SELECT
        ca.cohort_month,
        COUNT(DISTINCT ca.customer_id) FILTER (WHERE ca.month_offset = 0)  AS m00,
        COUNT(DISTINCT ca.customer_id) FILTER (WHERE ca.month_offset = 1)  AS m01,
        COUNT(DISTINCT ca.customer_id) FILTER (WHERE ca.month_offset = 2)  AS m02,
        COUNT(DISTINCT ca.customer_id) FILTER (WHERE ca.month_offset = 3)  AS m03,
        COUNT(DISTINCT ca.customer_id) FILTER (WHERE ca.month_offset = 6)  AS m06,
        COUNT(DISTINCT ca.customer_id) FILTER (WHERE ca.month_offset = 9)  AS m09,
        COUNT(DISTINCT ca.customer_id) FILTER (WHERE ca.month_offset = 12) AS m12,
        -- How many whole months of history this cohort actually has. Beyond
        -- this point the cell is UNOBSERVABLE, not zero.
        (   (DATE_PART('year',  MAX(s.last_month)) - DATE_PART('year',  ca.cohort_month)) * 12
          + (DATE_PART('month', MAX(s.last_month)) - DATE_PART('month', ca.cohort_month))
        )::int AS months_observed
    FROM cohort_activity AS ca
    CROSS JOIN (
        SELECT DATE_TRUNC('month', last_transaction_at)::date AS last_month
        FROM analytics.v_analysis_snapshot
    ) AS s
    GROUP BY ca.cohort_month
)
SELECT
    cohort_month,
    m00 AS cohort_size,
    months_observed,
    -- A cohort acquired two months before the data ends has no M3, M6 or M12.
    -- Returning 0.0 there would read as "nobody came back" when the truth is
    -- "it has not happened yet" -- the single most common way a retention
    -- triangle misleads. NULL renders as blank and cannot be averaged by
    -- accident.
    CASE WHEN months_observed >=  1 THEN ROUND(100.0 * m01 / NULLIF(m00, 0), 1) END AS "M1_%",
    CASE WHEN months_observed >=  2 THEN ROUND(100.0 * m02 / NULLIF(m00, 0), 1) END AS "M2_%",
    CASE WHEN months_observed >=  3 THEN ROUND(100.0 * m03 / NULLIF(m00, 0), 1) END AS "M3_%",
    CASE WHEN months_observed >=  6 THEN ROUND(100.0 * m06 / NULLIF(m00, 0), 1) END AS "M6_%",
    CASE WHEN months_observed >=  9 THEN ROUND(100.0 * m09 / NULLIF(m00, 0), 1) END AS "M9_%",
    CASE WHEN months_observed >= 12 THEN ROUND(100.0 * m12 / NULLIF(m00, 0), 1) END AS "M12_%"
FROM matrix
ORDER BY cohort_month;


-- ============================================================================
-- QUERY 3  |  Revenue retention
-- ----------------------------------------------------------------------------
-- Customer retention counts heads; revenue retention counts pounds. A cohort
-- can shed 70% of its members and still grow in value if the survivors expand
-- their spend -- the signature of a business with a strong core. Values above
-- 100% mean net revenue expansion.
-- ============================================================================
WITH cohort_revenue AS (
    SELECT
        p.cohort_month,
        (   (DATE_PART('year',  s.invoice_month) - DATE_PART('year',  p.cohort_month)) * 12
          + (DATE_PART('month', s.invoice_month) - DATE_PART('month', p.cohort_month))
        )::int                       AS month_offset,
        SUM(s.line_revenue)          AS revenue,
        COUNT(DISTINCT s.customer_id) AS active_customers
    FROM analytics.mv_sales_clean AS s
    INNER JOIN analytics.v_customer_profile AS p
            ON p.customer_id = s.customer_id
    GROUP BY p.cohort_month, 2
)
SELECT
    cohort_month,
    month_offset,
    active_customers,
    ROUND(revenue, 2) AS revenue,
    -- FIRST_VALUE pins each row to its own cohort's month-0 revenue, giving a
    -- like-for-like base without a self-join.
    ROUND(
        100.0 * revenue
        / NULLIF(FIRST_VALUE(revenue) OVER (
              PARTITION BY cohort_month ORDER BY month_offset
          ), 0),
    1) AS revenue_retention_pct,
    ROUND(revenue / NULLIF(active_customers, 0), 2) AS revenue_per_active_customer
FROM cohort_revenue
ORDER BY cohort_month, month_offset;


-- ============================================================================
-- QUERY 4  |  Cohort scorecard
-- ----------------------------------------------------------------------------
-- One row per cohort summarising quality: how many were acquired, what share
-- ever came back, and how much each acquired customer has been worth to date.
-- `months_observed` is the honesty column -- it tells you which cohorts simply
-- have not had time to mature.
-- ============================================================================
WITH snapshot AS (
    SELECT snapshot_date FROM analytics.v_analysis_snapshot
),
cohort_base AS (
    SELECT
        p.cohort_month,
        COUNT(*)                                              AS cohort_size,
        COUNT(*) FILTER (WHERE p.total_orders > 1)            AS repeat_customers,
        SUM(p.lifetime_revenue)                               AS cohort_lifetime_revenue,
        AVG(p.total_orders)                                   AS avg_orders_per_customer
    FROM analytics.v_customer_profile AS p
    GROUP BY p.cohort_month
)
SELECT
    c.cohort_month,
    c.cohort_size,
    c.repeat_customers,
    ROUND(100.0 * c.repeat_customers / c.cohort_size, 1) AS repeat_rate_pct,
    ROUND(c.avg_orders_per_customer, 2)                  AS avg_orders_per_customer,
    ROUND(c.cohort_lifetime_revenue, 2)                  AS cohort_lifetime_revenue,
    ROUND(c.cohort_lifetime_revenue / c.cohort_size, 2)  AS revenue_per_acquired_customer,
    (   (DATE_PART('year',  s.snapshot_date) - DATE_PART('year',  c.cohort_month)) * 12
      + (DATE_PART('month', s.snapshot_date) - DATE_PART('month', c.cohort_month))
    )::int AS months_observed
FROM cohort_base AS c
CROSS JOIN snapshot AS s
ORDER BY c.cohort_month;
