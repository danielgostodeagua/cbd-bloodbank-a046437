-- =============================================================================
-- concurrency/T2.sql  (SESSION 2 — Hospital HSP-010)
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Companion session for T1.sql reproducing the race condition against
--          UNT-CONC-O-NEG-01 and verifying the SELECT ... FOR UPDATE fix.
-- Requirements: D3
--
-- IMPORTANT: Run this script STEP BY STEP interactively alongside T1.sql in a
--            second psql or pgAdmin session. Do NOT run the whole file at once!
-- =============================================================================

SET search_path TO bloodbank, public;

-- =============================================================================
-- SCENARIO A: THE PROBLEM (Unprotected read-then-write under READ COMMITTED)
-- =============================================================================
-- Prerequisite: Run [SETUP] and [A-1] in T1.sql first.

-- [A-2] T2 starts transaction and reads status WITHOUT locking
BEGIN;
SELECT unit_id, unit_code, status
FROM blood_units
WHERE unit_code = 'UNT-CONC-O-NEG-01';
-- Expected: status = 'available' (STALE assumption: T1 also saw 'available'!)
-- >>> NOW run [A-3] and [A-4] (COMMIT) in T1.sql.

-- [A-5] T2 trusts its earlier SELECT and tries to reserve the same bag
INSERT INTO request_allocations (request_id, unit_id, allocation_status, allocated_by)
VALUES (
    (SELECT request_id FROM blood_requests WHERE request_code = 'REQ-CONC-H2'),
    (SELECT unit_id FROM blood_units WHERE unit_code = 'UNT-CONC-O-NEG-01'),
    'reserved',
    'hospital_hsp010'
);
-- Expected result WITH uq_active_unit_allocation:
--   ERROR: duplicate key value violates unique constraint "uq_active_unit_allocation"
--   (Without that partial unique index, this would silently overwrite T1's
--    status update — a textbook lost update / double allocation!)

-- Cleanly abort the failed transaction
ROLLBACK;


-- =============================================================================
-- SCENARIO B: THE FIX (SELECT ... FOR UPDATE via sp_allocate_unit_to_request)
-- =============================================================================
-- Prerequisite: Run [RESET BETWEEN SCENARIOS] and [B-1] in T1.sql first.

-- [B-2] T2 calls sp_allocate_unit_to_request on the SAME bag
BEGIN;
CALL sp_allocate_unit_to_request(
    (SELECT request_id FROM blood_requests WHERE request_code = 'REQ-CONC-H2'),
    (SELECT unit_id FROM blood_units WHERE unit_code = 'UNT-CONC-O-NEG-01'),
    NULL
);
-- Expected behavior:
--   1. While T1 has NOT committed yet, this statement WAITS (blocked on the
--      row-level lock held by T1 on blood_units WHERE unit_code = 'UNT-CONC-O-NEG-01').
--   2. As soon as you run [B-3] (COMMIT) in T1.sql, T2 unblocks, re-reads the
--      latest committed row under READ COMMITTED (status = 'reserved'), and
--      raises a clean business exception:
--        ERROR: Blood unit UNT-CONC-O-NEG-01 is not available (current status: reserved).

-- Cleanly abort T2's rejected transaction
ROLLBACK;
