--Indexing.sql - EXPLAIN ANALYZE before and after adding indexes, evidence for the Indexing Report (Aima Shakeel)
\set ON_ERROR_STOP on
SET max_parallel_workers_per_gather = 0;  --no parallel plans so before and after are comparable

\echo step 1: indexes the warehouse already has
SELECT tablename, COUNT(*) AS indexes  --warehouse.sql already indexes every fact foreign key
FROM pg_indexes
WHERE schemaname = 'project_dw' AND tablename LIKE 'fact_%'
GROUP BY tablename
ORDER BY tablename;

\echo step 2: unindexed copies of the 3 big fact tables
DROP SCHEMA IF EXISTS project_perf CASCADE;  --scratch schema, so the real warehouse is not touched until step 9
CREATE SCHEMA project_perf;
CREATE TABLE project_perf.fact_payment         AS SELECT * FROM project_dw.fact_payment;  --create table as copies only the rows, no keys or indexes
CREATE TABLE project_perf.fact_rental          AS SELECT * FROM project_dw.fact_rental;
CREATE TABLE project_perf.fact_inventory_daily AS SELECT * FROM project_dw.fact_inventory_daily;
ANALYZE project_perf.fact_payment;  --fresh statistics for the planner
ANALYZE project_perf.fact_rental;
ANALYZE project_perf.fact_inventory_daily;

SELECT 'fact_payment' AS copy, COUNT(*) AS rows FROM project_perf.fact_payment
UNION ALL SELECT 'fact_rental', COUNT(*) FROM project_perf.fact_rental
UNION ALL SELECT 'fact_inventory_daily', COUNT(*) FROM project_perf.fact_inventory_daily;

\echo step 3: test queries and benchmark function
CREATE TABLE project_perf.tests (test_id INT PRIMARY KEY, title TEXT, sql TEXT);

INSERT INTO project_perf.tests VALUES  --the 5 queries we time
(1, 'Customer statement: all payments of one customer',
 $q$SELECT d.full_date, p.amount
    FROM project_perf.fact_payment p
    JOIN project_dw.dim_date d ON d.date_key = p.payment_date_key
    WHERE p.customer_key = 5
    ORDER BY d.full_date$q$),
(2, 'Stock history: every snapshot row of one film',
 $q$SELECT snapshot_date_key, store_key, copies_available
    FROM project_perf.fact_inventory_daily
    WHERE film_key = 100
    ORDER BY snapshot_date_key$q$),
(3, 'Late returns: late rentals per film in a two week window',
 $q$SELECT film_key, COUNT(*)
    FROM project_perf.fact_rental
    WHERE is_late = 1 AND rental_date_key BETWEEN 20050801 AND 20050815
    GROUP BY film_key$q$),
(4, 'Store revenue for July 2005',
 $q$SELECT store_key, SUM(amount)
    FROM project_perf.fact_payment
    WHERE payment_date_key BETWEEN 20050701 AND 20050731
    GROUP BY store_key$q$),
(5, 'Full revenue ROLLUP over all payments (query O1)',
 $q$SELECT s.country, f.category_name, f.film_key, SUM(p.amount)
    FROM project_perf.fact_payment p
    JOIN project_dw.dim_store s ON s.store_key = p.store_key
    JOIN project_dw.dim_film  f ON f.film_key  = p.film_key
    GROUP BY ROLLUP (s.country, f.category_name, f.film_key)$q$);

CREATE FUNCTION project_perf.bench(q TEXT, runs INT DEFAULT 7)  --runs explain analyze 7 times and returns cost, median time and scan types
RETURNS TABLE (est_cost NUMERIC, median_ms NUMERIC, scans TEXT)
LANGUAGE plpgsql AS $$
DECLARE
    plan  JSONB;
    times NUMERIC[] := '{}';
BEGIN
    FOR i IN 1..runs LOOP
        EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) ' || q INTO plan;  --plan comes back as json so we can read the numbers
        times := times || (plan -> 0 ->> 'Execution Time')::NUMERIC;
    END LOOP;
    est_cost := (plan -> 0 -> 'Plan' ->> 'Total Cost')::NUMERIC;  --planner's cost estimate
    SELECT ROUND(percentile_cont(0.5) WITHIN GROUP (ORDER BY t)::NUMERIC, 3)  --median so one slow run doesn't skew it
      INTO median_ms FROM unnest(times) AS t;
    SELECT string_agg(DISTINCT m[1], ', ' ORDER BY m[1])
      INTO scans
      FROM regexp_matches(plan::TEXT, '"Node Type": "([A-Za-z ]*Scan)"', 'g') AS m;  --every scan type in the plan
    RETURN NEXT;
END $$;

CREATE TABLE project_perf.bench_results (
    test_id   INT,
    state     TEXT,
    est_cost  NUMERIC,
    median_ms NUMERIC,
    scans     TEXT
);

\echo step 4: plans before indexing
SELECT 'EXPLAIN (ANALYZE, BUFFERS) ' || sql FROM project_perf.tests ORDER BY test_id  --each row is run as its own statement by \gexec
\gexec

\echo step 5: timings before indexing
INSERT INTO project_perf.bench_results  --save the before timings
SELECT t.test_id, 'before', b.est_cost, b.median_ms, b.scans
FROM project_perf.tests t, LATERAL project_perf.bench(t.sql) b;

SELECT test_id, state, est_cost, median_ms, scans FROM project_perf.bench_results WHERE state = 'before' ORDER BY test_id;

\echo step 6: creating the indexes
CREATE INDEX perf_pay_customer ON project_perf.fact_payment (customer_key);  --test 1: plain index on a foreign key
CREATE INDEX perf_inv_film_date ON project_perf.fact_inventory_daily (film_key, snapshot_date_key);  --test 2: composite, filter column first then the sort column
CREATE INDEX perf_rent_late ON project_perf.fact_rental (rental_date_key, film_key) WHERE is_late = 1;  --test 3: partial index, only late rentals are stored
CREATE INDEX perf_pay_cover ON project_perf.fact_payment (payment_date_key) INCLUDE (store_key, amount);  --test 4: covering index, query never has to read the table
CREATE INDEX perf_pay_store ON project_perf.fact_payment (store_key);  --test 5: fk indexes, to show they don't help a full scan
CREATE INDEX perf_pay_film  ON project_perf.fact_payment (film_key);
VACUUM ANALYZE project_perf.fact_payment;  --vacuum lets index only scans skip the table, analyze refreshes stats
VACUUM ANALYZE project_perf.fact_rental;
VACUUM ANALYZE project_perf.fact_inventory_daily;

\echo step 7: plans after indexing
SELECT 'EXPLAIN (ANALYZE, BUFFERS) ' || sql FROM project_perf.tests ORDER BY test_id
\gexec

\echo step 8: timings after indexing and the comparison
INSERT INTO project_perf.bench_results
SELECT t.test_id, 'after', b.est_cost, b.median_ms, b.scans
FROM project_perf.tests t, LATERAL project_perf.bench(t.sql) b;

SELECT t.test_id                                                   AS test,  --before vs after side by side
       t.title,
       b.scans                                                     AS scan_before,
       a.scans                                                     AS scan_after,
       b.est_cost                                                  AS cost_before,
       a.est_cost                                                  AS cost_after,
       ROUND(100.0 * (b.est_cost - a.est_cost) / b.est_cost, 0)    AS cost_saved_pct,
       b.median_ms                                                 AS ms_before,
       a.median_ms                                                 AS ms_after,
       ROUND(b.median_ms / NULLIF(a.median_ms, 0), 1)              AS speedup_x  --how many times faster
FROM project_perf.tests t
JOIN project_perf.bench_results b ON b.test_id = t.test_id AND b.state = 'before'
JOIN project_perf.bench_results a ON a.test_id = t.test_id AND a.state = 'after'
ORDER BY t.test_id;

\echo index sizes
SELECT c.relname                                   AS index_name,
       pg_size_pretty(pg_relation_size(c.oid))     AS index_size,
       t.relname                                   AS on_table,
       pg_size_pretty(pg_relation_size(t.oid))     AS table_size
FROM pg_index i
JOIN pg_class c ON c.oid = i.indexrelid
JOIN pg_class t ON t.oid = i.indrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'project_perf' AND c.relname LIKE 'perf_%'
ORDER BY c.relname;

\echo step 9: adding the useful indexes to project_dw

CREATE INDEX IF NOT EXISTS idx_fact_inv_film_date    ON project_dw.fact_inventory_daily (film_key, snapshot_date_key);  --these also live in warehouse.sql now, so a rebuild keeps them
CREATE INDEX IF NOT EXISTS idx_fact_rental_late      ON project_dw.fact_rental (rental_date_key, film_key) WHERE is_late = 1;
CREATE INDEX IF NOT EXISTS idx_fact_payment_date_cov ON project_dw.fact_payment (payment_date_key) INCLUDE (store_key, amount);
VACUUM ANALYZE project_dw.fact_payment;
VACUUM ANALYZE project_dw.fact_rental;
VACUUM ANALYZE project_dw.fact_inventory_daily;

SELECT indexname, tablename FROM pg_indexes
WHERE schemaname = 'project_dw' AND indexname IN ('idx_fact_inv_film_date', 'idx_fact_rental_late', 'idx_fact_payment_date_cov');
--cleanup once the report is finished: DROP SCHEMA project_perf CASCADE;
