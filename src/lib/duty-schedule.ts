// Pure helpers for the command Duty Schedule screen. The server decides scope and
// who may plan; these only shape the rows it returns for display.
export type DutyStaff = { id: string; name: string; staff_id?: string | null; rank?: string | null; unit?: string | null; status?: string | null };
export type DutyShift = { id: string; name: string; start_time?: string | null; end_time?: string | null };
export type DutyAssignment = { id: string; profile_id: string; shift_id: string; start_date: string; end_date: string | null };
export type DutyLeave = { id: string; profile_id: string; start_date: string; end_date: string };
export type DutyAttendance = { profile_id: string; date: string; status: string; check_in?: string | null; check_out?: string | null };
export type DutySchedule = {
  assigned: boolean; can_plan: boolean; command?: { id: string; name: string };
  staff: DutyStaff[]; shifts: DutyShift[]; assignments: DutyAssignment[]; leave: DutyLeave[]; attendance: DutyAttendance[];
};
export type DayStatus = "on_leave" | "on_duty" | "absent" | "excused" | "scheduled" | "not_reported" | "off";

export const DAY_STATUS_LABEL: Record<DayStatus, string> = {
  on_leave: "On leave", on_duty: "On duty", absent: "Absent", excused: "Excused",
  scheduled: "Scheduled", not_reported: "Not reported", off: "Off duty",
};

export function parseDutySchedule(value: unknown): DutySchedule {
  if (!value || typeof value !== "object" || !("assigned" in value)) throw new Error("Duty schedule unavailable");
  const v = value as Partial<DutySchedule>;
  if (v.assigned === false) return { assigned: false, can_plan: false, staff: [], shifts: [], assignments: [], leave: [], attendance: [] };
  if (!v.command?.id || typeof v.can_plan !== "boolean" || ![v.staff, v.shifts, v.assignments, v.leave, v.attendance].every(Array.isArray)) {
    throw new Error("Duty schedule incomplete");
  }
  return v as DutySchedule;
}

export const isoDay = (d: Date) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
const fromIso = (s: string) => { const [y, m, d] = s.split("-").map(Number); return new Date(y, m - 1, d); };
export function addDays(iso: string, n: number) { const d = fromIso(iso); d.setDate(d.getDate() + n); return isoDay(d); }
/** Monday of the week containing `iso`. */
export function weekStart(iso: string) { const d = fromIso(iso); return addDays(iso, -((d.getDay() + 6) % 7)); }
export function weekDays(start: string) { return Array.from({ length: 7 }, (_, i) => addDays(start, i)); }

const covers = (start: string, end: string | null, day: string) => start <= day && (end === null || end >= day);
export const assignmentsOn = (rows: DutyAssignment[], day: string) => rows.filter(a => covers(a.start_date, a.end_date, day));

/** Approved leave outranks a planned shift; recorded attendance outranks the plan. */
export function dayStatus(s: DutySchedule, profileId: string, day: string, today: string): DayStatus {
  if (s.leave.some(l => l.profile_id === profileId && covers(l.start_date, l.end_date, day))) return "on_leave";
  const att = s.attendance.find(a => a.profile_id === profileId && a.date === day);
  if (att?.status === "present" || att?.status === "late") return "on_duty";
  if (att?.status === "absent") return "absent";
  if (att?.status === "excused") return "excused";
  if (assignmentsOn(s.assignments, day).some(a => a.profile_id === profileId)) return day < today ? "not_reported" : "scheduled";
  return "off";
}

export function daySummary(s: DutySchedule, day: string, today: string) {
  const counts: Record<DayStatus, number> = { on_leave: 0, on_duty: 0, absent: 0, excused: 0, scheduled: 0, not_reported: 0, off: 0 };
  for (const p of s.staff) counts[dayStatus(s, p.id, day, today)]++;
  const planned = new Set(assignmentsOn(s.assignments, day).map(a => a.profile_id)).size;
  return { ...counts, planned };
}

/** Same rule the server enforces, used to warn before submitting. */
export function planConflict(s: DutySchedule, profileId: string, start: string, end: string): "leave" | "overlap" | null {
  if (s.leave.some(l => l.profile_id === profileId && l.start_date <= end && l.end_date >= start)) return "leave";
  if (s.assignments.some(a => a.profile_id === profileId && a.start_date <= end && (a.end_date === null || a.end_date >= start))) return "overlap";
  return null;
}

/** Planned shifts that fall on an officer's approved leave. */
export function leaveClashes(s: DutySchedule, day: string) {
  return assignmentsOn(s.assignments, day).filter(a => s.leave.some(l => l.profile_id === a.profile_id && covers(l.start_date, l.end_date, day)));
}
