"""
Medallion pipeline: Bronze → Silver → Gold
Run: python pipeline/run_pipeline.py
"""

import os
import uuid
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

import pandas as pd
from dotenv import load_dotenv
from sqlalchemy import create_engine, text

load_dotenv(Path(__file__).parent.parent / ".env")

DATA_RAW = Path(__file__).parent.parent / "data" / "raw"
SQL_DIR  = Path(__file__).parent.parent / "sql"

BRONZE_MAPS = {
    "Sales": {
        "src":   "Sales.xlsx",
        "table": "bronze.sales_raw",
        # Read only the 5 raw Sales columns — Products merge is a Silver step,
        # matching how Power Query does it downstream.
        "rename": {
            "TransactionID": "transaction_id",
            "OrderDate":     "order_date",
            "CustomerID":    "customer_id",
            "ProductID":     "product_id",
            "Quantity":      "quantity",
        },
        # Excel reads date cells as Python datetimes; str() gives ISO or M/D/YYYY
        # depending on cell type. Normalize to YYYY-MM-DD before TEXT storage.
        "date_cols": ["order_date"],
    },
    "Products": {
        "src":   "Products.xlsx",
        "table": "bronze.products_raw",
        "rename": {
            "ProductID":   "product_id",
            "ProductName": "product_name",
            "Category":    "category",
            "UnitPrice":   "unit_price",
        },
    },
    "Customers": {
        "src":   "Customers.xlsx",
        "table": "bronze.customers_raw",
        "rename": {
            "CustomerID":   "customer_id",
            "CustomerName": "customer_name",
            "Country":      "country",
            "Segment":      "segment",
        },
    },
    "Targets": {
        "src":   "Targets.xlsx",
        "table": "bronze.targets_raw",
        "rename": {
            "Year":        "year",
            "Category":    "category",
            "SalesTarget": "sales_target",
        },
    },
}

SCD2_V1_START = date(2015, 1, 1)
SENTINEL      = date(9999, 12, 31)   # open-ended current row marker


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def get_engine():
    url = (
        f"postgresql+psycopg2://{os.getenv('DB_USER')}:{os.getenv('DB_PASSWORD')}"
        f"@{os.getenv('DB_HOST')}:{os.getenv('DB_PORT')}/{os.getenv('DB_NAME')}"
    )
    return create_engine(url)


def run_sql_file(engine, filename: str):
    sql = (SQL_DIR / filename).read_text()
    with engine.begin() as conn:
        conn.execute(text(sql))


# ---------------------------------------------------------------------------
# Phase 1: Excel → Bronze
# ---------------------------------------------------------------------------

def load_bronze(engine) -> str:
    """Append raw Excel data to bronze landing tables.

    Append-only: new UUID batch_id per run → any batch can be audited
    (SELECT … WHERE _batch_id = '<id>') or rolled back (DELETE WHERE …).
    All values land as TEXT; typing is Silver's job.
    """
    batch_id    = str(uuid.uuid4())
    ingested_at = datetime.now(timezone.utc)
    print(f"\n  batch_id = {batch_id}")

    for name, cfg in BRONZE_MAPS.items():
        df = pd.read_excel(DATA_RAW / cfg["src"])
        df = df[list(cfg["rename"].keys())]
        df = df.rename(columns=cfg["rename"])
        for col in cfg.get("date_cols", []):
            df[col] = pd.to_datetime(df[col]).dt.strftime("%Y-%m-%d")
        df = df.astype(str)
        df["_ingested_at"] = ingested_at
        df["_source_file"] = cfg["src"]
        df["_batch_id"]    = batch_id

        schema, tbl = cfg["table"].split(".")
        df.to_sql(tbl, engine, schema=schema, if_exists="append",
                  index=False, method="multi")
        print(f"  {cfg['table']:30s}  {len(df):>5} rows")

    return batch_id


# ---------------------------------------------------------------------------
# Phase 2: Bronze → Silver
# ---------------------------------------------------------------------------

def build_dim_customer(engine) -> None:
    """Populate silver.dim_customer as SCD Type 2.

    Algorithm (full TRUNCATE+rebuild → idempotent):
      1. Seed every customer as v1: valid_from=2015-01-01, is_current=True.
      2. Walk customer_changes.csv chronologically per customer:
           a. Expire current row:  valid_to = effective_date - 1, is_current=False
           b. Insert new version:  valid_from = effective_date,   is_current=True
    This mirrors what a dbt snapshot (strategy: timestamp) automates in production.
    SCD2 vs SCD1: SCD1 overwrites history; SCD2 preserves every state with date
    ranges, enabling point-in-time analytics (see sql/04_analytics_queries.sql Q4).
    """
    with engine.connect() as conn:
        customers = pd.read_sql(text("""
            SELECT DISTINCT ON (customer_id::INTEGER)
                customer_id::INTEGER  AS customer_id,
                customer_name,
                country,
                segment
            FROM bronze.customers_raw
            WHERE customer_id NOT IN ('None', 'nan', '')
            ORDER BY customer_id::INTEGER, _ingested_at DESC
        """), conn)

    changes = (
        pd.read_csv(DATA_RAW / "customer_changes.csv")
        .assign(effective_date=lambda df: pd.to_datetime(df["effective_date"]).dt.date)
        .sort_values(["CustomerID", "effective_date"])
        .reset_index(drop=True)
    )

    # Seed v1 for all 200 customers
    rows = [
        {
            "customer_id":   int(r.customer_id),
            "customer_name": r.customer_name,
            "country":       r.country,
            "segment":       r.segment,
            "valid_from":    SCD2_V1_START,
            "valid_to":      SENTINEL,
            "is_current":    True,
        }
        for r in customers.itertuples(index=False)
    ]
    df = pd.DataFrame(rows)

    # Apply each change event in order
    for _, chg in changes.iterrows():
        cid      = int(chg["CustomerID"])
        eff_date = chg["effective_date"]

        idx = df.index[(df["customer_id"] == cid) & df["is_current"]].tolist()
        if not idx:
            continue
        i = idx[0]

        # Expire the current version
        df.at[i, "valid_to"]   = eff_date - timedelta(days=1)
        df.at[i, "is_current"] = False
        name = df.at[i, "customer_name"]

        # Open new version
        df = pd.concat([df, pd.DataFrame([{
            "customer_id":   cid,
            "customer_name": name,
            "country":       chg["new_Country"],
            "segment":       chg["new_Segment"],
            "valid_from":    eff_date,
            "valid_to":      SENTINEL,
            "is_current":    True,
        }])], ignore_index=True)

    # Full replace (RESTART IDENTITY resets the serial customer_sk)
    with engine.begin() as conn:
        conn.execute(text("TRUNCATE TABLE silver.dim_customer RESTART IDENTITY"))

    df.to_sql("dim_customer", engine, schema="silver",
              if_exists="append", index=False, method="multi")

    n_multi = int((df.groupby("customer_id").size() > 1).sum())
    print(f"  silver.dim_customer          {len(df):>5} rows  "
          f"({n_multi} customers with >1 version)")


def transform_silver(engine) -> None:
    """Run silver transforms: type-cast + dedupe from bronze, then SCD2."""
    run_sql_file(engine, "02_silver_transform.sql")   # sales, products, targets
    build_dim_customer(engine)                         # SCD2 dim


# ---------------------------------------------------------------------------
# Phase 3: Silver → Gold
# ---------------------------------------------------------------------------

def build_gold(engine) -> None:
    """Promote silver tables to Gold with Power BI-compatible names.

    All Gold table/column names match the Power BI model spec exactly
    (double-quoted so PostgreSQL preserves mixed case).
    gold."Customers" = current-version-only (Option B) so the existing
    Sales → Customers many-to-one relationship needs zero Power BI changes.
    gold.dim_customer_history = full SCD2, used only by SQL analytics queries.
    """
    run_sql_file(engine, "03_gold_layer.sql")

    with engine.connect() as conn:
        for tbl in ['"Sales"', '"Products"', '"Customers"', '"Targets"',
                    'dim_customer_history']:
            n = conn.execute(text(f'SELECT COUNT(*) FROM gold.{tbl}')).scalar()
            print(f"  gold.{tbl:30s}  {n:>5} rows")


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main():
    engine = get_engine()

    print("=== Medallion Pipeline ===")
    print("\n[setup] Schemas + bronze DDL…")
    run_sql_file(engine, "00_schemas.sql")
    run_sql_file(engine, "01_bronze_load.sql")

    print("\n[Phase 1] Excel → Bronze")
    batch_id = load_bronze(engine)
    print(f"  Done. batch_id = {batch_id}")

    print("\n[Phase 2] Bronze → Silver")
    transform_silver(engine)
    print("  Done.")

    print("\n[Phase 3] Silver → Gold")
    build_gold(engine)
    print("  Done.")


if __name__ == "__main__":
    main()
