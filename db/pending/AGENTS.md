# Pending database changes
- Command Duty Schedule reuses shift_assignments, approved leave and attendance through caller-derived branch RPCs; planning/removal is OIC/2IC scoped with Super Admin override, officer locks, conflict checks and audited changes — why: no duplicate duty register or client-authorised assignment writes.
- Pending SQL is not an applied migration; apply it with the migration tool and verify before removing it — why: paused Cloud must not be reported as a deployed change.
