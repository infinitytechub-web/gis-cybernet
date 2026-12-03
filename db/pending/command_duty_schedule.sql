-- Command Duty Schedule: command-scoped read of planned shifts, approved leave and
-- attendance, plus OIC/2IC (or Super Admin) planning through server-checked RPCs.

CREATE OR REPLACE FUNCTION public.command_duty_schedule(_from date, _to date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE uid uuid := auth.uid(); home uuid; branch uuid[]; ids uuid[]; plan boolean;
BEGIN
 IF uid IS NULL OR NOT (public.is_command_tier(uid) OR public.has_role(uid,'chief_staff_officer')) THEN
  RAISE EXCEPTION 'Command tier authorization required' USING ERRCODE='42501'; END IF;
 IF public.is_scoped_staff_officer(uid) AND NOT EXISTS(SELECT 1 FROM public.command_tier_grants g WHERE g.user_id=uid AND g.capability='hr' AND g.revoked_at IS NULL AND (g.expires_at IS NULL OR g.expires_at>now())) THEN
  RAISE EXCEPTION 'Human Resource access required' USING ERRCODE='42501'; END IF;
 IF _from IS NULL OR _to IS NULL OR _to<_from OR _to-_from>41 THEN RAISE EXCEPTION 'Choose a schedule period of up to six weeks'; END IF;
 SELECT p.org_unit_id INTO home FROM public.profiles p WHERE p.user_id=uid AND p.deleted_at IS NULL;
 IF home IS NULL THEN RETURN jsonb_build_object('assigned',false); END IF;
 SELECT array_agg(d) INTO branch FROM public.org_unit_descendants(home) d;
 SELECT coalesce(array_agg(p.id),ARRAY[]::uuid[]) INTO ids FROM public.profiles p WHERE p.deleted_at IS NULL AND p.org_unit_id=ANY(branch);
 plan := public.has_role(uid,'admin') OR public.is_command_head_for(uid,home);
 RETURN jsonb_build_object('assigned',true,'as_of',now(),'from',_from,'to',_to,'can_plan',plan,
  'command',(SELECT jsonb_build_object('id',id,'name',name) FROM public.org_units WHERE id=home),
  'staff',coalesce((SELECT jsonb_agg(jsonb_build_object('id',p.id,'name',btrim(concat_ws(' ',p.first_name,p.last_name)),'staff_id',p.staff_id,'rank',r.name,'unit',u.name,'status',p.status) ORDER BY p.last_name,p.first_name,p.id)
    FROM public.profiles p LEFT JOIN public.ranks r ON r.id=p.rank_id LEFT JOIN public.org_units u ON u.id=p.org_unit_id WHERE p.id=ANY(ids)),'[]'::jsonb),
  'shifts',coalesce((SELECT jsonb_agg(jsonb_build_object('id',s.id,'name',s.name,'start_time',s.start_time,'end_time',s.end_time) ORDER BY s.start_time NULLS LAST,s.name) FROM public.shifts s),'[]'::jsonb),
  'assignments',coalesce((SELECT jsonb_agg(jsonb_build_object('id',a.id,'profile_id',a.profile_id,'shift_id',a.shift_id,'start_date',a.start_date,'end_date',a.end_date) ORDER BY a.start_date,a.id)
    FROM public.shift_assignments a WHERE a.profile_id=ANY(ids) AND a.start_date<=_to AND (a.end_date IS NULL OR a.end_date>=_from)),'[]'::jsonb),
  'leave',coalesce((SELECT jsonb_agg(jsonb_build_object('id',l.id,'profile_id',l.profile_id,'start_date',l.start_date,'end_date',l.end_date) ORDER BY l.start_date,l.id)
    FROM public.leave_requests l WHERE l.profile_id=ANY(ids) AND l.status='approved' AND l.start_date<=_to AND l.end_date>=_from),'[]'::jsonb),
  'attendance',coalesce((SELECT jsonb_agg(jsonb_build_object('profile_id',t.profile_id,'date',t.date,'status',t.status,'check_in',t.check_in,'check_out',t.check_out) ORDER BY t.date,t.profile_id)
    FROM public.attendances t WHERE t.profile_id=ANY(ids) AND t.date BETWEEN _from AND _to),'[]'::jsonb));
END $$;

CREATE OR REPLACE FUNCTION public.command_plan_shift(_profile_id uuid, _shift_id uuid, _start date, _end date)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE uid uuid := auth.uid(); p public.profiles; result uuid;
BEGIN
 IF uid IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE='42501'; END IF;
 IF _start IS NULL OR _end IS NULL OR _end<_start THEN RAISE EXCEPTION 'Choose a valid start and end date'; END IF;
 IF _end-_start>92 THEN RAISE EXCEPTION 'Plan up to three months at a time'; END IF;
 IF _end<CURRENT_DATE THEN RAISE EXCEPTION 'Past duty dates cannot be planned'; END IF;
 SELECT * INTO p FROM public.profiles WHERE id=_profile_id AND deleted_at IS NULL FOR UPDATE;
 IF p.id IS NULL THEN RAISE EXCEPTION 'Officer not found'; END IF;
 IF NOT (public.has_role(uid,'admin') OR public.is_command_head_for(uid,p.org_unit_id)) THEN
  RAISE EXCEPTION 'Only the command OIC/2IC can plan duty for this officer' USING ERRCODE='42501'; END IF;
 IF p.status::text<>'active' THEN RAISE EXCEPTION 'Only active officers can be scheduled'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.shifts WHERE id=_shift_id) THEN RAISE EXCEPTION 'Shift not found'; END IF;
 IF EXISTS(SELECT 1 FROM public.leave_requests l WHERE l.profile_id=p.id AND l.status='approved' AND l.start_date<=_end AND l.end_date>=_start) THEN
  RAISE EXCEPTION 'Officer is on approved leave during these dates'; END IF;
 IF EXISTS(SELECT 1 FROM public.shift_assignments a WHERE a.profile_id=p.id AND a.start_date<=_end AND (a.end_date IS NULL OR a.end_date>=_start)) THEN
  RAISE EXCEPTION 'Officer already has a duty assignment during these dates'; END IF;
 INSERT INTO public.shift_assignments(profile_id,shift_id,start_date,end_date) VALUES(p.id,_shift_id,_start,_end) RETURNING id INTO result;
 RETURN result;
END $$;

CREATE OR REPLACE FUNCTION public.command_remove_shift_assignment(_id uuid, _reason text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE uid uuid := auth.uid(); a public.shift_assignments; unit uuid; officer uuid; outcome text;
BEGIN
 IF uid IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE='42501'; END IF;
 IF length(btrim(coalesce(_reason,'')))<3 THEN RAISE EXCEPTION 'Give a reason for removing this duty'; END IF;
 SELECT profile_id INTO officer FROM public.shift_assignments WHERE id=_id;
 SELECT org_unit_id INTO unit FROM public.profiles WHERE id=officer AND deleted_at IS NULL FOR UPDATE;
 SELECT * INTO a FROM public.shift_assignments WHERE id=_id FOR UPDATE;
 IF a.id IS NULL OR a.profile_id IS DISTINCT FROM officer THEN RAISE EXCEPTION 'Duty assignment changed; refresh and try again'; END IF;
 IF NOT (public.has_role(uid,'admin') OR public.is_command_head_for(uid,unit)) THEN
  RAISE EXCEPTION 'Only the command OIC/2IC can change this duty' USING ERRCODE='42501'; END IF;
 IF a.end_date IS NOT NULL AND a.end_date<CURRENT_DATE THEN RAISE EXCEPTION 'Completed duty records cannot be changed'; END IF;
 IF a.start_date>=CURRENT_DATE THEN
  DELETE FROM public.shift_assignments WHERE id=a.id; outcome := 'removed';
 ELSE
  UPDATE public.shift_assignments SET end_date=CURRENT_DATE-1 WHERE id=a.id; outcome := 'ended';
 END IF;
 INSERT INTO public.system_audit_log(action,entity_type,entity_id,performed_by,details)
 VALUES('duty_'||outcome,'shift_assignments',a.id,uid,jsonb_build_object('reason',btrim(_reason),'before',to_jsonb(a)));
 RETURN outcome;
END $$;

REVOKE EXECUTE ON FUNCTION public.command_duty_schedule(date,date) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.command_plan_shift(uuid,uuid,date,date) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.command_remove_shift_assignment(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.command_duty_schedule(date,date) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.command_plan_shift(uuid,uuid,date,date) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.command_remove_shift_assignment(uuid,text) TO authenticated, service_role;
