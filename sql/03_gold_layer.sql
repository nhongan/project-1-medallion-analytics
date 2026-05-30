-- =============================================================================
-- Gold layer: BI-ready tables whose names MATCH the Power BI model exactly.
-- =============================================================================
-- All identifiers are double-quoted to preserve mixed case.
-- PostgreSQL lowercases unquoted names; without quotes "Sales" → "sales" and
-- the Power BI connection would fail to resolve the table reference.
--
-- ⚠ DO NOT create Date, Year, or Category tables here.
--   Those are DAX-computed (CALENDARAUTO / DISTINCT / SELECTCOLUMNS) and
--   auto-regenerate in Power BI whenever the 4 import tables are refreshed.
--
-- Tradeoff note (Gold."Sales" column scope):
--   Gold."Sales" carries the 5 base Sales columns + pre-computed Revenue.
--   It does NOT replicate the Products merge (ProductName, Category) or the
--   Year-Month calculated column — those stay as Power Query / DAX steps that
--   run downstream of the source table.  Reason: keeping Gold lean avoids
--   denormalization; Power Query's existing merge step continues to work with
--   zero changes by just re-pointing its source from Excel → Postgres.
--   If you ever want a fully-flat Sales table for SQL consumers, add those
--   columns to a separate gold.sales_flat view rather than widening "Sales".
-- =============================================================================

-- ── gold."Sales" ─────────────────────────────────────────────────────────────
-- Revenue pre-computed here for SQL analytics (Q1-Q3 in 04_analytics_queries).
-- Quantity and UnitPrice are preserved on their respective tables so the DAX
-- measure  Total Revenue = SUMX(Sales, [Quantity] * RELATED(Products[UnitPrice]))
-- continues to work without any changes to the Power BI model.
CREATE TABLE IF NOT EXISTS gold."Sales" (
    "TransactionID"  INTEGER        NOT NULL,
    "OrderDate"      DATE           NOT NULL,
    "CustomerID"     INTEGER        NOT NULL,
    "ProductID"      INTEGER        NOT NULL,
    "Quantity"       INTEGER        NOT NULL,
    "Revenue"        NUMERIC(12, 2) NOT NULL
);

TRUNCATE TABLE gold."Sales";

INSERT INTO gold."Sales"
    ("TransactionID", "OrderDate", "CustomerID", "ProductID", "Quantity", "Revenue")
SELECT
    s.transaction_id                            AS "TransactionID",
    s.order_date                                AS "OrderDate",
    s.customer_id                               AS "CustomerID",
    s.product_id                                AS "ProductID",
    s.quantity                                  AS "Quantity",
    (s.quantity * p.unit_price)::NUMERIC(12, 2) AS "Revenue"
FROM silver.sales    s
JOIN silver.products p ON s.product_id = p.product_id;


-- ── gold."Products" ──────────────────────────────────────────────────────────
-- UnitPrice kept here → DAX Total Revenue measure can RELATED() into this table.
CREATE TABLE IF NOT EXISTS gold."Products" (
    "ProductID"    INTEGER  NOT NULL,
    "ProductName"  TEXT     NOT NULL,
    "Category"     TEXT     NOT NULL,
    "UnitPrice"    INTEGER  NOT NULL
);

TRUNCATE TABLE gold."Products";

INSERT INTO gold."Products" ("ProductID", "ProductName", "Category", "UnitPrice")
SELECT product_id, product_name, category, unit_price
FROM silver.products;


-- ── gold."Customers" (Option B: current version only) ────────────────────────
-- Power BI connects here: exactly one row per CustomerID.
-- This keeps Sales.CustomerID → Customers.CustomerID as a many-to-one
-- relationship, identical to the original Excel model — zero DAX changes needed.
-- Full SCD2 history lives in gold.dim_customer_history for SQL analytics only.
-- Production note: Option A (surrogate key on the fact) is the standard; Option B
-- is chosen here to preserve the Power BI model with no remodelling effort.
CREATE TABLE IF NOT EXISTS gold."Customers" (
    "CustomerID"    INTEGER  NOT NULL,
    "CustomerName"  TEXT     NOT NULL,
    "Country"       TEXT     NOT NULL,
    "Segment"       TEXT     NOT NULL
);

TRUNCATE TABLE gold."Customers";

INSERT INTO gold."Customers" ("CustomerID", "CustomerName", "Country", "Segment")
SELECT customer_id, customer_name, country, segment
FROM silver.dim_customer
WHERE is_current = TRUE;


-- ── gold."Targets" ───────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS gold."Targets" (
    "Year"         INTEGER  NOT NULL,
    "Category"     TEXT     NOT NULL,
    "SalesTarget"  INTEGER  NOT NULL
);

TRUNCATE TABLE gold."Targets";

INSERT INTO gold."Targets" ("Year", "Category", "SalesTarget")
SELECT year, category, sales_target
FROM silver.targets;


-- ── gold.dim_customer_history (SCD2 showcase — SQL analytics only) ────────────
-- Not wired to Power BI. Used by analytics query Q4 to prove point-in-time
-- segment attribution: JOIN ON OrderDate BETWEEN valid_from AND valid_to.
CREATE TABLE IF NOT EXISTS gold.dim_customer_history (
    customer_sk     INTEGER  NOT NULL,
    "CustomerID"    INTEGER  NOT NULL,
    "CustomerName"  TEXT     NOT NULL,
    "Country"       TEXT     NOT NULL,
    "Segment"       TEXT     NOT NULL,
    valid_from      DATE     NOT NULL,
    valid_to        DATE     NOT NULL,
    is_current      BOOLEAN  NOT NULL
);

TRUNCATE TABLE gold.dim_customer_history;

INSERT INTO gold.dim_customer_history
    (customer_sk, "CustomerID", "CustomerName", "Country", "Segment",
     valid_from, valid_to, is_current)
SELECT
    customer_sk, customer_id, customer_name, country, segment,
    valid_from, valid_to, is_current
FROM silver.dim_customer;
