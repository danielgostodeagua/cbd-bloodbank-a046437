// InfluxDB Flux queries for Blood Bank cold-chain telemetry (requirement F3).
// Run each query block individually with:
//   influx query --org bloodbank --token <token> '<flux>'
// or paste into the InfluxDB Data Explorer UI.

// -----------------------------------------------------------------------------
// TS-Q1: Hourly downsampled mean temperature per storage unit (last 7 days)
// -----------------------------------------------------------------------------
from(bucket: "storage_telemetry")
  |> range(start: -7d)
  |> filter(fn: (r) => r._measurement == "storage_telemetry" and r._field == "temperature_c")
  |> aggregateWindow(every: 1h, fn: mean, createEmpty: false)
  |> group(columns: ["storage_unit_code", "unit_type"])
  |> limit(n: 5)

// -----------------------------------------------------------------------------
// TS-Q2: Cold-chain excursion detection in 30-minute windows
// Counts out-of-range readings per 30-minute bucket and keeps only alert windows.
// -----------------------------------------------------------------------------
from(bucket: "storage_telemetry")
  |> range(start: -30d)
  |> filter(fn: (r) => r._measurement == "storage_telemetry" and r._field == "out_of_range")
  |> aggregateWindow(every: 30m, fn: sum, createEmpty: false)
  |> filter(fn: (r) => r._value > 0)
  |> group(columns: ["storage_unit_code", "center_code", "unit_type"])
  |> sort(columns: ["_time"])

// -----------------------------------------------------------------------------
// TS-Q3: Daily maximum temperature and breach count per center and unit type
// -----------------------------------------------------------------------------
from(bucket: "storage_telemetry")
  |> range(start: -30d)
  |> filter(fn: (r) => r._measurement == "storage_telemetry" and r._field == "out_of_range")
  |> aggregateWindow(every: 1d, fn: sum, createEmpty: false)
  |> filter(fn: (r) => r._value > 0)
  |> group(columns: ["center_code", "unit_type"])
  |> sum(column: "_value")

// -----------------------------------------------------------------------------
// TS-Q4: 6-hour downsampled temperature trend by equipment type
// -----------------------------------------------------------------------------
from(bucket: "storage_telemetry")
  |> range(start: -18d)
  |> filter(fn: (r) => r._measurement == "storage_telemetry" and r._field == "temperature_c")
  |> group(columns: ["unit_type"])
  |> aggregateWindow(every: 6h, fn: mean, createEmpty: false)
  |> yield(name: "six_hour_avg_temp_c")
