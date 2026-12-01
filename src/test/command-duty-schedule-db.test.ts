// @vitest-environment jsdom
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { execFileSync } from "node:child_process";
import { chownSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Applies the duty schedule SQL to a disposable PostgreSQL cluster; never touches
// the project database.
const SQL_FILE = "db/pending/command_duty_schedule.sql";
const dir = mkdtempSync(join(tmpdir(), "duty-schedule-pg-"));
const dataDir = join(dir, "data");
const root = process.getuid?.() === 0;
const owner = "duty_test_owner";
const port = "55443";
const ADMIN = "00000000-0000-0000-0000-0000000000a1";
const OIC = "00000000-0000-0000-0000-0000000000b1";
const SUP = "00000000-0000-0000-0000-0000000000c1";
const STAFF = "00000000-0000-0000-0000-0000000000d1";
const UNIT = "00000000-0000-0000-0000-000000000100";
const CHILD = "00000000-0000-0000-0000-000000000110";
const OTHER = "00000000-0000-0000-0000-000000000200";
const P_OIC = "10000000-0000-0000-0000-0000000000b1";
const P_SUP = "10000000-0000-0000-0000-0000000000c1";
const P_STAFF = "10000000-0000-0000-0000-0000000000d1";
const P_CHILD = "10000000-0000-0000-0000-0000000000e1";
const P_OTHER = "10000000-0000-0000-0000-0000000000f1";
const P_LEAVE = "10000000-0000-0000-0000-0000000000a2";
const P_RETIRED = "10000000-0000-0000-0000-0000000000a3";
const SHIFT = "30000000-0000-0000-0000-000000000001";
let started = false;

function pg(command: string, args: string[]) {
  return root
    ? execFileSync("setpriv", ["--reuid=1000", "--regid=1000", "--clear-groups", command, ...args], { encoding: "utf8" })
    : execFileSync(command, args, { encoding: "utf8" });
}
function sql(query: string) {
  return execFileSync("psql", ["-X", "-qAt", "-v", "ON_ERROR_STOP=1", "-h", dir, "-p", port, "-U", owner, "-d", "postgres"], { input: query, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"] }).trim();
}
function as(user: string, query: string, keep = false) {
  return sql(`BEGIN; SET LOCAL "test.user"='${user}'; ${query}; ${keep ? "COMMIT" : "ROLLBACK"};`);
}
const day = (offset: number) => { const d = new Date(); d.setUTCDate(d.getUTCDate() + offset); return d.toISOString().slice(0, 10); };

beforeAll(() => {
  if (root) chownSync(dir, 1000, 1000);
  pg("initdb", ["-D", dataDir, "-U", owner, "--auth=trust", "--no-locale"]);
  pg("pg_ctl", ["-D", dataDir, "-l", join(dir, "server.log"), "-o", `-k ${dir} -p ${port} -c listen_addresses='' -c timezone=UTC`, "-w", "start"]);
  started = true;
  sql(`CREATE SCHEMA auth;
    CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
    CREATE TYPE public.app_role AS ENUM ('admin','oic','2ic','staff_officer','supervisor','command_officer','chief_staff_officer','staff');
    CREATE TYPE public.staff_status AS ENUM ('active','inactive','retired','interdicted');
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql AS $$ SELECT nullif(current_setting('test.user',true),'')::uuid $$;
    CREATE TABLE public.org_units(id uuid PRIMARY KEY,parent_id uuid,name text);
    CREATE TABLE public.ranks(id uuid PRIMARY KEY,name text);
    CREATE TABLE public.profiles(id uuid PRIMARY KEY,user_id uuid,org_unit_id uuid,staff_id text,first_name text,last_name text,rank_id uuid,status public.staff_status DEFAULT 'active',deleted_at timestamptz);
    CREATE TABLE public.user_roles(user_id uuid,role public.app_role);
    CREATE TABLE public.command_tier_grants(user_id uuid,capability text,revoked_at timestamptz,expires_at timestamptz);
    CREATE TABLE public.shifts(id uuid PRIMARY KEY,name text,start_time time,end_time time);
    CREATE TABLE public.shift_assignments(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),profile_id uuid,shift_id uuid,start_date date,end_date date,created_at timestamptz DEFAULT now());
    CREATE TABLE public.leave_requests(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),profile_id uuid,status text,start_date date,end_date date);
    CREATE TABLE public.attendances(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),profile_id uuid,date date,status text,check_in timestamptz,check_out timestamptz);
    CREATE TABLE public.system_audit_log(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),action text,entity_type text,entity_id uuid,performed_by uuid,details jsonb,created_at timestamptz DEFAULT now());
    CREATE FUNCTION public.has_role(_u uuid,_r public.app_role) RETURNS boolean LANGUAGE sql AS $$ SELECT EXISTS(SELECT 1 FROM public.user_roles WHERE user_id=_u AND role=_r) $$;
    CREATE FUNCTION public.is_command_tier(_u uuid) RETURNS boolean LANGUAGE sql AS $$ SELECT EXISTS(SELECT 1 FROM public.user_roles WHERE user_id=_u AND role::text IN ('admin','oic','2ic','staff_officer','supervisor','command_officer')) $$;
    CREATE FUNCTION public.is_scoped_staff_officer(_u uuid) RETURNS boolean LANGUAGE sql AS $$ SELECT false $$;
    CREATE FUNCTION public.org_unit_descendants(_u uuid) RETURNS SETOF uuid LANGUAGE sql AS $$ WITH RECURSIVE t AS (SELECT _u id UNION SELECT o.id FROM public.org_units o JOIN t ON o.parent_id=t.id) SELECT id FROM t $$;
    CREATE FUNCTION public.user_org_scope(_u uuid) RETURNS SETOF uuid LANGUAGE sql AS $$ SELECT public.org_unit_descendants(p.org_unit_id) FROM public.profiles p WHERE p.user_id=_u $$;
    CREATE FUNCTION public.is_command_head_for(_uid uuid,_unit uuid) RETURNS boolean LANGUAGE sql AS $$ SELECT _uid IS NOT NULL AND _unit IS NOT NULL AND (public.has_role(_uid,'oic') OR public.has_role(_uid,'2ic')) AND _unit IN (SELECT public.user_org_scope(_uid)) $$;
    INSERT INTO public.org_units VALUES('${UNIT}',null,'Amasaman'),('${CHILD}','${UNIT}','Amasaman Sub'),('${OTHER}',null,'Legon');
    INSERT INTO public.profiles(id,user_id,org_unit_id,staff_id,first_name,last_name,status) VALUES
      ('${P_OIC}','${OIC}','${UNIT}','OIC-1','Ama','Head','active'),
      ('${P_SUP}','${SUP}','${UNIT}','SUP-1','Kofi','Sup','active'),
      ('${P_STAFF}','${STAFF}','${UNIT}','STF-1','Yaw','Staff','active'),
      ('${P_CHILD}',null,'${CHILD}','CHD-1','Esi','Child','active'),
      ('${P_OTHER}',null,'${OTHER}','OTH-1','Kojo','Other','active'),
      ('${P_LEAVE}',null,'${UNIT}','LEV-1','Abena','Leave','active'),
      ('${P_RETIRED}',null,'${UNIT}','RET-1','Kwesi','Retired','retired');
    INSERT INTO public.user_roles VALUES('${ADMIN}','admin'),('${OIC}','oic'),('${SUP}','supervisor'),('${STAFF}','staff');
    INSERT INTO public.shifts VALUES('${SHIFT}','Morning','06:00','14:00');
    INSERT INTO public.leave_requests(profile_id,status,start_date,end_date) VALUES('${P_LEAVE}','approved','${day(2)}','${day(6)}');`);
  sql(readFileSync(SQL_FILE, "utf8"));
}, 30_000);
afterAll(() => {
  if (started) pg("pg_ctl", ["-D", dataDir, "-m", "immediate", "-w", "stop"]);
  rmSync(dir, { recursive: true, force: true });
});

const plan = (who: string, profile: string, from: string, to: string) =>
  as(who, `SELECT public.command_plan_shift('${profile}','${SHIFT}','${from}','${to}') IS NOT NULL`);

describe("command duty schedule rules", () => {
  it("lets the command OIC plan duty for officers in their command and its sub-units", () => {
    expect(plan(OIC, P_STAFF, day(0), day(3))).toBe("t");
    expect(plan(OIC, P_CHILD, day(0), day(3))).toBe("t");
  });
  it("refuses planning for another command's officer or by non-heads", () => {
    expect(() => plan(OIC, P_OTHER, day(0), day(3))).toThrow(/Only the command OIC\/2IC/);
    expect(() => plan(SUP, P_STAFF, day(0), day(3))).toThrow(/Only the command OIC\/2IC/);
    expect(() => plan(STAFF, P_STAFF, day(0), day(3))).toThrow(/Only the command OIC\/2IC/);
  });
  it("lets a Super Admin plan for any command", () => {
    expect(plan(ADMIN, P_OTHER, day(0), day(1))).toBe("t");
  });
  it("blocks duty that clashes with approved leave", () => {
    expect(() => plan(OIC, P_LEAVE, day(5), day(9))).toThrow(/approved leave/);
    expect(plan(OIC, P_LEAVE, day(7), day(9))).toBe("t");
  });
  it("blocks a second duty assignment over the same dates, including open-ended ones", () => {
    sql(`INSERT INTO public.shift_assignments(profile_id,shift_id,start_date,end_date) VALUES('${P_SUP}','${SHIFT}','${day(-10)}',null)`);
    expect(() => plan(OIC, P_SUP, day(20), day(22))).toThrow(/already has a duty assignment/);
  });
  it("refuses inactive officers and past or invalid dates", () => {
    expect(() => plan(OIC, P_RETIRED, day(0), day(1))).toThrow(/Only active officers/);
    expect(() => plan(OIC, P_STAFF, day(-5), day(-1))).toThrow(/Past duty dates/);
    expect(() => plan(OIC, P_STAFF, day(3), day(1))).toThrow(/valid start and end/);
  });
  it("shows only the caller's command branch and who may plan", () => {
    const oic = JSON.parse(as(OIC, `SELECT public.command_duty_schedule('${day(0)}','${day(6)}')::text`));
    expect(oic.can_plan).toBe(true);
    expect(oic.staff.map((s: { id: string }) => s.id)).toContain(P_CHILD);
    expect(oic.staff.map((s: { id: string }) => s.id)).not.toContain(P_OTHER);
    expect(oic.leave).toHaveLength(1);
    const sup = JSON.parse(as(SUP, `SELECT public.command_duty_schedule('${day(0)}','${day(6)}')::text`));
    expect(sup.can_plan).toBe(false);
    expect(() => as(STAFF, `SELECT public.command_duty_schedule('${day(0)}','${day(6)}')`)).toThrow(/Command tier authorization/);
    expect(() => as(OIC, `SELECT public.command_duty_schedule('${day(0)}','${day(60)}')`)).toThrow(/up to six weeks/);
  });
  it("needs a reason to remove duty, keeps history of duty already started and audits it", () => {
    const started = sql(`INSERT INTO public.shift_assignments(profile_id,shift_id,start_date,end_date) VALUES('${P_STAFF}','${SHIFT}','${day(-30)}','${day(-20)}') RETURNING id`);
    const running = sql(`INSERT INTO public.shift_assignments(profile_id,shift_id,start_date,end_date) VALUES('${P_CHILD}','${SHIFT}','${day(-3)}','${day(10)}') RETURNING id`);
    expect(() => as(OIC, `SELECT public.command_remove_shift_assignment('${running}','')`)).toThrow(/Give a reason/);
    expect(() => as(OIC, `SELECT public.command_remove_shift_assignment('${started}','Wrong officer')`)).toThrow(/Completed duty records/);
    expect(() => as(SUP, `SELECT public.command_remove_shift_assignment('${running}','Wrong officer')`)).toThrow(/Only the command OIC\/2IC/);
    expect(as(OIC, `SELECT public.command_remove_shift_assignment('${running}','Redeployed')`, true)).toBe("ended");
    expect(sql(`SELECT end_date=CURRENT_DATE-1 FROM public.shift_assignments WHERE id='${running}'`)).toBe("t");
    expect(sql(`SELECT details->>'reason' FROM public.system_audit_log WHERE entity_id='${running}'`)).toBe("Redeployed");
  });
});
