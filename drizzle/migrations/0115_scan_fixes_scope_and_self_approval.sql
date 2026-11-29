CREATE OR REPLACE FUNCTION public.account_is_active(_user_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT NOT EXISTS (
    SELECT 1 FROM public.profiles p
     WHERE p.user_id = _user_id
       AND (p.login_enabled IS FALSE OR p.deleted_at IS NOT NULL)
  );
$$;
REVOKE ALL ON FUNCTION public.account_is_active(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.account_is_active(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role app_role)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = _user_id AND role = _role
  ) AND public.account_is_active(_user_id)
$$;

CREATE OR REPLACE FUNCTION public.is_command_tier(_user_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = _user_id
      AND role::text IN ('admin','oic','2ic','staff_officer','supervisor','command_officer')
  ) AND public.account_is_active(_user_id)
$$;

CREATE OR REPLACE FUNCTION public.can_manage_command_tier(_user_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = _user_id AND role::text IN ('admin','oic','2ic')
  ) AND public.account_is_active(_user_id)
$$;

CREATE OR REPLACE FUNCTION public.can_manage_custom_roles(_user_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id=_user_id AND role::text IN ('admin','oic','2ic','chief_staff_officer'))
     AND public.account_is_active(_user_id)
$$;

CREATE OR REPLACE FUNCTION public.can_export_hrm(_kind text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = auth.uid()
    AND role IN ('admin','oic','2ic','staff_officer','chief_staff_officer','supervisor'))
    AND public.account_is_active(auth.uid());
$$;

CREATE OR REPLACE FUNCTION public.command_authority_level(_user_id uuid)
RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT CASE WHEN public.account_is_active(_user_id) THEN
    (SELECT COALESCE(MIN(CASE role::text
      WHEN 'admin' THEN 0
      WHEN 'oic' THEN 1
      WHEN '2ic' THEN 2
      ELSE 50 END), 99)
     FROM public.user_roles WHERE user_id = _user_id)
  ELSE 99 END
$$;

CREATE OR REPLACE FUNCTION public.has_profile_oversight_role(_user_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles ur
     WHERE ur.user_id = _user_id
       AND ur.role IN (
         'admin','oic','2ic','staff_officer','supervisor','command_officer',
         'head_of_administration','chief_staff_officer',
         'deputy_supervisor','deputy','shift_leader','deputy_shift_leader',
         'shift_supervisor','deputy_shift_supervisor','special_duties',
         'ipse_supervisor','ipse_deputy_supervisor',
         'head_of_processing','deputy_head_of_processing',
         'medical_officer','me_officer','project_manager'
       )
  ) AND public.account_is_active(_user_id);
$$;

-- Privileged account actions (password reset, account removal, provisioning):
-- unassigned profiles are reachable only by Super Admins.
CREATE OR REPLACE FUNCTION public.can_administer_staff_account(_user_id uuid, _profile_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT public.has_role(_user_id, 'admin')
      OR (public.account_is_active(_user_id) AND EXISTS (
        SELECT 1 FROM public.profiles p
         WHERE p.id = _profile_id
           AND (p.user_id = _user_id
                OR (p.org_unit_id IS NOT NULL AND public.has_org_access(_user_id, p.org_unit_id)))
      ));
$$;
REVOKE ALL ON FUNCTION public.can_administer_staff_account(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.can_administer_staff_account(uuid, uuid) TO service_role;

-- Scoped bulk snapshot restore.
CREATE OR REPLACE FUNCTION public.restore_staff_bulk_snapshot(p_snapshot_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_admin boolean;
  v_snap record;
  v_profiles_restored int := 0;
  v_ng_restored int := 0;
  v_row jsonb;
  v_scope uuid[];
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;
  v_admin := public.has_role(v_user, 'admin'::app_role);
  IF NOT (v_admin
    OR public.has_role(v_user,'oic'::app_role)
    OR public.has_role(v_user,'2ic'::app_role)
    OR public.has_role(v_user,'chief_staff_officer'::app_role)) THEN
    RAISE EXCEPTION 'Forbidden — command tier only';
  END IF;

  SELECT * INTO v_snap FROM public.staff_bulk_upload_snapshots WHERE id = p_snapshot_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Snapshot not found'; END IF;
  IF NOT v_admin AND v_snap.taken_by IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'Only the officer who took this snapshot or a Super Admin can restore it' USING ERRCODE='42501';
  END IF;

  SELECT coalesce(array_agg(s), '{}') INTO v_scope FROM public.user_org_scope(v_user) s;

  DELETE FROM public.shift_assignments sa
   WHERE sa.shift_id IN (SELECT id FROM public.shifts WHERE lower(name) LIKE '%night guard%')
     AND (v_admin OR EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = sa.profile_id AND p.org_unit_id = ANY(v_scope)));

  FOR v_row IN SELECT jsonb_array_elements(coalesce(v_snap.night_guard_data, '[]'::jsonb))
  LOOP
    IF v_admin OR EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = (v_row->>'profile_id')::uuid AND p.org_unit_id = ANY(v_scope)) THEN
      INSERT INTO public.shift_assignments (id, profile_id, shift_id, start_date, end_date, created_at)
      VALUES (
        COALESCE((v_row->>'id')::uuid, gen_random_uuid()),
        (v_row->>'profile_id')::uuid,
        (v_row->>'shift_id')::uuid,
        (v_row->>'start_date')::date,
        (v_row->>'end_date')::date,
        COALESCE((v_row->>'created_at')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_ng_restored := v_ng_restored + 1;
    END IF;
  END LOOP;

  FOR v_row IN SELECT jsonb_array_elements(coalesce(v_snap.profiles_data, '[]'::jsonb))
  LOOP
    UPDATE public.profiles SET
      first_name = COALESCE(v_row->>'first_name', first_name),
      last_name  = COALESCE(v_row->>'last_name', last_name),
      rank_id    = NULLIF(v_row->>'rank_id','')::uuid,
      department_id = NULLIF(v_row->>'department_id','')::uuid,
      phone      = v_row->>'phone',
      gender     = v_row->>'gender',
      status     = COALESCE((v_row->>'status')::staff_status, status),
      unit       = v_row->>'unit',
      shift_group = v_row->>'shift_group',
      ghana_card_number = v_row->>'ghana_card_number',
      email      = v_row->>'email',
      blood_group = v_row->>'blood_group',
      intake     = NULLIF(v_row->>'intake','')::int,
      training_designation = v_row->>'training_designation',
      staff_category = v_row->>'staff_category',
      office     = v_row->>'office'
    WHERE staff_id = v_row->>'staff_id'
      AND (v_admin OR org_unit_id = ANY(v_scope));
    IF FOUND THEN v_profiles_restored := v_profiles_restored + 1; END IF;
  END LOOP;

  UPDATE public.staff_bulk_upload_snapshots
     SET restored_at = now(), restored_by = v_user
   WHERE id = p_snapshot_id;

  RETURN jsonb_build_object('profiles_restored', v_profiles_restored, 'night_guard_restored', v_ng_restored);
END;
$function$;

-- New fuel requests always start as submitted, with no decision recorded.
CREATE OR REPLACE FUNCTION public.guard_fuel_request_insert()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  NEW.status := 'submitted';
  NEW.reviewed_by := NULL;
  NEW.reviewed_by_name := NULL;
  NEW.reviewed_at := NULL;
  NEW.review_note := NULL;
  NEW.litres_issued := NULL;
  NEW.issued_by := NULL;
  NEW.issued_at := NULL;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_fuel_request_insert() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS guard_fuel_request_insert ON public.fuel_requests;
CREATE TRIGGER guard_fuel_request_insert BEFORE INSERT ON public.fuel_requests
  FOR EACH ROW EXECUTE FUNCTION public.guard_fuel_request_insert();

-- Self-entered certifications wait for independent verification.
CREATE OR REPLACE FUNCTION public.guard_self_certification_status()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NULL OR public.has_role(auth.uid(), 'admin'::app_role) THEN
    RETURN NEW;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = NEW.profile_id AND p.user_id = auth.uid()) THEN
    RETURN NEW;
  END IF;
  IF NEW.expiry_date IS NOT NULL AND NEW.expiry_date < current_date THEN
    NEW.status := 'expired';
  ELSIF TG_OP = 'UPDATE'
    AND OLD.status = 'valid'
    AND NEW.certification_name IS NOT DISTINCT FROM OLD.certification_name
    AND NEW.issuing_body IS NOT DISTINCT FROM OLD.issuing_body
    AND NEW.date_obtained IS NOT DISTINCT FROM OLD.date_obtained
    AND NEW.expiry_date IS NOT DISTINCT FROM OLD.expiry_date
    AND NEW.certificate_number IS NOT DISTINCT FROM OLD.certificate_number
    AND NEW.file_path IS NOT DISTINCT FROM OLD.file_path THEN
    NEW.status := 'valid';
  ELSE
    NEW.status := 'pending';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_self_certification_status() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS guard_self_certification_status ON public.certifications;
CREATE TRIGGER guard_self_certification_status BEFORE INSERT OR UPDATE ON public.certifications
  FOR EACH ROW EXECUTE FUNCTION public.guard_self_certification_status();

-- Report recipients must be staff addresses or approved external contacts.
CREATE OR REPLACE FUNCTION public.validate_attendance_report_recipient()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  NEW.email := lower(btrim(NEW.email));
  IF NOT (
    EXISTS (SELECT 1 FROM public.profiles p WHERE lower(p.email) = NEW.email AND p.deleted_at IS NULL)
    OR EXISTS (SELECT 1 FROM public.interlink_contacts c WHERE c.approved AND lower(c.email) = NEW.email)
  ) THEN
    RAISE EXCEPTION 'Recipient must be a registered staff email or an approved external contact' USING ERRCODE='42501';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.validate_attendance_report_recipient() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS validate_attendance_report_recipient ON public.attendance_report_recipients;
CREATE TRIGGER validate_attendance_report_recipient BEFORE INSERT OR UPDATE ON public.attendance_report_recipients
  FOR EACH ROW EXECUTE FUNCTION public.validate_attendance_report_recipient();