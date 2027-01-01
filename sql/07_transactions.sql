-- =============================================================================
-- 07_transactions.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Demonstrate multi-table atomic transactions, an atomicity failure
--          proof, explicit SAVEPOINT usage, and the documented isolation level.
-- Requirements: D1, D2, D4
-- Target: PostgreSQL 16+
-- =============================================================================

SET search_path TO bloodbank, public;

-- =============================================================================
-- D4. APPLICATION ISOLATION LEVEL & JUSTIFICATION
-- -----------------------------------------------------------------------------
-- Default isolation level: READ COMMITTED (PostgreSQL default)
-- Combined with: explicit row-level locking (SELECT ... FOR UPDATE) in a fixed
--                lock order (blood_requests -> blood_units) inside critical
--                allocation procedures (see sp_allocate_unit_to_request).
--
-- Why READ COMMITTED + SELECT ... FOR UPDATE instead of SERIALIZABLE everywhere?
--   1. Low contention on ordinary operations (donor lookups, readings, stock
--      dashboards) avoids serialization failure retries across the whole app.
--   2. High-contention inventory mutations (reserving the last O- bag) are
--      strictly serialized per row by FOR UPDATE, completely preventing lost
--      updates and double booking while backed by the partial unique index
--      uq_active_unit_allocation as a safety net.
--   3. For multi-statement point-in-time reporting snapshots (e.g., end-of-day
--      regulatory exports), analysts should switch that specific session to
--      REPEATABLE READ (read-only) so every query sees one consistent snapshot.
-- =============================================================================

-- Clean up any leftover demo rows from previous runs
DELETE FROM request_allocations
WHERE request_id IN (SELECT request_id FROM blood_requests WHERE request_code LIKE 'DEMO-TX-%');
DELETE FROM blood_units WHERE unit_code LIKE 'DEMO-TX-%';
DELETE FROM donations WHERE notes = 'DEMO-TX-DONATION';
DELETE FROM blood_requests WHERE request_code LIKE 'DEMO-TX-%';
DELETE FROM donors WHERE donor_code LIKE 'DEMO-TX-%';

-- =============================================================================
-- D1. TRANSACTION 1: Atomic donor registration + donation intake + unit creation
-- All three inserts succeed together or none persist. Triggers validate age,
-- cooldown, screening status, lab-typed group, update storage counts, and log
-- audit entries within the same atomic unit of work.
-- =============================================================================
BEGIN;

INSERT INTO donors (
    donor_code, full_name, date_of_birth, biological_sex,
    blood_group_id, weight_kg, email, phone, city
)
SELECT
    'DEMO-TX-DNR-01',
    '  Beatriz Demo  ',
    DATE '1995-05-10',
    'F',
    blood_group_id,
    62.50,
    'BEATRIZ.DEMO@EXAMPLE.ORG',
    '+351910000999',
    'Porto'
FROM blood_groups
WHERE code = 'O-';

INSERT INTO donations (
    donor_id, center_id, donation_date, volume_ml,
    hemoglobin_g_dl, screening_status, notes
)
SELECT
    d.donor_id,
    c.center_id,
    NOW(),
    450,
    13.8,
    'passed',
    'DEMO-TX-DONATION'
FROM donors d
JOIN collection_centers c ON c.code = 'CTR-HQ-01'
WHERE d.donor_code = 'DEMO-TX-DNR-01';

-- Produce 2 red-cell-style demo units? (One per component allowed per donation)
INSERT INTO blood_units (
    unit_code, donation_id, blood_group_id, storage_unit_id,
    component_type, volume_ml, collected_at, expires_at, status
)
SELECT
    'DEMO-TX-UNIT-RBC',
    dn.donation_id,
    bg.blood_group_id,
    su.storage_unit_id,
    'red_cells',
    280,
    dn.donation_date,
    dn.donation_date + INTERVAL '42 days',
    'available'
FROM donations dn
JOIN donors dr ON dr.donor_id = dn.donor_id
JOIN blood_groups bg ON bg.blood_group_id = dr.blood_group_id
JOIN storage_units su ON su.code = 'FRG-HQ-01'
WHERE dr.donor_code = 'DEMO-TX-DNR-01'
  AND dn.notes = 'DEMO-TX-DONATION';

INSERT INTO blood_units (
    unit_code, donation_id, blood_group_id, storage_unit_id,
    component_type, volume_ml, collected_at, expires_at, status
)
SELECT
    'DEMO-TX-UNIT-PLS',
    dn.donation_id,
    bg.blood_group_id,
    su.storage_unit_id,
    'plasma',
    250,
    dn.donation_date,
    dn.donation_date + INTERVAL '365 days',
    'available'
FROM donations dn
JOIN donors dr ON dr.donor_id = dn.donor_id
JOIN blood_groups bg ON bg.blood_group_id = dr.blood_group_id
JOIN storage_units su ON su.code = 'FRZ-HQ-01'
WHERE dr.donor_code = 'DEMO-TX-DNR-01'
  AND dn.notes = 'DEMO-TX-DONATION';

COMMIT;

-- =============================================================================
-- D1. TRANSACTION 2: Atomic hospital request creation + allocation + dispatch
-- Creates a request, reserves the O- red-cell bag via the reservation view
-- (which invokes sp_allocate_unit_to_request with FOR UPDATE), and marks both
-- allocation and physical bag as 'dispatched'.
-- =============================================================================
BEGIN;

INSERT INTO blood_requests (
    request_code, hospital_id, blood_group_id, component_type,
    quantity_requested, urgency, status, requested_at, needed_by, notes
)
SELECT
    'DEMO-TX-REQ-01',
    h.hospital_id,
    bg.blood_group_id,
    'red_cells',
    1,
    'critical',
    'pending',
    NOW(),
    NOW() + INTERVAL '6 hours',
    'Atomic multi-table dispatch demo.'
FROM hospitals h
JOIN blood_groups bg ON bg.code = 'O-'
WHERE h.hospital_code = 'HSP-001';

INSERT INTO v_pending_reservations (request_code, unit_code)
VALUES ('DEMO-TX-REQ-01', 'DEMO-TX-UNIT-RBC');

UPDATE request_allocations
SET allocation_status = 'dispatched',
    dispatched_at = NOW()
WHERE request_id = (SELECT request_id FROM blood_requests WHERE request_code = 'DEMO-TX-REQ-01')
  AND unit_id = (SELECT unit_id FROM blood_units WHERE unit_code = 'DEMO-TX-UNIT-RBC');

UPDATE blood_units
SET status = 'dispatched'
WHERE unit_code = 'DEMO-TX-UNIT-RBC';

COMMIT;

-- =============================================================================
-- D1. ATOMICITY PROOF: Failure midway leaves the entire database unchanged
-- The PL/pgSQL BEGIN...EXCEPTION block creates an implicit subtransaction:
-- step 1 inserts a valid donation, step 2 deliberately inserts a blood unit
-- with a MISMATCHED blood group (A+ instead of O-), trg_validate_blood_unit
-- raises check_violation, and step 1 is completely rolled back.
-- =============================================================================
DO $$
DECLARE
    v_don_before   INTEGER;
    v_unit_before  INTEGER;
    v_cnt_before   INTEGER;
    v_don_after    INTEGER;
    v_unit_after   INTEGER;
    v_cnt_after    INTEGER;
    v_donor_id     INTEGER;
    v_center_id    INTEGER;
    v_wrong_grp_id SMALLINT;
    v_frg_id       INTEGER;
    v_new_don_id   INTEGER;
    v_caught       BOOLEAN := FALSE;
BEGIN
    SELECT donor_id INTO v_donor_id FROM donors WHERE donor_code = 'DEMO-TX-DNR-01';
    SELECT center_id INTO v_center_id FROM collection_centers WHERE code = 'CTR-HQ-01';
    SELECT blood_group_id INTO v_wrong_grp_id FROM blood_groups WHERE code = 'A+';
    SELECT storage_unit_id, current_unit_count INTO v_frg_id, v_cnt_before
    FROM storage_units WHERE code = 'FRG-HQ-01';

    SELECT COUNT(*) INTO v_don_before FROM donations;
    SELECT COUNT(*) INTO v_unit_before FROM blood_units;

    BEGIN
        -- Step 1: Valid donation (would succeed on its own; 200 days after prior)
        INSERT INTO donations (
            donor_id, center_id, donation_date, volume_ml,
            hemoglobin_g_dl, screening_status, notes
        )
        VALUES (
            v_donor_id, v_center_id, NOW() + INTERVAL '200 days',
            450, 14.0, 'passed', 'DEMO-TX-SHOULD-ROLLBACK'
        )
        RETURNING donation_id INTO v_new_don_id;

        -- Step 2: Deliberate failure (mismatched blood group A+ vs donor O-)
        INSERT INTO blood_units (
            unit_code, donation_id, blood_group_id, storage_unit_id,
            component_type, volume_ml, collected_at, expires_at, status
        )
        VALUES (
            'DEMO-TX-FAIL-UNIT', v_new_don_id, v_wrong_grp_id, v_frg_id,
            'red_cells', 280, NOW() + INTERVAL '200 days',
            NOW() + INTERVAL '242 days', 'available'
        );
    EXCEPTION
        WHEN check_violation THEN
            v_caught := TRUE;
            RAISE NOTICE 'Expected mid-transaction error caught: %', SQLERRM;
    END;

    SELECT COUNT(*) INTO v_don_after FROM donations;
    SELECT COUNT(*) INTO v_unit_after FROM blood_units;
    SELECT current_unit_count INTO v_cnt_after FROM storage_units WHERE storage_unit_id = v_frg_id;

    IF NOT v_caught
       OR v_don_before <> v_don_after
       OR v_unit_before <> v_unit_after
       OR v_cnt_before <> v_cnt_after THEN
        RAISE EXCEPTION
            'Atomicity FAILED! donations %->%, units %->%, storage_count %->%',
            v_don_before, v_don_after, v_unit_before, v_unit_after, v_cnt_before, v_cnt_after;
    END IF;

    RAISE NOTICE 'ATOMICITY PROVEN: donations=%, units=%, storage_count=% unchanged.',
        v_don_after, v_unit_after, v_cnt_after;
END;
$$;

-- Manual interactive equivalent for M3 live demo:
--   BEGIN;
--   INSERT INTO bloodbank.donations (...) VALUES (...); -- succeeds
--   INSERT INTO bloodbank.blood_units (...) VALUES (... wrong blood_group_id ...); -- ERROR
--   -- PostgreSQL aborts transaction; any subsequent statement fails until ROLLBACK
--   ROLLBACK;

-- =============================================================================
-- D2. SAVEPOINT: Undo only part of a transaction while keeping earlier work
-- Scenario: Reserve a mandatory plasma bag for a surgical request, create a
-- SAVEPOINT before reserving an optional second bag, then undo ONLY the
-- optional reservation when the ward cancels the backup unit.
-- =============================================================================
BEGIN;

-- Create a second valid plasma unit from a second synthetic donor
INSERT INTO donors (
    donor_code, full_name, date_of_birth, biological_sex,
    blood_group_id, weight_kg, email, phone, city
)
SELECT
    'DEMO-TX-DNR-02', 'Miguel Demo', DATE '1990-02-14', 'M',
    blood_group_id, 74.00, 'miguel.demo@example.org', '+351910000998', 'Porto'
FROM blood_groups WHERE code = 'O-';

INSERT INTO donations (
    donor_id, center_id, donation_date, volume_ml,
    hemoglobin_g_dl, screening_status, notes
)
SELECT d.donor_id, c.center_id, NOW(), 450, 15.1, 'passed', 'DEMO-TX-DONATION'
FROM donors d
JOIN collection_centers c ON c.code = 'CTR-HQ-01'
WHERE d.donor_code = 'DEMO-TX-DNR-02';

INSERT INTO blood_units (
    unit_code, donation_id, blood_group_id, storage_unit_id,
    component_type, volume_ml, collected_at, expires_at, status
)
SELECT
    'DEMO-TX-UNIT-PLS-2', dn.donation_id, dr.blood_group_id, su.storage_unit_id,
    'plasma', 250, dn.donation_date, dn.donation_date + INTERVAL '365 days', 'available'
FROM donations dn
JOIN donors dr ON dr.donor_id = dn.donor_id
JOIN storage_units su ON su.code = 'FRZ-HQ-01'
WHERE dr.donor_code = 'DEMO-TX-DNR-02' AND dn.notes = 'DEMO-TX-DONATION';

INSERT INTO blood_requests (
    request_code, hospital_id, blood_group_id, component_type,
    quantity_requested, urgency, status, requested_at, needed_by, notes
)
SELECT
    'DEMO-TX-REQ-SP', h.hospital_id, bg.blood_group_id, 'plasma',
    2, 'urgent', 'pending', NOW(), NOW() + INTERVAL '24 hours',
    'SAVEPOINT demo request (1 mandatory + 1 optional bag).'
FROM hospitals h
JOIN blood_groups bg ON bg.code = 'O-'
WHERE h.hospital_code = 'HSP-002';

-- Step 1: Reserve mandatory bag (must survive)
INSERT INTO v_pending_reservations (request_code, unit_code)
VALUES ('DEMO-TX-REQ-SP', 'DEMO-TX-UNIT-PLS');

-- Create SAVEPOINT before optional backup unit
SAVEPOINT sp_optional_unit;

-- Step 2: Reserve optional backup bag, then roll back ONLY to the savepoint
INSERT INTO v_pending_reservations (request_code, unit_code)
VALUES ('DEMO-TX-REQ-SP', 'DEMO-TX-UNIT-PLS-2');

ROLLBACK TO SAVEPOINT sp_optional_unit;

COMMIT;

-- Verify: DEMO-TX-UNIT-PLS is 'reserved', DEMO-TX-UNIT-PLS-2 is still 'available',
-- and DEMO-TX-REQ-SP has allocated_units = 1 ('partially_fulfilled').
DO $$
DECLARE
    v_s1   VARCHAR(20);
    v_s2   VARCHAR(20);
    v_cnt  INTEGER;
    v_rstat VARCHAR(25);
BEGIN
    SELECT status INTO v_s1 FROM blood_units WHERE unit_code = 'DEMO-TX-UNIT-PLS';
    SELECT status INTO v_s2 FROM blood_units WHERE unit_code = 'DEMO-TX-UNIT-PLS-2';
    SELECT allocated_units, status INTO v_cnt, v_rstat
    FROM blood_requests WHERE request_code = 'DEMO-TX-REQ-SP';

    IF v_s1 <> 'reserved' OR v_s2 <> 'available' OR v_cnt <> 1 OR v_rstat <> 'partially_fulfilled' THEN
        RAISE EXCEPTION 'SAVEPOINT check FAILED: unit1=%, unit2=%, allocated=%, req_status=%',
            v_s1, v_s2, v_cnt, v_rstat;
    END IF;

    RAISE NOTICE 'SAVEPOINT PROVEN: unit1=%, unit2=%, request=(allocated=%, status=%).',
        v_s1, v_s2, v_cnt, v_rstat;
END;
$$;

-- =============================================================================
-- Clean up synthetic DEMO-TX records (keeps database clean after running script)
-- =============================================================================
BEGIN;
DELETE FROM request_allocations
WHERE request_id IN (SELECT request_id FROM blood_requests WHERE request_code LIKE 'DEMO-TX-%');
DELETE FROM blood_units WHERE unit_code LIKE 'DEMO-TX-%';
DELETE FROM donations WHERE notes = 'DEMO-TX-DONATION';
DELETE FROM blood_requests WHERE request_code LIKE 'DEMO-TX-%';
DELETE FROM donors WHERE donor_code LIKE 'DEMO-TX-%';
COMMIT;
