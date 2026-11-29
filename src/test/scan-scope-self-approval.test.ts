// @vitest-environment jsdom
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { execFileSync } from "node:child_process";
import { chownSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Applies the real migration to a disposable PostgreSQL cluster; never touches
// the project database.
const dir = mkdtempSync(join(tmpdir(), "scan-scope-pg-"));
const dataDir = join(dir, "data");
const root = process.getuid?.() === 0;
const owner = "scan_test_owner";
const port = "55441";
const ADMIN = "00000000-0000-0000-0000-0000000000a1";
const OIC = "00000000-0000-0000-0000-0000000000b1";
const DISABLED = "00000000-0000-0000-0000-0000000000c1";
const STAFF = "00000000-0000-0000-0000-0000000000d1";
const UNIT = "00000000-0000-0000-0000-000000000100";
const OTHER_UNIT = "00000000-0000-0000-0000-000000000200";
const P_OIC = "10000000-0000-0000-0000-0000000000b1";
const P_DISABLED = "10000000-0000-0000-0000-0000000000c1";
const P_STAFF = "10000000-0000-0000-0000-0000000000d1";
const P_UNASSIGNED = "10000000-0000-0000-0000-0000000000e1";
const P_OTHER = "10000000-0000-0000-0000-0000000000f1";
let started = false;

function pg(command: string, args: string[]) {
  return root
    ? execFileSync("setpriv", ["--reuid=1000", "--regid=1000", "--clear-groups", command, ...args], { encoding: "utf8" })
    : execFileSync(command, args, { encoding: "utf8" });
}
function sql(query: string) {
  return execFileSync("psql", ["-X", "-qAt", "-v", "ON_ERROR_STOP=1", "-h", dir, "-p", port, "-U", owner, "-d", "postgres"], { input: query, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"] }).trim();
}
function as(user: string, query: string) {
  return sql(`BEGIN; SET LOCAL "test.user"='${user}'; ${query}; ROLLBACK;`);
}

beforeAll(() => {
  if (root) chownSync(dir, 1000, 1000);
  pg("initdb", ["-D", dataDir, "-U", owner, "--auth=trust", "--no-locale"]);
  pg("pg_ctl", ["-D", dataDir, "-l", join(dir, "server.log"), "-o", `-k ${dir} -p ${port} -c listen_addresses=''`, "-w", "start"]);
  started = true;
  sql(`CREATE SCHEMA auth;
    CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
    CREATE TYPE public.app_role AS ENUM ('admin','oic','2ic','staff_officer','supervisor','command_officer','chief_staff_officer','head_of_administration','deputy_supervisor','deputy','shift_leader','deputy_shift_leader','shift_supervisor','deputy_shift_supervisor','special_duties','ipse_supervisor','ipse_deputy_supervisor','head_of_processing','deputy_head_of_processing','medical_officer','me_officer','project_manager','staff');
    CREATE TYPE public.staff_status AS ENUM ('active','inactive','retired','interdicted');
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql AS $$ SELECT nullif(current_setting('test.user',true),'')::uuid $$;
    CREATE TABLE public.profiles(id uuid PRIMARY KEY,user_id uuid,org_unit_id uuid,staff_id text,email text,login_enabled boolean DEFAULT true,deleted_at timestamptz,
      first_name text,last_name text,rank_id uuid,department_id uuid,phone text,gender text,status public.staff_status DEFAULT 'active',unit text,shift_group text,
      ghana_card_number text,blood_group text,intake int,training_designation text,staff_category text,office text);
    CREATE TABLE public.user_roles(user_id uuid,role public.app_role);
    CREATE TABLE public.test_scope(user_id uuid,unit uuid);
    CREATE FUNCTION public.user_org_scope(_user_id uuid) RETURNS SETOF uuid LANGUAGE sql AS $$ SELECT unit FROM public.test_scope WHERE user_id=_user_id $$;
    CREATE FUNCTION public.has_org_access(_user_id uuid,_org_unit_id uuid) RETURNS boolean LANGUAGE sql AS $$ SELECT _org_unit_id IN (SELECT public.user_org_scope(_user_id)) $$;
    CREATE TABLE public.shifts(id uuid PRIMARY KEY,name text);
    CREATE TABLE public.shift_assignments(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),profile_id uuid,shift_id uuid,start_date date,end_date date,created_at timestamptz DEFAULT now());
    CREATE TABLE public.staff_bulk_upload_snapshots(id uuid PRIMARY KEY,taken_by uuid,profiles_data jsonb,night_guard_data jsonb,restored_at timestamptz,restored_by uuid);
    CREATE TABLE public.fuel_requests(id serial PRIMARY KEY,requested_by uuid,status text DEFAULT 'submitted',reviewed_by uuid,reviewed_by_name text,reviewed_at timestamptz,review_note text,litres_issued numeric,issued_by uuid,issued_at timestamptz);
    CREATE TABLE public.certifications(id serial PRIMARY KEY,profile_id uuid,certification_name text,issuing_body text,date_obtained date,expiry_date date,certificate_number text,status text DEFAULT 'valid',notes text,file_path text);
    CREATE TABLE public.interlink_contacts(email text,approved boolean);
    CREATE TABLE public.attendance_report_recipients(id serial PRIMARY KEY,email text,period text);
    INSERT INTO public.profiles(id,user_id,org_unit_id,staff_id,email,login_enabled) VALUES
      ('${P_OIC}','${OIC}','${UNIT}','OIC-1','oic@gis.local',true),
      ('${P_DISABLED}','${DISABLED}','${UNIT}','DIS-1','dis@gis.local',false),
      ('${P_STAFF}','${STAFF}','${UNIT}','STF-1','staff@gis.local',true),
      ('${P_UNASSIGNED}',null,null,'UNA-1',null,true),
      ('${P_OTHER}',null,'${OTHER_UNIT}','OTH-1',null,true);
    INSERT INTO public.user_roles VALUES('${ADMIN}','admin'),('${OIC}','oic'),('${DISABLED}','oic'),('${DISABLED}','medical_officer'),('${STAFF}','staff');
    INSERT INTO public.test_scope VALUES('${OIC}','${UNIT}'),('${DISABLED}','${UNIT}');
    INSERT INTO public.interlink_contacts VALUES('partner@agency.gov.gh',true),('pending@agency.gov.gh',false);
    INSERT INTO public.staff_bulk_upload_snapshots VALUES('20000000-0000-0000-0000-000000000001','${ADMIN}','[]','[]',null,null);`);
  sql(readFileSync("drizzle/migrations/0115_scan_fixes_scope_and_self_approval.sql", "utf8"));
}, 30_000);
afterAll(() => {
  if (started) pg("pg_ctl", ["-D", dataDir, "-m", "immediate", "-w", "stop"]);
  rmSync(dir, { recursive: true, force: true });
});

describe("turned-off accounts lose role powers", () => {
  it("keeps roles for active accounts", () => expect(sql(`SELECT has_role('${OIC}','oic')`)).toBe("t"));
  it("ignores roles of a login-disabled account", () => {
    expect(sql(`SELECT has_role('${DISABLED}','medical_officer'), is_command_tier('${DISABLED}'), has_profile_oversight_role('${DISABLED}'), command_authority_level('${DISABLED}')`)).toBe("f|f|f|99");
  });
  it("ignores roles of a deleted staff record", () => {
    expect(sql(`BEGIN; UPDATE profiles SET deleted_at=now() WHERE id='${P_OIC}'; SELECT has_role('${OIC}','oic'); ROLLBACK;`)).toBe("f");
  });
});

describe("privileged account actions stay inside the command", () => {
  it("lets a command head act on staff in their command", () => expect(sql(`SELECT can_administer_staff_account('${OIC}','${P_STAFF}')`)).toBe("t"));
  it("blocks a command head on staff with no command", () => expect(sql(`SELECT can_administer_staff_account('${OIC}','${P_UNASSIGNED}')`)).toBe("f"));
  it("blocks a command head on another command's staff", () => expect(sql(`SELECT can_administer_staff_account('${OIC}','${P_OTHER}')`)).toBe("f"));
  it("blocks a disabled command head", () => expect(sql(`SELECT can_administer_staff_account('${DISABLED}','${P_STAFF}')`)).toBe("f"));
  it("lets a Super Admin act on unassigned staff", () => expect(sql(`SELECT can_administer_staff_account('${ADMIN}','${P_UNASSIGNED}')`)).toBe("t"));
});

describe("roster snapshot restore", () => {
  it("blocks a command head restoring someone else's snapshot", () => {
    expect(() => as(OIC, "SELECT restore_staff_bulk_snapshot('20000000-0000-0000-0000-000000000001')")).toThrow(/Only the officer/);
  });
});

describe("fuel requests start unapproved", () => {
  it("stores a self-approved insert as submitted with no reviewer", () => {
    expect(as(STAFF, `INSERT INTO fuel_requests(requested_by,status,reviewed_by,litres_issued) VALUES('${STAFF}','approved','${STAFF}',50); SELECT status, reviewed_by IS NULL, litres_issued IS NULL FROM fuel_requests`)).toBe("submitted|t|t");
  });
});

describe("self-entered certifications need verification", () => {
  it("marks one's own new certificate as awaiting verification", () => {
    expect(as(STAFF, `INSERT INTO certifications(profile_id,certification_name,status) VALUES('${P_STAFF}','First Aid','valid'); SELECT status FROM certifications`)).toBe("pending");
  });
  it("marks an expired own certificate as expired", () => {
    expect(as(STAFF, `INSERT INTO certifications(profile_id,certification_name,expiry_date,status) VALUES('${P_STAFF}','First Aid','2020-01-01','valid'); SELECT status FROM certifications`)).toBe("expired");
  });
  it("resets a verified certificate when its details are changed by the owner", () => {
    expect(sql(`BEGIN; INSERT INTO certifications(id,profile_id,certification_name,status) VALUES(9,'${P_STAFF}','First Aid','valid');
      SET LOCAL "test.user"='${STAFF}'; UPDATE certifications SET certification_name='Advanced First Aid', status='valid' WHERE id=9; SELECT status FROM certifications WHERE id=9; ROLLBACK;`)).toBe("pending");
  });
  it("lets another officer verify the certificate", () => {
    expect(as(OIC, `INSERT INTO certifications(profile_id,certification_name,status) VALUES('${P_STAFF}','First Aid','valid'); SELECT status FROM certifications`)).toBe("valid");
  });
});

describe("attendance report recipients", () => {
  it("accepts a staff email", () => expect(sql("BEGIN; INSERT INTO attendance_report_recipients(email,period) VALUES('Staff@gis.local','weekly'); SELECT email FROM attendance_report_recipients; ROLLBACK;")).toBe("staff@gis.local"));
  it("accepts an approved external contact", () => expect(sql("BEGIN; INSERT INTO attendance_report_recipients(email,period) VALUES('partner@agency.gov.gh','weekly'); SELECT count(*) FROM attendance_report_recipients; ROLLBACK;")).toBe("1"));
  it.each(["someone@gmail.com", "pending@agency.gov.gh"])("rejects %s", email => {
    expect(() => sql(`INSERT INTO attendance_report_recipients(email,period) VALUES('${email}','weekly')`)).toThrow(/registered staff email/);
  });
});
