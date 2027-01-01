-- =============================================================================
-- concurrency/T1.sql  (SESSION 1 — Hospital HSP-001)
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Reproduce a lost-update / double-allocation race condition against
--          the last available O- red-cell bag (UNT-CONC-O-NEG-01), then fix it
--          using SELECT ... FOR UPDATE (via sp_allocate_unit_to_request).
-- Requirements: D3
--
-- IMPORTANT: Run this script STEP BY STEP interactively alongside T2.sql in a
--            second psql or pgAdmin session. Do NOT run the whole file at once!
-- =============================================================================

SET search_path TO bloodbank, public;

-- =============================================================================
-- [SETUP] Run ONCE in Session 1 before starting Scenario A
-- =============================================================================
DELETE FROM request_allocations
WHERE request_id IN (SELECT request_id FROM blood_requests WHERE request_code IN ('REQ-CONC-H1', 'REQ-CONC-H2'));
DELETE FROM blood_units WHERE unit_code = 'UNT-CONC-O-NEG-01';
DELETE FROM donations WHERE notes = 'CONC-DEMO-DONATION';
DELETE FROM blood_requests WHERE request_code IN ('REQ-CONC-H1', 'REQ-CONC-H2');
DELETE FROM donors WHERE donor_code = 'DNR-CONC-01';

INSERT INTO donors (
    donor_code, full_name, date_of_birth, biological_sex,
    blood_group_id, weight_kg, email, phone, city
)
SELECT
    'DNR-CONC-01', 'Sofia Concurrency', DATE '1992-07-20', 'F',
    blood_group_id, 60.00, 'sofia.conc@example.org', '+351910000777', 'Porto'
FROM blood_groups WHERE code = 'O-';

INSERT INTO donations (
    donor_id, center_id, donation_date, volume_ml,
    hemoglobin_g_dl, screening_status, notes
)
SELECT d.donor_id, c.center_id, NOW(), 450, 14.2, 'passed', 'CONC-DEMO-DONATION'
FROM donors d
JOIN collection_centers c ON c.code = 'CTR-HQ-01'
WHERE d.donor_code = 'DNR-CONC-01';

-- The single contested O- red-cell bag
INSERT INTO blood_units (
    unit_code, donation_id, blood_group_id, storage_unit_id,
    component_type, volume_ml, collected_at, expires_at, status
)
SELECT
    'UNT-CONC-O-NEG-01', dn.donation_id, dr.blood_group_id, su.storage_unit_id,
    'red_cells', 280, dn.donation_date, dn.donation_date + INTERVAL '30 days', 'available'
FROM donations dn
JOIN donors dr ON dr.donor_id = dn.donor_id
JOIN storage_units su ON su.code = 'FRG-HQ-01'
WHERE dr.donor_code = 'DNR-CONC-01';

-- Two competing hospital requests for that O- bag
INSERT INTO blood_requests (
    request_code, hospital_id, blood_group_id, component_type,
    quantity_requested, urgency, status, requested_at, needed_by, notes
)
SELECT 'REQ-CONC-H1', h.hospital_id, bg.blood_group_id, 'red_cells',
       1, 'critical', 'pending', NOW(), NOW() + INTERVAL '2 hours', 'Session T1 request'
FROM hospitals h JOIN blood_groups bg ON bg.code = 'O-'
WHERE h.hospital_code = 'HSP-001'
UNION ALL
SELECT 'REQ-CONC-H2', h.hospital_id, bg.blood_group_id, 'red_cells',
       1, 'critical', 'pending', NOW(), NOW() + INTERVAL '2 hours', 'Session T2 request'
FROM hospitals h JOIN blood_groups bg ON bg.code = 'O-'
WHERE h.hospital_code = 'HSP-010';


-- =============================================================================
-- SCENARIO A: THE PROBLEM (Unprotected read-then-write under READ COMMITTED)
-- =============================================================================

-- [A-1] T1 starts transaction and reads status WITHOUT locking
BEGIN;
SELECT unit_id, unit_code, status
FROM blood_units
WHERE unit_code = 'UNT-CONC-O-NEG-01';
-- Expected: status = 'available'
-- >>> NOW run [A-2] in T2.sql (T2 ALSO sees status = 'available'!)

-- [A-3] T1 reserves the bag and inserts its allocation
INSERT INTO request_allocations (request_id, unit_id, allocation_status, allocated_by)
VALUES (
    (SELECT request_id FROM blood_requests WHERE request_code = 'REQ-CONC-H1'),
    (SELECT unit_id FROM blood_units WHERE unit_code = 'UNT-CONC-O-NEG-01'),
    'reserved',
    'hospital_hsp001'
);

UPDATE blood_units
SET status = 'reserved'
WHERE unit_code = 'UNT-CONC-O-NEG-01';

-- [A-4] T1 commits first
COMMIT;
-- >>> NOW run [A-5] in T2.sql:
--     Because T2 never locked the row, T2 proceeds blindly with stale data and
--     hits a raw duplicate key error on uq_active_unit_allocation (or, without
--     that unique index, silently overwrites T1's reservation — a lost update!).


-- =============================================================================
-- [RESET BETWEEN SCENARIOS] Run in Session 1 before Scenario B
-- =============================================================================
DELETE FROM request_allocations
WHERE request_id IN (SELECT request_id FROM blood_requests WHERE request_code IN ('REQ-CONC-H1', 'REQ-CONC-H2'));
UPDATE blood_units SET status = 'available' WHERE unit_code = 'UNT-CONC-O-NEG-01';


-- =============================================================================
-- SCENARIO B: THE FIX (SELECT ... FOR UPDATE via sp_allocate_unit_to_request)
-- =============================================================================

-- [B-1] T1 starts transaction and calls sp_allocate_unit_to_request, which
--       acquires an exclusive row lock (FOR UPDATE) on blood_requests first,
--       then on blood_units (UNT-CONC-O-NEG-01).
BEGIN;
CALL sp_allocate_unit_to_request(
    (SELECT request_id FROM blood_requests WHERE request_code = 'REQ-CONC-H1'),
    (SELECT unit_id FROM blood_units WHERE unit_code = 'UNT-CONC-O-NEG-01'),
    NULL
);
-- Expected: succeeds, row lock held by T1 until COMMIT/ROLLBACK.
-- >>> NOW run [B-2] in T2.sql (T2 BLOCKS waiting for T1's row lock!)

-- [B-3] T1 commits its reservation
COMMIT;
-- Expected: T2 immediately unblocks, re-reads committed status='reserved',
--           and cleanly rejects with:
--           "Blood unit UNT-CONC-O-NEG-01 is not available (current status: reserved)."

-- [VERIFY] Confirm exactly ONE active allocation exists for UNT-CONC-O-NEG-01
SELECT br.request_code, bu.unit_code, ra.allocation_status, bu.status AS bag_status
FROM request_allocations ra
JOIN blood_requests br ON br.request_id = ra.request_id
JOIN blood_units bu ON bu.unit_id = ra.unit_id
WHERE bu.unit_code = 'UNT-CONC-O-NEG-01';


-- =============================================================================
-- [CLEANUP] Optional reset after demo
-- =============================================================================
-- DELETE FROM request_allocations
-- WHERE request_id IN (SELECT request_id FROM blood_requests WHERE request_code IN ('REQ-CONC-H1', 'REQ-CONC-H2'));
-- DELETE FROM blood_units WHERE unit_code = 'UNT-CONC-O-NEG-01';
-- DELETE FROM donations WHERE notes = 'CONC-DEMO-DONATION';
-- DELETE FROM blood_requests WHERE request_code IN ('REQ-CONC-H1', 'REQ-CONC-H2');
-- DELETE FROM donors WHERE donor_code = 'DNR-CONC-01';
