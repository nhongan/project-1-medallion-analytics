# Project 1 — Medallion Sales Analytics Pipeline

> **Re-architecting an Excel-bound Power BI dashboard into a layered Bronze → Silver → Gold pipeline on PostgreSQL, with SCD Type 2 customer history and a Star/Snowflake Gold layer that Power BI reads directly.**

---

## Context

A SE-Asia retail business tracks sales across **4 countries** (Indonesia, Malaysia, Singapore, Thailand), **3 customer segments** (Consumer, Corporate, Small Business), and **4 product categories** (Electronics, Furniture, Accessories, Stationery) over **10 years (2015–2024)**.

The existing reporting stack: 4 Excel files → Power BI Desktop, with all 19 DAX measures, a snowflake data model (Targets bridges to fact via Year + Category), and time-intelligence visuals hand-built on top.

---

## Problem

| Pain point | Impact |
|---|---|
| Excel as the data source | No audit trail, no version control, no incremental loads |
| No historical tracking | Customer segment changes silently overwrite the past (SCD1) — segment revenue attribution is wrong for any customer who ever changed |
| No layering | Business logic (joins, type casts, deduplication) lives in Power Query, invisible and untestable |
| No SQL analytics | The 19 DAX measures are correct but impossible to query from outside Power BI |

---

## Architecture

![Medallion Architecture](assets/architecture.png)

```
Excel (data/raw/)
   │
   ▼  python pipeline/run_pipeline.py
Bronze  ─  raw landing, append-only (TEXT cols, _ingested_at, _source_file, _batch_id)
   │
   ▼  type cast, dedupe, SCD2
Silver  ─  typed tables + dim_customer (SCD Type 2, 255 rows, 35 customers with history)
   │
   ▼  promote with exact PBI column names
Gold    ─  "Sales", "Products", "Customers" (current), "Targets" + dim_customer_history
   │
   ▼  Power BI repoints 4 import tables from Excel → gold schema
Power BI  ─  19 DAX measures + all visuals unchanged
```

### Layer rationale

| Layer | Rule | Why |
|---|---|---|
| **Bronze** | Append-only, all TEXT | Never lose raw data; any batch rollback-able via `DELETE WHERE _batch_id = '<uuid>'` |
| **Silver** | Typed, deduped, SCD2 | Enforce schema once, at the medallion boundary; history tracked here |
| **Gold** | BI-ready, names match PBI spec | Power BI reads here; column names byte-for-byte identical so no DAX changes needed |

---

## Tech Stack

| Tool | Role |
|---|---|
| **PostgreSQL 17** | Data warehouse — all 3 medallion schemas |
| **SQL** | DDL, window functions (LAG, SUM OVER, RANK), CTEs, SCD2 |
| **Python 3.12** — pandas, SQLAlchemy, python-dotenv, Faker | Pipeline orchestration, Excel ingest, SCD2 logic |
| **Power BI Desktop** | Visualization — snowflake model, 19 DAX measures, time-intelligence |
| **SCD Type 2** | Customer dimension history — segment + country change tracking |

---

## How to Run

```bash
# 1. Clone and install
pip install -r requirements.txt

# 2. Configure credentials
cp .env.example .env        # fill in DB_USER / DB_PASSWORD

# 3. Drop the 4 Excel files in data/raw/
#    Sales.xlsx  Products.xlsx  Customers.xlsx  Targets.xlsx

# 4. Generate change events (makes SCD2 meaningful)
python data/generate_change_events.py

# 5. Run the full pipeline: Bronze → Silver → Gold
python pipeline/run_pipeline.py
```

Expected output:
```
[Phase 1] Excel → Bronze
  bronze.sales_raw        5000 rows
  bronze.products_raw       10 rows
  bronze.customers_raw     200 rows
  bronze.targets_raw        40 rows

[Phase 2] Bronze → Silver
  silver.dim_customer      255 rows  (35 customers with >1 version)

[Phase 3] Silver → Gold
  gold."Sales"            5000 rows
  gold."Products"           10 rows
  gold."Customers"         200 rows
  gold."Targets"            40 rows
  gold.dim_customer_history 255 rows
```

Then follow [`docs/powerbi_repoint_guide.md`](docs/powerbi_repoint_guide.md) to re-point Power BI.

---

## Data Model

```
Sales ─── CustomerID ──────► Customers
  │
  └── ProductID ────────────► Products
        │                       │
        │                       └── Category ──► Category (DAX)
        │
Sales ── OrderDate ──────────► Date (CALENDARAUTO)
                                  │
                                  └── Year ──────► Year (DAX)
                                                     │
                                                     └──── Targets (Year + Category)
```

Snowflake design: **Targets** does not join directly to Sales — it bridges via the `Year` and `Category` DAX-computed tables. This is why `Category Target Distribution %` works correctly even when filtered by year.

The three calculated tables (`Date`, `Year`, `Category`) are DAX-generated (`CALENDARAUTO`, `DISTINCT(SELECTCOLUMNS(…))`) and auto-regenerate on every model refresh. They are deliberately **not** in the Gold schema.

---

## SCD Type 2 — Customer History

### What it is

SCD2 preserves every state a dimension record ever had, with effective date ranges:

```
customer_id  segment        country      valid_from   valid_to     is_current
29           Corporate      Singapore    2015-01-01   2017-04-30   False
29           Consumer       Thailand     2017-05-01   2023-07-06   False
29           Corporate      Indonesia    2023-07-07   9999-12-31   True
```

Without this, assigning revenue to CustomerID 29 uses today's segment (Corporate/Indonesia), silently mis-attributing 8 years of Singapore/Consumer purchases.

### Option B (why Power BI is untouched)

A naive SCD2 dimension (multiple rows per CustomerID) would turn the Sales → Customers relationship into many-to-many, breaking all DAX measures that use `RELATED()` or `CALCULATE(... ALL(Customers))`.

This project uses **Option B**:

- `gold."Customers"` = **current version only** (`is_current = TRUE`), one row per CustomerID — Power BI connects here, relationship stays many-to-one, zero model changes.
- `gold.dim_customer_history` = **full SCD2** — used only by SQL analytics to prove point-in-time attribution works.

> **Production note:** The standard approach (Option A) is to add a surrogate key (`customer_sk`) to the fact table, join to the SCD2 dim, and rebuild the Power BI model with a new relationship. Option B is chosen here to demonstrate SCD2 at the SQL layer while preserving the existing dashboard with zero rework.

---

## Key SQL Queries

All queries in [`sql/04_analytics_queries.sql`](sql/04_analytics_queries.sql):

| # | Question | Technique |
|---|---|---|
| Q1 | YoY revenue growth per category | `LAG()` window function |
| Q2 | Running cumulative revenue by month | `SUM() OVER (… ROWS UNBOUNDED PRECEDING)` |
| Q3 | Actual vs target + attainment % | CTE + LEFT JOIN — SQL mirror of `Target Achievement %` DAX |
| Q4 | Revenue by segment as it was at transaction time | SCD2 date-range join: `OrderDate BETWEEN valid_from AND valid_to` |
| Q5 | Top 3 customers per country per year | `RANK() OVER (PARTITION BY country, year)` |

---

## Business Insights

> Based on 5,000 transactions, 2015–2024, across 4 SE-Asia markets.

**Electronics is the core — and the only one close to sustainable:**

| Category | Total Revenue | 2024 Attainment |
|---|---|---|
| Electronics | $3,695,950 (70%) | 37.5% |
| Furniture | $1,296,900 (25%) | 11.8% |
| Accessories | $224,630 (4%) | 1.8% |
| Stationery | $35,860 (1%) | 0.3% |

**Targets are systematically over-set.** Electronics reaches ~50% at best; Accessories and Stationery fail by 98%+. The target-setting process needs recalibration against historical baseline — current targets appear to be aspirational rather than operationally grounded.

**Universal 2024 revenue decline across all markets:**

| Country | 2023 | 2024 | Change |
|---|---|---|---|
| Thailand | $148,060 | $127,130 | -14% |
| Indonesia | $135,335 | $95,895 | -29% |
| Malaysia | $132,525 | $102,400 | -23% |
| Singapore | $115,330 | $98,450 | -15% |

The synchronised decline across all 4 markets suggests a macro or demand-side factor rather than a country-specific issue — worth cross-referencing against external data.

**SCD2 reveals hidden attribution error.** Naive snapshot logic (using current segment) overstates Small Business revenue by ~$45K and understates Consumer and Corporate by ~$22K each. For a 10-year cohort analysis, the error compounds.

**Recommendations:**
1. Realign targets to 1.2–1.5× the 3-year average actual — the current gap kills team morale and makes the metric meaningless.
2. Double down on Electronics + Consumer — the highest-revenue pairing; protect margin, expand SKUs.
3. Investigate the 2024 cross-market decline — macro, competitive, or data quality issue?
4. Diversify toward B2B (Corporate + Small Business) — currently underweight relative to target mix.

---

## Dashboard

> Screenshot will be added after Power BI repoint is complete (see [`docs/powerbi_repoint_guide.md`](docs/powerbi_repoint_guide.md)).

![Dashboard](assets/dashboard_screenshot.png)

---

## Production Notes

This project uses **plain PostgreSQL** with a hand-rolled Medallion pattern to keep the stack legible and portable. In a production data platform:

| This project | Production equivalent |
|---|---|
| Bronze append tables | Delta Lake Bronze tables — ACID transactions, `_delta_log` audit trail |
| Silver TRUNCATE+rebuild | Delta Lake `MERGE INTO` or dbt incremental models |
| `build_dim_customer()` in Python | `dbt snapshot` (SCD2 strategy: `timestamp`) |
| Gold VIEWs or CTAS | Delta Lake Gold tables served via Unity Catalog |
| Manual `pipeline/run_pipeline.py` | Apache Airflow DAG or Azure Data Factory pipeline |

**Apache Spark and Delta Lake are not used in this project.** The Medallion architecture is implemented directly in SQL and Python to demonstrate the underlying pattern without framework abstraction.

---

## Repository Structure

```
project-1-medallion-analytics/
├── README.md
├── requirements.txt
├── .env.example
├── .gitignore
├── data/
│   ├── raw/                        # 4 Excel source files + customer_changes.csv
│   └── generate_change_events.py   # synthetic SCD2 change events (seed=42)
├── sql/
│   ├── 00_schemas.sql              # CREATE SCHEMA bronze / silver / gold
│   ├── 01_bronze_load.sql          # append-only raw landing DDL
│   ├── 02_silver_transform.sql     # typed tables + SCD2 DDL
│   ├── 03_gold_layer.sql           # BI-ready Gold tables (PBI-exact names)
│   └── 04_analytics_queries.sql    # 5 showcase window + SCD2 queries
├── pipeline/
│   └── run_pipeline.py             # Bronze → Silver → Gold orchestration
├── assets/
│   ├── architecture.png
│   └── dashboard_screenshot.png    # add after Power BI repoint
└── docs/
    ├── dax_measures.tmdl           # all 19 DAX measures (portfolio artifact)
    └── powerbi_repoint_guide.md    # step-by-step GUI guide for Parallels/PBI
```
