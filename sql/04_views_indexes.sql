-- =============================================================================
-- 04_views_indexes.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Create 3 views (2 exposed to the read-only bloodbank_analyst role)
--          and 3 performance indexes with EXPLAIN ANALYZE before and after.
-- Requirements: A4, A7, A8
-- Target: PostgreSQL 16+
-- Note: Run EXPLAIN ANALYZE blocks on a freshly seeded database (immediately
--       after 02_seed.sql) to capture true before/after measurements.
-- =============================================================================

SET search_path TO bloodbank, public;

-- =============================================================================
-- PART 1: VIEWS
-- =============================================================================

-- -----------------------------------------------------------------------------
-- View 1: v_available_stock_summary (exposed to bloodbank_analyst)
-- Aggregated stock view containing zero personal/donor data.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_available_stock_summary AS
SELECT
    cc.center_id,
    cc.code AS center_code,
    cc.name AS center_name,
    cc.region,
    su.storage_unit_id,
    su.code AS storage_unit_code,
    su.unit_type,
    bg.code AS blood_group,
    bu.component_type,
    COUNT(bu.unit_id) AS available_bags,
    SUM(bu.volume_ml) AS total_volume_ml,
    MIN(bu.expires_at) AS earliest_expiry
FROM blood_units bu
JOIN blood_groups bg ON bg.blood_group_id = bu.blood_group_id
JOIN storage_units su ON su.storage_unit_id = bu.storage_unit_id
JOIN collection_centers cc ON cc.center_id = su.center_id
WHERE bu.status = 'available'
  AND bu.expires_at > NOW()
GROUP BY
    cc.center_id, cc.code, cc.name, cc.region,
    su.storage_unit_id, su.code, su.unit_type,
    bg.code, bu.component_type;

COMMENT ON VIEW v_available_stock_summary IS
    'Read-only aggregated view of non-expired available bags per center, unit, group, and component.';

-- -----------------------------------------------------------------------------
-- View 2: v_hospital_request_backlog (exposed to bloodbank_analyst)
-- Open hospital requests with remaining deficit and hours until deadline.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_hospital_request_backlog AS
SELECT
    br.request_id,
    br.request_code,
    h.hospital_code,
    h.name AS hospital_name,
    h.region,
    h.priority_tier,
    bg.code AS blood_group,
    br.component_type,
    br.urgency,
    br.status,
    br.quantity_requested,
    br.allocated_units,
    (br.quantity_requested - br.allocated_units) AS units_missing,
    br.requested_at,
    br.needed_by,
    ROUND(EXTRACT(EPOCH FROM (br.needed_by - NOW())) / 3600.0, 1) AS hours_until_deadline
FROM blood_requests br
JOIN hospitals h ON h.hospital_id = br.hospital_id
JOIN blood_groups bg ON bg.blood_group_id = br.blood_group_id
WHERE br.status IN ('pending', 'partially_fulfilled');

COMMENT ON VIEW v_hospital_request_backlog IS
    'Open hospital requests requiring allocation, ordered externally by urgency and deadline.';

-- -----------------------------------------------------------------------------
-- View 3: v_donor_eligibility (operational — bloodbank_app ONLY)
-- Contains donor contact info, so bloodbank_analyst is intentionally NOT
-- granted SELECT on this view (least privilege / privacy).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_donor_eligibility AS
SELECT
    dr.donor_id,
    dr.donor_code,
    dr.full_name,
    dr.biological_sex,
    bg.code AS blood_group,
    dr.city,
    dr.email,
    dr.is_eligible AS administratively_eligible,
    MAX(dn.donation_date) AS last_donation_at,
    (
        MAX(dn.donation_date) + CASE
            WHEN dr.biological_sex = 'M' THEN INTERVAL '90 days'
            ELSE INTERVAL '120 days'
        END
    )::date AS next_eligible_date,
    (
        dr.is_eligible = TRUE
        AND (
            MAX(dn.donation_date) IS NULL
            OR NOW() >= MAX(dn.donation_date) + CASE
                WHEN dr.biological_sex = 'M' THEN INTERVAL '90 days'
                ELSE INTERVAL '120 days'
            END
        )
    ) AS can_donate_today
FROM donors dr
JOIN blood_groups bg ON bg.blood_group_id = dr.blood_group_id
LEFT JOIN donations dn ON dn.donor_id = dr.donor_id
GROUP BY
    dr.donor_id, dr.donor_code, dr.full_name, dr.biological_sex,
    bg.code, dr.city, dr.email, dr.is_eligible;

COMMENT ON VIEW v_donor_eligibility IS
    'Operational donor cooldown and eligibility view restricted to bloodbank_app.';

-- Role grants on views (least privilege)
GRANT SELECT ON v_available_stock_summary, v_hospital_request_backlog TO bloodbank_analyst;
GRANT SELECT ON v_available_stock_summary, v_hospital_request_backlog, v_donor_eligibility TO bloodbank_app;

-- =============================================================================
-- PART 2: INDEXES WITH EXPLAIN ANALYZE (BEFORE -> CREATE -> AFTER)
-- =============================================================================

-- Refresh planner statistics before measuring baseline plans
ANALYZE blood_units;
ANALYZE donations;

-- -----------------------------------------------------------------------------
-- BEFORE creating indexes
-- -----------------------------------------------------------------------------

-- Benchmark 1: FEFO lookup for available O- red_cells bags
EXPLAIN ANALYZE
SELECT unit_id, unit_code, storage_unit_id, expires_at
FROM blood_units
WHERE status = 'available'
  AND component_type = 'red_cells'
  AND blood_group_id = (SELECT blood_group_id FROM blood_groups WHERE code = 'O-')
  AND expires_at > NOW()
ORDER BY expires_at ASC
LIMIT 10;

-- Benchmark 2: Latest donation lookup for a single donor (used by eligibility trigger)
EXPLAIN ANALYZE
SELECT donation_id, donation_date, screening_status
FROM donations
WHERE donor_id = 42
ORDER BY donation_date DESC
LIMIT 1;

-- Benchmark 3: Expiring-soon sweep (used by FEFO alerts and expiration cursor)
EXPLAIN ANALYZE
SELECT unit_id, unit_code, expires_at
FROM blood_units
WHERE status = 'available'
  AND expires_at <= NOW() + INTERVAL '7 days'
ORDER BY expires_at ASC;

-- -----------------------------------------------------------------------------
-- CREATE INDEXES
-- -----------------------------------------------------------------------------

-- Index 1 (partial composite): optimizes FEFO allocation queries over available bags
-- only, keeping the index compact by excluding historical expired/transfused rows.
CREATE INDEX IF NOT EXISTS idx_blood_units_fefo_lookup
    ON blood_units (component_type, blood_group_id, expires_at)
    WHERE status = 'available';

-- Index 2 (composite): optimizes donor history & 90/120-day cooldown trigger lookups.
CREATE INDEX IF NOT EXISTS idx_donations_donor_date
    ON donations (donor_id, donation_date DESC);

-- Index 3 (composite): optimizes expiry sweeps, quarantine checks, and status reports.
CREATE INDEX IF NOT EXISTS idx_blood_units_status_expires
    ON blood_units (status, expires_at);

-- Update statistics so the planner immediately accounts for the new indexes
ANALYZE blood_units;
ANALYZE donations;

-- -----------------------------------------------------------------------------
-- AFTER creating indexes
-- -----------------------------------------------------------------------------

-- Benchmark 1 (after)
EXPLAIN ANALYZE
SELECT unit_id, unit_code, storage_unit_id, expires_at
FROM blood_units
WHERE status = 'available'
  AND component_type = 'red_cells'
  AND blood_group_id = (SELECT blood_group_id FROM blood_groups WHERE code = 'O-')
  AND expires_at > NOW()
ORDER BY expires_at ASC
LIMIT 10;

-- Benchmark 2 (after)
EXPLAIN ANALYZE
SELECT donation_id, donation_date, screening_status
FROM donations
WHERE donor_id = 42
ORDER BY donation_date DESC
LIMIT 1;

-- Benchmark 3 (after)
EXPLAIN ANALYZE
SELECT unit_id, unit_code, expires_at
FROM blood_units
WHERE status = 'available'
  AND expires_at <= NOW() + INTERVAL '7 days'
ORDER BY expires_at ASC;
