# Comparison of Relational, Document, and Time-Series Models

Each database in this platform handles a different access pattern of the blood bank domain rather than forcing one engine to do everything poorly. Using three distinct engines (PostgreSQL, MongoDB, and InfluxDB) highlights real architectural trade-offs across relational, document, and purpose-built time-series storage.

## Side-by-side summary

| Dimension | PostgreSQL (Relational) | MongoDB (Document) | InfluxDB (Time-Series) |
| :--- | :--- | :--- | :--- |
| Role in this domain | Core inventory, donor registry, ABO/Rh compatibility, hospital requests, allocations, audit trail | Pre-donation screening questionnaires (versioned/dynamic) and adverse reaction reports | 10-minute temperature, humidity, door-open, and excursion telemetry from storage units |
| Schema style | Strict 3FN schema with declarative constraints (`FK`, `CHECK`, `UNIQUE`) | Flexible JSON/BSON documents with embedded arrays and versioned fields | Measurement with indexed tags (`storage_unit_code`, `center_code`, `unit_type`), typed fields, and timestamps |
| Key strengths | Multi-table ACID transactions, row-level locking (`FOR UPDATE`), relational integrity, exact compatibility joins | Natural fit for forms whose fields change across versions, fast single-document reads, expressive aggregation pipelines | High-rate append-only writes, TSM compression, automatic time sharding, built-in retention policies, native `aggregateWindow()` downsampling |
| Key weaknesses | Evolving questionnaire structures require frequent migrations or messy EAV tables | Poor fit for enforcing cross-collection invariants such as preventing double booking of the same physical blood bag | Not designed for normalized OLTP updates, foreign keys, or complex multi-entity business transactions |
| Logical links | Authoritative IDs (`donor_code`, `donation_id`, `center_code`, `storage_unit_code`) | Stores `donor_code`, `donation_id`, `center_code` referencing PostgreSQL | Tags store `storage_unit_code` and `center_code` matching PostgreSQL |

## CAP theorem trade-offs

Under a network partition (`P`), distributed data systems must choose between strong consistency (`C`) and availability (`A`).

- **PostgreSQL (CP leaning):** During a partition affecting the allocation service, two isolated regions must not both reserve the same last `O-` red-cell bag. Stopping writes on the minority side protects consistency and patient safety, even at the cost of temporarily rejecting requests until connectivity returns.
- **MongoDB (configurable, CP by default on primary):** With default primary writes and majority write concern, MongoDB favors consistency for screening records. When mobile drives operate offline, teams can temporarily buffer forms locally (`AP`-like capture synced later) before confirming donor eligibility centrally.
- **InfluxDB / telemetry ingestion (AP leaning):** Cold-chain sensors prioritize continuous availability and write throughput so readings are never dropped during brief network glitches; local edge buffers flush batches once connectivity returns, accepting slightly delayed visibility in monitoring dashboards.

## ACID vs. BASE trade-offs

- **PostgreSQL (strict ACID):** Reserving a bag, updating `blood_requests.allocated_units`, changing `storage_units.current_unit_count`, and recording the `audit_log` entry must be atomic and isolated. Partial writes or stale reads could assign an incompatible or already dispatched bag to a patient.
- **MongoDB (document-level atomicity, BASE-friendly across collections):** A single screening form (with its embedded vitals, answers, and travel history) is updated atomically as one document without multi-table joins. Avoiding cross-collection transactions via careful embedding keeps throughput high and design simple.
- **InfluxDB (eventual/BASE-oriented for telemetry):** InfluxDB optimizes for immutable time-stamped appends and high-volume aggregation queries rather than multi-row transactional rollbacks. Replacing or deleting individual past points is intentionally expensive, which matches sensor logs that should remain append-only.

## Why not use only one database?

- Storing screening forms in PostgreSQL would either require adding columns every time a triage question changes or falling back to awkward key-value rows.
- Storing blood unit allocations in MongoDB would make enforcing strict cross-entity compatibility matrices and preventing double booking harder and more error-prone.
- Storing 60 000+ (or millions in production) sensor readings inside the core OLTP `blood_units` database without time partitioning would bloat backups, vacuuming, and index maintenance on critical hospital allocation tables.
