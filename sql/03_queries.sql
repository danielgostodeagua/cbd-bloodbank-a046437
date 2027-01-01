-- =============================================================================
-- 03_queries.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: 12 analytical and operational queries answering real domain
--          questions (joins, GROUP BY/HAVING, subqueries, CTEs, recursive CTE).
-- Requirements: A6
-- Target: PostgreSQL 16+
-- =============================================================================

SET search_path TO bloodbank, public;

-- -----------------------------------------------------------------------------
-- Q1: Available non-expired stock summary by blood group and component
-- Business question: How many usable bags do we currently have, and what is
--                    the earliest expiration date (FEFO) in each category?
-- Techniques: JOIN, WHERE filtering, GROUP BY, aggregates (COUNT, MIN, SUM)
-- -----------------------------------------------------------------------------
SELECT
    bg.code AS blood_group,
    bu.component_type,
    COUNT(*) AS available_bags,
    SUM(bu.volume_ml) AS total_volume_ml,
    MIN(bu.expires_at) AS earliest_expiry
FROM blood_units bu
JOIN blood_groups bg ON bg.blood_group_id = bu.blood_group_id
WHERE bu.status = 'available'
  AND bu.expires_at > NOW()
GROUP BY bg.code, bu.component_type
ORDER BY bu.component_type, bg.code;

-- -----------------------------------------------------------------------------
-- Q2: Units expiring within the next 7 days (waste-prevention watchlist)
-- Business question: Which available bags must be prioritized for dispatch
--                    this week before they expire?
-- Techniques: Multi-table JOIN, interval arithmetic
-- -----------------------------------------------------------------------------
SELECT
    bu.unit_code,
    bg.code AS blood_group,
    bu.component_type,
    bu.volume_ml,
    bu.expires_at,
    ROUND(EXTRACT(EPOCH FROM (bu.expires_at - NOW())) / 3600.0, 1) AS hours_remaining,
    su.code AS storage_unit_code,
    cc.name AS center_name,
    cc.city
FROM blood_units bu
JOIN blood_groups bg ON bg.blood_group_id = bu.blood_group_id
JOIN storage_units su ON su.storage_unit_id = bu.storage_unit_id
JOIN collection_centers cc ON cc.center_id = su.center_id
WHERE bu.status = 'available'
  AND bu.expires_at > NOW()
  AND bu.expires_at <= NOW() + INTERVAL '7 days'
ORDER BY bu.expires_at ASC, bu.unit_id ASC;

-- -----------------------------------------------------------------------------
-- Q3: Compatible available red-cell units for an A+ patient (FEFO order)
-- Business question: Which exact physical red-cell bags can safely be given
--                    to an A+ recipient, ordered by soonest expiry first?
-- Techniques: JOIN through compatibility matrix (blood_compatibility)
-- -----------------------------------------------------------------------------
SELECT
    bu.unit_code,
    donor_bg.code AS donor_blood_group,
    recip_bg.code AS recipient_blood_group,
    bu.expires_at,
    su.code AS storage_unit_code,
    cc.city
FROM blood_units bu
JOIN blood_groups donor_bg ON donor_bg.blood_group_id = bu.blood_group_id
JOIN blood_compatibility bc ON bc.donor_group_id = donor_bg.blood_group_id
JOIN blood_groups recip_bg ON recip_bg.blood_group_id = bc.recipient_group_id
JOIN storage_units su ON su.storage_unit_id = bu.storage_unit_id
JOIN collection_centers cc ON cc.center_id = su.center_id
WHERE recip_bg.code = 'A+'
  AND bu.component_type = 'red_cells'
  AND bu.status = 'available'
  AND bu.expires_at > NOW()
ORDER BY bu.expires_at ASC, bu.unit_id ASC
LIMIT 25;

-- -----------------------------------------------------------------------------
-- Q4: High-volume collection centers and screening pass rate
-- Business question: Which centers recorded at least 400 passed donations,
--                    and what is their screening pass rate and total volume?
-- Techniques: JOIN, GROUP BY, FILTER, HAVING
-- -----------------------------------------------------------------------------
SELECT
    cc.code AS center_code,
    cc.name AS center_name,
    cc.center_type,
    cc.region,
    COUNT(dn.donation_id) AS total_donations,
    COUNT(dn.donation_id) FILTER (WHERE dn.screening_status = 'passed') AS passed_donations,
    COUNT(dn.donation_id) FILTER (WHERE dn.screening_status = 'deferred') AS deferred_donations,
    COUNT(dn.donation_id) FILTER (WHERE dn.screening_status = 'rejected') AS rejected_donations,
    ROUND(
        100.0 * COUNT(dn.donation_id) FILTER (WHERE dn.screening_status = 'passed')
        / NULLIF(COUNT(dn.donation_id), 0),
        2
    ) AS pass_rate_pct,
    ROUND(SUM(dn.volume_ml) FILTER (WHERE dn.screening_status = 'passed') / 1000.0, 2) AS passed_liters
FROM collection_centers cc
JOIN donations dn ON dn.center_id = cc.center_id
GROUP BY cc.center_id, cc.code, cc.name, cc.center_type, cc.region
HAVING COUNT(dn.donation_id) FILTER (WHERE dn.screening_status = 'passed') >= 400
ORDER BY passed_donations DESC;

-- -----------------------------------------------------------------------------
-- Q5: Hospital demand and fulfillment rate (hospitals with >= 15 requests)
-- Business question: Which hospitals submit the highest demand and what share
--                    of their requested units has actually been allocated?
-- Techniques: JOIN, GROUP BY, HAVING, ratio calculation
-- -----------------------------------------------------------------------------
SELECT
    h.hospital_code,
    h.name AS hospital_name,
    h.hospital_type,
    h.priority_tier,
    COUNT(br.request_id) AS total_requests,
    SUM(br.quantity_requested) AS total_units_requested,
    SUM(br.allocated_units) AS total_units_allocated,
    SUM(br.quantity_requested - br.allocated_units) AS outstanding_units,
    ROUND(
        100.0 * SUM(br.allocated_units) / NULLIF(SUM(br.quantity_requested), 0),
        2
    ) AS fulfillment_rate_pct
FROM hospitals h
JOIN blood_requests br ON br.hospital_id = h.hospital_id
WHERE br.status <> 'cancelled'
GROUP BY h.hospital_id, h.hospital_code, h.name, h.hospital_type, h.priority_tier
HAVING COUNT(br.request_id) >= 15
ORDER BY h.priority_tier ASC, outstanding_units DESC;

-- -----------------------------------------------------------------------------
-- Q6: Unfulfilled critical and urgent requests prioritized for dispatch
-- Business question: Which pending/partial urgent requests need immediate
--                    attention based on urgency, hospital tier, and deadline?
-- Techniques: Multi-table JOIN, custom CASE ordering
-- -----------------------------------------------------------------------------
SELECT
    br.request_code,
    h.name AS hospital_name,
    h.priority_tier,
    bg.code AS blood_group,
    br.component_type,
    br.urgency,
    br.status,
    br.quantity_requested,
    br.allocated_units,
    (br.quantity_requested - br.allocated_units) AS units_missing,
    br.needed_by
FROM blood_requests br
JOIN hospitals h ON h.hospital_id = br.hospital_id
JOIN blood_groups bg ON bg.blood_group_id = br.blood_group_id
WHERE br.status IN ('pending', 'partially_fulfilled')
  AND br.urgency IN ('critical', 'urgent')
ORDER BY
    CASE br.urgency WHEN 'critical' THEN 1 ELSE 2 END,
    h.priority_tier ASC,
    br.needed_by ASC;

-- -----------------------------------------------------------------------------
-- Q7: Donors contributing more total passed volume than the donor average
-- Business question: Who are our above-average regular blood donors?
-- Techniques: GROUP BY, HAVING with scalar subquery
-- -----------------------------------------------------------------------------
SELECT
    dr.donor_code,
    dr.full_name,
    bg.code AS blood_group,
    dr.city,
    COUNT(dn.donation_id) AS passed_count,
    SUM(dn.volume_ml) AS total_volume_ml
FROM donors dr
JOIN blood_groups bg ON bg.blood_group_id = dr.blood_group_id
JOIN donations dn ON dn.donor_id = dr.donor_id
WHERE dn.screening_status = 'passed'
GROUP BY dr.donor_id, dr.donor_code, dr.full_name, bg.code, dr.city
HAVING SUM(dn.volume_ml) > (
    SELECT AVG(donor_totals.total_ml)
    FROM (
        SELECT SUM(volume_ml) AS total_ml
        FROM donations
        WHERE screening_status = 'passed'
        GROUP BY donor_id
    ) donor_totals
)
ORDER BY total_volume_ml DESC, dr.donor_code ASC
LIMIT 30;

-- -----------------------------------------------------------------------------
-- Q8: Blood groups with fewer than 10 available red-cell bags (or zero)
-- Business question: Which blood groups currently suffer a red-cell shortage,
--                    including groups with zero available bags at all?
-- Techniques: LEFT JOIN + NOT EXISTS / subquery check
-- -----------------------------------------------------------------------------
SELECT
    bg.code AS blood_group,
    COUNT(bu.unit_id) AS available_red_cells,
    NOT EXISTS (
        SELECT 1
        FROM blood_units bu2
        WHERE bu2.blood_group_id = bg.blood_group_id
          AND bu2.component_type = 'red_cells'
          AND bu2.status = 'available'
          AND bu2.expires_at > NOW()
    ) AS is_completely_out
FROM blood_groups bg
LEFT JOIN blood_units bu
  ON bu.blood_group_id = bg.blood_group_id
 AND bu.component_type = 'red_cells'
 AND bu.status = 'available'
 AND bu.expires_at > NOW()
GROUP BY bg.blood_group_id, bg.code
HAVING COUNT(bu.unit_id) < 10
ORDER BY available_red_cells ASC, bg.code ASC;

-- -----------------------------------------------------------------------------
-- Q9: Storage unit utilization & derived-counter consistency audit
-- Business question: How full is each fridge/freezer/agitator, and does its
--                    derived current_unit_count match the live row count?
-- Techniques: CTE, LEFT JOIN, FILTER, consistency verification
-- -----------------------------------------------------------------------------
WITH live_counts AS (
    SELECT
        storage_unit_id,
        COUNT(*) FILTER (
            WHERE status IN ('quarantine', 'available', 'reserved')
        )::integer AS actual_stored_count
    FROM blood_units
    GROUP BY storage_unit_id
)
SELECT
    su.code AS storage_unit_code,
    cc.code AS center_code,
    su.unit_type,
    su.capacity_units,
    su.current_unit_count AS cached_count,
    COALESCE(lc.actual_stored_count, 0) AS actual_count,
    (su.current_unit_count - COALESCE(lc.actual_stored_count, 0)) AS count_diff,
    ROUND(100.0 * su.current_unit_count / su.capacity_units, 2) AS utilization_pct
FROM storage_units su
JOIN collection_centers cc ON cc.center_id = su.center_id
LEFT JOIN live_counts lc ON lc.storage_unit_id = su.storage_unit_id
ORDER BY utilization_pct DESC, su.code ASC;

-- -----------------------------------------------------------------------------
-- Q10: Monthly blood unit production vs. waste (expired/discarded) trend
-- Business question: Over the past 12 months, how many bags were produced
--                    each month and what percentage ended expired/discarded?
-- Techniques: CTE, DATE_TRUNC, conditional aggregates
-- -----------------------------------------------------------------------------
WITH monthly_units AS (
    SELECT
        DATE_TRUNC('month', collected_at)::date AS month_start,
        COUNT(*) AS produced_units,
        COUNT(*) FILTER (WHERE status IN ('dispatched', 'transfused')) AS used_units,
        COUNT(*) FILTER (WHERE status IN ('expired', 'discarded')) AS wasted_units,
        COUNT(*) FILTER (WHERE status IN ('quarantine', 'available', 'reserved')) AS in_storage_units
    FROM blood_units
    WHERE collected_at >= NOW() - INTERVAL '12 months'
    GROUP BY DATE_TRUNC('month', collected_at)::date
)
SELECT
    month_start,
    produced_units,
    used_units,
    wasted_units,
    in_storage_units,
    ROUND(100.0 * wasted_units / NULLIF(produced_units, 0), 2) AS waste_rate_pct
FROM monthly_units
ORDER BY month_start ASC;

-- -----------------------------------------------------------------------------
-- Q11: Eligible O- donors currently cleared to donate again
-- Business question: Which universal O- donors can be contacted today for a
--                    new donation (respecting 90d M / 120d F cooldown)?
-- Techniques: CTE, sex-dependent interval rule, COALESCE
-- -----------------------------------------------------------------------------
WITH last_donation AS (
    SELECT
        donor_id,
        MAX(donation_date) AS last_donation_at,
        COUNT(*) FILTER (WHERE screening_status = 'passed') AS past_passed_donations
    FROM donations
    GROUP BY donor_id
)
SELECT
    dr.donor_code,
    dr.full_name,
    dr.biological_sex,
    dr.city,
    dr.email,
    COALESCE(ld.past_passed_donations, 0) AS past_passed_donations,
    ld.last_donation_at::date AS last_donation_date,
    (
        ld.last_donation_at + CASE
            WHEN dr.biological_sex = 'M' THEN INTERVAL '90 days'
            ELSE INTERVAL '120 days'
        END
    )::date AS next_eligible_date
FROM donors dr
JOIN blood_groups bg ON bg.blood_group_id = dr.blood_group_id
LEFT JOIN last_donation ld ON ld.donor_id = dr.donor_id
WHERE bg.code = 'O-'
  AND dr.is_eligible = TRUE
  AND (
        ld.last_donation_at IS NULL
     OR NOW() >= ld.last_donation_at + CASE
            WHEN dr.biological_sex = 'M' THEN INTERVAL '90 days'
            ELSE INTERVAL '120 days'
        END
  )
ORDER BY ld.last_donation_at ASC NULLS FIRST, dr.donor_code ASC
LIMIT 25;

-- -----------------------------------------------------------------------------
-- Q12: Recursive organizational hierarchy with rolled-up passed donations
-- Business question: What is the full tree of collection centers (HQ ->
--                    regional -> fixed/mobile), and how many passed donations
--                    does each branch contribute including all sub-centers?
-- Techniques: WITH RECURSIVE CTE, cycle guard, array path roll-up
-- -----------------------------------------------------------------------------
WITH RECURSIVE center_tree AS (
    SELECT
        center_id,
        parent_center_id,
        code,
        name,
        center_type,
        0 AS depth,
        code::text AS path,
        ARRAY[center_id] AS ancestors
    FROM collection_centers
    WHERE parent_center_id IS NULL

    UNION ALL

    SELECT
        c.center_id,
        c.parent_center_id,
        c.code,
        c.name,
        c.center_type,
        ct.depth + 1,
        ct.path || ' > ' || c.code,
        ct.ancestors || c.center_id
    FROM collection_centers c
    JOIN center_tree ct ON c.parent_center_id = ct.center_id
    WHERE NOT (c.center_id = ANY (ct.ancestors))
),
center_donations AS (
    SELECT
        center_id,
        COUNT(*) AS direct_donations,
        COUNT(*) FILTER (WHERE screening_status = 'passed') AS direct_passed
    FROM donations
    GROUP BY center_id
)
SELECT
    REPEAT('  ', ct.depth) || ct.name AS hierarchy_label,
    ct.code,
    ct.center_type,
    ct.depth,
    ct.path,
    COALESCE(cd.direct_donations, 0) AS direct_donations,
    COALESCE((
        SELECT SUM(cd2.direct_passed)
        FROM center_tree sub
        JOIN center_donations cd2 ON cd2.center_id = sub.center_id
        WHERE ct.center_id = ANY (sub.ancestors)
    ), 0) AS subtree_passed_donations
FROM center_tree ct
LEFT JOIN center_donations cd ON cd.center_id = ct.center_id
ORDER BY ct.path;
