# Data Model: Blood Bank & Hospital Distribution Platform

> **Scope note:** All donors, centers, hospitals, blood units, and clinical records in this project are **100% synthetic/fictional**. No real personal or patient data is used.

## 1. Domain Overview

This platform manages the end-to-end lifecycle of donated blood in a regional blood bank network:

1. **Collection network:** hierarchical centers (national headquarters → regional hubs → fixed clinics and mobile drives), each equipped with temperature-controlled storage units (refrigerators, freezers, and platelet agitators).
2. **Donation & screening:** eligible fictional donors give blood at a center; each donation records volume, hemoglobin level, and screening outcome.
3. **Blood unit inventory:** valid donations are processed into traceable physical components (`red_cells`, `plasma`, `platelets`), each with a unique barcode (`unit_code`), expiry date, lab-confirmed blood group, and lifecycle status.
4. **Hospital demand & allocation:** hospitals submit prioritized requests; compatible units are reserved, dispatched, and transfused using FEFO (*First Expired, First Out*) ordering while preventing double allocation.
5. **Traceability & auditing:** every critical change is logged in `audit_log` with operation type, old/new JSON snapshots, user, and timestamp.

## 2. Core Business Rules

- **BR-01 (Donor age):** Donors must be at least 18 years old to register or donate (enforced via `BEFORE` trigger because `CURRENT_DATE` cannot be used safely inside a `CHECK` constraint).
- **BR-02 (Donor weight):** Minimum donor weight is 50.00 kg (`CHECK`).
- **BR-03 (Minimum donation interval):** At least **90 days** between donations for male donors (`M`) and **120 days** for female donors (`F`), enforced by a `BEFORE INSERT` trigger on `donations` (cross-row rule).
- **BR-04 (Donation screening):** Collected volume must be between 350 and 500 mL, and hemoglobin between 12.5 and 20.0 g/dL (`CHECK`). Only donations with `screening_status = 'passed'` can produce `blood_units` (trigger).
- **BR-05 (Component shelf life & expiry):** `expires_at > collected_at` (`CHECK`). Standard shelf life: `red_cells` = 42 days, `platelets` = 5 days, `plasma` = 365 days. Expired units cannot be reserved or dispatched.
- **BR-06 (ABO/Rh compatibility):** Red-cell allocations must respect the 27-pair ABO/Rh compatibility matrix in `blood_compatibility` (`O-` universal donor, `AB+` universal recipient). Note: plasma and platelets follow distinct clinical rules; `blood_compatibility` explicitly models standard red-cell ABO/Rh compatibility.
- **BR-07 (Storage capacity):** Each storage unit tracks `current_unit_count` for units physically stored (`status IN ('quarantine', 'available', 'reserved')`). The count cannot exceed `capacity_units` or drop below zero (`CHECK` + trigger).
- **BR-08 (No double allocation):** A single physical blood unit can belong to at most one active allocation (`'reserved'`, `'dispatched'`, `'transfused'`) at any time (partial `UNIQUE` index). Concurrent reservation attempts are serialized safely with row-level locking (`SELECT ... FOR UPDATE`).
- **BR-09 (Request fulfillment tracking):** `allocated_units` on `blood_requests` must stay between `0` and `quantity_requested` (`CHECK` + trigger), and `needed_by >= requested_at`.
- **BR-10 (Auditability & retention):** Clinical and traceability records cannot be hard-deleted while referenced (`ON DELETE RESTRICT`). Critical mutations are captured in `audit_log`.

## 3. Relational Schema (PostgreSQL, Schema `bloodbank`)

All 11 tables live in the dedicated schema `bloodbank` (outside `public`).

### 3.1 `blood_groups`
Lookup table for the 8 standard ABO/Rh blood groups.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `blood_group_id` | `SMALLSERIAL` | `PRIMARY KEY` | Surrogate key |
| `code` | `VARCHAR(3)` | `NOT NULL`, `UNIQUE`, `CHECK (code IN ('A+','A-','B+','B-','AB+','AB-','O+','O-'))` | Canonical label |
| `abo_group` | `VARCHAR(2)` | `NOT NULL`, `CHECK (abo_group IN ('A','B','AB','O'))` | ABO component |
| `rh_factor` | `CHAR(1)` | `NOT NULL`, `CHECK (rh_factor IN ('+','-'))` | Rh factor |

Table constraint: `UNIQUE (abo_group, rh_factor)`.

### 3.2 `blood_compatibility`
Associative entity encoding valid ABO/Rh donor-to-recipient pairs for red blood cells (27 rows).

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `donor_group_id` | `SMALLINT` | `NOT NULL`, `FK -> blood_groups(blood_group_id) ON DELETE RESTRICT` | Composite PK part 1 |
| `recipient_group_id` | `SMALLINT` | `NOT NULL`, `FK -> blood_groups(blood_group_id) ON DELETE RESTRICT` | Composite PK part 2 |

Primary key: `(donor_group_id, recipient_group_id)`.

### 3.3 `collection_centers`
Hierarchical network of headquarters, regional hubs, fixed centers, and mobile drives. Enables a natural **recursive CTE** over the organizational tree.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `center_id` | `SERIAL` | `PRIMARY KEY` | Surrogate key |
| `parent_center_id` | `INTEGER` | `NULL`, `FK -> collection_centers(center_id) ON DELETE SET NULL` | Self-referencing hierarchy |
| `code` | `VARCHAR(20)` | `NOT NULL`, `UNIQUE` | e.g., `CTR-HQ-01` |
| `name` | `VARCHAR(120)` | `NOT NULL` | Center name |
| `center_type` | `VARCHAR(20)` | `NOT NULL`, `CHECK (center_type IN ('headquarters','regional','fixed','mobile'))` | Network tier |
| `city` | `VARCHAR(80)` | `NOT NULL` | City |
| `region` | `VARCHAR(80)` | `NOT NULL` | Region |
| `address` | `VARCHAR(200)` | `NOT NULL` | Street address |
| `phone` | `VARCHAR(30)` | `NULL` | Contact phone |
| `is_active` | `BOOLEAN` | `NOT NULL`, `DEFAULT TRUE` | Operational flag |
| `created_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Creation timestamp |

Table constraint: `CHECK (parent_center_id IS DISTINCT FROM center_id)`.

### 3.4 `storage_units`
Physical temperature-controlled equipment inside collection centers.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `storage_unit_id` | `SERIAL` | `PRIMARY KEY` | Surrogate key |
| `center_id` | `INTEGER` | `NOT NULL`, `FK -> collection_centers(center_id) ON DELETE RESTRICT` | Owning center |
| `code` | `VARCHAR(30)` | `NOT NULL`, `UNIQUE` | e.g., `FRG-POR-01` |
| `unit_type` | `VARCHAR(25)` | `NOT NULL`, `CHECK (unit_type IN ('refrigerator','freezer','platelet_agitator'))` | Equipment type |
| `target_min_temp_c` | `NUMERIC(4,1)` | `NOT NULL` | Safe minimum temp (°C) |
| `target_max_temp_c` | `NUMERIC(4,1)` | `NOT NULL` | Safe maximum temp (°C) |
| `capacity_units` | `INTEGER` | `NOT NULL`, `CHECK (capacity_units > 0)` | Maximum stored bags |
| `current_unit_count` | `INTEGER` | `NOT NULL`, `DEFAULT 0`, `CHECK (current_unit_count >= 0)` | **Derived counter** (trigger) |
| `is_operational` | `BOOLEAN` | `NOT NULL`, `DEFAULT TRUE` | Maintenance flag |
| `created_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Creation timestamp |

Table constraints: `CHECK (target_max_temp_c > target_min_temp_c)`, `CHECK (current_unit_count <= capacity_units)`.

### 3.5 `donors`
Registered fictional blood donors.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `donor_id` | `SERIAL` | `PRIMARY KEY` | Surrogate key |
| `donor_code` | `VARCHAR(20)` | `NOT NULL`, `UNIQUE` | e.g., `DNR-00001` |
| `full_name` | `VARCHAR(120)` | `NOT NULL` | Fictional name |
| `date_of_birth` | `DATE` | `NOT NULL` | Checked for age ≥ 18 by trigger |
| `biological_sex` | `CHAR(1)` | `NOT NULL`, `CHECK (biological_sex IN ('M','F'))` | Determines donation interval |
| `blood_group_id` | `SMALLINT` | `NOT NULL`, `FK -> blood_groups(blood_group_id) ON DELETE RESTRICT` | Donor ABO/Rh group |
| `weight_kg` | `NUMERIC(5,2)` | `NOT NULL`, `CHECK (weight_kg >= 50.00 AND weight_kg <= 250.00)` | Eligibility weight |
| `email` | `VARCHAR(120)` | `NOT NULL`, `UNIQUE` | Fictional contact |
| `phone` | `VARCHAR(30)` | `NULL` | Fictional phone |
| `city` | `VARCHAR(80)` | `NOT NULL` | City |
| `is_eligible` | `BOOLEAN` | `NOT NULL`, `DEFAULT TRUE` | Administrative eligibility |
| `created_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Registration timestamp |

### 3.6 `donations`
Individual donation events performed by donors at collection centers.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `donation_id` | `SERIAL` | `PRIMARY KEY` | Surrogate key |
| `donor_id` | `INTEGER` | `NOT NULL`, `FK -> donors(donor_id) ON DELETE RESTRICT` | Donor reference |
| `center_id` | `INTEGER` | `NOT NULL`, `FK -> collection_centers(center_id) ON DELETE RESTRICT` | Collection site |
| `donation_date` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Timestamp of donation |
| `volume_ml` | `INTEGER` | `NOT NULL`, `CHECK (volume_ml BETWEEN 350 AND 500)` | Collected volume |
| `hemoglobin_g_dl` | `NUMERIC(4,1)` | `NOT NULL`, `CHECK (hemoglobin_g_dl BETWEEN 12.5 AND 20.0)` | Pre-donation hemoglobin |
| `screening_status` | `VARCHAR(20)` | `NOT NULL`, `CHECK (screening_status IN ('passed','deferred','rejected'))` | Screening result |
| `notes` | `TEXT` | `NULL` | Optional clinical note |
| `created_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Record creation |

### 3.7 `blood_units` *(high-volume table: ≥ 10 000 rows)*
Individual physical blood component bags produced from passed donations.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `unit_id` | `SERIAL` | `PRIMARY KEY` | Surrogate key |
| `unit_code` | `VARCHAR(30)` | `NOT NULL`, `UNIQUE` | Physical barcode |
| `donation_id` | `INTEGER` | `NOT NULL`, `FK -> donations(donation_id) ON DELETE RESTRICT` | Source donation |
| `blood_group_id` | `SMALLINT` | `NOT NULL`, `FK -> blood_groups(blood_group_id) ON DELETE RESTRICT` | **Lab-confirmed snapshot** |
| `storage_unit_id` | `INTEGER` | `NOT NULL`, `FK -> storage_units(storage_unit_id) ON DELETE RESTRICT` | Current equipment |
| `component_type` | `VARCHAR(20)` | `NOT NULL`, `CHECK (component_type IN ('red_cells','plasma','platelets'))` | Component produced |
| `volume_ml` | `INTEGER` | `NOT NULL`, `CHECK (volume_ml > 0 AND volume_ml <= 600)` | Bag volume |
| `collected_at` | `TIMESTAMPTZ` | `NOT NULL` | Collection timestamp |
| `expires_at` | `TIMESTAMPTZ` | `NOT NULL` | Expiration timestamp |
| `status` | `VARCHAR(20)` | `NOT NULL`, `DEFAULT 'quarantine'`, `CHECK (status IN ('quarantine','available','reserved','dispatched','transfused','expired','discarded'))` | Lifecycle status |
| `updated_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Last status update |

Table constraints: `CHECK (expires_at > collected_at)`, `UNIQUE (donation_id, component_type)`.

### 3.8 `hospitals`
Hospitals and clinics receiving blood products.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `hospital_id` | `SERIAL` | `PRIMARY KEY` | Surrogate key |
| `hospital_code` | `VARCHAR(20)` | `NOT NULL`, `UNIQUE` | e.g., `HSP-001` |
| `name` | `VARCHAR(150)` | `NOT NULL` | Fictional hospital name |
| `city` | `VARCHAR(80)` | `NOT NULL` | City |
| `region` | `VARCHAR(80)` | `NOT NULL` | Region |
| `hospital_type` | `VARCHAR(20)` | `NOT NULL`, `CHECK (hospital_type IN ('public','private','military'))` | Category |
| `priority_tier` | `SMALLINT` | `NOT NULL`, `CHECK (priority_tier BETWEEN 1 AND 3)` | `1` = highest priority |
| `emergency_contact` | `VARCHAR(60)` | `NOT NULL` | Fictional desk contact |
| `is_active` | `BOOLEAN` | `NOT NULL`, `DEFAULT TRUE` | Active partner flag |
| `created_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Creation timestamp |

### 3.9 `blood_requests`
Hospital blood supply requests.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `request_id` | `SERIAL` | `PRIMARY KEY` | Surrogate key |
| `request_code` | `VARCHAR(30)` | `NOT NULL`, `UNIQUE` | e.g., `REQ-2026-0001` |
| `hospital_id` | `INTEGER` | `NOT NULL`, `FK -> hospitals(hospital_id) ON DELETE RESTRICT` | Requesting hospital |
| `blood_group_id` | `SMALLINT` | `NOT NULL`, `FK -> blood_groups(blood_group_id) ON DELETE RESTRICT` | Recipient group |
| `component_type` | `VARCHAR(20)` | `NOT NULL`, `CHECK (component_type IN ('red_cells','plasma','platelets'))` | Needed component |
| `quantity_requested` | `INTEGER` | `NOT NULL`, `CHECK (quantity_requested > 0 AND quantity_requested <= 50)` | Requested bags |
| `allocated_units` | `INTEGER` | `NOT NULL`, `DEFAULT 0`, `CHECK (allocated_units >= 0)` | **Derived counter** (trigger) |
| `urgency` | `VARCHAR(20)` | `NOT NULL`, `CHECK (urgency IN ('routine','urgent','critical'))` | Clinical urgency |
| `status` | `VARCHAR(25)` | `NOT NULL`, `DEFAULT 'pending'`, `CHECK (status IN ('pending','partially_fulfilled','fulfilled','cancelled'))` | Fulfillment state |
| `requested_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Request timestamp |
| `needed_by` | `TIMESTAMPTZ` | `NOT NULL` | Target deadline |
| `notes` | `TEXT` | `NULL` | Optional details |

Table constraints: `CHECK (allocated_units <= quantity_requested)`, `CHECK (needed_by >= requested_at)`.

### 3.10 `request_allocations`
Links physical blood units to hospital requests, tracking reservation, dispatch, transfusion, or release history.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `allocation_id` | `SERIAL` | `PRIMARY KEY` | Surrogate key |
| `request_id` | `INTEGER` | `NOT NULL`, `FK -> blood_requests(request_id) ON DELETE RESTRICT` | Target request |
| `unit_id` | `INTEGER` | `NOT NULL`, `FK -> blood_units(unit_id) ON DELETE RESTRICT` | Allocated bag |
| `allocation_status` | `VARCHAR(20)` | `NOT NULL`, `DEFAULT 'reserved'`, `CHECK (allocation_status IN ('reserved','dispatched','transfused','released'))` | Allocation state |
| `allocated_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Reservation time |
| `dispatched_at` | `TIMESTAMPTZ` | `NULL` | Dispatch time |
| `transfused_at` | `TIMESTAMPTZ` | `NULL` | Transfusion time |
| `released_reason` | `TEXT` | `NULL` | Reason if released |
| `allocated_by` | `VARCHAR(63)` | `NOT NULL`, `DEFAULT CURRENT_USER` | DB role/user |

Table constraints:
- `CHECK (dispatched_at IS NULL OR dispatched_at >= allocated_at)`
- `CHECK (transfused_at IS NULL OR (dispatched_at IS NOT NULL AND transfused_at >= dispatched_at))`
- Partial unique index: `CREATE UNIQUE INDEX uq_active_unit_allocation ON bloodbank.request_allocations (unit_id) WHERE allocation_status IN ('reserved','dispatched','transfused');`

### 3.11 `audit_log`
Immutable change log populated by `AFTER INSERT OR UPDATE OR DELETE` audit triggers.

| Column | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `audit_id` | `BIGSERIAL` | `PRIMARY KEY` | Monotonic log ID |
| `table_name` | `VARCHAR(63)` | `NOT NULL` | Audited table |
| `record_pk` | `TEXT` | `NOT NULL` | Primary key value |
| `operation` | `VARCHAR(10)` | `NOT NULL`, `CHECK (operation IN ('INSERT','UPDATE','DELETE'))` | `TG_OP` |
| `old_data` | `JSONB` | `NULL` | Row before change |
| `new_data` | `JSONB` | `NULL` | Row after change |
| `changed_by` | `VARCHAR(63)` | `NOT NULL`, `DEFAULT CURRENT_USER` | Executing DB role |
| `changed_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT NOW()` | Event timestamp |

## 4. Normalization (3NF) & Deliberate Denormalizations

All tables satisfy **First, Second, and Third Normal Form (3FN)**: atomic columns, no partial key dependencies (composite PK in `blood_compatibility` has no non-key attributes), and no unintended transitive dependencies.

Three deliberate denormalizations are introduced and explicitly justified:

1. **`storage_units.current_unit_count`:** derived count of bags currently stored in each unit (`status IN ('quarantine','available','reserved')`). Maintained by a trigger on `blood_units`. Justification: enables O(1) capacity validation and instant dashboard reads without scanning 10 000+ rows on every insert or transfer.
2. **`blood_requests.allocated_units`:** derived count of active allocations (`'reserved'`, `'dispatched'`, `'transfused'`) for each request. Maintained by a trigger on `request_allocations`. Justification: allows a declarative `CHECK (allocated_units <= quantity_requested)` guard and fast pending-request queries.
3. **`blood_units.blood_group_id`:** technically derivable via `donation_id -> donor_id -> blood_group_id`. Maintained as a **lab-confirmed typing snapshot** validated against the donor's group on insert. Justification: clinical traceability requires recording the typed group directly on the physical bag label (independent of future edits to a donor profile) and accelerates indexed FEFO compatibility lookups.

## 5. `ON DELETE` Policy Justification

- **`RESTRICT` on clinical and traceability foreign keys** (`blood_groups`, `collection_centers`, `storage_units`, `donors`, `donations`, `blood_units`, `hospitals`, `blood_requests`): blood banks are regulated environments where deleting a referenced donor, donation, bag, or hospital would destroy mandatory medical traceability. Records are deactivated (`is_active = FALSE` / `is_eligible = FALSE`) or transitioned (`'discarded'`, `'cancelled'`) instead.
- **`SET NULL` on `collection_centers.parent_center_id`**: reorganizing or removing a parent regional hub should detach child sites cleanly instead of cascading deletion across the center tree.

## 6. Database Roles (Least Privilege, `sql/00_roles_schema.sql`)

- **`bloodbank_app`**: operational application role with `USAGE` on `bloodbank`, DML (`SELECT`/`INSERT`/`UPDATE`) on operational tables, `EXECUTE` on business functions/procedures, and **no** DDL or destructive `DELETE` on `audit_log`.
- **`bloodbank_analyst`**: read-only reporting role with `USAGE` on `bloodbank` and `SELECT` strictly on analytical views (no direct write privileges and no access to raw donor personal fields).

## 7. Polyglot Boundary (PostgreSQL vs. MongoDB vs. Time-Series)

| Store | Data Assigned | Why This Model Fits |
| :--- | :--- | :--- |
| **PostgreSQL** | Centers, storage units, donors, donations, blood units, hospitals, requests, allocations, audit log | Strong relational integrity, 3NF, ACID transactions, row-level locking against double allocation |
| **MongoDB** *(Part F)* | Donor pre-donation screening questionnaires (`screening_forms`, variable questions by profile/travel history) and post-donation incident logs (`adverse_reactions`) | Flexible nested documents, schema evolution without migrations, self-contained event reads |
| **Time-Series (InfluxDB)** | 10-minute temperature (°C), relative humidity (%), door-open, and excursion telemetry from `storage_units` (60 480 points) | Append-only high-frequency telemetry, efficient window downsampling and cold-chain breach detection |
