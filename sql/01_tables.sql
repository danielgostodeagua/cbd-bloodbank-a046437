-- =============================================================================
-- 01_tables.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Create all 11 normalized tables (3NF + justified denormalizations),
--          constraints, partial unique index, and least-privilege table grants.
-- Requirements: A2, A3, A4
-- Target: PostgreSQL 16+
-- =============================================================================

SET search_path TO bloodbank, public;

-- -----------------------------------------------------------------------------
-- 1. blood_groups
-- Lookup table for the 8 standard ABO/Rh blood groups.
-- -----------------------------------------------------------------------------
CREATE TABLE blood_groups (
    blood_group_id SMALLSERIAL PRIMARY KEY,
    code           VARCHAR(3)  NOT NULL,
    abo_group      VARCHAR(2)  NOT NULL,
    rh_factor      CHAR(1)     NOT NULL,

    CONSTRAINT uq_blood_groups_code
        UNIQUE (code),
    CONSTRAINT uq_blood_groups_abo_rh
        UNIQUE (abo_group, rh_factor),
    CONSTRAINT chk_blood_groups_code
        CHECK (code IN ('A+', 'A-', 'B+', 'B-', 'AB+', 'AB-', 'O+', 'O-')),
    CONSTRAINT chk_blood_groups_abo
        CHECK (abo_group IN ('A', 'B', 'AB', 'O')),
    CONSTRAINT chk_blood_groups_rh
        CHECK (rh_factor IN ('+', '-'))
);

COMMENT ON TABLE blood_groups IS
    'Lookup table for the 8 standard ABO/Rh blood groups.';

-- -----------------------------------------------------------------------------
-- 2. blood_compatibility
-- Associative table modeling ABO/Rh donor-to-recipient compatibility for
-- red blood cells (27 valid pairs; O- universal donor, AB+ universal recipient).
-- -----------------------------------------------------------------------------
CREATE TABLE blood_compatibility (
    donor_group_id     SMALLINT NOT NULL,
    recipient_group_id SMALLINT NOT NULL,

    CONSTRAINT pk_blood_compatibility
        PRIMARY KEY (donor_group_id, recipient_group_id),
    CONSTRAINT fk_blood_compatibility_donor
        FOREIGN KEY (donor_group_id)
        REFERENCES blood_groups (blood_group_id)
        ON DELETE RESTRICT,
    CONSTRAINT fk_blood_compatibility_recipient
        FOREIGN KEY (recipient_group_id)
        REFERENCES blood_groups (blood_group_id)
        ON DELETE RESTRICT
);

COMMENT ON TABLE blood_compatibility IS
    'ABO/Rh compatibility matrix for red blood cells (27 valid pairs).';

-- -----------------------------------------------------------------------------
-- 3. collection_centers
-- Self-referencing hierarchy: headquarters -> regional -> fixed / mobile.
-- SET NULL preserves child sites if a parent regional hub is reorganized.
-- -----------------------------------------------------------------------------
CREATE TABLE collection_centers (
    center_id        SERIAL       PRIMARY KEY,
    parent_center_id INTEGER      NULL,
    code             VARCHAR(20)  NOT NULL,
    name             VARCHAR(120) NOT NULL,
    center_type      VARCHAR(20)  NOT NULL,
    city             VARCHAR(80)  NOT NULL,
    region           VARCHAR(80)  NOT NULL,
    address          VARCHAR(200) NOT NULL,
    phone            VARCHAR(30)  NULL,
    is_active        BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_collection_centers_code
        UNIQUE (code),
    CONSTRAINT fk_collection_centers_parent
        FOREIGN KEY (parent_center_id)
        REFERENCES collection_centers (center_id)
        ON DELETE SET NULL,
    CONSTRAINT chk_collection_centers_type
        CHECK (center_type IN ('headquarters', 'regional', 'fixed', 'mobile')),
    CONSTRAINT chk_collection_centers_no_self_parent
        CHECK (parent_center_id IS DISTINCT FROM center_id)
);

COMMENT ON TABLE collection_centers IS
    'Hierarchical network of blood collection centers and mobile drives.';

-- -----------------------------------------------------------------------------
-- 4. storage_units
-- Temperature-controlled storage equipment inside collection centers.
-- current_unit_count is a deliberate denormalization maintained by trigger
-- (counts physical bags with status IN ('quarantine','available','reserved')).
-- -----------------------------------------------------------------------------
CREATE TABLE storage_units (
    storage_unit_id    SERIAL       PRIMARY KEY,
    center_id          INTEGER      NOT NULL,
    code               VARCHAR(30)  NOT NULL,
    unit_type          VARCHAR(25)  NOT NULL,
    target_min_temp_c  NUMERIC(4,1) NOT NULL,
    target_max_temp_c  NUMERIC(4,1) NOT NULL,
    capacity_units     INTEGER      NOT NULL,
    current_unit_count INTEGER      NOT NULL DEFAULT 0,
    is_operational     BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at         TIMESTAMPTZ  NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_storage_units_code
        UNIQUE (code),
    CONSTRAINT fk_storage_units_center
        FOREIGN KEY (center_id)
        REFERENCES collection_centers (center_id)
        ON DELETE RESTRICT,
    CONSTRAINT chk_storage_units_type
        CHECK (unit_type IN ('refrigerator', 'freezer', 'platelet_agitator')),
    CONSTRAINT chk_storage_units_temp_range
        CHECK (target_max_temp_c > target_min_temp_c),
    CONSTRAINT chk_storage_units_capacity_positive
        CHECK (capacity_units > 0),
    CONSTRAINT chk_storage_units_count_bounds
        CHECK (current_unit_count >= 0 AND current_unit_count <= capacity_units)
);

COMMENT ON TABLE storage_units IS
    'Cold-chain storage equipment inside centers (refrigerators, freezers, agitators).';
COMMENT ON COLUMN storage_units.current_unit_count IS
    'Derived counter of bags physically stored (quarantine/available/reserved); maintained by trigger.';

-- -----------------------------------------------------------------------------
-- 5. donors
-- Registered fictional blood donors (100% synthetic data).
-- Minimum age (>= 18) is enforced by a BEFORE trigger (CURRENT_DATE is not
-- immutable and therefore unsuitable for a CHECK constraint).
-- -----------------------------------------------------------------------------
CREATE TABLE donors (
    donor_id       SERIAL       PRIMARY KEY,
    donor_code     VARCHAR(20)  NOT NULL,
    full_name      VARCHAR(120) NOT NULL,
    date_of_birth  DATE         NOT NULL,
    biological_sex CHAR(1)      NOT NULL,
    blood_group_id SMALLINT     NOT NULL,
    weight_kg      NUMERIC(5,2) NOT NULL,
    email          VARCHAR(120) NOT NULL,
    phone          VARCHAR(30)  NULL,
    city           VARCHAR(80)  NOT NULL,
    is_eligible    BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at     TIMESTAMPTZ  NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_donors_code
        UNIQUE (donor_code),
    CONSTRAINT uq_donors_email
        UNIQUE (email),
    CONSTRAINT fk_donors_blood_group
        FOREIGN KEY (blood_group_id)
        REFERENCES blood_groups (blood_group_id)
        ON DELETE RESTRICT,
    CONSTRAINT chk_donors_sex
        CHECK (biological_sex IN ('M', 'F')),
    CONSTRAINT chk_donors_weight
        CHECK (weight_kg >= 50.00 AND weight_kg <= 250.00)
);

COMMENT ON TABLE donors IS
    'Registered fictional donors. Never stores real personal or patient data.';

-- -----------------------------------------------------------------------------
-- 6. donations
-- Individual donation events. Minimum interval between donations (90d M / 120d F)
-- is cross-row validation and therefore enforced via BEFORE INSERT trigger.
-- -----------------------------------------------------------------------------
CREATE TABLE donations (
    donation_id      SERIAL       PRIMARY KEY,
    donor_id         INTEGER      NOT NULL,
    center_id        INTEGER      NOT NULL,
    donation_date    TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    volume_ml        INTEGER      NOT NULL,
    hemoglobin_g_dl  NUMERIC(4,1) NOT NULL,
    screening_status VARCHAR(20)  NOT NULL,
    notes            TEXT         NULL,
    created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_donations_donor
        FOREIGN KEY (donor_id)
        REFERENCES donors (donor_id)
        ON DELETE RESTRICT,
    CONSTRAINT fk_donations_center
        FOREIGN KEY (center_id)
        REFERENCES collection_centers (center_id)
        ON DELETE RESTRICT,
    CONSTRAINT chk_donations_volume
        CHECK (volume_ml BETWEEN 350 AND 500),
    CONSTRAINT chk_donations_hemoglobin
        CHECK (hemoglobin_g_dl BETWEEN 12.5 AND 20.0),
    CONSTRAINT chk_donations_screening_status
        CHECK (screening_status IN ('passed', 'deferred', 'rejected'))
);

COMMENT ON TABLE donations IS
    'Individual blood donation events and pre-donation screening outcomes.';

-- -----------------------------------------------------------------------------
-- 7. blood_units (high-volume table: >= 10,000 rows in seed data)
-- blood_group_id is a lab-confirmed typing snapshot on the physical bag label,
-- deliberately stored here for clinical traceability and indexed FEFO lookups.
-- -----------------------------------------------------------------------------
CREATE TABLE blood_units (
    unit_id         SERIAL      PRIMARY KEY,
    unit_code       VARCHAR(30) NOT NULL,
    donation_id     INTEGER     NOT NULL,
    blood_group_id  SMALLINT    NOT NULL,
    storage_unit_id INTEGER     NOT NULL,
    component_type  VARCHAR(20) NOT NULL,
    volume_ml       INTEGER     NOT NULL,
    collected_at    TIMESTAMPTZ NOT NULL,
    expires_at      TIMESTAMPTZ NOT NULL,
    status          VARCHAR(20) NOT NULL DEFAULT 'quarantine',
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_blood_units_code
        UNIQUE (unit_code),
    CONSTRAINT uq_blood_units_donation_component
        UNIQUE (donation_id, component_type),
    CONSTRAINT fk_blood_units_donation
        FOREIGN KEY (donation_id)
        REFERENCES donations (donation_id)
        ON DELETE RESTRICT,
    CONSTRAINT fk_blood_units_blood_group
        FOREIGN KEY (blood_group_id)
        REFERENCES blood_groups (blood_group_id)
        ON DELETE RESTRICT,
    CONSTRAINT fk_blood_units_storage_unit
        FOREIGN KEY (storage_unit_id)
        REFERENCES storage_units (storage_unit_id)
        ON DELETE RESTRICT,
    CONSTRAINT chk_blood_units_component
        CHECK (component_type IN ('red_cells', 'plasma', 'platelets')),
    CONSTRAINT chk_blood_units_volume
        CHECK (volume_ml > 0 AND volume_ml <= 600),
    CONSTRAINT chk_blood_units_expiry
        CHECK (expires_at > collected_at),
    CONSTRAINT chk_blood_units_status
        CHECK (status IN (
            'quarantine', 'available', 'reserved',
            'dispatched', 'transfused', 'expired', 'discarded'
        ))
);

COMMENT ON TABLE blood_units IS
    'Traceable physical blood component bags produced from passed donations.';
COMMENT ON COLUMN blood_units.blood_group_id IS
    'Lab-confirmed typing snapshot for bag label traceability and fast FEFO queries.';

-- -----------------------------------------------------------------------------
-- 8. hospitals
-- Partner hospitals receiving blood components (priority_tier: 1 = highest).
-- -----------------------------------------------------------------------------
CREATE TABLE hospitals (
    hospital_id       SERIAL       PRIMARY KEY,
    hospital_code     VARCHAR(20)  NOT NULL,
    name              VARCHAR(150) NOT NULL,
    city              VARCHAR(80)  NOT NULL,
    region            VARCHAR(80)  NOT NULL,
    hospital_type     VARCHAR(20)  NOT NULL,
    priority_tier     SMALLINT     NOT NULL,
    emergency_contact VARCHAR(60)  NOT NULL,
    is_active         BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at        TIMESTAMPTZ  NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_hospitals_code
        UNIQUE (hospital_code),
    CONSTRAINT chk_hospitals_type
        CHECK (hospital_type IN ('public', 'private', 'military')),
    CONSTRAINT chk_hospitals_priority_tier
        CHECK (priority_tier BETWEEN 1 AND 3)
);

COMMENT ON TABLE hospitals IS
    'Fictional partner hospitals requesting blood supply.';

-- -----------------------------------------------------------------------------
-- 9. blood_requests
-- Hospital requests for compatible blood units.
-- allocated_units is a deliberate denormalization maintained by trigger.
-- -----------------------------------------------------------------------------
CREATE TABLE blood_requests (
    request_id         SERIAL      PRIMARY KEY,
    request_code       VARCHAR(30) NOT NULL,
    hospital_id        INTEGER     NOT NULL,
    blood_group_id     SMALLINT    NOT NULL,
    component_type     VARCHAR(20) NOT NULL,
    quantity_requested INTEGER     NOT NULL,
    allocated_units    INTEGER     NOT NULL DEFAULT 0,
    urgency            VARCHAR(20) NOT NULL,
    status             VARCHAR(25) NOT NULL DEFAULT 'pending',
    requested_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    needed_by          TIMESTAMPTZ NOT NULL,
    notes              TEXT        NULL,

    CONSTRAINT uq_blood_requests_code
        UNIQUE (request_code),
    CONSTRAINT fk_blood_requests_hospital
        FOREIGN KEY (hospital_id)
        REFERENCES hospitals (hospital_id)
        ON DELETE RESTRICT,
    CONSTRAINT fk_blood_requests_blood_group
        FOREIGN KEY (blood_group_id)
        REFERENCES blood_groups (blood_group_id)
        ON DELETE RESTRICT,
    CONSTRAINT chk_blood_requests_component
        CHECK (component_type IN ('red_cells', 'plasma', 'platelets')),
    CONSTRAINT chk_blood_requests_quantity
        CHECK (quantity_requested > 0 AND quantity_requested <= 50),
    CONSTRAINT chk_blood_requests_allocated_bounds
        CHECK (allocated_units >= 0 AND allocated_units <= quantity_requested),
    CONSTRAINT chk_blood_requests_urgency
        CHECK (urgency IN ('routine', 'urgent', 'critical')),
    CONSTRAINT chk_blood_requests_status
        CHECK (status IN ('pending', 'partially_fulfilled', 'fulfilled', 'cancelled')),
    CONSTRAINT chk_blood_requests_deadline
        CHECK (needed_by >= requested_at)
);

COMMENT ON TABLE blood_requests IS
    'Prioritized hospital blood supply requests.';
COMMENT ON COLUMN blood_requests.allocated_units IS
    'Derived count of active allocations (reserved/dispatched/transfused); maintained by trigger.';

-- -----------------------------------------------------------------------------
-- 10. request_allocations
-- Associates physical blood bags with hospital requests while keeping full
-- history if a reservation is released.
-- -----------------------------------------------------------------------------
CREATE TABLE request_allocations (
    allocation_id     SERIAL      PRIMARY KEY,
    request_id        INTEGER     NOT NULL,
    unit_id           INTEGER     NOT NULL,
    allocation_status VARCHAR(20) NOT NULL DEFAULT 'reserved',
    allocated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    dispatched_at     TIMESTAMPTZ NULL,
    transfused_at     TIMESTAMPTZ NULL,
    released_reason   TEXT        NULL,
    allocated_by      VARCHAR(63) NOT NULL DEFAULT CURRENT_USER,

    CONSTRAINT fk_request_allocations_request
        FOREIGN KEY (request_id)
        REFERENCES blood_requests (request_id)
        ON DELETE RESTRICT,
    CONSTRAINT fk_request_allocations_unit
        FOREIGN KEY (unit_id)
        REFERENCES blood_units (unit_id)
        ON DELETE RESTRICT,
    CONSTRAINT chk_request_allocations_status
        CHECK (allocation_status IN ('reserved', 'dispatched', 'transfused', 'released')),
    CONSTRAINT chk_request_allocations_dispatch_time
        CHECK (dispatched_at IS NULL OR dispatched_at >= allocated_at),
    CONSTRAINT chk_request_allocations_transfusion_time
        CHECK (
            transfused_at IS NULL
            OR (dispatched_at IS NOT NULL AND transfused_at >= dispatched_at)
        )
);

-- Guarantees a physical bag can belong to at most one active allocation at a time,
-- while still allowing historical 'released' rows to remain traceable.
CREATE UNIQUE INDEX uq_active_unit_allocation
    ON request_allocations (unit_id)
    WHERE allocation_status IN ('reserved', 'dispatched', 'transfused');

COMMENT ON TABLE request_allocations IS
    'Assignment and dispatch/transfusion lifecycle linking blood_units to blood_requests.';

-- -----------------------------------------------------------------------------
-- 11. audit_log
-- Detached immutable audit table populated by AFTER triggers (TG_OP + JSONB).
-- -----------------------------------------------------------------------------
CREATE TABLE audit_log (
    audit_id   BIGSERIAL   PRIMARY KEY,
    table_name VARCHAR(63) NOT NULL,
    record_pk  TEXT        NOT NULL,
    operation  VARCHAR(10) NOT NULL,
    old_data   JSONB       NULL,
    new_data   JSONB       NULL,
    changed_by VARCHAR(63) NOT NULL DEFAULT CURRENT_USER,
    changed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_audit_log_operation
        CHECK (operation IN ('INSERT', 'UPDATE', 'DELETE'))
);

COMMENT ON TABLE audit_log IS
    'Immutable audit trail storing INSERT/UPDATE/DELETE snapshots as JSONB.';

-- -----------------------------------------------------------------------------
-- Least-privilege grants for bloodbank_app
-- (bloodbank_analyst intentionally receives NO direct table privileges here;
--  it will only be granted SELECT on analytical views in 04_views_indexes.sql.)
-- -----------------------------------------------------------------------------
GRANT SELECT ON blood_groups, blood_compatibility TO bloodbank_app;

GRANT SELECT, INSERT, UPDATE ON
    collection_centers,
    storage_units,
    donors,
    donations,
    blood_units,
    hospitals,
    blood_requests,
    request_allocations
TO bloodbank_app;

-- audit_log is written only via SECURITY DEFINER audit triggers; no direct writes
GRANT SELECT ON audit_log TO bloodbank_app;

GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA bloodbank TO bloodbank_app;
