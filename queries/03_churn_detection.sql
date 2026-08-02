-- ============================================================================
-- 03_churn_detection.sql
-- Customer Churn Detection and Purchase-Interval Analysis
-- Target: PostgreSQL 13+   |   Depends on: schema/02_clean_views.sql
--
-- BUSINESS QUESTION
--   Who has stopped buying, who is about to, and how much revenue is exposed?
--
-- WHY IT MATTERS
--   In a non-contractual retail business nobody cancels -- they just quietly
--   stop coming back. Churn has to be inferred from silence. The trap is
--   applying one global rule to everyone: a customer who orders weekly and has
--   been quiet for 60 days is in trouble, while a customer who orders twice a
--   year is behaving perfectly normally. This script reports both the simple
--   fixed-window definition the business asked for AND a per-customer
--   behavioural definition that adapts to each buying rhythm.
--
-- METHOD
--   LAG()  over each customer's orders yields the gap between consecutive
--          purchases -- their natural buying cadence.
--   LEAD() confirms whether an order was ever followed by another, which is
--          what makes the "last order before going silent" detectable.
--   The per-customer average gap then becomes a personalised expectation, and
--   days_since_last / avg_gap gives an "overdue ratio": 1.0 means exactly due,
--   3.0 means three times overdue.
--
-- KEY METRICS
--   days_since_last_purchase   recency at the snapshot date
--   avg_days_between_orders    personal cadence (NULL for one-time buyers)
--   churn_status               Active / At Risk / Churned  (90-day rule)
--   overdue_ratio              behavioural churn signal
--   revenue_at_risk            lifetime revenue sitting in churned accounts
--
-- CHURN THRESHOLD
--   >90 days inactive = churned, per the brief. Query 4 tests how sensitive the
--   headline churn rate is to that choice, because 90 days is a convention, not
--   a fact.
-- ============================================================================


-- ============================================================================
-- QUERY 1  |  Purchase intervals per order
-- ----------------------------------------------------------------------------
-- The raw material: every order with the gap since the previous one and the
-- gap until the next. Ordered so a single customer's history reads top to
-- bottom. Restricted to multi-order customers, since gaps are undefined for
-- someone who has only ever bought once.
-- ============================================================================
WITH order_sequence AS (
    SELECT
        o.customer_id,
        o.invoice,
        o.order_date,
        o.order_value,
        ROW_NUMBER() OVER (PARTITION BY o.customer_id ORDER BY o.ordered_at) AS order_seq,
        LAG(o.order_date)  OVER (PARTITION BY o.customer_id ORDER BY o.ordered_at) AS prev_order_date,
        LEAD(o.order_date) OVER (PARTITION BY o.customer_id ORDER BY o.ordered_at) AS next_order_date,
        COUNT(*)           OVER (PARTITION BY o.customer_id)                       AS total_orders
    FROM analytics.v_orders AS o
)
SELECT
    customer_id,
    order_seq,
    invoice,
    order_date,
    order_value,
    prev_order_date,
    (order_date - prev_order_date) AS days_since_prev_order,
    next_order_date,
    (next_order_date - order_date) AS days_until_next_order,
    -- The order after which the customer went quiet for good.
    CASE WHEN next_order_date IS NULL THEN TRUE ELSE FALSE END AS is_final_order
FROM order_sequence
WHERE total_orders > 1
ORDER BY customer_id, order_seq;


-- ============================================================================
-- QUERY 2  |  Customer churn scorecard
-- ----------------------------------------------------------------------------
-- One row per customer combining the fixed 90-day rule with the behavioural
-- overdue ratio. In practice the two disagree in exactly the interesting cases:
-- a high-cadence customer flagged "Active" at 80 days who is already 4x overdue
-- is a more urgent save than a dormant annual buyer at 100 days.
-- ============================================================================
WITH order_gaps AS (
    SELECT
        o.customer_id,
        o.order_date,
        o.order_value,
        (o.order_date - LAG(o.order_date) OVER (
             PARTITION BY o.customer_id ORDER BY o.ordered_at
         )) AS days_since_prev_order
    FROM analytics.v_orders AS o
),
customer_cadence AS (
    SELECT
        customer_id,
        COUNT(*)                                AS total_orders,
        SUM(order_value)                        AS lifetime_revenue,
        MIN(order_date)                         AS first_purchase_date,
        MAX(order_date)                         AS last_purchase_date,
        -- AVG ignores the NULL produced by LAG on the first order, which is
        -- exactly what we want: n orders give n-1 gaps.
        AVG(days_since_prev_order)              AS avg_days_between_orders,
        MAX(days_since_prev_order)              AS max_days_between_orders,
        STDDEV_SAMP(days_since_prev_order)      AS stddev_days_between_orders
    FROM order_gaps
    GROUP BY customer_id
),
churn_flags AS (
    SELECT
        c.*,
        (snap.snapshot_date - c.last_purchase_date)::int AS days_since_last_purchase,
        (c.last_purchase_date - c.first_purchase_date)   AS tenure_days
    FROM customer_cadence AS c
    CROSS JOIN analytics.v_analysis_snapshot AS snap
)
SELECT
    customer_id,
    total_orders,
    ROUND(lifetime_revenue, 2)                       AS lifetime_revenue,
    first_purchase_date,
    last_purchase_date,
    days_since_last_purchase,
    tenure_days,
    ROUND(avg_days_between_orders, 1)                AS avg_days_between_orders,
    ROUND(stddev_days_between_orders::numeric, 1)    AS stddev_days_between_orders,
    -- Fixed-window definition requested by the business.
    CASE
        WHEN days_since_last_purchase >  90 THEN 'Churned'
        WHEN days_since_last_purchase >  60 THEN 'At Risk'
        WHEN days_since_last_purchase >  30 THEN 'Cooling'
        ELSE                                     'Active'
    END AS churn_status,
    -- Behavioural definition: overdue relative to this customer's own cadence.
    ROUND(
        days_since_last_purchase / NULLIF(avg_days_between_orders, 0),
    2) AS overdue_ratio,
    CASE
        WHEN total_orders = 1                          THEN 'One-time buyer (no cadence)'
        WHEN days_since_last_purchase
             / NULLIF(avg_days_between_orders, 0) >= 3 THEN 'Severely overdue'
        WHEN days_since_last_purchase
             / NULLIF(avg_days_between_orders, 0) >= 2 THEN 'Overdue'
        WHEN days_since_last_purchase
             / NULLIF(avg_days_between_orders, 0) >= 1 THEN 'Due now'
        ELSE                                                'On schedule'
    END AS behavioural_status
FROM churn_flags
ORDER BY lifetime_revenue DESC;


-- ============================================================================
-- QUERY 3  |  Churn summary and revenue at risk
-- ----------------------------------------------------------------------------
-- Converts the per-customer detail into the number a leadership team acts on:
-- how much lifetime revenue is sitting in accounts that have gone quiet.
-- ============================================================================
WITH customer_recency AS (
    SELECT
        p.customer_id,
        p.total_orders,
        p.lifetime_revenue,
        (snap.snapshot_date - p.last_purchase_date)::int AS days_since_last_purchase
    FROM analytics.v_customer_profile AS p
    CROSS JOIN analytics.v_analysis_snapshot AS snap
),
classified AS (
    SELECT
        cr.*,
        CASE
            WHEN days_since_last_purchase >  90 THEN 'Churned'
            WHEN days_since_last_purchase >  60 THEN 'At Risk'
            WHEN days_since_last_purchase >  30 THEN 'Cooling'
            ELSE                                     'Active'
        END AS churn_status
    FROM customer_recency AS cr
)
SELECT
    churn_status,
    COUNT(*)                                                       AS customers,
    ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 1)             AS customer_share_pct,
    COUNT(*) FILTER (WHERE total_orders = 1)                       AS one_time_buyers,
    ROUND(AVG(total_orders), 1)                                    AS avg_orders,
    ROUND(AVG(lifetime_revenue), 2)                                AS avg_lifetime_revenue,
    ROUND(SUM(lifetime_revenue), 2)                                AS revenue_at_risk,
    ROUND(100.0 * SUM(lifetime_revenue)
                / SUM(SUM(lifetime_revenue)) OVER (), 1)           AS revenue_share_pct
FROM classified
GROUP BY churn_status
ORDER BY
    CASE churn_status
        WHEN 'Active'  THEN 1
        WHEN 'Cooling' THEN 2
        WHEN 'At Risk' THEN 3
        ELSE                4
    END;


-- ============================================================================
-- QUERY 4  |  Threshold sensitivity
-- ----------------------------------------------------------------------------
-- 90 days is a convention. Before building a retention programme on it, it is
-- worth seeing how much the churn rate moves as the window changes. A metric
-- that swings wildly across nearby thresholds is not a stable KPI.
--
-- generate_series produces the candidate thresholds; the LATERAL join evaluates
-- the whole customer base against each one in a single pass.
-- ============================================================================
WITH customer_recency AS (
    SELECT
        p.customer_id,
        p.lifetime_revenue,
        (snap.snapshot_date - p.last_purchase_date)::int AS days_since_last_purchase
    FROM analytics.v_customer_profile AS p
    CROSS JOIN analytics.v_analysis_snapshot AS snap
)
SELECT
    t.threshold_days,
    stats.churned_customers,
    stats.total_customers,
    ROUND(100.0 * stats.churned_customers / stats.total_customers, 1) AS churn_rate_pct,
    ROUND(stats.churned_revenue, 2)                                   AS revenue_in_churned_accounts
FROM generate_series(30, 270, 30) AS t(threshold_days)
CROSS JOIN LATERAL (
    SELECT
        COUNT(*) FILTER (WHERE cr.days_since_last_purchase > t.threshold_days) AS churned_customers,
        COUNT(*)                                                                AS total_customers,
        SUM(cr.lifetime_revenue) FILTER (
            WHERE cr.days_since_last_purchase > t.threshold_days
        )                                                                       AS churned_revenue
    FROM customer_recency AS cr
) AS stats
ORDER BY t.threshold_days;


-- ============================================================================
-- QUERY 5  |  Monthly churn trend
-- ----------------------------------------------------------------------------
-- Cohorts answer "did acquisition improve?"; this answers "are we losing people
-- faster than we did last quarter?". A customer is counted as churning in the
-- month in which their 90-day silence elapsed -- which is why the series is
-- truncated 90 days before the end of the data: anyone whose last order falls
-- inside that window has not yet had the chance to churn, and including them
-- would fake a collapse in the final months.
-- ============================================================================
WITH snapshot AS (
    SELECT snapshot_date FROM analytics.v_analysis_snapshot
),
customer_last_order AS (
    SELECT
        p.customer_id,
        p.last_purchase_date,
        p.lifetime_revenue,
        (p.last_purchase_date + INTERVAL '90 days')::date AS churn_date
    FROM analytics.v_customer_profile AS p
),
churn_events AS (
    SELECT
        DATE_TRUNC('month', c.churn_date)::date AS churn_month,
        COUNT(*)                                AS customers_churned,
        SUM(c.lifetime_revenue)                 AS revenue_churned
    FROM customer_last_order AS c
    CROSS JOIN snapshot AS s
    WHERE c.churn_date <= s.snapshot_date       -- only fully observed churn
    GROUP BY 1
),
active_base AS (
    SELECT
        DATE_TRUNC('month', o.ordered_at)::date AS activity_month,
        COUNT(DISTINCT o.customer_id)           AS active_customers
    FROM analytics.v_orders AS o
    GROUP BY 1
)
SELECT
    e.churn_month,
    e.customers_churned,
    a.active_customers                                    AS active_customers_that_month,
    ROUND(100.0 * e.customers_churned
               / NULLIF(a.active_customers, 0), 1)        AS churn_rate_pct,
    ROUND(e.revenue_churned, 2)                           AS revenue_churned,
    -- Three-month moving average smooths the seasonal spikes of a gift retailer.
    ROUND(AVG(e.customers_churned) OVER (
        ORDER BY e.churn_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW
    ), 1) AS churned_3mo_moving_avg
FROM churn_events AS e
LEFT JOIN active_base AS a
       ON a.activity_month = e.churn_month
ORDER BY e.churn_month;
