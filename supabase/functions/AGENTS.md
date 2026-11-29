# Function security rules

- Record email content and PDFs are generated server-side from exact caller-RLS records; recipients retain staff/approved-contact checks and arbitrary attachments are rejected — why: the organizational sender must not relay caller-written messages or files.
- Client profile notices identify a recorded review by request ID; server derives recipient, outcome and fixed details link and requires the recorded reviewer — why: role membership cannot authorize invented transactional notices.
- Staff-ID email resolution requires verified password proof; public passkey options are account-independent and credential-to-account binding occurs after signature verification — why: preserve sign-in without disclosing account emails or passkey enrollment.
- Untrusted sign-in failures are audit-only; record_failed_login cannot modify account access and is_staff_locked reads persisted locks only — why: outsiders must not disable staff accounts or expire administrator locks.
- Privileged account actions (password reset, account removal, provisioning) authorize through `can_administer_staff_account`; unassigned profiles are Super Admin-only — why: a null command must never widen delegated reach.
- Bulk staff/roster uploads and attendance reports scope non-admin callers to `user_org_scope`; recipients are re-checked against staff or approved contacts on every send — why: service-role reads/writes must not cross command boundaries.
