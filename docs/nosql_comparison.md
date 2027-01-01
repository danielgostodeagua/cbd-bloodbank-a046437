# Comparison of Relational, Document, and Time-Series Models

Each database in this platform handles a different access pattern of the blood bank domain rather than forcing one engine to do everything poorly.

## Side-by-side summary

| Dimension | PostgreSQL (Relational) | MongoDB (Document) | TimescaleDB (Time-Series) |
| :--- | :--- | :--- | :--- |
| Role in this domain | Core inventory, donor registry, ABO/Rh compatibility, hospital requests, allocations, audit trail | Pre-donation screening questionnaires (versioned/dynamic) and adverse reaction reports | Minute/10-minute temperature and humidity telemetry from storage units |
| Schema style | Strict 3FN schema with declarative constraints (`FK`, `CHECK`, `UNIQUE`) | Flexible JSON/BSON documents with embedded arrays and versioned fields | Typed append-only hypertable partitioned automatically by time chunks |
| Key strengths | Multi-table ACID transactions, row-level locking (`FOR UPDATE`), relational integrity, exact compatibility joins | Natural fit for forms whose fields change across versions, fast single-document reads, expressive aggregation pipelines | Fast ingest, compact time-based partitioning, native `time_bucket()` downsampling, clean retention policies |
| Key weaknesses | Evolving questionnaire structures require frequent migrations or messy EAV tables | Poor fit for enforcing cross-collection invariants such as preventing double booking of the same physical blood bag | Not meant for complex normalized OLTP workflows or frequently updated entity records |
| Logical links | Authoritative IDs (`donor_code`, `donation_id`, `center_code`, `storage_unit_code`) | Stores `donor_code`, `donation_id`, `center_code` referencing PostgreSQL | Stores `storage_unit_code` and `center_code` matching PostgreSQL |

## CAP theorem trade-offs

Under a network partition (`P`), distributed data systems must choose between strong consistency (`C`) and availability (`A`).

- **PostgreSQL (CP leaning):** During a partition affecting the allocation service, two isolated regions must not both reserve the same last `O-` red-cell bag. Stopping writes on the minority side protects consistency and patient safety, even at the cost of temporarily rejecting requests until connectivity returns.
- **MongoDB (configurable, CP by default on primary):** With default primary writes and majority write concern, MongoDB favors consistency for screening records. When mobile drives work offline, teams sometimes tolerate temporary eventual consistency or local buffering (`AP`-like capture synced later) before confirming eligibility centrally.
- **TimescaleDB / telemetry ingestion (AP leaning at the edge, CP in storage):** Cold-chain sensors keep writing locally into a buffer even if the central database is temporarily unreachable (prioritizing availability so no reading is lost). Once connectivity returns, buffered batches sync into TimescaleDB in timestamp order.

## ACID vs. BASE trade-offs

- **PostgreSQL (strict ACID):** Reserving a bag, updating `blood_requests.allocated_units`, changing `storage_units.current_unit_count`, and recording the `audit_log` entry must be atomic and isolated. Partial writes or stale reads could assign an incompatible or already dispatched bag to a patient.
- **MongoDB (document-level atomicity, BASE-friendly across collections):** A single screening form (with its embedded vitals, answers, and travel history) is updated atomically as one document without needing multi-table joins. Cross-collection transactions exist in modern MongoDB, though avoiding them via good embedding preserves throughput and simplicity.
- **TimescaleDB (ACID engine used for append-only telemetry):** Because TimescaleDB runs on PostgreSQL, individual batch inserts are atomic and consistent, while analytical dashboards query slightly delayed downsampled buckets rather than blocking writes. That gives predictable time-series ingestion with SQL ergonomics.

## Why not use only one database?

- Storing screening forms in PostgreSQL would either require adding columns every time a triage question changes or falling back to awkward key-value rows.
- Storing blood unit allocations in MongoDB would make enforcing strict cross-entity compatibility matrices and preventing double booking harder and more error-prone.
- Storing 60 000+ (or millions in production) sensor readings inside the core OLTP `blood_units` database without time partitioning would bloat backups, vacuuming, and index maintenance on critical hospital allocation tables.
