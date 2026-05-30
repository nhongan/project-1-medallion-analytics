-- =============================================================================
-- Silver: typed, deduped, conformed tables
-- =============================================================================
-- Design rules:
--   • Cast all TEXT bronze columns to proper types here, not earlier.
--   • Dedupe by business key, keeping the latest ingested batch
--     (ROW_NUMBER OVER … ORDER BY _ingested_at DESC).
--   • TRUNCATE + INSERT on every run → fully idempotent silver rebuild.
--   • silver.dim_customer DDL lives here; SCD2 population is in run_pipeline.py
--     because the multi-step expire-then-insert pattern needs procedural logic.
--     In production this would be a dbt snapshot or a MERGE-based incremental.
-- =============================================================================

-- ── silver.sales ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS silver.sales (
    transaction_id  INTEGER     NOT NULL,
    order_date      DATE        NOT NULL,
    customer_id     INTEGER     NOT NULL,
    product_id      INTEGER     NOT NULL,
    quantity        INTEGER     NOT NULL,
    _loaded_at      TIMESTAMP   DEFAULT now()
);

TRUNCATE TABLE silver.sales;

-- Latest bronze batch wins per transaction_id (handles re-loads without dupes)
WITH ranked AS (
    SELECT *,
           ROW_NUMBER() OVER (
               PARTITION BY transaction_id::INTEGER
               ORDER BY _ingested_at DESC
           ) AS rn
    FROM bronze.sales_raw
    WHERE transaction_id NOT IN ('None', 'nan', '')
      AND order_date     NOT IN ('None', 'nan', '')
)
INSERT INTO silver.sales (transaction_id, order_date, customer_id, product_id, quantity)
SELECT
    transaction_id::INTEGER,
    -- Bronze may hold M/D/YYYY (old) or YYYY-MM-DD (normalized pipeline).
    -- Handle both; SUBSTRING(...,1,10) strips the time component from ISO strings.
    CASE
        WHEN order_date ~ '^\d{4}-\d{2}-\d{2}'
        THEN SUBSTRING(order_date, 1, 10)::DATE
        ELSE TO_DATE(order_date, 'MM/DD/YYYY')
    END,
    customer_id::INTEGER,
    product_id::INTEGER,
    quantity::INTEGER
FROM ranked
WHERE rn = 1;


-- ── silver.products ───────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS silver.products (
    product_id      INTEGER     NOT NULL,
    product_name    TEXT        NOT NULL,
    category        TEXT        NOT NULL,
    unit_price      INTEGER     NOT NULL,
    _loaded_at      TIMESTAMP   DEFAULT now()
);

TRUNCATE TABLE silver.products;

WITH ranked AS (
    SELECT *,
           ROW_NUMBER() OVER (
               PARTITION BY product_id::INTEGER
               ORDER BY _ingested_at DESC
           ) AS rn
    FROM bronze.products_raw
    WHERE product_id NOT IN ('None', 'nan', '')
)
INSERT INTO silver.products (product_id, product_name, category, unit_price)
SELECT
    product_id::INTEGER,
    product_name,
    category,
    unit_price::INTEGER
FROM ranked
WHERE rn = 1;


-- ── silver.targets ────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS silver.targets (
    year            INTEGER     NOT NULL,
    category        TEXT        NOT NULL,
    sales_target    INTEGER     NOT NULL,
    _loaded_at      TIMESTAMP   DEFAULT now()
);

TRUNCATE TABLE silver.targets;

WITH ranked AS (
    SELECT *,
           ROW_NUMBER() OVER (
               PARTITION BY year::INTEGER, category
               ORDER BY _ingested_at DESC
           ) AS rn
    FROM bronze.targets_raw
    WHERE year     NOT IN ('None', 'nan', '')
      AND category NOT IN ('None', 'nan', '')
)
INSERT INTO silver.targets (year, category, sales_target)
SELECT
    year::INTEGER,
    category,
    sales_target::INTEGER
FROM ranked
WHERE rn = 1;


-- ── silver.dim_customer (SCD Type 2) ─────────────────────────────────────────
-- customer_sk : surrogate key (never exposed to Power BI — Gold shows CustomerID only)
-- valid_to = '9999-12-31' sentinel for current rows (avoids IS NULL in range queries)
-- is_current  : fast filter for Gold current-only view
-- Populated by run_pipeline.py::build_dim_customer()
CREATE TABLE IF NOT EXISTS silver.dim_customer (
    customer_sk     SERIAL      PRIMARY KEY,
    customer_id     INTEGER     NOT NULL,
    customer_name   TEXT        NOT NULL,
    country         TEXT        NOT NULL,
    segment         TEXT        NOT NULL,
    valid_from      DATE        NOT NULL,
    valid_to        DATE        NOT NULL DEFAULT '9999-12-31',
    is_current      BOOLEAN     NOT NULL DEFAULT TRUE
);
