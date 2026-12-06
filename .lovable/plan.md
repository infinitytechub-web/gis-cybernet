# Cybersecurity SOC, API Security and Vulnerability Dashboards

## Goal
Add a Security Operations area to the Admin Console with three linked dashboards (SOC Monitoring, API Security, Vulnerability Management) and AI-assisted analysis, built on the security records the system already keeps, with no invented figures.

## What already exists and will be reused
- Security alerts with thresholds, acknowledgement and a 10-minute scan (`/security-monitoring`).
- Firewall events, rules, threat feeds and quarantine.
- Failed sign-in records, MFA challenge log, sensitive-read log, hash-chained security audit log.
- System check runs (`security_scan_runs`) and a CI security scan workflow.
- In-app notifications and the existing email dispatcher.

Nothing above is replaced or restructured. New records are added beside them.

## Who can see it
- Super Admins, plus individual administrators a Super Admin explicitly grants (same per-person grant used elsewhere).
- OIC/2IC keep today's Security Monitoring page as it is, but do not get the new dashboards.
- Enforced in the database and server functions, not only in the menu. Everyone else is refused and the menu entry is hidden.

## Screens

### 1. SOC Monitoring (`/admin/soc`)
- Live tiles: open alerts, incidents by status, severity breakdown, events in the last 1h / 24h / 7d, last scan time.
- Threat categories: brute-force/credential attacks, SQL injection, XSS, CSRF, remote code execution, local/remote file inclusion, request floods (DoS/DDoS pattern), suspicious access patterns.
- Alert feed with evidence (the underlying events that triggered it), acknowledge, and "open incident".
- Incident records: status (open, investigating, contained, resolved, false positive), assignee, notes timeline, linked alerts, immutable history.
- Auto-refresh through the existing shared live subscription; 25 rows per page.

### 2. API Security (`/admin/soc/api`)
- Inventory of the system's server functions and database procedures: sign-in requirement, caller checks, last reviewed.
- OWASP API Security Top 10 scorecard: each item shows status, evidence and recommendation.
- Traffic view from recorded events: refused requests, repeated authorization failures per account, rate anomalies, third-party call failures.
- Risk rating per endpoint and an audit trail of reviews. Keys and tokens are never shown or logged; only whether a secret is set.

### 3. Vulnerability Management (`/admin/soc/vulnerabilities`)
- Register: severity, affected component, impact, recommended fix, status (open, in progress, fixed, accepted risk, false positive), owner, due date, history.
- Sources:
  - Automated configuration checks run inside the system (access rules, unsigned-in reachability, accounts without MFA, stale sessions).
  - Dependency and code-scan results sent in by the existing CI security scan through a key-protected intake.
  - Manual entry by an authorised administrator after an assessment.
- Filters, CSV export (formula-safe), remediation ageing chart.

### 4. AI-assisted analysis
- "Analyse" on an alert, incident or time window: summary, related events, suggested priority and response steps.
- Uses the Lovable AI Gateway from the server, with minimised fields (no passwords, tokens or personal details).
- Every AI output is labelled "AI suggestion – not verified" and stored separately. AI can never open, close or confirm an incident; a named administrator must.

### 5. Notifications and reports
- New high/critical alerts and incident changes create in-app notifications for authorised administrators only.
- Daily and on-demand incident report (on-screen, print, CSV).

## Honest limits
- The app cannot see raw network traffic. DoS/DDoS is detected as request floods reaching the application; man-in-the-middle attacks cannot be detected from inside the app, so that item will show transport-security checks (HTTPS, cookie/session settings) rather than a live detector.
- Injection/XSS/RCE/LFI/RFI detection is pattern-based on requests and inputs the system records; it flags attempts, not confirmed breaches.
- Code scanning happens in CI, not inside the running app; the dashboard displays and tracks its results.

## Build order
1. Wake the hosted database (currently paused) and confirm the live shape of the existing security tables and what the firewall actually records for requests.
2. Database: detection rule catalogue, event-to-alert classification, incident and notes tables, API inventory and OWASP assessment tables, vulnerability register, AI insight table; access function and policies; immutable history.
3. Extend the 10-minute scan to classify the new threat categories from firewall events, failed sign-ins and authorization failures.
4. Server functions: AI analysis, CI findings intake, configuration checks.
5. The three screens, Admin Console links, menu registration.
6. Notifications and reports.
7. Tests: detection rules against sample events, access refusal for ordinary users and OIC/2IC, AI cannot change incident state, intake rejects unsigned calls, phone and desktop layout.

## Technical details
- Access: `can_view_soc(uid)` security-definer = `admin` role or active `command_tier_grants` capability `soc`; all policies `TO authenticated`; writes through RPCs (`soc_open_incident`, `soc_update_incident`, `soc_add_note`, `vuln_upsert`, `vuln_set_status`, `api_record_review`). Every new table gets explicit grants and RLS.
- Reuse `security_monitor_alerts` (add `category`, `incident_id`, `evidence` as nullable columns) rather than a second alert table; `security_incidents` is for physical incidents and is left alone, so cyber incidents go in new `soc_incidents`, `soc_incident_events`.
- New tables: `soc_detection_rules`, `soc_incidents`, `soc_incident_events`, `soc_ai_insights`, `api_inventory`, `api_risk_assessments`, `vulnerabilities`, `vulnerability_events`.
- Edge functions: `soc-ai-analyse` (verifies caller, reads through caller scope, validates returned references, audits runs), `vuln-ingest` (HMAC secret header, schema-validated, idempotent on scanner + finding id).
- Aggregates come from invoker RPCs with exact counts; no client-side totals over capped lists.
- Module keys added to `rbac.ts` so menu and routes agree.

## Optional ideas
- Email digest of critical incidents.
- Weekly PDF security report.
- Automatic temporary IP block on confirmed flood patterns.
