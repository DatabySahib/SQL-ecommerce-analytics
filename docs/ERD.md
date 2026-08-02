# Data Model & Entity Relationship Diagram

## 1. The shape of the source data

Online Retail II ships as a **single flat table** — one row per invoice line —
with no foreign keys, no lookup tables and no constraints. Everything is
denormalised into the transaction log:

| Column        | Type      | Grain it describes |
| ------------- | --------- | ------------------ |
| `Invoice`     | text      | order              |
| `StockCode`   | text      | product            |
| `Description` | text      | product            |
| `Quantity`    | integer   | invoice **line**   |
| `InvoiceDate` | timestamp | order              |
| `Price`       | numeric   | invoice line       |
| `Customer ID` | integer   | customer           |
| `Country`     | text      | customer           |

Three distinct entities — customer, order, product — are folded into one table.
The modelled layer's job is to pull them back apart.

## 2. Layered architecture

```
                    ┌──────────────────────────────┐
   online_retail_II │   scripts/xlsx_to_csv.py     │  the only non-SQL step
        .xlsx  ───▶ │   (workbook ──▶ flat CSV)    │
                    └───────────────┬──────────────┘
                                    │  \copy
                                    ▼
╔════════════════════════════════════════════════════════════════════════╗
║  RAW LAYER — verbatim, nothing removed                                 ║
║  ┌──────────────────────────────────────────────────────────────────┐  ║
║  │  raw.online_retail_raw                          1,067,371 rows   │  ║
║  │  ─────────────────────────────────────────────────────────────   │  ║
║  │  invoice        text        stock_code    text                   │  ║
║  │  description    text        quantity      integer                │  ║
║  │  invoice_date   timestamp   price         numeric(12,4)          │  ║
║  │  customer_id    integer     country       text                   │  ║
║  │  source_sheet   text  ◀── lineage: which worksheet               │  ║
║  │  source_row_id  integer ◀── lineage: row ordinal within sheet    │  ║
║  └──────────────────────────────────────────────────────────────────┘  ║
╚════════════════════════════════════════════════════════════════════════╝
                                    │
                                    ▼
╔════════════════════════════════════════════════════════════════════════╗
║  MODELLED LAYER — analytics schema                                     ║
║                                                                        ║
║  ┌──────────────────────────────┐   ┌───────────────────────────────┐  ║
║  │ v_transactions_deduped       │   │ v_stock_code_classification   │  ║
║  │ ──────────────────────────── │   │ ───────────────────────────── │  ║
║  │ removes the 22,523 rows      │   │ stock_code       (PK)         │  ║
║  │ duplicated across the two    │──▶│ code_class   product|service  │  ║
║  │ worksheets, via a two-stage  │   │ classification_reason         │  ║
║  │ ROW_NUMBER()                 │   └───────────────┬───────────────┘  ║
║  │             1,044,848 rows   │                   │                  ║
║  └──────────────┬───────────────┘                   │                  ║
║                 │      ┌────────────────────────────┘                  ║
║                 ▼      ▼                                               ║
║  ┌──────────────────────────────┐   ┌───────────────────────────────┐  ║
║  │ ★ mv_sales_clean             │   │ v_excluded_transactions       │  ║
║  │   MATERIALIZED VIEW          │   │ ───────────────────────────── │  ║
║  │ ──────────────────────────── │   │ every dropped row + the rule  │  ║
║  │ invoice        stock_code    │   │ that dropped it (audit trail) │  ║
║  │ description    quantity      │   └───────────────────────────────┘  ║
║  │ invoice_date   invoice_day   │                                      ║
║  │ invoice_month  price         │   THE SINGLE SOURCE OF TRUTH         ║
║  │ line_revenue   customer_id   │   registered customers, completed    ║
║  │ country                      │   orders, positive qty & price,      ║
║  │              788,187 rows    │   merchandise only                   ║
║  └──────────────┬───────────────┘                                      ║
║                 │                                                      ║
║      ┌──────────┼───────────────────────┐                              ║
║      ▼          ▼                       ▼                              ║
║  ┌─────────────────────┐  ┌──────────────────────┐                     ║
║  │ v_analysis_snapshot │  │ v_orders             │                     ║
║  │ ─────────────────── │  │ ──────────────────── │                     ║
║  │ the "as of" date    │  │ invoice        (PK)  │                     ║
║  │ 2011-12-10          │  │ customer_id    (FK)  │                     ║
║  │ 1 row               │  │ ordered_at           │                     ║
║  └─────────────────────┘  │ order_date           │                     ║
║                           │ order_month          │                     ║
║                           │ line_items           │                     ║
║                           │ total_units          │                     ║
║                           │ order_value          │                     ║
║                           │        36,594 orders │                     ║
║                           └──────────┬───────────┘                     ║
║                                      │  N orders : 1 customer          ║
║                                      ▼                                 ║
║                           ┌──────────────────────┐                     ║
║                           │ v_customer_profile   │                     ║
║                           │ ──────────────────── │                     ║
║                           │ customer_id    (PK)  │                     ║
║                           │ country              │                     ║
║                           │ first_purchase_date  │                     ║
║                           │ last_purchase_date   │                     ║
║                           │ cohort_month         │                     ║
║                           │ total_orders         │                     ║
║                           │ lifetime_revenue     │                     ║
║                           │ avg_order_value      │                     ║
║                           │ lifetime_units       │                     ║
║                           │ customer_tenure_days │                     ║
║                           │      5,852 customers │                     ║
║                           └──────────┬───────────┘                     ║
╚══════════════════════════════════════┼═════════════════════════════════╝
                                       │
        ┌──────────────┬───────────────┼───────────────┐
        ▼              ▼               ▼               ▼
   ┌──────────┐  ┌──────────┐   ┌───────────┐   ┌──────────┐
   │ 01       │  │ 02       │   │ 03        │   │ 04       │
   │ cohort   │  │ RFM      │   │ churn     │   │ CLV      │
   │ retention│  │ segments │   │ detection │   │ analytics│
   └──────────┘  └──────────┘   └───────────┘   └──────────┘
```

## 3. Logical entity relationships

The flat source implies this normalised model. The `analytics` views reconstruct
it without physically splitting the table — appropriate for an analytical
workload, where a well-indexed wide fact beats a star schema you have to
re-join on every query.

```
   ┌───────────────┐             ┌───────────────┐            ┌───────────────┐
   │   CUSTOMER    │             │     ORDER     │            │    PRODUCT    │
   ├───────────────┤             ├───────────────┤            ├───────────────┤
   │ customer_id PK│  1       N  │ invoice    PK │  1      N  │ stock_code PK │
   │ country       │─────────────│ customer_id FK│────────────│ description   │
   │ cohort_month  │   places    │ ordered_at    │  contains  │ code_class    │
   └───────────────┘             │ order_value   │            └───────────────┘
                                 └───────┬───────┘                    ▲
                                         │                            │
                                         │      ┌─────────────────┐   │
                                         └──────│  INVOICE LINE   │───┘
                                          1   N ├─────────────────┤ N   1
                                                │ invoice      FK │
                                                │ stock_code   FK │
                                                │ quantity        │
                                                │ price           │
                                                │ line_revenue    │
                                                └─────────────────┘
                                                 ← the grain of
                                                   mv_sales_clean
```

**Cardinalities**

| Relationship             | Cardinality | Enforced by                       |
| ------------------------ | ----------- | --------------------------------- |
| Customer → Order         | 1 : N       | `v_orders.customer_id`            |
| Order → Invoice line     | 1 : N       | `mv_sales_clean.invoice`          |
| Product → Invoice line   | 1 : N       | `mv_sales_clean.stock_code`       |
| Customer → Cohort month  | N : 1       | `v_customer_profile.cohort_month` |

## 4. Why a materialized view for the fact table

`mv_sales_clean` sits behind a two-stage window function over 1.07M rows. Left
as a plain view, that de-duplication would re-execute on **every** reference —
and the four query files reference it roughly twenty times between them.

| | Plain view | Materialized view |
| --- | --- | --- |
| De-dup cost | every query | once, at refresh |
| Indexable | no | yes (`03_indexes.sql`) |
| Freshness | always current | needs `REFRESH` |

The source is a static historical extract, so staleness is a non-issue and the
trade is entirely one-sided. On a live feed you would schedule:

```sql
REFRESH MATERIALIZED VIEW CONCURRENTLY analytics.mv_sales_clean;
```

`CONCURRENTLY` avoids an exclusive lock and is why `03_indexes.sql` creates a
UNIQUE index on the view — PostgreSQL requires one.

## 5. Grain reference

Getting the grain wrong is the most common source of silently incorrect retail
analytics — counting invoice lines as orders inflates purchase frequency
several-fold and corrupts RFM, churn and CLV together.

| Object                 | One row = | Use for |
| ---------------------- | --------- | ------- |
| `raw.online_retail_raw`| invoice line (with duplicates) | auditing only |
| `v_transactions_deduped` | invoice line | data-quality checks |
| `mv_sales_clean`       | invoice line | revenue, products, baskets |
| `v_orders`             | **order**  | frequency, AOV, purchase gaps |
| `v_customer_profile`   | **customer** | cohorts, RFM, churn, CLV |
