// Generates and loads 60,480 synthetic cold-chain telemetry points into
// InfluxDB 2.x using Line Protocol over HTTP (built-in fetch, zero npm deps).
//
// 24 storage units x 2,520 readings (10-minute intervals, 17.5 days) = 60,480 points.
// Intentional out-of-range spikes simulate door-open / compressor events on
// FRG-REG-N, FRG-FIX-BRG, FRZ-HQ-01, and PLT-REG-S.
//
// Environment variables:
//   INFLUX_URL    (default: http://127.0.0.1:8086)
//   INFLUX_ORG    (default: bloodbank)
//   INFLUX_BUCKET (default: storage_telemetry)
//   INFLUX_TOKEN  (required; pass via env var, never hardcode real secrets)
//
// Usage:
//   INFLUX_TOKEN=<token> node nosql/timeseries/load_telemetry.js

const INFLUX_URL = (process.env.INFLUX_URL || "http://127.0.0.1:8086").replace(/\/$/, "");
const INFLUX_ORG = process.env.INFLUX_ORG || "bloodbank";
const INFLUX_BUCKET = process.env.INFLUX_BUCKET || "storage_telemetry";
const INFLUX_TOKEN = process.env.INFLUX_TOKEN || "";

if (!INFLUX_TOKEN) {
  console.error("Error: INFLUX_TOKEN environment variable is required.");
  process.exit(1);
}

const centers = [
  "CTR-HQ-01", "CTR-REG-N", "CTR-REG-C", "CTR-REG-S",
  "CTR-FIX-BRG", "CTR-FIX-MAI", "CTR-FIX-AVR", "CTR-FIX-VIS"
];

const units = [];
for (const centerCode of centers) {
  const suffix = centerCode.replace("CTR-", "");
  units.push({
    code: "FRG-" + suffix,
    center: centerCode,
    type: "refrigerator",
    minTemp: 2.0,
    maxTemp: 6.0,
    baseTemp: 3.8,
    baseHumidity: 48.0
  });
  units.push({
    code: "FRZ-" + suffix,
    center: centerCode,
    type: "freezer",
    minTemp: -30.0,
    maxTemp: -18.0,
    baseTemp: -24.0,
    baseHumidity: 22.0
  });
  units.push({
    code: "PLT-" + suffix,
    center: centerCode,
    type: "platelet_agitator",
    minTemp: 20.0,
    maxTemp: 24.0,
    baseTemp: 22.0,
    baseHumidity: 44.0
  });
}

const STEPS = 2520; // 17.5 days at 10-minute intervals
const INTERVAL_SEC = 600;
const endSec = Math.floor(Date.now() / 1000);
const startSec = endSec - (STEPS - 1) * INTERVAL_SEC;
const BATCH_SIZE = 5000;

async function writeBatch(lines) {
  const url =
    `${INFLUX_URL}/api/v2/write?org=${encodeURIComponent(INFLUX_ORG)}` +
    `&bucket=${encodeURIComponent(INFLUX_BUCKET)}&precision=s`;

  const res = await fetch(url, {
    method: "POST",
    headers: {
      Authorization: `Token ${INFLUX_TOKEN}`,
      "Content-Type": "text/plain; charset=utf-8"
    },
    body: lines.join("\n")
  });

  if (!res.ok) {
    const body = await res.text();
    throw new Error(`InfluxDB write failed (${res.status}): ${body}`);
  }
}

async function main() {
  let batch = [];
  let total = 0;

  for (const u of units) {
    for (let step = 0; step < STEPS; step++) {
      const ts = startSec + step * INTERVAL_SEC;

      let temp =
        u.baseTemp +
        0.6 * Math.sin(step / 18.0) +
        (((step * 17 + u.code.length) % 11) - 5) * 0.08;

      if (u.code === "FRG-REG-N" && step >= 420 && step <= 438) temp += 4.3;
      if (u.code === "FRG-FIX-BRG" && step >= 1210 && step <= 1222) temp += 3.6;
      if (u.code === "FRZ-HQ-01" && step >= 1800 && step <= 1815) temp += 9.2;
      if (u.code === "PLT-REG-S" && step >= 2100 && step <= 2110) temp += 3.4;

      const tempVal = Number(temp.toFixed(2));
      const humVal = Number(
        (u.baseHumidity + 2.5 * Math.cos(step / 24.0) + (step % 97 === 0 ? 6.0 : 0.0)).toFixed(1)
      );
      const doorOpen =
        step % 97 === 0 ||
        (u.code === "FRG-REG-N" && step >= 420 && step <= 426) ||
        (u.code === "FRG-FIX-BRG" && step >= 1210 && step <= 1214);
      const outOfRange = tempVal < u.minTemp || tempVal > u.maxTemp;

      const line =
        `storage_telemetry,storage_unit_code=${u.code},center_code=${u.center},unit_type=${u.type} ` +
        `temperature_c=${tempVal},humidity_pct=${humVal},door_open=${doorOpen},` +
        `target_min_temp_c=${u.minTemp},target_max_temp_c=${u.maxTemp},` +
        `out_of_range=${outOfRange ? 1 : 0}i ${ts}`;

      batch.push(line);
      total++;

      if (batch.length >= BATCH_SIZE) {
        await writeBatch(batch);
        batch = [];
      }
    }
  }

  if (batch.length > 0) {
    await writeBatch(batch);
  }

  console.log(`Loaded ${total} points across ${units.length} storage units into bucket '${INFLUX_BUCKET}'.`);
}

main().catch((err) => {
  console.error(err.message);
  process.exit(1);
});
