-- =============================================================================
-- Bronze: append-only raw landing zone
-- -----------------------------------------------------------------------------
-- Design rules:
--   1. All source columns stored as TEXT — type-cast failures are a Silver concern.
--   2. Rows are never UPDATEd or DELETEd. Each pipeline run appends a new batch.
--   3. _batch_id (UUID) + _source_file + _ingested_at give full load lineage.
--      To replay or roll back a run: DELETE WHERE _batch_id = '<id>'.
-- =============================================================================

-- Sales: raw columns only (TransactionID…Quantity).
-- The Products merge that Power Query does happens in Silver, not here.
CREATE TABLE IF NOT EXISTS bronze.sales_raw (
    transaction_id  TEXT,
    order_date      TEXT,
    customer_id     TEXT,
    product_id      TEXT,
    quantity        TEXT,
    _ingested_at    TIMESTAMP DEFAULT now(),
    _source_file    TEXT,
    _batch_id       TEXT
);

CREATE TABLE IF NOT EXISTS bronze.products_raw (
    product_id      TEXT,
    product_name    TEXT,
    category        TEXT,
    unit_price      TEXT,
    _ingested_at    TIMESTAMP DEFAULT now(),
    _source_file    TEXT,
    _batch_id       TEXT
);

CREATE TABLE IF NOT EXISTS bronze.customers_raw (
    customer_id     TEXT,
    customer_name   TEXT,
    country         TEXT,
    segment         TEXT,
    _ingested_at    TIMESTAMP DEFAULT now(),
    _source_file    TEXT,
    _batch_id       TEXT
);

CREATE TABLE IF NOT EXISTS bronze.targets_raw (
    year            TEXT,
    category        TEXT,
    sales_target    TEXT,
    _ingested_at    TIMESTAMP DEFAULT now(),
    _source_file    TEXT,
    _batch_id       TEXT
);
