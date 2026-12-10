import React, { useEffect, useMemo, useState } from 'react';
import { db } from '../../services/db';
import { useCurrentUser } from '../../context/AuthContext';
import { useAccess } from '../../hooks/useAccess';
import { useSyncDb } from '../../hooks/useSyncDb';
import { PatientRegistration } from '../patients/PatientRegistration';
import { OnlineBooking, Patient, ServicePriceItem } from '../../types';
import {
  AlertCircle,
  CalendarPlus,
  CheckCircle2,
  Phone,
  Receipt,
  Search,
  ShieldAlert,
  User,
  UserPlus,
  Wallet,
  X,
} from 'lucide-react';

interface FrontDeskNewVisitProps {
  /** Carried in when another screen asks to start a visit for this patient. */
  initialPatientId?: string;
  /** Carried in when Online Bookings hands a pending code to this screen. */
  initialBookingId?: string;
  onOpenProfile?: (patient: Patient) => void;
}

const VISIT_GROUPS = ['ALL', 'Medical', 'Surgical', 'Antenatal', 'Emergency', 'General'] as const;

function visitGroup(name: string): (typeof VISIT_GROUPS)[number] {
  const n = name.toLowerCase();
  if (n.includes('antenatal') || n.includes('postnatal') || n.includes('anc')) return 'Antenatal';
  if (n.includes('surgical')) return 'Surgical';
  if (n.includes('emergency')) return 'Emergency';
  if (n.includes('medical') || n.includes('follow-up') || n.includes('check-up')) return 'Medical';
  return 'General';
}

export const FrontDeskNewVisit: React.FC<FrontDeskNewVisitProps> = ({
  initialPatientId,
  initialBookingId,
  onOpenProfile,
}) => {
  const currentUser = useCurrentUser();
  const access = useAccess();
  const syncTick = useSyncDb();
  const settings = db.getSettings();

  const [query, setQuery] = useState('');
  const [selectedPatient, setSelectedPatient] = useState<Patient | null>(null);
  const [selectedBooking, setSelectedBooking] = useState<OnlineBooking | null>(null);
  const [selectedTypeId, setSelectedTypeId] = useState('');
  const [visitDate, setVisitDate] = useState(new Date().toISOString().split('T')[0]);
  // Confirmation defaults to the current date AND time; both are shown and
  // editable here because the stamp is what nursing and the doctor work from.
  const [visitTime, setVisitTime] = useState(new Date().toTimeString().slice(0, 5));
  const [reasonForVisit, setReasonForVisit] = useState('');
  const [typeGroup, setTypeGroup] = useState<(typeof VISIT_GROUPS)[number]>('ALL');
  const [typeSearch, setTypeSearch] = useState('');
  const [isRegistrationOpen, setIsRegistrationOpen] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [result, setResult] = useState<{
    patient: Patient;
    visitId: string;
    invoiceId: string;
    amount: number;
    typeName: string;
    confirmedExisting?: boolean;
  } | null>(null);

  const visitTypes = db.getVisitTypes();
  const chosenType = visitTypes.find(t => t.id === selectedTypeId) || null;

  // The timeline, Nursing and the directory can hand a patient to this screen.
  // Online Bookings hands over a pending code instead. Either way the person is
  // already selected, so the next action is the priced visit rather than a
  // second search.
  useEffect(() => {
    const booking = initialBookingId
      ? db.getOnlineBookings().find(b => b.id === initialBookingId && b.status === 'Pending Arrival')
      : null;
    if (booking) {
      setSelectedBooking(booking);
      setSelectedPatient(null);
      setQuery(booking.patientCode);
      setError(null);
      setResult(null);
      setSelectedTypeId(prev => prev || db.getVisitTypes()[0]?.id || '');
      return;
    }
    if (!initialPatientId) return;
    const patient = db.getPatientById(initialPatientId);
    if (!patient) return;
    setSelectedPatient(patient);
    setSelectedBooking(null);
    setError(null);
    setResult(null);
    setSelectedTypeId(prev => prev || db.getVisitTypes()[0]?.id || '');
  }, [initialPatientId, initialBookingId]);

  // A signed-in patient may already carry a visit that exists but was never
  // confirmed here — a doctor-scheduled follow-up that has come due, or a
  // leftover from before registration stopped minting visits. Confirming
  // that visit in place (stamp + priced type) is the normal path for them,
  // so it defaults on and can be unticked to start a separate new visit.
  const pendingVisit = selectedPatient && !selectedBooking
    ? (db.getVisits(selectedPatient.id).find(v =>
        !db.isVisitConfirmed(v) && !['Completed', 'Discharged', 'Treated'].includes(v.status)) || null)
    : null;
  const [confirmExisting, setConfirmExisting] = useState(false);
  useEffect(() => {
    setConfirmExisting(!!pendingVisit);
    // Keyed on the patient id only: toggling the box off must not be undone
    // by the next render recomputing the same pending visit.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [selectedPatient?.id]);

  const filteredTypes = useMemo(() => {
    const q = typeSearch.trim().toLowerCase();
    return visitTypes.filter(t => {
      const inGroup = typeGroup === 'ALL' || visitGroup(t.name) === typeGroup;
      const inSearch = !q || t.name.toLowerCase().includes(q);
      return inGroup && inSearch;
    });
  }, [visitTypes, typeGroup, typeSearch, syncTick]);

  const q = query.trim();
  const patientMatches = useMemo(() => {
    if (!q) return [];
    return db.searchPatients(q).slice(0, 6);
  }, [q, syncTick]);

  const bookingMatches = useMemo(() => {
    if (!q) return [];
    const needle = q.toLowerCase();
    return db.getOnlineBookings()
      .filter(b => b.status === 'Pending Arrival')
      .filter(b =>
        b.patientCode.toLowerCase().includes(needle) ||
        `${b.firstName} ${b.middleName || ''} ${b.lastName}`.toLowerCase().includes(needle) ||
        b.phone.includes(needle)
      )
      .slice(0, 4);
  }, [q, syncTick]);

  const pickPatient = (patient: Patient) => {
    setSelectedPatient(patient);
    setSelectedBooking(null);
    setError(null);
    setResult(null);
    if (!selectedTypeId && visitTypes[0]) setSelectedTypeId(visitTypes[0].id);
  };

  const pickBooking = (booking: OnlineBooking) => {
    setSelectedBooking(booking);
    setSelectedPatient(null);
    setError(null);
    setResult(null);
    if (!selectedTypeId && visitTypes[0]) setSelectedTypeId(visitTypes[0].id);
  };

  const clearSelection = () => {
    setSelectedPatient(null);
    setSelectedBooking(null);
    setSelectedTypeId('');
    setReasonForVisit('');
    setConfirmExisting(false);
    setError(null);
  };

  const canStart = access.canCreateVisit() && access.canAddBill();
  const ready = !!chosenType && (!!selectedPatient || !!selectedBooking) && canStart;

  const handleStartVisit = (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    if (!chosenType) {
      setError('Select a visit type first.');
      return;
    }
    if (!selectedPatient && !selectedBooking) {
      setError('Search for an existing patient, sign in an online booking code, or register a new patient.');
      return;
    }
    if (!access.canCreateVisit()) {
      setError('Your account needs the "Create visit / encounter tabs" permission.');
      return;
    }
    if (!access.canAddBill()) {
      setError('The visit type carries a fee, so your account also needs the "Add bill items" permission.');
      return;
    }

    try {
      const confirmingExisting = confirmExisting && !!pendingVisit && !!selectedPatient && !selectedBooking;
      const booked = confirmingExisting
        ? {
            patient: selectedPatient!,
            ...db.confirmVisitAtFrontDesk(pendingVisit!.id, chosenType.id, currentUser, {
              visitDate,
              visitTime,
              reasonForVisit: reasonForVisit.trim() || undefined,
            }),
          }
        : selectedBooking
          ? db.registerBookingAndStartVisit(selectedBooking.id, chosenType.id, currentUser, {
              visitDate,
              visitTime,
              reasonForVisit: reasonForVisit.trim() || chosenType.name,
            })
          : {
              patient: selectedPatient!,
              ...db.startVisitForPatient(selectedPatient!.id, chosenType.id, currentUser, {
                visitDate,
                visitTime,
                reasonForVisit: reasonForVisit.trim() || chosenType.name,
              }),
            };

      setResult({
        patient: booked.patient,
        visitId: booked.visit.id,
        invoiceId: booked.invoice.id,
        amount: booked.invoice.total,
        typeName: chosenType.name,
        confirmedExisting: confirmingExisting,
      });
      setSelectedPatient(null);
      setSelectedBooking(null);
      setSelectedTypeId('');
      setQuery('');
      setReasonForVisit('');
      setConfirmExisting(false);
      setVisitDate(new Date().toISOString().split('T')[0]);
      setVisitTime(new Date().toTimeString().slice(0, 5));
    } catch (err: any) {
      setError(err?.message || 'The visit could not be started.');
    }
  };

  return (
    <div className="h-full flex flex-col select-text overflow-y-auto p-4 md:p-6 space-y-4">
      {/* Header */}
      <div className="rounded-2xl bg-white dark:bg-dark-card border border-light-border dark:border-dark-border shadow-sm p-4 flex flex-wrap items-center justify-between gap-3 flex-shrink-0">
        <div className="flex items-center space-x-3">
          <span className="w-10 h-10 rounded-2xl bg-gradient-to-br from-blue-600 to-emerald-500 flex items-center justify-center shadow-sm">
            <CalendarPlus className="w-5 h-5 text-white" />
          </span>
          <div>
            <h2 className="text-base font-extrabold text-slate-900 dark:text-white">Patient Register → New Visit</h2>
            <p className="text-[11px] text-slate-500 dark:text-slate-400">
              Choose a priced visit type. The encounter starts and its fee is raised on the visit invoice immediately.
            </p>
          </div>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <span className="text-[10px] font-bold px-2.5 py-1 rounded-full bg-emerald-50 text-emerald-700 border border-emerald-200">
            {visitTypes.length} synced visit type{visitTypes.length === 1 ? '' : 's'}
          </span>
          <button
            type="button"
            onClick={() => setIsRegistrationOpen(true)}
            className="flex items-center space-x-1.5 px-3 py-1.5 rounded-xl text-xs font-bold bg-blue-50 text-blue-700 border border-blue-200 hover:bg-blue-100"
          >
            <UserPlus className="w-3.5 h-3.5" />
            <span>Register New Patient</span>
          </button>
        </div>
      </div>

      {result && (
        <div className="rounded-2xl bg-emerald-50 dark:bg-emerald-950/40 border border-emerald-300 dark:border-emerald-800 p-4 flex flex-wrap items-start justify-between gap-3">
          <div className="flex items-start space-x-2.5">
            <CheckCircle2 className="w-5 h-5 text-emerald-600 flex-shrink-0 mt-0.5" />
            <div className="text-xs">
              <p className="font-extrabold text-emerald-800 dark:text-emerald-200">
                {result.confirmedExisting ? 'Visit confirmed for' : 'Visit started for'} {result.patient.firstName} {result.patient.lastName} ({result.patient.id})
              </p>
              <p className="text-emerald-700 dark:text-emerald-300 mt-1">
                {result.typeName} • Visit <strong>{result.visitId}</strong> • {settings.currency}
                {result.amount.toLocaleString()} allocated to invoice <strong>{result.invoiceId}</strong>
              </p>
            </div>
          </div>
          <div className="flex items-center space-x-2">
            {onOpenProfile && (
              <button
                type="button"
                onClick={() => onOpenProfile(result.patient)}
                className="px-3 py-1.5 rounded-xl text-xs font-bold bg-white border border-emerald-200 text-emerald-700"
              >
                Open Profile
              </button>
            )}
            <button
              type="button"
              onClick={() => setResult(null)}
              className="p-1.5 rounded-lg text-emerald-700 hover:bg-emerald-100"
              title="Dismiss"
            >
              <X className="w-4 h-4" />
            </button>
          </div>
        </div>
      )}

      {error && (
        <div className="rounded-2xl bg-rose-50 dark:bg-rose-950/40 border border-rose-300 dark:border-rose-800 p-3 flex items-center space-x-2 text-xs font-bold text-rose-700 dark:text-rose-300">
          <AlertCircle className="w-4 h-4 flex-shrink-0" />
          <span>{error}</span>
        </div>
      )}

      <div className="grid grid-cols-1 xl:grid-cols-12 gap-4 items-start">
        {/* Patient / code lookup + booking summary */}
        <div className="xl:col-span-4 space-y-4">
          <div className="rounded-2xl bg-white dark:bg-dark-card border border-light-border dark:border-dark-border shadow-sm p-4 space-y-3">
            <div>
              <h3 className="text-xs font-extrabold uppercase tracking-wider text-slate-700 dark:text-slate-200">1. Sign In Patient</h3>
              <p className="text-[10px] text-slate-400 mt-0.5">Hospital number, online booking code, name or phone.</p>
            </div>
            <div className="relative">
              <Search className="w-4 h-4 absolute left-3 top-2.5 text-slate-400" />
              <input
                value={query}
                onChange={e => {
                  setQuery(e.target.value);
                  setError(null);
                }}
                placeholder="e.g. FC-2026-00001 or REG-8492"
                className="w-full pl-9 pr-3 py-2 text-xs rounded-xl bg-slate-50 dark:bg-dark-surface border border-light-border dark:border-dark-border focus:ring-2 focus:ring-emerald-500 focus:outline-none"
              />
            </div>

            {(patientMatches.length > 0 || bookingMatches.length > 0) && (
              <div className="rounded-xl border border-light-border dark:border-dark-border overflow-hidden divide-y">
                {bookingMatches.map(b => (
                  <button
                    type="button"
                    key={b.id}
                    onClick={() => pickBooking(b)}
                    className="w-full text-left px-3 py-2 bg-purple-50/50 dark:bg-purple-950/20 hover:bg-purple-50 dark:hover:bg-purple-950/40 transition-colors"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="font-mono text-[11px] font-extrabold text-purple-700 dark:text-purple-300">{b.patientCode}</span>
                      <span className="text-[9px] font-bold px-1.5 py-0.5 rounded bg-purple-100 text-purple-700">Online booking</span>
                    </div>
                    <div className="text-[11px] font-bold text-slate-800 dark:text-slate-100">{b.firstName} {b.lastName}</div>
                    <div className="text-[10px] text-slate-500">{b.phone} • {b.preferredDate} {b.preferredTime}</div>
                  </button>
                ))}
                {patientMatches.map(p => (
                  <button
                    type="button"
                    key={p.id}
                    onClick={() => pickPatient(p)}
                    className="w-full text-left px-3 py-2 hover:bg-emerald-50 dark:hover:bg-emerald-950/30 transition-colors"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="font-mono text-[11px] font-extrabold text-emerald-700 dark:text-emerald-300">{p.id}</span>
                      <span className="text-[9px] text-slate-400">{p.sex}, {p.age}y</span>
                    </div>
                    <div className="text-[11px] font-bold text-slate-800 dark:text-slate-100">{p.firstName} {p.middleName || ''} {p.lastName}</div>
                    <div className="text-[10px] text-slate-500">{p.phone}</div>
                  </button>
                ))}
              </div>
            )}

            {(selectedPatient || selectedBooking) && (
              <div className="rounded-xl bg-emerald-50 dark:bg-emerald-950/30 border border-emerald-200 dark:border-emerald-800 p-3 text-xs">
                <div className="flex items-start justify-between gap-2">
                  <div className="flex items-start space-x-2">
                    <User className="w-4 h-4 text-emerald-600 flex-shrink-0 mt-0.5" />
                    <div>
                      <div className="font-extrabold text-emerald-800 dark:text-emerald-200">
                        {selectedPatient
                          ? `${selectedPatient.firstName} ${selectedPatient.lastName}`
                          : `${selectedBooking!.firstName} ${selectedBooking!.lastName}`}
                      </div>
                      <div className="text-[11px] text-emerald-700 dark:text-emerald-300 font-mono">
                        {selectedPatient ? selectedPatient.id : selectedBooking!.patientCode}
                        {selectedPatient ? <span className="font-sans font-normal"> • {selectedPatient.phone}</span> : ' • online booking'}
                      </div>
                    </div>
                  </div>
                  <button type="button" onClick={clearSelection} className="p-1 rounded-lg text-emerald-700 hover:bg-emerald-100" title="Clear selection">
                    <X className="w-3.5 h-3.5" />
                  </button>
                </div>
                {selectedPatient && onOpenProfile && (
                  <button
                    type="button"
                    onClick={() => onOpenProfile(selectedPatient)}
                    className="mt-2 px-2.5 py-1 rounded-lg text-[10px] font-bold bg-white border border-emerald-200 text-emerald-700"
                  >
                    Open Profile
                  </button>
                )}
              </div>
            )}

            {!q && !selectedPatient && !selectedBooking && (
              <div className="rounded-xl border border-dashed border-slate-300 dark:border-dark-border p-3 text-[11px] text-slate-500 flex items-start space-x-2">
                <Phone className="w-3.5 h-3.5 mt-0.5 flex-shrink-0 text-slate-400" />
                <span>Scan or type the patient's hospital number, or enter the online booking code from their pre-registration.</span>
              </div>
            )}
          </div>

          {/* Booking summary */}
          <form onSubmit={handleStartVisit} className="rounded-2xl bg-white dark:bg-dark-card border border-light-border dark:border-dark-border shadow-sm p-4 space-y-3">
            <div>
              <h3 className="text-xs font-extrabold uppercase tracking-wider text-slate-700 dark:text-slate-200">2. Confirm Visit</h3>
              <p className="text-[10px] text-slate-400 mt-0.5">The selected fee is added to the visit invoice. Until this is confirmed, nursing and the doctor cannot attend to the patient.</p>
            </div>

            {pendingVisit && (
              <label className="flex items-start space-x-2 rounded-xl bg-amber-50 dark:bg-amber-950/30 border border-amber-300 dark:border-amber-800 p-3 text-[11px] text-amber-800 dark:text-amber-200 cursor-pointer">
                <input
                  type="checkbox"
                  checked={confirmExisting}
                  onChange={e => setConfirmExisting(e.target.checked)}
                  className="mt-0.5 flex-shrink-0 accent-amber-600"
                />
                <span>
                  <strong>Confirm existing visit {pendingVisit.id}</strong> ({pendingVisit.visitDate}
                  {pendingVisit.reasonForVisit ? ` — ${pendingVisit.reasonForVisit}` : ''}) instead of starting
                  a new one. The selected type&rsquo;s fee is raised on it and the patient becomes attendable.
                </span>
              </label>
            )}

            <div className="grid grid-cols-2 gap-2">
              <div>
                <label className="block text-[11px] font-bold text-slate-600 dark:text-slate-300 mb-1">Visit date</label>
                <input
                  type="date"
                  value={visitDate}
                  onChange={e => setVisitDate(e.target.value)}
                  className="w-full px-3 py-2 text-xs rounded-xl bg-slate-50 dark:bg-dark-surface border border-light-border dark:border-dark-border focus:ring-2 focus:ring-emerald-500 focus:outline-none"
                />
              </div>
              <div>
                <label className="block text-[11px] font-bold text-slate-600 dark:text-slate-300 mb-1">Visit time</label>
                <input
                  type="time"
                  value={visitTime}
                  onChange={e => setVisitTime(e.target.value)}
                  className="w-full px-3 py-2 text-xs rounded-xl bg-slate-50 dark:bg-dark-surface border border-light-border dark:border-dark-border focus:ring-2 focus:ring-emerald-500 focus:outline-none"
                />
              </div>
            </div>
            <p className="text-[10px] text-slate-400 -mt-1">Defaults to the current date and time. Adjust only for a scheduled visit being confirmed for its appointment date.</p>
            <div>
              <label className="block text-[11px] font-bold text-slate-600 dark:text-slate-300 mb-1">Reason / notes (optional)</label>
              <input
                value={reasonForVisit}
                onChange={e => setReasonForVisit(e.target.value)}
                placeholder={chosenType ? chosenType.name : 'e.g. New complaint, ANC review...'}
                className="w-full px-3 py-2 text-xs rounded-xl bg-slate-50 dark:bg-dark-surface border border-light-border dark:border-dark-border focus:ring-2 focus:ring-emerald-500 focus:outline-none"
              />
            </div>

            <div className="rounded-xl bg-slate-50 dark:bg-dark-surface/60 border border-light-border dark:border-dark-border p-3 space-y-1.5 text-xs">
              <div className="flex items-center justify-between gap-2">
                <span className="text-slate-500">Visit type</span>
                <span className="font-bold text-right text-slate-800 dark:text-slate-100">{chosenType?.name || 'Not selected'}</span>
              </div>
              <div className="flex items-center justify-between">
                <span className="text-slate-500">Fee to bill</span>
                <span className="font-black text-emerald-600 text-sm">
                  {settings.currency}{(chosenType?.price || 0).toLocaleString()}
                </span>
              </div>
              <div className="flex items-center justify-between">
                <span className="text-slate-500">Date &amp; time</span>
                <span className="font-bold text-slate-800 dark:text-slate-100">{visitDate} {visitTime}</span>
              </div>
              <div className="flex items-center justify-between">
                <span className="text-slate-500">Patient</span>
                <span className="font-bold text-right text-slate-800 dark:text-slate-100">
                  {selectedPatient?.id || selectedBooking?.patientCode || 'Not selected'}
                </span>
              </div>
            </div>

            <button
              type="submit"
              disabled={!ready}
              className="w-full px-4 py-2.5 rounded-xl text-xs font-extrabold bg-emerald-600 hover:bg-emerald-700 text-white disabled:opacity-40 flex items-center justify-center space-x-2 shadow-sm"
            >
              <Wallet className="w-4 h-4" />
              <span>Start Visit &amp; Bill Fee</span>
            </button>

            {!access.canCreateVisit() && (
              <p className="text-[10px] font-bold text-amber-600 flex items-start space-x-1">
                <ShieldAlert className="w-3.5 h-3.5 flex-shrink-0" />
                <span>Requires the "Create visit / encounter tabs" permission.</span>
              </p>
            )}
            {!access.canAddBill() && (
              <p className="text-[10px] font-bold text-amber-600 flex items-start space-x-1">
                <ShieldAlert className="w-3.5 h-3.5 flex-shrink-0" />
                <span>Requires the "Add bill items" permission to raise the visit fee.</span>
              </p>
            )}
          </form>
        </div>

        {/* Visit-type catalogue */}
        <div className="xl:col-span-8 rounded-2xl bg-white dark:bg-dark-card border border-light-border dark:border-dark-border shadow-sm p-4 space-y-3">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div>
              <h3 className="text-xs font-extrabold uppercase tracking-wider text-slate-700 dark:text-slate-200">Visit Type &amp; Price List</h3>
              <p className="text-[10px] text-slate-400 mt-0.5">Prices are synced from Administration → Master Pricing Matrix. Selecting a card allocates its cost to billing.</p>
            </div>
            <div className="relative">
              <Search className="w-3.5 h-3.5 absolute left-2.5 top-2 text-slate-400" />
              <input
                value={typeSearch}
                onChange={e => setTypeSearch(e.target.value)}
                placeholder="Filter visit types..."
                className="w-48 pl-8 pr-3 py-1.5 text-[11px] rounded-xl bg-slate-50 dark:bg-dark-surface border border-light-border dark:border-dark-border focus:ring-2 focus:ring-emerald-500 focus:outline-none"
              />
            </div>
          </div>

          <div className="flex flex-wrap gap-1.5">
            {VISIT_GROUPS.map(group => (
              <button
                key={group}
                type="button"
                onClick={() => setTypeGroup(group)}
                className={`px-2.5 py-1 rounded-lg text-[10px] font-bold border transition-all ${
                  typeGroup === group
                    ? 'bg-emerald-600 text-white border-emerald-600'
                    : 'bg-slate-50 dark:bg-dark-surface text-slate-600 dark:text-slate-300 border-light-border dark:border-dark-border hover:bg-slate-100'
                }`}
              >
                {group === 'ALL' ? 'All types' : group}
              </button>
            ))}
          </div>

          {filteredTypes.length === 0 ? (
            <div className="rounded-xl border border-dashed border-slate-300 dark:border-dark-border p-8 text-center text-xs text-slate-400">
              No visit types match. An administrator can add them under Administration → Master Pricing Matrix.
            </div>
          ) : (
            <div className="grid grid-cols-1 sm:grid-cols-2 2xl:grid-cols-3 gap-2.5">
              {filteredTypes.map(type => {
                const active = selectedTypeId === type.id;
                return (
                  <button
                    type="button"
                    key={type.id}
                    onClick={() => {
                      setSelectedTypeId(type.id);
                      setError(null);
                    }}
                    className={`text-left p-3 rounded-xl border transition-all ${
                      active
                        ? 'bg-emerald-50 dark:bg-emerald-950/40 border-emerald-400 ring-2 ring-emerald-200 dark:ring-emerald-800'
                        : 'bg-slate-50 dark:bg-dark-surface/50 border-light-border dark:border-dark-border hover:border-emerald-300 hover:shadow-sm'
                    }`}
                  >
                    <div className="flex items-start justify-between gap-2">
                      <span className={`text-[10px] font-extrabold px-1.5 py-0.5 rounded ${
                        active ? 'bg-emerald-600 text-white' : 'bg-white dark:bg-dark-card text-slate-500 border border-light-border dark:border-dark-border'
                      }`}>
                        {visitGroup(type.name)}
                      </span>
                      {active && <CheckCircle2 className="w-4 h-4 text-emerald-600 flex-shrink-0" />}
                    </div>
                    <div className={`mt-2 text-xs font-extrabold leading-snug ${active ? 'text-emerald-800 dark:text-emerald-200' : 'text-slate-800 dark:text-slate-100'}`}>
                      {type.name}
                    </div>
                    <div className="mt-2 flex items-center justify-between">
                      <span className={`text-sm font-black ${active ? 'text-emerald-700 dark:text-emerald-300' : 'text-emerald-600 dark:text-emerald-400'}`}>
                        {settings.currency}{type.price.toLocaleString()}
                      </span>
                      <span className="text-[9px] font-bold text-slate-400 flex items-center space-x-0.5">
                        <Receipt className="w-2.5 h-2.5" />
                        <span>Bills to visit</span>
                      </span>
                    </div>
                  </button>
                );
              })}
            </div>
          )}
        </div>
      </div>

      {/*
        Registration stays inside this screen and creates no visit of its
        own: the new patient is selected here, and the priced confirmation
        below is the one encounter tab for this arrival. A registered patient
        is not attendable anywhere until that confirmation happens.
      */}
      <PatientRegistration
        isOpen={isRegistrationOpen}
        onClose={() => setIsRegistrationOpen(false)}
        onSuccess={patient => {
          pickPatient(patient);
          setQuery(patient.id);
        }}
      />
    </div>
  );
};
