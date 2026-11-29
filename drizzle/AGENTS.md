# Database migration rules
- Role helpers (`has_role`, `is_command_tier`, etc.) require `account_is_active`; self-entered certifications are stored pending until another officer saves them; new fuel requests are always forced to submitted — why: disabled accounts and self-approval must not keep or grant authority.
