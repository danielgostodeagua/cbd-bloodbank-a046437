-- =============================================================================
-- 05_functions_procedures.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Business-logic PL/pgSQL functions (3) and procedures (2) using
--          IN/OUT/INOUT parameters, RETURNS TABLE, explicit cursor WITH HOLD,
--          RAISE EXCEPTION, specific EXCEPTION handler, and COMMIT control.
-- Requirements: B1, B2, B3, B4, B5
-- Target: PostgreSQL 16+
-- =============================================================================

SET search_path TO bloodbank, public;

-- =============================================================================
-- FUNCTION 1: fn_donor_eligibility_status (IN + OUT parameters)
-- Checks whether a donor can donate today based on administrative eligibility,
-- minimum age (18), and sex-specific cooldown (90 days M / 120 days F).
-- =============================================================================
CREATE OR REPLACE FUNCTION fn_donor_eligibility_status(
    IN  p_donor_id    INTEGER,
    OUT o_is_eligible BOOLEAN,
    OUT o_next_date   DATE,
    OUT o_reason      TEXT
)
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_donor        RECORD;
    v_last_don     TIMESTAMPTZ;
    v_cooldown_int INTERVAL;
    v_eligible_ts  TIMESTAMPTZ;
BEGIN
    SELECT donor_id, date_of_birth, biological_sex, is_eligible
    INTO v_donor
    FROM bloodbank.donors
    WHERE donor_id = p_donor_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Donor ID % does not exist.', p_donor_id
            USING ERRCODE = 'no_data_found';
    END IF;

    IF NOT v_donor.is_eligible THEN
        o_is_eligible := FALSE;
        o_next_date   := NULL;
        o_reason      := 'Donor is administratively marked as ineligible.';
        RETURN;
    END IF;

    IF v_donor.date_of_birth > (CURRENT_DATE - INTERVAL '18 years')::date THEN
        o_is_eligible := FALSE;
        o_next_date   := (v_donor.date_of_birth + INTERVAL '18 years')::date;
        o_reason      := 'Donor is under the minimum age of 18 years.';
        RETURN;
    END IF;

    v_cooldown_int := CASE
        WHEN v_donor.biological_sex = 'M' THEN INTERVAL '90 days'
        ELSE INTERVAL '120 days'
    END;

    SELECT MAX(donation_date)
    INTO v_last_don
    FROM bloodbank.donations
    WHERE donor_id = p_donor_id;

    IF v_last_don IS NULL THEN
        o_is_eligible := TRUE;
        o_next_date   := CURRENT_DATE;
        o_reason      := 'Eligible (no prior donations recorded).';
        RETURN;
    END IF;

    v_eligible_ts := v_last_don + v_cooldown_int;

    IF NOW() >= v_eligible_ts THEN
        o_is_eligible := TRUE;
        o_next_date   := CURRENT_DATE;
        o_reason      := 'Eligible (cooldown period satisfied).';
    ELSE
        o_is_eligible := FALSE;
        o_next_date   := CEIL(EXTRACT(EPOCH FROM (v_eligible_ts - NOW())) / 86400.0)::integer
                         + CURRENT_DATE;
        o_reason      := FORMAT(
            'Still in cooldown period (%s days required since %s).',
            CASE WHEN v_donor.biological_sex = 'M' THEN 90 ELSE 120 END,
            v_last_don::date
        );
    END IF;
END;
$$;

COMMENT ON FUNCTION fn_donor_eligibility_status(INTEGER) IS
    'Evaluates whether a donor is cleared to donate today (age, status, 90d/120d cooldown).';

-- =============================================================================
-- FUNCTION 2: fn_find_compatible_units (RETURNS TABLE)
-- Returns available non-expired blood bags compatible with a recipient blood
-- group and component type, ordered FEFO (First Expired, First Out).
-- =============================================================================
CREATE OR REPLACE FUNCTION fn_find_compatible_units(
    p_recipient_group_code VARCHAR,
    p_component_type       VARCHAR,
    p_limit                INTEGER DEFAULT 10
)
RETURNS TABLE (
    unit_id           INTEGER,
    unit_code         VARCHAR,
    donor_blood_group VARCHAR,
    storage_unit_code VARCHAR,
    center_name       VARCHAR,
    volume_ml         INTEGER,
    expires_at        TIMESTAMPTZ,
    hours_until_exp   NUMERIC
)
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_recipient_group_id SMALLINT;
BEGIN
    IF p_component_type NOT IN ('red_cells', 'plasma', 'platelets') THEN
        RAISE EXCEPTION 'Invalid component type "%". Expected red_cells, plasma, or platelets.',
            p_component_type
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF p_limit IS NULL OR p_limit <= 0 OR p_limit > 200 THEN
        RAISE EXCEPTION 'Limit (%) must be between 1 and 200.', p_limit
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    SELECT bg.blood_group_id
    INTO v_recipient_group_id
    FROM bloodbank.blood_groups bg
    WHERE bg.code = UPPER(TRIM(p_recipient_group_code));

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown blood group code "%".', p_recipient_group_code
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    RETURN QUERY
    SELECT
        bu.unit_id,
        bu.unit_code,
        donor_bg.code AS donor_blood_group,
        su.code AS storage_unit_code,
        cc.name AS center_name,
        bu.volume_ml,
        bu.expires_at,
        ROUND(EXTRACT(EPOCH FROM (bu.expires_at - NOW())) / 3600.0, 1) AS hours_until_exp
    FROM bloodbank.blood_units bu
    JOIN bloodbank.blood_groups donor_bg ON donor_bg.blood_group_id = bu.blood_group_id
    JOIN bloodbank.storage_units su ON su.storage_unit_id = bu.storage_unit_id
    JOIN bloodbank.collection_centers cc ON cc.center_id = su.center_id
    WHERE bu.component_type = p_component_type
      AND bu.status = 'available'
      AND bu.expires_at > NOW()
      AND (
            (p_component_type = 'red_cells' AND EXISTS (
                SELECT 1
                FROM bloodbank.blood_compatibility bc
                WHERE bc.donor_group_id = bu.blood_group_id
                  AND bc.recipient_group_id = v_recipient_group_id
            ))
         OR (p_component_type <> 'red_cells' AND bu.blood_group_id = v_recipient_group_id)
      )
    ORDER BY bu.expires_at ASC, bu.unit_id ASC
    LIMIT p_limit;
END;
$$;

COMMENT ON FUNCTION fn_find_compatible_units(VARCHAR, VARCHAR, INTEGER) IS
    'Returns compatible available non-expired bags ordered FEFO for allocation.';

-- =============================================================================
-- FUNCTION 3: fn_stock_coverage_report (RETURNS TABLE)
-- Computes current usable stock coverage in days per blood group and component
-- against an estimated daily consumption rate, classifying supply risk.
-- =============================================================================
CREATE OR REPLACE FUNCTION fn_stock_coverage_report(
    p_daily_usage_estimate NUMERIC DEFAULT 2.0
)
RETURNS TABLE (
    blood_group      VARCHAR,
    component_type   VARCHAR,
    available_bags   BIGINT,
    expiring_in_48h  BIGINT,
    days_of_coverage NUMERIC,
    risk_level       TEXT
)
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
    IF p_daily_usage_estimate IS NULL OR p_daily_usage_estimate <= 0 THEN
        RAISE EXCEPTION 'Daily usage estimate must be greater than zero (got %).',
            p_daily_usage_estimate
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    RETURN QUERY
    WITH combos AS (
        SELECT bg.blood_group_id, bg.code, c.component_type
        FROM bloodbank.blood_groups bg
        CROSS JOIN (VALUES ('red_cells'), ('plasma'), ('platelets')) AS c(component_type)
    )
    SELECT
        cm.code AS blood_group,
        cm.component_type::varchar,
        COUNT(bu.unit_id) AS available_bags,
        COUNT(bu.unit_id) FILTER (
            WHERE bu.expires_at <= NOW() + INTERVAL '48 hours'
        ) AS expiring_in_48h,
        ROUND(COUNT(bu.unit_id)::numeric / p_daily_usage_estimate, 1) AS days_of_coverage,
        CASE
            WHEN COUNT(bu.unit_id) = 0 THEN 'STOCKOUT'
            WHEN COUNT(bu.unit_id)::numeric / p_daily_usage_estimate < 3 THEN 'CRITICAL'
            WHEN COUNT(bu.unit_id)::numeric / p_daily_usage_estimate < 7 THEN 'LOW'
            ELSE 'HEALTHY'
        END AS risk_level
    FROM combos cm
    LEFT JOIN bloodbank.blood_units bu
      ON bu.blood_group_id = cm.blood_group_id
     AND bu.component_type = cm.component_type
     AND bu.status = 'available'
     AND bu.expires_at > NOW()
    GROUP BY cm.blood_group_id, cm.code, cm.component_type
    ORDER BY cm.component_type, days_of_coverage ASC, cm.code ASC;
END;
$$;

COMMENT ON FUNCTION fn_stock_coverage_report(NUMERIC) IS
    'Estimates days of stock coverage and flags STOCKOUT/CRITICAL/LOW/HEALTHY categories.';

-- =============================================================================
-- PROCEDURE 1: sp_expire_stale_units (INOUT + explicit cursor WITH HOLD + COMMIT)
-- Sweeps bags stuck in 'quarantine' or 'available' past their expiration time,
-- marks them 'expired' row by row via an explicit cursor, and commits in
-- batches of 100 rows so large sweeps do not hold long locks.
-- Note: Must be called outside an explicit BEGIN...COMMIT block (autocommit).
--       Uses WITH HOLD because regular cursors close on COMMIT in PostgreSQL.
-- =============================================================================
CREATE OR REPLACE PROCEDURE sp_expire_stale_units(
    INOUT p_expired_count INTEGER DEFAULT 0
)
LANGUAGE plpgsql
AS $$
DECLARE
    cur_expired NO SCROLL CURSOR WITH HOLD FOR
        SELECT unit_id
        FROM bloodbank.blood_units
        WHERE status IN ('quarantine', 'available')
          AND expires_at <= NOW()
        ORDER BY expires_at ASC, unit_id ASC;

    v_unit_id   INTEGER;
    v_batch_cnt INTEGER := 0;
BEGIN
    p_expired_count := COALESCE(p_expired_count, 0);

    OPEN cur_expired;
    LOOP
        FETCH cur_expired INTO v_unit_id;
        EXIT WHEN NOT FOUND;

        -- Re-check status defensively (FOR UPDATE is disallowed with WITH HOLD)
        UPDATE bloodbank.blood_units
        SET status = 'expired',
            updated_at = NOW()
        WHERE unit_id = v_unit_id
          AND status IN ('quarantine', 'available')
          AND expires_at <= NOW();

        IF FOUND THEN
            p_expired_count := p_expired_count + 1;
            v_batch_cnt := v_batch_cnt + 1;

            -- Commit periodically to release row locks in large maintenance runs
            IF v_batch_cnt % 100 = 0 THEN
                COMMIT;
            END IF;
        END IF;
    END LOOP;

    CLOSE cur_expired;
    COMMIT;
END;
$$;

COMMENT ON PROCEDURE sp_expire_stale_units(INOUT INTEGER) IS
    'Expires overdue quarantine/available bags using a WITH HOLD cursor and batch COMMIT.';

-- =============================================================================
-- PROCEDURE 2: sp_allocate_unit_to_request (IN + OUT + FOR UPDATE + EXCEPTION)
-- Atomically reserves a specific compatible blood bag for a hospital request.
-- Always locks blood_requests before blood_units to prevent deadlocks, and
-- translates unique_violation (uq_active_unit_allocation) into a clear error.
-- Note: Does not COMMIT internally so callers can compose it with SAVEPOINTs.
--       Derived counters (allocated_units, current_unit_count) are updated
--       automatically by triggers defined in 06_triggers.sql.
-- =============================================================================
CREATE OR REPLACE PROCEDURE sp_allocate_unit_to_request(
    IN  p_request_id    INTEGER,
    IN  p_unit_id       INTEGER,
    OUT p_allocation_id INTEGER
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_req        RECORD;
    v_unit       RECORD;
    v_compatible BOOLEAN;
    v_actor      VARCHAR(63);
BEGIN
    -- Fixed lock order: request first, then unit
    SELECT request_id, blood_group_id, component_type,
           quantity_requested, allocated_units, status
    INTO v_req
    FROM bloodbank.blood_requests
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Request ID % does not exist.', p_request_id
            USING ERRCODE = 'no_data_found';
    END IF;

    IF v_req.status NOT IN ('pending', 'partially_fulfilled') THEN
        RAISE EXCEPTION 'Request ID % cannot accept allocations (status: %).',
            p_request_id, v_req.status
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_req.allocated_units >= v_req.quantity_requested THEN
        RAISE EXCEPTION 'Request ID % is already fully allocated (%/% units).',
            p_request_id, v_req.allocated_units, v_req.quantity_requested
            USING ERRCODE = 'check_violation';
    END IF;

    SELECT unit_id, unit_code, blood_group_id, component_type, status, expires_at
    INTO v_unit
    FROM bloodbank.blood_units
    WHERE unit_id = p_unit_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Blood unit ID % does not exist.', p_unit_id
            USING ERRCODE = 'no_data_found';
    END IF;

    IF v_unit.status <> 'available' THEN
        RAISE EXCEPTION 'Blood unit % is not available (current status: %).',
            v_unit.unit_code, v_unit.status
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_unit.expires_at <= NOW() THEN
        RAISE EXCEPTION 'Blood unit % expired at % and cannot be allocated.',
            v_unit.unit_code, v_unit.expires_at
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_unit.component_type <> v_req.component_type THEN
        RAISE EXCEPTION 'Component mismatch: unit % is %, but request % needs %.',
            v_unit.unit_code, v_unit.component_type, p_request_id, v_req.component_type
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_req.component_type = 'red_cells' THEN
        SELECT EXISTS (
            SELECT 1
            FROM bloodbank.blood_compatibility bc
            WHERE bc.donor_group_id = v_unit.blood_group_id
              AND bc.recipient_group_id = v_req.blood_group_id
        ) INTO v_compatible;
    ELSE
        v_compatible := (v_unit.blood_group_id = v_req.blood_group_id);
    END IF;

    IF NOT v_compatible THEN
        RAISE EXCEPTION 'Incompatible blood group between unit % and request %.',
            v_unit.unit_code, p_request_id
            USING ERRCODE = 'check_violation';
    END IF;

    v_actor := COALESCE(NULLIF(current_setting('role', true), 'none'), SESSION_USER);

    -- Specific EXCEPTION block catching concurrent/duplicate active allocation
    BEGIN
        INSERT INTO bloodbank.request_allocations (
            request_id, unit_id, allocation_status, allocated_at, allocated_by
        )
        VALUES (
            p_request_id, p_unit_id, 'reserved', NOW(), v_actor
        )
        RETURNING allocation_id INTO p_allocation_id;
    EXCEPTION
        WHEN unique_violation THEN
            RAISE EXCEPTION
                'Blood unit % already has an active allocation and cannot be double-booked.',
                v_unit.unit_code
                USING ERRCODE = 'unique_violation';
    END;

    UPDATE bloodbank.blood_units
    SET status = 'reserved',
        updated_at = NOW()
    WHERE unit_id = p_unit_id;
END;
$$;

COMMENT ON PROCEDURE sp_allocate_unit_to_request(IN INTEGER, IN INTEGER, OUT INTEGER) IS
    'Validates, locks, and reserves one compatible blood bag for a hospital request.';

-- -----------------------------------------------------------------------------
-- Least-privilege execution grants
-- (PostgreSQL grants EXECUTE to PUBLIC by default, so revoke it explicitly.)
-- -----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION fn_donor_eligibility_status(INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_find_compatible_units(VARCHAR, VARCHAR, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_stock_coverage_report(NUMERIC) FROM PUBLIC;
REVOKE ALL ON PROCEDURE sp_expire_stale_units(INOUT INTEGER) FROM PUBLIC;
REVOKE ALL ON PROCEDURE sp_allocate_unit_to_request(IN INTEGER, IN INTEGER, OUT INTEGER) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION fn_donor_eligibility_status(INTEGER) TO bloodbank_app;
GRANT EXECUTE ON FUNCTION fn_find_compatible_units(VARCHAR, VARCHAR, INTEGER) TO bloodbank_app, bloodbank_analyst;
GRANT EXECUTE ON FUNCTION fn_stock_coverage_report(NUMERIC) TO bloodbank_app, bloodbank_analyst;
GRANT EXECUTE ON PROCEDURE sp_expire_stale_units(INOUT INTEGER) TO bloodbank_app;
GRANT EXECUTE ON PROCEDURE sp_allocate_unit_to_request(IN INTEGER, IN INTEGER, OUT INTEGER) TO bloodbank_app;
