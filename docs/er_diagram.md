# Entity-Relationship Diagram: Blood Bank & Hospital Distribution

Rendered with Mermaid (`erDiagram`). All tables belong to the dedicated PostgreSQL schema `bloodbank`.

```mermaid
erDiagram
    blood_groups ||--o{ blood_compatibility : "donor group"
    blood_groups ||--o{ blood_compatibility : "recipient group"
    blood_groups ||--o{ donors : "has group"
    blood_groups ||--o{ blood_units : "lab-typed group"
    blood_groups ||--o{ blood_requests : "requests group"

    collection_centers |o--o{ collection_centers : "parent of"
    collection_centers ||--o{ storage_units : "houses"
    collection_centers ||--o{ donations : "collects"

    donors ||--o{ donations : "makes"
    donations ||--o{ blood_units : "produces"
    storage_units ||--o{ blood_units : "stores"

    hospitals ||--o{ blood_requests : "submits"
    blood_requests ||--o{ request_allocations : "fulfilled by"
    blood_units ||--o{ request_allocations : "allocated in"

    blood_groups {
        smallserial blood_group_id PK
        varchar code UK
        varchar abo_group
        char rh_factor
    }

    blood_compatibility {
        smallint donor_group_id PK,FK
        smallint recipient_group_id PK,FK
    }

    collection_centers {
        serial center_id PK
        int parent_center_id FK
        varchar code UK
        varchar name
        varchar center_type
        varchar city
        varchar region
        varchar address
        varchar phone
        boolean is_active
        timestamptz created_at
    }

    storage_units {
        serial storage_unit_id PK
        int center_id FK
        varchar code UK
        varchar unit_type
        numeric target_min_temp_c
        numeric target_max_temp_c
        int capacity_units
        int current_unit_count
        boolean is_operational
        timestamptz created_at
    }

    donors {
        serial donor_id PK
        varchar donor_code UK
        varchar full_name
        date date_of_birth
        char biological_sex
        smallint blood_group_id FK
        numeric weight_kg
        varchar email UK
        varchar phone
        varchar city
        boolean is_eligible
        timestamptz created_at
    }

    donations {
        serial donation_id PK
        int donor_id FK
        int center_id FK
        timestamptz donation_date
        int volume_ml
        numeric hemoglobin_g_dl
        varchar screening_status
        text notes
        timestamptz created_at
    }

    blood_units {
        serial unit_id PK
        varchar unit_code UK
        int donation_id FK
        smallint blood_group_id FK
        int storage_unit_id FK
        varchar component_type
        int volume_ml
        timestamptz collected_at
        timestamptz expires_at
        varchar status
        timestamptz updated_at
    }

    hospitals {
        serial hospital_id PK
        varchar hospital_code UK
        varchar name
        varchar city
        varchar region
        varchar hospital_type
        smallint priority_tier
        varchar emergency_contact
        boolean is_active
        timestamptz created_at
    }

    blood_requests {
        serial request_id PK
        varchar request_code UK
        int hospital_id FK
        smallint blood_group_id FK
        varchar component_type
        int quantity_requested
        int allocated_units
        varchar urgency
        varchar status
        timestamptz requested_at
        timestamptz needed_by
        text notes
    }

    request_allocations {
        serial allocation_id PK
        int request_id FK
        int unit_id FK
        varchar allocation_status
        timestamptz allocated_at
        timestamptz dispatched_at
        timestamptz transfused_at
        text released_reason
        varchar allocated_by
    }

    audit_log {
        bigserial audit_id PK
        varchar table_name
        text record_pk
        varchar operation
        jsonb old_data
        jsonb new_data
        varchar changed_by
        timestamptz changed_at
    }
```

## Notes

- **`request_allocations.unit_id`** is non-unique across full history (so released bags can be re-allocated later), but enforced unique among active allocations (`allocation_status IN ('reserved','dispatched','transfused')`) via a partial unique index.
- **`audit_log`** is intentionally detached from business tables (no foreign keys) so audit entries remain intact even if records change or are later archived; it stores `table_name`, `record_pk`, and JSONB row snapshots.
- **Derived columns maintained by triggers:** `storage_units.current_unit_count` and `blood_requests.allocated_units`.
- **NoSQL complements (Part F):** donor screening questionnaires and adverse reaction incidents live in MongoDB (linked logically by `donor_code` / `donation_id`), and 10-minute temperature/humidity telemetry lives in InfluxDB (linked logically by `storage_unit_code` / `center_code`).
