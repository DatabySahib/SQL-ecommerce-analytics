-- ============================================================================
-- 04_clv_analytics.sql
-- Cumulative Customer Lifetime Value (CLV)
-- Target: PostgreSQL 13+   |   Depends on: schema/02_clean_views.sql
--
-- BUSINESS QUESTION
--   What is a customer worth, how quickly does that value accumulate, and how
--   much can we justify paying to acquire the next one?
--
-- WHY IT MATTERS
--   CLV is the number that makes acquisition spend rational. It also reframes
--   retention: if the average customer takes four months to earn back their
--   acquisition cost, a churn spike at month three is an existential problem
--   rather than a marketing inconvenience. The payback curve in Query 3 is
--   usually the most decision-relevant output in this whole repository.
--
-- METHOD
--   Historic CLV is realised revenue -- no assumptions, just a running total
--   via SUM() OVER (PARTITION BY customer ORDER BY date). Query 4 adds a
--   simple predictive CLV, deliberately kept transparent rather than clever.
--
-- KEY METRICS
--   cumulative_revenue     running total per customer, order by order
--   orders_to_50pct_value  how front-loaded a customer's value is
--   revenue_per_active_day value accrual rate, comparable across tenures
--   predicted_clv          AOV x purchase frequency x expected lifespan
--
-- IMPORTANT CAVEAT
--   This is REVENUE, not margin, and it ignores COGS, returns (excluded by the
--   cleaning layer) and discounting. It is a relative ranking tool. Treating it
--   as profit would overstate customer value substantially.
-- ============================================================================


-- ============================================================================
-- QUERY 1  |  Cumulative CLV curve, order by order
-- ----------------------------------------------------------------------------
-- The core deliverable: for every customer, their value trajectory. The frame
-- for a running total is the default (RANGE UNBOUNDED PRECEDING), but it is
-- stated explicitly here because relying on the default is the single most
-- common source of subtly wrong window-function results -- and because RANGE
-- and ROWS genuinely differ when a customer places two orders on the same day.
-- ROWS is correct for an order-by-order ledger.
-- ============================================================================
SELECT
    o.customer_id,
    ROW_NUMBER() OVER w                       AS order_seq,
    o.invoice,
    o.order_date,
    o.order_value,
    SUM(o.order_value) OVER (
        PARTITION BY o.customer_id
        ORDER BY o.ordered_at, o.invoice
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    )                                         AS cumulative_revenue,
    ROUND(AVG(o.order_value) OVER (
        PARTITION BY o.customer_id
        ORDER BY o.ordered_at, o.invoice
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ), 2)                                     AS running_avg_order_value,
    (o.order_date - MIN(o.order_date) OVER w) AS days_since_first_order,
    -- Share of the customer's total lifetime value realised by this order.
    ROUND(
        100.0 * SUM(o.order_value) OVER (
            PARTITION BY o.customer_id
            ORDER BY o.ordered_at, o.invoice
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) / NULLIF(SUM(o.order_value) OVER (PARTITION BY o.customer_id), 0),
    1) AS pct_of_lifetime_value
FROM analytics.v_orders AS o
WINDOW w AS (PARTITION BY o.customer_id ORDER BY o.ordered_at, o.invoice)
ORDER BY o.customer_id, order_seq;


-- ============================================================================
-- QUERY 2  |  Customer CLV summary and value tiers
-- ----------------------------------------------------------------------------
-- Collapses the curve to one row per customer and ranks the base. The
-- cumulative revenue share column is the Pareto check -- in most retail
-- datasets a small minority of customers carries the majority of revenue.
-- ============================================================================
WITH customer_clv AS (
    SELECT
        p.customer_id,
        p.country,
        p.cohort_month,
        p.first_purchase_date,
        p.last_purchase_date,
        p.total_orders,
        p.lifetime_revenue,
        p.avg_order_value,
        p.customer_tenure_days,
        (snap.snapshot_date - p.first_purchase_date)::int AS days_since_acquisition
    FROM analytics.v_customer_profile AS p
    CROSS JOIN analytics.v_analysis_snapshot AS snap
),
ranked AS (
    SELECT
        c.*,
        NTILE(10) OVER (ORDER BY c.lifetime_revenue DESC) AS value_decile,
        SUM(c.lifetime_revenue) OVER (
            ORDER BY c.lifetime_revenue DESC, c.customer_id
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS running_revenue,
        SUM(c.lifetime_revenue) OVER () AS total_revenue
    FROM customer_clv AS c
)
SELECT
    customer_id,
    country,
    cohort_month,
    first_purchase_date,
    last_purchase_date,
    total_orders,
    lifetime_revenue,
    avg_order_value,
    customer_tenure_days,
    days_since_acquisition,
    -- Normalising by tenure makes a 2-month-old customer comparable to a
    -- 2-year-old one. Tenure is 0 for one-time buyers, hence the +1.
    ROUND(lifetime_revenue / (customer_tenure_days + 1), 2) AS revenue_per_tenure_day,
    value_decile,
    CASE value_decile
        WHEN 1 THEN 'Tier 1 - Top 10%'
        WHEN 2 THEN 'Tier 2 - Top 20%'
        WHEN 3 THEN 'Tier 3'
        WHEN 4 THEN 'Tier 4'
        WHEN 5 THEN 'Tier 5'
        ELSE        'Tier 6-10 - Long tail'
    END AS value_tier,
    ROUND(100.0 * running_revenue / total_revenue, 2) AS cumulative_revenue_share_pct
FROM ranked
ORDER BY lifetime_revenue DESC;


-- ============================================================================
-- QUERY 3  |  CLV accumulation curve by cohort (the payback curve)
-- ----------------------------------------------------------------------------
-- Average cumulative revenue per acquired customer, by months since
-- acquisition. Read down a column to compare cohort quality at equal maturity;
-- read across a row to see how long value takes to accrue.
--
-- Note the denominator is the FULL cohort size, not the customers still active.
-- Dividing by survivors would flatter the curve badly -- the churned customers
-- are exactly the ones acquisition spend has to absorb.
-- ============================================================================
WITH cohort_sizes AS (
    SELECT
        cohort_month,
        COUNT(*) AS cohort_size
    FROM analytics.v_customer_profile
    GROUP BY cohort_month
),
monthly_revenue AS (
    SELECT
        p.cohort_month,
        (   (DATE_PART('year',  s.invoice_month) - DATE_PART('year',  p.cohort_month)) * 12
          + (DATE_PART('month', s.invoice_month) - DATE_PART('month', p.cohort_month))
        )::int              AS month_offset,
        SUM(s.line_revenue) AS revenue
    FROM analytics.mv_sales_clean AS s
    INNER JOIN analytics.v_customer_profile AS p
            ON p.customer_id = s.customer_id
    GROUP BY p.cohort_month, 2
),
cumulative AS (
    SELECT
        m.cohort_month,
        m.month_offset,
        m.revenue,
        SUM(m.revenue) OVER (
            PARTITION BY m.cohort_month
            ORDER BY m.month_offset
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS cumulative_revenue
    FROM monthly_revenue AS m
)
SELECT
    c.cohort_month,
    s.cohort_size,
    c.month_offset,
    ROUND(c.revenue, 2)                                  AS revenue_in_month,
    ROUND(c.cumulative_revenue, 2)                       AS cumulative_revenue,
    ROUND(c.cumulative_revenue / s.cohort_size, 2)       AS cumulative_clv_per_customer,
    ROUND(c.revenue / s.cohort_size, 2)                  AS revenue_per_customer_in_month
FROM cumulative AS c
INNER JOIN cohort_sizes AS s
        ON s.cohort_month = c.cohort_month
ORDER BY c.cohort_month, c.month_offset;


-- ============================================================================
-- QUERY 4  |  Predictive CLV (transparent heuristic)
-- ----------------------------------------------------------------------------
--   predicted_clv = avg_order_value x orders_per_month x expected_months
--
-- Expected remaining lifespan is capped at 12 months, which is a judgement
-- call, not a derived quantity: this dataset spans two years, so a longer
-- horizon would extrapolate well beyond anything the data can support.
--
-- One-time buyers get no positive prediction. With a single order there is no
-- observed cadence to project, and assuming they will repeat is precisely the
-- error that inflates CLV models in practice. For a rigorous treatment the
-- standard approach is BG/NBD + Gamma-Gamma, which is out of scope for pure
-- SQL -- this heuristic is honest about being a heuristic.
-- ============================================================================
WITH customer_base AS (
    SELECT
        p.customer_id,
        p.total_orders,
        p.lifetime_revenue,
        p.avg_order_value,
        p.customer_tenure_days,
        (snap.snapshot_date - p.last_purchase_date)::int AS days_since_last_purchase
    FROM analytics.v_customer_profile AS p
    CROSS JOIN analytics.v_analysis_snapshot AS snap
),
rates AS (
    SELECT
        b.*,
        -- Orders per month over the ACTIVE window (first to last purchase).
        -- Tenure of 0 (one-time buyer) is guarded by NULLIF.
        b.total_orders
            / NULLIF(b.customer_tenure_days / 30.0, 0) AS orders_per_month
    FROM customer_base AS b
)
SELECT
    customer_id,
    total_orders,
    lifetime_revenue                                    AS historic_clv,
    avg_order_value,
    customer_tenure_days,
    days_since_last_purchase,
    ROUND(orders_per_month, 2)                          AS orders_per_month,
    CASE
        WHEN total_orders = 1 THEN 0
        ELSE ROUND(
            avg_order_value
            * COALESCE(orders_per_month, 0)
            * LEAST(
                12,
                -- Expected remaining months, shrinking as the customer goes
                -- quiet: a customer silent for longer than their own tenure
                -- gets nothing.
                GREATEST(0, 12 - (days_since_last_purchase / 30.0))
              ),
        2)
    END AS predicted_clv_next_12mo,
    CASE
        WHEN total_orders = 1                    THEN 'One-time buyer - no cadence to project'
        WHEN days_since_last_purchase > 180      THEN 'Dormant - prediction heavily discounted'
        WHEN days_since_last_purchase > 90       THEN 'Churn risk - prediction discounted'
        ELSE                                          'Active - prediction reliable'
    END AS prediction_confidence
FROM rates
ORDER BY predicted_clv_next_12mo DESC NULLS LAST;


-- ============================================================================
-- QUERY 5  |  Portfolio-level CLV summary
-- ----------------------------------------------------------------------------
-- The headline numbers, plus the Pareto concentration statistic. PERCENTILE_CONT
-- gives the median, which for revenue distributions is far more representative
-- than the mean -- a handful of wholesale accounts drag the average well above
-- what a typical customer is actually worth.
-- ============================================================================
WITH customer_clv AS (
    SELECT
        customer_id,
        total_orders,
        lifetime_revenue,
        avg_order_value
    FROM analytics.v_customer_profile
),
top_decile AS (
    SELECT SUM(lifetime_revenue) AS top_10pct_revenue
    FROM (
        SELECT
            lifetime_revenue,
            NTILE(10) OVER (ORDER BY lifetime_revenue DESC) AS decile
        FROM customer_clv
    ) AS d
    WHERE decile = 1
)
SELECT
    COUNT(*)                                                            AS total_customers,
    ROUND(SUM(c.lifetime_revenue), 2)                                   AS total_revenue,
    ROUND(AVG(c.lifetime_revenue), 2)                                   AS mean_clv,
    ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY c.lifetime_revenue)::numeric, 2)
                                                                        AS median_clv,
    ROUND(PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY c.lifetime_revenue)::numeric, 2)
                                                                        AS p90_clv,
    ROUND(AVG(c.avg_order_value), 2)                                    AS mean_order_value,
    ROUND(AVG(c.total_orders), 2)                                       AS mean_orders_per_customer,
    COUNT(*) FILTER (WHERE c.total_orders = 1)                          AS one_time_buyers,
    ROUND(100.0 * COUNT(*) FILTER (WHERE c.total_orders = 1) / COUNT(*), 1)
                                                                        AS one_time_buyer_pct,
    ROUND(100.0 * MAX(t.top_10pct_revenue) / SUM(c.lifetime_revenue), 1)
                                                                        AS top_10pct_revenue_share
FROM customer_clv AS c
CROSS JOIN top_decile AS t;
