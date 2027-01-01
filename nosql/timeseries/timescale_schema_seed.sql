-- =============================================================================
-- nosql/timeseries/timescale_schema_seed.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Create a TimescaleDB hypertable for cold-chain storage telemetry
--          and generate 60,480 timestamped readings (24 units x 2,520 points,
--          every 10 minutes over 17.5 days), above the 50,000-point requirement.
-- Requirements: F3
-- Target: PostgreSQL + TimescaleDB 2.x (standalone or same server)
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS timescaledb;

CREATE SCHEMA IF NOT EXISTS telemetry;

CREATE TABLE IF NOT EXISTS telemetry.storage_telemetry (
    recorded_at       TIMESTAMPTZ      NOT NULL,
    storage_unit_code VARCHAR(30)      NOT NULL,
    center_code       VARCHAR(20)      NOT NULL,
    unit_type         VARCHAR(25)      NOT NULL,
    temperature_c     DOUBLE PRECISION NOT NULL,
    humidity_pct      DOUBLE PRECISION NOT NULL,
    door_open         BOOLEAN          NOT NULL,
    target_min_temp_c DOUBLE PRECISION NOT NULL,
    target_max_temp_c DOUBLE PRECISION NOT NULL,

    CONSTRAINT chk_telemetry_unit_type
        CHECK (unit_type IN ('refrigerator', 'freezer', 'platelet_agitator')),
    CONSTRAINT chk_telemetry_humidity
        CHECK (humidity_pct BETWEEN 0 AND 100),
    CONSTRAINT chk_telemetry_target_range
        CHECK (target_max_temp_c > target_min_temp_c)
);

-- Convert table into a TimescaleDB hypertable partitioned by recorded_at
SELECT create_hypertable(
    'telemetry.storage_telemetry',
    'recorded_at',
    if_not_exists => TRUE,
    chunk_time_interval => INTERVAL '1 day'
);

-- Composite index for per-unit time-range queries
CREATE INDEX IF NOT EXISTS idx_storage_telemetry_unit_time
    ON telemetry.storage_telemetry (storage_unit_code, recorded_at DESC);

-- Clear previous synthetic load so the script can be re-run cleanly
TRUNCATE TABLE telemetry.storage_telemetry;

-- Generate 24 storage units x 2,520 timestamps (10-minute intervals) = 60,480 rows.
-- Intentional out-of-range spikes simulate door-open or compressor events on
-- FRG-REG-N, FRG-FIX-BRG, FRZ-HQ-01, and PLT-REG-S.
WITH centers(center_code) AS (
    VALUES
        ('CTR-HQ-01'), ('CTR-REG-N'), ('CTR-REG-C'), ('CTR-REG-S'),
        ('CTR-FIX-BRG'), ('CTR-FIX-MAI'), ('CTR-FIX-AVR'), ('CTR-FIX-VIS')
),
units AS (
    SELECT
        'FRG-' || REPLACE(center_code, 'CTR-', '') AS storage_unit_code,
        center_code,
        'refrigerator' AS unit_type,
        2.0::double precision AS target_min_temp_c,
        6.0::double precision AS target_max_temp_c,
        3.8::double precision AS base_temp_c,
        48.0::double precision AS base_hum_pct
    FROM centers
    UNION ALL
    SELECT
        'FRZ-' || REPLACE(center_code, 'CTR-', ''),
        center_code,
        'freezer',
        -30.0, -18.0, -24.0, 22.0
    FROM centers
    UNION ALL
    SELECT
        'PLT-' || REPLACE(center_code, 'CTR-', ''),
        center_code,
        'platelet_agitator',
        20.0, 24.0, 22.0, 44.0
    FROM centers
),
ticks AS (
    SELECT
        step,
        (NOW() - INTERVAL '17 days 12 hours') + (step * INTERVAL '10 minutes') AS recorded_at
    FROM generate_series(0, 2519) AS step
)
INSERT INTO telemetry.storage_telemetry (
    recorded_at, storage_unit_code, center_code, unit_type,
    temperature_c, humidity_pct, door_open,
    target_min_temp_c, target_max_temp_c
)
SELECT
    t.recorded_at,
    u.storage_unit_code,
    u.center_code,
    u.unit_type,
    ROUND((
        u.base_temp_c
        + 0.6 * SIN(t.step / 18.0)
        + (((t.step * 17 + LENGTH(u.storage_unit_code)) % 11) - 5) * 0.08
        + CASE
            WHEN u.storage_unit_code = 'FRG-REG-N'   AND t.step BETWEEN 420 AND 438 THEN 4.3
            WHEN u.storage_unit_code = 'FRG-FIX-BRG' AND t.step BETWEEN 1210 AND 1222 THEN 3.6
            WHEN u.storage_unit_code = 'FRZ-HQ-01'   AND t.step BETWEEN 1800 AND 1815 THEN 9.2
            WHEN u.storage_unit_code = 'PLT-REG-S'   AND t.step BETWEEN 2100 AND 2110 THEN 3.4
            ELSE 0.0
          END
    )::numeric, 2)::double precision AS temperature_c,
    ROUND((
        u.base_hum_pct
        + 2.5 * COS(t.step / 24.0)
        + CASE WHEN t.step % 97 = 0 THEN 6.0 ELSE 0.0 END
    )::numeric, 1)::double precision AS humidity_pct,
    (
        (t.step % 97 = 0)
        OR (u.storage_unit_code = 'FRG-REG-N' AND t.step BETWEEN 420 AND 426)
        OR (u.storage_unit_code = 'FRG-FIX-BRG' AND t.step BETWEEN 1210 AND 1214)
    ) AS door_open,
    u.target_min_temp_c,
    u.target_max_temp_c
FROM units u
CROSS JOIN ticks t;

-- Verify point count (expected: 60,480)
SELECT COUNT(*) AS total_points,
       MIN(recorded_at) AS first_reading,
       MAX(recorded_at) AS last_reading
FROM telemetry.storage_telemetry;
