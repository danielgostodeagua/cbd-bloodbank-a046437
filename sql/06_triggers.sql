-- =============================================================================
-- 06_triggers.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Implement triggers of 4 distinct categories plus rationale comments
--          explaining why each rule is a trigger rather than a CHECK constraint.
--            1. BEFORE ... FOR EACH ROW (validation & correcting NEW)
--            2. AFTER ... FOR EACH ROW audit trigger (TG_OP, JSONB old/new)
--            3. Derived-data triggers (storage count & request allocated count)
--            4. INSTEAD OF INSERT trigger on view v_pending_reservations
-- Requirements: C1, C3 (positive/negative tests live in sql/08_tests.sql)
-- Target: PostgreSQL 16+
-- =============================================================================

SET search_path TO bloodbank, public;

-- =============================================================================
-- 1. BEFORE ... FOR EACH ROW: Validate and normalize donor data
-- Why trigger (not CHECK)?
--   (a) Minimum age depends on CURRENT_DATE, which is time-dependent and
--       cannot be safely enforced in a static CHECK constraint.
--   (b) CHECK constraints can only reject rows; they cannot normalize NEW
--       values (trim whitespace, lowercase email).
-- =============================================================================
CREATE OR REPLACE FUNCTION fn_validate_donor()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.full_name := TRIM(NEW.full_name);
    NEW.email     := LOWER(TRIM(NEW.email));

    IF LENGTH(NEW.full_name) = 0 THEN
        RAISE EXCEPTION 'Donor full name cannot be blank.'
            USING ERRCODE = 'check_violation';
    END IF;

    IF NEW.date_of_birth > (CURRENT_DATE - INTERVAL '18 years')::date THEN
        RAISE EXCEPTION 'Donor % must be at least 18 years old (date_of_birth: %).',
            NEW.full_name, NEW.date_of_birth
            USING ERRCODE = 'check_violation';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_validate_donor ON donors;
CREATE TRIGGER trg_validate_donor
    BEFORE INSERT OR UPDATE ON donors
    FOR EACH ROW
    EXECUTE FUNCTION fn_validate_donor();

-- =============================================================================
-- 2. BEFORE INSERT FOR EACH ROW: Validate donor eligibility & cooldown
-- Why trigger (not CHECK)?
--   Checking is_eligible on another table (donors) and verifying the 90d (M) /
--   120d (F) gap against existing rows in donations are cross-table and
--   cross-row rules, which CHECK constraints cannot express.
-- =============================================================================
CREATE OR REPLACE FUNCTION fn_validate_donation_rules()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_donor       RECORD;
    v_min_days    INTEGER;
    v_conflict_dt TIMESTAMPTZ;
BEGIN
    SELECT donor_id, biological_sex, is_eligible
    INTO v_donor
    FROM bloodbank.donors
    WHERE donor_id = NEW.donor_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Donor ID % does not exist.', NEW.donor_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    IF NOT v_donor.is_eligible THEN
        RAISE EXCEPTION 'Donor ID % is currently ineligible and cannot donate.', NEW.donor_id
            USING ERRCODE = 'check_violation';
    END IF;

    v_min_days := CASE WHEN v_donor.biological_sex = 'M' THEN 90 ELSE 120 END;

    SELECT dn.donation_date
    INTO v_conflict_dt
    FROM bloodbank.donations dn
    WHERE dn.donor_id = NEW.donor_id
      AND ABS(EXTRACT(EPOCH FROM (NEW.donation_date - dn.donation_date))) < (v_min_days * 86400)
    ORDER BY dn.donation_date DESC
    LIMIT 1;

    IF FOUND THEN
        RAISE EXCEPTION
            'Donor ID % violates the % minimum interval between donations (conflicts with %).',
            NEW.donor_id,
            v_min_days || '-day',
            v_conflict_dt::date
            USING ERRCODE = 'check_violation';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_validate_donation_rules ON donations;
CREATE TRIGGER trg_validate_donation_rules
    BEFORE INSERT ON donations
    FOR EACH ROW
    EXECUTE FUNCTION fn_validate_donation_rules();

-- =============================================================================
-- 3. BEFORE INSERT OR UPDATE FOR EACH ROW: Validate blood_units clinical rules
-- Why trigger (not CHECK)?
--   Requires cross-table lookups against donations (screening_status='passed'),
--   donors (lab snapshot matches donor group), storage_units (is_operational),
--   and a time-dependent check against NOW() when marking bags usable.
-- =============================================================================
CREATE OR REPLACE FUNCTION fn_validate_blood_unit()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_screening      VARCHAR(20);
    v_donor_group_id SMALLINT;
    v_operational    BOOLEAN;
BEGIN
    SELECT dn.screening_status, dr.blood_group_id
    INTO v_screening, v_donor_group_id
    FROM bloodbank.donations dn
    JOIN bloodbank.donors dr ON dr.donor_id = dn.donor_id
    WHERE dn.donation_id = NEW.donation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Donation ID % does not exist.', NEW.donation_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    IF TG_OP = 'INSERT' AND v_screening <> 'passed' THEN
        RAISE EXCEPTION
            'Cannot create blood unit from donation % with screening_status "%".',
            NEW.donation_id, v_screening
            USING ERRCODE = 'check_violation';
    END IF;

    IF NEW.blood_group_id <> v_donor_group_id THEN
        RAISE EXCEPTION
            'Blood group mismatch: unit typing (%) differs from donor blood group (%).',
            NEW.blood_group_id, v_donor_group_id
            USING ERRCODE = 'check_violation';
    END IF;

    IF NEW.status IN ('available', 'reserved') AND NEW.expires_at <= NOW() THEN
        RAISE EXCEPTION
            'Expired blood unit % (expires_at: %) cannot have status "%".',
            NEW.unit_code, NEW.expires_at, NEW.status
            USING ERRCODE = 'check_violation';
    END IF;

    IF NEW.status IN ('quarantine', 'available', 'reserved')
       AND (TG_OP = 'INSERT' OR NEW.storage_unit_id IS DISTINCT FROM OLD.storage_unit_id) THEN
        SELECT is_operational
        INTO v_operational
        FROM bloodbank.storage_units
        WHERE storage_unit_id = NEW.storage_unit_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Storage unit ID % does not exist.', NEW.storage_unit_id
                USING ERRCODE = 'foreign_key_violation';
        END IF;

        IF NOT v_operational THEN
            RAISE EXCEPTION
                'Storage unit ID % is out of service and cannot receive blood bags.',
                NEW.storage_unit_id
                USING ERRCODE = 'check_violation';
        END IF;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        NEW.updated_at := NOW();
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_validate_blood_unit ON blood_units;
CREATE TRIGGER trg_validate_blood_unit
    BEFORE INSERT OR UPDATE ON blood_units
    FOR EACH ROW
    EXECUTE FUNCTION fn_validate_blood_unit();

-- =============================================================================
-- 4. AFTER INSERT OR UPDATE OR DELETE FOR EACH ROW: Generic Audit Trigger
-- Why trigger (not CHECK)?
--   Constraints only validate state; they cannot write side-effect history rows
--   capturing TG_OP, OLD/NEW JSONB snapshots, executing role, and timestamp.
-- SECURITY DEFINER lets bloodbank_app mutations write audit rows while keeping
-- direct INSERT/UPDATE/DELETE revoked on audit_log.
-- =============================================================================
CREATE OR REPLACE FUNCTION fn_audit_log_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = bloodbank, pg_catalog
AS $$
DECLARE
    v_pk_col   TEXT := TG_ARGV[0];
    v_old_json JSONB;
    v_new_json JSONB;
    v_pk_val   TEXT;
    v_actor    VARCHAR(63);
BEGIN
    v_actor := COALESCE(NULLIF(current_setting('role', true), 'none'), SESSION_USER);

    IF TG_OP = 'INSERT' THEN
        v_old_json := NULL;
        v_new_json := to_jsonb(NEW);
        v_pk_val   := v_new_json ->> v_pk_col;
    ELSIF TG_OP = 'UPDATE' THEN
        v_old_json := to_jsonb(OLD);
        v_new_json := to_jsonb(NEW);
        v_pk_val   := v_new_json ->> v_pk_col;
    ELSE -- DELETE
        v_old_json := to_jsonb(OLD);
        v_new_json := NULL;
        v_pk_val   := v_old_json ->> v_pk_col;
    END IF;

    INSERT INTO bloodbank.audit_log (
        table_name, record_pk, operation, old_data, new_data, changed_by, changed_at
    )
    VALUES (
        TG_TABLE_NAME, v_pk_val, TG_OP, v_old_json, v_new_json, v_actor, NOW()
    );

    RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_blood_units ON blood_units;
CREATE TRIGGER trg_audit_blood_units
    AFTER INSERT OR UPDATE OR DELETE ON blood_units
    FOR EACH ROW
    EXECUTE FUNCTION fn_audit_log_trigger('unit_id');

DROP TRIGGER IF EXISTS trg_audit_blood_requests ON blood_requests;
CREATE TRIGGER trg_audit_blood_requests
    AFTER INSERT OR UPDATE OR DELETE ON blood_requests
    FOR EACH ROW
    EXECUTE FUNCTION fn_audit_log_trigger('request_id');

-- =============================================================================
-- 5. Derived-data Triggers (keep denormalized counters consistent)
-- Why trigger (not CHECK)?
--   CHECK constraints verify values on a single row; they cannot automatically
--   maintain aggregate counters in parent tables when child rows change.
--   (The static CHECK on capacity/quantity still guards the updated counter!)
-- =============================================================================

-- 5a. Keep storage_units.current_unit_count synchronized with blood_units
CREATE OR REPLACE FUNCTION fn_sync_storage_count()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_old_stored BOOLEAN := FALSE;
    v_new_stored BOOLEAN := FALSE;
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        v_old_stored := OLD.status IN ('quarantine', 'available', 'reserved');
    END IF;

    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        v_new_stored := NEW.status IN ('quarantine', 'available', 'reserved');
    END IF;

    IF TG_OP = 'INSERT' AND v_new_stored THEN
        UPDATE bloodbank.storage_units
        SET current_unit_count = current_unit_count + 1
        WHERE storage_unit_id = NEW.storage_unit_id;

    ELSIF TG_OP = 'DELETE' AND v_old_stored THEN
        UPDATE bloodbank.storage_units
        SET current_unit_count = current_unit_count - 1
        WHERE storage_unit_id = OLD.storage_unit_id;

    ELSIF TG_OP = 'UPDATE' THEN
        IF OLD.storage_unit_id = NEW.storage_unit_id THEN
            IF NOT v_old_stored AND v_new_stored THEN
                UPDATE bloodbank.storage_units
                SET current_unit_count = current_unit_count + 1
                WHERE storage_unit_id = NEW.storage_unit_id;
            ELSIF v_old_stored AND NOT v_new_stored THEN
                UPDATE bloodbank.storage_units
                SET current_unit_count = current_unit_count - 1
                WHERE storage_unit_id = NEW.storage_unit_id;
            END IF;
        ELSE
            -- Bag physically transferred to a different storage unit
            IF v_old_stored THEN
                UPDATE bloodbank.storage_units
                SET current_unit_count = current_unit_count - 1
                WHERE storage_unit_id = OLD.storage_unit_id;
            END IF;
            IF v_new_stored THEN
                UPDATE bloodbank.storage_units
                SET current_unit_count = current_unit_count + 1
                WHERE storage_unit_id = NEW.storage_unit_id;
            END IF;
        END IF;
    END IF;

    RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_storage_count ON blood_units;
CREATE TRIGGER trg_sync_storage_count
    AFTER INSERT OR UPDATE OR DELETE ON blood_units
    FOR EACH ROW
    EXECUTE FUNCTION fn_sync_storage_count();

-- 5b. Keep blood_requests.allocated_units and status synchronized
CREATE OR REPLACE FUNCTION fn_sync_request_allocated()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_target_req_id INTEGER;
    v_active_cnt    INTEGER;
BEGIN
    -- Refresh old request if a DELETE occurred or request_id changed on UPDATE
    IF TG_OP = 'DELETE'
       OR (TG_OP = 'UPDATE' AND OLD.request_id IS DISTINCT FROM NEW.request_id) THEN
        v_target_req_id := OLD.request_id;

        SELECT COUNT(*)::integer
        INTO v_active_cnt
        FROM bloodbank.request_allocations
        WHERE request_id = v_target_req_id
          AND allocation_status IN ('reserved', 'dispatched', 'transfused');

        UPDATE bloodbank.blood_requests
        SET allocated_units = v_active_cnt,
            status = CASE
                WHEN status = 'cancelled' THEN 'cancelled'
                WHEN v_active_cnt = 0 THEN 'pending'
                WHEN v_active_cnt < quantity_requested THEN 'partially_fulfilled'
                ELSE 'fulfilled'
            END
        WHERE request_id = v_target_req_id;
    END IF;

    -- Refresh new request on INSERT or UPDATE
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        v_target_req_id := NEW.request_id;

        SELECT COUNT(*)::integer
        INTO v_active_cnt
        FROM bloodbank.request_allocations
        WHERE request_id = v_target_req_id
          AND allocation_status IN ('reserved', 'dispatched', 'transfused');

        UPDATE bloodbank.blood_requests
        SET allocated_units = v_active_cnt,
            status = CASE
                WHEN status = 'cancelled' THEN 'cancelled'
                WHEN v_active_cnt = 0 THEN 'pending'
                WHEN v_active_cnt < quantity_requested THEN 'partially_fulfilled'
                ELSE 'fulfilled'
            END
        WHERE request_id = v_target_req_id;
    END IF;

    RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_request_allocated ON request_allocations;
CREATE TRIGGER trg_sync_request_allocated
    AFTER INSERT OR UPDATE OR DELETE ON request_allocations
    FOR EACH ROW
    EXECUTE FUNCTION fn_sync_request_allocated();

-- =============================================================================
-- 6. INSTEAD OF INSERT Trigger on View: v_pending_reservations
-- Why trigger (not CHECK)?
--   Views joined across multiple tables are not directly updatable and cannot
--   carry CHECK constraints. An INSTEAD OF trigger exposes a simple barcode-
--   based API (request_code, unit_code) and delegates safely to
--   sp_allocate_unit_to_request (inheriting all locking & compatibility rules).
-- =============================================================================
CREATE OR REPLACE VIEW v_pending_reservations AS
SELECT
    ra.allocation_id,
    br.request_code,
    bu.unit_code,
    ra.allocation_status,
    ra.allocated_at
FROM request_allocations ra
JOIN blood_requests br ON br.request_id = ra.request_id
JOIN blood_units bu ON bu.unit_id = ra.unit_id
WHERE ra.allocation_status = 'reserved';

COMMENT ON VIEW v_pending_reservations IS
    'Updatable reservation view accepting INSERT (request_code, unit_code) via INSTEAD OF trigger.';

CREATE OR REPLACE FUNCTION fn_instead_of_reserve_view()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request_id    INTEGER;
    v_unit_id       INTEGER;
    v_allocation_id INTEGER;
BEGIN
    SELECT request_id
    INTO v_request_id
    FROM bloodbank.blood_requests
    WHERE request_code = NEW.request_code;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Request code "%" does not exist.', NEW.request_code
            USING ERRCODE = 'no_data_found';
    END IF;

    SELECT unit_id
    INTO v_unit_id
    FROM bloodbank.blood_units
    WHERE unit_code = NEW.unit_code;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unit code "%" does not exist.', NEW.unit_code
            USING ERRCODE = 'no_data_found';
    END IF;

    CALL bloodbank.sp_allocate_unit_to_request(v_request_id, v_unit_id, v_allocation_id);

    NEW.allocation_id     := v_allocation_id;
    NEW.allocation_status := 'reserved';
    NEW.allocated_at      := NOW();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_instead_of_pending_reservations ON v_pending_reservations;
CREATE TRIGGER trg_instead_of_pending_reservations
    INSTEAD OF INSERT ON v_pending_reservations
    FOR EACH ROW
    EXECUTE FUNCTION fn_instead_of_reserve_view();

-- Least-privilege view grant for bloodbank_app (NOT granted to analyst)
GRANT SELECT, INSERT ON v_pending_reservations TO bloodbank_app;
