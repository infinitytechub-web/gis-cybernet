import { useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { Label } from "@/components/ui/label";
import { Textarea } from "@/components/ui/textarea";
import { formatDate } from "@/lib/date-format";
import { dutyRpcError } from "@/components/duty/duty-rpc";

const db = supabase as any;
export type RemoveTarget = { id: string; officer: string; shift: string; start_date: string; end_date: string | null };

export function RemoveDutyDialog({ target, onClose, today }: { target: RemoveTarget | null; onClose: () => void; today: string }) {
  const qc = useQueryClient();
  const [reason, setReason] = useState("");
  const started = !!target && target.start_date < today;
  const remove = useMutation({
    mutationFn: async () => {
      if (!target) throw new Error("Choose a duty assignment first.");
      const { data, error } = await db.rpc("command_remove_shift_assignment", { _id: target.id, _reason: reason.trim() });
      if (error) throw new Error(dutyRpcError(error));
      return data as string;
    },
    onSuccess: (outcome) => {
      qc.invalidateQueries({ queryKey: ["duty-schedule"] });
      qc.invalidateQueries({ queryKey: ["command-workforce"] });
      qc.invalidateQueries({ queryKey: ["roster-assignments"] });
      toast.success(outcome === "ended" ? "Duty ended from today" : "Duty removed");
      setReason(""); onClose();
    },
    onError: (e: Error) => toast.error(e.message),
  });
  return <Dialog open={!!target} onOpenChange={open => { if (!open) { setReason(""); onClose(); } }}>
    <DialogContent className="max-w-md">
      <DialogHeader>
        <DialogTitle>{started ? "End this duty" : "Remove this duty"}</DialogTitle>
        <DialogDescription>
          {target && <>{target.officer} · {target.shift} · {formatDate(target.start_date)} – {target.end_date ? formatDate(target.end_date) : "open-ended"}. </>}
          {started ? "Days already worked stay on record; the duty stops from today." : "The planned duty will be taken off the schedule."}
        </DialogDescription>
      </DialogHeader>
      <div className="space-y-1.5">
        <Label htmlFor="remove-duty-reason">Reason</Label>
        <Textarea id="remove-duty-reason" value={reason} onChange={e => setReason(e.target.value)} placeholder="Why is this duty being changed?" />
      </div>
      <DialogFooter>
        <Button variant="outline" onClick={onClose}>Cancel</Button>
        <Button variant="destructive" disabled={reason.trim().length < 3 || remove.isPending} onClick={() => remove.mutate()}>{remove.isPending ? "Saving…" : started ? "End duty" : "Remove duty"}</Button>
      </DialogFooter>
    </DialogContent>
  </Dialog>;
}
