export type UserRole = 
  | 'ADMINISTRATOR' 
  | 'PHYSICIAN' 
  | 'NURSE' 
  | 'LAB_SCIENTIST' 
  | 'PHARMACIST' 
  | 'RADIOLOGIST'
  | 'PHYSIOTHERAPIST'
  | 'FRONT_DESK' 
  | 'BILLING_OFFICER';

export interface CustomRole {
  id: string;
  name: string;
  description: string;
  permissions: string[];
  createdAt: string;
  createdBy: string;
}

export interface User {
  id: string;
  name: string;
  /** Always stored lowercase: see the `users` mapper in sync.ts. */
  email: string;
  role: UserRole;
  department: string;
  avatar: string;
  pin: string; // 4-digit device PIN: a screen lock, not a login credential
  customRoleId?: string; // assigned granular access-control role (Admin assigns)
  /**
   * Advisory flag for the sign-in UI. The password it originally referred to
   * belongs to Supabase Auth, which is the only place a credential now lives -
   * so there is nothing for the app to compare or store. `User` deliberately has
   * no `password` field: `public.users` has no such column, and a field that
   * cannot be written to the database is a field that will end up in
   * localStorage instead. Use `supabase.auth` (see src/services/auth.ts).
   */
  mustChangePassword?: boolean;
  /**
   * The Supabase Auth account this profile signs in as, or undefined if none
   * exists yet.
   *
   * Read-only, and deliberately never written back: the `staff-accounts` Edge
   * Function is the only thing that sets it, because linking a profile to an
   * account is a privileged act. Carrying it here is what lets an administrator
   * see at a glance who can actually sign in, instead of discovering it by
   * pressing "reset" on somebody who was never issued an account.
   *
   * It is not a secret - RLS already lets any member of staff read the whole
   * `users` row, this column included - and it grants nothing on its own. A
   * valid JWT is still required, and that is resolved by email in SQL.
   */
  authUserId?: string;
  /**
   * May this person recover their own password by email?
   *
   * An administrator can always do this. A clinician cannot, unless the column
   * `users.allow_password_reset_email` is TRUE for them, which is the clinic
   * saying they do not have to phone anyone for a new password. False for
   * everyone by default, including administrators, so nobody gets self-service by
   * accident.
   *
   * READ-ONLY IN THE APP, and that is not an oversight. This is a permission
   * about an account the person currently cannot reach, so it is granted from the
   * database - `npm run staff:self-reset -- --grant USR-004` - and this field is
   * only ever read from the server. It is omitted from every write out of the
   * browser, so a stale local copy cannot grant or revoke it, and no screen in
   * the app sets it.
   *
   * `must_change_password` sits beside it for the same reason: the server sets
   * both, and the register is the record.
   */
  allowPasswordResetEmail?: boolean;
  active: boolean;
}

export interface Patient {
  id: string; // Hospital Number e.g. FC-2026-00101
  firstName: string;
  middleName?: string;
  lastName: string;
  dob: string;
  age: number;
  sex: 'Male' | 'Female' | 'Other';
  phone: string;
  email?: string;
  address: string;
  nextOfKin: string;
  emergencyContact: string;
  occupation?: string;
  bloodGroup?: string;
  genotype?: string;
  allergies: string[];
  alerts: string[];
  registeredAt: string;
}

export interface Visit {
  id: string;
  patientId: string;
  visitDate: string; // YYYY-MM-DD
  visitTime: string; // HH:mm
  visitType: 'New Visit' | 'Follow-up' | 'Emergency' | 'Routine';
  /**
   * The exact visit-type catalogue entry chosen at the front desk, e.g.
   * "New patient registration - Medical". `visitType` stays the four-value
   * clinical classification the rest of the workflow understands; this preserves
   * the priced name that was selected and billed.
   */
  visitTypeName?: string;
  /**
   * When Front Desk signed this visit in at Patient Register → New Visit and
   * who confirmed it. A visit without this stamp (registration no longer
   * creates one, and a doctor's scheduled follow-up starts without it) has
   * not been confirmed yet, and no clinical stage — nursing vitals, doctor,
   * laboratory, pharmacy, radiology, physiotherapy — may attend to it until
   * Front Desk stamps it. Visits created by the priced flow before this stamp
   * existed carry `visitTypeName` instead, which `isFrontDeskConfirmed`
   * treats as the same confirmation.
   */
  frontDeskConfirmedAt?: string;
  frontDeskConfirmedBy?: string;
  status: 
    | 'Awaiting Vitals' 
    | 'With Nurse' 
    | 'Awaiting Physician' 
    | 'With Doctor'
    | 'In Consultation' 
    | 'Awaiting Lab' 
    | 'Awaiting Pharmacy' 
    | 'Awaiting Payment' 
    | 'Admitted'
    | 'Treated'
    | 'Discharged'
    | 'Completed';
  attendingPhysicianId?: string;
  attendingNurseId?: string;
  reasonForVisit?: string;
  notes?: string;
  ward?: string; // specified on admission (e.g. Male General Ward)
  admittedAt?: string;
  admittedBy?: string;
  dischargedAt?: string;
}

/**
 * Wards, as the database stores them.
 *
 * `code` is the stable identifier persisted in `visits.ward` and referenced by
 * the `wards` table primary key; `name` is display text and may be reworded
 * without touching clinical history. Mirrors the `wards` seed in
 * database/fatclinic.sql.
 */
export const WARD_OPTIONS: ReadonlyArray<{ code: string; name: string }> = [
  { code: 'MALE-GEN', name: 'Male General Ward' },
  { code: 'FEM-GEN', name: 'Female General Ward' },
  { code: 'PAED', name: 'Pediatric Ward' },
  { code: 'MAT', name: 'Maternity Ward' },
  { code: 'NICU', name: 'Neonatal (NICU)' },
  { code: 'ICU', name: 'Intensive Care (ICU)' },
  { code: 'EMR', name: 'Emergency Ward' },
  { code: 'ISO', name: 'Isolation Ward' },
  { code: 'PVT', name: 'Private / Single Room' },
  { code: 'DAY', name: 'Day-Care / Observation' }
];

/** Ward codes, for storage and comparisons. */
export const WARDS: string[] = WARD_OPTIONS.map(w => w.code);

const WARD_NAME_BY_CODE = new Map(WARD_OPTIONS.map(w => [w.code, w.name]));

/** Display name for a ward code. Falls back to the code for unknown values. */
export function wardName(code?: string | null): string {
  if (!code) return 'Unspecified ward';
  return WARD_NAME_BY_CODE.get(code) ?? code;
}

export interface Vitals {
  id: string;
  visitId: string;
  patientId: string;
  recordedAt: string;
  nurseId: string;
  nurseName: string;
  temperature: number; // °C
  systolicBp: number; // mmHg
  diastolicBp: number; // mmHg
  pulse: number; // bpm
  respiratoryRate: number; // breaths/min
  spo2: number; // %
  weight: number; // kg
  height: number; // meters (e.g. 1.75)
  bmi: number; // kg/m² auto-calculated
  bmiCategory: 'Underweight' | 'Normal' | 'Overweight' | 'Obese Class I' | 'Obese Class II' | 'Obese Class III';
  painScore?: number; // 0-10
  nursingNotes?: string;
  nursingCarePlan?: string;
  nursingProcedures?: string[];
  alerts?: string[];
}

export interface PhysicalExamination {
  general: string;
  cardiovascular: string;
  respiratory: string;
  abdomen: string;
  neurological: string;
  musculoskeletal: string;
  other: string;
}

export interface ClinicalDiagnosis {
  id: string;
  code: string; // ICD-10 e.g. B50.9
  description: string;
  type: 'Primary' | 'Secondary';
}

export interface Consultation {
  id: string;
  visitId: string;
  patientId: string;
  physicianId: string;
  physicianName: string;
  consultationDate: string;
  presentingComplaint: string;
  historyOfPresentingComplaint: string;
  pastMedicalHistory: string;
  surgicalHistory: string;
  drugHistory: string;
  familyHistory: string;
  socialHistory: string;
  allergyHistory: string;
  physicalExamination: PhysicalExamination;
  clinicalFindings: string;
  assessment: string;
  diagnoses: ClinicalDiagnosis[];
  plan: string;
  followUpDate?: string;
  clinicalNotes: string;
}

export type LabCategory = 
  | 'HEMATOLOGY' 
  | 'MICROBIOLOGY' 
  | 'CHEMICAL_PATHOLOGY' 
  | 'HISTOPATHOLOGY'
  | 'MOLECULAR';

/**
 * One analyte of an investigation's panel.
 *
 * A Full Blood Count carries sixteen of these; an investigation with none can
 * only be recorded as free text, which is why every catalogue entry seeded by
 * `database/fatclinic.sql` has at least one.
 */
export interface LabParameterTemplate {
  /** Namespaced by its investigation (`LAB-HEM-01.p_hb`), so one analyte can appear on more than one panel. */
  id: string;
  name: string;
  unit: string;
  /** The range as printed on the report. Prose is allowed and normal for a non-numeric analyte. */
  referenceRange: string;
  /** Lower bound of the reference interval, or null when there is none. Decides Low. */
  refLow?: number | null;
  /** Upper bound of the reference interval, or null when there is none. Decides High. */
  refHigh?: number | null;
  /** Position on the panel and on the report. */
  sortOrder?: number;
  resultType: 'numeric' | 'text' | 'select' | 'reactive';
  /** The values offered as a dropdown. The FIRST entry is the normal or negative one. */
  options?: string[];
}

export interface LabInvestigationDefinition {
  id: string;
  code: string;
  name: string;
  category: LabCategory;
  price: number;
  sampleType: string;
  turnaroundTime: string;
  parameters: LabParameterTemplate[];
  description?: string;
}

export interface LabResultValue {
  parameterId: string;
  parameterName: string;
  value: string;
  unit: string;
  referenceRange: string;
  flag: 'Normal' | 'Low' | 'High' | 'Critical' | 'Abnormal';
}

export type LabTestStatus = 
  | 'Requested' 
  | 'Paid' 
  | 'Sample Collected' 
  | 'Processing' 
  | 'Result Entered' 
  | 'Verified' 
  | 'Released';

export interface LabTestOrder {
  id: string;
  testDefinitionId: string;
  testName: string;
  category: LabCategory;
  price: number;
  sampleType: string;
  status: LabTestStatus;
  collectedAt?: string;
  scientistId?: string;
  scientistName?: string;
  verifiedBy?: string;
  releasedAt?: string;
  results?: LabResultValue[];
  comments?: string;
  criticalAlert?: boolean;
}

export interface LabRequest {
  id: string;
  visitId: string;
  patientId: string;
  physicianId: string;
  physicianName: string;
  requestedAt: string;
  priority: 'Routine' | 'Urgent' | 'STAT';
  clinicalIndication?: string;
  tests: LabTestOrder[];
  paymentStatus: 'Unpaid' | 'Paid';
  totalPrice: number;
}

export interface PrescriptionItem {
  id: string;
  medicationId: string;
  medicationName: string;
  dosage: string;
  route: string;
  frequency: string;
  duration: string;
  quantityPrescribed: number;
  quantityDispensed: number;
  unitPrice: number;
  totalPrice: number;
  instructions: string;
  dispenseStatus: 'Pending' | 'Dispensed' | 'Partially Dispensed' | 'Out of Stock';
  pharmacistNotes?: string;
  dispensedAt?: string; // last dispense timestamp (ISO)
}

export interface Prescription {
  id: string;
  visitId: string;
  patientId: string;
  physicianId: string;
  physicianName: string;
  prescribedAt: string;
  status: 'Pending' | 'Partially Dispensed' | 'Completed' | 'Cancelled';
  items: PrescriptionItem[];
  totalPrice: number;
}

export interface Medication {
  id: string;
  name: string;
  genericName: string;
  category: string;
  dosageForm: string;
  strength: string;
  unitPrice: number;
  currentStock: number;
  minStockAlert: number;
  dispensingUnit: string;
}

export interface MedicationRequest {
  id: string;
  medicationId: string;
  medicationName: string;
  quantityRequested: number;
  requestedBy: string;
  requestedAt: string;
  status: 'Pending' | 'Approved' | 'Dispatched';
  urgency: 'Routine' | 'Urgent';
}

export interface ServicePriceItem {
  id: string;
  name: string;
  category: 'Consultation' | 'Laboratory' | 'Pharmacy' | 'Nursing' | 'Procedure' | 'Other';
  price: number;
  active: boolean;
  effectiveDate: string;
  /**
   * True when this catalogue row is a Front Desk visit type. Visit types are
   * ordinary service prices, so they inherit the same Admin editor and sync
   * path, but they are listed as booking choices on Patient Register -> New
   * Visit and are excluded from the general service picker.
   */
  isVisitType?: boolean;
}

export interface InvoiceItem {
  id: string;
  serviceCategory: 'Consultation' | 'Laboratory' | 'Pharmacy' | 'Nursing' | 'Procedure' | 'Other';
  description: string;
  quantity: number;
  unitPrice: number;
  totalPrice: number;
  referenceId?: string;
}

export interface PaymentRecord {
  id: string;
  receiptNumber: string;
  paidAt: string;
  amount: number;
  paymentMethod: 'Cash' | 'Transfer' | 'POS' | 'Card' | 'Insurance';
  receivedBy: string;
  bankName?: string;
  transactionReference?: string;
}

export interface Invoice {
  id: string;
  visitId: string;
  patientId: string;
  date: string;
  items: InvoiceItem[];
  subtotal: number;
  discount: number;
  total: number;
  paidAmount: number;
  balance: number;
  paymentStatus: 'Unpaid' | 'Partially Paid' | 'Paid' | 'Refunded';
  payments: PaymentRecord[];
  requirePrepayment?: boolean;
}

export interface OnlineBooking {
  id: string;
  patientCode: string; // e.g. REG-7821
  firstName: string;
  middleName?: string;
  lastName: string;
  dob: string;
  age: number;
  sex: 'Male' | 'Female' | 'Other';
  phone: string;
  email?: string;
  address: string;
  reasonForAppointment: string;
  preferredDate: string;
  preferredTime: string;
  bookedAt: string;
  status: 'Pending Arrival' | 'Completed' | 'Cancelled';
}

export interface LabStockItem {
  id: string;
  name: string;
  category: 'Reagents' | 'Consumables' | 'Tubes' | 'Kits' | 'Stains';
  currentStock: number;
  unit: string;
  unitCost: number;
  minAlertLevel: number;
  lastUsedAt?: string;
}

export interface LabStockRequest {
  id: string;
  itemId: string;
  itemName: string;
  quantityRequested: number;
  requestedBy: string;
  requestedAt: string;
  status: 'Pending' | 'Approved' | 'Dispatched';
  urgency: 'Routine' | 'Urgent';
}

export interface RadiologyOrder {
  id: string;
  visitId: string;
  patientId: string;
  orderedBy: string;
  orderedAt: string;
  modality: 'X-Ray' | 'Ultrasound' | 'CT Scan' | 'MRI' | 'Echocardiogram';
  investigationName: string;
  clinicalNotes?: string;
  findings?: string;
  impression?: string;
  reportedBy?: string;
  reportedAt?: string;
  filmSize?: string;
  contrastUsed?: boolean;
  price: number;
  status: 'Requested' | 'Completed' | 'Report Ready';
  invoiceId?: string;
}

export interface PhysiotherapyOrder {
  id: string;
  visitId: string;
  patientId: string;
  orderedBy: string;
  orderedAt: string;
  serviceName: string;
  category?: 'Musculoskeletal' | 'Neurological' | 'Sports' | 'Pediatric' | 'General';
  sessions: number;
  sessionsCompleted?: number;
  progressNotes?: string;
  treatedBy?: string;
  lastSessionDate?: string;
  price: number;
  clinicalIndication?: string;
  status: 'Requested' | 'In Progress' | 'Completed';
  invoiceId?: string;
}

export type ConsumableSection =
  | 'Nursing'
  | 'Consultation'
  | 'Surgical'
  | 'Emergency'
  | 'Radiology'
  | 'Physiotherapy'
  | 'Laboratory'
  | 'Pharmacy'
  | 'General';

export interface ClinicalConsumable {
  id: string;
  name: string;
  category: ConsumableSection;
  unit: string;
  currentStock: number;
  minAlertLevel: number;
  unitPrice: number;
  costPrice: number;
  lastUpdated: string;
}

export interface ConsumableStockRequest {
  id: string;
  consumableId: string;
  consumableName: string;
  section: string;
  quantityRequested: number;
  requestedBy: string;
  requestedAt: string;
  status: 'Pending' | 'Approved' | 'Dispatched';
  urgency: 'Routine' | 'Urgent';
}

export interface ConsumableUsageLog {
  id: string;
  consumableId: string;
  consumableName: string;
  section: string;
  quantityUsed: number;
  unitPrice: number;
  totalCharge: number;
  usedBy: string;
  usedAt: string;
  patientId?: string;
  visitId?: string;
  invoiceId?: string;
}

export type MainNavId = 
  | 'dashboard' 
  | 'patients' 
  | 'clinical' 
  | 'laboratory' 
  | 'pharmacy' 
  | 'radiology'
  | 'physiotherapy'
  | 'billing' 
  | 'analytics' 
  | 'ai' 
  | 'admin';

export interface AuditLog {
  id: string;
  timestamp: string;
  userId: string;
  userName: string;
  userRole: UserRole;
  patientId?: string;
  patientName?: string;
  action: string;
  category: 'PATIENT' | 'CLINICAL' | 'LABORATORY' | 'PHARMACY' | 'BILLING' | 'ADMIN';
  details: string;
  metadata?: Record<string, any>;
}

export interface ReceiptSettings {
  hospitalName: string;
  tagline: string;
  address: string;
  phone: string;
  email: string;
  footerMessage: string;
  termsLine: string;
  receiptPrefix: string;
  showReceiptCount: boolean;
  showPaymentMethod: boolean;
  showReceivedBy: boolean;
  showBankDetails: boolean;
  showInvoicePosition: boolean;
  showThankYou: boolean;
}

export interface SystemSettings {
  hospitalName: string;
  tagline: string;
  address: string;
  phone: string;
  email: string;
  currency: string; // e.g. '₦' or '$'
  currencyCode: string; // 'NGN' or 'USD'
  invoicePrefix: string;
  patientPrefix: string;
  inactivityTimeoutMinutes: number;
}
