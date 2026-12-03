--OLAP.sql - ROLLUP, CUBE and GROUPING SETS on the star schema, run Views.sql first (Aima Shakeel)
WITH rolled AS (  --O1 rollup: region > category > film revenue, region here = store country
    SELECT s.country                                        AS region,
           f.category_name                                  AS category,
           f.title                                          AS film,
           SUM(p.amount)                                    AS revenue,
           COUNT(*)                                         AS payments,
           GROUPING(s.country, f.category_name, f.film_key) AS lvl  --0 film, 1 category total, 3 region total, 7 grand total
    FROM project_dw.fact_payment p
    JOIN project_dw.dim_store s ON s.store_key = p.store_key
    JOIN project_dw.dim_film  f ON f.film_key  = p.film_key
    GROUP BY ROLLUP (s.country, f.category_name, (f.film_key, f.title))  --film_key and title count as one level
),
ranked AS (
    SELECT r.*,
           RANK() OVER (PARTITION BY region, category, lvl ORDER BY revenue DESC) AS film_rank,  --rank of each film inside its category
           ROUND(100.0 * revenue / MAX(revenue) FILTER (WHERE lvl = 3) OVER (PARTITION BY region), 1) AS pct_of_region  --share of the region total
    FROM rolled r
)
SELECT CASE lvl WHEN 0 THEN 'Film'
                WHEN 1 THEN 'Category total'
                WHEN 3 THEN 'Region total'
                ELSE 'Grand total' END   AS row_type,
       COALESCE(region, 'All regions')    AS region,
       COALESCE(category, 'All categories') AS category,
       COALESCE(film, 'All films')        AS film,
       revenue,
       payments,
       pct_of_region
FROM ranked
WHERE lvl > 0 OR film_rank <= 3  --totals use every film, but only the top 3 films per category are shown
ORDER BY ranked.region NULLS LAST, ranked.category NULLS LAST, lvl, film_rank;

WITH activity AS (  --O2 rollup: year > quarter > month, rentals and revenue
    SELECT rental_date_key AS date_key, rental_count AS rentals, 0::NUMERIC AS revenue  --rentals and payments stacked so neither is counted twice
    FROM project_dw.fact_rental
    UNION ALL
    SELECT payment_date_key, 0, amount
    FROM project_dw.fact_payment
),
rolled AS (
    SELECT d.year,
           d.quarter,
           d.month_number,
           MAX(d.month_name)                      AS month_name,
           SUM(a.rentals)                         AS rentals,
           SUM(a.revenue)                         AS revenue,
           GROUPING(d.year, d.quarter, d.month_number) AS lvl  --0 month, 1 quarter total, 3 year total, 7 grand total
    FROM activity a
    JOIN project_dw.dim_date d ON d.date_key = a.date_key
    GROUP BY ROLLUP (d.year, d.quarter, d.month_number)
)
SELECT CASE lvl WHEN 0 THEN 'Month' WHEN 1 THEN 'Quarter total' WHEN 3 THEN 'Year total' ELSE 'Grand total' END AS row_type,
       COALESCE(year::TEXT, 'All years')                       AS year,
       COALESCE('Q' || quarter, 'All quarters')                AS quarter,
       CASE WHEN lvl = 0 THEN month_name ELSE 'All months' END AS month,  --month name only on month rows
       rentals,
       revenue,
       ROUND(revenue / NULLIF(rentals, 0), 2)                  AS revenue_per_rental,
       ROUND(100.0 * revenue / MAX(revenue) FILTER (WHERE lvl = 7) OVER (), 1) AS pct_of_grand_total,
       CASE WHEN lvl = 0  --growth only for months, 2006 has just one day so year and quarter growth would mislead
            THEN ROUND(100.0 * (revenue - LAG(revenue) OVER w) / NULLIF(LAG(revenue) OVER w, 0), 1)
       END AS growth_vs_previous_month_pct
FROM rolled
WINDOW w AS (PARTITION BY lvl ORDER BY year, quarter, month_number)  --months compared with the previous month that has data
ORDER BY rolled.year NULLS LAST, rolled.quarter NULLS LAST, rolled.month_number NULLS LAST;

WITH rolled AS (  --O3 rollup: customer country > city, where they lived when they paid (scd2)
    SELECT c.country,
           c.city,
           COUNT(DISTINCT c.customer_id) AS customers,  --distinct customer_id so scd2 versions count once
           SUM(p.amount)                 AS revenue,
           GROUPING(c.country, c.city)   AS lvl  --0 city, 1 country total, 3 grand total
    FROM project_dw.fact_payment p
    JOIN project_dw.dim_customer c ON c.customer_key = p.customer_key
    GROUP BY ROLLUP (c.country, c.city)
),
ranked AS (
    SELECT r.*,
           RANK() OVER (PARTITION BY lvl ORDER BY revenue DESC)                 AS country_rank,
           RANK() OVER (PARTITION BY country, lvl ORDER BY revenue DESC)        AS city_rank
    FROM rolled r
),
final AS (
    SELECT k.*,
           MAX(CASE WHEN lvl = 1 THEN country_rank END) OVER (PARTITION BY country) AS parent_rank  --each city gets its country's rank
    FROM ranked k
)
SELECT CASE lvl WHEN 0 THEN 'City' WHEN 1 THEN 'Country total' ELSE 'Grand total' END AS row_type,
       COALESCE(country, 'All countries') AS country,
       COALESCE(city, 'All cities')       AS city,
       customers,
       revenue,
       ROUND(100.0 * revenue / MAX(revenue) FILTER (WHERE lvl = 3) OVER (), 1) AS pct_of_total
FROM final
WHERE lvl = 3  --grand total, top 5 countries, top 3 cities in each
   OR (lvl = 1 AND country_rank <= 5)
   OR (lvl = 0 AND parent_rank <= 5 AND city_rank <= 3)
ORDER BY parent_rank NULLS LAST, final.country NULLS LAST, lvl DESC, city_rank;

WITH activity AS (  --O4 cube: region x weekday/weekend
    SELECT r.rental_date_key AS date_key, r.store_key, r.rental_count AS rentals, 0::NUMERIC AS revenue
    FROM project_dw.fact_rental r
    UNION ALL
    SELECT p.payment_date_key, p.store_key, 0, p.amount
    FROM project_dw.fact_payment p
),
prepared AS (
    SELECT s.country AS region,
           CASE d.is_weekend WHEN 'Y' THEN 'Weekend' ELSE 'Weekday' END AS day_type,  --weekends look busier only because the data has partial tuesdays (see insights report)
           a.date_key, a.rentals, a.revenue
    FROM activity a
    JOIN project_dw.dim_store s ON s.store_key = a.store_key
    JOIN project_dw.dim_date  d ON d.date_key  = a.date_key
)
SELECT CASE WHEN GROUPING(region) = 1 THEN 'All regions'  ELSE region   END AS region,
       CASE WHEN GROUPING(day_type) = 1 THEN 'All days'   ELSE day_type END AS day_type,
       SUM(rentals)                                         AS rentals,
       SUM(revenue)                                         AS revenue,
       COUNT(DISTINCT date_key)                             AS active_days,
       ROUND(SUM(rentals) * 1.0 / COUNT(DISTINCT date_key), 1) AS rentals_per_active_day,  --per active day because there are fewer weekend days
       ROUND(SUM(revenue) / COUNT(DISTINCT date_key), 2)       AS revenue_per_active_day
FROM prepared
GROUP BY CUBE (region, day_type)  --every combination plus the grand total
ORDER BY GROUPING(region, day_type), region, day_type;

SELECT COALESCE(NULLIF(CONCAT_WS(' x ',  --O5 cube with 3 dimensions: region x customer segment x rating, 8 groupings
           CASE WHEN GROUPING(s.country) = 0 THEN 'Region' END,
           CASE WHEN GROUPING(v.value_segment) = 0 THEN 'Segment' END,
           CASE WHEN GROUPING(f.rating) = 0 THEN 'Rating' END), ''), 'Grand total') AS grouping_level,
       CASE WHEN GROUPING(s.country) = 1       THEN 'All regions'  ELSE s.country       END AS region,
       CASE WHEN GROUPING(v.value_segment) = 1 THEN 'All segments' ELSE v.value_segment END AS segment,
       CASE WHEN GROUPING(f.rating) = 1        THEN 'All ratings'  ELSE f.rating        END AS rating,
       SUM(p.amount)  AS revenue,
       COUNT(*)       AS payments,
       COUNT(DISTINCT c.customer_id) AS customers
FROM project_dw.fact_payment p
JOIN project_dw.dim_store    s ON s.store_key    = p.store_key
JOIN project_dw.dim_film     f ON f.film_key     = p.film_key
JOIN project_dw.dim_customer c ON c.customer_key = p.customer_key
JOIN project_reporting.vw_customer_analysis v ON v.customer_id = c.customer_id  --segment comes from the view
GROUP BY CUBE (s.country, v.value_segment, f.rating)
ORDER BY GROUPING(s.country, v.value_segment, f.rating) DESC,
         s.country, v.value_segment, f.rating;

SELECT CASE WHEN GROUPING(s.country) = 1 THEN 'All regions' ELSE s.country END AS region,  --O6 cube: late returns by region x rating
       CASE WHEN GROUPING(f.rating) = 1  THEN 'All ratings' ELSE f.rating  END AS rating,
       SUM(r.rental_count)  AS rentals,
       SUM(r.is_returned)   AS returned,
       SUM(r.is_late)       AS late,
       ROUND(100.0 * SUM(r.is_late) / NULLIF(SUM(r.is_returned), 0), 1) AS late_pct,  --rebuilt from counts at every level, not averaged
       ROUND(AVG(r.days_late) FILTER (WHERE r.is_late = 1), 1)          AS avg_days_late_when_late  --only rentals that were actually late
FROM project_dw.fact_rental r
JOIN project_dw.dim_store s ON s.store_key = r.store_key
JOIN project_dw.dim_film  f ON f.film_key  = r.film_key
GROUP BY CUBE (s.country, f.rating)
ORDER BY GROUPING(s.country, f.rating), s.country, f.rating;

SELECT CASE WHEN GROUPING(s.country, f.category_name) = 0 THEN 'Region x Category'  --O7 grouping sets: only the combinations we want
            WHEN GROUPING(s.country, f.rating) = 0        THEN 'Region x Rating'
            WHEN GROUPING(s.country) = 0                  THEN 'Region'
            ELSE 'Grand total' END                                  AS report,
       COALESCE(s.country, 'All regions')                           AS region,
       COALESCE(f.category_name, 'All categories')                   AS category,
       COALESCE(f.rating, 'All ratings')                            AS rating,
       SUM(p.amount)                                                AS revenue
FROM project_dw.fact_payment p
JOIN project_dw.dim_store s ON s.store_key = p.store_key
JOIN project_dw.dim_film  f ON f.film_key  = p.film_key
GROUP BY GROUPING SETS ((s.country, f.category_name),  --region x category, region x rating, region, grand total
                        (s.country, f.rating),
                        (s.country),
                        ())
ORDER BY GROUPING(s.country), report, s.country, f.category_name, f.rating;

WITH source AS (  --check: the grand totals must match the fact tables, all rows should say PASS
    SELECT (SELECT SUM(amount) FROM project_dw.fact_payment)       AS revenue,
           (SELECT SUM(rental_count) FROM project_dw.fact_rental)  AS rentals
),
rollup_total AS (
    SELECT SUM(p.amount) AS revenue
    FROM project_dw.fact_payment p
    JOIN project_dw.dim_store s ON s.store_key = p.store_key
    JOIN project_dw.dim_film  f ON f.film_key  = p.film_key
    GROUP BY ROLLUP (s.country, f.category_name, f.film_key)
    HAVING GROUPING(s.country, f.category_name, f.film_key) = 7  --keep only the grand total row
),
cube_total AS (
    SELECT SUM(rentals) AS rentals, SUM(revenue) AS revenue
    FROM (SELECT s.country AS region, d.is_weekend AS day_type, r.rental_count AS rentals, 0::NUMERIC AS revenue
          FROM project_dw.fact_rental r
          JOIN project_dw.dim_store s ON s.store_key = r.store_key
          JOIN project_dw.dim_date  d ON d.date_key  = r.rental_date_key
          UNION ALL
          SELECT s.country, d.is_weekend, 0, p.amount
          FROM project_dw.fact_payment p
          JOIN project_dw.dim_store s ON s.store_key = p.store_key
          JOIN project_dw.dim_date  d ON d.date_key  = p.payment_date_key) x
    GROUP BY CUBE (region, day_type)
    HAVING GROUPING(region, day_type) = 3  --keep only the grand total row
)
SELECT 'O1 rollup grand total = fact_payment revenue' AS check_name,
       CASE WHEN rt.revenue = s.revenue THEN 'PASS' ELSE 'FAIL' END AS result
FROM rollup_total rt, source s
UNION ALL
SELECT 'O4 cube grand total revenue = fact_payment revenue',
       CASE WHEN ct.revenue = s.revenue THEN 'PASS' ELSE 'FAIL' END
FROM cube_total ct, source s
UNION ALL
SELECT 'O4 cube grand total rentals = fact_rental rentals',
       CASE WHEN ct.rentals = s.rentals THEN 'PASS' ELSE 'FAIL' END
FROM cube_total ct, source s;
