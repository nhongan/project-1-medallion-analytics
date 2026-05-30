-- =============================================================================
-- Showcase analytics queries — Gold layer
-- Each query is self-contained and demonstrates a specific SQL technique.
-- Run these in pgAdmin or any Postgres client against the medallion_db database.
-- =============================================================================


-- ─────────────────────────────────────────────────────────────────────────────
-- Q1: Year-over-year revenue growth per category
-- Technique: LAG() window function over a yearly partition
-- Business question: Which categories are growing and which are slowing?
-- ─────────────────────────────────────────────────────────────────────────────
WITH yearly_revenue AS (
    SELECT
        EXTRACT(YEAR FROM s."OrderDate")::INTEGER  AS year,
        p."Category",
        SUM(s."Revenue")                           AS total_revenue
    FROM gold."Sales"    s
    JOIN gold."Products" p ON s."ProductID" = p."ProductID"
    GROUP BY 1, 2
)
SELECT
    year,
    "Category",
    ROUND(total_revenue, 2)                                               AS revenue,
    ROUND(LAG(total_revenue) OVER (PARTITION BY "Category" ORDER BY year), 2)
                                                                          AS prev_year_revenue,
    ROUND(
        100.0 * (total_revenue - LAG(total_revenue) OVER (PARTITION BY "Category" ORDER BY year))
        / NULLIF(LAG(total_revenue) OVER (PARTITION BY "Category" ORDER BY year), 0),
        1
    )                                                                     AS yoy_growth_pct
FROM yearly_revenue
ORDER BY "Category", year;


-- ─────────────────────────────────────────────────────────────────────────────
-- Q2: Running cumulative revenue by month
-- Technique: SUM() OVER (ORDER BY … ROWS UNBOUNDED PRECEDING)
-- Business question: How fast is the business compounding over time?
-- ─────────────────────────────────────────────────────────────────────────────
WITH monthly AS (
    SELECT
        DATE_TRUNC('month', "OrderDate")::DATE  AS month,
        SUM("Revenue")                          AS monthly_revenue
    FROM gold."Sales"
    GROUP BY 1
)
SELECT
    month,
    ROUND(monthly_revenue, 2)                           AS monthly_revenue,
    ROUND(
        SUM(monthly_revenue) OVER (
            ORDER BY month
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ),
        2
    )                                                   AS cumulative_revenue
FROM monthly
ORDER BY month;


-- ─────────────────────────────────────────────────────────────────────────────
-- Q3: Actual revenue vs target per year / category — with attainment %
-- Technique: CTE + LEFT JOIN + computed attainment ratio
-- Business question: Are we hitting targets? (SQL mirror of Power BI's
--   Target Achievement % = [Total Revenue] / [Total Target])
-- ─────────────────────────────────────────────────────────────────────────────
WITH category_revenue AS (
    SELECT
        EXTRACT(YEAR FROM s."OrderDate")::INTEGER  AS year,
        p."Category",
        SUM(s."Revenue")                           AS actual_revenue
    FROM gold."Sales"    s
    JOIN gold."Products" p ON s."ProductID" = p."ProductID"
    GROUP BY 1, 2
)
SELECT
    t."Year",
    t."Category",
    t."SalesTarget"                                                  AS target,
    ROUND(COALESCE(cr.actual_revenue, 0), 2)                        AS actual,
    ROUND(
        100.0 * COALESCE(cr.actual_revenue, 0)
        / NULLIF(t."SalesTarget", 0),
        1
    )                                                               AS attainment_pct,
    ROUND(COALESCE(cr.actual_revenue, 0) - t."SalesTarget", 2)     AS variance
FROM gold."Targets"   t
LEFT JOIN category_revenue cr
       ON cr.year      = t."Year"
      AND cr."Category" = t."Category"
ORDER BY t."Year", t."Category";


-- ─────────────────────────────────────────────────────────────────────────────
-- Q4: SCD2 point-in-time — revenue attributed to the segment the customer
--     ACTUALLY BELONGED TO at the time of each transaction
-- Technique: date-range JOIN on dim_customer_history
-- Business question: How much revenue did each segment generate, corrected for
--   customers who changed segment mid-period?
--
-- Why this matters: a current-snapshot join (Sales → gold."Customers") assigns
--   ALL of a migrated customer's historical revenue to their CURRENT segment.
--   PIT attribution is the only way to know the true historical segment mix.
-- ─────────────────────────────────────────────────────────────────────────────

-- Part A: point-in-time revenue per segment (accurate)
WITH pit AS (
    SELECT
        d."Segment",
        ROUND(SUM(s."Revenue"), 2)  AS pit_revenue
    FROM gold."Sales" s
    JOIN gold.dim_customer_history d
      ON  s."CustomerID" = d."CustomerID"
      AND s."OrderDate"  BETWEEN d.valid_from AND d.valid_to
    GROUP BY d."Segment"
),
-- Part B: naive current-snapshot revenue per segment (inflated/deflated)
snap AS (
    SELECT
        c."Segment",
        ROUND(SUM(s."Revenue"), 2)  AS snap_revenue
    FROM gold."Sales"     s
    JOIN gold."Customers" c ON s."CustomerID" = c."CustomerID"
    GROUP BY c."Segment"
)
SELECT
    pit."Segment",
    pit.pit_revenue,
    snap.snap_revenue,
    ROUND(pit.pit_revenue - snap.snap_revenue, 2)  AS attribution_error
FROM pit
JOIN snap USING ("Segment")
ORDER BY pit."Segment";


-- ─────────────────────────────────────────────────────────────────────────────
-- Q5: Top 3 customers by revenue per country per year
-- Technique: RANK() OVER (PARTITION BY country, year ORDER BY revenue DESC)
-- Business question: Who are the top customers in each market each year?
-- ─────────────────────────────────────────────────────────────────────────────
WITH ranked AS (
    SELECT
        c."Country",
        EXTRACT(YEAR FROM s."OrderDate")::INTEGER  AS year,
        s."CustomerID",
        c."CustomerName",
        ROUND(SUM(s."Revenue"), 2)                 AS total_revenue,
        RANK() OVER (
            PARTITION BY c."Country",
                         EXTRACT(YEAR FROM s."OrderDate")::INTEGER
            ORDER BY SUM(s."Revenue") DESC
        )                                          AS revenue_rank
    FROM gold."Sales"     s
    JOIN gold."Customers" c ON s."CustomerID" = c."CustomerID"
    GROUP BY c."Country",
             EXTRACT(YEAR FROM s."OrderDate")::INTEGER,
             s."CustomerID",
             c."CustomerName"
)
SELECT
    "Country",
    year,
    revenue_rank,
    "CustomerName",
    total_revenue
FROM ranked
WHERE revenue_rank <= 3
ORDER BY "Country", year, revenue_rank;
