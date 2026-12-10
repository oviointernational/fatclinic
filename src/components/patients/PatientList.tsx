import React, { useMemo, useState } from 'react';
import { Patient, Visit } from '../../types';
import { db } from '../../services/db';
import { useSyncDb } from '../../hooks/useSyncDb';
import { isFrontDeskConfirmed } from '../../services/consultationAccess';
import {
  Activity,
  Calendar,
  Phone,
  Search,
  Stethoscope,
  User,
  UserPlus,
} from 'lucide-react';

interface PatientListProps {
  onSelectProfile: (patient: Patient) => void;
  onSelectVisitTabs: (patient: Patient) => void;
  onOpenAuditLog: (patientId: string, patientName: string) => void;
  onStartRegistration: () => void;
}

type TrackView = 'visits' | 'date' | 'doctor' | 'nurse';

const TERMINAL_STATUSES: Visit['status'][] = ['Completed', 'Discharged', 'Treated'];
const DOCTOR_STATUSES: Visit['status'][] = ['With Doctor', 'Awaiting Physician', 'In Consultation'];
const NURSE_STATUSES: Visit['status'][] = ['Awaiting Vitals', 'With Nurse'];

interface PatientRow {
  patient: Patient;
  visits: Visit[];
  latest?: Visit;
  active?: Visit;
}

interface VisibleRow extends PatientRow {
  focus?: Visit;
  doctorName?: string;
  nurseName?: string;
}

function visitStamp(visit: Visit): number {
  const stamp = new Date(`${visit.visitDate}T${visit.visitTime || '00:00'}`).getTime();
  return Number.isFinite(stamp) ? stamp : 0;
}

function statusTone(status: Visit['status']): string {
  if (TERMINAL_STATUSES.includes(status)) {
    return 'bg-emerald-100 text-emerald-700 dark:bg-emerald-950/60 dark:text-emerald-300';
  }
  if (DOCTOR_STATUSES.includes(status)) {
    return 'bg-rose-100 text-rose-700 dark:bg-rose-950/60 dark:text-rose-300';
  }
  if (NURSE_STATUSES.includes(status)) {
    return 'bg-teal-100 text-teal-700 dark:bg-teal-950/60 dark:text-teal-300';
  }
  if (status === 'Admitted') {
    return 'bg-indigo-100 text-indigo-700 dark:bg-indigo-950/60 dark:text-indigo-300';
  }
  return 'bg-amber-100 text-amber-700 dark:bg-amber-950/60 dark:text-amber-300';
}

function dayLabel(date: string, today: string): string {
  if (date === today) return 'Today';
  const yesterday = new Date();
  yesterday.setDate(yesterday.getDate() - 1);
  if (date === yesterday.toISOString().split('T')[0]) return 'Yesterday';
  return date;
}

export const PatientList: React.FC<PatientListProps> = ({
  onSelectProfile,
  onSelectVisitTabs,
  onStartRegistration,
}) => {
  const syncTick = useSyncDb();
  const today = new Date().toISOString().split('T')[0];

  const [search, setSearch] = useState('');
  const [sexFilter, setSexFilter] = useState<'ALL' | 'Male' | 'Female'>('ALL');
  const [trackView, setTrackView] = useState<TrackView>('visits');
  const [dateFilter, setDateFilter] = useState(today);

  // One row per patient, built from every encounter. `latest` is the encounter
  // that best represents where the patient is now; `active` is that encounter
  // only when it has not finished, so a completed visit is never shown as a
  // live queue entry.
  const baseRows = useMemo<PatientRow[]>(() => {
    const byPatient = new Map<string, Visit[]>();
    for (const visit of db.getVisits()) {
      const list = byPatient.get(visit.patientId) || [];
      list.push(visit);
      byPatient.set(visit.patientId, list);
    }
    for (const list of byPatient.values()) {
      list.sort((a, b) => visitStamp(b) - visitStamp(a));
    }

    return db.getPatients().map(patient => {
      const visits = byPatient.get(patient.id) || [];
      const latest = visits[0];
      const active = latest && !TERMINAL_STATUSES.includes(latest.status) ? latest : undefined;
      return { patient, visits, latest, active };
    });
  }, [syncTick]);

  // The doctor/nurse queues count only Front Desk-confirmed visits: an
  // unconfirmed visit is nobody's queue yet, whatever its status says.
  const doctorQueueCount = baseRows.filter(row =>
    row.active && isFrontDeskConfirmed(row.active) && DOCTOR_STATUSES.includes(row.active.status)).length;
  const nurseQueueCount = baseRows.filter(row =>
    row.active && isFrontDeskConfirmed(row.active) && NURSE_STATUSES.includes(row.active.status)).length;
  const todayVisitCount = baseRows.filter(row =>
    row.visits.some(visit => visit.visitDate === today)).length;

  const doctorFor = (visit?: Visit): string | undefined => {
    if (!visit) return undefined;
    if (visit.attendingPhysicianId) {
      const assigned = db.getUserById(visit.attendingPhysicianId);
      if (assigned) return assigned.name;
    }
    return db.getConsultation(visit.id)?.physicianName;
  };

  const nurseFor = (patient: Patient, visit?: Visit): string | undefined => {
    if (!visit) return undefined;
    if (visit.attendingNurseId) {
      const assigned = db.getUserById(visit.attendingNurseId);
      if (assigned) return assigned.name;
    }
    return db.getVitals(visit.id, patient.id)[0]?.nurseName;
  };

  const visibleRows = useMemo<VisibleRow[]>(() => {
    const rows: VisibleRow[] = [];

    for (const row of baseRows) {
      let focus: Visit | undefined;

      if (trackView === 'date') {
        focus = row.visits.find(visit => visit.visitDate === dateFilter);
      } else if (trackView === 'doctor') {
        // Only the current, Front Desk-confirmed encounter counts. A completed
        // visit from last month is not somebody still waiting for a doctor,
        // and neither is a scheduled visit nobody has signed in yet.
        focus = row.active && isFrontDeskConfirmed(row.active) && DOCTOR_STATUSES.includes(row.active.status) ? row.active : undefined;
      } else if (trackView === 'nurse') {
        focus = row.active && isFrontDeskConfirmed(row.active) && NURSE_STATUSES.includes(row.active.status) ? row.active : undefined;
      } else {
        focus = row.active || row.latest;
      }

      if (trackView !== 'visits' && !focus) continue;

      rows.push({
        ...row,
        focus,
        doctorName: doctorFor(focus),
        nurseName: nurseFor(row.patient, focus),
      });
    }

    const needle = search.trim().toLowerCase();
    const filtered = rows.filter(row => {
      const sexMatches = sexFilter === 'ALL' || row.patient.sex === sexFilter;
      const searchMatches = !needle ||
        row.patient.id.toLowerCase().includes(needle) ||
        `${row.patient.firstName} ${row.patient.middleName || ''} ${row.patient.lastName}`
          .toLowerCase().includes(needle) ||
        row.patient.phone.includes(needle);
      return sexMatches && searchMatches;
    });

    filtered.sort((a, b) => {
      if (trackView === 'visits') {
        // The queued patient is the one who has waited longest, so active
        // encounters come first in arrival order. Everyone else follows by
        // most recent visit date.
        if (!!a.active !== !!b.active) return a.active ? -1 : 1;
        if (a.active && b.active) return visitStamp(a.focus!) - visitStamp(b.focus!);
        return visitStamp(b.focus!) - visitStamp(a.focus!);
      }
      // Date / With Doctor / With Nurse are queues: oldest first.
      return visitStamp(a.focus!) - visitStamp(b.focus!);
    });

    return filtered;
  }, [baseRows, trackView, dateFilter, search, sexFilter]);

  const trackOptions: Array<{ id: TrackView; label: string; icon: React.ReactNode }> = [
    { id: 'visits', label: 'Visits', icon: <Calendar className="w-3 h-3" /> },
    { id: 'date', label: 'Date', icon: <Calendar className="w-3 h-3" /> },
    { id: 'doctor', label: `With Doctor (${doctorQueueCount})`, icon: <Stethoscope className="w-3 h-3" /> },
    { id: 'nurse', label: `With Nurse (${nurseQueueCount})`, icon: <Activity className="w-3 h-3" /> },
  ];

  return (
    <div className="h-full flex flex-col select-text overflow-hidden p-4 md:p-6 space-y-4">
      {/* Compact control bar: search + sex filter + count + register */}
      <div className="rounded-2xl bg-white dark:bg-dark-card border border-light-border dark:border-dark-border shadow-sm flex flex-wrap items-center gap-2 p-3 flex-shrink-0">
        <div className="relative flex-1 min-w-[200px]">
          <Search className="w-4 h-4 absolute left-3 top-2.5 text-slate-400" />
          <input
            type="text"
            placeholder="Search by Patient ID, Name, or Phone..."
            value={search}
            onChange={e => setSearch(e.target.value)}
            className="w-full pl-9 pr-4 py-1.5 text-xs rounded-xl bg-slate-50 dark:bg-dark-surface border border-light-border dark:border-dark-border text-slate-800 dark:text-slate-100 focus:outline-none focus:ring-2 focus:ring-emerald-500"
          />
        </div>

        <div className="flex items-center space-x-1.5">
          {(['ALL', 'Male', 'Female'] as const).map(sex => (
            <button
              key={sex}
              onClick={() => setSexFilter(sex)}
              className={`px-2.5 py-1.5 text-xs font-bold rounded-lg transition-all ${
                sexFilter === sex
                  ? 'bg-emerald-600 text-white shadow-sm'
                  : 'bg-slate-100 dark:bg-dark-surface text-slate-600 dark:text-slate-300 hover:bg-slate-200'
              }`}
            >
              {sex === 'ALL' ? 'All' : sex}
            </button>
          ))}
        </div>

        <span className="text-[11px] font-bold text-slate-500 dark:text-slate-400 px-2">
          {visibleRows.length} patient{visibleRows.length === 1 ? '' : 's'}
        </span>

        <button
          onClick={onStartRegistration}
          className="flex items-center space-x-2 px-4 py-2 rounded-xl text-xs font-bold bg-emerald-600 hover:bg-emerald-700 text-white shadow-md transition-all"
          title="Register a patient and start their priced visit in one step"
        >
          <UserPlus className="w-4 h-4" />
          <span>Register New Patient</span>
        </button>
      </div>

      {/* Tracking row: the queue view the desk works from */}
      <div className="rounded-2xl bg-white dark:bg-dark-card border border-light-border dark:border-dark-border shadow-sm px-3 py-2 flex flex-wrap items-center gap-1.5 flex-shrink-0">
        <span className="text-[10px] font-extrabold uppercase tracking-wider text-slate-400 mr-1">
          Track by
        </span>
        {trackOptions.map(option => (
          <button
            key={option.id}
            onClick={() => setTrackView(option.id)}
            className={`flex items-center space-x-1 px-2.5 py-1.5 rounded-lg text-[11px] font-bold border transition-all ${
              trackView === option.id
                ? 'bg-emerald-600 text-white border-emerald-600 shadow-sm'
                : 'bg-slate-50 dark:bg-dark-surface text-slate-600 dark:text-slate-300 border-light-border dark:border-dark-border hover:bg-slate-100'
            }`}
          >
            {option.icon}
            <span>{option.label}</span>
          </button>
        ))}

        {trackView === 'date' && (
          <input
            type="date"
            value={dateFilter}
            onChange={e => setDateFilter(e.target.value)}
            className="px-2.5 py-1.5 text-[11px] font-bold rounded-lg bg-slate-50 dark:bg-dark-surface border border-light-border dark:border-dark-border focus:outline-none focus:ring-2 focus:ring-emerald-500"
          />
        )}

        <span className="ml-auto text-[10px] font-semibold text-slate-400">
          {trackView === 'visits'
            ? `Active encounters first, then most recent visit - ${todayVisitCount} patient${todayVisitCount === 1 ? '' : 's'} seen today`
            : trackView === 'date'
              ? 'Patients seen on the chosen date, oldest first'
              : 'Longest waiting first'}
        </span>
      </div>

      {/* Patients Table Card */}
      <div className="flex-1 min-h-0 overflow-hidden rounded-2xl bg-white dark:bg-dark-card border border-light-border dark:border-dark-border shadow-sm flex flex-col">
        <div className="overflow-auto flex-1">
          <table className="w-full text-left text-xs border-collapse">
            <thead className="bg-slate-50 dark:bg-dark-surface/60 border-b border-light-border dark:border-dark-border text-slate-500 uppercase text-[10px] font-extrabold sticky top-0 z-10">
              <tr>
                <th className="py-3 px-4">Patient</th>
                <th className="py-3 px-4">Sex / Age</th>
                <th className="py-3 px-4">Visit / Queue</th>
                <th className="py-3 px-4">Care Team</th>
                <th className="py-3 px-4 text-center">Visits</th>
                <th className="py-3 px-4">Phone</th>
                <th className="py-3 px-4 text-center">Actions</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-light-border/60 dark:divide-dark-border/60">
              {visibleRows.length === 0 ? (
                <tr>
                  <td colSpan={7} className="text-center py-12 text-slate-400">
                    {trackView === 'date'
                      ? 'No patients had a visit on that date.'
                      : trackView === 'doctor'
                        ? 'No patients are currently waiting with a doctor.'
                        : trackView === 'nurse'
                          ? 'No patients are currently with a nurse.'
                          : 'No patients found matching your search.'}
                  </td>
                </tr>
              ) : (
                visibleRows.map(row => {
                  const { patient, focus } = row;
                  return (
                    <tr
                      key={patient.id}
                      onClick={() => onSelectVisitTabs(patient)}
                      title="Click to open Patient Timeline"
                      className="hover:bg-emerald-50/60 dark:hover:bg-emerald-950/20 transition-colors cursor-pointer"
                    >
                      {/* Patient */}
                      <td className="py-3.5 px-4">
                        <div className="font-extrabold text-slate-900 dark:text-white">
                          {patient.firstName} {patient.middleName || ''} {patient.lastName}
                        </div>
                        <div className="flex items-center gap-1.5 mt-0.5">
                          <span className="font-mono font-bold text-[10px] text-emerald-700 dark:text-emerald-400">
                            {patient.id}
                          </span>
                          {patient.allergies.length > 0 && (
                            <span
                              className="inline-block px-1.5 py-0.5 rounded text-[9px] font-bold bg-rose-50 dark:bg-rose-950/40 text-rose-600 dark:text-rose-400 border border-rose-200 dark:border-rose-900"
                              title={`Allergies: ${patient.allergies.join(', ')}`}
                            >
                              Allergy {patient.allergies.length}
                            </span>
                          )}
                        </div>
                      </td>

                      {/* Demographics */}
                      <td className="py-3.5 px-4 text-slate-600 dark:text-slate-300">
                        <div className="font-semibold">{patient.sex}, {patient.age} yrs</div>
                        <div className="text-[10px] text-slate-400">
                          {patient.genotype || 'AA'} - {patient.bloodGroup || 'O+'}
                        </div>
                      </td>

                      {/* Visit / queue position */}
                      <td className="py-3.5 px-4">
                        {focus ? (
                          <div>
                            <div className="flex items-center gap-1.5 flex-wrap">
                              <span className={`text-[10px] font-bold px-2 py-0.5 rounded-full ${statusTone(focus.status)}`}>
                                {focus.status}
                              </span>
                              <span className="text-[10px] font-semibold text-slate-400">
                                {dayLabel(focus.visitDate, today)} {focus.visitTime}
                              </span>
                            </div>
                            <div className="mt-1 font-bold text-slate-800 dark:text-slate-100">
                              {focus.visitTypeName || focus.visitType}
                            </div>
                            {!isFrontDeskConfirmed(focus) && !TERMINAL_STATUSES.includes(focus.status) && (
                              <div className="mt-1" title="Front Desk must sign the patient in at Patient Register → New Visit before nursing, the doctor or any department can attend">
                                <span className="text-[9px] font-extrabold px-1.5 py-0.5 rounded bg-amber-100 text-amber-700 dark:bg-amber-950/60 dark:text-amber-300 border border-amber-300 dark:border-amber-800">
                                  Awaiting Front Desk confirmation
                                </span>
                              </div>
                            )}
                            <div className="text-[10px] text-slate-400 font-mono">
                              {focus.id}
                            </div>
                          </div>
                        ) : (
                          <div>
                            <span className="text-[10px] font-bold px-2 py-0.5 rounded-full bg-slate-100 text-slate-500 dark:bg-dark-surface dark:text-slate-400">
                              No visit yet
                            </span>
                            <div className="mt-1 text-[10px] text-slate-400">
                              Registered — confirm the visit at Patient Register → New Visit to make the patient attendable.
                            </div>
                          </div>
                        )}
                      </td>

                      {/* Care team */}
                      <td className="py-3.5 px-4">
                        <div className="space-y-1">
                          <div className="flex items-center space-x-1.5">
                            <Stethoscope className="w-3 h-3 text-rose-500 flex-shrink-0" />
                            <span className={row.doctorName ? 'font-semibold text-slate-700 dark:text-slate-200' : 'text-[11px] text-slate-400'}>
                              {row.doctorName || 'No doctor assigned'}
                            </span>
                          </div>
                          <div className="flex items-center space-x-1.5">
                            <Activity className="w-3 h-3 text-teal-500 flex-shrink-0" />
                            <span className={row.nurseName ? 'font-semibold text-slate-700 dark:text-slate-200' : 'text-[11px] text-slate-400'}>
                              {row.nurseName || 'No nurse assigned'}
                            </span>
                          </div>
                        </div>
                      </td>

                      {/* Visit count */}
                      <td className="py-3.5 px-4 text-center">
                        <span className="inline-block min-w-[28px] px-2 py-1 rounded-lg bg-slate-100 dark:bg-dark-surface text-xs font-extrabold text-slate-700 dark:text-slate-200">
                          {row.visits.length}
                        </span>
                        {row.latest && (
                          <div className="text-[9px] text-slate-400 mt-1">
                            Last: {row.latest.visitDate}
                          </div>
                        )}
                      </td>

                      {/* Phone */}
                      <td className="py-3.5 px-4 text-slate-600 dark:text-slate-300">
                        <div className="flex items-center space-x-1">
                          <Phone className="w-3 h-3 text-slate-400" />
                          <span>{patient.phone}</span>
                        </div>
                        <div className="text-[10px] text-slate-400 truncate max-w-[160px]">
                          {patient.address}
                        </div>
                      </td>

                      {/* Actions */}
                      <td className="py-3.5 px-4 text-center">
                        <div className="flex items-center justify-center space-x-1.5">
                          <button
                            onClick={(e) => { e.stopPropagation(); onSelectProfile(patient); }}
                            className="flex items-center space-x-1 px-2.5 py-1.5 rounded-lg text-xs font-bold bg-emerald-50 dark:bg-emerald-950/40 text-emerald-700 dark:text-emerald-300 hover:bg-emerald-100 border border-emerald-200 dark:border-emerald-800 transition-all"
                            title="Open Patient Profile"
                          >
                            <User className="w-3 h-3" />
                            <span>Profile</span>
                          </button>
                          <button
                            onClick={(e) => { e.stopPropagation(); onSelectVisitTabs(patient); }}
                            className="flex items-center space-x-1 px-2.5 py-1.5 rounded-lg text-xs font-bold bg-blue-50 dark:bg-blue-950/40 text-blue-700 dark:text-blue-300 hover:bg-blue-100 border border-blue-200 dark:border-blue-800 transition-all"
                            title="Open Patient Timeline / Visits"
                          >
                            <Calendar className="w-3 h-3" />
                            <span>Visits</span>
                          </button>
                        </div>
                      </td>
                    </tr>
                  );
                })
              )}
            </tbody>
          </table>
        </div>
      </div>
    </div>
  );
};
