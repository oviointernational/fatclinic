-- ============================================================================
-- FatClinic EHR — Complete Database Schema
-- Single file. Idempotent. Safe to re-run.
-- ============================================================================
--
--   psql "$DATABASE_URL" -f database/fatclinic.sql
--   npm run db:apply
--
-- CONTENTS
--   0.  Preflight and extensions
--   1.  Schema-level defaults
--   2.  Identity, access control and reference data
--   3.  Patients and clinical care
--   4.  Laboratory
--   5.  Pharmacy
--   6.  Billing
--   7.  Radiology and physiotherapy
--   8.  Consumables
--   9.  Audit trail and settings
--   10. Indexes (including every foreign key)
--   11. Functions and triggers
--   12. Row Level Security
--   13. Operational views
--   14. Seed data
--
-- DESIGN NOTES
--
--   * Credentials do NOT live here. Passwords are held by Supabase Auth; this
--     schema stores only the staff profile and links it by email / auth_user_id.
--     There is deliberately no plaintext (or hashed) password column.
--
--   * Row Level Security (section 12) is mandatory, not optional. The browser
--     ships a public Supabase anon key, so the database itself is the only thing
--     standing between an anonymous visitor and every patient record. If you are
--     applying this to a plain Postgres server with no Supabase `auth` schema,
--     section 12 is skipped and the database is NOT safe to expose.
--
--   * Money is NUMERIC(12,2) and vitals are unit-suffixed (temperature_c,
--     pulse_bpm, ...). The TypeScript model in src/types/index.ts uses shorter
--     names; the translation lives in exactly one place, the row mapper, so
--     clinical units are never ambiguous at the storage layer.
--
--   * `visits.ward` stores a ward CODE (e.g. 'MALE-GEN'), not a display name.
--     Display names come from the `wards` table. src/types/index.ts exports
--     WARD_OPTIONS and wardName() for this purpose.
--
--   * `audit_logs` is append-only, enforced twice: by RLS (no UPDATE/DELETE
--     policy) and by the prevent_audit_mutation() trigger.
--
--   * Every foreign key is indexed. PostgreSQL does not do this for you, and an
--     unindexed FK turns every parent DELETE into a full table scan.
--
--   * Invoice arithmetic is owned by the database (recalc_invoice), including
--     when a discount changes, so the figures cannot drift from the line items.
-- ============================================================================


-- ============================================================================
-- 0. PREFLIGHT AND EXTENSIONS
-- ============================================================================

-- Detect a half-applied schema from an earlier, interrupted run. If ANY of the
-- anchor tables exist but not all of them, something was left inconsistent and
-- CREATE TABLE IF NOT EXISTS would silently preserve the broken half. An
-- entirely empty database is the normal first-run case and is not an error.
DO $$
DECLARE
  v_present  TEXT[];
  v_expected CONSTANT TEXT[] := ARRAY[
    'users', 'patients', 'visits', 'vitals', 'consultations', 'lab_requests',
    'prescriptions', 'invoices', 'payments', 'audit_logs'
  ];
BEGIN
  SELECT array_agg(e ORDER BY e)
    INTO v_present
    FROM unnest(v_expected) AS e
   WHERE to_regclass('public.' || quote_ident(e)) IS NOT NULL;

  IF v_present IS NOT NULL AND cardinality(v_present) < cardinality(v_expected) THEN
    RAISE EXCEPTION
      'FatClinic schema: partially applied. Found % of % anchor tables (%). '
      'Refusing to continue, because CREATE TABLE IF NOT EXISTS would keep the '
      'inconsistent half. Inspect the database, or drop these tables and re-run.',
      cardinality(v_present), cardinality(v_expected), v_present;
  END IF;
END $$;


-- ============================================================================
-- 1. SCHEMA-LEVEL DEFAULTS
-- ============================================================================

-- Everything below is written unqualified, so pin the search path rather than
-- trusting whatever the connecting client happened to send.
SET search_path = public;


-- ============================================================================
-- 2. IDENTITY, ACCESS CONTROL AND REFERENCE DATA
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Wards. `code` is the stable identifier used by visits.ward; `name` is for
-- display only and may be reworded without touching clinical records.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS wards (
  code        TEXT PRIMARY KEY,
  name        TEXT NOT NULL UNIQUE,
  capacity    INTEGER NOT NULL DEFAULT 0 CHECK (capacity >= 0),
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- Nested access-control tree. A grant on a parent key implies every descendant,
-- so revoking one leaf leaves its siblings intact.
-- Mirrors src/services/permissions.ts.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS permission_nodes (
  key         TEXT PRIMARY KEY,                       -- 'LABORATORY.HEMATOLOGY.PROCESS'
  parent_key  TEXT REFERENCES permission_nodes(key) ON DELETE CASCADE,
  label       TEXT NOT NULL,
  depth       INTEGER NOT NULL CHECK (depth BETWEEN 1 AND 4),
  -- Each dot-separated segment is an upper-case identifier. Underscores are
  -- allowed because existing keys use them: LABORATORY.CHEMICAL_PATHOLOGY.
  CONSTRAINT valid_permission_key
    CHECK (key ~ '^[A-Z][A-Z0-9_]*(\.[A-Z][A-Z0-9_]*)*$')
);

-- ----------------------------------------------------------------------------
-- Granular custom roles. role_permissions is FK-bound to permission_nodes, so
-- only keys that exist in the hierarchy can ever be granted.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS custom_roles (
  id           TEXT PRIMARY KEY,                      -- 'ROLE-...'
  name         TEXT NOT NULL UNIQUE,
  description  TEXT NOT NULL DEFAULT '',
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by   TEXT,                                  -- FK added below (cycle-safe)
  updated_by   TEXT
);

CREATE TABLE IF NOT EXISTS role_permissions (
  role_id        TEXT NOT NULL REFERENCES custom_roles(id) ON DELETE CASCADE,
  permission_key TEXT NOT NULL REFERENCES permission_nodes(key) ON DELETE CASCADE,
  granted_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  granted_by     TEXT,
  PRIMARY KEY (role_id, permission_key)
);

-- ----------------------------------------------------------------------------
-- Staff accounts. Database-controlled: there is no self-registration path.
--
--   pin                  4-digit workstation screen-lock PIN. NOT a login
--                        credential and NOT a secret - it only gates the screen
--                        on a shared ward terminal.
--   auth_user_id         Supabase Auth user this profile signs in as.
--   must_change_password Advisory flag for the sign-in UI.
--   allow_password_reset_email Whether this person may recover their own
--                        password by email ("Forgot your password?"), without
--                        phoning an administrator. FALSE for everybody by
--                        default, including every administrator, so nobody gets
--                        self-service by accident. Enforced server-side by the
--                        staff-accounts Edge Function, which sends the link only
--                        to an active profile with this set AND a linked
--                        account; the column is the grant, not the enforcement.
--
--                        DATABASE-SET, and deliberately not editable in the app.
--                        Granted with
--                          npm run staff:self-reset -- --grant USR-003
--                        and read back by the admin staff list, which shows who
--                        holds it. Two reasons it is not a screen: it is a
--                        permission about an account the holder cannot currently
--                        sign in to, and the sync layer omits this column from
--                        every write the browser makes - so a stale local copy
--                        cannot grant it, revoke it, or preserve it by accident.
--                        Only the privileged key can, which is what that command
--                        holds. must_change_password is server-set the same way.
--
-- There is intentionally no password column: passwords belong to Supabase Auth.
-- See section 12 for how the two are linked.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS users (
  id                   TEXT PRIMARY KEY,              -- 'USR-001'
  name                 TEXT NOT NULL,
  email                TEXT NOT NULL,
  role                 TEXT NOT NULL CHECK (role IN (
                         'ADMINISTRATOR','PHYSICIAN','NURSE','LAB_SCIENTIST',
                         'PHARMACIST','RADIOLOGIST','PHYSIOTHERAPIST',
                         'FRONT_DESK','BILLING_OFFICER')),
  department           TEXT NOT NULL DEFAULT '',
  avatar               TEXT NOT NULL DEFAULT '',
  pin                  TEXT NOT NULL DEFAULT '1234' CHECK (pin ~ '^[0-9]{4}$'),
  custom_role_id       TEXT REFERENCES custom_roles(id) ON DELETE SET NULL,
  must_change_password BOOLEAN NOT NULL DEFAULT FALSE,
  allow_password_reset_email BOOLEAN NOT NULL DEFAULT FALSE,
  active               BOOLEAN NOT NULL DEFAULT TRUE,
  auth_user_id         UUID,
  created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Case-insensitive uniqueness: staff sign in with whatever case they type.
CREATE UNIQUE INDEX IF NOT EXISTS uq_users_email_lower ON users (lower(email));


-- ============================================================================
-- 3. PATIENTS AND CLINICAL CARE
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Patients. `age` is denormalised alongside `dob` because the front desk
-- registers walk-ins faster than a trigger round-trip; treat `dob` as truth and
-- recompute age on read if the two ever disagree.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS patients (
  id                TEXT PRIMARY KEY,                 -- hospital number 'FC-2026-00101'
  first_name        TEXT NOT NULL,
  middle_name       TEXT,
  last_name         TEXT NOT NULL,
  dob               DATE NOT NULL,
  age               INTEGER NOT NULL CHECK (age BETWEEN 0 AND 130),
  sex               TEXT NOT NULL CHECK (sex IN ('Male','Female','Other')),
  phone             TEXT NOT NULL,
  email             TEXT,
  address           TEXT NOT NULL DEFAULT '',
  next_of_kin       TEXT NOT NULL DEFAULT '',
  emergency_contact TEXT NOT NULL DEFAULT '',
  occupation        TEXT,
  blood_group       TEXT,
  genotype          TEXT,
  allergies         TEXT[] NOT NULL DEFAULT '{}',
  alerts            TEXT[] NOT NULL DEFAULT '{}',
  registered_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- Visits / encounters. Ward admission lives here.
-- `ward` holds a wards.code value.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS visits (
  id                     TEXT PRIMARY KEY,            -- 'VIS-2026-001'
  patient_id             TEXT NOT NULL REFERENCES patients(id) ON DELETE CASCADE,
  visit_date             DATE NOT NULL,
  visit_time             TEXT NOT NULL DEFAULT '00:00',
  visit_type             TEXT NOT NULL CHECK (visit_type IN ('New Visit','Follow-up','Emergency','Routine')),
  -- The exact priced catalogue label chosen at Front Desk, e.g.
  -- 'New patient registration - Medical'. `visit_type` remains the clinical
  -- classification every workflow understands.
  visit_type_name        TEXT,
  -- Front Desk sign-in stamp, set only at Patient Register → New Visit (or
  -- when Front Desk confirms a scheduled/registered visit in place). NULL
  -- means the visit exists on paper — a doctor-scheduled follow-up, or a
  -- legacy initial-registration visit — but has not been confirmed, and no
  -- clinical stage may attend to it until it is stamped.
  front_desk_confirmed_at TIMESTAMPTZ,
  front_desk_confirmed_by TEXT,
  status                 TEXT NOT NULL CHECK (status IN (
                           'Awaiting Vitals','With Nurse','Awaiting Physician','With Doctor',
                           'In Consultation','Awaiting Lab','Awaiting Pharmacy','Awaiting Payment',
                           'Admitted','Treated','Discharged','Completed')),
  attending_physician_id TEXT REFERENCES users(id) ON DELETE SET NULL,
  attending_nurse_id     TEXT REFERENCES users(id) ON DELETE SET NULL,
  reason_for_visit       TEXT,
  notes                  TEXT,
  ward                   TEXT REFERENCES wards(code) ON DELETE SET NULL,
  admitted_at            TIMESTAMPTZ,
  admitted_by            TEXT,
  discharged_at          TIMESTAMPTZ,
  created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
  -- An admission must name a ward; a discharge must clear it.
  CONSTRAINT admitted_requires_ward
    CHECK (status <> 'Admitted' OR ward IS NOT NULL)
);

-- Existing installs: CREATE TABLE IF NOT EXISTS will not add a new column, so
-- the visit-type label is added explicitly. It is nullable, which keeps every
-- historical visit valid.
ALTER TABLE public.visits ADD COLUMN IF NOT EXISTS visit_type_name TEXT;
ALTER TABLE public.visits ADD COLUMN IF NOT EXISTS front_desk_confirmed_at TIMESTAMPTZ;
ALTER TABLE public.visits ADD COLUMN IF NOT EXISTS front_desk_confirmed_by TEXT;

-- ----------------------------------------------------------------------------
-- Vitals. Unit suffixes are deliberate: a naked `spo2` invites a mix-up between
-- percent and fraction. Ranges are wide enough for real clinical outliers.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS vitals (
  id                 TEXT PRIMARY KEY,
  visit_id           TEXT NOT NULL REFERENCES visits(id) ON DELETE CASCADE,
  patient_id         TEXT NOT NULL REFERENCES patients(id) ON DELETE CASCADE,
  recorded_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  nurse_id           TEXT REFERENCES users(id) ON DELETE SET NULL,
  nurse_name         TEXT NOT NULL DEFAULT '',
  temperature_c      NUMERIC(4,1) NOT NULL CHECK (temperature_c BETWEEN 25 AND 45),
  systolic_bp        INTEGER NOT NULL CHECK (systolic_bp BETWEEN 40 AND 300),
  diastolic_bp       INTEGER NOT NULL CHECK (diastolic_bp BETWEEN 20 AND 200),
  pulse_bpm          INTEGER NOT NULL CHECK (pulse_bpm BETWEEN 20 AND 250),
  respiratory_rate   INTEGER NOT NULL CHECK (respiratory_rate BETWEEN 4 AND 80),
  spo2_pct           INTEGER NOT NULL CHECK (spo2_pct BETWEEN 0 AND 100),
  weight_kg          NUMERIC(5,1) NOT NULL CHECK (weight_kg > 0),
  height_m           NUMERIC(4,2) NOT NULL CHECK (height_m > 0),
  bmi                NUMERIC(4,1) NOT NULL CHECK (bmi >= 0),
  bmi_category       TEXT NOT NULL CHECK (bmi_category IN (
                       'Underweight','Normal','Overweight',
                       'Obese Class I','Obese Class II','Obese Class III')),
  pain_score         INTEGER CHECK (pain_score BETWEEN 0 AND 10),
  nursing_notes      TEXT,
  nursing_care_plan  TEXT,
  nursing_procedures TEXT[] NOT NULL DEFAULT '{}',
  alerts             TEXT[] NOT NULL DEFAULT '{}',
  -- Diastolic must not exceed systolic.
  CONSTRAINT bp_ordering CHECK (diastolic_bp <= systolic_bp)
);

-- ----------------------------------------------------------------------------
-- Consultations. The examination is flattened into six columns (the front end
-- nests it); ICD-10 diagnoses live in clinical_diagnoses.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS consultations (
  id                          TEXT PRIMARY KEY,
  visit_id                    TEXT NOT NULL REFERENCES visits(id) ON DELETE CASCADE,
  patient_id                  TEXT NOT NULL REFERENCES patients(id) ON DELETE CASCADE,
  physician_id                TEXT REFERENCES users(id) ON DELETE SET NULL,
  physician_name              TEXT NOT NULL DEFAULT '',
  consultation_date           TIMESTAMPTZ NOT NULL DEFAULT now(),
  presenting_complaint        TEXT NOT NULL DEFAULT '',
  history_presenting_complaint TEXT NOT NULL DEFAULT '',
  past_medical_history        TEXT NOT NULL DEFAULT '',
  surgical_history            TEXT NOT NULL DEFAULT '',
  drug_history                TEXT NOT NULL DEFAULT '',
  family_history              TEXT NOT NULL DEFAULT '',
  social_history              TEXT NOT NULL DEFAULT '',
  allergy_history             TEXT NOT NULL DEFAULT '',
  exam_general                TEXT NOT NULL DEFAULT '',
  exam_cardiovascular         TEXT NOT NULL DEFAULT '',
  exam_respiratory            TEXT NOT NULL DEFAULT '',
  exam_abdomen                TEXT NOT NULL DEFAULT '',
  exam_neurological           TEXT NOT NULL DEFAULT '',
  exam_musculoskeletal        TEXT NOT NULL DEFAULT '',
  exam_other                  TEXT NOT NULL DEFAULT '',
  clinical_findings           TEXT NOT NULL DEFAULT '',
  assessment                  TEXT NOT NULL DEFAULT '',
  plan                        TEXT NOT NULL DEFAULT '',
  follow_up_date              DATE,
  clinical_notes              TEXT NOT NULL DEFAULT '',
  created_at                  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at                  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS clinical_diagnoses (
  id              TEXT PRIMARY KEY,
  consultation_id TEXT NOT NULL REFERENCES consultations(id) ON DELETE CASCADE,
  code            TEXT NOT NULL,                      -- ICD-10, e.g. 'B50.9'
  description     TEXT NOT NULL,
  diag_type       TEXT NOT NULL CHECK (diag_type IN ('Primary','Secondary'))
);


-- ============================================================================
-- 4. LABORATORY
-- ============================================================================

-- Catalogue: 5 departments, priced.
CREATE TABLE IF NOT EXISTS lab_investigations (
  id              TEXT PRIMARY KEY,                   -- 'LAB-HEM-01'
  code            TEXT NOT NULL UNIQUE,
  name            TEXT NOT NULL,
  category        TEXT NOT NULL CHECK (category IN (
                    'HEMATOLOGY','MICROBIOLOGY','CHEMICAL_PATHOLOGY',
                    'HISTOPATHOLOGY','MOLECULAR')),
  price           NUMERIC(12,2) NOT NULL CHECK (price >= 0),
  sample_type     TEXT NOT NULL DEFAULT '',
  turnaround_time TEXT NOT NULL DEFAULT '',
  description     TEXT,
  active          BOOLEAN NOT NULL DEFAULT TRUE,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- One row per analyte that can be reported on an investigation: the panel.
--
-- A Full Blood Count is not one result, it is sixteen (haemoglobin, the red-cell
-- indices, the white-cell differential, the platelet count, a morphology note).
-- This table is that list, and `lab_results` below is where a value is recorded
-- against one of these rows. The result-entry screen renders one line per row
-- here, which is why an investigation whose panel is empty can only offer a
-- single free-text box: there is nothing else to render.
--
-- Panels are part of the catalogue and are seeded in section 15, not edited from
-- a screen. A panel is clinical content - the analytes a test reports and the
-- range each is judged against - so it belongs to the same place as the test
-- itself rather than to whoever is signed in.
CREATE TABLE IF NOT EXISTS lab_parameters (
  id               TEXT PRIMARY KEY,
  investigation_id TEXT NOT NULL REFERENCES lab_investigations(id) ON DELETE CASCADE,
  name             TEXT NOT NULL,
  unit             TEXT NOT NULL DEFAULT '',
  -- The range as it is printed on the report. Free text, because it is prose for
  -- a non-numeric analyte ("None Seen") and sex-specific text for a numeric one.
  reference_range  TEXT NOT NULL DEFAULT '',
  -- The numeric bounds the printed range abbreviates, which is what a result is
  -- compared against to decide Normal / Low / High.
  --
  -- Stored beside `reference_range` rather than parsed out of it because the
  -- printed range cannot be parsed reliably: "< 200", "> 40 (Male) / > 50
  -- (Female)" and "Not detected" are three different shapes and a miss would
  -- either leave every value unflagged or flag a normal result. NULL on a side
  -- that is unbounded, and both NULL when no interval applies (a PCR cycle
  -- threshold, a morphology note), which the screen reads as "no automatic
  -- judgement available" instead of silently calling it normal.
  --
  -- Held to the printed range by scripts/check-lab-catalogue.mjs: a numeric
  -- parameter whose range reads "a - b", "< b" or "> a" must carry those bounds,
  -- and one whose range is prose must carry none.
  ref_low          NUMERIC,
  ref_high         NUMERIC,
  -- Position within the panel. A report that lists its analytes in whatever order
  -- the database happened to return is not a report a clinician can read off
  -- quickly, and the order was previously undefined: no ORDER BY anywhere on the
  -- way from Postgres to the screen.
  sort_order       INTEGER NOT NULL DEFAULT 100,
  result_type      TEXT NOT NULL CHECK (result_type IN ('numeric','text','select','reactive')),
  -- For a 'select' or 'reactive' parameter, the values offered as a dropdown
  -- rather than typed as free text: a species list, a Bethesda category, an
  -- S/I/R verdict. The FIRST entry is the normal or negative one, because that
  -- is what the screen compares the rest against to decide the flag; a list that
  -- starts with a positive result would report every normal specimen abnormal.
  options          TEXT[] NOT NULL DEFAULT '{}'
);

-- One request per physician order; the individual tests are lab_test_orders.
CREATE TABLE IF NOT EXISTS lab_requests (
  id                  TEXT PRIMARY KEY,
  visit_id            TEXT NOT NULL REFERENCES visits(id) ON DELETE CASCADE,
  patient_id          TEXT NOT NULL REFERENCES patients(id) ON DELETE CASCADE,
  physician_id        TEXT REFERENCES users(id) ON DELETE SET NULL,
  physician_name      TEXT NOT NULL DEFAULT '',
  requested_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  priority            TEXT NOT NULL CHECK (priority IN ('Routine','Urgent','STAT')),
  clinical_indication TEXT,
  payment_status      TEXT NOT NULL DEFAULT 'Unpaid' CHECK (payment_status IN ('Unpaid','Paid')),
  total_price         NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (total_price >= 0),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS lab_test_orders (
  id                TEXT PRIMARY KEY,
  request_id        TEXT NOT NULL REFERENCES lab_requests(id) ON DELETE CASCADE,
  test_definition_id TEXT REFERENCES lab_investigations(id) ON DELETE SET NULL,
  test_name         TEXT NOT NULL,
  category          TEXT NOT NULL CHECK (category IN (
                      'HEMATOLOGY','MICROBIOLOGY','CHEMICAL_PATHOLOGY',
                      'HISTOPATHOLOGY','MOLECULAR')),
  price             NUMERIC(12,2) NOT NULL CHECK (price >= 0),
  sample_type       TEXT NOT NULL DEFAULT '',
  status            TEXT NOT NULL CHECK (status IN (
                      'Requested','Paid','Sample Collected','Processing',
                      'Result Entered','Verified','Released')),
  collected_at      TIMESTAMPTZ,
  scientist_id      TEXT REFERENCES users(id) ON DELETE SET NULL,
  scientist_name    TEXT,
  verified_by       TEXT,
  released_at       TIMESTAMPTZ,
  comments          TEXT,
  critical_alert    BOOLEAN NOT NULL DEFAULT FALSE,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS lab_results (
  id              TEXT PRIMARY KEY,
  test_order_id   TEXT NOT NULL REFERENCES lab_test_orders(id) ON DELETE CASCADE,
  parameter_id    TEXT NOT NULL,
  parameter_name  TEXT NOT NULL,
  value           TEXT NOT NULL DEFAULT '',
  unit            TEXT NOT NULL DEFAULT '',
  reference_range TEXT NOT NULL DEFAULT '',
  flag            TEXT NOT NULL CHECK (flag IN ('Normal','Low','High','Critical','Abnormal'))
);


-- ============================================================================
-- 5. PHARMACY
-- ============================================================================

CREATE TABLE IF NOT EXISTS medications (
  id               TEXT PRIMARY KEY,                  -- 'MED-001'
  name             TEXT NOT NULL,
  generic_name     TEXT NOT NULL,
  category         TEXT NOT NULL DEFAULT '',
  dosage_form      TEXT NOT NULL DEFAULT '',
  strength         TEXT NOT NULL DEFAULT '',
  unit_price       NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0),
  current_stock    INTEGER NOT NULL DEFAULT 0 CHECK (current_stock >= 0),
  min_stock_alert  INTEGER NOT NULL DEFAULT 0 CHECK (min_stock_alert >= 0),
  dispensing_unit  TEXT NOT NULL DEFAULT '',
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS prescriptions (
  id             TEXT PRIMARY KEY,
  visit_id       TEXT NOT NULL REFERENCES visits(id) ON DELETE CASCADE,
  patient_id     TEXT NOT NULL REFERENCES patients(id) ON DELETE CASCADE,
  physician_id   TEXT REFERENCES users(id) ON DELETE SET NULL,
  physician_name TEXT NOT NULL DEFAULT '',
  prescribed_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  status         TEXT NOT NULL CHECK (status IN ('Pending','Partially Dispensed','Completed','Cancelled')),
  total_price    NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (total_price >= 0),
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- dispensed_at was missing from the original schema even though the application
-- tracks it; without it, "when was this last dispensed?" is unanswerable.
CREATE TABLE IF NOT EXISTS prescription_items (
  id                  TEXT PRIMARY KEY,
  prescription_id     TEXT NOT NULL REFERENCES prescriptions(id) ON DELETE CASCADE,
  medication_id       TEXT REFERENCES medications(id) ON DELETE SET NULL,
  medication_name     TEXT NOT NULL,
  dosage              TEXT NOT NULL DEFAULT '',
  route               TEXT NOT NULL DEFAULT '',
  frequency           TEXT NOT NULL DEFAULT '',
  duration            TEXT NOT NULL DEFAULT '',
  quantity_prescribed INTEGER NOT NULL CHECK (quantity_prescribed > 0),
  quantity_dispensed  INTEGER NOT NULL DEFAULT 0 CHECK (quantity_dispensed >= 0),
  unit_price          NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0),
  total_price         NUMERIC(12,2) NOT NULL CHECK (total_price >= 0),
  instructions        TEXT NOT NULL DEFAULT '',
  dispense_status     TEXT NOT NULL CHECK (dispense_status IN ('Pending','Dispensed','Partially Dispensed','Out of Stock')),
  pharmacist_notes    TEXT,
  dispensed_at        TIMESTAMPTZ,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  -- You can never dispense more than was prescribed.
  CONSTRAINT dispensed_within_prescribed
    CHECK (quantity_dispensed <= quantity_prescribed)
);


-- ============================================================================
-- 6. BILLING
-- ============================================================================

CREATE TABLE IF NOT EXISTS service_prices (
  id             TEXT PRIMARY KEY,
  name           TEXT NOT NULL,
  category       TEXT NOT NULL CHECK (category IN (
                   'Consultation','Laboratory','Pharmacy','Nursing','Procedure','Other')),
  price          NUMERIC(12,2) NOT NULL CHECK (price >= 0),
  active         BOOLEAN NOT NULL DEFAULT TRUE,
  effective_date DATE NOT NULL DEFAULT CURRENT_DATE,
  -- Visit types are service prices, so they inherit one catalogue, one sync
  -- path and one Admin editor. The flag is what makes a row appear on Front
  -- Desk's Patient Register -> New Visit screen.
  is_visit_type  BOOLEAN NOT NULL DEFAULT FALSE,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.service_prices ADD COLUMN IF NOT EXISTS is_visit_type BOOLEAN NOT NULL DEFAULT FALSE;

-- One invoice per visit is expected of the application, not enforced by a
-- constraint: a unique index on visit_id would make an unsynced browser that
-- creates a second invoice hard-fail, and a clinical record should not lose a
-- billing row to a constraint violation. The money columns are maintained by
-- recalc_invoice(); write `discount` and the line items, and let the database do
-- the arithmetic.
CREATE TABLE IF NOT EXISTS invoices (
  id                 TEXT PRIMARY KEY,               -- 'FC-INV-2026-001'
  visit_id           TEXT NOT NULL REFERENCES visits(id) ON DELETE CASCADE,
  patient_id         TEXT NOT NULL REFERENCES patients(id) ON DELETE CASCADE,
  invoice_date       DATE NOT NULL DEFAULT CURRENT_DATE,
  subtotal           NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
  discount           NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (discount >= 0),
  total              NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (total >= 0),
  paid_amount        NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (paid_amount >= 0),
  balance            NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (balance >= 0),
  payment_status     TEXT NOT NULL DEFAULT 'Unpaid'
                       CHECK (payment_status IN ('Unpaid','Partially Paid','Paid','Refunded')),
  require_prepayment BOOLEAN NOT NULL DEFAULT FALSE,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS invoice_items (
  id               TEXT PRIMARY KEY,
  invoice_id       TEXT NOT NULL REFERENCES invoices(id) ON DELETE CASCADE,
  service_category TEXT NOT NULL CHECK (service_category IN (
                     'Consultation','Laboratory','Pharmacy','Nursing','Procedure','Other')),
  description      TEXT NOT NULL,
  quantity         INTEGER NOT NULL CHECK (quantity > 0),
  unit_price       NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0),
  total_price      NUMERIC(12,2) NOT NULL CHECK (total_price >= 0),
  reference_id     TEXT,                             -- source order/test id
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Payments are a receipt trail: append-only, never edited or removed.
CREATE TABLE IF NOT EXISTS payments (
  id                    TEXT PRIMARY KEY,           -- 'PMT-...'
  invoice_id            TEXT NOT NULL REFERENCES invoices(id) ON DELETE CASCADE,
  receipt_number        TEXT NOT NULL UNIQUE,       -- 'RCP-2026-1001'
  paid_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
  amount                NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  payment_method        TEXT NOT NULL CHECK (payment_method IN ('Cash','Transfer','POS','Card','Insurance')),
  received_by           TEXT NOT NULL DEFAULT '',
  bank_name             TEXT,
  transaction_reference TEXT,
  created_at            TIMESTAMPTZ NOT NULL DEFAULT now()
);


-- ============================================================================
-- 7. RADIOLOGY AND PHYSIOTHERAPY
-- ============================================================================

CREATE TABLE IF NOT EXISTS radiology_orders (
  id                 TEXT PRIMARY KEY,
  visit_id           TEXT NOT NULL REFERENCES visits(id) ON DELETE CASCADE,
  patient_id         TEXT NOT NULL REFERENCES patients(id) ON DELETE CASCADE,
  ordered_by         TEXT NOT NULL DEFAULT '',
  ordered_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  modality           TEXT NOT NULL CHECK (modality IN ('X-Ray','Ultrasound','CT Scan','MRI','Echocardiogram')),
  investigation_name TEXT NOT NULL,
  clinical_notes     TEXT,
  findings           TEXT,
  impression         TEXT,
  reported_by        TEXT,
  reported_at        TIMESTAMPTZ,
  film_size          TEXT,
  contrast_used      BOOLEAN NOT NULL DEFAULT FALSE,
  price              NUMERIC(12,2) NOT NULL CHECK (price >= 0),
  status             TEXT NOT NULL CHECK (status IN ('Requested','Completed','Report Ready')),
  invoice_id         TEXT REFERENCES invoices(id) ON DELETE SET NULL,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS physiotherapy_orders (
  id                  TEXT PRIMARY KEY,
  visit_id            TEXT NOT NULL REFERENCES visits(id) ON DELETE CASCADE,
  patient_id          TEXT NOT NULL REFERENCES patients(id) ON DELETE CASCADE,
  ordered_by          TEXT NOT NULL DEFAULT '',
  ordered_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  service_name        TEXT NOT NULL,
  category            TEXT CHECK (category IN ('Musculoskeletal','Neurological','Sports','Pediatric','General')),
  sessions            INTEGER NOT NULL CHECK (sessions > 0),
  sessions_completed  INTEGER NOT NULL DEFAULT 0 CHECK (sessions_completed >= 0),
  progress_notes      TEXT,
  treated_by          TEXT,
  last_session_date   DATE,
  price               NUMERIC(12,2) NOT NULL CHECK (price >= 0),
  clinical_indication TEXT,
  status              TEXT NOT NULL CHECK (status IN ('Requested','In Progress','Completed')),
  invoice_id          TEXT REFERENCES invoices(id) ON DELETE SET NULL,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT sessions_completed_within_total
    CHECK (sessions_completed <= sessions)
);


-- ============================================================================
-- 8. CONSUMABLES
-- ============================================================================

CREATE TABLE IF NOT EXISTS clinical_consumables (
  id              TEXT PRIMARY KEY,                   -- 'CSM-001'
  name            TEXT NOT NULL,
  category        TEXT NOT NULL CHECK (category IN (
                    'Nursing','Consultation','Surgical','Emergency','Radiology',
                    'Physiotherapy','Laboratory','Pharmacy','General')),
  unit            TEXT NOT NULL DEFAULT '',
  current_stock   INTEGER NOT NULL DEFAULT 0 CHECK (current_stock >= 0),
  min_alert_level INTEGER NOT NULL DEFAULT 0 CHECK (min_alert_level >= 0),
  unit_price      NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0),
  cost_price      NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (cost_price >= 0),
  last_updated    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS consumable_requests (
  id                 TEXT PRIMARY KEY,
  consumable_id       TEXT REFERENCES clinical_consumables(id) ON DELETE SET NULL,
  consumable_name     TEXT NOT NULL,
  section             TEXT NOT NULL DEFAULT 'General',
  quantity_requested  INTEGER NOT NULL CHECK (quantity_requested > 0),
  requested_by        TEXT NOT NULL DEFAULT '',
  requested_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  status              TEXT NOT NULL CHECK (status IN ('Pending','Approved','Dispatched')),
  urgency             TEXT NOT NULL CHECK (urgency IN ('Routine','Urgent')),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS consumable_usage (
  id               TEXT PRIMARY KEY,
  consumable_id    TEXT REFERENCES clinical_consumables(id) ON DELETE SET NULL,
  consumable_name  TEXT NOT NULL,
  section          TEXT NOT NULL DEFAULT 'General',
  quantity_used    INTEGER NOT NULL CHECK (quantity_used > 0),
  unit_price       NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0),
  total_charge     NUMERIC(12,2) NOT NULL CHECK (total_charge >= 0),
  used_by          TEXT NOT NULL DEFAULT '',
  used_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  patient_id       TEXT REFERENCES patients(id) ON DELETE SET NULL,
  visit_id         TEXT REFERENCES visits(id) ON DELETE SET NULL,
  invoice_id       TEXT REFERENCES invoices(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS medication_requests (
  id                 TEXT PRIMARY KEY,
  medication_id      TEXT REFERENCES medications(id) ON DELETE SET NULL,
  medication_name    TEXT NOT NULL,
  quantity_requested INTEGER NOT NULL CHECK (quantity_requested > 0),
  requested_by       TEXT NOT NULL DEFAULT '',
  requested_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  status             TEXT NOT NULL CHECK (status IN ('Pending','Approved','Dispatched')),
  urgency            TEXT NOT NULL CHECK (urgency IN ('Routine','Urgent')),
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);


-- ============================================================================
-- 9. AUDIT TRAIL, SETTINGS, BOOKINGS AND BENCH STOCK
-- ============================================================================

-- Append-only. `logged_at` is the audit timestamp; the front end calls it
-- `timestamp`, which the row mapper translates.
--
-- The foreign keys are ON DELETE RESTRICT by deliberate choice: an audit trail
-- is a record of who did what, and silently rewriting or deleting that history
-- means a clinician or a patient can be made to vanish from the record along
-- with everything they touched. A chosen audit log shares the fate of the row
-- it records, so deleting a clinician or patient with audit history is refused
-- outright. Staff are deactivated rather than deleted, which keeps the
-- accounting intact. The delete key in the UI opens for profiles with no audit
-- rows, and the SQL error texts to the operator rather than to silent data
-- loss.
CREATE TABLE IF NOT EXISTS audit_logs (
  id           TEXT PRIMARY KEY,
  logged_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  user_id      TEXT REFERENCES users(id) ON DELETE RESTRICT,
  user_name    TEXT NOT NULL DEFAULT '',
  user_role    TEXT NOT NULL DEFAULT '',
  patient_id   TEXT REFERENCES patients(id) ON DELETE RESTRICT,
  patient_name TEXT,
  action       TEXT NOT NULL,
  category     TEXT NOT NULL CHECK (category IN ('PATIENT','CLINICAL','LABORATORY','PHARMACY','BILLING','ADMIN')),
  details      TEXT NOT NULL DEFAULT '',
  metadata     JSONB NOT NULL DEFAULT '{}'
);

-- Bring an existing database up to the declared behaviour. CREATE TABLE IF NOT
-- EXISTS leaves a table that already exists untouched, so a database created
-- under the older ON DELETE SET NULL would keep that clause forever and this
-- file would quietly stop describing it. So each of the two constraints is
-- re-created as RESTRICT unless it already is; a fresh database is a no-op.
DO $$
DECLARE
  v_row record;
BEGIN
  FOR v_row IN
    SELECT conname
      FROM pg_constraint
     WHERE conrelid = 'audit_logs'::regclass
       AND contype = 'f'
       AND confdeltype <> 'r'
       AND conname IN ('audit_logs_user_id_fkey', 'audit_logs_patient_id_fkey')
  LOOP
    EXECUTE format('ALTER TABLE audit_logs DROP CONSTRAINT %I', v_row.conname);
  END LOOP;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'audit_logs'::regclass AND contype = 'f'
       AND conname = 'audit_logs_user_id_fkey'
  ) THEN
    ALTER TABLE audit_logs ADD CONSTRAINT audit_logs_user_id_fkey
      FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE RESTRICT;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'audit_logs'::regclass AND contype = 'f'
       AND conname = 'audit_logs_patient_id_fkey'
  ) THEN
    ALTER TABLE audit_logs ADD CONSTRAINT audit_logs_patient_id_fkey
      FOREIGN KEY (patient_id) REFERENCES patients(id) ON DELETE RESTRICT;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS online_bookings (
  id                     TEXT PRIMARY KEY,
  patient_code           TEXT NOT NULL UNIQUE,       -- 'REG-7821'
  first_name             TEXT NOT NULL,
  middle_name            TEXT,
  last_name              TEXT NOT NULL,
  dob                    DATE NOT NULL,
  age                    INTEGER NOT NULL CHECK (age BETWEEN 0 AND 130),
  sex                    TEXT NOT NULL CHECK (sex IN ('Male','Female','Other')),
  phone                  TEXT NOT NULL,
  email                  TEXT,
  address                TEXT NOT NULL DEFAULT '',
  reason_for_appointment TEXT NOT NULL DEFAULT '',
  preferred_date         DATE NOT NULL,
  preferred_time         TEXT NOT NULL DEFAULT '',
  booked_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
  status                 TEXT NOT NULL CHECK (status IN ('Pending Arrival','Completed','Cancelled')),
  created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at             TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS lab_stock_items (
  id              TEXT PRIMARY KEY,
  name            TEXT NOT NULL,
  category        TEXT NOT NULL CHECK (category IN ('Reagents','Consumables','Tubes','Kits','Stains')),
  current_stock   INTEGER NOT NULL DEFAULT 0 CHECK (current_stock >= 0),
  unit            TEXT NOT NULL DEFAULT '',
  unit_cost       NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (unit_cost >= 0),
  min_alert_level INTEGER NOT NULL DEFAULT 0 CHECK (min_alert_level >= 0),
  last_used_at    TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS lab_stock_requests (
  id                 TEXT PRIMARY KEY,
  item_id            TEXT REFERENCES lab_stock_items(id) ON DELETE SET NULL,
  item_name          TEXT NOT NULL,
  quantity_requested INTEGER NOT NULL CHECK (quantity_requested > 0),
  requested_by       TEXT NOT NULL DEFAULT '',
  requested_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  status             TEXT NOT NULL CHECK (status IN ('Pending','Approved','Dispatched')),
  urgency            TEXT NOT NULL CHECK (urgency IN ('Routine','Urgent')),
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Single-row tables: id is pinned to 1 by a CHECK.
CREATE TABLE IF NOT EXISTS system_settings (
  id                         INTEGER PRIMARY KEY CHECK (id = 1),
  hospital_name              TEXT NOT NULL DEFAULT 'Solace Medicare Consult',
  tagline                    TEXT NOT NULL DEFAULT '',
  address                    TEXT NOT NULL DEFAULT '',
  phone                      TEXT NOT NULL DEFAULT '',
  email                      TEXT NOT NULL DEFAULT '',
  currency                   TEXT NOT NULL DEFAULT '₦',
  currency_code              TEXT NOT NULL DEFAULT 'NGN',
  invoice_prefix             TEXT NOT NULL DEFAULT 'FC-INV',
  patient_prefix             TEXT NOT NULL DEFAULT 'FC',
  inactivity_timeout_minutes INTEGER NOT NULL DEFAULT 5 CHECK (inactivity_timeout_minutes > 0),
  updated_at                 TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS receipt_settings (
  id                    INTEGER PRIMARY KEY CHECK (id = 1),
  hospital_name         TEXT NOT NULL DEFAULT '',
  tagline               TEXT NOT NULL DEFAULT '',
  address               TEXT NOT NULL DEFAULT '',
  phone                 TEXT NOT NULL DEFAULT '',
  email                 TEXT NOT NULL DEFAULT '',
  footer_message        TEXT NOT NULL DEFAULT '',
  terms_line            TEXT NOT NULL DEFAULT '',
  receipt_prefix        TEXT NOT NULL DEFAULT 'RCP' CHECK (receipt_prefix ~ '^[A-Z]{1,6}$'),
  show_receipt_count    BOOLEAN NOT NULL DEFAULT TRUE,
  show_payment_method   BOOLEAN NOT NULL DEFAULT TRUE,
  show_received_by      BOOLEAN NOT NULL DEFAULT TRUE,
  show_bank_details     BOOLEAN NOT NULL DEFAULT TRUE,
  show_invoice_position BOOLEAN NOT NULL DEFAULT TRUE,
  show_thank_you        BOOLEAN NOT NULL DEFAULT TRUE,
  updated_at            TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Cycle-safe foreign keys, added after every table exists.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'fk_custom_roles_created_by') THEN
    ALTER TABLE custom_roles ADD CONSTRAINT fk_custom_roles_created_by
      FOREIGN KEY (created_by) REFERENCES users(id) ON DELETE SET NULL;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'fk_custom_roles_updated_by') THEN
    ALTER TABLE custom_roles ADD CONSTRAINT fk_custom_roles_updated_by
      FOREIGN KEY (updated_by) REFERENCES users(id) ON DELETE SET NULL;
  END IF;
END $$;


-- ============================================================================
-- 10. INDEXES
-- ============================================================================
-- Covers the columns the dashboards actually filter and sort on, plus every
-- foreign key (PostgreSQL creates none for you).
-- ============================================================================

-- Identity
CREATE INDEX IF NOT EXISTS idx_perm_nodes_parent        ON permission_nodes(parent_key);
CREATE INDEX IF NOT EXISTS idx_role_permissions_key     ON role_permissions(permission_key);
CREATE INDEX IF NOT EXISTS idx_role_permissions_granted ON role_permissions(granted_by);
CREATE INDEX IF NOT EXISTS idx_custom_roles_created_by  ON custom_roles(created_by);
CREATE INDEX IF NOT EXISTS idx_users_role               ON users(role);
CREATE INDEX IF NOT EXISTS idx_users_active             ON users(active);
CREATE INDEX IF NOT EXISTS idx_users_custom_role        ON users(custom_role_id);
CREATE INDEX IF NOT EXISTS idx_users_auth_user          ON users(auth_user_id) WHERE auth_user_id IS NOT NULL;

-- Patients
CREATE INDEX IF NOT EXISTS idx_patients_name        ON patients(last_name, first_name);
CREATE INDEX IF NOT EXISTS idx_patients_phone       ON patients(phone);
CREATE INDEX IF NOT EXISTS idx_patients_registered  ON patients(registered_at DESC);

-- Visits
CREATE INDEX IF NOT EXISTS idx_visits_patient   ON visits(patient_id, visit_date DESC);
CREATE INDEX IF NOT EXISTS idx_visits_status    ON visits(status, visit_date DESC);
CREATE INDEX IF NOT EXISTS idx_visits_ward      ON visits(ward) WHERE status = 'Admitted';
CREATE INDEX IF NOT EXISTS idx_visits_created   ON visits(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_visits_physician ON visits(attending_physician_id);
CREATE INDEX IF NOT EXISTS idx_visits_nurse     ON visits(attending_nurse_id);

-- Vitals
CREATE INDEX IF NOT EXISTS idx_vitals_visit  ON vitals(visit_id);
CREATE INDEX IF NOT EXISTS idx_vitals_patient ON vitals(patient_id, recorded_at DESC);
CREATE INDEX IF NOT EXISTS idx_vitals_nurse  ON vitals(nurse_id);

-- Consultations
CREATE INDEX IF NOT EXISTS idx_consultations_patient   ON consultations(patient_id, consultation_date DESC);
CREATE INDEX IF NOT EXISTS idx_consultations_visit     ON consultations(visit_id);
CREATE INDEX IF NOT EXISTS idx_consultations_physician ON consultations(physician_id);
CREATE INDEX IF NOT EXISTS idx_diagnoses_consult       ON clinical_diagnoses(consultation_id);
CREATE INDEX IF NOT EXISTS idx_diagnoses_code          ON clinical_diagnoses(code);

-- Laboratory
CREATE INDEX IF NOT EXISTS idx_lab_inv_category      ON lab_investigations(category);
CREATE INDEX IF NOT EXISTS idx_lab_inv_active        ON lab_investigations(active);
CREATE INDEX IF NOT EXISTS idx_lab_params_invest     ON lab_parameters(investigation_id);
CREATE INDEX IF NOT EXISTS idx_lab_req_patient       ON lab_requests(patient_id);
CREATE INDEX IF NOT EXISTS idx_lab_req_visit         ON lab_requests(visit_id);
CREATE INDEX IF NOT EXISTS idx_lab_req_physician     ON lab_requests(physician_id);
CREATE INDEX IF NOT EXISTS idx_lab_orders_status    ON lab_test_orders(status, category);
CREATE INDEX IF NOT EXISTS idx_lab_orders_request   ON lab_test_orders(request_id);
CREATE INDEX IF NOT EXISTS idx_lab_orders_scientist ON lab_test_orders(scientist_id);
CREATE INDEX IF NOT EXISTS idx_lab_orders_critical  ON lab_test_orders(request_id) WHERE critical_alert;
CREATE INDEX IF NOT EXISTS idx_lab_results_order    ON lab_results(test_order_id);

-- Pharmacy
CREATE INDEX IF NOT EXISTS idx_meds_name     ON medications(name);
CREATE INDEX IF NOT EXISTS idx_rx_patient    ON prescriptions(patient_id);
CREATE INDEX IF NOT EXISTS idx_rx_visit      ON prescriptions(visit_id);
CREATE INDEX IF NOT EXISTS idx_rx_physician  ON prescriptions(physician_id);
CREATE INDEX IF NOT EXISTS idx_rx_items_rx   ON prescription_items(prescription_id);
CREATE INDEX IF NOT EXISTS idx_rx_items_med  ON prescription_items(medication_id);
CREATE INDEX IF NOT EXISTS idx_med_req_status ON medication_requests(status);
CREATE INDEX IF NOT EXISTS idx_med_req_med    ON medication_requests(medication_id);

-- Billing
CREATE INDEX IF NOT EXISTS idx_invoices_patient ON invoices(patient_id);
CREATE INDEX IF NOT EXISTS idx_invoices_visit   ON invoices(visit_id);
CREATE INDEX IF NOT EXISTS idx_invoices_status  ON invoices(payment_status);
CREATE INDEX IF NOT EXISTS idx_invoices_date    ON invoices(invoice_date DESC);
CREATE INDEX IF NOT EXISTS idx_invoice_items_invoice ON invoice_items(invoice_id);
CREATE INDEX IF NOT EXISTS idx_invoice_items_ref     ON invoice_items(reference_id) WHERE reference_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_payments_invoice  ON payments(invoice_id);
CREATE INDEX IF NOT EXISTS idx_payments_paid_at  ON payments(paid_at DESC);
CREATE INDEX IF NOT EXISTS idx_service_prices_cat ON service_prices(category, active);

-- Imaging and physiotherapy
CREATE INDEX IF NOT EXISTS idx_radio_patient   ON radiology_orders(patient_id);
CREATE INDEX IF NOT EXISTS idx_radio_visit     ON radiology_orders(visit_id);
CREATE INDEX IF NOT EXISTS idx_radio_status    ON radiology_orders(status);
CREATE INDEX IF NOT EXISTS idx_radio_invoice   ON radiology_orders(invoice_id);
CREATE INDEX IF NOT EXISTS idx_physio_patient  ON physiotherapy_orders(patient_id);
CREATE INDEX IF NOT EXISTS idx_physio_visit    ON physiotherapy_orders(visit_id);
CREATE INDEX IF NOT EXISTS idx_physio_status   ON physiotherapy_orders(status);
CREATE INDEX IF NOT EXISTS idx_physio_invoice  ON physiotherapy_orders(invoice_id);

-- Consumables
CREATE INDEX IF NOT EXISTS idx_consumables_category  ON clinical_consumables(category);
CREATE INDEX IF NOT EXISTS idx_consumable_req_status ON consumable_requests(status);
CREATE INDEX IF NOT EXISTS idx_consumable_req_item   ON consumable_requests(consumable_id);
CREATE INDEX IF NOT EXISTS idx_consumable_use_section ON consumable_usage(section, used_at DESC);
CREATE INDEX IF NOT EXISTS idx_consumable_use_pt     ON consumable_usage(patient_id);

-- Audit, bookings, bench stock
CREATE INDEX IF NOT EXISTS idx_audit_patient  ON audit_logs(patient_id, logged_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_action   ON audit_logs(action, logged_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_logged   ON audit_logs(logged_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_category ON audit_logs(category, logged_at DESC);
CREATE INDEX IF NOT EXISTS idx_bookings_status ON online_bookings(status, preferred_date);
CREATE INDEX IF NOT EXISTS idx_lab_stock_status ON lab_stock_requests(status);
CREATE INDEX IF NOT EXISTS idx_lab_stock_item   ON lab_stock_requests(item_id);


-- ============================================================================
-- 11. FUNCTIONS AND TRIGGERS
-- ============================================================================

-- ----------------------------------------------------------------------------
-- touch_updated_at(): keep updated_at honest for every table that has one.
-- Driven by a catalog scan, so a new table with updated_at is covered without
-- editing this file.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION touch_updated_at() RETURNS trigger AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DO $$
DECLARE
  t TEXT;
BEGIN
  FOR t IN
    SELECT c.relname
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_attribute a ON a.attrelid = c.oid
     WHERE n.nspname = 'public'
       AND c.relkind = 'r'
       AND a.attname = 'updated_at'
       AND a.attnum > 0
       AND NOT a.attisdropped
  LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_touch_updated_at ON public.%I', t);
    EXECUTE format(
      'CREATE TRIGGER trg_touch_updated_at BEFORE UPDATE ON public.%I
         FOR EACH ROW EXECUTE FUNCTION touch_updated_at()', t);
  END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- prevent_audit_mutation(): the audit trail is append-only, full stop.
-- Belt to the RLS braces in section 12.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION prevent_audit_mutation() RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'audit_logs is append-only; % is not permitted', TG_OP;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_audit_immutable ON audit_logs;
CREATE TRIGGER trg_audit_immutable
  BEFORE UPDATE OR DELETE ON audit_logs
  FOR EACH ROW EXECUTE FUNCTION prevent_audit_mutation();

-- ----------------------------------------------------------------------------
-- recalc_invoice(): the database owns invoice arithmetic.
--
-- Fixes a defect in the previous version, which tested `IF NOT FOUND` after the
-- payments SELECT. An invoice with line items but no payments yet made that
-- SELECT return zero rows, so recalculation returned early and subtotal/total
-- were never populated. Existence is now checked explicitly.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION recalc_invoice(p_invoice_id TEXT) RETURNS void AS $$
DECLARE
  v_exists   BOOLEAN;
  v_sub      NUMERIC(12,2);
  v_disc     NUMERIC(12,2);
  v_paid     NUMERIC(12,2);
  v_total    NUMERIC(12,2);
  v_balance  NUMERIC(12,2);
  v_status   TEXT;
  v_current  TEXT;
BEGIN
  SELECT true, discount, payment_status
    INTO v_exists, v_disc, v_current
    FROM invoices
   WHERE id = p_invoice_id;

  -- Unknown invoice: nothing to do. (FOUND would be false for a valid invoice
  -- that simply has no payments, which is the normal state for a new invoice.)
  IF NOT COALESCE(v_exists, false) THEN
    RETURN;
  END IF;

  SELECT COALESCE(SUM(total_price), 0) INTO v_sub  FROM invoice_items WHERE invoice_id = p_invoice_id;
  SELECT COALESCE(SUM(amount), 0)       INTO v_paid FROM payments      WHERE invoice_id = p_invoice_id;
  v_disc    := LEAST(COALESCE(v_disc, 0), v_sub);
  v_total   := GREATEST(0, v_sub - v_disc);
  v_balance := GREATEST(0, v_total - v_paid);

  -- A refunded invoice keeps its status; the amounts still get corrected.
  v_status := CASE
                WHEN v_current = 'Refunded'            THEN 'Refunded'
                WHEN v_total <= 0                      THEN 'Paid'
                WHEN v_paid >= v_total                 THEN 'Paid'
                WHEN v_paid > 0                        THEN 'Partially Paid'
                ELSE 'Unpaid'
              END;

  UPDATE invoices
     SET subtotal       = v_sub,
         discount       = v_disc,
         total          = v_total,
         paid_amount    = v_paid,
         balance        = v_balance,
         payment_status = v_status
   WHERE id = p_invoice_id;
END;
$$ LANGUAGE plpgsql;

-- Line items and payments both feed the totals. On a DELETE, NEW is an
-- unassigned record in PL/pgSQL, so the row identity must come from a
-- TG_OP switch rather than COALESCE(NEW.x, OLD.x).
CREATE OR REPLACE FUNCTION trg_invoice_child_changed() RETURNS trigger AS $$
DECLARE
  v_invoice_id TEXT;
BEGIN
  v_invoice_id := CASE TG_OP WHEN 'DELETE' THEN OLD.invoice_id ELSE NEW.invoice_id END;
  PERFORM recalc_invoice(v_invoice_id);
  RETURN NULL;   -- AFTER trigger: the return value is ignored.
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_invoice_items_math ON invoice_items;
CREATE TRIGGER trg_invoice_items_math
  AFTER INSERT OR UPDATE OR DELETE ON invoice_items
  FOR EACH ROW EXECUTE FUNCTION trg_invoice_child_changed();

DROP TRIGGER IF EXISTS trg_payments_math ON payments;
CREATE TRIGGER trg_payments_math
  AFTER INSERT OR UPDATE OR DELETE ON payments
  FOR EACH ROW EXECUTE FUNCTION trg_invoice_child_changed();

-- The previous schema only recalculated when a child row changed, so editing a
-- discount left the totals stale. This closes that gap. The WHEN clause keeps it
-- to one extra pass: recalc_invoice rewrites `discount` too, and the second pass
-- finds it unchanged and stops.
CREATE OR REPLACE FUNCTION trg_invoice_discount_math() RETURNS trigger AS $$
BEGIN
  PERFORM recalc_invoice(NEW.id);
  RETURN NULL;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_invoice_discount_math ON invoices;
CREATE TRIGGER trg_invoice_discount_math
  AFTER UPDATE OF discount ON invoices
  FOR EACH ROW WHEN (OLD.discount IS DISTINCT FROM NEW.discount)
  EXECUTE FUNCTION trg_invoice_discount_math();


-- ============================================================================
-- 12. ROW LEVEL SECURITY
-- ============================================================================
-- MANDATORY. The browser ships a public anon key, so these policies are the only
-- thing preventing an anonymous visitor from reading every patient record.
--
-- Skipped automatically on a plain Postgres server (no `auth` schema), which is
-- why such a deployment must never be exposed to a network.
-- ============================================================================

-- The helper functions below (app_user_role, app_is_admin, app_is_staff,
-- app_current_staff_id) are created INSIDE the guard below rather than here,
-- because they call auth.jwt(). PostgreSQL validates a LANGUAGE sql function
-- body at CREATE time, so declaring them unconditionally would abort the whole
-- apply on a plain Postgres server that has no auth schema.

DO $$
DECLARE
  t TEXT;
  -- Clinical and operational data: any authenticated staff member may work.
  staff_tables TEXT[] := ARRAY[
    'wards', 'patients', 'visits', 'vitals', 'consultations', 'clinical_diagnoses',
    'lab_investigations', 'lab_parameters', 'lab_requests', 'lab_test_orders',
    'lab_results', 'medications', 'prescriptions', 'prescription_items',
    'invoices', 'invoice_items', 'payments', 'online_bookings',
    'lab_stock_items', 'lab_stock_requests', 'radiology_orders',
    'physiotherapy_orders', 'clinical_consumables', 'consumable_requests',
    'consumable_usage', 'medication_requests'
  ];
  -- Configuration and access control: readable by all, writable by admins only.
  admin_tables TEXT[] := ARRAY[
    'users', 'custom_roles', 'role_permissions', 'permission_nodes',
    'system_settings', 'receipt_settings', 'service_prices'
  ];
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'auth') THEN
    RAISE NOTICE 'auth schema absent - SKIPPING Row Level Security. This database is NOT safe to expose.';
    RETURN;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    RAISE EXCEPTION 'role "authenticated" is missing; is this a Supabase project?';
  END IF;

  -- The signed-in staff member's app role, resolved from the JWT email.
  -- SECURITY DEFINER because policies evaluate as the calling role, which cannot
  -- read public.users (itself behind RLS) without recursing.
  EXECUTE $fn$
    CREATE OR REPLACE FUNCTION public.app_user_role() RETURNS TEXT AS $body$
      SELECT u.role
        FROM public.users u
       WHERE lower(u.email) = lower(auth.jwt() ->> 'email')
         AND u.active
       LIMIT 1;
    $body$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
  $fn$;

  EXECUTE $fn$
    CREATE OR REPLACE FUNCTION public.app_is_admin() RETURNS BOOLEAN AS $body$
      SELECT public.app_user_role() = 'ADMINISTRATOR';
    $body$ LANGUAGE sql STABLE
  $fn$;

  -- TRUE only for a session that maps to an active public.users row.
  --
  -- This exists because "authenticated" and "is a member of staff" are different
  -- things. A Supabase auth account can exist with no public.users row: created
  -- by an admin in the dashboard, left behind after a profile was deleted, or
  -- made by anyone at all while email self-signup is on. app_user_role() returns
  -- NULL for those, and NULL is not FALSE - so `USING (app_user_role() =
  -- 'ADMINISTRATOR')` denies by accident, while `USING (true)` does not deny at
  -- all. Gating on this function is what makes an orphaned token worthless: it
  -- resolves to FALSE, not NULL, and reads nothing.
  EXECUTE $fn$
    CREATE OR REPLACE FUNCTION public.app_is_staff() RETURNS BOOLEAN AS $body$
      SELECT public.app_current_staff_id() IS NOT NULL;
    $body$ LANGUAGE sql STABLE
  $fn$;

  -- The signed-in staff member's public.users id, for audit attribution.
  -- Defined before app_is_staff() in this file, but SQL resolves function bodies
  -- at call time, not at CREATE time, so the order here is for readability only.
  EXECUTE $fn$
    CREATE OR REPLACE FUNCTION public.app_current_staff_id() RETURNS TEXT AS $body$
      SELECT u.id
        FROM public.users u
       WHERE lower(u.email) = lower(auth.jwt() ->> 'email')
         AND u.active
       LIMIT 1;
    $body$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
  $fn$;

  -- The signed-in staff member's Supabase Auth id, for the places that need the
  -- auth account rather than the staff profile: matching a row in `auth.users`,
  -- or an admin function keyed on the account. Same lookup as
  -- app_current_staff_id(), one column over, so a deactivated profile and an
  -- orphaned token resolve to NULL here exactly as they do there.
  --
  -- It was live in the database before it was written down here, which is how it
  -- was found: `db:apply` compares the functions the file declares against the
  -- functions the database has, and reported this one as live and undeclared. A
  -- rebuild from this file would have lost it with nothing to notice. Nothing
  -- calls it today - the app reads auth_user_id straight off its own profile row
  -- - so it is here for completeness rather than because anything needs it.
  EXECUTE $fn$
    CREATE OR REPLACE FUNCTION public.app_own_account_id() RETURNS uuid AS $body$
      SELECT u.auth_user_id
        FROM public.users u
       WHERE lower(u.email) = lower(auth.jwt() ->> 'email')
         AND u.active
       LIMIT 1;
    $body$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
  $fn$;

  -- Clear the signed-in staff member's own must_change_password flag.
  --
  -- WHY THIS IS A FUNCTION AND NOT A POLICY
  -- ----------------------------------------
  -- An administrator who issues a password sets must_change_password, and the
  -- whole point is that the person who was issued it replaces it themselves.
  -- But `users` is in admin_tables, so users_update requires app_is_admin() and
  -- a clinician cannot clear their own flag: the workstation keeps showing
  -- "choose your password" for ever, and the second attempt is rejected because
  -- the password has already changed. Widening users_update to "your own row"
  -- would not work either, because RLS is row-level - it would also hand over
  -- role, active and pin, which is self-promotion to administrator.
  --
  -- So the permission is expressed as the one statement that is actually needed,
  -- on the one row that is actually the caller's. It takes no arguments, so
  -- there is nothing to smuggle through it, and it writes one boolean column,
  -- so there is nothing to escalate with. It resolves the row with
  -- app_current_staff_id(), which already requires an active profile matching
  -- the JWT email - an orphaned token matches no row and changes nothing.
  --
  -- Returns TRUE when a row was actually updated, so the caller can tell a
  -- cleared flag from a refused one instead of assuming.
  EXECUTE $fn$
    CREATE OR REPLACE FUNCTION public.app_clear_own_must_change_password() RETURNS BOOLEAN AS $body$
      WITH cleared AS (
        UPDATE public.users
           SET must_change_password = FALSE
         WHERE id = public.app_current_staff_id()
        RETURNING 1
      )
      SELECT EXISTS (SELECT 1 FROM cleared);
    $body$ LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = public
  $fn$;

  COMMENT ON FUNCTION public.app_user_role() IS
    'App role of the signed-in staff member, matched from the Supabase JWT email. NULL when signed out or unrecognised.';

  COMMENT ON FUNCTION public.app_is_staff() IS
    'TRUE only when the JWT email matches an active public.users row. Never NULL, so it denies an orphaned auth account by evaluating FALSE rather than by accident.';

  COMMENT ON FUNCTION public.app_clear_own_must_change_password() IS
    'Clears must_change_password on the caller''s own profile and nothing else. Takes no arguments and writes one column, so it cannot be used to change a role or reach another person. Returns FALSE when the caller has no active profile.';

  -- Self-service edit of a clinician's own profile details and device PIN.
  --
  -- WHY THIS IS A FUNCTION AND NOT A POLICY
  -- ----------------------------------------
  -- The same argument as app_clear_own_must_change_password: `users` is in
  -- admin_tables, so users_update requires app_is_admin(), and a clinician
  -- writing their own row matches no RLS policy - the change is silently
  -- dropped and the header badge lights up. Widening users_update to "your own
  -- row" would instead hand every staff member role, active and email, which
  -- is self-promotion to administrator. So the permission is expressed as the
  -- four columns someone actually needs to change about themselves: name,
  -- department, avatar, and the screen-lock PIN.
  --
  -- No id is accepted: the row is resolved with app_current_staff_id(), which
  -- already requires an active profile whose email matches the JWT, so an
  -- orphaned token matches nothing and changes nothing. Email is deliberately
  -- absent: it is the login identity the RLS lookup matches on, so letting a
  -- person edit it would lock them out of the account they just edited. role,
  -- active, auth_user_id and must_change_password are absent too.
  --
  -- allow_password_reset_email is absent as well, and for the same reason as
  -- role: it is a permission, and specifically one about the account the caller
  -- is currently locked out of. A clinician must not be able to open their own
  -- way back in, which is why it is not among these four columns and why the
  -- browser cannot write it at all - see the users table comment.
  --
  -- A NULL argument leaves that column alone. An empty name or a PIN that is
  -- not exactly four digits is refused. Returns TRUE when a row was updated,
  -- so a caller can tell a saved change from a refused one.
  EXECUTE $fn$
    CREATE OR REPLACE FUNCTION public.app_update_own_profile(
      p_name        TEXT,
      p_department  TEXT,
      p_avatar      TEXT,
      p_pin         TEXT
    ) RETURNS BOOLEAN AS $body$
    DECLARE
      v_staff_id TEXT := public.app_current_staff_id();
    BEGIN
      IF v_staff_id IS NULL THEN
        RETURN FALSE;
      END IF;
      IF p_name IS NOT NULL AND length(trim(p_name)) = 0 THEN
        RAISE EXCEPTION 'name cannot be empty';
      END IF;
      IF p_pin IS NOT NULL AND p_pin !~ '^[0-9]{4}$' THEN
        RAISE EXCEPTION 'PIN must be exactly 4 digits';
      END IF;
      UPDATE public.users
         SET name       = CASE WHEN p_name IS NULL       THEN name       ELSE trim(p_name) END,
             department = CASE WHEN p_department IS NULL THEN department ELSE trim(p_department) END,
             avatar     = CASE WHEN p_avatar IS NULL     THEN avatar     ELSE p_avatar END,
             pin        = CASE WHEN p_pin IS NULL        THEN pin        ELSE p_pin END
       WHERE id = v_staff_id;
      RETURN FOUND;
    END $body$ LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public
  $fn$;

  COMMENT ON FUNCTION public.app_update_own_profile(TEXT, TEXT, TEXT, TEXT) IS
    'Updates a clinician''s own name, department, avatar and device PIN. No id is accepted - the row is the caller''s profile resolved from the JWT, so it cannot reach another person. role, active, email, auth_user_id, must_change_password and allow_password_reset_email are not settable through it. NULL leaves a column unchanged; an empty name or malformed PIN is refused. Returns TRUE when a row was updated.';

  -- Public self-booking: a visitor's appointment request, submitted with no
  -- session and no sign-in.
  --
  -- WHY THIS IS A FUNCTION AND NOT A POLICY
  -- ----------------------------------------
  -- Every table in this database - online_bookings included - has FORCE ROW
  -- LEVEL SECURITY, and the anon role holds no grants on any table at all
  -- (REVOKE ALL ... FROM anon, plus matching default privileges). An RLS INSERT
  -- policy on online_bookings could fix the grants but not the inputs: a policy
  -- cannot limit VALUES, so a visitor could insert a row with any id,
  -- patient_code or status, and a policy granted to anon would be a standing
  -- hole wider than the form. A SECURITY DEFINER function is the narrowest
  -- thing that works: it accepts exactly the twelve fields a visitor can
  -- truthfully type, validates each inside the database, builds the row itself
  -- (a fresh id, a fresh REG-#### patient code, status pinned to
  -- 'Pending Arrival') and returns only the row it just created. It never reads
  -- anything else in the schema, so a caller who can reach it gets one
  -- controlled insert and nothing more.
  --
  -- This is the single deliberate exception to "anon cannot call a function".
  -- It is granted to anon EXPLICITLY - never through PUBLIC, which stays
  -- revoked - so a future regrant to PUBLIC cannot silently widen anon's reach
  -- over the other functions in this schema.
  EXECUTE $fn$
    CREATE OR REPLACE FUNCTION public.app_submit_online_booking(
      p_first_name      TEXT,
      p_middle_name     TEXT,
      p_last_name       TEXT,
      p_dob             DATE,
      p_age             INTEGER,
      p_sex             TEXT,
      p_phone           TEXT,
      p_email           TEXT,
      p_address         TEXT,
      p_reason          TEXT,
      p_preferred_date  DATE,
      p_preferred_time  TEXT
    ) RETURNS TABLE (
      id TEXT,
      patient_code TEXT,
      first_name TEXT,
      middle_name TEXT,
      last_name TEXT,
      dob DATE,
      age INTEGER,
      sex TEXT,
      phone TEXT,
      email TEXT,
      address TEXT,
      reason_for_appointment TEXT,
      preferred_date DATE,
      preferred_time TEXT,
      booked_at TIMESTAMPTZ,
      status TEXT
    ) AS $body$
    DECLARE
      v_code    TEXT;
      v_age     INTEGER;
      v_attempt INTEGER := 0;
    BEGIN
      -- Required free text. NULL, blank or overlong is refused outright: the
      -- form is a convenience, the database is the gate.
      IF p_first_name IS NULL OR length(trim(p_first_name)) = 0 OR length(p_first_name) > 80 THEN
        RAISE EXCEPTION 'first name is required (max 80 characters)';
      END IF;
      IF p_last_name IS NULL OR length(trim(p_last_name)) = 0 OR length(p_last_name) > 80 THEN
        RAISE EXCEPTION 'last name is required (max 80 characters)';
      END IF;
      IF p_middle_name IS NOT NULL AND length(p_middle_name) > 80 THEN
        RAISE EXCEPTION 'middle name is too long (max 80 characters)';
      END IF;
      IF p_phone IS NULL OR length(trim(p_phone)) = 0 OR length(p_phone) > 30
         OR p_phone !~ '^[0-9+()\-\. ]+$' THEN
        RAISE EXCEPTION 'phone number must be 7-30 characters, e.g. +234 800 000 0000';
      END IF;
      IF p_reason IS NULL OR length(trim(p_reason)) = 0 OR length(p_reason) > 500 THEN
        RAISE EXCEPTION 'reason for appointment is required (max 500 characters)';
      END IF;
      IF p_address IS NOT NULL AND length(p_address) > 500 THEN
        RAISE EXCEPTION 'address is too long (max 500 characters)';
      END IF;
      IF p_email IS NOT NULL
         AND length(trim(p_email)) > 0
         AND (length(p_email) > 200 OR p_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$') THEN
        RAISE EXCEPTION 'email address does not look valid';
      END IF;

      -- Date of birth: required, in the past, and recent enough that the derived
      -- age stays inside the table's own CHECK (0-130).
      IF p_dob IS NULL OR p_dob > CURRENT_DATE THEN
        RAISE EXCEPTION 'date of birth must be a past date';
      END IF;
      IF p_dob < '1900-01-01' THEN
        RAISE EXCEPTION 'date of birth is too far in the past';
      END IF;

      -- Age is always derived from the date of birth, and the derived value is
      -- the one that is stored: the caller's age is a display convenience and is
      -- never trusted, so a visitor whose form says "still 30" in December gets
      -- the correct 31. A nonsensical age argument is still refused, so a broken
      -- client cannot submit garbage.
      v_age := date_part('year', age(p_dob))::INTEGER;
      IF v_age > 130 THEN
        RAISE EXCEPTION 'age is out of range';
      END IF;
      IF p_age IS NOT NULL AND (p_age < 0 OR p_age > 130) THEN
        RAISE EXCEPTION 'age must be between 0 and 130';
      END IF;

      IF p_sex IS NULL OR p_sex NOT IN ('Male', 'Female', 'Other') THEN
        RAISE EXCEPTION 'sex must be Male, Female or Other';
      END IF;

      -- Preferred visit: today or later, at most two years out, 24-hour HH:MM.
      IF p_preferred_date IS NULL OR p_preferred_date < CURRENT_DATE THEN
        RAISE EXCEPTION 'preferred date must be today or later';
      END IF;
      IF p_preferred_date > CURRENT_DATE + 730 THEN
        RAISE EXCEPTION 'preferred date cannot be more than two years away';
      END IF;
      IF p_preferred_time IS NULL OR p_preferred_time !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
        RAISE EXCEPTION 'preferred time must be 24-hour HH:MM';
      END IF;

      -- A double-tap on the form must not create two requests for the same
      -- phone on the same day while one is still pending.
      IF EXISTS (
        SELECT 1 FROM public.online_bookings ob
         WHERE ob.phone = trim(p_phone)
           AND ob.preferred_date = p_preferred_date
           AND ob.status = 'Pending Arrival'
      ) THEN
        RAISE EXCEPTION 'that phone number already has a pending appointment on this date';
      END IF;

      -- The RETURNS TABLE output parameters (id, patient_code, phone, ...)
      -- deliberately share names with the columns they return, so every column
      -- referenced in this body is alias-qualified (ob.) and every value is a
      -- v_/p_-prefixed variable. No bare column name ever appears, which is
      -- what keeps PL/pgSQL from reporting a reference as ambiguous. (The
      -- GUC-based alternative, plpgsql.variable_conflict = use_column, cannot
      -- be used here: this host denies non-superusers permission to set it,
      -- and a function attribute fails the apply for the same reason.)
      LOOP
        v_code := 'REG-' || lpad((floor(random() * 9000 + 1000))::INTEGER::TEXT, 4, '0');
        v_attempt := v_attempt + 1;
        BEGIN
          -- id and patient_code are both unique, so a code collision with a
          -- concurrent booking makes this INSERT raise unique_violation and the
          -- exception block re-rolls instead of failing. The constraints are
          -- the arbiter, not this loop.
          INSERT INTO public.online_bookings (
            id, patient_code, first_name, middle_name, last_name, dob, age, sex,
            phone, email, address, reason_for_appointment, preferred_date,
            preferred_time, status
          ) VALUES (
            'OB-' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISS') || '-' || substring(md5(random()::TEXT) FROM 1 FOR 6),
            v_code,
            trim(p_first_name),
            NULLIF(trim(p_middle_name), ''),
            trim(p_last_name),
            p_dob, v_age, p_sex,
            trim(p_phone),
            NULLIF(trim(p_email), ''),
            COALESCE(trim(p_address), ''),
            trim(p_reason),
            p_preferred_date, p_preferred_time,
            'Pending Arrival'
          );
          EXIT; -- the row is in; leave the re-roll loop
        EXCEPTION
          WHEN unique_violation THEN
            IF v_attempt >= 5 THEN
              RAISE EXCEPTION 'could not allocate a unique patient code - please try again';
            END IF;
            -- Otherwise fall through and re-roll the code.
        END;
      END LOOP;

      -- Read the row back into the output parameters that become the response.
      -- The alias-qualified SELECT list writes the columns to a row of output.
      SELECT ob.id, ob.patient_code, ob.first_name, ob.middle_name, ob.last_name,
             ob.dob, ob.age, ob.sex, ob.phone, ob.email, ob.address,
             ob.reason_for_appointment, ob.preferred_date, ob.preferred_time,
             ob.booked_at, ob.status
        INTO id, patient_code, first_name, middle_name, last_name, dob, age, sex,
             phone, email, address, reason_for_appointment, preferred_date,
             preferred_time, booked_at, status
        FROM public.online_bookings ob
       WHERE ob.patient_code = v_code;

      RETURN NEXT;
      RETURN;
    END $body$ LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public
  $fn$;

  COMMENT ON FUNCTION public.app_submit_online_booking(TEXT, TEXT, TEXT, DATE, INTEGER, TEXT, TEXT, TEXT, TEXT, TEXT, DATE, TEXT) IS
    'Public self-booking for the landing page: stores one appointment request as a Pending Arrival row with a fresh REG-#### code and returns the row it created. Accepts only the twelve fields a visitor can type, validates each in the database, derives the stored age from the date of birth (the client age is never trusted), and refuses a second booking for the same phone on the same pending date. anon may call this one function and nothing else in the schema: it can INSERT a booking row only through it and has no table or read access.';

  FOREACH t IN ARRAY staff_tables LOOP
    IF to_regclass('public.' || quote_ident(t)) IS NULL THEN CONTINUE; END IF;
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_select', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_insert', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_update', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_delete', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (public.app_is_staff())', t || '_select', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR INSERT TO authenticated WITH CHECK (public.app_is_staff())', t || '_insert', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR UPDATE TO authenticated USING (public.app_is_staff()) WITH CHECK (public.app_is_staff())', t || '_update', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR DELETE TO authenticated USING (public.app_is_staff())', t || '_delete', t);
  END LOOP;

  FOREACH t IN ARRAY admin_tables LOOP
    IF to_regclass('public.' || quote_ident(t)) IS NULL THEN CONTINUE; END IF;
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_select', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_insert', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_update', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_delete', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (public.app_is_staff())', t || '_select', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR INSERT TO authenticated WITH CHECK (public.app_is_admin())', t || '_insert', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR UPDATE TO authenticated USING (public.app_is_admin()) WITH CHECK (public.app_is_admin())', t || '_update', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR DELETE TO authenticated USING (public.app_is_admin())', t || '_delete', t);
  END LOOP;

  -- audit_logs: SELECT and INSERT only. No UPDATE/DELETE policy is ever created.
  IF to_regclass('public.audit_logs') IS NOT NULL THEN
    ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.audit_logs FORCE ROW LEVEL SECURITY;
    DROP POLICY IF EXISTS audit_logs_select ON audit_logs;
    DROP POLICY IF EXISTS audit_logs_insert ON audit_logs;
    DROP POLICY IF EXISTS audit_logs_update ON audit_logs;
    DROP POLICY IF EXISTS audit_logs_delete ON audit_logs;
    CREATE POLICY audit_logs_select ON audit_logs FOR SELECT TO authenticated USING (public.app_is_staff());
    CREATE POLICY audit_logs_insert ON audit_logs FOR INSERT TO authenticated WITH CHECK (public.app_is_staff());
  END IF;

  -- RLS is the real gate; these grants make the intent explicit and cut the anon
  -- role off from the tables entirely.
  GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO authenticated;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    EXECUTE 'REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon';
    EXECUTE 'ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM anon';
  END IF;

  -- One column is taken back off `authenticated`, and it is the self-service
  -- password-reset grant.
  --
  -- WHY THIS IS NEEDED AND NOT JUST THE APP SITTING STILL
  -- ------------------------------------------------------
  -- The browser already omits `allow_password_reset_email` from every write it
  -- makes, and no screen sets it. That is a promise about this codebase, though,
  -- and the RLS policy covering `users` admits any administrator - so a signed-in
  -- administrator could still put the column on the wire by hand (devtools, curl)
  -- and the database would apply it. A grant is supposed to be an administrator's
  -- deliberate act, taken in a terminal where they can see what they did; allowing
  -- it to be changed from a screen re-opens exactly the door the flag exists to
  -- close, which is a person opening their own way back in to the account they
  -- are locked out of.
  --
  -- A column-level revoke is narrower than the table-level grant above rather than
  -- an alternative to it: `authenticated` keeps INSERT/UPDATE/DELETE on every
  -- other column of `users`, so the ordinary admin staff save is unaffected. Only
  -- this column is unreachable, and the only writer left is the privileged key -
  -- which is what `npm run staff:self-reset` holds. service_role is a different
  -- role and keeps its own grants, which is why that command still works.
  --
  -- INSERT is revoked too, so a newly created profile cannot arrive already
  -- granted; the column's NOT NULL DEFAULT FALSE applies instead.
  --
  -- Asserted by scripts/check-forgot-password.mjs, which asks the database to
  -- refuse this column while still allowing the rest of the row.
  REVOKE INSERT (allow_password_reset_email), UPDATE (allow_password_reset_email)
    ON TABLE public.users FROM authenticated;

  -- The second table a client may read but not write: `lab_parameters`, the
  -- analyte panel of an investigation.
  --
  -- What a full blood count reports, and the interval each analyte is judged
  -- against, is the laboratory's reference data rather than a clinical record.
  -- Nothing in the app edits it - there is no screen for it - so every write the
  -- app ever made came from a copy held in a browser, and that copy goes stale the
  -- moment the catalogue changes. A parent write re-pushes the whole nested array,
  -- so an administrator correcting a price on a device that had not signed in
  -- since the panel changed would delete the analytes the server had gained and
  -- re-insert the old ones. No error, no warning, and a blood count quietly back
  -- to one box: the defect this table's existence is meant to end.
  --
  -- So the table-level grant above is narrowed for this one table: SELECT stays,
  -- so any staff member can read the panel to enter a result against it, and the
  -- three write privileges are taken back. `service_role` is a different role and
  -- keeps its own grants, which is how the panel is seeded and migrated - the same
  -- arrangement as the reset grant above.
  --
  -- The application agrees with the grant rather than relying on it: the
  -- `lab_parameters` child in src/services/sync.ts is marked `readOnly`, so no
  -- upsert and no delete is ever planned for it. If the grant were removed and the
  -- app still tried, the write would fail loudly rather than silently - the
  -- opposite of the arrangement being avoided here.
  REVOKE INSERT, UPDATE, DELETE ON TABLE public.lab_parameters FROM authenticated;

  -- Policies invoke these as the table owner; clients must not call them
  -- directly, so EXECUTE is revoked from PUBLIC and regranted narrowly.
  EXECUTE 'REVOKE ALL ON FUNCTION public.app_user_role() FROM PUBLIC';
  EXECUTE 'REVOKE ALL ON FUNCTION public.app_is_admin() FROM PUBLIC';
  EXECUTE 'REVOKE ALL ON FUNCTION public.app_is_staff() FROM PUBLIC';
  EXECUTE 'REVOKE ALL ON FUNCTION public.app_current_staff_id() FROM PUBLIC';
  EXECUTE 'REVOKE ALL ON FUNCTION public.app_clear_own_must_change_password() FROM PUBLIC';
  EXECUTE 'REVOKE ALL ON FUNCTION public.app_update_own_profile(TEXT, TEXT, TEXT, TEXT) FROM PUBLIC';
  EXECUTE 'REVOKE ALL ON FUNCTION public.app_submit_online_booking(TEXT, TEXT, TEXT, DATE, INTEGER, TEXT, TEXT, TEXT, TEXT, TEXT, DATE, TEXT) FROM PUBLIC';
  -- A revoke from PUBLIC is not enough on its own. PostgREST has to be able to
  -- reach RPCs as the anon role, so this database also carries a
  -- default-privileges entry giving that role EXECUTE on functions in this
  -- schema, and an explicit grant to a named role survives a revoke from PUBLIC.
  -- The function is harmless when called with no session - app_current_staff_id()
  -- matches no row and it returns FALSE having written nothing - but a function
  -- whose only job is to write a row has no business being callable by a role
  -- that cannot sign in, so anon is cut off explicitly.
  --
  -- (Written as prose rather than as the statement it describes because db:lint
  -- reads GRANT ... ON ... TO out of the raw file, comments included, and a
  -- comment phrased as SQL fails the schema as a table that does not exist.)
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    EXECUTE 'REVOKE ALL ON FUNCTION public.app_clear_own_must_change_password() FROM anon';
    EXECUTE 'REVOKE ALL ON FUNCTION public.app_update_own_profile(TEXT, TEXT, TEXT, TEXT) FROM anon';
    EXECUTE 'REVOKE ALL ON FUNCTION public.app_submit_online_booking(TEXT, TEXT, TEXT, DATE, INTEGER, TEXT, TEXT, TEXT, TEXT, TEXT, DATE, TEXT) FROM anon';
    -- The ONE function a sessionless visitor is allowed to reach: it writes
    -- exactly one controlled booking row and reads nothing else in the schema.
    -- It is granted to anon by name (the comment above the block explains why
    -- the explicit grant, not the revoked-from-PUBLIC state, is what gives a
    -- named role the permission). Every other function stays cut off.
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_submit_online_booking(TEXT, TEXT, TEXT, DATE, INTEGER, TEXT, TEXT, TEXT, TEXT, TEXT, DATE, TEXT) TO anon';
  END IF;
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_user_role() TO authenticated';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_is_admin() TO authenticated';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_is_staff() TO authenticated';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_current_staff_id() TO authenticated';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_clear_own_must_change_password() TO authenticated';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_update_own_profile(TEXT, TEXT, TEXT, TEXT) TO authenticated';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_submit_online_booking(TEXT, TEXT, TEXT, DATE, INTEGER, TEXT, TEXT, TEXT, TEXT, TEXT, DATE, TEXT) TO authenticated';

  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_user_role() TO service_role';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_is_admin() TO service_role';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_is_staff() TO service_role';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_current_staff_id() TO service_role';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_clear_own_must_change_password() TO service_role';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_update_own_profile(TEXT, TEXT, TEXT, TEXT) TO service_role';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.app_submit_online_booking(TEXT, TEXT, TEXT, DATE, INTEGER, TEXT, TEXT, TEXT, TEXT, TEXT, DATE, TEXT) TO service_role';
  END IF;

  ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO authenticated;

  -- Views run with the definer's rights, so an unprivileged role must not be
  -- able to create replacements in this schema.
  EXECUTE 'REVOKE CREATE ON SCHEMA public FROM anon';
  EXECUTE 'REVOKE CREATE ON SCHEMA public FROM authenticated';
END $$;


-- ============================================================================
-- 13. OPERATIONAL VIEWS
-- ============================================================================

CREATE OR REPLACE VIEW v_currently_admitted AS
SELECT v.id AS visit_id, v.patient_id,
       p.first_name || ' ' || p.last_name AS patient_name,
       v.ward, w.name AS ward_name,
       v.admitted_at, v.admitted_by, v.visit_date
  FROM visits v
  JOIN patients p ON p.id = v.patient_id
  LEFT JOIN wards w ON w.code = v.ward
 WHERE v.status = 'Admitted';

CREATE OR REPLACE VIEW v_low_stock_alerts AS
SELECT 'medication' AS kind, id, name, current_stock,
       min_stock_alert AS min_level, unit_price
  FROM medications WHERE current_stock <= min_stock_alert
UNION ALL
SELECT 'consumable', id, name, current_stock, min_alert_level, unit_price
  FROM clinical_consumables WHERE current_stock <= min_alert_level
UNION ALL
SELECT 'lab_stock', id, name, current_stock, min_alert_level, unit_cost
  FROM lab_stock_items WHERE current_stock <= min_alert_level;

CREATE OR REPLACE VIEW v_invoice_balances AS
SELECT i.id, i.patient_id, i.visit_id, i.total,
       COALESCE(SUM(p.amount), 0) AS paid,
       i.total - COALESCE(SUM(p.amount), 0) AS balance,
       i.payment_status
  FROM invoices i
  LEFT JOIN payments p ON p.invoice_id = i.id
 GROUP BY i.id;

CREATE OR REPLACE VIEW v_ward_census AS
SELECT COALESCE(v.ward, 'UNSPECIFIED') AS ward_code,
       COALESCE(w.name, 'Unspecified ward') AS ward_name,
       COUNT(*) AS inpatients,
       COALESCE(MAX(w.capacity), 0) AS capacity
  FROM visits v
  LEFT JOIN wards w ON w.code = v.ward
 WHERE v.status = 'Admitted'
 GROUP BY COALESCE(v.ward, 'UNSPECIFIED'), COALESCE(w.name, 'Unspecified ward')
 ORDER BY inpatients DESC;

CREATE OR REPLACE VIEW v_revenue_by_department AS
SELECT service_category AS department,
       COUNT(*) AS lines,
       COALESCE(SUM(total_price), 0) AS billed
  FROM invoice_items
 GROUP BY service_category
 ORDER BY billed DESC;

CREATE OR REPLACE VIEW v_department_workload AS
SELECT 'doctor_awaiting' AS bucket, COUNT(*) AS n
  FROM visits WHERE visit_date = CURRENT_DATE AND status IN ('With Doctor','Awaiting Physician')
UNION ALL SELECT 'doctor_consulting', COUNT(*)
  FROM visits WHERE visit_date = CURRENT_DATE AND status = 'In Consultation'
UNION ALL SELECT 'nursing_awaiting', COUNT(*)
  FROM visits WHERE visit_date = CURRENT_DATE AND status IN ('Awaiting Vitals','With Nurse')
UNION ALL SELECT 'lab_pending', COUNT(*)
  FROM lab_test_orders WHERE status NOT IN ('Released','Verified')
UNION ALL SELECT 'pharmacy_pending', COUNT(*)
  FROM prescription_items WHERE dispense_status <> 'Dispensed'
UNION ALL SELECT 'radiology_pending', COUNT(*)
  FROM radiology_orders WHERE status = 'Requested'
UNION ALL SELECT 'physio_active', COUNT(*)
  FROM physiotherapy_orders WHERE status = 'In Progress'
UNION ALL SELECT 'admitted', COUNT(*)
  FROM visits WHERE status = 'Admitted';

-- Staff roster with a link to Supabase Auth. `linked_by_id` reflects the
-- users.auth_user_id column, which a provisioning step fills in. To confirm an
-- Auth account actually exists, match the email against auth.users from a SQL
-- session; that join is left out here so this file still applies to a plain
-- Postgres server.
CREATE OR REPLACE VIEW v_staff_auth_status AS
SELECT u.id, u.name, u.email, u.role, u.active,
       (u.auth_user_id IS NOT NULL) AS linked_by_id
  FROM users u;

-- The views above are read-only conveniences, but they execute with their
-- definer's rights, which bypasses RLS. That is acceptable only because every
-- staff table they read is already open to any signed-in member, so granting
-- security_invoker (PostgreSQL 15+) without first re-checking that table.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    RETURN;
  END IF;
  GRANT SELECT ON v_currently_admitted, v_low_stock_alerts, v_invoice_balances,
                   v_ward_census, v_revenue_by_department, v_department_workload,
                   v_staff_auth_status
    TO authenticated;
END $$;


-- ============================================================================
-- 14. SEED DATA
-- ============================================================================
-- Reference data only: wards, permissions, settings and a starter catalogue.
-- All inserts are idempotent. No demo patient records, no demo staff, and no
-- passwords of any kind.
--
-- The absence of seeded staff is deliberate, not an oversight. A seeded account
-- is a credential that ships to production, and a literal password in this file
-- would also ship in the JavaScript bundle, where it is readable by anyone who
-- loads the page and cannot be rotated without a redeploy. The first
-- administrator is created from the command line instead; see the note above the
-- users table.
-- ============================================================================

INSERT INTO wards (code, name, capacity) VALUES
  ('MALE-GEN','Male General Ward',30),
  ('FEM-GEN','Female General Ward',30),
  ('PAED','Pediatric Ward',20),
  ('MAT','Maternity Ward',20),
  ('NICU','Neonatal (NICU)',8),
  ('ICU','Intensive Care (ICU)',10),
  ('EMR','Emergency Ward',12),
  ('ISO','Isolation Ward',6),
  ('PVT','Private / Single Room',10),
  ('DAY','Day-Care / Observation',15)
ON CONFLICT (code) DO NOTHING;

INSERT INTO system_settings
  (id, hospital_name, tagline, address, phone, email, currency, currency_code,
   invoice_prefix, patient_prefix, inactivity_timeout_minutes)
VALUES
  (1, 'Solace Medicare Consult',
   'Precision Care. Connected Health. Zero Compromise.',
   '14 Healthcare Boulevard, Medical District, Victoria Island',
   '+2348035992252', 'care@solacemedicares.com',
   '₦', 'NGN', 'FC-INV', 'FC', 5)
ON CONFLICT (id) DO NOTHING;

INSERT INTO receipt_settings
  (id, hospital_name, tagline, address, phone, email, footer_message, terms_line,
   receipt_prefix, show_receipt_count, show_payment_method, show_received_by,
   show_bank_details, show_invoice_position, show_thank_you)
VALUES
  (1, 'Solace Medicare Consult',
   'Precision Care. Connected Health. Zero Compromise.',
   '14 Healthcare Boulevard, Medical District, Victoria Island',
   '+2348035992252', 'care@solacemedicares.com',
   'Thank you for your patronage. This receipt is computer-generated and valid without signature.',
   'Fees are payable before service except emergencies. Balances must be cleared before discharge.',
   'RCP', TRUE, TRUE, TRUE, TRUE, TRUE, TRUE)
ON CONFLICT (id) DO NOTHING;

-- Staff profiles are NOT seeded.
--
-- There are deliberately no demo accounts. A seeded account is a credential
-- that ships to production, and one that everyone already knows the password
-- to, which is worse than having no account at all.
--
-- The `users` table starts empty. A staff profile and its Supabase Auth
-- account are created together, by an administrator:
--
--     npm run staff:add -- --name "Dr. ..." --email ... --role ADMINISTRATOR
--
-- That creates the auth user and links the two by `auth_user_id`. Until it has
-- been run there is nobody who can sign in, which is the correct state for a
-- system holding real patient records: closed until deliberately opened.
--
-- A profile created later from the app's admin screen has no auth account yet;
-- `npm run staff:add -- --link USR-003` adds one. That split is not an
-- oversight either - making an account needs the service_role key, which must
-- never be in a browser, so it cannot be done from a page.

-- Permission hierarchy. Parents before children, because parent_key is a
-- self-referencing FK. Mirrors src/services/permissions.ts exactly.
INSERT INTO permission_nodes (key, parent_key, label, depth) VALUES
  ('DASHBOARD', NULL, 'Executive Dashboard', 1),
  ('PATIENTS', NULL, 'Patients & Front Desk', 1),
  ('CLINICAL', NULL, 'Clinical Care & Triage', 1),
  ('LABORATORY', NULL, 'Laboratory', 1),
  ('PHARMACY', NULL, 'Pharmacy', 1),
  ('RADIOLOGY', NULL, 'Radiology', 1),
  ('PHYSIOTHERAPY', NULL, 'Physiotherapy', 1),
  ('BILLING', NULL, 'Billing & Cashier', 1),
  ('AI', NULL, 'Clinical AI Assistant', 1),
  ('ADMIN', NULL, 'Administration', 1),
  ('DASHBOARD.VIEW', 'DASHBOARD', 'View dashboard', 2),
  ('PATIENTS.VIEW', 'PATIENTS', 'View patient directory', 2),
  ('PATIENTS.REGISTER', 'PATIENTS', 'Register patient', 2),
  ('PATIENTS.EDIT', 'PATIENTS', 'Edit patient records', 2),
  ('PATIENTS.CREATE_VISIT', 'PATIENTS', 'Create visit / encounter tabs', 2),
  ('PATIENTS.BOOKINGS', 'PATIENTS', 'Manage online bookings', 2),
  ('CLINICAL.PHYSICIAN', 'CLINICAL', 'Physician Consultation', 2),
  ('CLINICAL.NURSING', 'CLINICAL', 'Nursing Station & Triage', 2),
  ('CLINICAL.ALERTS', 'CLINICAL', 'Diagnostic Alerts', 2),
  ('LABORATORY.HEMATOLOGY', 'LABORATORY', 'Laboratory', 2),
  ('LABORATORY.MICROBIOLOGY', 'LABORATORY', 'Microbiology', 2),
  ('LABORATORY.CHEMICAL_PATHOLOGY', 'LABORATORY', 'Chemical Pathology', 2),
  ('LABORATORY.HISTOPATHOLOGY', 'LABORATORY', 'Histopathology', 2),
  ('LABORATORY.MOLECULAR', 'LABORATORY', 'Molecular', 2),
  ('LABORATORY.INVENTORY', 'LABORATORY', 'Test catalogue & prices (Admin)', 2),
  ('PHARMACY.QUEUE', 'PHARMACY', 'Prescription queue', 2),
  ('PHARMACY.INVENTORY', 'PHARMACY', 'Medication inventory', 2),
  ('PHARMACY.CONSUMABLES', 'PHARMACY', 'Department consumables', 2),
  ('RADIOLOGY.QUEUE', 'RADIOLOGY', 'Imaging queue', 2),
  ('RADIOLOGY.CONSUMABLES', 'RADIOLOGY', 'Department consumables', 2),
  ('RADIOLOGY.TARIFFS', 'RADIOLOGY', 'View tariffs', 2),
  ('PHYSIOTHERAPY.QUEUE', 'PHYSIOTHERAPY', 'Therapy queue', 2),
  ('PHYSIOTHERAPY.CONSUMABLES', 'PHYSIOTHERAPY', 'Department consumables', 2),
  ('PHYSIOTHERAPY.TARIFFS', 'PHYSIOTHERAPY', 'View tariffs', 2),
  ('BILLING.INVOICES', 'BILLING', 'View invoices', 2),
  ('BILLING.ADD_BILL', 'BILLING', 'Add bill items', 2),
  ('BILLING.RECEIVE_PAYMENT', 'BILLING', 'Receive / part payment', 2),
  ('BILLING.PRICE_SCHEDULE', 'BILLING', 'View price schedule', 2),
  ('ADMIN.USERS', 'ADMIN', 'Staff accounts', 2),
  ('ADMIN.CONSUMABLES', 'ADMIN', 'Clinical consumables', 2),
  ('ADMIN.TARIFFS', 'ADMIN', 'Radiology & physio tariffs', 2),
  ('ADMIN.SETTINGS', 'ADMIN', 'Hospital parameters', 2),
  ('ADMIN.ROLES', 'ADMIN', 'Roles & permissions', 2),
  ('CLINICAL.PHYSICIAN.VIEW', 'CLINICAL.PHYSICIAN', 'View queue & dashboard', 3),
  ('CLINICAL.PHYSICIAN.CONSULT', 'CLINICAL.PHYSICIAN', 'Consult & save notes', 3),
  ('CLINICAL.PHYSICIAN.ORDER_LAB', 'CLINICAL.PHYSICIAN', 'Order lab tests', 3),
  ('CLINICAL.PHYSICIAN.ORDER_PHARMACY', 'CLINICAL.PHYSICIAN', 'Prescribe medication', 3),
  ('CLINICAL.PHYSICIAN.ORDER_RADIOLOGY', 'CLINICAL.PHYSICIAN', 'Order radiology', 3),
  ('CLINICAL.PHYSICIAN.ORDER_PHYSIO', 'CLINICAL.PHYSICIAN', 'Order physiotherapy', 3),
  ('CLINICAL.PHYSICIAN.ADMIT', 'CLINICAL.PHYSICIAN', 'Admit (specify ward)', 3),
  ('CLINICAL.PHYSICIAN.DISCHARGE', 'CLINICAL.PHYSICIAN', 'Discharge', 3),
  ('CLINICAL.NURSING.VIEW', 'CLINICAL.NURSING', 'View queue & dashboard', 3),
  ('CLINICAL.NURSING.RECORD_VITALS', 'CLINICAL.NURSING', 'Record vitals', 3),
  ('CLINICAL.NURSING.CARE_PLAN', 'CLINICAL.NURSING', 'Assessment & care plan', 3),
  ('CLINICAL.NURSING.ADMIT', 'CLINICAL.NURSING', 'Admit (specify ward)', 3),
  ('CLINICAL.NURSING.DISCHARGE', 'CLINICAL.NURSING', 'Discharge', 3),
  ('CLINICAL.NURSING.USE_CONSUMABLES', 'CLINICAL.NURSING', 'Use nursing consumables', 3),
  ('CLINICAL.ALERTS.VIEW', 'CLINICAL.ALERTS', 'View diagnostic alerts', 3),
  ('LABORATORY.HEMATOLOGY.VIEW', 'LABORATORY.HEMATOLOGY', 'View orders & results', 3),
  ('LABORATORY.HEMATOLOGY.PROCESS', 'LABORATORY.HEMATOLOGY', 'Collect sample / start processing', 3),
  ('LABORATORY.HEMATOLOGY.ENTER_RESULT', 'LABORATORY.HEMATOLOGY', 'Enter result', 3),
  ('LABORATORY.HEMATOLOGY.VERIFY_RELEASE', 'LABORATORY.HEMATOLOGY', 'Verify & release report', 3),
  ('LABORATORY.HEMATOLOGY.LOG_USAGE', 'LABORATORY.HEMATOLOGY', 'Log stock usage', 3),
  ('LABORATORY.HEMATOLOGY.REQUEST_STOCK', 'LABORATORY.HEMATOLOGY', 'Request restock', 3),
  ('LABORATORY.MICROBIOLOGY.VIEW', 'LABORATORY.MICROBIOLOGY', 'View orders & results', 3),
  ('LABORATORY.MICROBIOLOGY.PROCESS', 'LABORATORY.MICROBIOLOGY', 'Collect sample / start processing', 3),
  ('LABORATORY.MICROBIOLOGY.ENTER_RESULT', 'LABORATORY.MICROBIOLOGY', 'Enter result', 3),
  ('LABORATORY.MICROBIOLOGY.VERIFY_RELEASE', 'LABORATORY.MICROBIOLOGY', 'Verify & release report', 3),
  ('LABORATORY.MICROBIOLOGY.LOG_USAGE', 'LABORATORY.MICROBIOLOGY', 'Log stock usage', 3),
  ('LABORATORY.MICROBIOLOGY.REQUEST_STOCK', 'LABORATORY.MICROBIOLOGY', 'Request restock', 3),
  ('LABORATORY.CHEMICAL_PATHOLOGY.VIEW', 'LABORATORY.CHEMICAL_PATHOLOGY', 'View orders & results', 3),
  ('LABORATORY.CHEMICAL_PATHOLOGY.PROCESS', 'LABORATORY.CHEMICAL_PATHOLOGY', 'Collect sample / start processing', 3),
  ('LABORATORY.CHEMICAL_PATHOLOGY.ENTER_RESULT', 'LABORATORY.CHEMICAL_PATHOLOGY', 'Enter result', 3),
  ('LABORATORY.CHEMICAL_PATHOLOGY.VERIFY_RELEASE', 'LABORATORY.CHEMICAL_PATHOLOGY', 'Verify & release report', 3),
  ('LABORATORY.CHEMICAL_PATHOLOGY.LOG_USAGE', 'LABORATORY.CHEMICAL_PATHOLOGY', 'Log stock usage', 3),
  ('LABORATORY.CHEMICAL_PATHOLOGY.REQUEST_STOCK', 'LABORATORY.CHEMICAL_PATHOLOGY', 'Request restock', 3),
  ('LABORATORY.HISTOPATHOLOGY.VIEW', 'LABORATORY.HISTOPATHOLOGY', 'View orders & results', 3),
  ('LABORATORY.HISTOPATHOLOGY.PROCESS', 'LABORATORY.HISTOPATHOLOGY', 'Collect sample / start processing', 3),
  ('LABORATORY.HISTOPATHOLOGY.ENTER_RESULT', 'LABORATORY.HISTOPATHOLOGY', 'Enter result', 3),
  ('LABORATORY.HISTOPATHOLOGY.VERIFY_RELEASE', 'LABORATORY.HISTOPATHOLOGY', 'Verify & release report', 3),
  ('LABORATORY.HISTOPATHOLOGY.LOG_USAGE', 'LABORATORY.HISTOPATHOLOGY', 'Log stock usage', 3),
  ('LABORATORY.HISTOPATHOLOGY.REQUEST_STOCK', 'LABORATORY.HISTOPATHOLOGY', 'Request restock', 3),
  ('LABORATORY.MOLECULAR.VIEW', 'LABORATORY.MOLECULAR', 'View orders & results', 3),
  ('LABORATORY.MOLECULAR.PROCESS', 'LABORATORY.MOLECULAR', 'Collect sample / start processing', 3),
  ('LABORATORY.MOLECULAR.ENTER_RESULT', 'LABORATORY.MOLECULAR', 'Enter result', 3),
  ('LABORATORY.MOLECULAR.VERIFY_RELEASE', 'LABORATORY.MOLECULAR', 'Verify & release report', 3),
  ('LABORATORY.MOLECULAR.LOG_USAGE', 'LABORATORY.MOLECULAR', 'Log stock usage', 3),
  ('LABORATORY.MOLECULAR.REQUEST_STOCK', 'LABORATORY.MOLECULAR', 'Request restock', 3),
  ('LABORATORY.INVENTORY.VIEW', 'LABORATORY.INVENTORY', 'View catalogue', 3),
  ('LABORATORY.INVENTORY.MANAGE', 'LABORATORY.INVENTORY', 'Add / edit investigations', 3),
  ('LABORATORY.INVENTORY.MANAGE_PRICES', 'LABORATORY.INVENTORY', 'Change prices', 3),
  ('PHARMACY.QUEUE.VIEW', 'PHARMACY.QUEUE', 'View queue', 3),
  ('PHARMACY.QUEUE.DISPENSE', 'PHARMACY.QUEUE', 'Dispense drugs', 3),
  ('PHARMACY.INVENTORY.VIEW', 'PHARMACY.INVENTORY', 'View inventory', 3),
  ('PHARMACY.INVENTORY.MANAGE_STOCK', 'PHARMACY.INVENTORY', 'Adjust stock', 3),
  ('PHARMACY.INVENTORY.MANAGE_PRICES', 'PHARMACY.INVENTORY', 'Change prices (Admin)', 3),
  ('PHARMACY.CONSUMABLES.VIEW', 'PHARMACY.CONSUMABLES', 'View consumables', 3),
  ('PHARMACY.CONSUMABLES.LOG_USAGE', 'PHARMACY.CONSUMABLES', 'Log usage (bills patient)', 3),
  ('PHARMACY.CONSUMABLES.REQUEST_STOCK', 'PHARMACY.CONSUMABLES', 'Request restock', 3),
  ('RADIOLOGY.QUEUE.VIEW', 'RADIOLOGY.QUEUE', 'View queue', 3),
  ('RADIOLOGY.QUEUE.REPORT', 'RADIOLOGY.QUEUE', 'File / view reports', 3),
  ('RADIOLOGY.CONSUMABLES.VIEW', 'RADIOLOGY.CONSUMABLES', 'View consumables', 3),
  ('RADIOLOGY.CONSUMABLES.LOG_USAGE', 'RADIOLOGY.CONSUMABLES', 'Log usage (bills patient)', 3),
  ('RADIOLOGY.CONSUMABLES.REQUEST_STOCK', 'RADIOLOGY.CONSUMABLES', 'Request restock', 3),
  ('PHYSIOTHERAPY.QUEUE.VIEW', 'PHYSIOTHERAPY.QUEUE', 'View queue', 3),
  ('PHYSIOTHERAPY.QUEUE.TREAT', 'PHYSIOTHERAPY.QUEUE', 'Log sessions', 3),
  ('PHYSIOTHERAPY.CONSUMABLES.VIEW', 'PHYSIOTHERAPY.CONSUMABLES', 'View consumables', 3),
  ('PHYSIOTHERAPY.CONSUMABLES.LOG_USAGE', 'PHYSIOTHERAPY.CONSUMABLES', 'Log usage (bills patient)', 3),
  ('PHYSIOTHERAPY.CONSUMABLES.REQUEST_STOCK', 'PHYSIOTHERAPY.CONSUMABLES', 'Request restock', 3),
  ('ADMIN.USERS.VIEW', 'ADMIN.USERS', 'View staff accounts', 3),
  ('ADMIN.USERS.CREATE', 'ADMIN.USERS', 'Create accounts', 3),
  ('ADMIN.USERS.EDIT', 'ADMIN.USERS', 'Edit accounts', 3),
  ('ADMIN.USERS.ASSIGN_ROLES', 'ADMIN.USERS', 'Assign roles', 3),
  ('ADMIN.USERS.REGENERATE_PASSWORD', 'ADMIN.USERS', 'Assign new passwords', 3),
  ('ADMIN.USERS.DELETE', 'ADMIN.USERS', 'Delete accounts', 3),
  ('ADMIN.CONSUMABLES.VIEW', 'ADMIN.CONSUMABLES', 'View consumables', 3),
  ('ADMIN.CONSUMABLES.MANAGE', 'ADMIN.CONSUMABLES', 'Add / edit / stock', 3),
  ('ADMIN.CONSUMABLES.MANAGE_PRICES', 'ADMIN.CONSUMABLES', 'Change prices', 3),
  ('ADMIN.CONSUMABLES.APPROVE_REQUESTS', 'ADMIN.CONSUMABLES', 'Approve / dispatch requests', 3),
  ('ADMIN.TARIFFS.MANAGE', 'ADMIN.TARIFFS', 'Change tariffs', 3),
  ('ADMIN.SETTINGS.MANAGE', 'ADMIN.SETTINGS', 'Edit settings', 3),
  ('ADMIN.ROLES.VIEW', 'ADMIN.ROLES', 'View roles', 3),
  ('ADMIN.ROLES.MANAGE', 'ADMIN.ROLES', 'Create / edit roles', 3),
  ('AI.QUERY', 'AI', 'Natural language query', 2),
  ('AI.SUMMARIZE', 'AI', 'Patient summarizer', 2),
  ('AI.SAFEGUARDS', 'AI', 'Clinical AI safeguards', 2)
ON CONFLICT (key) DO NOTHING;

-- Example granular role: a histopathology scientist who may do everything in
-- histopathology except entering results.
--
-- created_by is NULL: the users table is not seeded, and a demo role attributed
-- to a demo administrator would be an attribution to nobody.
INSERT INTO custom_roles (id, name, description, created_by) VALUES
  ('ROLE-HISTO-VIEWER','Histopathology (No Result Entry)',
   'Everything in Histopathology except entering results.', NULL)
ON CONFLICT (id) DO NOTHING;

INSERT INTO role_permissions (role_id, permission_key) VALUES
  ('ROLE-HISTO-VIEWER','LABORATORY.HISTOPATHOLOGY.VIEW'),
  ('ROLE-HISTO-VIEWER','LABORATORY.HISTOPATHOLOGY.PROCESS'),
  ('ROLE-HISTO-VIEWER','LABORATORY.HISTOPATHOLOGY.VERIFY_RELEASE'),
  ('ROLE-HISTO-VIEWER','LABORATORY.HISTOPATHOLOGY.LOG_USAGE'),
  ('ROLE-HISTO-VIEWER','LABORATORY.HISTOPATHOLOGY.REQUEST_STOCK'),
  ('ROLE-HISTO-VIEWER','CLINICAL.ALERTS.VIEW'),
  ('ROLE-HISTO-VIEWER','DASHBOARD.VIEW')
ON CONFLICT DO NOTHING;

-- Starter catalogue.
INSERT INTO service_prices (id, name, category, price, active) VALUES
  ('SVC-001','General Physician Consultation','Consultation',10000,TRUE),
  ('SVC-008','Registration (First Visit)','Consultation',5000,TRUE),
  ('SVC-009','Antenatal Visit','Consultation',8000,TRUE),
  ('SVC-010','Follow-up Visit','Consultation',5000,TRUE)
ON CONFLICT (id) DO NOTHING;

-- Front Desk visit-type catalogue. Every entry carries a price; selecting it on
-- Patient Register -> New Visit starts the encounter and raises that amount on
-- the visit invoice. Admin can add, rename, reprice and deactivate these from
-- the Master Pricing Matrix.
INSERT INTO service_prices (id, name, category, price, active, is_visit_type) VALUES
  ('VT-001','Emergency service','Consultation',20000,TRUE,TRUE),
  ('VT-002','New patient registration - Medical','Consultation',5000,TRUE,TRUE),
  ('VT-003','New patient registration - Surgical','Consultation',10000,TRUE,TRUE),
  ('VT-004','Follow-up consultation - Medical','Consultation',3000,TRUE,TRUE),
  ('VT-005','Follow-up consultation - Surgical','Consultation',5000,TRUE,TRUE),
  ('VT-006','New registration - Antenatal','Consultation',10000,TRUE,TRUE),
  ('VT-007','Follow-up consultation - Antenatal','Consultation',2000,TRUE,TRUE),
  ('VT-008','Antenatal booking / registration','Consultation',10000,TRUE,TRUE),
  ('VT-009','Antenatal follow-up clinic','Consultation',2000,TRUE,TRUE),
  ('VT-010','General medical care consultation','Consultation',5000,TRUE,TRUE),
  ('VT-011','Surgical care consultation','Consultation',10000,TRUE,TRUE),
  ('VT-012','Postnatal consultation','Consultation',3000,TRUE,TRUE),
  ('VT-013','Child immunization / vaccination visit','Consultation',1500,TRUE,TRUE),
  ('VT-014','Routine medical check-up','Consultation',5000,TRUE,TRUE)
ON CONFLICT (id) DO NOTHING;

-- -----------------------------------------------------------------------------
-- Laboratory catalogue and panels.
--
-- The catalogue and its panels are one unit. A test that exists without its
-- panel is the defect this seed exists to prevent: the result-entry screen can
-- only offer one free-text box for it, so a Full Blood Count comes back as one
-- line of free text instead of sixteen analytes, and nobody can tell from the
-- record which of them were actually run.
--
-- WHAT IS SEEDED HERE
--   15 investigations across the five departments, and 90 analyte rows, every
--   investigation carrying at least one. Anything not listed here has no panel by
--   design, and the only investigation allowed to reach the screen that way is
--   one an administrator has added since - which says so on the screen.
--
-- PARAMETER IDS ARE NAMESPACED (`LAB-HEM-01.p_hb`)
--   `lab_parameters.id` is the primary key, so a bare `p_sodium` could belong to
--   exactly one investigation - which would mean serum creatinine could not
--   appear on both the renal profile and the electrolytes panel, or a platelet
--   count on both a blood count and a coagulation profile. Prefixing each id
--   with its investigation makes the same analyte reusable across panels and
--   makes a result's parameter self-identifying, since `lab_results` carries the
--   parameter id and a reviewer reading one row should be able to tell which
--   panel it belongs to. Enforced by scripts/check-lab-catalogue.mjs.
--
-- REFERENCE RANGES ARE ADULT AND SEX-INDEPENDENT
--   Each printed range is an envelope covering adult men and women, and each
--   numeric range is accompanied by the bounds that decide Low / High. Where a
--   laboratory applies sex- or age-specific limits, widen `reference_range` and
--   move `ref_low` / `ref_high` with it - an envelope flags in the safe
--   direction, whereas a bound copied from one sex would flag the other wrongly
--   in whichever direction the bound was wrong. Ranges for a paediatric panel
--   belong on a separate investigation, not on this one.
--
--   That change is made in the database, not in a screen, for the reason given at
--   the REVOKE on this table: the panel is reference data, and a browser's copy of
--   it goes stale. It is a migration, and scripts/migrate-lab-panels.mjs is the
--   shape of one.
--
-- `ON CONFLICT (id) DO NOTHING`, as everywhere else in this file: a seed states
-- the catalogue, it does not overwrite a price or a range somebody has already
-- set. There is no UPDATE here, so re-running this file cannot change an existing
-- investigation's name, price or panel - which is also why the panel migration in
-- scripts/migrate-lab-panels.mjs exists, and why that script reports before and
-- after.
-- -----------------------------------------------------------------------------
INSERT INTO lab_investigations (id, code, name, category, price, sample_type, turnaround_time, description) VALUES
  ('LAB-HEM-01','FBC','Full Blood Count','HEMATOLOGY',3500,'Whole Blood (EDTA)','2-4 hours',
   'Haemoglobin, red-cell indices, total and differential white-cell count, platelets and a morphology note.'),
  ('LAB-HEM-02','ESR','Erythrocyte Sedimentation Rate','HEMATOLOGY',2500,'Whole Blood (Sodium Citrate - Black Top)','1.5 hours',
   'Nonspecific marker of systemic inflammation and active infection.'),
  ('LAB-HEM-03','COAG','Coagulation Profile (PT/INR & aPTT)','HEMATOLOGY',7500,'Citrated Plasma (Blue Top)','3 hours',
   'Extrinsic and intrinsic coagulation cascade screening.'),
  ('LAB-MIC-01','URC','Urine Culture','MICROBIOLOGY',6000,'Urine (sterile container)','48-72 hours',
   'Quantitative urine culture with the organism isolated and its antibiotic susceptibility pattern.'),
  ('LAB-MIC-02','URINE_MCS','Urine Microscopy, Culture & Sensitivity','MICROBIOLOGY',6000,'Clean Catch Mid-Stream Urine (Sterile Cup)','48 hours',
   'Direct urinalysis followed by microbiological agar culture and antibiotic susceptibility profiling.'),
  ('LAB-MIC-03','STOOL_TEST','Stool Routine Microscopy & Occult Blood','MICROBIOLOGY',3500,'Fresh Stool Specimen','2 hours',
   'Macroscopic and microscopic examination for parasites, and fecal occult hemoglobin.'),
  ('LAB-MIC-04','MAL_TEST','Malaria Parasite Screen (Thick & Thin Film / RDT)','MICROBIOLOGY',3000,'Capillary or EDTA Whole Blood','1 hour',
   'Giemsa-stained thick and thin films for species and density, with a PfHRP2 rapid diagnostic test.'),
  ('LAB-CHE-01','LFT','Liver Function Tests (Hepatic Panel)','CHEMICAL_PATHOLOGY',7000,'Serum (Gold/Red Top SST)','3 hours',
   'Enzymatic and synthetic functional profile of hepatic parenchyma.'),
  ('LAB-CHE-02','UE_CREAT','Urea, Electrolytes & Serum Creatinine (Renal Profile)','CHEMICAL_PATHOLOGY',6500,'Serum (Gold/Red Top SST)','3 hours',
   'Renal clearance, estimated glomerular filtration, and systemic electrolyte homeostasis.'),
  ('LAB-CHE-03','HBA1C','Glycated Hemoglobin (HbA1c)','CHEMICAL_PATHOLOGY',6000,'Whole Blood (EDTA)','2 hours',
   'Long-term glycemic control over the preceding 90-120 days.'),
  ('LAB-CHE-04','LIPID','Fasting Lipid Panel','CHEMICAL_PATHOLOGY',6500,'Serum (Fasting 12h)','3 hours',
   'Cardiovascular atherosclerotic risk screening.'),
  ('LAB-CHP-01','EUC','Electrolytes, Urea & Creatinine','CHEMICAL_PATHOLOGY',5500,'Serum (plain tube)','4-6 hours',
   'Electrolyte and renal analyte panel reported without the indices.'),
  ('LAB-HIS-01','HPE','Histopathology Examination','HISTOPATHOLOGY',25000,'Tissue in formalin','5-7 days',
   'Gross description, microscopic examination, pathological diagnosis, and margin status.'),
  ('LAB-HIS-02','PAP_SMEAR','Cervical Liquid-Based Cytology (Pap Smear)','HISTOPATHOLOGY',9000,'Endocervical Brush Vial Specimen','3 days',
   'Screening for epithelial cervical dysplasia according to the Bethesda classification.'),
  ('LAB-MOL-01','PCR','Polymerase Chain Reaction','MOLECULAR',30000,'Swab / Blood','24-48 hours',
   'Nucleic-acid amplification with the target, assay, interpretation, cycle threshold and quantitation recorded.')
ON CONFLICT (id) DO NOTHING;

-- HEMATOLOGY -----------------------------------------------------------------

INSERT INTO lab_parameters (id, investigation_id, name, unit, reference_range, ref_low, ref_high, sort_order, result_type, options) VALUES
  ('LAB-HEM-01.p_hb','LAB-HEM-01','Hemoglobin (Hb)','g/dL','12.0 - 17.5',12.0,17.5,10,'numeric','{}'),
  ('LAB-HEM-01.p_rbc','LAB-HEM-01','Red Blood Cell Count (RBC)','x10^12/L','4.5 - 6.5',4.5,6.5,20,'numeric','{}'),
  ('LAB-HEM-01.p_pcv','LAB-HEM-01','Packed Cell Volume (PCV)','%','36.0 - 52.0',36.0,52.0,30,'numeric','{}'),
  ('LAB-HEM-01.p_mcv','LAB-HEM-01','Mean Corpuscular Volume (MCV)','fL','80.0 - 100.0',80.0,100.0,40,'numeric','{}'),
  ('LAB-HEM-01.p_mch','LAB-HEM-01','Mean Corpuscular Hemoglobin (MCH)','pg','27.0 - 33.0',27.0,33.0,50,'numeric','{}'),
  ('LAB-HEM-01.p_mchc','LAB-HEM-01','Mean Corpuscular Hemoglobin Concentration (MCHC)','g/dL','32.0 - 36.0',32.0,36.0,60,'numeric','{}'),
  ('LAB-HEM-01.p_rdw','LAB-HEM-01','Red Cell Distribution Width (RDW)','%','11.0 - 14.0',11.0,14.0,70,'numeric','{}'),
  ('LAB-HEM-01.p_wbc','LAB-HEM-01','Total White Blood Cell Count (WBC)','x10^9/L','4.0 - 11.0',4.0,11.0,80,'numeric','{}'),
  ('LAB-HEM-01.p_neut','LAB-HEM-01','Neutrophils (Neutrophil %)','%','40 - 75',40,75,90,'numeric','{}'),
  ('LAB-HEM-01.p_lymph','LAB-HEM-01','Lymphocytes (Lymphocyte %)','%','20 - 45',20,45,100,'numeric','{}'),
  ('LAB-HEM-01.p_mono','LAB-HEM-01','Monocytes (Monocyte %)','%','2 - 10',2,10,110,'numeric','{}'),
  ('LAB-HEM-01.p_eos','LAB-HEM-01','Eosinophils (Eosinophil %)','%','1 - 6',1,6,120,'numeric','{}'),
  ('LAB-HEM-01.p_baso','LAB-HEM-01','Basophils (Basophil %)','%','0 - 2',0,2,130,'numeric','{}'),
  ('LAB-HEM-01.p_plt','LAB-HEM-01','Platelet Count','x10^9/L','150 - 450',150,450,140,'numeric','{}'),
  ('LAB-HEM-01.p_mpv','LAB-HEM-01','Mean Platelet Volume (MPV)','fL','7.0 - 12.0',7.0,12.0,150,'numeric','{}'),
  ('LAB-HEM-01.p_morph','LAB-HEM-01','Red Cell Morphology & Comment','-','Normochromic normocytes',NULL,NULL,160,'text','{}'),
  ('LAB-HEM-02.p_esr','LAB-HEM-02','Westergren ESR (1 hour)','mm/hr','0 - 20',0,20,10,'numeric','{}'),
  ('LAB-HEM-03.p_pt','LAB-HEM-03','Prothrombin Time (PT)','seconds','11.0 - 14.0',11.0,14.0,10,'numeric','{}'),
  ('LAB-HEM-03.p_inr','LAB-HEM-03','International Normalized Ratio (INR)','ratio','0.8 - 1.2',0.8,1.2,20,'numeric','{}'),
  ('LAB-HEM-03.p_aptt','LAB-HEM-03','Activated Partial Thromboplastin Time (aPTT)','seconds','25.0 - 35.0',25.0,35.0,30,'numeric','{}')
ON CONFLICT (id) DO NOTHING;

-- MICROBIOLOGY ---------------------------------------------------------------

INSERT INTO lab_parameters (id, investigation_id, name, unit, reference_range, ref_low, ref_high, sort_order, result_type, options) VALUES
  ('LAB-MIC-01.p_culture_growth','LAB-MIC-01','Quantitative Culture (Colony Count)','CFU/mL','< 100000',NULL,100000,10,'numeric','{}'),
  ('LAB-MIC-01.p_isolate','LAB-MIC-01','Organism Isolated','-','No growth',NULL,NULL,20,'text','{}'),
  ('LAB-MIC-01.p_sens_interp','LAB-MIC-01','Sensitivity Interpretation','-','Sensitive (S)',NULL,NULL,30,'select',
   '{Sensitive (S),Intermediate (I),Resistant (R)}'),
  ('LAB-MIC-01.p_sens_pattern','LAB-MIC-01','Antibiotic Susceptibility Pattern','-','Record each drug as S, I or R',NULL,NULL,40,'text','{}'),
  ('LAB-MIC-02.p_appearance','LAB-MIC-02','Appearance & Color','-','Clear Straw',NULL,NULL,10,'text','{}'),
  ('LAB-MIC-02.p_wbc_hpf','LAB-MIC-02','WBC (Pus Cells)','/HPF','0 - 5',0,5,20,'numeric','{}'),
  ('LAB-MIC-02.p_rbc_hpf','LAB-MIC-02','RBCs','/HPF','0 - 2',0,2,30,'numeric','{}'),
  ('LAB-MIC-02.p_culture_growth','LAB-MIC-02','Bacterial Colony Count','CFU/mL','< 100000',NULL,100000,40,'numeric','{}'),
  ('LAB-MIC-02.p_isolate','LAB-MIC-02','Isolated Pathogen','-','None',NULL,NULL,50,'text','{}'),
  ('LAB-MIC-02.p_sens_interp','LAB-MIC-02','Sensitivity Interpretation','-','Sensitive (S)',NULL,NULL,60,'select',
   '{Sensitive (S),Intermediate (I),Resistant (R)}'),
  ('LAB-MIC-02.p_sens_pattern','LAB-MIC-02','Antibiotic Susceptibility Pattern','-','Record each drug as S, I or R',NULL,NULL,70,'text','{}'),
  ('LAB-MIC-03.p_macro','LAB-MIC-03','Macroscopic Examination','-','Formed, brown, no mucus or blood',NULL,NULL,10,'text','{}'),
  ('LAB-MIC-03.p_ova_cysts','LAB-MIC-03','Microscopic Ova / Cysts / Trophozoites','-','None Seen',NULL,NULL,20,'text','{}'),
  ('LAB-MIC-03.p_fob','LAB-MIC-03','Fecal Occult Blood (FOB)','-','Negative',NULL,NULL,30,'reactive',
   '{Negative,Positive}'),
  ('LAB-MIC-04.p_mp_density','LAB-MIC-04','Malaria Parasite Density','parasites/uL','0 - 0',0,0,10,'numeric','{}'),
  ('LAB-MIC-04.p_species','LAB-MIC-04','Plasmodium Species Identified','-','None',NULL,NULL,20,'select',
   '{None,P. falciparum,P. vivax,P. ovale,P. malariae,P. knowlesi,Mixed infection}'),
  ('LAB-MIC-04.p_stage','LAB-MIC-04','Parasite Stage Seen','-','None seen',NULL,NULL,30,'select',
   '{None seen,Ring forms,Trophozoites,Schizonts,Gametocytes}'),
  ('LAB-MIC-04.p_rdt','LAB-MIC-04','PfHRP2 Rapid Diagnostic Test','-','Negative',NULL,NULL,40,'reactive',
   '{Negative,Positive (Pf),Invalid - repeat test}')
ON CONFLICT (id) DO NOTHING;

-- CHEMICAL PATHOLOGY ---------------------------------------------------------

INSERT INTO lab_parameters (id, investigation_id, name, unit, reference_range, ref_low, ref_high, sort_order, result_type, options) VALUES
  ('LAB-CHE-01.p_alt','LAB-CHE-01','Alanine Aminotransferase (ALT/SGPT)','U/L','7 - 45',7,45,10,'numeric','{}'),
  ('LAB-CHE-01.p_ast','LAB-CHE-01','Aspartate Aminotransferase (AST/SGOT)','U/L','8 - 40',8,40,20,'numeric','{}'),
  ('LAB-CHE-01.p_alp','LAB-CHE-01','Alkaline Phosphatase (ALP)','U/L','40 - 130',40,130,30,'numeric','{}'),
  ('LAB-CHE-01.p_ggt','LAB-CHE-01','Gamma-Glutamyl Transferase (GGT)','U/L','10 - 71',10,71,40,'numeric','{}'),
  ('LAB-CHE-01.p_tbil','LAB-CHE-01','Total Bilirubin','mg/dL','0.2 - 1.2',0.2,1.2,50,'numeric','{}'),
  ('LAB-CHE-01.p_dbil','LAB-CHE-01','Direct (Conjugated) Bilirubin','mg/dL','0.0 - 0.3',0.0,0.3,60,'numeric','{}'),
  ('LAB-CHE-01.p_tprot','LAB-CHE-01','Total Serum Protein','g/dL','6.4 - 8.3',6.4,8.3,70,'numeric','{}'),
  ('LAB-CHE-01.p_alb','LAB-CHE-01','Serum Albumin','g/dL','3.5 - 5.0',3.5,5.0,80,'numeric','{}'),
  ('LAB-CHE-02.p_sodium','LAB-CHE-02','Sodium (Na+)','mmol/L','135 - 145',135,145,10,'numeric','{}'),
  ('LAB-CHE-02.p_potassium','LAB-CHE-02','Potassium (K+)','mmol/L','3.5 - 5.1',3.5,5.1,20,'numeric','{}'),
  ('LAB-CHE-02.p_chloride','LAB-CHE-02','Chloride (Cl-)','mmol/L','98 - 107',98,107,30,'numeric','{}'),
  ('LAB-CHE-02.p_bicarb','LAB-CHE-02','Bicarbonate (HCO3-)','mmol/L','22 - 29',22,29,40,'numeric','{}'),
  ('LAB-CHE-02.p_urea','LAB-CHE-02','Blood Urea Nitrogen (BUN)','mg/dL','7 - 20',7,20,50,'numeric','{}'),
  ('LAB-CHE-02.p_creat','LAB-CHE-02','Serum Creatinine','mg/dL','0.6 - 1.3',0.6,1.3,60,'numeric','{}'),
  ('LAB-CHE-02.p_egfr','LAB-CHE-02','Estimated Glomerular Filtration Rate (eGFR)','mL/min/1.73m2','> 90',90,NULL,70,'numeric','{}'),
  ('LAB-CHE-03.p_hba1c','LAB-CHE-03','HbA1c Percentage','%','4.0 - 5.6',4.0,5.6,10,'numeric','{}'),
  ('LAB-CHE-03.p_eag','LAB-CHE-03','Estimated Average Glucose (eAG)','mg/dL','70 - 114',70,114,20,'numeric','{}'),
  ('LAB-CHE-04.p_tchol','LAB-CHE-04','Total Cholesterol','mg/dL','< 200',NULL,200,10,'numeric','{}'),
  ('LAB-CHE-04.p_ldl','LAB-CHE-04','LDL Cholesterol (Calculated)','mg/dL','< 100',NULL,100,20,'numeric','{}'),
  ('LAB-CHE-04.p_hdl','LAB-CHE-04','HDL Cholesterol','mg/dL','> 40',40,NULL,30,'numeric','{}'),
  ('LAB-CHE-04.p_tg','LAB-CHE-04','Serum Triglycerides','mg/dL','< 150',NULL,150,40,'numeric','{}'),
  ('LAB-CHP-01.p_sodium','LAB-CHP-01','Sodium (Na+)','mmol/L','135 - 145',135,145,10,'numeric','{}'),
  ('LAB-CHP-01.p_potassium','LAB-CHP-01','Potassium (K+)','mmol/L','3.5 - 5.1',3.5,5.1,20,'numeric','{}'),
  ('LAB-CHP-01.p_chloride','LAB-CHP-01','Chloride (Cl-)','mmol/L','98 - 107',98,107,30,'numeric','{}'),
  ('LAB-CHP-01.p_bicarb','LAB-CHP-01','Bicarbonate (HCO3-)','mmol/L','22 - 29',22,29,40,'numeric','{}'),
  ('LAB-CHP-01.p_urea','LAB-CHP-01','Blood Urea Nitrogen (BUN)','mg/dL','7 - 20',7,20,50,'numeric','{}'),
  ('LAB-CHP-01.p_creat','LAB-CHP-01','Serum Creatinine','mg/dL','0.6 - 1.3',0.6,1.3,60,'numeric','{}')
ON CONFLICT (id) DO NOTHING;

-- HISTOPATHOLOGY AND MOLECULAR -----------------------------------------------

INSERT INTO lab_parameters (id, investigation_id, name, unit, reference_range, ref_low, ref_high, sort_order, result_type, options) VALUES
  ('LAB-HIS-01.p_gross','LAB-HIS-01','Macroscopic / Gross Description','-','Descriptive',NULL,NULL,10,'text','{}'),
  ('LAB-HIS-01.p_micro','LAB-HIS-01','Microscopic Examination','-','Descriptive',NULL,NULL,20,'text','{}'),
  ('LAB-HIS-01.p_diagnosis','LAB-HIS-01','Pathological Diagnosis','-','Benign / Malignant classification',NULL,NULL,30,'text','{}'),
  ('LAB-HIS-01.p_margins','LAB-HIS-01','Surgical Resection Margins','-','Clear',NULL,NULL,40,'select',
   '{Clear,Close (<1mm),Involved,Not applicable}'),
  ('LAB-HIS-01.p_grade','LAB-HIS-01','Tumour Grade / Differentiation','-','Not graded',NULL,NULL,50,'text','{}'),
  ('LAB-HIS-02.p_adequacy','LAB-HIS-02','Specimen Adequacy','-','Satisfactory for evaluation',NULL,NULL,10,'select',
   '{Satisfactory for evaluation,Satisfactory but limited by inflammation,Unsatisfactory - repeat in 3 months}'),
  ('LAB-HIS-02.p_bethesda','LAB-HIS-02','Bethesda Category Classification (NILM = Negative for Intraepithelial Lesion or Malignancy)','-','NILM',NULL,NULL,20,'select',
   '{NILM,ASC-US,ASC-H,LSIL,HSIL,Atypical glandular cells,Malignant,Insufficient sample}'),
  ('LAB-HIS-02.p_cyto_comments','LAB-HIS-02','Cytotechnologist / Pathologist Remarks','-','No atypia',NULL,NULL,30,'text','{}'),
  ('LAB-MOL-01.p_target','LAB-MOL-01','Molecular Target / Gene Assayed','-','Name the target assayed',NULL,NULL,10,'text','{}'),
  ('LAB-MOL-01.p_tech','LAB-MOL-01','Assay Platform / Method','-','Name the platform',NULL,NULL,20,'text','{}'),
  ('LAB-MOL-01.p_result','LAB-MOL-01','Result Interpretation','-','Not detected',NULL,NULL,30,'select',
   '{Not detected,Detected,Equivocal / inconclusive,Insufficient sample for testing,Invalid - repeat sample}'),
  ('LAB-MOL-01.p_ct','LAB-MOL-01','Cycle Threshold (Ct / Cq)','cycles','Not applicable',NULL,NULL,40,'numeric','{}'),
  ('LAB-MOL-01.p_load','LAB-MOL-01','Viral Load / Quantitation','copies/mL','Below detection limit',NULL,NULL,50,'text','{}'),
  ('LAB-MOL-01.p_genotype','LAB-MOL-01','Genotype / Variant Identified','-','Not applicable',NULL,NULL,60,'text','{}')
ON CONFLICT (id) DO NOTHING;

INSERT INTO medications (id, name, generic_name, category, dosage_form, strength, unit_price, current_stock, min_stock_alert, dispensing_unit) VALUES
  ('MED-001','Paracetamol 500mg','Paracetamol','Analgesics / Antipyretics','Tablet','500 mg',100,200,30,'Tablet'),
  ('MED-002','Amoxicillin 500mg','Amoxicillin','Antibiotics','Capsule','500 mg',250,150,25,'Capsule'),
  ('MED-003','Artemether/Lumefantrine 80/480mg','Artemether + Lumefantrine','Antimalarials','Tablet','80/480 mg',1200,100,20,'Tablet')
ON CONFLICT (id) DO NOTHING;

INSERT INTO clinical_consumables (id, name, category, unit, current_stock, min_alert_level, unit_price, cost_price) VALUES
  ('CSM-001','Disposable Examination Gloves (Latex Free, Box of 100)','Nursing','Boxes',120,20,3500,2400),
  ('CSM-002','Disposable Hypodermic Syringes 5ml with 21G Needle (Box of 100)','Nursing','Boxes',85,15,4500,3100),
  ('CSM-008','Medical Ultrasound Acoustic Coupling Gel (5 Litre Dispenser)','Radiology','Gallons',18,4,14000,9500),
  ('CSM-010','TENS / EMS Self-Adhesive Electrotherapy Gel Pads (Pack of 4)','Physiotherapy','Packs',30,6,3800,2500),
  ('CSM-012','Vacutainer EDTA Blood Collection Tubes 4ml (Pack of 100)','Laboratory','Packs',45,10,12000,8500),
  ('CSM-015','Pharmacy Dispensing Envelopes Small (Pack of 500)','Pharmacy','Packs',25,6,3500,2200)
ON CONFLICT (id) DO NOTHING;

-- ============================================================================
-- End of FatClinic schema.
-- ============================================================================
