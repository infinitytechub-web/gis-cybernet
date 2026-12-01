import { describe, expect, it } from "vitest";
import { dayStatus, daySummary, planConflict, weekStart, parseDutySchedule, type DutySchedule } from "@/lib/duty-schedule";

const base = (): DutySchedule => ({
  assigned: true, can_plan: true, command: { id: "c", name: "Amasaman" },
  staff: [{ id: "a", name: "A" }, { id: "b", name: "B" }, { id: "c", name: "C" }],
  shifts: [{ id: "s", name: "Morning" }],
  assignments: [{ id: "1", profile_id: "a", shift_id: "s", start_date: "2026-12-01", end_date: "2026-12-07" }, { id: "2", profile_id: "b", shift_id: "s", start_date: "2026-11-01", end_date: null }],
  leave: [{ id: "l", profile_id: "a", start_date: "2026-12-05", end_date: "2026-12-06" }],
  attendance: [{ profile_id: "b", date: "2026-12-01", status: "late" }, { profile_id: "c", date: "2026-12-01", status: "absent" }],
});

describe("duty schedule status", () => {
  it("treats approved leave as on leave even when a shift is planned", () => {
    expect(dayStatus(base(), "a", "2026-12-05", "2026-12-01")).toBe("on_leave");
  });
  it("counts present or late attendance as on duty", () => {
    expect(dayStatus(base(), "b", "2026-12-01", "2026-12-01")).toBe("on_duty");
  });
  it("shows planned officers as scheduled today and not reported on past days", () => {
    expect(dayStatus(base(), "a", "2026-12-02", "2026-12-02")).toBe("scheduled");
    expect(dayStatus(base(), "a", "2026-12-02", "2026-12-03")).toBe("not_reported");
  });
  it("summarises each officer once per day", () => {
    const s = daySummary(base(), "2026-12-01", "2026-12-01");
    expect(s).toMatchObject({ on_duty: 1, absent: 1, scheduled: 1, on_leave: 0, planned: 2 });
  });
});

describe("planning conflicts", () => {
  it("flags dates that touch approved leave", () => {
    expect(planConflict({ ...base(), assignments: [] }, "a", "2026-12-06", "2026-12-08")).toBe("leave");
  });
  it("flags overlap with an existing or open-ended assignment", () => {
    expect(planConflict(base(), "b", "2027-01-10", "2027-01-12")).toBe("overlap");
    expect(planConflict(base(), "c", "2026-12-01", "2026-12-03")).toBeNull();
  });
});

describe("week helpers and parsing", () => {
  it("starts weeks on Monday", () => {
    expect(weekStart("2026-12-03")).toBe("2026-11-30");
    expect(weekStart("2026-12-06")).toBe("2026-11-30");
  });
  it("rejects incomplete server data", () => {
    expect(() => parseDutySchedule({ assigned: true, command: { id: "x" } })).toThrow(/incomplete/);
    expect(parseDutySchedule({ assigned: false }).assigned).toBe(false);
  });
});
