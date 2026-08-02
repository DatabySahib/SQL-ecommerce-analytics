-- ============================================================================
-- 02_rfm_segmentation.sql
-- RFM Segmentation (Recency, Frequency, Monetary)
-- Target: PostgreSQL 13+   |   Depends on: schema/02_clean_views.sql
--
-- BUSINESS QUESTION
--   Which customers deserve a thank-you, which are quietly slipping away, and
--   which are not worth another marketing pound?
--
-- WHY IT MATTERS
--   RFM is the highest signal-to-effort segmentation in retail. It needs no
--   demographics, no tracking pixels and no model training -- only the
--   transaction log -- yet it reliably separates the ~20% of customers who
--   drive the majority of revenue from the long tail. It converts an
--   undifferentiated customer list into a prioritised action queue.
--
-- METHOD
--   Recency    days since the customer's most recent order (lower is better)
--   Frequency  distinct completed orders over their lifetime
--   Monetary   total revenue attributed to the customer
--
--   Each dimension is scored 1-5 with NTILE(5), which splits customers into
--   five equally sized buckets by rank. Quintiles are used rather than fixed
--   thresholds because they adapt to the business: "top 20% by spend" stays
--   meaningful as the customer base grows, whereas a hard-coded GBP cut-off
--   silently rots.
--
--   Recency is ordered DESC so that the LARGEST recency (most dormant) lands in
--   tile 1 and the most recent buyer lands in tile 5. After that inversion, 5
--   is always "good" on all three axes.
--
-- KEY METRICS
--   r_score / f_score / m_score   1-5 quintile scores
--   rfm_cell                      concatenated score, e.g. '545'
--   segment                       named, actionable group
--
-- NOTE ON RECENCY
--   Anchored to analytics.v_analysis_snapshot (2011-12-10), not CURRENT_DATE.
--   Using today's date would score every customer as a decade dormant.
-- ============================================================================


-- ============================================================================
-- QUERY 1  |  Full RFM scoring and segment assignment
-- ----------------------------------------------------------------------------
-- Returns one row per customer. This is the table you would sync to a CRM or
-- an email platform.
-- ============================================================================
WITH rfm_base AS (
    SELECT
        o.customer_id,
        (snap.snapshot_date - MAX(o.order_date))::int AS recency_days,
        COUNT(DISTINCT o.invoice)                     AS frequency,
        ROUND(SUM(o.order_value), 2)                  AS monetary,
        ROUND(AVG(o.order_value), 2)                  AS avg_order_value,
        MIN(o.order_date)                             AS first_purchase_date,
        MAX(o.order_date)                             AS last_purchase_date
    FROM analytics.v_orders AS o
    CROSS JOIN analytics.v_analysis_snapshot AS snap
    GROUP BY o.customer_id, snap.snapshot_date
),
rfm_scored AS (
    SELECT
        b.*,
        -- DESC: the most dormant customer gets 1, the most recent gets 5.
        NTILE(5) OVER (ORDER BY b.recency_days DESC)                  AS r_score,
        -- Frequency is heavily tied (most customers have 1-3 orders), and NTILE
        -- splits tied values arbitrarily across bucket boundaries. Ties are
        -- broken by monetary: among equally frequent customers, the bigger
        -- spender ranks higher.
        --
        -- Deliberately NOT broken by recency. Doing so makes the F axis a
        -- partial proxy for R, double-counting recency in the segmentation --
        -- it collapses the 'New Customers' and 'Promising' segments to zero,
        -- because a recent one-time buyer gets pushed up the frequency ranking
        -- by the very recency that is supposed to be scored separately.
        NTILE(5) OVER (ORDER BY b.frequency ASC, b.monetary ASC)      AS f_score,
        NTILE(5) OVER (ORDER BY b.monetary  ASC)                      AS m_score
    FROM rfm_base AS b
),
rfm_segmented AS (
    SELECT
        s.*,
        -- Frequency and monetary are highly correlated in retail, so the
        -- standard grid collapses them into a single "value" axis and segments
        -- on recency x value.
        ROUND((s.f_score + s.m_score) / 2.0) AS fm_score
    FROM rfm_scored AS s
)
SELECT
    customer_id,
    recency_days,
    frequency,
    monetary,
    avg_order_value,
    first_purchase_date,
    last_purchase_date,
    r_score,
    f_score,
    m_score,
    (r_score::text || f_score::text || m_score::text) AS rfm_cell,
    CASE
        WHEN r_score >= 4 AND fm_score >= 4 THEN 'Champions'
        WHEN r_score >= 3 AND fm_score >= 3 THEN 'Loyal Customers'
        WHEN r_score >= 4 AND fm_score >= 2 THEN 'Potential Loyalist'
        WHEN r_score  = 5 AND fm_score  = 1 THEN 'New Customers'
        WHEN r_score  = 4 AND fm_score  = 1 THEN 'Promising'
        WHEN r_score  = 3 AND fm_score <= 2 THEN 'About to Sleep'
        WHEN r_score  = 2 AND fm_score >= 3 THEN 'At Risk'
        WHEN r_score  = 1 AND fm_score >= 4 THEN 'Cannot Lose Them'
        WHEN r_score  = 2 AND fm_score <= 2 THEN 'Hibernating'
        ELSE 'Lost'
    END AS segment
FROM rfm_segmented
ORDER BY monetary DESC;


-- ============================================================================
-- QUERY 2  |  Segment scorecard with recommended action
-- ----------------------------------------------------------------------------
-- The board-level view: how big is each segment, what is it worth, and what
-- should we do about it. revenue_share_pct is the column that usually starts
-- the conversation -- Champions are typically a small fraction of the base and
-- a large fraction of revenue.
-- ============================================================================
WITH rfm_base AS (
    SELECT
        o.customer_id,
        (snap.snapshot_date - MAX(o.order_date))::int AS recency_days,
        COUNT(DISTINCT o.invoice)                     AS frequency,
        SUM(o.order_value)                            AS monetary
    FROM analytics.v_orders AS o
    CROSS JOIN analytics.v_analysis_snapshot AS snap
    GROUP BY o.customer_id, snap.snapshot_date
),
rfm_scored AS (
    SELECT
        b.*,
        NTILE(5) OVER (ORDER BY b.recency_days DESC)                  AS r_score,
        NTILE(5) OVER (ORDER BY b.frequency ASC, b.monetary ASC)      AS f_score,
        NTILE(5) OVER (ORDER BY b.monetary  ASC)                      AS m_score
    FROM rfm_base AS b
),
segmented AS (
    SELECT
        s.*,
        CASE
            WHEN r_score >= 4 AND ROUND((f_score + m_score) / 2.0) >= 4 THEN 'Champions'
            WHEN r_score >= 3 AND ROUND((f_score + m_score) / 2.0) >= 3 THEN 'Loyal Customers'
            WHEN r_score >= 4 AND ROUND((f_score + m_score) / 2.0) >= 2 THEN 'Potential Loyalist'
            WHEN r_score  = 5 AND ROUND((f_score + m_score) / 2.0)  = 1 THEN 'New Customers'
            WHEN r_score  = 4 AND ROUND((f_score + m_score) / 2.0)  = 1 THEN 'Promising'
            WHEN r_score  = 3 AND ROUND((f_score + m_score) / 2.0) <= 2 THEN 'About to Sleep'
            WHEN r_score  = 2 AND ROUND((f_score + m_score) / 2.0) >= 3 THEN 'At Risk'
            WHEN r_score  = 1 AND ROUND((f_score + m_score) / 2.0) >= 4 THEN 'Cannot Lose Them'
            WHEN r_score  = 2 AND ROUND((f_score + m_score) / 2.0) <= 2 THEN 'Hibernating'
            ELSE 'Lost'
        END AS segment
    FROM rfm_scored AS s
)
SELECT
    segment,
    COUNT(*)                                                    AS customers,
    ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 1)          AS customer_share_pct,
    ROUND(AVG(recency_days))                                    AS avg_recency_days,
    ROUND(AVG(frequency), 1)                                    AS avg_frequency,
    ROUND(AVG(monetary), 2)                                     AS avg_monetary,
    ROUND(SUM(monetary), 2)                                     AS total_revenue,
    -- SUM(SUM(x)) OVER () is the idiomatic way to get a grand total alongside
    -- grouped rows: the window runs over the already-aggregated result.
    ROUND(100.0 * SUM(monetary) / SUM(SUM(monetary)) OVER (), 1) AS revenue_share_pct,
    CASE segment
        WHEN 'Champions'          THEN 'Reward. Early access, referrals, advocacy programme.'
        WHEN 'Loyal Customers'    THEN 'Upsell higher-value lines; ask for reviews.'
        WHEN 'Potential Loyalist' THEN 'Membership/loyalty offer to lock in the habit.'
        WHEN 'New Customers'      THEN 'Onboarding sequence; make the second order easy.'
        WHEN 'Promising'          THEN 'Build awareness of the wider range; free shipping.'
        WHEN 'About to Sleep'     THEN 'Reactivate now with popular products and offers.'
        WHEN 'At Risk'            THEN 'Personalised win-back; they used to spend well.'
        WHEN 'Cannot Lose Them'   THEN 'High-touch outreach. Highest-value churn risk.'
        WHEN 'Hibernating'        THEN 'Low-cost automated win-back; expect low response.'
        ELSE                           'Suppress from paid channels; cheapest touch only.'
    END AS recommended_action
FROM segmented
GROUP BY segment
ORDER BY total_revenue DESC;


-- ============================================================================
-- QUERY 3  |  Score distribution sanity check
-- ----------------------------------------------------------------------------
-- NTILE guarantees near-equal bucket sizes, so each r_score should hold ~20% of
-- customers. This query is the regression test for that assumption: a badly
-- skewed distribution means the input grain is wrong (for example duplicated
-- orders inflating frequency).
-- ============================================================================
WITH rfm_base AS (
    SELECT
        o.customer_id,
        (snap.snapshot_date - MAX(o.order_date))::int AS recency_days,
        COUNT(DISTINCT o.invoice)                     AS frequency,
        SUM(o.order_value)                            AS monetary
    FROM analytics.v_orders AS o
    CROSS JOIN analytics.v_analysis_snapshot AS snap
    GROUP BY o.customer_id, snap.snapshot_date
),
rfm_scored AS (
    SELECT
        NTILE(5) OVER (ORDER BY recency_days DESC)                  AS r_score,
        NTILE(5) OVER (ORDER BY frequency ASC, monetary ASC)        AS f_score,
        NTILE(5) OVER (ORDER BY monetary  ASC)                      AS m_score,
        recency_days,
        frequency,
        monetary
    FROM rfm_base
)
SELECT
    r_score AS score,
    COUNT(*)                                    AS customers_by_r,
    MIN(recency_days)                           AS min_recency_days,
    MAX(recency_days)                           AS max_recency_days,
    ROUND(AVG(frequency), 1)                    AS avg_frequency,
    ROUND(AVG(monetary), 2)                     AS avg_monetary
FROM rfm_scored
GROUP BY r_score
ORDER BY r_score DESC;
