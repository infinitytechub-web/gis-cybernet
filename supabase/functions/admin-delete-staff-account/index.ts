import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.4";
import { assertCsrfSafe, csrfDeniedResponse } from "../_shared/csrf.ts";
import { hasStaffAdminAuthority, STAFF_ADMIN_DENIED } from "../_shared/staff-admin-auth.ts";
import { canAdministerStaffAccount, orgScopeDeniedResponse } from "../_shared/org-scope.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cybernet-app",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { headers: corsHeaders });
  }

  // CSRF defence — verifies same-app origin + custom header for state-changing calls.
  // Internal/service-role/cron callers bypass automatically (see _shared/csrf.ts).
  const __csrf = assertCsrfSafe(req);
  if (!__csrf.ok) return csrfDeniedResponse(corsHeaders, __csrf.reason);

  try {
    const authHeader = req.headers.get("Authorization");
    if (!authHeader) {
      return new Response(JSON.stringify({ error: "Missing authorization" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

    // Verify caller
    const userClient = createClient(supabaseUrl, anonKey, {
      global: { headers: { Authorization: authHeader } },
    });
    const { data: { user }, error: userErr } = await userClient.auth.getUser();
    if (userErr || !user) {
      return new Response(JSON.stringify({ error: "Invalid session" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const admin = createClient(supabaseUrl, serviceKey);

    // Caller must hold admin role or a delegated staff-administration grant
    if (!(await hasStaffAdminAuthority(admin, user.id))) {
      return new Response(JSON.stringify({ error: STAFF_ADMIN_DENIED }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const body = await req.json().catch(() => ({}));
    const profileId: string | undefined = body.profile_id;
    const reason: string = String(body.reason ?? "").trim();

    if (!profileId || typeof profileId !== "string") {
      return new Response(JSON.stringify({ error: "profile_id is required" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }
    if (reason.length < 4) {
      return new Response(JSON.stringify({ error: "A reason of at least 4 characters is required" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Hierarchical RBAC — the target must sit inside the caller's command scope
    // (Regional Command → Sector → District → Station → Unit). Admins bypass.
    if (!(await canAdministerStaffAccount(admin, user.id, profileId))) {
      return orgScopeDeniedResponse(corsHeaders);
    }

    // Lookup profile
    const { data: profile, error: profErr } = await admin
      .from("profiles")
      .select("id, user_id, staff_id, first_name, last_name, rank_id, department_id")
      .eq("id", profileId)
      .single();
    if (profErr || !profile) {
      return new Response(JSON.stringify({ error: "Profile not found" }), {
        status: 404,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Self-delete protection
    if (profile.user_id && profile.user_id === user.id) {
      return new Response(JSON.stringify({ error: "You cannot delete your own account" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Reserved system accounts protection
    const reserved = new Set(["ADMIN-001", "DEPUTY-001"]);
    if (profile.staff_id && reserved.has(profile.staff_id)) {
      return new Response(JSON.stringify({ error: `${profile.staff_id} is a protected system account and cannot be deleted` }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Audit BEFORE delete (so we have the entity_id)
    await admin.from("system_audit_log").insert({
      action: "deleted_staff_account",
      entity_type: "staff_account",
      entity_id: profile.id,
      performed_by: user.id,
      details: {
        staff_id: profile.staff_id,
        name: `${profile.last_name ?? ""} ${profile.first_name ?? ""}`.trim(),
        previous: {
          rank_id: profile.rank_id,
          department_id: profile.department_id,
          user_id: profile.user_id,
        },
        reason,
        deleted_at: new Date().toISOString(),
      },
    });

    // Soft delete: a hard delete would cascade into immutable audit/security
    // history and fail. Purging is a separate admin-only controlled step.
    const { error: delProfErr } = await admin.from("profiles").update({
      deleted_at: new Date().toISOString(),
      deleted_by: user.id,
      deletion_reason: reason,
      status: "inactive",
    }).eq("id", profile.id);
    if (delProfErr) {
      console.error("admin-delete-staff-account soft delete error:", delProfErr.message);
      return new Response(JSON.stringify({ error: "Failed to delete profile" }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Block sign-in for the linked account without destroying history
    if (profile.user_id) {
      const { error: banErr } = await admin.auth.admin.updateUserById(profile.user_id, { ban_duration: "876000h" });
      if (banErr) {
        console.error("admin-delete-staff-account ban error:", banErr.message);
        return new Response(
          JSON.stringify({ ok: true, warning: "Record deleted but sign-in could not be disabled", staff_id: profile.staff_id }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }
    }

    return new Response(
      JSON.stringify({
        ok: true,
        staff_id: profile.staff_id,
        name: `${profile.last_name ?? ""} ${profile.first_name ?? ""}`.trim(),
      }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" } },
    );
  } catch (err: any) {
    console.error("admin-delete-staff-account error:", err?.message ?? String(err));
    return new Response(JSON.stringify({ error: "An internal error occurred" }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
