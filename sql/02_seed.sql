-- =============================================================================
-- 02_seed.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Populate all tables with 100% synthetic/fictional data using SQL
--          (generate_series + CTEs). High-volume table blood_units gets
--          ~12,600 rows (above the 10,000-row requirement).
-- Requirements: A5
-- Target: PostgreSQL 16+
-- Note: Runs before 06_triggers.sql, so derived counters are synchronized at
--       the end of this script. audit_log is intentionally left empty here so
--       all audit rows come exclusively from the AFTER audit triggers.
-- =============================================================================

SET search_path TO bloodbank, public;

BEGIN;

-- -----------------------------------------------------------------------------
-- 1. blood_groups (8 standard ABO/Rh groups)
-- -----------------------------------------------------------------------------
INSERT INTO blood_groups (code, abo_group, rh_factor) VALUES
    ('O-',  'O',  '-'),
    ('O+',  'O',  '+'),
    ('A-',  'A',  '-'),
    ('A+',  'A',  '+'),
    ('B-',  'B',  '-'),
    ('B+',  'B',  '+'),
    ('AB-', 'AB', '-'),
    ('AB+', 'AB', '+');

-- -----------------------------------------------------------------------------
-- 2. blood_compatibility (27 valid ABO/Rh donor -> recipient red-cell pairs)
-- -----------------------------------------------------------------------------
INSERT INTO blood_compatibility (donor_group_id, recipient_group_id)
SELECT d.blood_group_id, r.blood_group_id
FROM blood_groups d
JOIN blood_groups r
  ON (
        (d.code = 'O-'  AND r.code IN ('O-', 'O+', 'A-', 'A+', 'B-', 'B+', 'AB-', 'AB+'))
     OR (d.code = 'O+'  AND r.code IN ('O+', 'A+', 'B+', 'AB+'))
     OR (d.code = 'A-'  AND r.code IN ('A-', 'A+', 'AB-', 'AB+'))
     OR (d.code = 'A+'  AND r.code IN ('A+', 'AB+'))
     OR (d.code = 'B-'  AND r.code IN ('B-', 'B+', 'AB-', 'AB+'))
     OR (d.code = 'B+'  AND r.code IN ('B+', 'AB+'))
     OR (d.code = 'AB-' AND r.code IN ('AB-', 'AB+'))
     OR (d.code = 'AB+' AND r.code IN ('AB+'))
  );

-- -----------------------------------------------------------------------------
-- 3. collection_centers (12 centers across 3 hierarchy levels)
--    Level 1: National HQ
--    Level 2: 3 Regional Hubs (North, Center, South)
--    Level 3: 5 Fixed Centers + 3 Mobile Drives
-- -----------------------------------------------------------------------------
INSERT INTO collection_centers (parent_center_id, code, name, center_type, city, region, address, phone)
VALUES (
    NULL,
    'CTR-HQ-01',
    'National Blood Bank Headquarters',
    'headquarters',
    'Porto',
    'Norte',
    'Rua da Sede Nacional 100',
    '+351220000100'
);

INSERT INTO collection_centers (parent_center_id, code, name, center_type, city, region, address, phone)
SELECT hq.center_id, v.code, v.name, 'regional', v.city, v.region, v.address, v.phone
FROM collection_centers hq
CROSS JOIN (VALUES
    ('CTR-REG-N', 'Northern Regional Blood Hub', 'Porto',   'Norte',  'Avenida do Norte 210',   '+351220000201'),
    ('CTR-REG-C', 'Central Regional Blood Hub',  'Coimbra', 'Centro', 'Rua do Centro 45',       '+351239000202'),
    ('CTR-REG-S', 'Southern Regional Blood Hub', 'Lisboa',  'Lisboa', 'Avenida do Sul 320',     '+351210000203')
) AS v(code, name, city, region, address, phone)
WHERE hq.code = 'CTR-HQ-01';

INSERT INTO collection_centers (parent_center_id, code, name, center_type, city, region, address, phone)
SELECT p.center_id, v.code, v.name, v.center_type, v.city, v.region, v.address, v.phone
FROM (VALUES
    ('CTR-REG-N', 'CTR-FIX-BRG', 'Braga Fixed Donation Center',      'fixed',  'Braga',     'Norte',    'Rua da Liberdade 14',     '+351253000301'),
    ('CTR-REG-N', 'CTR-FIX-MAI', 'Maia Fixed Donation Center',       'fixed',  'Maia',      'Norte',    'Praça Central 8',         '+351229000302'),
    ('CTR-REG-N', 'CTR-MOB-N1',  'Minho Mobile Blood Drive Unit 1',  'mobile', 'Guimarães', 'Norte',    'Parque da Cidade (Base)', '+351253000303'),
    ('CTR-REG-C', 'CTR-FIX-AVR', 'Aveiro Fixed Donation Center',     'fixed',  'Aveiro',    'Centro',   'Rua dos Canais 22',       '+351234000304'),
    ('CTR-REG-C', 'CTR-FIX-VIS', 'Viseu Fixed Donation Center',      'fixed',  'Viseu',     'Centro',   'Largo do Jardim 5',       '+351232000305'),
    ('CTR-REG-C', 'CTR-MOB-C1',  'Leiria Mobile Blood Drive Unit 1', 'mobile', 'Leiria',    'Centro',   'Zona Desportiva (Base)',  '+351244000306'),
    ('CTR-REG-S', 'CTR-FIX-EVR', 'Évora Fixed Donation Center',      'fixed',  'Évora',     'Alentejo', 'Rua Romana 31',           '+351266000307'),
    ('CTR-REG-S', 'CTR-MOB-S1',  'Algarve Mobile Blood Drive Unit 1','mobile', 'Faro',      'Algarve',  'Marina Leste (Base)',     '+351289000308')
) AS v(parent_code, code, name, center_type, city, region, address, phone)
JOIN collection_centers p ON p.code = v.parent_code;

-- -----------------------------------------------------------------------------
-- 4. storage_units (24 units: 8 refrigerators, 8 freezers, 8 platelet agitators)
--    Placed across HQ, 3 regional hubs, and 4 fixed centers.
-- -----------------------------------------------------------------------------
INSERT INTO storage_units (center_id, code, unit_type, target_min_temp_c, target_max_temp_c, capacity_units)
SELECT c.center_id,
       'FRG-' || REPLACE(c.code, 'CTR-', ''),
       'refrigerator',
       2.0, 6.0, 1500
FROM collection_centers c
WHERE c.code IN ('CTR-HQ-01','CTR-REG-N','CTR-REG-C','CTR-REG-S',
                 'CTR-FIX-BRG','CTR-FIX-MAI','CTR-FIX-AVR','CTR-FIX-VIS')
UNION ALL
SELECT c.center_id,
       'FRZ-' || REPLACE(c.code, 'CTR-', ''),
       'freezer',
       -30.0, -18.0, 1500
FROM collection_centers c
WHERE c.code IN ('CTR-HQ-01','CTR-REG-N','CTR-REG-C','CTR-REG-S',
                 'CTR-FIX-BRG','CTR-FIX-MAI','CTR-FIX-AVR','CTR-FIX-VIS')
UNION ALL
SELECT c.center_id,
       'PLT-' || REPLACE(c.code, 'CTR-', ''),
       'platelet_agitator',
       20.0, 24.0, 800
FROM collection_centers c
WHERE c.code IN ('CTR-HQ-01','CTR-REG-N','CTR-REG-C','CTR-REG-S',
                 'CTR-FIX-BRG','CTR-FIX-MAI','CTR-FIX-AVR','CTR-FIX-VIS');

-- -----------------------------------------------------------------------------
-- 5. hospitals (15 fictional partner hospitals)
-- -----------------------------------------------------------------------------
INSERT INTO hospitals (hospital_code, name, city, region, hospital_type, priority_tier, emergency_contact) VALUES
    ('HSP-001', 'Hospital Geral do Norte',          'Porto',     'Norte',    'public',   1, 'desk-hsp001@example.org'),
    ('HSP-002', 'Centro Hospitalar da Maia',        'Maia',      'Norte',    'public',   1, 'desk-hsp002@example.org'),
    ('HSP-003', 'Hospital de São Marcos (Fictício)','Braga',     'Norte',    'public',   1, 'desk-hsp003@example.org'),
    ('HSP-004', 'Clínica Atlântico Porto',          'Porto',     'Norte',    'private',  2, 'desk-hsp004@example.org'),
    ('HSP-005', 'Hospital Militar do Norte',        'Porto',     'Norte',    'military', 2, 'desk-hsp005@example.org'),
    ('HSP-006', 'Hospital Universitário do Centro', 'Coimbra',   'Centro',   'public',   1, 'desk-hsp006@example.org'),
    ('HSP-007', 'Hospital da Ria',                  'Aveiro',    'Centro',   'public',   2, 'desk-hsp007@example.org'),
    ('HSP-008', 'Hospital Serrana de Viseu',        'Viseu',     'Centro',   'public',   2, 'desk-hsp008@example.org'),
    ('HSP-009', 'Unidade Privada Lis',              'Leiria',    'Centro',   'private',  3, 'desk-hsp009@example.org'),
    ('HSP-010', 'Centro de Trauma de Lisboa',       'Lisboa',    'Lisboa',   'public',   1, 'desk-hsp010@example.org'),
    ('HSP-011', 'Hospital Cidadela',                'Lisboa',    'Lisboa',   'private',  2, 'desk-hsp011@example.org'),
    ('HSP-012', 'Hospital Militar Central',         'Lisboa',    'Lisboa',   'military', 1, 'desk-hsp012@example.org'),
    ('HSP-013', 'Hospital do Alentejo Central',     'Évora',     'Alentejo', 'public',   2, 'desk-hsp013@example.org'),
    ('HSP-014', 'Hospital Costeiro do Algarve',     'Faro',      'Algarve',  'public',   1, 'desk-hsp014@example.org'),
    ('HSP-015', 'Clínica Sul Saúde',                'Lagos',     'Algarve',  'private',  3, 'desk-hsp015@example.org');

-- -----------------------------------------------------------------------------
-- 6. donors (4,000 synthetic donors with realistic ABO/Rh distribution)
--    All donors are at least 20 years old and weigh >= 52 kg.
-- -----------------------------------------------------------------------------
WITH names AS (
    SELECT
        ARRAY[
            'Ana','Beatriz','Bruno','Carlos','Catarina','Diogo','Duarte','Eva',
            'Fábio','Filipa','Gabriel','Helena','Inês','João','Lara','Lucas',
            'Mariana','Miguel','Nuno','Patrícia','Pedro','Rafael','Rita','Sara',
            'Sofia','Tiago','Tomás','Vasco'
        ] AS first_names,
        ARRAY[
            'Almeida','Barbosa','Cardoso','Carvalho','Costa','Dias','Fernandes',
            'Ferreira','Gomes','Lopes','Martins','Mendes','Moreira','Nunes',
            'Oliveira','Pereira','Pinto','Ribeiro','Rocha','Santos','Silva',
            'Sousa','Teixeira','Vieira'
        ] AS last_names,
        ARRAY[
            'Porto','Maia','Braga','Guimarães','Coimbra',
            'Aveiro','Viseu','Leiria','Lisboa','Faro'
        ] AS cities
)
INSERT INTO donors (
    donor_code, full_name, date_of_birth, biological_sex,
    blood_group_id, weight_kg, email, phone, city, is_eligible
)
SELECT
    'DNR-' || LPAD(g::text, 5, '0'),
    n.first_names[1 + (g % array_length(n.first_names, 1))]
        || ' '
        || n.last_names[1 + ((g * 7) % array_length(n.last_names, 1))],
    (CURRENT_DATE - ((20 + (g * 7 % 45)) * 365 + (g * 31 % 360)))::date,
    CASE WHEN g % 2 = 0 THEN 'F' ELSE 'M' END,
    bg.blood_group_id,
    ROUND((52.0 + ((g * 37) % 5800) / 100.0)::numeric, 2),
    'donor' || LPAD(g::text, 5, '0') || '@example.org',
    '+3519' || LPAD(((10000000 + g * 19) % 90000000)::text, 8, '0'),
    n.cities[1 + (g % array_length(n.cities, 1))],
    (g % 25 <> 0)
FROM generate_series(1, 4000) AS g
CROSS JOIN names n
JOIN blood_groups bg
  ON bg.code = CASE
      WHEN (g % 100) < 35 THEN 'O+'
      WHEN (g % 100) < 71 THEN 'A+'
      WHEN (g % 100) < 79 THEN 'B+'
      WHEN (g % 100) < 82 THEN 'AB+'
      WHEN (g % 100) < 89 THEN 'O-'
      WHEN (g % 100) < 96 THEN 'A-'
      WHEN (g % 100) < 99 THEN 'B-'
      ELSE 'AB-'
  END;

-- -----------------------------------------------------------------------------
-- 7. donations (6,000 donations: 1st donation for all 4,000 donors + 2nd for
--    donors 1..2,000 spaced EXACTLY 180 days apart to respect 90d M / 120d F).
-- -----------------------------------------------------------------------------
WITH centers AS (
    SELECT array_agg(center_id ORDER BY center_id) AS ids
    FROM collection_centers
),
numbered_donors AS (
    SELECT
        donor_id,
        ROW_NUMBER() OVER (ORDER BY donor_id) AS rn
    FROM donors
),
donation_plan AS (
    -- Recent / single donations for donors 1..2000 (1..180 days ago)
    SELECT
        d.donor_id,
        d.rn,
        1 AS seq_no,
        NOW() - ((1 + (d.rn % 180)) || ' days')::interval
              - ((d.rn % 12) || ' hours')::interval AS donation_date
    FROM numbered_donors d
    WHERE d.rn <= 2000

    UNION ALL

    -- Earlier donation for donors 1..2000 (always exactly 180 days earlier)
    SELECT
        d.donor_id,
        d.rn,
        2 AS seq_no,
        NOW() - ((1 + (d.rn % 180)) || ' days')::interval
              - INTERVAL '180 days'
              - ((d.rn % 12) || ' hours')::interval AS donation_date
    FROM numbered_donors d
    WHERE d.rn <= 2000

    UNION ALL

    -- Single donation for donors 2001..4000 (1..360 days ago)
    SELECT
        d.donor_id,
        d.rn,
        1 AS seq_no,
        NOW() - ((1 + (d.rn % 360)) || ' days')::interval
              - ((d.rn % 12) || ' hours')::interval AS donation_date
    FROM numbered_donors d
    WHERE d.rn > 2000
)
INSERT INTO donations (
    donor_id, center_id, donation_date, volume_ml,
    hemoglobin_g_dl, screening_status, notes
)
SELECT
    dp.donor_id,
    c.ids[1 + ((dp.rn + dp.seq_no) % array_length(c.ids, 1))],
    dp.donation_date,
    400 + ((dp.rn * 17 + dp.seq_no * 13) % 101),
    ROUND((12.6 + ((dp.rn * 13 + dp.seq_no * 7) % 52) / 10.0)::numeric, 1),
    CASE
        WHEN ((dp.rn * 3 + dp.seq_no) % 100) < 90 THEN 'passed'
        WHEN ((dp.rn * 3 + dp.seq_no) % 100) < 96 THEN 'deferred'
        ELSE 'rejected'
    END,
    CASE
        WHEN ((dp.rn * 3 + dp.seq_no) % 100) < 90 THEN 'Standard screening passed.'
        WHEN ((dp.rn * 3 + dp.seq_no) % 100) < 96 THEN 'Temporarily deferred during triage.'
        ELSE 'Rejected during lab screening.'
    END
FROM donation_plan dp
CROSS JOIN centers c
ORDER BY dp.donation_date, dp.donor_id;

-- -----------------------------------------------------------------------------
-- 8. blood_units (~12,600 rows from passed donations)
--    Every passed donation produces:
--      - red_cells (42-day shelf life, refrigerator)
--      - plasma    (365-day shelf life, freezer)
--    Every 3rd passed donation also produces:
--      - platelets (5-day shelf life, platelet_agitator)
-- -----------------------------------------------------------------------------
WITH storage_pools AS (
    SELECT
        array_agg(storage_unit_id ORDER BY storage_unit_id)
            FILTER (WHERE unit_type = 'refrigerator')      AS frg_ids,
        array_agg(storage_unit_id ORDER BY storage_unit_id)
            FILTER (WHERE unit_type = 'freezer')           AS frz_ids,
        array_agg(storage_unit_id ORDER BY storage_unit_id)
            FILTER (WHERE unit_type = 'platelet_agitator') AS plt_ids
    FROM storage_units
),
passed_donations AS (
    SELECT
        dn.donation_id,
        dr.blood_group_id,
        dn.donation_date
    FROM donations dn
    JOIN donors dr ON dr.donor_id = dn.donor_id
    WHERE dn.screening_status = 'passed'
),
unit_plan AS (
    SELECT
        pd.donation_id,
        pd.blood_group_id,
        'red_cells' AS component_type,
        'RBC'       AS code_suffix,
        280         AS volume_ml,
        pd.donation_date AS collected_at,
        pd.donation_date + INTERVAL '42 days' AS expires_at,
        sp.frg_ids[1 + (pd.donation_id % array_length(sp.frg_ids, 1))] AS storage_unit_id
    FROM passed_donations pd
    CROSS JOIN storage_pools sp

    UNION ALL

    SELECT
        pd.donation_id,
        pd.blood_group_id,
        'plasma' AS component_type,
        'PLS'    AS code_suffix,
        250      AS volume_ml,
        pd.donation_date AS collected_at,
        pd.donation_date + INTERVAL '365 days' AS expires_at,
        sp.frz_ids[1 + (pd.donation_id % array_length(sp.frz_ids, 1))] AS storage_unit_id
    FROM passed_donations pd
    CROSS JOIN storage_pools sp

    UNION ALL

    SELECT
        pd.donation_id,
        pd.blood_group_id,
        'platelets' AS component_type,
        'PLT'       AS code_suffix,
        220         AS volume_ml,
        pd.donation_date AS collected_at,
        pd.donation_date + INTERVAL '5 days' AS expires_at,
        sp.plt_ids[1 + (pd.donation_id % array_length(sp.plt_ids, 1))] AS storage_unit_id
    FROM passed_donations pd
    CROSS JOIN storage_pools sp
    WHERE pd.donation_id % 3 = 0
)
INSERT INTO blood_units (
    unit_code, donation_id, blood_group_id, storage_unit_id,
    component_type, volume_ml, collected_at, expires_at, status, updated_at
)
SELECT
    'UNT-' || LPAD(up.donation_id::text, 6, '0') || '-' || up.code_suffix,
    up.donation_id,
    up.blood_group_id,
    up.storage_unit_id,
    up.component_type,
    up.volume_ml,
    up.collected_at,
    up.expires_at,
    CASE
        WHEN up.expires_at <= NOW() THEN
            CASE WHEN up.donation_id % 10 < 7 THEN 'expired' ELSE 'discarded' END
        WHEN up.collected_at >= NOW() - INTERVAL '2 days'
             AND up.donation_id % 5 = 0 THEN 'quarantine'
        ELSE 'available'
    END,
    up.collected_at
FROM unit_plan up;

-- -----------------------------------------------------------------------------
-- 9. blood_requests (400 hospital requests)
-- -----------------------------------------------------------------------------
WITH hosp_pool AS (
    SELECT array_agg(hospital_id ORDER BY hospital_id) AS ids
    FROM hospitals
),
group_pool AS (
    SELECT array_agg(blood_group_id ORDER BY code) AS ids
    FROM blood_groups
)
INSERT INTO blood_requests (
    request_code, hospital_id, blood_group_id, component_type,
    quantity_requested, urgency, status, requested_at, needed_by, notes
)
SELECT
    'REQ-2026-' || LPAD(g::text, 4, '0'),
    hp.ids[1 + ((g * 3) % array_length(hp.ids, 1))],
    gp.ids[1 + ((g * 5) % array_length(gp.ids, 1))],
    CASE
        WHEN g % 10 < 6 THEN 'red_cells'
        WHEN g % 10 < 9 THEN 'plasma'
        ELSE 'platelets'
    END,
    1 + (g % 5),
    CASE
        WHEN g % 10 < 5 THEN 'routine'
        WHEN g % 10 < 8 THEN 'urgent'
        ELSE 'critical'
    END,
    CASE
        WHEN g % 20 = 0 THEN 'cancelled'
        ELSE 'pending'
    END,
    NOW() - ((1 + (g % 35)) || ' days')::interval,
    NOW() - ((1 + (g % 35)) || ' days')::interval + INTERVAL '48 hours',
    CASE
        WHEN g % 20 = 0 THEN 'Cancelled by requesting ward.'
        ELSE 'Standard synthetic hospital supply request.'
    END
FROM generate_series(1, 400) AS g
CROSS JOIN hosp_pool hp
CROSS JOIN group_pool gp;

-- -----------------------------------------------------------------------------
-- 10. request_allocations
--     Assigns compatible non-expired units to active requests, keeping
--     strictly <= 1 active allocation per unit and <= quantity_requested per
--     request. Also adds 40 historical 'released' rows to exercise the partial
--     unique index.
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_req        RECORD;
    v_unit       RECORD;
    v_alloc_cnt  INTEGER;
    v_target_qty INTEGER;
    v_alloc_stat VARCHAR(20);
    v_alloc_at   TIMESTAMPTZ;
    v_disp_at    TIMESTAMPTZ;
    v_transf_at  TIMESTAMPTZ;
BEGIN
    FOR v_req IN
        SELECT request_id, blood_group_id, component_type,
               quantity_requested, urgency, requested_at
        FROM blood_requests
        WHERE status <> 'cancelled'
        ORDER BY
            CASE urgency WHEN 'critical' THEN 1 WHEN 'urgent' THEN 2 ELSE 3 END,
            requested_at,
            request_id
        LIMIT 300
    LOOP
        v_alloc_cnt := 0;

        -- Mix of full and partial fulfillment so queries show every status
        IF v_req.request_id % 4 = 0 THEN
            v_target_qty := GREATEST(1, v_req.quantity_requested - 1);
        ELSIF v_req.request_id % 11 = 0 THEN
            v_target_qty := 0;
        ELSE
            v_target_qty := v_req.quantity_requested;
        END IF;

        IF v_target_qty = 0 THEN
            CONTINUE;
        END IF;

        FOR v_unit IN
            SELECT u.unit_id, u.collected_at, u.expires_at
            FROM blood_units u
            WHERE u.component_type = v_req.component_type
              AND u.status = 'available'
              AND u.expires_at > GREATEST(v_req.requested_at, u.collected_at + INTERVAL '6 hours') + INTERVAL '6 hours'
              AND (
                    (v_req.component_type = 'red_cells' AND EXISTS (
                        SELECT 1
                        FROM blood_compatibility bc
                        WHERE bc.donor_group_id = u.blood_group_id
                          AND bc.recipient_group_id = v_req.blood_group_id
                    ))
                 OR (v_req.component_type <> 'red_cells' AND u.blood_group_id = v_req.blood_group_id)
              )
            ORDER BY u.expires_at, u.unit_id
            LIMIT v_target_qty
        LOOP
            v_alloc_at := GREATEST(v_req.requested_at, v_unit.collected_at + INTERVAL '6 hours');

            IF v_req.request_id % 3 = 0 THEN
                v_alloc_stat := 'reserved';
                v_disp_at    := NULL;
                v_transf_at  := NULL;
            ELSIF v_req.request_id % 3 = 1 THEN
                v_alloc_stat := 'dispatched';
                v_disp_at    := v_alloc_at + INTERVAL '2 hours';
                v_transf_at  := NULL;
            ELSE
                v_alloc_stat := 'transfused';
                v_disp_at    := v_alloc_at + INTERVAL '2 hours';
                v_transf_at  := v_disp_at  + INTERVAL '3 hours';
            END IF;

            INSERT INTO request_allocations (
                request_id, unit_id, allocation_status,
                allocated_at, dispatched_at, transfused_at, allocated_by
            ) VALUES (
                v_req.request_id, v_unit.unit_id, v_alloc_stat,
                v_alloc_at, v_disp_at, v_transf_at, 'seed_loader'
            );

            UPDATE blood_units
            SET status = v_alloc_stat,
                updated_at = COALESCE(v_transf_at, v_disp_at, v_alloc_at)
            WHERE unit_id = v_unit.unit_id;

            v_alloc_cnt := v_alloc_cnt + 1;
        END LOOP;
    END LOOP;
END;
$$;

-- Add up to 40 historical 'released' allocations pointing to currently available
-- plasma bags of matching blood group
INSERT INTO request_allocations (
    request_id, unit_id, allocation_status,
    allocated_at, released_reason, allocated_by
)
SELECT
    r.request_id,
    u.unit_id,
    'released',
    GREATEST(r.requested_at, u.collected_at + INTERVAL '4 hours'),
    'Hospital procedure postponed; bag returned to available stock.',
    'seed_loader'
FROM (
    SELECT unit_id, blood_group_id, collected_at,
           ROW_NUMBER() OVER (PARTITION BY blood_group_id ORDER BY unit_id) AS rn
    FROM blood_units
    WHERE status = 'available'
      AND component_type = 'plasma'
) u
JOIN (
    SELECT request_id, blood_group_id, requested_at,
           ROW_NUMBER() OVER (PARTITION BY blood_group_id ORDER BY request_id) AS rn
    FROM blood_requests
    WHERE status <> 'cancelled'
      AND component_type = 'plasma'
) r ON r.blood_group_id = u.blood_group_id AND r.rn = u.rn
LIMIT 40;

-- -----------------------------------------------------------------------------
-- 11. Synchronize derived counters (before triggers are created in 06_triggers.sql)
-- -----------------------------------------------------------------------------
UPDATE blood_requests br
SET allocated_units = sub.active_cnt,
    status = CASE
        WHEN br.status = 'cancelled' THEN 'cancelled'
        WHEN sub.active_cnt = 0 THEN 'pending'
        WHEN sub.active_cnt < br.quantity_requested THEN 'partially_fulfilled'
        ELSE 'fulfilled'
    END
FROM (
    SELECT
        r.request_id,
        COUNT(ra.allocation_id) FILTER (
            WHERE ra.allocation_status IN ('reserved', 'dispatched', 'transfused')
        )::integer AS active_cnt
    FROM blood_requests r
    LEFT JOIN request_allocations ra ON ra.request_id = r.request_id
    GROUP BY r.request_id
) sub
WHERE br.request_id = sub.request_id;

UPDATE storage_units su
SET current_unit_count = sub.stored_cnt
FROM (
    SELECT
        s.storage_unit_id,
        COUNT(u.unit_id) FILTER (
            WHERE u.status IN ('quarantine', 'available', 'reserved')
        )::integer AS stored_cnt
    FROM storage_units s
    LEFT JOIN blood_units u ON u.storage_unit_id = s.storage_unit_id
    GROUP BY s.storage_unit_id
) sub
WHERE su.storage_unit_id = sub.storage_unit_id;

COMMIT;
