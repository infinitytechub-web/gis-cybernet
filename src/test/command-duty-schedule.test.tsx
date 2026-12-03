import { beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { MemoryRouter } from "react-router-dom";
import CommandDutySchedule from "@/pages/CommandDutySchedule";
import { PlanShiftDialog } from "@/components/duty/PlanShiftDialog";
import { RemoveDutyDialog } from "@/components/duty/RemoveDutyDialog";
import { canAccessPath } from "@/lib/rbac";
import { showInNav } from "@/lib/nav-visibility";
import type { DutySchedule } from "@/lib/duty-schedule";
const { rpc, notice, state } = vi.hoisted(() => ({ rpc: vi.fn(), notice: vi.fn(), state: { plan: true, notReady: false, saved: false } }));
vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc } }));
vi.mock("@/hooks/useAuth", () => ({ useAuth: () => ({ user: { id: "head" } }) }));
vi.mock("@/hooks/useStaffIdDisplay", () => ({ useStaffIdDisplay: () => ({ formatStaffId: (id: string) => id }) }));
vi.mock("@/components/dashboard/DashboardSyncStatus", () => ({ DashboardSyncStatus: () => null }));
vi.mock("@/lib/notifications", () => ({ createNotification: notice, getUserIdFromProfileId: async () => "officer-user" }));
const schedule = (): DutySchedule => ({ assigned: true, can_plan: state.plan, command: { id: "own", name: "Own command" },
  staff: [{ id: "p", name: "AMA OFFICER", status: "active", rank: "Inspector", unit: "Own command" }],
  shifts: [{ id: "s", name: "Morning", start_time: "06:00", end_time: "14:00" }],
  assignments: state.saved ? [{ id: "new", profile_id: "p", shift_id: "s", start_date: "2026-12-01", end_date: "2026-12-03" }] : [],
  attendance: [], leave: [] });
const mount = (ui = <CommandDutySchedule />) => {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } });
  render(<MemoryRouter initialEntries={["/my/duty-schedule?week=2026-11-30&day=2026-12-01"]}><QueryClientProvider client={qc}>{ui}</QueryClientProvider></MemoryRouter>);
};
beforeEach(() => {
  cleanup(); rpc.mockReset(); notice.mockReset(); state.plan = true; state.notReady = false; state.saved = false;
  rpc.mockImplementation(async (name: string) => {
    if (name === "command_duty_schedule") return state.notReady ? { data: null, error: { code: "PGRST202", message: "Could not find the function" } } : { data: schedule(), error: null };
    if (name === "command_plan_shift") { state.saved = true; return { data: "new", error: null }; }
    if (name === "command_remove_shift_assignment") { state.saved = false; return { data: "removed", error: null }; }
    return { data: null, error: null };
  });
});
describe("Duty Schedule access and reads", () => {
  it("keeps command tier navigation visible and denies ordinary staff", () => {
    for (const role of ["oic", "2ic", "admin", "supervisor", "chief_staff_officer"] as const) {
      expect(showInNav("/my/duty-schedule", "self", role, path => canAccessPath(path, { role }))).toBe(true);
    }
    expect(canAccessPath("/my/duty-schedule", { role: "staff" })).toBe(false);
  });
  it("does not pass a client-selected command to the server", async () => {
    mount(); await screen.findByText("Own command");
    expect(rpc).toHaveBeenCalledWith("command_duty_schedule", { _from: "2026-11-30", _to: "2026-12-06" });
  });
  it("does not offer writes to a command viewer", async () => {
    state.plan = false; mount(); await screen.findByText("Own command");
    expect(screen.queryByRole("button", { name: "Plan shift" })).not.toBeInTheDocument();
  });
  it("does not invent records when the server update is unavailable", async () => {
    state.notReady = true; mount();
    await screen.findByText(/database update for this screen is still waiting/);
    expect(screen.queryByRole("button", { name: "Plan shift" })).not.toBeInTheDocument();
  });
});
describe("Duty Schedule changes", () => {
  it("selects an officer, saves a shift and notifies them using the existing notice flow", async () => {
    mount(<PlanShiftDialog open onOpenChange={() => {}} schedule={schedule()} defaultDay="2026-12-01" today="2026-12-01" />);
    fireEvent.click(screen.getByRole("combobox", { name: "Officer" }));
    fireEvent.click(await screen.findByText("AMA OFFICER"));
    // Radix select opens with mouse/keyboard events in the test environment.
    const select = screen.getByRole("combobox", { name: "Shift" });
    fireEvent.keyDown(select, { key: "Enter" });
    fireEvent.click(await screen.findByRole("option", { name: /Morning/ }));
    fireEvent.click(screen.getByRole("button", { name: "Save shift" }));
    await waitFor(() => expect(rpc).toHaveBeenCalledWith("command_plan_shift", { _profile_id: "p", _shift_id: "s", _start: "2026-12-01", _end: "2026-12-01" }));
    await waitFor(() => expect(notice).toHaveBeenCalledWith(expect.objectContaining({ userId: "officer-user", type: "shift" })));
    expect(state.saved).toBe(true);
  });
  it("removes duty with a reason and refreshes the saved register", async () => {
    state.saved = true;
    mount(<RemoveDutyDialog target={{ id: "new", officer: "AMA OFFICER", shift: "Morning", start_date: "2026-12-01", end_date: "2026-12-03" }} onClose={() => {}} today="2026-12-01" />);
    const remove = screen.getByRole("button", { name: "Remove duty" });
    expect(remove).toBeDisabled();
    fireEvent.change(screen.getByLabelText("Reason"), { target: { value: "Duty swapped" } });
    fireEvent.click(remove);
    await waitFor(() => expect(rpc).toHaveBeenCalledWith("command_remove_shift_assignment", { _id: "new", _reason: "Duty swapped" }));
    expect(state.saved).toBe(false);
  });
});
