-- =============================================================================
-- 08_tests.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Automated positive and negative tests covering:
--            - Every trigger in 06_triggers.sql (C2)
--            - Least-privilege roles (A4)
--            - PL/pgSQL functions & procedures (B1–B5)
--            - Explicit cursor + batch COMMIT procedure sp_expire_stale_units
-- Requirements: A4, B1–B5, C2
-- Target: PostgreSQL 16+
-- Note: Almost all tests run inside BEGIN ... ROLLBACK so no test data lingers.
--       sp_expire_stale_units contains COMMIT and is therefore tested at top
--       level right after the rollback block, with explicit cleanup afterward.
-- =============================================================================

SET search_path TO bloodbank, public;

BEGIN;

-- -----------------------------------------------------------------------------
-- TEST 1: trg_validate_donor (positive normalization + negative age < 18)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_name   VARCHAR(120);
    v_email  VARCHAR(120);
    v_bg_id  SMALLINT;
    v_caught BOOLEAN := FALSE;
BEGIN
    SELECT blood_group_id INTO v_bg_id FROM blood_groups WHERE code = 'O-';

    -- Positive: trims name and lowercases/trims email
    INSERT INTO donors (
        donor_code, full_name, date_of_birth, biological_sex,
        blood_group_id, weight_kg, email, city
    )
    VALUES (
        'TEST-DNR-01', '   Joana Teste   ', DATE '1996-03-15', 'F',
        v_bg_id, 61.00, '   JOANA.TESTE@EXAMPLE.ORG   ', 'Porto'
    )
    RETURNING full_name, email INTO v_name, v_email;

    IF v_name <> 'Joana Teste' OR v_email <> 'joana.teste@example.org' THEN
        RAISE EXCEPTION 'FAIL [trg_validate_donor positive]: got name="%", email="%"', v_name, v_email;
    END IF;

    -- Negative: underage donor (16 years old) must be rejected
    BEGIN
        INSERT INTO donors (
            donor_code, full_name, date_of_birth, biological_sex,
            blood_group_id, weight_kg, email, city
        )
        VALUES (
            'TEST-DNR-MINOR', 'Menor Teste', (CURRENT_DATE - INTERVAL '16 years')::date, 'M',
            v_bg_id, 60.00, 'minor.teste@example.org', 'Porto'
        );
    EXCEPTION
        WHEN check_violation THEN
            v_caught := TRUE;
    END;

    IF NOT v_caught THEN
        RAISE EXCEPTION 'FAIL [trg_validate_donor negative]: underage donor was NOT rejected!';
    END IF;

    RAISE NOTICE 'PASS [Test 1]: trg_validate_donor (positive normalization + negative age < 18)';
END;
$$;

-- -----------------------------------------------------------------------------
-- TEST 2: trg_validate_donation_rules (positive + ineligible + cooldown)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_donor_id   INTEGER;
    v_inelig_id  INTEGER;
    v_center_id  INTEGER;
    v_bg_id      SMALLINT;
    v_caught_in  BOOLEAN := FALSE;
    v_caught_cd  BOOLEAN := FALSE;
BEGIN
    SELECT donor_id INTO v_donor_id FROM donors WHERE donor_code = 'TEST-DNR-01';
    SELECT center_id INTO v_center_id FROM collection_centers WHERE code = 'CTR-HQ-01';
    SELECT blood_group_id INTO v_bg_id FROM blood_groups WHERE code = 'O-';

    INSERT INTO donors (
        donor_code, full_name, date_of_birth, biological_sex,
        blood_group_id, weight_kg, email, city, is_eligible
    )
    VALUES (
        'TEST-DNR-INELIG', 'Inelegivel Teste', DATE '1990-01-01', 'M',
        v_bg_id, 72.00, 'inelig.teste@example.org', 'Porto', FALSE
    )
    RETURNING donor_id INTO v_inelig_id;

    -- Positive: eligible donor with no prior donation succeeds
    INSERT INTO donations (donor_id, center_id, donation_date, volume_ml, hemoglobin_g_dl, screening_status, notes)
    VALUES (v_donor_id, v_center_id, NOW() - INTERVAL '150 days', 450, 14.0, 'passed', 'TEST-DON-OK');

    -- Positive: second donation 150 days later (> 120d for female) succeeds
    INSERT INTO donations (donor_id, center_id, donation_date, volume_ml, hemoglobin_g_dl, screening_status, notes)
    VALUES (v_donor_id, v_center_id, NOW(), 450, 13.9, 'passed', 'TEST-DON-OK-2');

    -- Negative 1: ineligible donor rejected
    BEGIN
        INSERT INTO donations (donor_id, center_id, donation_date, volume_ml, hemoglobin_g_dl, screening_status)
        VALUES (v_inelig_id, v_center_id, NOW(), 450, 14.5, 'passed');
    EXCEPTION
        WHEN check_violation THEN
            v_caught_in := TRUE;
    END;

    -- Negative 2: cooldown violation (30 days after last donation for female < 120d)
    BEGIN
        INSERT INTO donations (donor_id, center_id, donation_date, volume_ml, hemoglobin_g_dl, screening_status)
        VALUES (v_donor_id, v_center_id, NOW() + INTERVAL '30 days', 450, 13.5, 'passed');
    EXCEPTION
        WHEN check_violation THEN
            v_caught_cd := TRUE;
    END;

    IF NOT v_caught_in OR NOT v_caught_cd THEN
        RAISE EXCEPTION 'FAIL [trg_validate_donation_rules negative]: ineligible=%, cooldown=%',
            v_caught_in, v_caught_cd;
    END IF;

    RAISE NOTICE 'PASS [Test 2]: trg_validate_donation_rules (positive + ineligible + cooldown)';
END;
$$;

-- -----------------------------------------------------------------------------
-- TEST 3: trg_validate_blood_unit (positive + deferred + mismatch + expired)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_donor_id      INTEGER;
    v_passed_don_id INTEGER;
    v_def_don_id    INTEGER;
    v_center_id     INTEGER;
    v_o_neg         SMALLINT;
    v_a_pos         SMALLINT;
    v_frg_id        INTEGER;
    v_caught_def    BOOLEAN := FALSE;
    v_caught_grp    BOOLEAN := FALSE;
    v_caught_exp    BOOLEAN := FALSE;
BEGIN
    SELECT donor_id INTO v_donor_id FROM donors WHERE donor_code = 'TEST-DNR-01';
    SELECT center_id INTO v_center_id FROM collection_centers WHERE code = 'CTR-HQ-01';
    SELECT blood_group_id INTO v_o_neg FROM blood_groups WHERE code = 'O-';
    SELECT blood_group_id INTO v_a_pos FROM blood_groups WHERE code = 'A+';
    SELECT storage_unit_id INTO v_frg_id FROM storage_units WHERE code = 'FRG-HQ-01';

    SELECT donation_id INTO v_passed_don_id
    FROM donations WHERE notes = 'TEST-DON-OK-2' LIMIT 1;

    -- Create a deferred donation (far enough in the past to pass cooldown)
    INSERT INTO donations (donor_id, center_id, donation_date, volume_ml, hemoglobin_g_dl, screening_status, notes)
    VALUES (v_donor_id, v_center_id, NOW() - INTERVAL '320 days', 450, 12.6, 'deferred', 'TEST-DON-DEF')
    RETURNING donation_id INTO v_def_don_id;

    -- Positive: passed donation + matching O- group + operational fridge + future expiry
    INSERT INTO blood_units (
        unit_code, donation_id, blood_group_id, storage_unit_id,
        component_type, volume_ml, collected_at, expires_at, status
    )
    VALUES (
        'TEST-UNIT-01', v_passed_don_id, v_o_neg, v_frg_id,
        'red_cells', 280, NOW(), NOW() + INTERVAL '42 days', 'available'
    );

    -- Negative 1: unit from deferred donation rejected
    BEGIN
        INSERT INTO blood_units (
            unit_code, donation_id, blood_group_id, storage_unit_id,
            component_type, volume_ml, collected_at, expires_at, status
        )
        VALUES (
            'TEST-UNIT-DEF', v_def_don_id, v_o_neg, v_frg_id,
            'red_cells', 280, NOW(), NOW() + INTERVAL '42 days', 'quarantine'
        );
    EXCEPTION
        WHEN check_violation THEN
            v_caught_def := TRUE;
    END;

    -- Negative 2: mismatched blood group (A+ vs donor O-) rejected
    BEGIN
        INSERT INTO blood_units (
            unit_code, donation_id, blood_group_id, storage_unit_id,
            component_type, volume_ml, collected_at, expires_at, status
        )
        VALUES (
            'TEST-UNIT-GRP', v_passed_don_id, v_a_pos, v_frg_id,
            'plasma', 250, NOW(), NOW() + INTERVAL '365 days', 'available'
        );
    EXCEPTION
        WHEN check_violation THEN
            v_caught_grp := TRUE;
    END;

    -- Negative 3: already expired unit marked 'available' rejected
    BEGIN
        INSERT INTO blood_units (
            unit_code, donation_id, blood_group_id, storage_unit_id,
            component_type, volume_ml, collected_at, expires_at, status
        )
        VALUES (
            'TEST-UNIT-EXP', v_passed_don_id, v_o_neg, v_frg_id,
            'platelets', 220, NOW() - INTERVAL '10 days', NOW() - INTERVAL '5 days', 'available'
        );
    EXCEPTION
        WHEN check_violation THEN
            v_caught_exp := TRUE;
    END;

    IF NOT (v_caught_def AND v_caught_grp AND v_caught_exp) THEN
        RAISE EXCEPTION 'FAIL [trg_validate_blood_unit negative]: deferred=%, mismatch=%, expired=%',
            v_caught_def, v_caught_grp, v_caught_exp;
    END IF;

    RAISE NOTICE 'PASS [Test 3]: trg_validate_blood_unit (positive + deferred + mismatch + expired)';
END;
$$;

-- -----------------------------------------------------------------------------
-- TEST 4: trg_audit_blood_units (positive INSERT/UPDATE/DELETE + negative direct write)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_unit_id    INTEGER;
    v_ins_cnt    INTEGER;
    v_upd_cnt    INTEGER;
    v_del_cnt    INTEGER;
    v_caught_dir BOOLEAN := FALSE;
BEGIN
    SELECT unit_id INTO v_unit_id FROM blood_units WHERE unit_code = 'TEST-UNIT-01';

    -- Trigger UPDATE and DELETE on a cloned plasma row so TEST-UNIT-01 survives
    INSERT INTO blood_units (
        unit_code, donation_id, blood_group_id, storage_unit_id,
        component_type, volume_ml, collected_at, expires_at, status
    )
    SELECT 'TEST-UNIT-AUD', donation_id, blood_group_id, storage_unit_id,
           'plasma', 250, collected_at, collected_at + INTERVAL '365 days', 'available'
    FROM blood_units WHERE unit_id = v_unit_id
    RETURNING unit_id INTO v_unit_id;

    UPDATE blood_units SET status = 'discarded' WHERE unit_id = v_unit_id;
    DELETE FROM blood_units WHERE unit_id = v_unit_id;

    SELECT COUNT(*) INTO v_ins_cnt FROM audit_log
    WHERE table_name = 'blood_units' AND record_pk = v_unit_id::text AND operation = 'INSERT' AND new_data IS NOT NULL AND old_data IS NULL;

    SELECT COUNT(*) INTO v_upd_cnt FROM audit_log
    WHERE table_name = 'blood_units' AND record_pk = v_unit_id::text AND operation = 'UPDATE' AND new_data IS NOT NULL AND old_data IS NOT NULL;

    SELECT COUNT(*) INTO v_del_cnt FROM audit_log
    WHERE table_name = 'blood_units' AND record_pk = v_unit_id::text AND operation = 'DELETE' AND old_data IS NOT NULL AND new_data IS NULL;

    IF v_ins_cnt <> 1 OR v_upd_cnt <> 1 OR v_del_cnt <> 1 THEN
        RAISE EXCEPTION 'FAIL [trg_audit_blood_units positive]: INS=%, UPD=%, DEL=%',
            v_ins_cnt, v_upd_cnt, v_del_cnt;
    END IF;

    -- Negative: bloodbank_app cannot write directly to audit_log
    BEGIN
        SET LOCAL ROLE bloodbank_app;
        INSERT INTO audit_log (table_name, record_pk, operation)
        VALUES ('blood_units', '999999', 'INSERT');
    EXCEPTION
        WHEN insufficient_privilege THEN
            v_caught_dir := TRUE;
    END;
    RESET ROLE;

    IF NOT v_caught_dir THEN
        RAISE EXCEPTION 'FAIL [trg_audit_blood_units negative]: bloodbank_app wrote directly to audit_log!';
    END IF;

    RAISE NOTICE 'PASS [Test 4]: trg_audit_blood_units (positive I/U/D + negative direct write blocked)';
END;
$$;

-- -----------------------------------------------------------------------------
-- TEST 5: trg_sync_storage_count (positive transfer/state + negative overflow)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_don_id    INTEGER;
    v_o_neg     SMALLINT;
    v_frg1      INTEGER;
    v_frg2      INTEGER;
    v_c1_start  INTEGER;
    v_c2_start  INTEGER;
    v_c1_mid    INTEGER;
    v_c2_mid    INTEGER;
    v_c2_end    INTEGER;
    v_cap_frg   INTEGER;
    v_caught    BOOLEAN := FALSE;
BEGIN
    SELECT donation_id INTO v_don_id FROM donations WHERE notes = 'TEST-DON-OK' LIMIT 1;
    SELECT blood_group_id INTO v_o_neg FROM blood_groups WHERE code = 'O-';
    SELECT storage_unit_id, current_unit_count INTO v_frg1, v_c1_start FROM storage_units WHERE code = 'FRG-HQ-01';
    SELECT storage_unit_id, current_unit_count INTO v_frg2, v_c2_start FROM storage_units WHERE code = 'FRG-REG-N';

    -- Insert stored bag into frg1 (+1 on frg1)
    INSERT INTO blood_units (
        unit_code, donation_id, blood_group_id, storage_unit_id,
        component_type, volume_ml, collected_at, expires_at, status
    )
    VALUES (
        'TEST-UNIT-TR', v_don_id, v_o_neg, v_frg1,
        'red_cells', 280, NOW(), NOW() + INTERVAL '42 days', 'available'
    );

    -- Transfer bag to frg2 (-1 on frg1, +1 on frg2)
    UPDATE blood_units SET storage_unit_id = v_frg2 WHERE unit_code = 'TEST-UNIT-TR';

    SELECT current_unit_count INTO v_c1_mid FROM storage_units WHERE storage_unit_id = v_frg1;
    SELECT current_unit_count INTO v_c2_mid FROM storage_units WHERE storage_unit_id = v_frg2;

    -- Dispatch bag (leaves cold storage: -1 on frg2)
    UPDATE blood_units SET status = 'dispatched' WHERE unit_code = 'TEST-UNIT-TR';
    SELECT current_unit_count INTO v_c2_end FROM storage_units WHERE storage_unit_id = v_frg2;

    IF v_c1_mid <> v_c1_start OR v_c2_mid <> v_c2_start + 1 OR v_c2_end <> v_c2_start THEN
        RAISE EXCEPTION 'FAIL [trg_sync_storage_count positive]: c1 %->%, c2 %->%->%',
            v_c1_start, v_c1_mid, v_c2_start, v_c2_mid, v_c2_end;
    END IF;

    -- Negative: full storage unit rejects one extra stored bag via CHECK + trigger
    INSERT INTO storage_units (
        center_id, code, unit_type, target_min_temp_c, target_max_temp_c, capacity_units
    )
    SELECT center_id, 'TEST-FULL-FRG', 'refrigerator', 2.0, 6.0, 1
    FROM collection_centers WHERE code = 'CTR-HQ-01'
    RETURNING storage_unit_id INTO v_cap_frg;

    INSERT INTO blood_units (
        unit_code, donation_id, blood_group_id, storage_unit_id,
        component_type, volume_ml, collected_at, expires_at, status
    )
    VALUES (
        'TEST-UNIT-CAP1', v_don_id, v_o_neg, v_cap_frg,
        'plasma', 250, NOW(), NOW() + INTERVAL '365 days', 'available'
    );

    BEGIN
        INSERT INTO blood_units (
            unit_code, donation_id, blood_group_id, storage_unit_id,
            component_type, volume_ml, collected_at, expires_at, status
        )
        VALUES (
            'TEST-UNIT-CAP2', v_don_id, v_o_neg, v_cap_frg,
            'platelets', 220, NOW(), NOW() + INTERVAL '5 days', 'available'
        );
    EXCEPTION
        WHEN check_violation THEN
            v_caught := TRUE;
    END;

    IF NOT v_caught THEN
        RAISE EXCEPTION 'FAIL [trg_sync_storage_count negative]: capacity overflow was NOT rejected!';
    END IF;

    RAISE NOTICE 'PASS [Test 5]: trg_sync_storage_count (positive transfer/dispatch + negative capacity limit)';
END;
$$;

-- -----------------------------------------------------------------------------
-- TEST 6: trg_sync_request_allocated & trg_instead_of_pending_reservations
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_req_id    INTEGER;
    v_unit_id   INTEGER;
    v_unit2_id  INTEGER;
    v_alloc_cnt INTEGER;
    v_req_stat  VARCHAR(25);
    v_bag_stat  VARCHAR(20);
    v_caught_nf BOOLEAN := FALSE;
    v_caught_ov BOOLEAN := FALSE;
BEGIN
    SELECT unit_id INTO v_unit_id FROM blood_units WHERE unit_code = 'TEST-UNIT-01';
    SELECT unit_id INTO v_unit2_id FROM blood_units WHERE unit_code = 'TEST-UNIT-CAP1';

    -- Create request expecting 1 O- red_cells bag
    INSERT INTO blood_requests (
        request_code, hospital_id, blood_group_id, component_type,
        quantity_requested, urgency, status, requested_at, needed_by
    )
    SELECT 'TEST-REQ-01', h.hospital_id, bg.blood_group_id, 'red_cells',
           1, 'urgent', 'pending', NOW(), NOW() + INTERVAL '12 hours'
    FROM hospitals h JOIN blood_groups bg ON bg.code = 'O-'
    WHERE h.hospital_code = 'HSP-001'
    RETURNING request_id INTO v_req_id;

    -- Positive: INSERT into view v_pending_reservations triggers INSTEAD OF
    INSERT INTO v_pending_reservations (request_code, unit_code)
    VALUES ('TEST-REQ-01', 'TEST-UNIT-01');

    SELECT allocated_units, status INTO v_alloc_cnt, v_req_stat
    FROM blood_requests WHERE request_id = v_req_id;
    SELECT status INTO v_bag_stat FROM blood_units WHERE unit_id = v_unit_id;

    IF v_alloc_cnt <> 1 OR v_req_stat <> 'fulfilled' OR v_bag_stat <> 'reserved' THEN
        RAISE EXCEPTION 'FAIL [INSTEAD OF / sync request positive]: alloc=%, rstat=%, bstat=%',
            v_alloc_cnt, v_req_stat, v_bag_stat;
    END IF;

    -- Release the allocation and confirm counter drops back to 0 ('pending')
    UPDATE request_allocations
    SET allocation_status = 'released', released_reason = 'Test release'
    WHERE request_id = v_req_id AND unit_id = v_unit_id;
    UPDATE blood_units SET status = 'available' WHERE unit_id = v_unit_id;

    SELECT allocated_units, status INTO v_alloc_cnt, v_req_stat
    FROM blood_requests WHERE request_id = v_req_id;
    IF v_alloc_cnt <> 0 OR v_req_stat <> 'pending' THEN
        RAISE EXCEPTION 'FAIL [trg_sync_request_allocated release]: alloc=%, rstat=%', v_alloc_cnt, v_req_stat;
    END IF;

    -- Negative 1: unknown request_code rejected by INSTEAD OF trigger
    BEGIN
        INSERT INTO v_pending_reservations (request_code, unit_code)
        VALUES ('NO-SUCH-REQ', 'TEST-UNIT-01');
    EXCEPTION
        WHEN no_data_found THEN
            v_caught_nf := TRUE;
    END;

    -- Negative 2: allocating > quantity_requested rejected by trigger + CHECK
    INSERT INTO v_pending_reservations (request_code, unit_code)
    VALUES ('TEST-REQ-01', 'TEST-UNIT-01');

    BEGIN
        INSERT INTO request_allocations (request_id, unit_id, allocation_status)
        VALUES (v_req_id, v_unit2_id, 'reserved');
    EXCEPTION
        WHEN check_violation THEN
            v_caught_ov := TRUE;
    END;

    IF NOT (v_caught_nf AND v_caught_ov) THEN
        RAISE EXCEPTION 'FAIL [INSTEAD OF / sync request negative]: not_found=%, overflow=%',
            v_caught_nf, v_caught_ov;
    END IF;

    RAISE NOTICE 'PASS [Test 6]: trg_sync_request_allocated & INSTEAD OF trigger (positive + release + negative)';
END;
$$;

-- -----------------------------------------------------------------------------
-- TEST 7: PL/pgSQL functions & sp_allocate_unit_to_request (positive + negative)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_elig      RECORD;
    v_compat_n  INTEGER;
    v_cov_n     INTEGER;
    v_caught_1  BOOLEAN := FALSE;
    v_caught_2  BOOLEAN := FALSE;
    v_caught_3  BOOLEAN := FALSE;
    v_donor_id  INTEGER;
    v_req_id    INTEGER;
    v_unit_id   INTEGER;
    v_alloc_id  INTEGER;
BEGIN
    SELECT donor_id INTO v_donor_id FROM donors WHERE donor_code = 'TEST-DNR-01';
    SELECT * INTO v_elig FROM fn_donor_eligibility_status(v_donor_id);
    IF v_elig.o_is_eligible <> FALSE THEN
        RAISE EXCEPTION 'FAIL [fn_donor_eligibility_status]: expected FALSE after recent donation';
    END IF;

    SELECT COUNT(*) INTO v_compat_n FROM fn_find_compatible_units('AB+', 'red_cells', 5);
    IF v_compat_n < 1 THEN
        RAISE EXCEPTION 'FAIL [fn_find_compatible_units]: expected >= 1 compatible unit for AB+';
    END IF;

    SELECT COUNT(*) INTO v_cov_n FROM fn_stock_coverage_report(2.0);
    IF v_cov_n <> 24 THEN
        RAISE EXCEPTION 'FAIL [fn_stock_coverage_report]: expected 24 group/component rows, got %', v_cov_n;
    END IF;

    -- Negative 1: invalid component type
    BEGIN
        PERFORM * FROM fn_find_compatible_units('O-', 'whole_blood', 5);
    EXCEPTION
        WHEN invalid_parameter_value THEN
            v_caught_1 := TRUE;
    END;

    -- Negative 2: non-positive usage estimate
    BEGIN
        PERFORM * FROM fn_stock_coverage_report(0);
    EXCEPTION
        WHEN invalid_parameter_value THEN
            v_caught_2 := TRUE;
    END;

    -- Negative 3: double allocation rejected by sp_allocate_unit_to_request
    SELECT request_id INTO v_req_id FROM blood_requests WHERE request_code = 'TEST-REQ-01';
    SELECT unit_id INTO v_unit_id FROM blood_units WHERE unit_code = 'TEST-UNIT-01';
    BEGIN
        CALL sp_allocate_unit_to_request(v_req_id, v_unit_id, v_alloc_id);
    EXCEPTION
        WHEN check_violation THEN
            v_caught_3 := TRUE;
    END;

    IF NOT (v_caught_1 AND v_caught_2 AND v_caught_3) THEN
        RAISE EXCEPTION 'FAIL [PL/pgSQL negative]: bad_comp=%, bad_cov=%, double_alloc=%',
            v_caught_1, v_caught_2, v_caught_3;
    END IF;

    RAISE NOTICE 'PASS [Test 7]: PL/pgSQL functions & sp_allocate_unit_to_request (positive + negative)';
END;
$$;

-- -----------------------------------------------------------------------------
-- TEST 8: Least-privilege roles (bloodbank_analyst read-only vs bloodbank_app)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_cnt        BIGINT;
    v_alloc_id   INTEGER;
    v_caught_tbl BOOLEAN := FALSE;
    v_caught_vw  BOOLEAN := FALSE;
    v_caught_sp  BOOLEAN := FALSE;
BEGIN
    SET LOCAL ROLE bloodbank_analyst;

    -- Allowed: analytical views & reporting functions
    SELECT COUNT(*) INTO v_cnt FROM v_available_stock_summary;
    SELECT COUNT(*) INTO v_cnt FROM v_hospital_request_backlog;
    SELECT COUNT(*) INTO v_cnt FROM fn_stock_coverage_report(2.0);

    -- Forbidden: raw donors table
    BEGIN
        SELECT COUNT(*) INTO v_cnt FROM donors;
    EXCEPTION
        WHEN insufficient_privilege THEN
            v_caught_tbl := TRUE;
    END;

    -- Forbidden: operational donor view
    BEGIN
        SELECT COUNT(*) INTO v_cnt FROM v_donor_eligibility;
    EXCEPTION
        WHEN insufficient_privilege THEN
            v_caught_vw := TRUE;
    END;

    -- Forbidden: mutating procedure
    BEGIN
        CALL sp_allocate_unit_to_request(1, 1, v_alloc_id);
    EXCEPTION
        WHEN insufficient_privilege THEN
            v_caught_sp := TRUE;
    END;

    RESET ROLE;

    IF NOT (v_caught_tbl AND v_caught_vw AND v_caught_sp) THEN
        RAISE EXCEPTION 'FAIL [RBAC analyst]: raw_table=%, priv_view=%, proc=%',
            v_caught_tbl, v_caught_vw, v_caught_sp;
    END IF;

    RAISE NOTICE 'PASS [Test 8]: bloodbank_analyst least-privilege enforcement';
END;
$$;

ROLLBACK;

-- -----------------------------------------------------------------------------
-- TEST 9 (TOP-LEVEL): sp_expire_stale_units (explicit cursor + batch COMMIT)
-- Must execute outside an explicit BEGIN...ROLLBACK block because it calls COMMIT.
-- -----------------------------------------------------------------------------
INSERT INTO donors (
    donor_code, full_name, date_of_birth, biological_sex,
    blood_group_id, weight_kg, email, city
)
SELECT 'TEST-EXP-DNR', 'Expiry Cursor Test', DATE '1991-06-10', 'M',
       blood_group_id, 75.00, 'expiry.test@example.org', 'Porto'
FROM blood_groups WHERE code = 'O-';

INSERT INTO donations (
    donor_id, center_id, donation_date, volume_ml,
    hemoglobin_g_dl, screening_status, notes
)
SELECT d.donor_id, c.center_id, NOW(), 450, 14.3, 'passed', 'TEST-EXP-DON'
FROM donors d JOIN collection_centers c ON c.code = 'CTR-HQ-01'
WHERE d.donor_code = 'TEST-EXP-DNR';

INSERT INTO blood_units (
    unit_code, donation_id, blood_group_id, storage_unit_id,
    component_type, volume_ml, collected_at, expires_at, status
)
SELECT 'TEST-EXP-UNIT', dn.donation_id, dr.blood_group_id, su.storage_unit_id,
       'platelets', 220, NOW() - INTERVAL '1 hour', NOW() + INTERVAL '2 seconds', 'quarantine'
FROM donations dn
JOIN donors dr ON dr.donor_id = dn.donor_id
JOIN storage_units su ON su.code = 'PLT-HQ-01'
WHERE dr.donor_code = 'TEST-EXP-DNR';

-- Wait for the synthetic bag to cross its expiry timestamp
SELECT pg_sleep(2.5);

-- Invoke batch procedure with internal COMMIT and explicit WITH HOLD cursor
CALL sp_expire_stale_units(NULL);

DO $$
DECLARE
    v_status VARCHAR(20);
BEGIN
    SELECT status INTO v_status FROM blood_units WHERE unit_code = 'TEST-EXP-UNIT';
    IF v_status <> 'expired' THEN
        RAISE EXCEPTION 'FAIL [Test 9 sp_expire_stale_units]: expected expired, got %', v_status;
    END IF;
    RAISE NOTICE 'PASS [Test 9]: sp_expire_stale_units (explicit cursor + batch COMMIT)';
END;
$$;

-- Clean up top-level synthetic rows from Test 9
DELETE FROM audit_log
WHERE table_name = 'blood_units'
  AND record_pk = (SELECT unit_id::text FROM blood_units WHERE unit_code = 'TEST-EXP-UNIT');
DELETE FROM blood_units WHERE unit_code = 'TEST-EXP-UNIT';
DELETE FROM donations WHERE notes = 'TEST-EXP-DON';
DELETE FROM donors WHERE donor_code = 'TEST-EXP-DNR';
DELETE FROM audit_log
WHERE table_name = 'blood_units'
  AND (
        new_data ->> 'unit_code' = 'TEST-EXP-UNIT'
     OR old_data ->> 'unit_code' = 'TEST-EXP-UNIT'
  );
