// @vitest-environment jsdom
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { execFileSync } from "node:child_process";
import { chownSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Applies the real Security Operations SQL to a disposable PostgreSQL cluster;
// never touches the project database.
const dir = mkdtempSync(join(tmpdir(), "soc-pg-"));
const dataDir = join(dir, "data");
const root = process.getuid?.() === 0;
const owner = "soc_test_owner";
const port = "55447";
const ADMIN = "00000000-0000-0000-0000-0000000000a1";
const ADMIN2 = "00000000-0000-0000-0000-0000000000a2";
const OIC = "00000000-0000-0000-0000-0000000000b1";
const GRANTED = "00000000-0000-0000-0000-0000000000c1";
const STAFF = "00000000-0000-0000-0000-0000000000d1";
const DISABLED = "00000000-0000-0000-0000-0000000000e1";
let started = false;

function pg(command: string, args: string[]) {
  return root
    ? execFileSync("setpriv", ["--reuid=1000", "--regid=1000", "--clear-groups", command, ...args], { encoding: "utf8" })
    : execFileSync(command, args, { encoding: "utf8" });
}
function sql(query: string) {
  return execFileSync("psql", ["-X", "-qAt", "-v", "ON_ERROR_STOP=1", "-h", dir, "-p", port, "-U", owner, "-d", "postgres"], { input: query, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"] }).trim();
}
/** Runs as a signed-in app user (role + identity), rolled back afterwards. */
function as(user: string, query: string) {
  return sql(`BEGIN; SET LOCAL "test.user"='${user}'; SET LOCAL ROLE authenticated; ${query}; ROLLBACK;`);
}
/** Runs as the automated service caller (no signed-in user). */
function service(query: string) {
  return sql(`BEGIN; SET LOCAL ROLE service_role; ${query}; ROLLBACK;`);
}

beforeAll(() => {
  if (root) chownSync(dir, 1000, 1000);
  pg("initdb", ["-D", dataDir, "-U", owner, "--auth=trust", "--no-locale"]);
  pg("pg_ctl", ["-D", dataDir, "-l", join(dir, "server.log"), "-o", `-k ${dir} -p ${port} -c listen_addresses=''`, "-w", "start"]);
  started = true;
  sql(`CREATE SCHEMA auth;
    CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
    GRANT USAGE ON SCHEMA public, auth TO anon, authenticated, service_role;
    CREATE TYPE public.app_role AS ENUM ('admin','oic','2ic','staff');
    CREATE TYPE public.firewall_action AS ENUM ('allow','warn','quarantine','block');
    CREATE TYPE public.firewall_event_layer AS ENUM ('file','url','auth','waf');
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('test.user',true),'')::uuid $$;
    CREATE TABLE public.profiles(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),user_id uuid,first_name text,last_name text,login_enabled boolean DEFAULT true,deleted_at timestamptz);
    CREATE TABLE public.user_roles(user_id uuid,role public.app_role);
    CREATE FUNCTION public.account_is_active(_u uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER AS $$ SELECT NOT EXISTS(SELECT 1 FROM public.profiles p WHERE p.user_id=_u AND (p.login_enabled=false OR p.deleted_at IS NOT NULL)) $$;
    CREATE FUNCTION public.has_role(_u uuid,_r public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER AS $$ SELECT EXISTS(SELECT 1 FROM public.user_roles WHERE user_id=_u AND role=_r) AND public.account_is_active(_u) $$;
    CREATE TABLE public.command_tier_grants(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),user_id uuid NOT NULL,capability text NOT NULL,reason text,granted_by uuid NOT NULL,expires_at timestamptz,revoked_at timestamptz);
    GRANT SELECT,INSERT,UPDATE,DELETE ON public.command_tier_grants TO authenticated;
    CREATE TABLE public.notifications(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),user_id uuid NOT NULL,title text NOT NULL,message text NOT NULL,type text NOT NULL DEFAULT 'general',reference_id uuid,is_read boolean NOT NULL DEFAULT false,created_at timestamptz NOT NULL DEFAULT now());
    CREATE TABLE public.security_monitor_settings(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),enabled boolean DEFAULT true,last_run_at timestamptz,created_at timestamptz DEFAULT now());
    INSERT INTO public.security_monitor_settings DEFAULT VALUES;
    CREATE TABLE public.security_monitor_alerts(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),rule_key text NOT NULL,severity text NOT NULL DEFAULT 'high',subject_key text NOT NULL DEFAULT 'unknown',subject_user_id uuid,subject_label text,
      event_count int NOT NULL DEFAULT 0,threshold int NOT NULL DEFAULT 0,window_start timestamptz NOT NULL,window_end timestamptz NOT NULL,details jsonb NOT NULL DEFAULT '{}',acknowledged_at timestamptz,acknowledged_by uuid,acknowledge_note text,created_at timestamptz NOT NULL DEFAULT now());
    CREATE UNIQUE INDEX security_monitor_alerts_dedupe ON public.security_monitor_alerts(rule_key,subject_key,window_start);
    GRANT SELECT ON public.security_monitor_alerts TO authenticated;
    ALTER TABLE public.security_monitor_alerts ENABLE ROW LEVEL SECURITY;
    CREATE POLICY "Admin tier reads monitor alerts" ON public.security_monitor_alerts FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'admin') OR public.has_role(auth.uid(),'oic'));
    CREATE TABLE public.failed_login_attempts(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),staff_id text NOT NULL,attempted_at timestamptz NOT NULL DEFAULT now(),ip_address text);
    CREATE TABLE public.firewall_events(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),layer public.firewall_event_layer NOT NULL,action public.firewall_action NOT NULL,subject text NOT NULL,details jsonb NOT NULL DEFAULT '{}',user_id uuid,user_label text,ip_address text,created_at timestamptz NOT NULL DEFAULT now());
    CREATE TABLE public.security_audit_log(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),category text,action text NOT NULL,severity text DEFAULT 'info',actor_id uuid,actor_label text,subject text,details jsonb NOT NULL DEFAULT '{}',ip_address text,created_at timestamptz NOT NULL DEFAULT now());
    CREATE TABLE public.sensitive_table_access_log(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),table_name text NOT NULL,action text NOT NULL,accessed_by uuid,accessed_by_name text,ip_address text,created_at timestamptz NOT NULL DEFAULT now());
    CREATE TABLE public.security_scan_runs(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),status text,warn_count int DEFAULT 0,error_count int DEFAULT 0,started_at timestamptz DEFAULT now());
    INSERT INTO public.profiles(user_id,first_name,last_name,login_enabled) VALUES
      ('${ADMIN}','ADA','ADMIN',true),('${ADMIN2}','BEN','ADMIN',true),('${OIC}','OLA','OIC',true),('${GRANTED}','GIFTY','GRANT',true),('${STAFF}','SAM','STAFF',true),('${DISABLED}','DAN','DISABLED',false);
    INSERT INTO public.user_roles VALUES('${ADMIN}','admin'),('${ADMIN2}','admin'),('${OIC}','oic'),('${GRANTED}','staff'),('${STAFF}','staff'),('${DISABLED}','admin');
    INSERT INTO public.command_tier_grants(user_id,capability,granted_by) VALUES('${GRANTED}','soc','${ADMIN}');`);
  sql(readFileSync("db/pending/soc_security_operations.sql", "utf8"));
  // Applying twice must be harmless.
  sql(readFileSync("db/pending/soc_security_operations.sql", "utf8"));
}, 60_000);
afterAll(() => {
  if (started) pg("pg_ctl", ["-D", dataDir, "-m", "immediate", "-w", "stop"]);
  rmSync(dir, { recursive: true, force: true });
});

describe("who can open Security Operations", () => {
  it("allows a Super Admin and an explicitly granted administrator", () => {
    expect(as(ADMIN, "SELECT can_view_soc()")).toBe("t");
    expect(as(GRANTED, "SELECT can_view_soc()")).toBe("t");
  });
  it("refuses OIC, ordinary staff and a turned-off Super Admin", () => {
    expect(as(OIC, "SELECT can_view_soc()")).toBe("f");
    expect(as(STAFF, "SELECT can_view_soc()")).toBe("f");
    expect(as(DISABLED, "SELECT can_view_soc()")).toBe("f");
  });
  it("refuses every dashboard read for ordinary users and OIC", () => {
    for (const fn of ["soc_overview()", "api_security_overview()", "vuln_overview()", "soc_assignable_admins()"]) {
      expect(() => as(STAFF, `SELECT ${fn}`)).toThrow(/Security Operations access required/);
      expect(() => as(OIC, `SELECT ${fn}`)).toThrow(/Security Operations access required/);
    }
  });
  it("hides the registers from ordinary users at the table level", () => {
    sql(`SELECT vuln_record_finding('semgrep','code_scan','t-1','Hidden finding','high','src/x.ts','d','i','r')`);
    expect(as(STAFF, "SELECT count(*) FROM vulnerabilities")).toBe("0");
    expect(as(OIC, "SELECT count(*) FROM vulnerabilities")).toBe("0");
    expect(as(ADMIN, "SELECT count(*) FROM vulnerabilities")).toBe("1");
    expect(() => as(ADMIN, "INSERT INTO vulnerabilities(reference,title,severity,source,component) VALUES('X','Direct write','low','manual','c')")).toThrow(/permission denied/);
  });
  it("lets only a Super Admin issue or revoke the grant", () => {
    expect(() => as(OIC, `INSERT INTO command_tier_grants(user_id,capability,granted_by) VALUES('${OIC}','soc','${OIC}')`)).toThrow(/Only Super Admins/);
    expect(() => as(GRANTED, `UPDATE command_tier_grants SET expires_at=NULL WHERE capability='soc'`)).toThrow(/Only Super Admins/);
    expect(as(ADMIN, `UPDATE command_tier_grants SET revoked_at=now() WHERE capability='soc'; SET LOCAL "test.user"='${GRANTED}'; SELECT can_view_soc()`)).toBe("f");
  });
  it("does not let signed-out visitors call anything", () => {
    for (const fn of ["can_view_soc()", "soc_overview()", "soc_scan()", "vuln_run_config_checks()", "api_sync_database_functions()"]) {
      expect(() => sql(`BEGIN; SET LOCAL ROLE anon; SELECT ${fn}; ROLLBACK;`)).toThrow(/permission denied/);
    }
  });
});

describe("threat detection uses recorded events", () => {
  const seed = `
    INSERT INTO failed_login_attempts(staff_id,ip_address) SELECT 'GIS-001','10.0.0.9' FROM generate_series(1,6);
    INSERT INTO failed_login_attempts(staff_id,ip_address) SELECT 'GIS-'||g,'10.0.0.50' FROM generate_series(100,111) g;
    INSERT INTO firewall_events(layer,action,subject,details,user_id,user_label) VALUES
      ('waf','block','search box','{"reason":"SQL injection (UNION)","sample":"1 UNION SELECT password"}','${STAFF}','SAM STAFF'),
      ('waf','quarantine','note field','{"reason":"Inline <script> tag"}','${STAFF}','SAM STAFF'),
      ('waf','quarantine','file param','{"reason":"Path traversal","sample":"../../etc/passwd"}','${STAFF}','SAM STAFF'),
      ('url','block','redirect','{"sample":"page=http://evil.example/x.txt"}',NULL,NULL),
      ('file','quarantine','invoice.php','{}','${STAFF}','SAM STAFF'),
      ('url','allow','https://gis.gov.gh','{"sample":"union select"}','${STAFF}','SAM STAFF');
    INSERT INTO security_audit_log(action,subject,actor_id,actor_label) SELECT 'request_refused','CSRF origin not allowed','${STAFF}','SAM STAFF' FROM generate_series(1,3);`;
  const scan = (after: string) => service(`${seed} SELECT soc_scan(); ${after}`);

  it("raises an alert per category with the triggering events as evidence", () => {
    const cats = scan("SELECT string_agg(DISTINCT category, ',' ORDER BY category) FROM security_monitor_alerts");
    expect(cats).toBe("brute_force,csrf,lfi,rce,rfi,sqli,xss");
    expect(scan("SELECT event_count, jsonb_array_length(evidence), subject_label FROM security_monitor_alerts WHERE rule_key='brute_force_account'")).toBe("6|6|GIS-001");
    expect(scan("SELECT event_count FROM security_monitor_alerts WHERE rule_key='credential_attack_address'")).toBe("12");
  });
  it("ignores allowed traffic and quiet periods", () => {
    expect(scan("SELECT count(*) FROM security_monitor_alerts WHERE rule_key='sqli_attempt'")).toBe("1");
    expect(service("SELECT (soc_scan()->>'alerts_created')::int")).toBe("0");
  });
  it("does not duplicate an alert when the scan runs again", () => {
    expect(scan("SELECT (soc_scan()->>'alerts_created')::int")).toBe("0");
  });
  it("notifies only Security Operations administrators about high alerts", () => {
    const who = scan("SELECT string_agg(DISTINCT user_id::text, ',' ORDER BY user_id::text) FROM notifications");
    expect(who.split(",").sort()).toEqual([ADMIN, ADMIN2, GRANTED].sort());
  });
  it("keeps classified threat alerts away from OIC while leaving the original alerts visible", () => {
    sql(`INSERT INTO security_monitor_alerts(rule_key,window_start,window_end) VALUES('role_change_burst',now(),now());
         INSERT INTO security_monitor_alerts(rule_key,category,window_start,window_end) VALUES('sqli_attempt','sqli',now()-interval '3 days',now())`);
    expect(as(OIC, "SELECT string_agg(rule_key, ',') FROM security_monitor_alerts")).toBe("role_change_burst");
    expect(as(ADMIN, "SELECT count(*) FROM security_monitor_alerts")).toBe("2");
    expect(() => as(OIC, "SELECT security_monitor_acknowledge((SELECT id FROM security_monitor_alerts LIMIT 1 OFFSET 0), 'x')")).not.toThrow();
    sql("DELETE FROM security_monitor_alerts");
  });
  it("refuses a manual scan by an ordinary user", () => {
    expect(() => as(STAFF, "SELECT soc_scan()")).toThrow(/Security Operations access required/);
  });
});

describe("incidents need a named administrator and keep their history", () => {
  const open = `SELECT soc_open_incident('Repeated sign-in attack','brute_force','high','Seen overnight')`;
  it("opens with a reference, suspected state and a history entry", () => {
    expect(as(ADMIN, `${open}; SELECT reference ~ '^INC-\\d{4}-\\d{5}$', status, verification, opened_by_label FROM soc_incidents`)).toBe("t|open|suspected|ADA ADMIN");
    expect(as(ADMIN, `${open}; SELECT kind FROM soc_incident_events`)).toBe("opened");
  });
  it("requires evidence notes to confirm and a note to close", () => {
    expect(() => as(ADMIN, `${open}; SELECT soc_update_incident((SELECT id FROM soc_incidents), NULL, 'confirmed')`)).toThrow(/evidence/);
    expect(() => as(ADMIN, `${open}; SELECT soc_update_incident((SELECT id FROM soc_incidents), 'resolved')`)).toThrow(/note/);
    expect(as(ADMIN, `${open}; SELECT soc_update_incident((SELECT id FROM soc_incidents), 'resolved', 'confirmed', NULL, 'Logs show 6 attempts; account locked'); SELECT status, verification, verified_by, resolved_at IS NOT NULL FROM soc_incidents`)).toBe(`resolved|confirmed|${ADMIN}|t`);
  });
  it("only assigns to Security Operations administrators", () => {
    expect(() => as(ADMIN, `${open}; SELECT soc_update_incident((SELECT id FROM soc_incidents), NULL, NULL, '${STAFF}')`)).toThrow(/only be assigned/);
    expect(as(ADMIN, `${open}; SELECT soc_update_incident((SELECT id FROM soc_incidents), NULL, NULL, '${GRANTED}'); SELECT assigned_to_label FROM soc_incidents`)).toBe("GIFTY GRANT");
  });
  it("refuses ordinary users and blocks edits to history", () => {
    expect(() => as(STAFF, open)).toThrow(/Security Operations access required/);
    expect(() => sql(`BEGIN; SET LOCAL "test.user"='${ADMIN}'; ${open}; UPDATE soc_incident_events SET note='changed'; ROLLBACK;`)).toThrow(/cannot be changed/);
    expect(() => sql(`BEGIN; SET LOCAL "test.user"='${ADMIN}'; ${open}; DELETE FROM soc_incident_events; ROLLBACK;`)).toThrow(/cannot be changed/);
  });
});

describe("AI analysis is advisory only", () => {
  const record = `SELECT soc_record_ai_insight('incident',(SELECT id FROM soc_incidents),NULL,'test-model','Looks like a credential attack','critical',false,'["Lock the account"]','[]',ARRAY['00000000-0000-0000-0000-00000000ffff']::uuid[],6)`;
  it("stores the suggestion without changing the incident", () => {
    const out = as(ADMIN, `SELECT soc_open_incident('Sign-in attack','brute_force','low'); ${record}; SELECT severity, status, verification FROM soc_incidents; SELECT suggested_priority, cardinality(related_alert_ids) FROM soc_ai_insights`);
    expect(out.split("\n").slice(-2)).toEqual(["low|open|suspected", "critical|0"]);
  });
  it("cannot be written directly or by ordinary users", () => {
    expect(() => as(ADMIN, "INSERT INTO soc_ai_insights(target_kind,model,summary,requested_by) VALUES('window','m','s',auth.uid())")).toThrow(/permission denied/);
    expect(() => as(STAFF, "SELECT soc_record_ai_insight('window',NULL,24,'m','s','low',true,'[]','[]','{}',0)")).toThrow(/Security Operations access required/);
  });
});

describe("vulnerability register", () => {
  const add = `SELECT vuln_upsert(NULL,'Weak session timeout','medium','assessment','Sign-in','Found in review','Sessions stay open','Shorten timeout')`;
  it("records a manual finding with a reference and history", () => {
    expect(as(ADMIN, `${add}; SELECT reference ~ '^VUL-', status, created_by_label FROM vulnerabilities WHERE scanner='manual'`)).toBe("t|open|ADA ADMIN");
  });
  it("needs a note to mark fixed, accepted or false positive", () => {
    expect(() => as(ADMIN, `${add}; SELECT vuln_set_status((SELECT id FROM vulnerabilities WHERE scanner='manual'),'accepted_risk')`)).toThrow(/note/);
    expect(as(ADMIN, `${add}; SELECT vuln_set_status((SELECT id FROM vulnerabilities WHERE scanner='manual'),'fixed','Timeout now 15 minutes'); SELECT status, fixed_at IS NOT NULL FROM vulnerabilities WHERE scanner='manual'`)).toBe("fixed|t");
  });
  it("refuses ordinary users and hand-entered scanner findings", () => {
    expect(() => as(STAFF, add)).toThrow(/Security Operations access required/);
    expect(() => as(ADMIN, add.replace("'assessment'", "'dependency_scan'"))).toThrow(/manual or assessment/);
  });
  it("accepts scanner results only from the automated intake", () => {
    const body = `'[{"id":"GHSA-1","title":"lodash prototype pollution","severity":"high","component":"lodash@4.17.20","remediation":"Upgrade to 4.17.21"},{"id":"","title":"skipped"}]'::jsonb`;
    expect(() => as(ADMIN, `SELECT vuln_ingest('pnpm-audit','dependency_scan',${body})`)).toThrow(/permission denied/);
    expect(service(`SELECT vuln_ingest('pnpm-audit','dependency_scan',${body})`)).toBe('{"seen": 0, "closed": 0, "created": 1, "reopened": 0}');
    expect(() => service(`SELECT vuln_ingest('manual','dependency_scan',${body})`)).toThrow(/Invalid scanner/);
  });
  it("is idempotent, reopens a returning finding and keeps human decisions", () => {
    const one = `'[{"id":"GHSA-1","title":"lodash prototype pollution","severity":"high","component":"lodash"}]'::jsonb`;
    const out = sql(`BEGIN; SELECT vuln_ingest('pnpm-audit','dependency_scan',${one}); SELECT vuln_ingest('pnpm-audit','dependency_scan',${one});
      SELECT count(*) FROM vulnerabilities WHERE scanner='pnpm-audit';
      SELECT vuln_ingest('pnpm-audit','dependency_scan','[]'::jsonb,true); SELECT status FROM vulnerabilities WHERE scanner='pnpm-audit';
      SELECT vuln_ingest('pnpm-audit','dependency_scan',${one}); SELECT status FROM vulnerabilities WHERE scanner='pnpm-audit';
      UPDATE vulnerabilities SET status='accepted_risk' WHERE scanner='pnpm-audit';
      SELECT vuln_ingest('pnpm-audit','dependency_scan',${one},true); SELECT status FROM vulnerabilities WHERE scanner='pnpm-audit'; ROLLBACK;`).split("\n");
    expect(out[2]).toBe("1");
    expect(out[4]).toBe("fixed");
    expect(out[6]).toBe("open");
    expect(out[8]).toBe("accepted_risk");
  });
  it("finds real configuration weaknesses and closes them when corrected", () => {
    const out = sql(`BEGIN; CREATE TABLE public.zz_open_table(id int); GRANT SELECT ON public.zz_open_table TO authenticated;
      SET LOCAL "test.user"='${ADMIN}'; SELECT vuln_run_config_checks()->>'findings';
      SELECT description LIKE '%zz_open_table%', severity, status FROM vulnerabilities WHERE external_id='rls_disabled';
      DO $$ DECLARE t text; BEGIN FOR t IN SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind='r' AND NOT c.relrowsecurity LOOP EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t); END LOOP; END $$;
      SELECT vuln_run_config_checks()->>'closed'; SELECT status FROM vulnerabilities WHERE external_id='rls_disabled'; ROLLBACK;`).split("\n");
    expect(Number(out[0])).toBeGreaterThanOrEqual(1);
    expect(out[1]).toBe("t|high|open");
    expect(Number(out[2])).toBeGreaterThanOrEqual(1);
    expect(out[3]).toBe("fixed");
  });
});

describe("API inventory and OWASP reviews", () => {
  it("lists callable database procedures from the live catalogue", () => {
    expect(as(ADMIN, "SELECT api_sync_database_functions() > 0; SELECT auth_mode FROM api_inventory WHERE name='soc_overview'; SELECT count(*) FROM api_inventory WHERE name IN ('vuln_ingest','soc_block_change')")).toBe("t\nsigned_in\n0");
  });
  it("records a review with who and when, and keeps the history", () => {
    const out = as(ADMIN, `SELECT api_sync_database_functions(); SELECT api_record_review((SELECT id FROM api_inventory WHERE name='soc_overview'),'low','restricted','Checked caller guard'); SELECT risk_level, last_reviewed_by_label FROM api_inventory WHERE name='soc_overview'; SELECT count(*) FROM api_risk_assessments`);
    expect(out.split("\n").slice(-2)).toEqual(["low|ADA ADMIN", "1"]);
    expect(() => as(ADMIN, `SELECT api_record_assessment('API1','pass','')`)).toThrow(/evidence/);
    expect(() => as(ADMIN, `SELECT api_record_assessment('API11','pass','checked')`)).toThrow(/Unknown OWASP/);
    expect(() => as(STAFF, `SELECT api_record_assessment('API1','pass','checked')`)).toThrow(/Security Operations access required/);
  });
  it("reports only counted figures in the overviews", () => {
    const o = JSON.parse(as(ADMIN, "SELECT soc_overview()"));
    expect(o.alerts.open).toBe(0);
    expect(o.incidents.active).toBe(0);
    expect(o.alerts.by_day_7d).toHaveLength(7);
    const v = JSON.parse(as(ADMIN, "SELECT vuln_overview()"));
    expect(v.open).toBe(1);
    expect(JSON.parse(as(ADMIN, "SELECT api_security_overview()")).owasp).toEqual({});
  });
});
