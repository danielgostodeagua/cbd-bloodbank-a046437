// MongoDB setup, CRUD demo, indexes, and 3 aggregation pipelines for the
// Blood Bank & Hospital Distribution platform.
//
// Run with mongosh (local MongoDB or MongoDB Atlas):
//   mongosh "<connection-uri>" --file nosql/mongodb/load_and_run.js
//
// All documents are 100% synthetic.

const targetDb = db.getSiblingDB("bloodbank_nosql");

print("=== Resetting collections in bloodbank_nosql ===");
targetDb.screening_forms.drop();
targetDb.adverse_reactions.drop();

// -----------------------------------------------------------------------------
// 1. Create indexes
// -----------------------------------------------------------------------------
targetDb.screening_forms.createIndex({ form_id: 1 }, { unique: true });
targetDb.screening_forms.createIndex({ donor_code: 1, submitted_at: -1 });
targetDb.screening_forms.createIndex({ outcome: 1, "travel_history.country": 1 });
targetDb.adverse_reactions.createIndex({ center_code: 1, severity: 1, occurred_at: -1 });

print("Indexes created.");

// -----------------------------------------------------------------------------
// 2. Seed synthetic screening_forms (120 documents) and adverse_reactions (25)
// -----------------------------------------------------------------------------
const centers = [
  { code: "CTR-HQ-01", region: "Norte" },
  { code: "CTR-REG-N", region: "Norte" },
  { code: "CTR-FIX-BRG", region: "Norte" },
  { code: "CTR-REG-C", region: "Centro" },
  { code: "CTR-FIX-AVR", region: "Centro" },
  { code: "CTR-REG-S", region: "Lisboa" }
];
const groups = ["O+", "A+", "O-", "A-", "B+", "AB+", "B-", "AB-"];
const versions = ["2026.1", "2026.2"];
const countries = ["Spain", "France", "Brazil", "Angola", "Morocco"];
const reasons = ["low_hemoglobin", "recent_risk_zone_travel", "recent_medication", "low_blood_pressure"];

const screeningDocs = [];
const baseTime = new Date("2026-12-01T08:00:00Z").getTime();

for (let i = 1; i <= 120; i++) {
  const center = centers[i % centers.length];
  const group = groups[i % groups.length];
  const version = versions[i % 2];
  const isDeferred = i % 5 === 0 || i % 13 === 0;
  const hasTravel = i % 3 === 0;
  const country = countries[(i * 7 + Math.floor(i / 5)) % countries.length];
  const isRiskZone = country === "Brazil" || country === "Angola" || country === "Morocco";
  const hb = isDeferred && i % 2 === 0
    ? Number((11.4 + (i % 9) * 0.1).toFixed(1))
    : Number((13.0 + (i % 30) * 0.1).toFixed(1));

  const deferralReasons = [];
  if (isDeferred) {
    if (hb < 12.5) deferralReasons.push("low_hemoglobin");
    if (hasTravel && isRiskZone) deferralReasons.push("recent_risk_zone_travel");
    if (deferralReasons.length === 0) deferralReasons.push(reasons[i % reasons.length]);
  }

  screeningDocs.push({
    form_id: "FRM-2026-" + String(i).padStart(5, "0"),
    donation_id: 1000 + i,
    donor_code: "DNR-" + String((i % 60) + 1).padStart(5, "0"),
    center_code: center.code,
    region: center.region,
    blood_group: group,
    form_version: version,
    submitted_at: new Date(baseTime + i * 3600 * 1000 * 4),
    outcome: isDeferred ? "deferred" : "passed",
    vitals: {
      hemoglobin_g_dl: hb,
      systolic_mmhg: 108 + (i % 25),
      diastolic_mmhg: 68 + (i % 16),
      pulse_bpm: 60 + (i % 26),
      temperature_c: Number((36.3 + (i % 6) * 0.1).toFixed(1))
    },
    answers: [
      { question_code: "Q_MEDS", label: "Recent antibiotics", value: i % 11 === 0 },
      { question_code: "Q_TATTOO", label: "Tattoo or piercing in last 6 months", value: false },
      { question_code: "Q_TRAVEL", label: "International travel in last 90 days", value: hasTravel }
    ],
    travel_history: hasTravel
      ? [{ country: country, days_ago: 15 + (i % 70), risk_zone: isRiskZone }]
      : [],
    deferral_reasons: deferralReasons,
    notes: isDeferred ? "Temporary deferral logged during triage." : "Cleared for donation."
  });
}

targetDb.screening_forms.insertMany(screeningDocs);

const reactionTypes = ["dizziness", "vasovagal", "hematoma", "nausea"];
const severities = ["mild", "mild", "mild", "moderate", "severe"];
const reactionDocs = [];

for (let i = 1; i <= 25; i++) {
  const formIdx = (i * 5 + Math.floor(i / 3)) % screeningDocs.length;
  const form = screeningDocs[formIdx];
  const severity = severities[i % severities.length];

  reactionDocs.push({
    reaction_id: "RXN-2026-" + String(i).padStart(5, "0"),
    form_id: form.form_id,
    donation_id: form.donation_id,
    donor_code: form.donor_code,
    center_code: form.center_code,
    region: form.region,
    occurred_at: new Date(form.submitted_at.getTime() + 25 * 60 * 1000),
    reaction_type: reactionTypes[i % reactionTypes.length],
    severity: severity,
    recovery_minutes: severity === "severe" ? 45 + (i % 20) : severity === "moderate" ? 25 + (i % 15) : 10 + (i % 10),
    actions_taken: severity === "severe"
      ? ["horizontal_rest", "oral_hydration", "physician_review"]
      : ["horizontal_rest", "oral_hydration"],
    follow_up_notes: [
      {
        logged_at: new Date(form.submitted_at.getTime() + 50 * 60 * 1000),
        staff_role: "nurse",
        note: "Donor monitored and discharged in stable condition."
      }
    ]
  });
}

targetDb.adverse_reactions.insertMany(reactionDocs);

print("Seeded screening_forms:", targetDb.screening_forms.countDocuments());
print("Seeded adverse_reactions:", targetDb.adverse_reactions.countDocuments());

// -----------------------------------------------------------------------------
// 3. CRUD demonstration (create, read, update, delete a temporary document)
// -----------------------------------------------------------------------------
print("\n=== CRUD Demo ===");

const insertRes = targetDb.screening_forms.insertOne({
  form_id: "FRM-CRUD-TEST",
  donation_id: 99999,
  donor_code: "DNR-99999",
  center_code: "CTR-HQ-01",
  region: "Norte",
  blood_group: "O-",
  form_version: "2026.2",
  submitted_at: new Date("2026-12-30T10:00:00Z"),
  outcome: "passed",
  vitals: { hemoglobin_g_dl: 14.1, systolic_mmhg: 120, diastolic_mmhg: 78, pulse_bpm: 66, temperature_c: 36.5 },
  answers: [{ question_code: "Q_TRAVEL", label: "International travel in last 90 days", value: false }],
  travel_history: [],
  deferral_reasons: [],
  notes: "Initial CRUD insert."
});
print("CREATE insertedId:", insertRes.insertedId);

const readDoc = targetDb.screening_forms.findOne(
  { form_id: "FRM-CRUD-TEST" },
  { _id: 0, form_id: 1, donor_code: 1, outcome: 1, notes: 1 }
);
print("READ:", JSON.stringify(readDoc));

const updateRes = targetDb.screening_forms.updateOne(
  { form_id: "FRM-CRUD-TEST" },
  { $set: { notes: "Updated after supervisor review." } }
);
print("UPDATE matched/modified:", updateRes.matchedCount, "/", updateRes.modifiedCount);

const deleteRes = targetDb.screening_forms.deleteOne({ form_id: "FRM-CRUD-TEST" });
print("DELETE deletedCount:", deleteRes.deletedCount);

// -----------------------------------------------------------------------------
// 4. Aggregation Pipeline 1:
//    Deferral reasons breakdown by region and form version
// -----------------------------------------------------------------------------
print("\n=== Pipeline 1: Deferral reasons by region and form version ===");
const p1 = targetDb.screening_forms.aggregate([
  { $match: { outcome: "deferred" } },
  { $unwind: "$deferral_reasons" },
  {
    $group: {
      _id: {
        region: "$region",
        form_version: "$form_version",
        reason: "$deferral_reasons"
      },
      occurrences: { $sum: 1 },
      avg_hemoglobin: { $avg: "$vitals.hemoglobin_g_dl" }
    }
  },
  {
    $project: {
      _id: 0,
      region: "$_id.region",
      form_version: "$_id.form_version",
      reason: "$_id.reason",
      occurrences: 1,
      avg_hemoglobin: { $round: ["$avg_hemoglobin", 2] }
    }
  },
  { $sort: { region: 1, occurrences: -1, reason: 1 } }
]).toArray();
printjson(p1);

// -----------------------------------------------------------------------------
// 5. Aggregation Pipeline 2:
//    Deferral rate and average hemoglobin by recent travel country
// -----------------------------------------------------------------------------
print("\n=== Pipeline 2: Deferral rate by recent travel country ===");
const p2 = targetDb.screening_forms.aggregate([
  { $unwind: "$travel_history" },
  {
    $group: {
      _id: {
        country: "$travel_history.country",
        risk_zone: "$travel_history.risk_zone"
      },
      total_screenings: { $sum: 1 },
      deferred_count: {
        $sum: { $cond: [{ $eq: ["$outcome", "deferred"] }, 1, 0] }
      },
      avg_hemoglobin: { $avg: "$vitals.hemoglobin_g_dl" }
    }
  },
  {
    $project: {
      _id: 0,
      country: "$_id.country",
      risk_zone: "$_id.risk_zone",
      total_screenings: 1,
      deferred_count: 1,
      deferral_rate_pct: {
        $round: [
          { $multiply: [{ $divide: ["$deferred_count", "$total_screenings"] }, 100] },
          2
        ]
      },
      avg_hemoglobin: { $round: ["$avg_hemoglobin", 2] }
    }
  },
  { $sort: { deferral_rate_pct: -1, total_screenings: -1 } }
]).toArray();
printjson(p2);

// -----------------------------------------------------------------------------
// 6. Aggregation Pipeline 3:
//    Adverse reaction severity & recovery time joined with screening form data
// -----------------------------------------------------------------------------
print("\n=== Pipeline 3: Adverse reactions joined with screening_forms ===");
const p3 = targetDb.adverse_reactions.aggregate([
  {
    $lookup: {
      from: "screening_forms",
      localField: "form_id",
      foreignField: "form_id",
      as: "screening"
    }
  },
  { $unwind: "$screening" },
  {
    $group: {
      _id: {
        center_code: "$center_code",
        severity: "$severity"
      },
      incidents: { $sum: 1 },
      avg_recovery_min: { $avg: "$recovery_minutes" },
      avg_pre_donation_hb: { $avg: "$screening.vitals.hemoglobin_g_dl" },
      reaction_types: { $addToSet: "$reaction_type" }
    }
  },
  {
    $project: {
      _id: 0,
      center_code: "$_id.center_code",
      severity: "$_id.severity",
      incidents: 1,
      avg_recovery_min: { $round: ["$avg_recovery_min", 1] },
      avg_pre_donation_hb: { $round: ["$avg_pre_donation_hb", 2] },
      reaction_types: 1
    }
  },
  { $sort: { center_code: 1, incidents: -1 } }
]).toArray();
printjson(p3);
