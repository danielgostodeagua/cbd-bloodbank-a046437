-- =============================================================================
-- nosql/timeseries/timescale_queries.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: 4 time-series analytical queries using TimescaleDB time_bucket()
--          downsampling and cold-chain breach detection.
-- Requirements: F3
-- =============================================================================

-- -----------------------------------------------------------------------------
-- TS-Q1: Hourly downsampled temperature and humidity per storage unit (last 7d)
-- Business question: What are the hourly average, minimum, and maximum
--                    conditions inside each fridge, freezer, and agitator?
-- -----------------------------------------------------------------------------
SELECT
    time_bucket('1 hour', recorded_at) AS hour_bucket,
    storage_unit_code,
    unit_type,
    ROUND(AVG(temperature_c)::numeric, 2) AS avg_temp_c,
    ROUND(MIN(temperature_c)::numeric, 2) AS min_temp_c,
    ROUND(MAX(temperature_c)::numeric, 2) AS max_temp_c,
    ROUND(AVG(humidity_pct)::numeric, 1)  AS avg_humidity_pct,
    COUNT(*) AS readings
FROM telemetry.storage_telemetry
WHERE recorded_at >= NOW() - INTERVAL '7 days'
GROUP BY hour_bucket, storage_unit_code, unit_type
ORDER BY hour_bucket DESC, storage_unit_code ASC
LIMIT 48;

-- -----------------------------------------------------------------------------
-- TS-Q2: Cold-chain excursion alerts in 30-minute buckets
-- Business question: During which 30-minute windows did any storage unit step
--                    outside its safe target temperature band?
-- -----------------------------------------------------------------------------
SELECT
    time_bucket('30 minutes', recorded_at) AS alert_window,
    storage_unit_code,
    center_code,
    unit_type,
    target_min_temp_c,
    target_max_temp_c,
    ROUND(MIN(temperature_c)::numeric, 2) AS min_temp_c,
    ROUND(MAX(temperature_c)::numeric, 2) AS max_temp_c,
    COUNT(*) FILTER (
        WHERE temperature_c < target_min_temp_c
           OR temperature_c > target_max_temp_c
    ) AS out_of_range_readings,
    BOOL_OR(door_open) AS door_opened_in_window
FROM telemetry.storage_telemetry
GROUP BY
    alert_window, storage_unit_code, center_code, unit_type,
    target_min_temp_c, target_max_temp_c
HAVING COUNT(*) FILTER (
    WHERE temperature_c < target_min_temp_c
       OR temperature_c > target_max_temp_c
) > 0
ORDER BY alert_window ASC, storage_unit_code ASC;

-- -----------------------------------------------------------------------------
-- TS-Q3: Daily cold-chain stability summary per center and equipment type
-- Business question: Which days and centers experienced temperature breaches,
--                    and what percentage of daily readings stayed out of range?
-- -----------------------------------------------------------------------------
SELECT
    time_bucket('1 day', recorded_at)::date AS day_bucket,
    center_code,
    unit_type,
    COUNT(*) AS total_readings,
    COUNT(*) FILTER (
        WHERE temperature_c < target_min_temp_c
           OR temperature_c > target_max_temp_c
    ) AS breach_readings,
    ROUND(
        100.0 * COUNT(*) FILTER (
            WHERE temperature_c < target_min_temp_c
               OR temperature_c > target_max_temp_c
        ) / NULLIF(COUNT(*), 0),
        2
    ) AS breach_rate_pct,
    ROUND(AVG(temperature_c)::numeric, 2) AS avg_temp_c
FROM telemetry.storage_telemetry
GROUP BY day_bucket, center_code, unit_type
ORDER BY breach_readings DESC, day_bucket DESC, center_code ASC
LIMIT 30;

-- -----------------------------------------------------------------------------
-- TS-Q4: 6-hour rolling trend comparing door-open vs. door-closed readings
-- Business question: How much warmer are readings across each equipment type
--                    when doors are open compared to normal closed operation?
-- -----------------------------------------------------------------------------
SELECT
    time_bucket('6 hours', recorded_at) AS six_hour_bucket,
    unit_type,
    ROUND(AVG(temperature_c) FILTER (WHERE door_open = FALSE)::numeric, 2) AS avg_temp_closed_c,
    ROUND(AVG(temperature_c) FILTER (WHERE door_open = TRUE)::numeric, 2)  AS avg_temp_open_c,
    COUNT(*) FILTER (WHERE door_open = TRUE) AS door_open_events
FROM telemetry.storage_telemetry
GROUP BY six_hour_bucket, unit_type
ORDER BY six_hour_bucket DESC, unit_type ASC
LIMIT 30;
