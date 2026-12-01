// Turns server errors from the duty schedule functions into plain messages.
export const DUTY_NOT_READY = "Duty planning isn't switched on yet: a database update for this screen is still waiting to be applied.";
export function isDutyNotReady(error: { code?: string; message?: string } | null | undefined) {
  return !!error && (error.code === "PGRST202" || /could not find the function/i.test(error.message ?? ""));
}
export function dutyRpcError(error: { code?: string; message?: string }) {
  if (isDutyNotReady(error)) return DUTY_NOT_READY;
  if (error.code === "42501") return error.message || "You are not authorised to change this duty.";
  return error.message || "The duty change could not be saved.";
}
