-- Medallion schemas: bronze (raw landing) → silver (clean+typed) → gold (BI-ready)
CREATE SCHEMA IF NOT EXISTS bronze;
CREATE SCHEMA IF NOT EXISTS silver;
CREATE SCHEMA IF NOT EXISTS gold;
