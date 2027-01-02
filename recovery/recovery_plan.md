# Recovery Plan and High Availability

All records in this project are fictional. In a real blood bank, losing bag traceability or allocation history directly affects patient safety, because clinicians must know which unit went to which hospital and whether a cold-chain incident occurred. That requirement drives stricter recovery objectives for PostgreSQL than for supporting analytics data.

## 1. What is backed up, how often, and where

| Component | What is backed up | Frequency | Storage and retention |
| :--- | :--- | :--- | :--- |
| PostgreSQL (`bloodbank_db`) | Full custom-format logical dump (`pg_dump -Fc`) and checksum | Daily at 02:00 UTC | Local disk (7 days), encrypted offsite object storage in another region (30 days), monthly immutable archive (1 year) |
| PostgreSQL cluster globals | Roles and grants (`pg_dumpall --roles-only`) | Daily with full dump and after role changes | Same locations as logical dump |
| PostgreSQL physical backups and WAL | Weekly `pg_basebackup` plus continuous WAL segment archiving | Base weekly; WAL archived continuously (or every 60 seconds via `archive_timeout`) | Offsite object storage with versioning enabled (30 days) |
| MongoDB (screening forms, lab reports) | `mongodump` snapshots / replica set oplog | Full daily, incremental/oplog hourly | Encrypted offsite bucket (30 days) |
| Time-series store (cold-chain sensors) | Database backup / compressed exports | Daily snapshot; hourly delta export | Offsite bucket (90 days hot, 2 years cold archive for compliance) |

This follows a 3-2-1 approach: three copies of the data, two different media/environments, and one offsite immutable copy protected against ransomware or accidental deletion.

## 2. Target RPO and RTO

| Component | Target RPO | Target RTO | Justification |
| :--- | :--- | :--- | :--- |
| PostgreSQL (core inventory and allocations) | 5 minutes | 30 minutes (standby failover) / 2 hours (full PITR rebuild) | A lost reservation or transfusion record creates direct clinical risk; continuous WAL archiving bounds data loss to minutes, while a warm standby keeps hospitals running during a primary failure |
| MongoDB (screening forms and lab notes) | 1 hour | 1 hour | Important for donor traceability and audits, though emergency red-cell dispatch relies primarily on confirmed PostgreSQL typing |
| Time-series (fridge/freezer telemetry) | 15 minutes | 1 hour | Short gaps in minute-level logs are tolerable if local hardware loggers buffer readings and push them back once online |

## 3. Restore testing procedure

Backups are only reliable if restores are tested regularly. Every month (and after any major schema change), an operator runs:

1. `./recovery/backup.sh` to create a fresh dump and SHA-256 checksum.
2. `./recovery/restore.sh` to verify the checksum, create a clean database (`bloodbank_db_restore_test`), run `pg_restore --exit-on-error`, and compare row counts across all 11 tables in schema `bloodbank`.
3. A quick smoke test of `sql/08_tests.sql` against the restored database to confirm constraints, views, procedures, and triggers still behave properly.

## 4. Core concepts applied to this domain

### Write-Ahead Logging (WAL)
Before PostgreSQL modifies a data page on disk (for example, marking unit `UNT-CONC-O-NEG-01` as `reserved` and inserting its row in `request_allocations`), it appends the change sequentially to the WAL file and flushes it on `COMMIT`. If the server loses power right after confirming a hospital reservation, PostgreSQL replays the WAL on restart so the bag, the allocation row, `allocated_units`, and the `audit_log` entry are either all recovered or cleanly rolled back together.

### Point-in-Time Recovery (PITR)
Logical `pg_dump` backups only recover to the moment the dump ran (for example, 02:00 UTC). Combining a weekly `pg_basebackup` with continuous WAL archiving lets administrators restore the cluster and replay WAL up to an exact timestamp. In our domain, if someone accidentally runs a batch update at 14:32 marking all valid refrigerators' bags as `discarded`, PITR restores the database to 14:31:59 without throwing away legitimate morning donations and dispatches.

### Replication
A single PostgreSQL server is a single point of failure. In production, the primary node streams WAL continuously to a standby replica in a separate failure domain:
- One synchronous standby guarantees zero committed-transaction loss on primary failure for critical allocations (`O-` emergency dispatches).
- An asynchronous read replica serves read-only analytical workloads (`bloodbank_analyst` querying `v_available_stock_summary`, `v_hospital_request_backlog`, and coverage reports), so heavy reporting never competes for CPU or locks with urgent hospital requests.

### Connection Pooling
Regional centers, mobile blood drives, and hospital desks open many short-lived connections. Because PostgreSQL spawns one OS process per client connection, too many idle connections waste RAM and slow down context switching. Placing PgBouncer in front of PostgreSQL in transaction pooling mode multiplexes hundreds of client connections onto a small pool of active database backends (for example, 20 to 40).

One caveat specific to this project: features tied to a session rather than a single transaction need care under transaction pooling. Specifically, `SET ROLE bloodbank_app` / `bloodbank_analyst` should use dedicated login roles mapped directly through PgBouncer rather than switching roles mid-session, and maintenance jobs that issue internal `COMMIT` batches (such as `sp_expire_stale_units`) should connect directly to PostgreSQL or use a session-pooled endpoint.

## 5. Tested Restore Evidence

Backup and restore were executed locally against PostgreSQL 18.6 (`recovery/backup.sh` followed by `recovery/restore.sh`) on `2027-01-01`:

- Archive: `bloodbank_db_20270101_235709.dump` (504 KB, 181 TOC entries)
- Checksum verification: `bloodbank_db_20270101_235709.dump: OK`
- Target database created and restored: `bloodbank_db_restore_test`

```text
TABLE                        SOURCE     RESTORED STATUS
---------------------- ------------ ------------ ------
audit_log                        18           18 MATCH
blood_compatibility              27           27 MATCH
blood_groups                      8            8 MATCH
blood_requests                  400          400 MATCH
blood_units                   12603        12603 MATCH
collection_centers               12           12 MATCH
donations                      6000         6000 MATCH
donors                         4000         4000 MATCH
hospitals                        15           15 MATCH
request_allocations             582          582 MATCH
storage_units                    24           24 MATCH

Restore verification PASSED: all 11 tables match 'bloodbank_db'.
```
