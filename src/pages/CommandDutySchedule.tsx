import { useMemo, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { useSearchParams } from "react-router-dom";
import { AlertTriangle, CalendarClock, CalendarDays, CalendarOff, ChevronLeft, ChevronRight, Plus, UserCheck, UserX, X } from "lucide-react";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/hooks/useAuth";
import { useStaffIdDisplay } from "@/hooks/useStaffIdDisplay";
import { usePagedList } from "@/hooks/usePagedList";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { DateInput } from "@/components/ui/date-input";
import { ListPagination } from "@/components/ui/list-pagination";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { KpiTile } from "@/components/dashboard/KpiTile";
import { DashboardSyncStatus } from "@/components/dashboard/DashboardSyncStatus";
import { PlanShiftDialog } from "@/components/duty/PlanShiftDialog";
import { RemoveDutyDialog, type RemoveTarget } from "@/components/duty/RemoveDutyDialog";
import { DUTY_NOT_READY, isDutyNotReady } from "@/components/duty/duty-rpc";
import { dashboardRetry } from "@/lib/dashboard-integrity";
import { formatDate } from "@/lib/date-format";
import {
  DAY_STATUS_LABEL, addDays, assignmentsOn, dayStatus, daySummary, isoDay, leaveClashes, parseDutySchedule, weekDays, weekStart,
  type DayStatus,
} from "@/lib/duty-schedule";

const db = supabase as any;
const STATUS_VARIANT: Record<DayStatus, "default" | "secondary" | "destructive" | "outline"> = {
  on_duty: "default", scheduled: "secondary", on_leave: "outline", excused: "outline", absent: "destructive", not_reported: "destructive", off: "outline",
};
const time = (t?: string | null) => (t ? new Date(t).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" }) : "—");
const weekday = (iso: string) => new Date(`${iso}T12:00:00`).toLocaleDateString("en-GB", { weekday: "short" });

class NotReady extends Error {}

export default function CommandDutySchedule() {
  const { user } = useAuth();
  const { formatStaffId } = useStaffIdDisplay("directory");
  const today = isoDay(new Date());
  const [params, setParams] = useSearchParams();
  const requestedWeek = params.get("week");
  const validWeek = requestedWeek && /^\d{4}-\d{2}-\d{2}$/.test(requestedWeek) && !Number.isNaN(Date.parse(requestedWeek));
  const week = weekStart(validWeek ? requestedWeek : today);
  const days = weekDays(week);
  const requestedDay = params.get("day");
  const day = requestedDay && days.includes(requestedDay) ? requestedDay : days.includes(today) ? today : week;
  const tab = params.get("tab") === "status" ? "status" : "plan";
  const search = params.get("q") ?? "";
  const statusFilter = params.get("status") ?? "all";
  const set = (patch: Record<string, string | null>) => setParams(prev => {
    const next = new URLSearchParams(prev);
    for (const [k, v] of Object.entries(patch)) { if (v === null || v === "") next.delete(k); else next.set(k, v); }
    return next;
  }, { replace: true });

  const [planOpen, setPlanOpen] = useState(false);
  const [removeTarget, setRemoveTarget] = useState<RemoveTarget | null>(null);

  const q = useQuery({
    queryKey: ["duty-schedule", user?.id, week], enabled: !!user, refetchInterval: 60_000,
    retry: (n, e) => !(e instanceof NotReady) && dashboardRetry(n, e),
    queryFn: async () => {
      const { data, error } = await db.rpc("command_duty_schedule", { _from: week, _to: addDays(week, 6) });
      if (error) { if (isDutyNotReady(error)) throw new NotReady(DUTY_NOT_READY); throw error; }
      return parseDutySchedule(data);
    },
  });
  const s = q.isError ? undefined : q.data;

  const staffName = useMemo(() => new Map((s?.staff ?? []).map(p => [p.id, p.name])), [s]);
  const shiftName = useMemo(() => new Map((s?.shifts ?? []).map(x => [x.id, x.name])), [s]);
  const summary = s ? daySummary(s, day, today) : null;
  const weekClashes = useMemo(() => s ? days.flatMap(d => leaveClashes(s, d).map(a => ({ day: d, a }))) : [], [s, days]);

  const statusRows = useMemo(() => {
    if (!s) return [];
    const term = search.trim().toLowerCase();
    const onDay = assignmentsOn(s.assignments, day);
    return s.staff.map(p => {
      const status = dayStatus(s, p.id, day, today);
      const assignment = onDay.find(a => a.profile_id === p.id);
      const att = s.attendance.find(a => a.profile_id === p.id && a.date === day);
      return { ...p, staff_id: formatStaffId(p.staff_id), status, shift: assignment ? shiftName.get(assignment.shift_id) ?? "Shift" : null, att };
    }).filter(r => (statusFilter === "all" || r.status === statusFilter)
      && (!term || [r.name, r.staff_id, r.rank, r.unit, r.shift].filter(Boolean).join(" ").toLowerCase().includes(term)));
  }, [s, day, today, search, statusFilter, shiftName, formatStaffId]);
  const pager = usePagedList(statusRows, { resetKey: `${day}|${search}|${statusFilter}` });

  const dayAssignments = s ? assignmentsOn(s.assignments, day) : [];
  const onLeave = (profileId: string, d: string) => !!s?.leave.some(l => l.profile_id === profileId && l.start_date <= d && l.end_date >= d);
  const removable = (end: string | null) => !!s?.can_plan && (end === null || end >= today);
  const openRemove = (a: { id: string; profile_id: string; shift_id: string; start_date: string; end_date: string | null }) =>
    setRemoveTarget({ id: a.id, officer: staffName.get(a.profile_id) ?? "Officer", shift: shiftName.get(a.shift_id) ?? "Shift", start_date: a.start_date, end_date: a.end_date });

  const DutyChip = ({ a, d }: { a: (typeof dayAssignments)[number]; d: string }) => {
    const leave = onLeave(a.profile_id, d);
    return <li className={`flex items-center justify-between gap-1 rounded border px-2 py-1 text-xs ${leave ? "border-destructive/50 bg-destructive/10" : "border-border bg-muted/40"}`}>
      <span className="min-w-0 truncate" title={staffName.get(a.profile_id)}>{staffName.get(a.profile_id) ?? "Officer"}{leave && <span className="sr-only"> (on leave)</span>}</span>
      {leave && <CalendarOff className="h-3 w-3 shrink-0 text-destructive" aria-label="On approved leave" />}
      {removable(a.end_date) && <Button type="button" onClick={() => openRemove(a)} className="h-6 w-6 shrink-0 p-0 text-muted-foreground" variant="ghost" size="icon" aria-label={`Remove duty for ${staffName.get(a.profile_id) ?? "officer"}`}><X className="h-3 w-3" /></Button>}
    </li>;
  };

  return <div className="min-w-0 space-y-5">
    <header className="flex flex-col justify-between gap-4 lg:flex-row lg:items-end">
      <div className="min-w-0 space-y-1">
        <p className="text-xs font-medium uppercase text-muted-foreground">My Work</p>
        <h1 className="flex items-center gap-2 text-2xl font-semibold"><CalendarDays className="h-6 w-6 shrink-0 text-primary" aria-hidden="true" />Duty Schedule</h1>
        {s?.command && <p className="break-words text-lg font-medium text-primary">{s.command.name}</p>}
      </div>
      <div className="flex flex-wrap items-end gap-2">
        <Button variant="outline" size="icon" aria-label="Previous week" onClick={() => set({ week: addDays(week, -7), day: null })}><ChevronLeft className="h-4 w-4" /></Button>
        <div className="w-40"><Label htmlFor="duty-week">Week of</Label><DateInput id="duty-week" value={week} onChange={e => { if (e.target.value) set({ week: weekStart(e.target.value), day: null }); }} /></div>
        <Button variant="outline" size="icon" aria-label="Next week" onClick={() => set({ week: addDays(week, 7), day: null })}><ChevronRight className="h-4 w-4" /></Button>
        <Button variant="outline" onClick={() => set({ week: null, day: null })}>This week</Button>
        {s?.can_plan && <Button onClick={() => setPlanOpen(true)}><Plus className="mr-1 h-4 w-4" />Plan shift</Button>}
      </div>
    </header>

    <DashboardSyncStatus updatedAt={q.dataUpdatedAt} failed={q.isError} fetching={q.isFetching} onRetry={() => void q.refetch()} />
    {q.isLoading && <p role="status">Loading duty schedule…</p>}
    {q.error instanceof NotReady && <Alert><AlertDescription>{q.error.message}</AlertDescription></Alert>}
    {q.isError && !(q.error instanceof NotReady) && <Alert variant="destructive"><AlertDescription>The duty schedule could not be loaded. <Button variant="outline" size="sm" onClick={() => void q.refetch()}>Retry</Button></AlertDescription></Alert>}
    {s && !s.assigned && <Alert><AlertDescription>No command is assigned to your staff record, so there is no schedule to show.</AlertDescription></Alert>}

    {s?.assigned && summary && <>
      {!s.can_plan && <Alert><AlertDescription>You can view this schedule. Only your command's OIC or 2IC can plan or change duty.</AlertDescription></Alert>}

      <nav aria-label="Days of the week" className="grid grid-cols-7 gap-1">
        {days.map(d => {
          const n = new Set(assignmentsOn(s.assignments, d).map(a => a.profile_id)).size;
          return <Button variant="ghost" key={d} type="button" onClick={() => set({ day: d })} aria-pressed={d === day} aria-label={`${formatDate(d)}: ${n} planned`}
            className={`h-auto min-h-20 flex-col gap-0 rounded-md border p-1 text-center text-xs transition-colors focus:outline-none focus-visible:ring-2 focus-visible:ring-primary/40 ${d === day ? "border-primary bg-primary/10" : "border-border hover:bg-muted"} ${d === today ? "font-semibold" : ""}`}>
            <span className="block">{weekday(d)}</span><span className="block text-base">{Number(d.slice(8))}</span><span className="block text-muted-foreground">{n}<span className="sr-only sm:not-sr-only"> planned</span></span>
          </Button>;
        })}
      </nav>

      <div className="grid grid-cols-2 gap-3 xl:grid-cols-4">
        <KpiTile title="Planned for duty" value={summary.planned} icon={CalendarClock} sub={formatDate(day)} />
        <KpiTile title="On duty" value={summary.on_duty} icon={UserCheck} tone="success" sub="Clocked in present or late" />
        <KpiTile title="On approved leave" value={summary.on_leave} icon={CalendarOff} tone="info" sub={formatDate(day)} />
        <KpiTile title={day < today ? "Absent / not reported" : "Absent"} value={summary.absent + summary.not_reported} icon={UserX} tone={summary.absent + summary.not_reported ? "warning" : "neutral"} sub={formatDate(day)} />
      </div>

      {weekClashes.length > 0 && <Alert variant="destructive"><AlertTriangle className="h-4 w-4" />
        <AlertDescription>{new Set(weekClashes.map(c => c.a.profile_id)).size} officer(s) have duty planned on days they are on approved leave this week. Their names are marked in the plan{s.can_plan ? " — remove or end those duties" : ""}.</AlertDescription>
      </Alert>}

      <Tabs value={tab} onValueChange={v => set({ tab: v === "plan" ? null : v })} className="min-w-0">
        <TabsList className="grid h-auto w-full grid-cols-2 gap-1 sm:w-96">
          <TabsTrigger value="plan" className="min-h-10">Week plan</TabsTrigger>
          <TabsTrigger value="status" className="min-h-10">Who's on duty</TabsTrigger>
        </TabsList>

        <TabsContent value="plan" className="min-w-0 space-y-3 pt-3">
          {!s.shifts.length ? <p className="py-6 text-sm text-muted-foreground">No shifts have been set up yet.</p> : <>
            <div className="hidden min-w-0 overflow-x-auto md:block">
              <Table className="min-w-[900px] table-fixed">
                <TableHeader><TableRow>
                  <TableHead className="w-36">Shift</TableHead>
                  {days.map(d => <TableHead key={d} className={d === day ? "bg-primary/5" : ""}>{weekday(d)} {formatDate(d).slice(0, 5)}</TableHead>)}
                </TableRow></TableHeader>
                <TableBody>{s.shifts.map(sh => <TableRow key={sh.id}>
                  <TableCell className="align-top"><div className="font-medium">{sh.name}</div>{sh.start_time && <div className="text-xs text-muted-foreground">{sh.start_time.slice(0, 5)}–{sh.end_time?.slice(0, 5)}</div>}</TableCell>
                  {days.map(d => {
                    const rows = assignmentsOn(s.assignments, d).filter(a => a.shift_id === sh.id);
                    return <TableCell key={d} className={`align-top ${d === day ? "bg-primary/5" : ""}`}>
                      {rows.length ? <ul className="space-y-1">{rows.map(a => <DutyChip key={a.id} a={a} d={d} />)}</ul> : <span className="text-xs text-muted-foreground">—</span>}
                    </TableCell>;
                  })}
                </TableRow>)}</TableBody>
              </Table>
            </div>
            <div className="space-y-3 md:hidden">
              <h2 className="text-base font-semibold">{formatDate(day)}</h2>
              {s.shifts.map(sh => {
                const rows = dayAssignments.filter(a => a.shift_id === sh.id);
                return <section key={sh.id} className="rounded-md border p-3" aria-label={sh.name}>
                  <h3 className="font-medium">{sh.name}{sh.start_time && <span className="ml-2 text-xs font-normal text-muted-foreground">{sh.start_time.slice(0, 5)}–{sh.end_time?.slice(0, 5)}</span>}</h3>
                  {rows.length ? <ul className="mt-2 space-y-1">{rows.map(a => <DutyChip key={a.id} a={a} d={day} />)}</ul> : <p className="mt-1 text-sm text-muted-foreground">No one planned.</p>}
                </section>;
              })}
            </div>
          </>}
        </TabsContent>

        <TabsContent value="status" className="min-w-0 space-y-3 pt-3">
          <div className="flex flex-col gap-3 sm:flex-row sm:items-end">
            <div className="flex-1 sm:max-w-sm"><Label htmlFor="duty-search">Search officers</Label><Input id="duty-search" value={search} onChange={e => set({ q: e.target.value })} placeholder="Name, staff ID, rank or shift" /></div>
            <div className="sm:w-56"><Label htmlFor="duty-status">Status · {formatDate(day)}</Label>
              <Select value={statusFilter} onValueChange={v => set({ status: v === "all" ? null : v })}>
                <SelectTrigger id="duty-status"><SelectValue /></SelectTrigger>
                <SelectContent><SelectItem value="all">All officers</SelectItem>{(Object.keys(DAY_STATUS_LABEL) as DayStatus[]).map(k => <SelectItem key={k} value={k}>{DAY_STATUS_LABEL[k]}</SelectItem>)}</SelectContent>
              </Select>
            </div>
          </div>
          {!statusRows.length ? <p className="py-6 text-sm text-muted-foreground">No officers match for {formatDate(day)}.</p> : <>
            <div className="divide-y md:hidden">{pager.pageItems.map(r => <article key={r.id} className="flex items-start justify-between gap-3 py-3">
              <div className="min-w-0"><h3 className="break-words font-medium">{r.name}</h3><p className="text-xs text-muted-foreground">{[r.rank, r.staff_id].filter(Boolean).join(" · ")}</p>
                <p className="text-sm text-muted-foreground">{r.shift ?? "No shift"}{r.att?.check_in ? ` · in ${time(r.att.check_in)}` : ""}{r.att?.check_out ? ` · out ${time(r.att.check_out)}` : ""}</p></div>
              <Badge variant={STATUS_VARIANT[r.status]}>{DAY_STATUS_LABEL[r.status]}</Badge>
            </article>)}</div>
            <div className="hidden min-w-0 overflow-x-auto md:block"><Table className="min-w-[700px]">
              <TableHeader><TableRow>{["Officer", "Rank", "Unit", "Shift", "In", "Out", "Status"].map(h => <TableHead key={h}>{h}</TableHead>)}</TableRow></TableHeader>
              <TableBody>{pager.pageItems.map(r => <TableRow key={r.id}>
                <TableCell className="font-medium">{r.name}<div className="text-xs font-normal text-muted-foreground">{r.staff_id}</div></TableCell>
                <TableCell>{r.rank ?? "—"}</TableCell><TableCell>{r.unit ?? "—"}</TableCell><TableCell>{r.shift ?? "—"}</TableCell>
                <TableCell>{time(r.att?.check_in)}</TableCell><TableCell>{time(r.att?.check_out)}</TableCell>
                <TableCell><Badge variant={STATUS_VARIANT[r.status]}>{DAY_STATUS_LABEL[r.status]}</Badge></TableCell>
              </TableRow>)}</TableBody>
            </Table></div>
            <ListPagination {...pager} label="officers" />
          </>}
        </TabsContent>
      </Tabs>

      {s.can_plan && planOpen && <PlanShiftDialog open={planOpen} onOpenChange={setPlanOpen} schedule={s} defaultDay={day} today={today} />}
      <RemoveDutyDialog target={removeTarget} onClose={() => setRemoveTarget(null)} today={today} />
    </>}
  </div>;
}
