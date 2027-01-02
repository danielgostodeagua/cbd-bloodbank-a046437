# Blood Bank & Hospital Distribution Data Platform

Individual project for **Databases Complements** (Computer Science, 1st Cycle, 2nd year, 1st semester, 2026/2027, Universidade da Maia).

- **Student:** Daniel Ribeiro (`a046437`)
- **Domain:** Blood Bank & Hospital Distribution (100% synthetic/fictional data; no real personal or patient data is stored).
- **Stack:** PostgreSQL 16+ (tested on 18.6), MongoDB 9.0 (`mongosh`), InfluxDB OSS 2.7 (`influx` CLI), Bash recovery scripts.

## Repository Structure

```text
README.md                           Run guide from an empty database
AI_USE.md                           Declaration of AI tool usage
docs/
  report.pdf                        Final report in Portuguese (<= 20 pages)
  data_model.md                     Schema specification, rules, 3NF notes
  er_diagram.md                     Mermaid ER diagram (11 tables)
  nosql_comparison.md               PostgreSQL vs MongoDB vs InfluxDB comparison
sql/
  00_roles_schema.sql               Dedicated schema (bloodbank) and roles
  01_tables.sql                     11 tables, constraints, partial unique index
  02_seed.sql                       Synthetic seed data (12,603 blood units)
  03_queries.sql                    12 queries (joins, HAVING, subqueries, CTEs, recursive CTE)
  04_views_indexes.sql              3 views, analyst grants, 3 indexes + EXPLAIN ANALYZE
  05_functions_procedures.sql       3 PL/pgSQL functions and 2 procedures
  06_triggers.sql                   4 trigger categories (validation, audit, derived, INSTEAD OF)
  07_transactions.sql               Atomic ops, atomicity proof, SAVEPOINT, isolation note
  08_tests.sql                      Positive and negative test suite (9 tests)
concurrency/
  T1.sql                            Session 1 (Hospital HSP-001) step-by-step scenario
  T2.sql                            Session 2 (Hospital HSP-010) step-by-step scenario
recovery/
  backup.sh                         Compressed pg_dump + SHA-256 checksum
  restore.sh                        Checksum check, restore to new DB, 11-table row check
  recovery_plan.md                  RPO/RTO, backup policy, WAL, PITR, replication, pooling
nosql/
  mongodb/
    document_model.md               Collection design and embedding vs referencing notes
    load_and_run.js                 mongosh loader, indexes, CRUD demo, 3 pipelines
  timeseries/
    load_telemetry.js               Node.js Line Protocol loader (60,480 points)
    queries.flux                    4 Flux queries with aggregateWindow downsampling
```

## 1. PostgreSQL Setup (from an empty database)

Prerequisites: PostgreSQL 16 or newer (`psql`, `pg_dump`, `pg_restore`).

On Windows PowerShell (adjust path if your PostgreSQL version differs):

```powershell
$psql = "C:\Program Files\PostgreSQL\18\bin\psql.exe"

& $psql -U postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE bloodbank_db;"

foreach ($f in @(
    "sql/00_roles_schema.sql",
    "sql/01_tables.sql",
    "sql/02_seed.sql",
    "sql/03_queries.sql",
    "sql/04_views_indexes.sql",
    "sql/05_functions_procedures.sql",
    "sql/06_triggers.sql",
    "sql/07_transactions.sql",
    "sql/08_tests.sql"
)) {
    & $psql -U postgres -d bloodbank_db -v ON_ERROR_STOP=1 -f $f
    if ($LASTEXITCODE -ne 0) { break }
}
```

On Linux/macOS, run the same files in order with `psql -U postgres -d bloodbank_db -v ON_ERROR_STOP=1 -f <file>`.

Notes:
- Scripts run cleanly in sequence (`00` through `08`).
- `sql/04_views_indexes.sql` prints `EXPLAIN ANALYZE` plans before and after creating the 3 indexes when run immediately after `sql/02_seed.sql`.
- `sql/08_tests.sql` prints `PASS [Test 1]` through `PASS [Test 9]` and leaves no leftover synthetic rows.
- `bloodbank_app` and `bloodbank_analyst` are created as `NOLOGIN` group roles so no passwords are committed to Git.

## 2. Two-Session Concurrency Scenario (`T1.sql` and `T2.sql`)

Open two separate `psql` (or pgAdmin Query Tool) sessions connected to `bloodbank_db`:

1. In Session 1 (`concurrency/T1.sql`), run `[SETUP]` once to create `UNT-CONC-O-NEG-01` and requests `REQ-CONC-H1` and `REQ-CONC-H2`.
2. Execute **Scenario A** (`[A-1]` in T1, `[A-2]` in T2, `[A-3]` and `[A-4]` in T1, `[A-5]` in T2) to observe the unprotected read-then-write conflict.
3. Run `[RESET BETWEEN SCENARIOS]` in T1.
4. Execute **Scenario B** (`[B-1]` in T1, `[B-2]` in T2, `[B-3]` in T1) to verify that `SELECT ... FOR UPDATE` blocks T2 until T1 commits, after which T2 rejects cleanly.

## 3. Backup and Restore Verification

Run from Git Bash (Windows) or a standard Bash shell (Linux/macOS). Set `PGPASSWORD` in your environment or use `~/.pgpass` (no password is stored in the scripts).

```bash
export PGPASSWORD="<your-local-postgres-password>"
./recovery/backup.sh
./recovery/restore.sh
unset PGPASSWORD
```

`restore.sh` verifies the SHA-256 checksum, recreates `bloodbank_db_restore_test`, restores the archive with `pg_restore --exit-on-error`, and compares row counts across all 11 tables in schema `bloodbank`.

If restoring onto a brand-new PostgreSQL cluster where `bloodbank_app` and `bloodbank_analyst` do not exist yet, run `sql/00_roles_schema.sql` (or restore a `pg_dumpall --roles-only` dump) first.

## 4. MongoDB Component

Prerequisites: MongoDB Server (tested on 9.0.9) and `mongosh` (tested on 2.14.4).

```powershell
mongosh "mongodb://127.0.0.1:27017" --file "nosql/mongodb/load_and_run.js"
```

This resets `bloodbank_nosql`, creates 4 indexes, seeds 120 `screening_forms` and 25 `adverse_reactions`, executes a CRUD cycle, and runs 3 aggregation pipelines.

## 5. InfluxDB Time-Series Component

Prerequisites: InfluxDB OSS 2.x (tested on 2.7.12), `influx` CLI (tested on 2.9.1), and Node.js 18+ (tested on v24.13.0; uses built-in `fetch`, zero npm packages).

1. Start InfluxDB locally:
   ```powershell
   influxd --http-bind-address 127.0.0.1:8086
   ```
2. Initialize an org named `bloodbank` and bucket named `storage_telemetry` (via UI at `http://127.0.0.1:8086` or `influx setup`).
3. Load the 60,480 synthetic sensor readings (24 units x 2,520 readings at 10-minute intervals):
   ```powershell
   $env:INFLUX_TOKEN = "<your-local-influx-token>"
   node nosql/timeseries/load_telemetry.js
   Remove-Item Env:INFLUX_TOKEN
   ```
4. Execute the 4 Flux downsampling queries in `nosql/timeseries/queries.flux` (via InfluxDB Data Explorer UI or `influx query --file <query-file>`).
