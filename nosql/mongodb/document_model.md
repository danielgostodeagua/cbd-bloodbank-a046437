# MongoDB Document Model

This component stores semi-structured clinical screening and post-donation records that accompany donations tracked in PostgreSQL. As in the relational database, all records are synthetic and contain no real patient or donor data.

## Collections

### 1. `screening_forms`
Stores pre-donation triage questionnaires submitted before each donation attempt. Questionnaire fields vary over time (form versions) and by donor profile (recent travel, temporary deferral reasons, medication notes).

Example document:

```json
{
  "form_id": "FRM-2026-00001",
  "donation_id": 1024,
  "donor_code": "DNR-00042",
  "center_code": "CTR-REG-N",
  "region": "Norte",
  "blood_group": "O-",
  "form_version": "2026.2",
  "submitted_at": "2026-12-18T09:15:00Z",
  "outcome": "deferred",
  "vitals": {
    "hemoglobin_g_dl": 12.1,
    "systolic_mmhg": 118,
    "diastolic_mmhg": 76,
    "pulse_bpm": 68,
    "temperature_c": 36.6
  },
  "answers": [
    { "question_code": "Q_MEDS", "label": "Recent antibiotics", "value": false },
    { "question_code": "Q_TATTOO", "label": "Tattoo or piercing in last 6 months", "value": false },
    { "question_code": "Q_TRAVEL", "label": "International travel in last 90 days", "value": true }
  ],
  "travel_history": [
    { "country": "Brazil", "days_ago": 42, "risk_zone": true }
  ],
  "deferral_reasons": ["low_hemoglobin", "recent_risk_zone_travel"],
  "notes": "Donor advised to re-test in 30 days."
}
```

### 2. `adverse_reactions`
Stores optional post-donation incidents (for example, mild dizziness, vasovagal episode, or hematoma). Most donations have no reaction, and severe events may require follow-up notes over several days.

Example document:

```json
{
  "reaction_id": "RXN-2026-00001",
  "form_id": "FRM-2026-00015",
  "donation_id": 1098,
  "donor_code": "DNR-00118",
  "center_code": "CTR-HQ-01",
  "region": "Norte",
  "occurred_at": "2026-12-20T11:40:00Z",
  "reaction_type": "dizziness",
  "severity": "mild",
  "recovery_minutes": 15,
  "actions_taken": ["horizontal_rest", "oral_hydration"],
  "follow_up_notes": [
    { "logged_at": "2026-12-20T12:00:00Z", "staff_role": "nurse", "note": "Vitals stable before discharge." }
  ]
}
```

## Embedding vs. Referencing Decisions

| Relationship | Choice | Reason |
| :--- | :--- | :--- |
| Screening `vitals` inside `screening_forms` | Embed | Fixed small object captured once with the form and always read together with it. |
| Questionnaire `answers` inside `screening_forms` | Embed | Bounded per submission (typically 5 to 25 items), versioned per form, and never queried as independent global entities. |
| `travel_history` and `deferral_reasons` inside `screening_forms` | Embed | Small arrays owned exclusively by a single screening attempt; embedding enables direct multikey indexing and avoids extra joins. |
| `follow_up_notes` inside `adverse_reactions` | Embed | Small chronological list strictly attached to one reaction incident. |
| `donor_code`, `donation_id`, `center_code` pointing to PostgreSQL | Reference | Master donor identity, center hierarchy, and inventory traceability remain authoritative in PostgreSQL under ACID rules; duplicating them across documents would create consistency drift. |
| `adverse_reactions` linked to `screening_forms` via `form_id` | Reference | Reactions occur on a small minority of donations and can grow with independent follow-ups and audit queries by center or severity; keeping a separate collection avoids bloating ordinary screening documents. |

## Indexes

- `screening_forms`: unique index on `{ form_id: 1 }` for idempotent lookups.
- `screening_forms`: compound index on `{ donor_code: 1, submitted_at: -1 }` for fetching a donor's recent questionnaires in order.
- `screening_forms`: multikey compound index on `{ outcome: 1, "travel_history.country": 1 }` to support deferral analytics by travel destination.
- `adverse_reactions`: compound index on `{ center_code: 1, severity: 1, occurred_at: -1 }` for safety reporting per center.
