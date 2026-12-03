import { useMemo, useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { Check, ChevronsUpDown } from "lucide-react";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { Label } from "@/components/ui/label";
import { DateInput } from "@/components/ui/date-input";
import { Popover, PopoverContent, PopoverTrigger } from "@/components/ui/popover";
import { Command, CommandEmpty, CommandGroup, CommandInput, CommandItem, CommandList } from "@/components/ui/command";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { useStaffIdDisplay } from "@/hooks/useStaffIdDisplay";
import { createNotification, getUserIdFromProfileId } from "@/lib/notifications";
import { formatDate } from "@/lib/date-format";
import { planConflict, type DutySchedule } from "@/lib/duty-schedule";
import { dutyRpcError } from "@/components/duty/duty-rpc";

const db = supabase as any;

export function PlanShiftDialog({ open, onOpenChange, schedule, defaultDay, today }: {
  open: boolean; onOpenChange: (open: boolean) => void; schedule: DutySchedule; defaultDay: string; today: string;
}) {
  const qc = useQueryClient();
  const { formatStaffId } = useStaffIdDisplay("directory");
  const [profileId, setProfileId] = useState("");
  const [shiftId, setShiftId] = useState("");
  const [start, setStart] = useState(defaultDay < today ? today : defaultDay);
  const [end, setEnd] = useState(defaultDay < today ? today : defaultDay);
  const [pickerOpen, setPickerOpen] = useState(false);
  const officers = useMemo(() => schedule.staff.filter(s => s.status === "active").map(p => ({ ...p, staff_id: formatStaffId(p.staff_id) })), [schedule.staff, formatStaffId]);
  const officer = officers.find(o => o.id === profileId);
  const conflict = profileId && start && end && end >= start ? planConflict(schedule, profileId, start, end) : null;
  const invalid = !profileId || !shiftId || !start || !end || end < start || end < today;

  const save = useMutation({
    mutationFn: async () => {
      const { data, error } = await db.rpc("command_plan_shift", { _profile_id: profileId, _shift_id: shiftId, _start: start, _end: end });
      if (error) throw new Error(dutyRpcError(error));
      return data as string;
    },
    onSuccess: async () => {
      qc.invalidateQueries({ queryKey: ["duty-schedule"] });
      qc.invalidateQueries({ queryKey: ["command-workforce"] });
      qc.invalidateQueries({ queryKey: ["roster-assignments"] });
      const shift = schedule.shifts.find(s => s.id === shiftId);
      toast.success(`${officer?.name ?? "Officer"} scheduled for ${shift?.name ?? "duty"}`);
      try {
        const userId = await getUserIdFromProfileId(profileId);
        if (userId) await createNotification({ userId, title: "New duty assignment", message: `You are scheduled for ${shift?.name ?? "duty"} from ${formatDate(start)} to ${formatDate(end)}.`, type: "shift" });
      } catch { /* the assignment is saved; a missed notice must not undo it */ }
      setProfileId(""); setShiftId(""); onOpenChange(false);
    },
    onError: (e: Error) => toast.error(e.message),
  });

  return <Dialog open={open} onOpenChange={onOpenChange}>
    <DialogContent className="max-w-lg">
      <DialogHeader>
        <DialogTitle>Plan a shift</DialogTitle>
        <DialogDescription>{schedule.command?.name}</DialogDescription>
      </DialogHeader>
      <div className="space-y-4">
        <div className="space-y-1.5">
          <Label htmlFor="plan-officer">Officer</Label>
          <Popover open={pickerOpen} onOpenChange={setPickerOpen}>
            <PopoverTrigger asChild>
              <Button id="plan-officer" variant="outline" role="combobox" aria-expanded={pickerOpen} className="w-full justify-between font-normal">
                <span className="truncate">{officer ? `${officer.name}${officer.staff_id ? ` · ${officer.staff_id}` : ""}` : "Choose an officer"}</span>
                <ChevronsUpDown className="ml-2 h-4 w-4 shrink-0 opacity-50" aria-hidden="true" />
              </Button>
            </PopoverTrigger>
            <PopoverContent className="w-[--radix-popover-trigger-width] p-0" align="start">
              <Command>
                <CommandInput placeholder="Search name, staff ID or rank…" />
                <CommandList className="max-h-[360px]">
                  <CommandEmpty>No active officer found.</CommandEmpty>
                  <CommandGroup>
                    {officers.map(o => <CommandItem key={o.id} value={`${o.name} ${o.staff_id ?? ""} ${o.rank ?? ""} ${o.unit ?? ""}`} onSelect={() => { setProfileId(o.id); setPickerOpen(false); }}>
                      <Check className={`mr-2 h-4 w-4 ${profileId === o.id ? "opacity-100" : "opacity-0"}`} aria-hidden="true" />
                      <span className="min-w-0"><span className="block truncate">{o.name}</span><span className="block truncate text-xs text-muted-foreground">{[o.rank, o.staff_id, o.unit].filter(Boolean).join(" · ")}</span></span>
                    </CommandItem>)}
                  </CommandGroup>
                </CommandList>
              </Command>
            </PopoverContent>
          </Popover>
        </div>
        <div className="space-y-1.5">
          <Label htmlFor="plan-shift">Shift</Label>
          <Select value={shiftId} onValueChange={setShiftId}>
            <SelectTrigger id="plan-shift"><SelectValue placeholder={schedule.shifts.length ? "Choose a shift" : "No shifts set up"} /></SelectTrigger>
            <SelectContent>{schedule.shifts.map(s => <SelectItem key={s.id} value={s.id}>{s.name}{s.start_time ? ` · ${s.start_time.slice(0, 5)}–${s.end_time?.slice(0, 5) ?? ""}` : ""}</SelectItem>)}</SelectContent>
          </Select>
        </div>
        <div className="grid gap-3 sm:grid-cols-2">
          <div className="space-y-1.5"><Label htmlFor="plan-start">From</Label><DateInput id="plan-start" value={start} onChange={e => { setStart(e.target.value); if (e.target.value && end < e.target.value) setEnd(e.target.value); }} /></div>
          <div className="space-y-1.5"><Label htmlFor="plan-end">To</Label><DateInput id="plan-end" value={end} onChange={e => setEnd(e.target.value)} /></div>
        </div>
        {end && start && end < start && <p role="alert" className="text-sm text-destructive">The end date must be on or after the start date.</p>}
        {end && end < today && <p role="alert" className="text-sm text-destructive">Past dates can't be planned.</p>}
        {conflict && <Alert variant="destructive"><AlertDescription>{conflict === "leave" ? "This officer is on approved leave during these dates." : "This officer already has duty planned during these dates. Remove or end that duty first."}</AlertDescription></Alert>}
      </div>
      <DialogFooter>
        <Button variant="outline" onClick={() => onOpenChange(false)}>Cancel</Button>
        <Button onClick={() => save.mutate()} disabled={invalid || !!conflict || save.isPending}>{save.isPending ? "Saving…" : "Save shift"}</Button>
      </DialogFooter>
    </DialogContent>
  </Dialog>;
}
