# Data Quality Report

Findings from profiling `online_retail_II.xlsx` before writing a line of
analytical SQL, and what the cleaning layer does about each one.

Every figure below was measured against the source workbook and reproduced in
PostgreSQL. Reproduce them yourself with `docs/validation_queries.sql`.

---

## Source profile

| | Year 2009-2010 | Year 2010-2011 | Total |
| --- | ---: | ---: | ---: |
| Rows | 525,461 | 541,910 | **1,067,371** |
| Distinct invoices | 28,816 | 25,900 | — |
| Date range | 2009-12-01 → 2010-12-09 | 2010-12-01 → 2011-12-09 | 2009-12-01 → 2011-12-09 |
| Rows with NULL `Customer ID` | 107,927 | 135,080 | 243,007 |
| Cancellation lines (`C` prefix) | 10,206 | 9,288 | 19,494 |
| Rows with `Quantity` ≤ 0 | 12,326 | 10,624 | 22,950 |
| Rows with `Price` ≤ 0 | 3,690 | 2,517 | 6,207 |
| Rows with NULL `Description` | 2,928 | 1,454 | 4,382 |

---

## Issue 1 — The two worksheets overlap (the serious one)

**This is the finding that would break the analysis if missed, and it is not
visible from the column names or a `head()` of either sheet.**

The worksheets are named as though they partition the data by year. They do
not:

```
Year 2009-2010   2009-12-01 07:45  ──────────────────▶  2010-12-09 20:01
Year 2010-2011                        2010-12-01 08:26  ──────────────────▶  2011-12-09 12:50
                                      └──── 22,523 rows appear in BOTH ────┘
```

Verified against the source:

- 1,088 invoices appear in both worksheets.
- 22,523 rows in `Year 2009-2010` fall on or after 2010-12-01 08:26.
- **All 22,523** also exist in `Year 2010-2011`, with *identical multiplicity*
  on every column.
- Rows in that window unique to sheet 1: **zero**.

So the overlap is a clean, exact duplication — not a partial or amended
re-export.

**Impact if ignored:** revenue for 1–9 December 2010 doubles. That window sits
inside the pre-Christmas peak of a gift retailer, so it lands on the single most
scrutinised period of the year. Purchase frequency inflates for affected
customers, which corrupts RFM frequency scores, halves apparent inter-purchase
gaps in the churn model, and double-counts CLV.

**Fix** — `analytics.v_transactions_deduped`, a two-stage window function:

1. `ROW_NUMBER()` partitioned by *worksheet + full natural key* numbers
   identical rows **within** a sheet. This preserves legitimate repetition — an
   order really can list the same product twice at the same second and price,
   and roughly 12,000 such rows exist. A plain `DISTINCT` would silently delete
   them.
2. `ROW_NUMBER()` partitioned by *natural key + that occurrence number*, keeping
   the first, removes each cross-sheet duplicate exactly once.

No hard-coded cut-off date. If a corrected workbook shifts the overlap window,
the logic still holds.

```
1,067,371  raw rows
  -22,523  cross-worksheet duplicates
─────────
1,044,848  de-duplicated rows
```

---

## Issue 2 — 22.8% of rows have no customer

243,007 rows carry a NULL `Customer ID` — till sales, guest checkout or
untracked wholesale.

**Fix:** excluded from `mv_sales_clean`. Not a judgement call: cohort, RFM,
churn and CLV are all customer-grain, and a sale that cannot be attributed to
anyone cannot participate.

**Caveat worth stating in any write-up:** these rows carry real revenue. Total
company revenue and *customer* revenue are therefore different numbers in this
project, and the gap is not small. `analytics.v_excluded_transactions`
quantifies it.

---

## Issue 3 — Cancellations and returns

Invoices prefixed `C` (19,494 lines) are cancellations, carrying negative
quantities that mirror an earlier sale.

**Fix:** excluded — both by the `invoice NOT LIKE 'C%'` rule and the
`quantity > 0` rule, which overlap heavily but are not identical (a few
negative-quantity rows appear on non-`C` invoices, and vice versa).

**Deliberate limitation:** the clean fact therefore shows **gross** revenue, not
net of returns. Matching a return to its original sale requires fuzzy joining on
customer + product + quantity with no reliable key, and would introduce more
error than it removes. Stated here rather than buried, because a reader
comparing these totals to a finance report needs to know why they differ.

---

## Issue 4 — Non-product line items

Not every invoice line is merchandise. The source mixes real SKUs with
operational entries:

| Code | Meaning |
| --- | --- |
| `POST`, `DOT`, `C2`, `C3` | Postage and carriage |
| `M`, `m` | Manual adjustment |
| `ADJUST`, `ADJUST2` | Stock-level correction |
| `D` | Discount |
| `S` | Samples |
| `B` | Bad debt adjustment |
| `BANK CHARGES` | Bank charges |
| `AMAZONFEE` | Amazon marketplace fee |
| `CRUK` | Charity donation |
| `PADS` | Packaging |
| `GIFT`, `gift_0001_*` | Gift vouchers |
| `DCGS*` | Non-standard / discount gift sets |

Some carry extreme values — `AMAZONFEE` and `B` rows reach five figures — so
they distort mean order value and any monetary quintile far out of proportion to
their row count.

**Fix:** `analytics.v_stock_code_classification` labels every distinct code
`product` or `service` with a human-readable reason. Real product codes match
`^[0-9]{5}[A-Za-z]*$` (e.g. `85048`, `79323P`, `85123A`). The classification is
a **view you can query**, not a hidden `WHERE` clause:

```sql
SELECT code_class, classification_reason, COUNT(*) AS codes
FROM analytics.v_stock_code_classification
GROUP BY 1, 2 ORDER BY 1, 3 DESC;
```

**Judgement call, flagged and quantified:** `DCGS*` codes are excluded as
non-standard SKUs, though they arguably represent real merchandise. Measured
impact: **157 rows, £1,154.72** across the entire two-year dataset — 0.007% of
clean revenue. The call is therefore immaterial either way, and reversing it is
a one-line change in the view. That is precisely why the rule lives in a view
rather than inside a `WHERE` clause.

The exclusions that actually matter by value are postage (£433k across 3,789
rows) and the accounting entries — `AMAZONFEE` (−£221k over 36 rows) and bad
debt `B` (−£148k over 6 rows). Six rows moving the top line by £148k is the
concrete argument for filtering service codes at all.

---

## Issue 5 — Missing descriptions

4,382 rows have a NULL `Description`, concentrated in adjustment rows.

**Fix:** none needed. No analysis in this repository keys on description, and
these rows are removed by other rules anyway. Documented so the reader knows it
was checked rather than missed.

---

## Issue 6 — Mixed types in the source

`Invoice` and `StockCode` arrive as *both* integers and strings from Excel
(`85048` vs `'79323P'`). Reading with naive type inference produces a mixed-type
column; forcing it numeric drops every alphanumeric code and every cancellation.

**Fix:** both are `text` in the landing table, and `scripts/xlsx_to_csv.py`
normalises Excel's float-formatted whole numbers (`13085.0` → `13085`) so
`customer_id` loads into an integer column cleanly.

---

## Issue 7 — Recency cannot use `CURRENT_DATE`

The dataset ends 2011-12-09. RFM recency, churn windows and CLV horizons anchored
to `CURRENT_DATE` would report every customer as over a decade dormant, and
every NTILE recency quintile would collapse.

**Fix:** `analytics.v_analysis_snapshot` derives the anchor from the data
(`MAX(invoice_date) + 1 day` = **2011-12-10**). Every recency calculation
references it. Results are identical whenever you run them.

---

## Cleaning funnel

Each rule is applied in order; a row is attributed to the *first* rule it
violates, so the steps sum exactly.

| Step | Rule | Rows removed | Remaining |
| --- | --- | ---: | ---: |
| 0 | Raw load | — | 1,067,371 |
| 1 | Cross-worksheet de-duplication | 22,523 | 1,044,848 |
| 2 | `customer_id IS NOT NULL` | 235,287 | 809,561 |
| 3 | `invoice NOT LIKE 'C%'` | 18,446 | 791,115 |
| 4 | `quantity > 0` | 0 | 791,115 |
| 5 | `price > 0` | 70 | 791,045 |
| 6 | Merchandise only | 2,858 | **788,187** |

**73.8%** of source rows survive into `analytics.mv_sales_clean`.

Two results in that table are worth reading carefully rather than skimming:

- **Step 4 removes nothing.** All 22,557 non-positive-quantity rows are *already*
  gone, caught by the missing-customer or cancellation rules. The
  `quantity > 0` predicate is a defensive guard, not a working filter. It stays
  because it costs nothing and protects the fact table if an upstream rule is
  ever relaxed — but claiming it removes returns would be false.
- **Step 6 removes far fewer rows than the service-code list suggests** (2,858,
  not the ~7,900 service-code rows in the de-duplicated data). Most non-product
  lines carry no customer ID and were already excluded at step 2.

Reconcile it yourself:

```sql
SELECT exclusion_reason, COUNT(*) AS rows_removed, ROUND(SUM(line_value), 2) AS value
FROM analytics.v_excluded_transactions
GROUP BY exclusion_reason ORDER BY exclusion_reason;
```

---

## Known limitations

Stated plainly, because a portfolio project that claims none is not credible.

1. **Gross, not net** — returns are excluded rather than matched to sales
   (Issue 3).
2. **Revenue, not margin** — no COGS in the source, so CLV is a revenue ranking,
   not profit.
3. **Unattributed revenue excluded** — 22.8% of rows (Issue 2).
4. **Two-year window** — cohorts from late 2011 are truncated, not
   underperforming. `months_observed` in `01_cohort_retention.sql` Query 4 makes
   this explicit.
5. **Predictive CLV is a heuristic** — a deliberately transparent
   AOV × frequency × horizon calculation, not BG/NBD or Gamma-Gamma, which are
   not expressible in practical SQL.
6. **One retailer, one channel** — a UK gift wholesaler with pronounced
   Q4 seasonality. Absolute benchmarks do not transfer to other businesses.
