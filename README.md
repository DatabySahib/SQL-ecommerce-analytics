# Online Retail II — Customer Analytics in Pure SQL

A production-grade analytics project built entirely in PostgreSQL: cohort
retention, RFM segmentation, churn detection and customer lifetime value over
**1.07 million** real e-commerce transactions.

No pandas, no dbt, no BI tool. One Python script converts the source `.xlsx` to
CSV — because PostgreSQL cannot read Excel — and **every** transformation,
cleaning rule and metric after that point is SQL.

> **Every number in this README was produced by running the SQL in this
> repository against the real dataset.** Reproduce them with
> `docs/validation_queries.sql`.

---

## Table of contents

- [Business objective](#business-objective)
- [Key findings](#key-findings)
- [The dataset](#the-dataset)
- [Repository structure](#repository-structure)
- [Database schema / ERD](#database-schema--erd)
- [Setup](#setup)
- [The analyses](#the-analyses)
- [Data quality](#data-quality-the-part-most-projects-skip)
- [Validation](#validation)
- [SQL techniques demonstrated](#sql-techniques-demonstrated)
- [Limitations](#limitations)

---

## Business objective

A UK-based online gift retailer has two years of transaction history and the
question every retailer eventually asks:

> *We know what we sold. We do not know who our best customers are, which ones
> we are losing, or what a new customer is actually worth.*

This project answers that in four parts:

| # | Question | Analysis |
| - | -------- | -------- |
| 1 | Do customers we acquire come back — and is that improving? | [Cohort retention](queries/01_cohort_retention.sql) |
| 2 | Who deserves attention, and who is not worth the postage? | [RFM segmentation](queries/02_rfm_segmentation.sql) |
| 3 | Who has stopped buying, and how much revenue is exposed? | [Churn detection](queries/03_churn_detection.sql) |
| 4 | What is a customer worth over their lifetime? | [CLV analytics](queries/04_clv_analytics.sql) |

---

## Key findings

**Revenue is extraordinarily concentrated.**
The top 10% of customers generate **63.8%** of revenue. The RFM "Champions"
segment — 26.5% of the base — accounts for **71.5%** (£12.24M of £17.12M). Mean
CLV is £2,926 but **median CLV is £860**: a handful of wholesale accounts drag
the average to nearly 3.4× the typical customer. Any target built on the mean
would be unreachable for ~70% of the base.

**Half the customer base has already churned.**
**50.7%** of customers (2,967) have not purchased in over 90 days, representing
**£3.32M** of lifetime revenue. But churned customers average just 3.0 orders
and £1,118 lifetime value versus 12.5 orders and £6,652 for active ones — the
churn is heavily concentrated in low-value, one-and-done buyers. **1,251 of the
2,967 churned customers never placed a second order.**

**The second purchase is the real bottleneck.**
27.6% of customers never return after their first order. Month-1 retention runs
**14–35%** depending on cohort, but customers who reach a second purchase behave
completely differently — the 72.4% who repeat average **378 days** of active
tenure. The highest-leverage intervention is not winning back the lapsed, it is
converting first-time buyers to second-time buyers.

**The founding cohort is still the best one.**
December 2009 acquired 951 customers and retained **37.6% at month 12** — no
later cohort comes close. Cohort sizes collapse from ~400/month in early 2010 to
~110/month through 2011 while retention stays flat, which points to an
acquisition problem rather than a product one.

**Geographic concentration is a real risk.**
The UK is 83.8% of revenue. More strikingly, **three** Irish customers account
for £586,953 (3.4%) — more than Germany's 107 customers combined. Losing one
account materially dents the top line.

**Churn timing is stable, so 90 days is a defensible threshold.**
Moving the window from 90 to 120 days shifts the churn rate only 50.7% → 46.8%.
There is no cliff, meaning the metric is not an artefact of the cut-off.

---

## The dataset

[Online Retail II](https://archive.ics.uci.edu/dataset/502/online+retail+ii) —
UCI Machine Learning Repository. Real transactions from a UK online gift
retailer, 2009-12-01 to 2011-12-09.

| | |
| --- | --- |
| Source rows | 1,067,371 across two worksheets |
| Analysis-ready rows | 788,187 (73.8%) |
| Customers | 5,852 |
| Orders | 36,594 |
| Revenue analysed | £17,124,926.23 |
| Countries | 41 in the clean fact (43 in raw) |

**Source columns:** `Invoice`, `StockCode`, `Description`, `Quantity`,
`InvoiceDate`, `Price`, `Customer ID`, `Country`.

Download `online_retail_II.xlsx` and place it in `data/`. It is gitignored —
45 MB of source data does not belong in version control.

---

## Repository structure

```
.
├── README.md
├── .gitignore
│
├── schema/
│   ├── 01_create_tables.sql      Schemas + permissive landing table
│   ├── 02_clean_views.sql        De-duplication, cleaning, customer/order grain
│   └── 03_indexes.sql            Indexes + ANALYZE (run after load)
│
├── queries/
│   ├── 01_cohort_retention.sql   4 queries: curve, triangle, revenue, scorecard
│   ├── 02_rfm_segmentation.sql   3 queries: scoring, segment scorecard, QA
│   ├── 03_churn_detection.sql    5 queries: intervals, scorecard, sensitivity, trend
│   └── 04_clv_analytics.sql      5 queries: curve, tiers, payback, prediction, summary
│
├── docs/
│   ├── ERD.md                    Full data model and grain reference
│   ├── data_quality.md           Profiling findings and every cleaning decision
│   └── validation_queries.sql    9 PASS/FAIL checks + reconciliation reports
│
├── scripts/
│   └── xlsx_to_csv.py            The only non-SQL step
│
└── data/                         gitignored
```

---

## Database schema / ERD

The source is a **single flat table** with no keys or constraints — customer,
order and product are all folded into the transaction log. The modelled layer
pulls them apart.

```
   online_retail_II.xlsx
            │  scripts/xlsx_to_csv.py  (the only non-SQL step)
            ▼
┌───────────────────────────────────────────────────────────┐
│  raw.online_retail_raw                     1,067,371 rows │  verbatim
│  ───────────────────────────────────────────────────────  │  nothing
│  invoice · stock_code · description · quantity            │  removed
│  invoice_date · price · customer_id · country             │
│  source_sheet · source_row_id     ◀── lineage             │
└─────────────────────────┬─────────────────────────────────┘
                          ▼
┌───────────────────────────────────────────────────────────┐
│  analytics.v_transactions_deduped          1,044,848 rows │
│  removes 22,523 rows duplicated across the two worksheets │
└─────────────────────────┬─────────────────────────────────┘
                          │  ◀── joined to v_stock_code_classification
                          ▼      (product vs. service codes, auditable)
┌───────────────────────────────────────────────────────────┐
│  ★ analytics.mv_sales_clean                  788,187 rows │
│    MATERIALIZED VIEW — the single source of truth         │
│    registered customers · completed orders                │
│    positive quantity & price · merchandise only           │
└─────────────────────────┬─────────────────────────────────┘
                          │
        ┌─────────────────┼──────────────────┐
        ▼                 ▼                  ▼
┌───────────────┐ ┌───────────────┐ ┌──────────────────────┐
│ v_analysis_   │ │ v_orders      │ │ v_excluded_          │
│ snapshot      │ │ 36,594 orders │ │ transactions         │
│ "as of"       │ │ 1 row/invoice │ │ audit trail: every   │
│ 2011-12-10    │ └───────┬───────┘ │ dropped row + reason │
└───────────────┘         │         └──────────────────────┘
                          ▼  N orders : 1 customer
                 ┌──────────────────────┐
                 │ v_customer_profile   │
                 │ 5,852 customers      │
                 │ cohort · orders      │
                 │ lifetime_revenue     │
                 │ tenure               │
                 └──────────┬───────────┘
                            ▼
       ┌───────────┬────────┴────────┬───────────┐
       ▼           ▼                 ▼           ▼
   01 cohort   02 RFM           03 churn     04 CLV
```

**Logical entity relationships** implied by the flat source:

```
┌───────────────┐          ┌───────────────┐         ┌───────────────┐
│   CUSTOMER    │ 1      N │     ORDER     │ 1     N │    PRODUCT    │
├───────────────┤──────────├───────────────┤─────────├───────────────┤
│ customer_id PK│  places  │ invoice    PK │contains │ stock_code PK │
│ country       │          │ customer_id FK│         │ description   │
│ cohort_month  │          │ ordered_at    │         │ code_class    │
└───────────────┘          │ order_value   │         └───────────────┘
                           └───────┬───────┘                 ▲
                                   │ 1                       │
                                   ▼ N                       │ 1
                            ┌─────────────────┐   N          │
                            │  INVOICE LINE   │──────────────┘
                            ├─────────────────┤
                            │ invoice      FK │  ← the grain of
                            │ stock_code   FK │    mv_sales_clean
                            │ quantity        │
                            │ price           │
                            │ line_revenue    │
                            └─────────────────┘
```

Full detail, cardinalities and a grain reference: **[docs/ERD.md](docs/ERD.md)**.

---

## Setup

### Requirements

- **PostgreSQL 13+** (developed and validated against 18.4)
- **Python 3.8+** with `openpyxl` — for the one conversion step only

### 1. Get the data

Download `online_retail_II.xlsx` from the
[UCI repository](https://archive.ics.uci.edu/dataset/502/online+retail+ii) into
`data/`.

```bash
pip install openpyxl
python scripts/xlsx_to_csv.py --input data/online_retail_II.xlsx --output data/online_retail_II.csv
```

Expected output:

```
  Year 2009-2010     525,461 rows
  Year 2010-2011     541,910 rows
Wrote 1,067,371 rows to data/online_retail_II.csv (110.8 MB)
```

### 2. Build the database

Run from the repository root — the `\copy` path is relative.

```bash
createdb retail_analytics

psql -d retail_analytics -v ON_ERROR_STOP=1 -f schema/01_create_tables.sql

psql -d retail_analytics -v ON_ERROR_STOP=1 -c "\copy raw.online_retail_raw (invoice, stock_code, description, quantity, invoice_date, price, customer_id, country, source_sheet, source_row_id) FROM 'data/online_retail_II.csv' WITH (FORMAT csv, HEADER true, NULL '')"

psql -d retail_analytics -v ON_ERROR_STOP=1 -f schema/02_clean_views.sql
psql -d retail_analytics -v ON_ERROR_STOP=1 -f schema/03_indexes.sql
```

You should see `COPY 1067371` and then `SELECT 788187`.

`\copy` is a psql client-side command, so it reads the file with your own
permissions and works against a remote server. Server-side `COPY` would need the
file on the database host and superuser rights.

### 3. Verify

```bash
psql -d retail_analytics -f docs/validation_queries.sql
```

All nine checks should report `PASS`.

### 4. Run the analyses

```bash
psql -d retail_analytics -f queries/01_cohort_retention.sql
psql -d retail_analytics -f queries/02_rfm_segmentation.sql
psql -d retail_analytics -f queries/03_churn_detection.sql
psql -d retail_analytics -f queries/04_clv_analytics.sql
```

Each file runs in **1.3–2.9 seconds** on the full dataset. To export a single
result set:

```bash
psql -d retail_analytics --csv -f queries/02_rfm_segmentation.sql > rfm.csv
```

---

## The analyses

### 1. Cohort retention — [`queries/01_cohort_retention.sql`](queries/01_cohort_retention.sql)

**Business logic.** Group customers by the month of their first purchase, then
track what share are still active 1, 2, 3, 6, 9 and 12 months later. Headline
revenue hides the difference between compounding a loyal base and burning
through one-time buyers; cohorts separate the two.

**Metrics:** `cohort_size`, `retention_pct`, `retention_change_pp`,
`revenue_retention_pct`, `repeat_rate_pct`, `months_observed`.

**Techniques:** `DATE_TRUNC` for cohort assignment · month offset from
year/month parts (not day-count division, which drifts across unequal months) ·
`LAG` for period-over-period change · `FILTER` to pivot the triangle ·
`FIRST_VALUE` to pin each cohort to its own baseline.

**Sample output** — Query 2, the retention triangle:

```
 cohort_month | cohort_size | months_observed | M1_% | M2_% | M3_% | M6_% | M9_% | M12_%
--------------+-------------+-----------------+------+------+------+------+------+-------
 2009-12-01   |         951 |              24 | 35.0 | 33.3 | 42.5 | 37.6 | 36.2 |  37.6
 2010-03-01   |         441 |              21 | 19.0 | 23.1 | 24.3 | 24.7 | 10.9 |  20.0
 2010-10-01   |         375 |              14 | 25.9 | 14.7 | 12.5 | 13.1 |  9.3 |  19.2
 2011-09-01   |         188 |               3 | 27.1 | 37.8 | 14.9 |      |      |
 2011-11-01   |         191 |               1 | 14.1 |      |      |      |      |
```

Blank cells are **unobservable**, not zero. A cohort acquired one month before
the data ends has no M3 — reporting `0.0%` there would read as "nobody came
back" when the truth is "it has not happened yet". This is the most common way a
retention triangle misleads, and the query nulls those cells deliberately.

---

### 2. RFM segmentation — [`queries/02_rfm_segmentation.sql`](queries/02_rfm_segmentation.sql)

**Business logic.** Score every customer 1–5 on Recency, Frequency and Monetary
value using quintiles, then map the scores to named, actionable segments.
Quintiles rather than fixed thresholds, because "top 20% by spend" stays
meaningful as the business grows while a hard-coded £ cut-off silently rots.

**Metrics:** `r_score`/`f_score`/`m_score`, `rfm_cell` (e.g. `545`), `segment`,
`customer_share_pct`, `revenue_share_pct`, `recommended_action`.

**Techniques:** `NTILE(5)` for quintile scoring · recency ordered `DESC` so 5 is
always "good" on every axis · `SUM(SUM(x)) OVER ()` for grand totals alongside
grouped rows · ordered `CASE` ladder for segment assignment.

**Sample output** — Query 2, the segment scorecard:

```
      segment       | customers | customer_share_pct | avg_recency_days | avg_frequency | avg_monetary | total_revenue | revenue_share_pct
--------------------+-----------+--------------------+------------------+---------------+--------------+---------------+-------------------
 Champions          |      1548 |               26.5 |               21 |          14.9 |      7906.04 |   12238553.62 |              71.5
 Loyal Customers    |      1268 |               21.7 |               80 |           5.2 |      1933.90 |    2452183.32 |              14.3
 At Risk            |       620 |               10.6 |              300 |           4.9 |      2058.14 |    1276048.15 |               7.5
 Cannot Lose Them   |       140 |                2.4 |              493 |           5.6 |      3007.20 |     421008.41 |               2.5
 Lost               |      1031 |               17.6 |              549 |           1.5 |       371.64 |     383165.27 |               2.2
 Hibernating        |       551 |                9.4 |              318 |           1.3 |       274.94 |     151489.76 |               0.9
 About to Sleep     |       314 |                5.4 |              110 |           1.4 |       287.44 |      90257.68 |               0.5
 Potential Loyalist |       245 |                4.2 |               27 |           1.8 |       368.16 |      90200.11 |               0.5
 Promising          |        96 |                1.6 |               38 |           1.0 |       162.06 |      15557.34 |               0.1
 New Customers      |        39 |                0.7 |               12 |           1.0 |       165.71 |       6462.57 |               0.0
```

*"Cannot Lose Them"* is the segment worth acting on first: 140 customers,
averaging £3,007 lifetime spend and 5.6 orders, who have not purchased in
**493 days**. High value, high frequency, gone quiet.

**A note on tie-breaking.** Frequency is heavily tied — most customers have 1–3
orders — and `NTILE` splits tied values arbitrarily across bucket boundaries. An
earlier version of this query broke frequency ties by recency, which quietly
turned the F axis into a partial proxy for R and collapsed *New Customers* and
*Promising* to **zero rows**: a recent one-time buyer was pushed up the frequency
ranking by the very recency being scored separately. Ties are now broken by
monetary value. Query 3 is the regression test that catches this class of bug.

---

### 3. Churn detection — [`queries/03_churn_detection.sql`](queries/03_churn_detection.sql)

**Business logic.** In non-contractual retail nobody cancels — they just stop
coming back, so churn must be inferred from silence. The trap is one global rule
for everyone: a weekly buyer silent for 60 days is in trouble, a twice-a-year
buyer is behaving normally. This reports **both** the fixed 90-day definition
and a per-customer behavioural one.

**Metrics:** `days_since_prev_order`, `avg_days_between_orders`,
`days_since_last_purchase`, `churn_status`, `overdue_ratio`,
`behavioural_status`, `revenue_at_risk`.

**Techniques:** `LAG`/`LEAD` for inter-purchase intervals · `STDDEV_SAMP` for
cadence consistency · `generate_series` + `CROSS JOIN LATERAL` for threshold
sensitivity · moving average with `ROWS BETWEEN 2 PRECEDING AND CURRENT ROW`.

**Sample output** — Query 3, churn summary:

```
 churn_status | customers | customer_share_pct | one_time_buyers | avg_orders | avg_lifetime_revenue | revenue_at_risk | revenue_share_pct
--------------+-----------+--------------------+-----------------+------------+----------------------+-----------------+-------------------
 Active       |      1627 |               27.8 |             124 |       12.5 |              6651.52 |     10822021.58 |              63.2
 Cooling      |       747 |               12.8 |             121 |        6.2 |              2608.35 |      1948437.53 |              11.4
 At Risk      |       511 |                8.7 |             122 |        4.9 |              2030.07 |      1037367.48 |               6.1
 Churned      |      2967 |               50.7 |            1251 |        3.0 |              1118.00 |      3317099.64 |              19.4
```

Half the base has churned but carries only 19.4% of revenue — the loss is
concentrated in low-value buyers, 1,251 of whom never ordered twice.

**Sample output** — Query 4, threshold sensitivity:

```
 threshold_days | churned_customers | churn_rate_pct | revenue_in_churned_accounts
----------------+-------------------+----------------+-----------------------------
             30 |              4225 |           72.2 |                  6302904.65
             90 |              2967 |           50.7 |                  3317099.64
            180 |              2381 |           40.7 |                  2305693.15
            270 |              1907 |           32.6 |                  1706728.72
```

The curve is smooth with no cliff, so 90 days is a defensible convention rather
than a number that happens to flatter the result.

---

### 4. Customer lifetime value — [`queries/04_clv_analytics.sql`](queries/04_clv_analytics.sql)

**Business logic.** Track cumulative revenue per customer order by order, rank
the base into value tiers, build the cohort payback curve, and project forward
with a deliberately transparent heuristic. CLV is what makes acquisition spend
rational — and it reframes retention: if payback takes four months, a churn
spike at month three is existential.

**Metrics:** `cumulative_revenue`, `pct_of_lifetime_value`,
`revenue_per_tenure_day`, `value_decile`, `cumulative_clv_per_customer`,
`predicted_clv_next_12mo`, `median_clv`, `top_10pct_revenue_share`.

**Techniques:** running totals with explicit `ROWS BETWEEN UNBOUNDED PRECEDING
AND CURRENT ROW` · named `WINDOW` clause to avoid repeating the spec ·
`NTILE(10)` for deciles · `PERCENTILE_CONT` for median and p90.

**Sample output** — Query 5, portfolio summary:

```
 total_customers | total_revenue | mean_clv | median_clv | p90_clv | mean_orders_per_customer | one_time_buyers | one_time_buyer_pct | top_10pct_revenue_share
-----------------+---------------+----------+------------+---------+--------------------------+-----------------+--------------------+-------------------------
            5852 |   17124926.23 |  2926.34 |     860.27 | 5393.08 |                     6.25 |            1618 |               27.6 |                    63.8
```

**Mean £2,926 vs median £860** is the headline. Reporting the mean as "what a
customer is worth" would overstate the typical customer by 3.4×.

On the frame clause: the default for a running total is `RANGE UNBOUNDED
PRECEDING`, which lumps together all rows with an equal `ORDER BY` value. When a
customer places two orders on the same day, `RANGE` gives both the same
cumulative total. `ROWS` is correct for an order-by-order ledger, and the
difference is invisible until it is wrong.

The payback curve (Query 3) divides by the **full** cohort size, not the
survivors — dividing by survivors flatters the curve badly, since the churned
customers are exactly the ones acquisition spend has to absorb.

---

## Data quality — the part most projects skip

Profiling the workbook before writing any analytical SQL turned up one issue
that would have invalidated every result.

### The worksheets overlap

The two sheets are named as though they partition the data by year. **They do
not:**

```
Year 2009-2010   2009-12-01 ─────────────────▶ 2010-12-09
Year 2010-2011                    2010-12-01 ─────────────────▶ 2011-12-09
                                  └── 22,523 rows in BOTH ──┘
```

Verified against the source: 1,088 invoices appear in both sheets, and **all
22,523** rows of `Year 2009-2010` dated on or after 2010-12-01 08:26 also exist
in `Year 2010-2011` with identical multiplicity. Rows unique to sheet 1 in that
window: **zero**.

**Impact if missed:** revenue for 1–9 December 2010 doubles — inside the
pre-Christmas peak of a gift retailer, the most scrutinised period of the year.
Purchase frequency inflates, inter-purchase gaps halve, and CLV double-counts.

**The fix** is a two-stage window function in
[`schema/02_clean_views.sql`](schema/02_clean_views.sql), not a hard-coded date:

1. `ROW_NUMBER()` partitioned by *worksheet + full natural key* numbers identical
   rows **within** a sheet — preserving legitimate repeat lines, of which there
   are 11,003 repeated natural-key groups totalling 11,814 extra rows (an order
   really can list the same product twice at the same second and price). A plain
   `DISTINCT` would silently delete them.
2. `ROW_NUMBER()` partitioned by *natural key + that occurrence number*, keeping
   the first, removes each cross-sheet duplicate exactly once.

### Cleaning funnel

| Step | Rule | Removed | Remaining |
| --- | --- | ---: | ---: |
| 0 | Raw load | — | 1,067,371 |
| 1 | Cross-worksheet de-duplication | 22,523 | 1,044,848 |
| 2 | `customer_id IS NOT NULL` | 235,287 | 809,561 |
| 3 | `invoice NOT LIKE 'C%'` | 18,446 | 791,115 |
| 4 | `quantity > 0` | 0 | 791,115 |
| 5 | `price > 0` | 70 | 791,045 |
| 6 | Merchandise only | 2,858 | **788,187** |

Step 4 removing **nothing** is not an error: every non-positive-quantity row is
already caught by the missing-customer or cancellation rules. It stays as a
defensive guard — but claiming it removes returns would be false.

### Other decisions

- **Recency is anchored to the data, not `CURRENT_DATE`.**
  `analytics.v_analysis_snapshot` derives 2011-12-10 from `MAX(invoice_date)`.
  Using today's date would score every customer as a decade dormant and collapse
  every recency quintile. Results are identical whenever you run them.
- **Service codes are classified in a queryable view**, not hidden in a `WHERE`
  clause. `POST`, `M`, `AMAZONFEE`, `BANK CHARGES`, `B` and friends are not
  merchandise, and some carry five-figure values — six bad-debt rows alone move
  the top line by £148k.
- **Every exclusion is auditable.** `analytics.v_excluded_transactions` returns
  each dropped row tagged with the first rule it violated, and reconciles
  exactly: 788,187 + 256,661 = 1,044,848.

Full profiling report, per-issue impact and known limitations:
**[docs/data_quality.md](docs/data_quality.md)**.

---

## Validation

[`docs/validation_queries.sql`](docs/validation_queries.sql) asserts the
invariants the analyses depend on:

| # | Check |
| - | ----- |
| 1 | Raw row count matches the source workbook (1,067,371) |
| 2 | Cross-worksheet overlap removed exactly (22,523) |
| 3 | De-duplication **preserved** legitimate repeat lines (11,003 groups) |
| 4 | No natural-key row survives in both worksheets |
| 5 | Cleaning funnel reconciles: clean + excluded = deduped |
| 6 | Clean fact honours every exclusion rule |
| 7 | Grain integrity: `v_orders` rows = distinct invoices |
| 8 | Revenue reconciles across line, order and customer grain |
| 9 | No invoice spans two customers |

Check 3 matters as much as check 2: it is what stops a future "simplification"
to `SELECT DISTINCT` from silently deleting 11,003 real order lines. Check 7
guards the most damaging silent error in retail analytics — treating invoice
lines as orders, which inflates purchase frequency ~21× here (788,187 lines vs
36,594 orders).

---

## SQL techniques demonstrated

| Technique | Where |
| --------- | ----- |
| `ROW_NUMBER()` two-stage de-duplication | `schema/02_clean_views.sql` |
| `NTILE(5)` / `NTILE(10)` quantile scoring | `queries/02`, `queries/04` |
| `LAG` / `LEAD` interval analysis | `queries/03` |
| `FIRST_VALUE` baseline pinning | `queries/01` |
| Explicit `ROWS` vs `RANGE` frame clauses | `queries/04` |
| Named `WINDOW` clause | `queries/04` |
| `SUM(SUM(x)) OVER ()` grand totals | `queries/02`, `queries/03` |
| Aggregate `FILTER` for pivots | `queries/01` |
| `CROSS JOIN LATERAL` + `generate_series` | `queries/03` |
| `PERCENTILE_CONT` ordered-set aggregates | `queries/04` |
| Moving averages over a window frame | `queries/03` |
| Materialized views + `REFRESH CONCURRENTLY` | `schema/02`, `schema/03` |
| Layered CTE pipelines | throughout |

---

## Limitations

Stated plainly, because a portfolio project claiming none is not credible.

1. **Gross, not net of returns.** Cancellations are excluded rather than matched
   to their original sale — matching requires a fuzzy join with no reliable key
   and would add more error than it removes.
2. **Revenue, not margin.** There is no COGS in the source, so CLV is a revenue
   ranking, not profit.
3. **22.8% of rows have no customer ID** and are excluded. Total *company*
   revenue and *customer* revenue are therefore different numbers here.
4. **Late cohorts are truncated, not underperforming.** `months_observed` makes
   this explicit; unobservable retention cells are `NULL`, never `0`.
5. **Predictive CLV is a transparent heuristic**, not BG/NBD or Gamma-Gamma,
   which are not expressible in practical SQL. One-time buyers get no positive
   prediction — assuming they will repeat is exactly the error that inflates CLV
   models.
6. **One retailer, one channel, two years.** A UK gift wholesaler with heavy Q4
   seasonality. Absolute benchmarks do not transfer.

---

## Credits

Data: Chen, D. (2019). *Online Retail II*. UCI Machine Learning Repository.
[DOI: 10.24432/C5CG6D](https://doi.org/10.24432/C5CG6D). Licensed CC BY 4.0.
