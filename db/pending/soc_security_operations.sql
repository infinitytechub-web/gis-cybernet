-- Security Operations: SOC monitoring, API security and vulnerability management.
-- Access = Super Admin, or an active Super Admin-issued `soc` grant. All writes go
-- through RPCs; history tables are append-only. AI output is stored separately and
-- can never change an incident.

-- ───────────────────────── 1. Access ─────────────────────────
CREATE OR REPLACE FUNCTION public.soc_is_viewer(_uid uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT _uid IS NOT NULL AND (
    public.has_role(_uid, 'admin')
    OR (public.account_is_active(_uid) AND EXISTS (
      SELECT 1 FROM public.command_tier_grants g
      WHERE g.user_id = _uid AND g.capability = 'soc' AND g.revoked_at IS NULL
        AND (g.expires_at IS NULL OR g.expires_at > now())))
  )
$$;
REVOKE ALL ON FUNCTION public.soc_is_viewer(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.soc_is_viewer(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.can_view_soc() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT public.soc_is_viewer(auth.uid())
$$;
REVOKE ALL ON FUNCTION public.can_view_soc() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_view_soc() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.soc_require_viewer() RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := auth.uid();
BEGIN
  IF uid IS NULL OR NOT public.soc_is_viewer(uid) THEN
    RAISE EXCEPTION 'Security Operations access required' USING ERRCODE = '42501';
  END IF;
  RETURN uid;
END $$;
REVOKE ALL ON FUNCTION public.soc_require_viewer() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.soc_actor_label(_uid uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT coalesce((SELECT nullif(btrim(concat_ws(' ', p.first_name, p.last_name)), '')
                   FROM public.profiles p WHERE p.user_id = _uid LIMIT 1), 'Administrator')
$$;
REVOKE ALL ON FUNCTION public.soc_actor_label(uuid) FROM PUBLIC, anon, authenticated;

-- Only a Super Admin may issue, change or revoke the `soc` grant.
CREATE OR REPLACE FUNCTION public.soc_grant_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF (TG_OP <> 'INSERT' AND OLD.capability = 'soc') OR (TG_OP <> 'DELETE' AND NEW.capability = 'soc') THEN
    IF NOT public.has_role(auth.uid(), 'admin') THEN
      RAISE EXCEPTION 'Only Super Admins can change Security Operations grants' USING ERRCODE = '42501';
    END IF;
    IF TG_OP = 'INSERT' THEN NEW.granted_by = auth.uid(); END IF;
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.soc_grant_guard() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS soc_grants_protected ON public.command_tier_grants;
CREATE TRIGGER soc_grants_protected BEFORE INSERT OR UPDATE OR DELETE ON public.command_tier_grants
  FOR EACH ROW EXECUTE FUNCTION public.soc_grant_guard();

CREATE OR REPLACE FUNCTION public.soc_block_change() RETURNS trigger
LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION 'Security history records cannot be changed or removed' USING ERRCODE = '42501';
END $$;

CREATE OR REPLACE FUNCTION public.soc_notify(_title text, _message text, _ref uuid, _except uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  INSERT INTO public.notifications (user_id, title, message, type, reference_id)
  SELECT v.user_id, left(_title, 160), left(_message, 500), 'security', _ref
  FROM (
    SELECT r.user_id FROM public.user_roles r WHERE r.role = 'admin'
    UNION
    SELECT g.user_id FROM public.command_tier_grants g
    WHERE g.capability = 'soc' AND g.revoked_at IS NULL AND (g.expires_at IS NULL OR g.expires_at > now())
  ) v
  WHERE public.soc_is_viewer(v.user_id) AND (_except IS NULL OR v.user_id <> _except)
$$;
REVOKE ALL ON FUNCTION public.soc_notify(text, text, uuid, uuid) FROM PUBLIC, anon, authenticated;

-- ───────────────────────── 2. Alerts (reuse the existing register) ─────────────────────────
ALTER TABLE public.security_monitor_alerts
  ADD COLUMN IF NOT EXISTS category text,
  ADD COLUMN IF NOT EXISTS incident_id uuid,
  ADD COLUMN IF NOT EXISTS evidence jsonb;
CREATE INDEX IF NOT EXISTS security_monitor_alerts_category_idx ON public.security_monitor_alerts (category, created_at DESC);
CREATE INDEX IF NOT EXISTS security_monitor_alerts_incident_idx ON public.security_monitor_alerts (incident_id);

-- Classified threat alerts are for Security Operations only; the three original
-- rules stay visible to OIC/2IC exactly as before.
DROP POLICY IF EXISTS "Admin tier reads monitor alerts" ON public.security_monitor_alerts;
CREATE POLICY "Admin tier reads monitor alerts"
  ON public.security_monitor_alerts FOR SELECT TO authenticated
  USING (
    public.can_view_soc()
    OR (category IS NULL AND (public.has_role(auth.uid(), 'admin') OR public.has_role(auth.uid(), 'oic') OR public.has_role(auth.uid(), '2ic')))
  );

CREATE OR REPLACE FUNCTION public.security_monitor_acknowledge(_alert_id uuid, _note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE cat text; found boolean;
BEGIN
  SELECT true, a.category INTO found, cat FROM public.security_monitor_alerts a WHERE a.id = _alert_id FOR UPDATE;
  IF NOT coalesce(found, false) THEN RAISE EXCEPTION 'Alert not found'; END IF;
  IF NOT (public.can_view_soc() OR (cat IS NULL AND (
       public.has_role(auth.uid(), 'admin') OR public.has_role(auth.uid(), 'oic') OR public.has_role(auth.uid(), '2ic')))) THEN
    RAISE EXCEPTION 'Not authorized' USING ERRCODE = '42501';
  END IF;
  UPDATE public.security_monitor_alerts
     SET acknowledged_at = now(), acknowledged_by = auth.uid(), acknowledge_note = left(_note, 1000)
   WHERE id = _alert_id;
END $$;
REVOKE ALL ON FUNCTION public.security_monitor_acknowledge(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.security_monitor_acknowledge(uuid, text) TO authenticated, service_role;

-- ───────────────────────── 3. Detection rules ─────────────────────────
CREATE TABLE IF NOT EXISTS public.soc_detection_rules (
  rule_key text PRIMARY KEY,
  category text NOT NULL CHECK (category IN ('brute_force','dos','sqli','xss','csrf','rce','lfi','rfi','suspicious_access')),
  label text NOT NULL,
  description text NOT NULL,
  source text NOT NULL CHECK (source IN ('failed_login_account','failed_login_ip','failed_login_volume','firewall_pattern','firewall_volume','audit_pattern','sensitive_read_volume')),
  pattern text,
  threshold integer NOT NULL DEFAULT 1 CHECK (threshold BETWEEN 1 AND 100000),
  window_minutes integer NOT NULL DEFAULT 15 CHECK (window_minutes BETWEEN 1 AND 1440),
  severity text NOT NULL DEFAULT 'high' CHECK (severity IN ('low','medium','high','critical')),
  enabled boolean NOT NULL DEFAULT true,
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid
);
GRANT SELECT ON public.soc_detection_rules TO authenticated;
GRANT ALL ON public.soc_detection_rules TO service_role;
ALTER TABLE public.soc_detection_rules ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "SOC viewers read detection rules" ON public.soc_detection_rules;
CREATE POLICY "SOC viewers read detection rules" ON public.soc_detection_rules FOR SELECT TO authenticated USING (public.can_view_soc());

INSERT INTO public.soc_detection_rules (rule_key, category, label, description, source, pattern, threshold, window_minutes, severity) VALUES
 ('brute_force_account','brute_force','Repeated failed sign-ins on one account','Many failed sign-in attempts against the same staff ID.','failed_login_account',NULL,5,15,'high'),
 ('credential_attack_address','brute_force','Failed sign-ins from one address','Many failed sign-in attempts from the same network address, across accounts.','failed_login_ip',NULL,10,15,'high'),
 ('signin_flood','dos','Sign-in request flood','Unusually high volume of failed sign-in requests reaching the system (DoS/DDoS pattern).','failed_login_volume',NULL,100,5,'critical'),
 ('request_flood_actor','dos','Blocked-request flood from one source','One account or address triggering a large number of firewall events.','firewall_volume',NULL,40,5,'high'),
 ('sqli_attempt','sqli','SQL injection attempt','Firewall event whose content matches SQL injection patterns.','firewall_pattern','(sql injection|union\s+(all\s+)?select|\m(or|and)\M\s+\d+\s*=\s*\d+|;\s*drop\s+table|information_schema|pg_sleep\s*\(|sleep\s*\(\s*\d+)',1,60,'high'),
 ('xss_attempt','xss','Cross-site scripting attempt','Firewall event whose content matches script injection patterns.','firewall_pattern','(<\s*script|javascript:|js uri scheme|event handler injection|inline <script>|onerror\s*=|onload\s*=)',1,60,'high'),
 ('rce_attempt','rce','Remote code execution attempt','Firewall event containing command-execution patterns or an executable upload.','firewall_pattern','(\$\(|;\s*(cat|wget|curl|bash|sh|nc|powershell)\M|\meval\s*\(|cmd\.exe|/bin/(ba)?sh|\.(php|phtml|jsp|aspx|exe|bat|cmd|ps1|sh)(\s|"|$))',1,60,'critical'),
 ('lfi_attempt','lfi','Local file inclusion attempt','Firewall event containing path-traversal or local file patterns.','firewall_pattern','(path traversal|\.\./|\.\.\\\\|%2e%2e|/etc/passwd|boot\.ini|file://)',1,60,'high'),
 ('rfi_attempt','rfi','Remote file inclusion attempt','Firewall event where a remote address is passed where a file is expected.','firewall_pattern','(=\s*(https?|ftp)://|php://|expect://|data:text/html)',1,60,'high'),
 ('csrf_rejection','csrf','Cross-site request rejected','Recorded request refused because it came from an unknown origin.','audit_pattern','(csrf|cross-site|origin not allowed|origin mismatch)',3,30,'medium'),
 ('sensitive_read_burst','suspicious_access','Unusual volume of sensitive record reads','One account reading sensitive records far more often than normal.','sensitive_read_volume',NULL,40,30,'medium')
ON CONFLICT (rule_key) DO NOTHING;

CREATE OR REPLACE FUNCTION public.soc_save_rule(_rule_key text, _threshold integer, _window_minutes integer, _severity text, _enabled boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := auth.uid();
BEGIN
  IF uid IS NULL OR NOT public.has_role(uid, 'admin') THEN
    RAISE EXCEPTION 'Only Super Admins can change detection rules' USING ERRCODE = '42501';
  END IF;
  UPDATE public.soc_detection_rules
     SET threshold = _threshold, window_minutes = _window_minutes, severity = _severity,
         enabled = _enabled, updated_at = now(), updated_by = uid
   WHERE rule_key = _rule_key;
  IF NOT FOUND THEN RAISE EXCEPTION 'Rule not found'; END IF;
END $$;
REVOKE ALL ON FUNCTION public.soc_save_rule(text, integer, integer, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soc_save_rule(text, integer, integer, text, boolean) TO authenticated;

-- ───────────────────────── 4. Threat scan ─────────────────────────
CREATE OR REPLACE FUNCTION public.soc_scan() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r public.soc_detection_rules;
  now_ts timestamptz := now();
  ws timestamptz; bucket timestamptz;
  found jsonb; created integer := 0; refreshed integer := 0;
  a record;
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.soc_is_viewer(auth.uid()) THEN
    RAISE EXCEPTION 'Security Operations access required' USING ERRCODE = '42501';
  END IF;

  FOR r IN SELECT * FROM public.soc_detection_rules WHERE enabled ORDER BY rule_key LOOP
    ws := now_ts - make_interval(mins => r.window_minutes);
    bucket := to_timestamp(floor(extract(epoch FROM now_ts) / (r.window_minutes * 60)) * (r.window_minutes * 60));
    found := NULL;

    IF r.source = 'failed_login_account' THEN
      SELECT jsonb_agg(x) INTO found FROM (
        SELECT jsonb_build_object('k', f.staff_id, 'l', f.staff_id, 'c', count(*),
          'items', (jsonb_agg(jsonb_build_object('at', f.attempted_at, 'source', 'failed sign-in', 'subject', f.staff_id, 'ip', f.ip_address) ORDER BY f.attempted_at DESC))) AS x
        FROM public.failed_login_attempts f WHERE f.attempted_at >= ws
        GROUP BY f.staff_id HAVING count(*) >= r.threshold) q;
    ELSIF r.source = 'failed_login_ip' THEN
      SELECT jsonb_agg(x) INTO found FROM (
        SELECT jsonb_build_object('k', f.ip_address, 'l', f.ip_address, 'c', count(*),
          'items', (jsonb_agg(jsonb_build_object('at', f.attempted_at, 'source', 'failed sign-in', 'subject', f.staff_id, 'ip', f.ip_address) ORDER BY f.attempted_at DESC))) AS x
        FROM public.failed_login_attempts f WHERE f.attempted_at >= ws AND nullif(f.ip_address, '') IS NOT NULL
        GROUP BY f.ip_address HAVING count(*) >= r.threshold) q;
    ELSIF r.source = 'failed_login_volume' THEN
      SELECT jsonb_agg(x) INTO found FROM (
        SELECT jsonb_build_object('k', 'system', 'l', 'All sign-in requests', 'c', count(*),
          'items', (jsonb_agg(jsonb_build_object('at', f.attempted_at, 'source', 'failed sign-in', 'subject', f.staff_id, 'ip', f.ip_address) ORDER BY f.attempted_at DESC))) AS x
        FROM public.failed_login_attempts f WHERE f.attempted_at >= ws
        HAVING count(*) >= r.threshold) q;
    ELSIF r.source = 'firewall_pattern' THEN
      SELECT jsonb_agg(x) INTO found FROM (
        SELECT jsonb_build_object('k', coalesce(e.user_id::text, nullif(e.ip_address, ''), 'unknown'), 'u', e.user_id,
          'l', coalesce(max(e.user_label), max(nullif(e.ip_address, '')), 'Unknown source'), 'c', count(*),
          'items', (jsonb_agg(jsonb_build_object('at', e.created_at, 'source', 'firewall ' || e.layer::text, 'action', e.action::text,
                     'subject', left(e.subject, 200), 'reason', left(coalesce(e.details->>'reason', e.details->>'rule', ''), 120), 'ip', e.ip_address) ORDER BY e.created_at DESC))) AS x
        FROM public.firewall_events e
        WHERE e.created_at >= ws AND e.action::text <> 'allow'
          AND (e.subject || ' ' || e.details::text) ~* r.pattern
        GROUP BY e.user_id, coalesce(e.user_id::text, nullif(e.ip_address, ''), 'unknown') HAVING count(*) >= r.threshold) q;
    ELSIF r.source = 'firewall_volume' THEN
      SELECT jsonb_agg(x) INTO found FROM (
        SELECT jsonb_build_object('k', coalesce(e.user_id::text, nullif(e.ip_address, ''), 'unknown'), 'u', e.user_id,
          'l', coalesce(max(e.user_label), max(nullif(e.ip_address, '')), 'Unknown source'), 'c', count(*),
          'items', (jsonb_agg(jsonb_build_object('at', e.created_at, 'source', 'firewall ' || e.layer::text, 'action', e.action::text,
                     'subject', left(e.subject, 200), 'ip', e.ip_address) ORDER BY e.created_at DESC))) AS x
        FROM public.firewall_events e
        WHERE e.created_at >= ws AND e.action::text <> 'allow'
        GROUP BY e.user_id, coalesce(e.user_id::text, nullif(e.ip_address, ''), 'unknown') HAVING count(*) >= r.threshold) q;
    ELSIF r.source = 'audit_pattern' THEN
      SELECT jsonb_agg(x) INTO found FROM (
        SELECT jsonb_build_object('k', coalesce(l.actor_id::text, nullif(l.ip_address, ''), 'unknown'), 'u', l.actor_id,
          'l', coalesce(max(l.actor_label), max(nullif(l.ip_address, '')), 'Unknown source'), 'c', count(*),
          'items', (jsonb_agg(jsonb_build_object('at', l.created_at, 'source', 'security audit', 'action', l.action,
                     'subject', left(coalesce(l.subject, ''), 200), 'ip', l.ip_address) ORDER BY l.created_at DESC))) AS x
        FROM public.security_audit_log l
        WHERE l.created_at >= ws AND (l.action || ' ' || coalesce(l.subject, '') || ' ' || l.details::text) ~* r.pattern
        GROUP BY l.actor_id, coalesce(l.actor_id::text, nullif(l.ip_address, ''), 'unknown') HAVING count(*) >= r.threshold) q;
    ELSIF r.source = 'sensitive_read_volume' THEN
      SELECT jsonb_agg(x) INTO found FROM (
        SELECT jsonb_build_object('k', coalesce(s.accessed_by::text, 'unknown'), 'u', s.accessed_by,
          'l', coalesce(max(s.accessed_by_name), 'Unknown account'), 'c', count(*),
          'items', (jsonb_agg(jsonb_build_object('at', s.created_at, 'source', 'sensitive read', 'action', s.action,
                     'subject', s.table_name, 'ip', s.ip_address) ORDER BY s.created_at DESC))) AS x
        FROM public.sensitive_table_access_log s WHERE s.created_at >= ws
        GROUP BY s.accessed_by HAVING count(*) >= r.threshold) q;
    END IF;

    CONTINUE WHEN found IS NULL;

    FOR a IN
      INSERT INTO public.security_monitor_alerts
        (rule_key, category, severity, subject_key, subject_user_id, subject_label, event_count, threshold, window_start, window_end, details, evidence)
      SELECT r.rule_key, r.category,
             CASE WHEN (x->>'c')::int >= r.threshold * 3 AND r.severity = 'high' THEN 'critical'
                  WHEN (x->>'c')::int >= r.threshold * 3 AND r.severity = 'medium' THEN 'high'
                  ELSE r.severity END,
             coalesce(x->>'k', 'unknown'), nullif(x->>'u', '')::uuid, x->>'l', (x->>'c')::int, r.threshold, bucket, now_ts,
             jsonb_build_object('rule_label', r.label, 'window_minutes', r.window_minutes),
             (SELECT coalesce(jsonb_agg(i), '[]'::jsonb) FROM (SELECT i FROM jsonb_array_elements(x->'items') WITH ORDINALITY t(i, n) WHERE n <= 20) s)
      FROM jsonb_array_elements(found) x
      ON CONFLICT (rule_key, subject_key, window_start) DO UPDATE
        SET event_count = GREATEST(public.security_monitor_alerts.event_count, EXCLUDED.event_count),
            evidence = EXCLUDED.evidence, window_end = EXCLUDED.window_end
      RETURNING id, severity, subject_label, event_count, (xmax = 0) AS is_new
    LOOP
      IF a.is_new THEN
        created := created + 1;
        IF a.severity IN ('high', 'critical') THEN
          PERFORM public.soc_notify('Security alert: ' || r.label,
            a.event_count || ' event(s) in ' || r.window_minutes || ' min — ' || coalesce(a.subject_label, 'unknown source') || '. Review in Security Operations.',
            a.id, NULL);
        END IF;
      ELSE
        refreshed := refreshed + 1;
      END IF;
    END LOOP;
  END LOOP;

  RETURN jsonb_build_object('ran_at', now_ts, 'alerts_created', created, 'alerts_refreshed', refreshed);
END $$;
REVOKE ALL ON FUNCTION public.soc_scan() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soc_scan() TO authenticated, service_role;

-- ───────────────────────── 5. Incidents ─────────────────────────
CREATE SEQUENCE IF NOT EXISTS public.soc_incident_seq;
CREATE TABLE IF NOT EXISTS public.soc_incidents (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reference text NOT NULL UNIQUE,
  title text NOT NULL CHECK (char_length(btrim(title)) BETWEEN 3 AND 200),
  category text NOT NULL,
  severity text NOT NULL CHECK (severity IN ('low','medium','high','critical')),
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','investigating','contained','resolved','false_positive')),
  verification text NOT NULL DEFAULT 'suspected' CHECK (verification IN ('suspected','confirmed','not_confirmed')),
  summary text,
  assigned_to uuid,
  assigned_to_label text,
  opened_by uuid NOT NULL,
  opened_by_label text,
  verified_by uuid,
  verified_at timestamptz,
  resolved_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS soc_incidents_status_idx ON public.soc_incidents (status, created_at DESC);
CREATE INDEX IF NOT EXISTS soc_incidents_assigned_idx ON public.soc_incidents (assigned_to);
GRANT SELECT ON public.soc_incidents TO authenticated;
GRANT ALL ON public.soc_incidents TO service_role;
ALTER TABLE public.soc_incidents ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "SOC viewers read incidents" ON public.soc_incidents;
CREATE POLICY "SOC viewers read incidents" ON public.soc_incidents FOR SELECT TO authenticated USING (public.can_view_soc());

CREATE TABLE IF NOT EXISTS public.soc_incident_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  incident_id uuid NOT NULL REFERENCES public.soc_incidents(id) ON DELETE RESTRICT,
  kind text NOT NULL CHECK (kind IN ('opened','status','verification','assigned','note','alert_linked')),
  from_value text,
  to_value text,
  note text,
  actor_id uuid NOT NULL,
  actor_label text,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS soc_incident_events_incident_idx ON public.soc_incident_events (incident_id, created_at);
GRANT SELECT ON public.soc_incident_events TO authenticated;
GRANT ALL ON public.soc_incident_events TO service_role;
ALTER TABLE public.soc_incident_events ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "SOC viewers read incident history" ON public.soc_incident_events;
CREATE POLICY "SOC viewers read incident history" ON public.soc_incident_events FOR SELECT TO authenticated USING (public.can_view_soc());
DROP TRIGGER IF EXISTS soc_incident_events_immutable ON public.soc_incident_events;
CREATE TRIGGER soc_incident_events_immutable BEFORE UPDATE OR DELETE ON public.soc_incident_events
  FOR EACH ROW EXECUTE FUNCTION public.soc_block_change();

CREATE OR REPLACE FUNCTION public.soc_open_incident(_title text, _category text, _severity text, _summary text DEFAULT NULL, _alert_ids uuid[] DEFAULT '{}')
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := public.soc_require_viewer(); new_id uuid; ref text; label text := public.soc_actor_label(uid); n integer;
BEGIN
  IF char_length(btrim(coalesce(_title, ''))) < 3 THEN RAISE EXCEPTION 'Enter a title for the incident'; END IF;
  IF _severity NOT IN ('low','medium','high','critical') THEN RAISE EXCEPTION 'Choose a severity'; END IF;
  ref := 'INC-' || to_char(now(), 'YYYY') || '-' || lpad(nextval('public.soc_incident_seq')::text, 5, '0');
  INSERT INTO public.soc_incidents (reference, title, category, severity, summary, opened_by, opened_by_label)
  VALUES (ref, btrim(_title), coalesce(nullif(btrim(_category), ''), 'other'), _severity, nullif(btrim(left(_summary, 4000)), ''), uid, label)
  RETURNING id INTO new_id;
  INSERT INTO public.soc_incident_events (incident_id, kind, to_value, note, actor_id, actor_label)
  VALUES (new_id, 'opened', 'open', nullif(btrim(left(_summary, 4000)), ''), uid, label);
  IF coalesce(array_length(_alert_ids, 1), 0) > 0 THEN
    UPDATE public.security_monitor_alerts SET incident_id = new_id WHERE id = ANY(_alert_ids) AND incident_id IS NULL;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n > 0 THEN
      INSERT INTO public.soc_incident_events (incident_id, kind, to_value, actor_id, actor_label)
      VALUES (new_id, 'alert_linked', n || ' alert(s)', uid, label);
    END IF;
  END IF;
  PERFORM public.soc_notify('Security incident opened: ' || ref, btrim(_title) || ' (' || _severity || '), opened by ' || label || '.', new_id, uid);
  RETURN new_id;
END $$;
REVOKE ALL ON FUNCTION public.soc_open_incident(text, text, text, text, uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soc_open_incident(text, text, text, text, uuid[]) TO authenticated;

-- _assigned_to: NULL leaves the assignee unchanged; the all-zero UUID clears it.
CREATE OR REPLACE FUNCTION public.soc_update_incident(_id uuid, _status text DEFAULT NULL, _verification text DEFAULT NULL, _assigned_to uuid DEFAULT NULL, _note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := public.soc_require_viewer(); cur public.soc_incidents; label text := public.soc_actor_label(uid);
  note text := nullif(btrim(left(coalesce(_note, ''), 4000)), ''); changed boolean := false; who text;
BEGIN
  SELECT * INTO cur FROM public.soc_incidents WHERE id = _id FOR UPDATE;
  IF cur.id IS NULL THEN RAISE EXCEPTION 'Incident not found'; END IF;

  IF _status IS NOT NULL AND _status <> cur.status THEN
    IF _status NOT IN ('open','investigating','contained','resolved','false_positive') THEN RAISE EXCEPTION 'Unknown status'; END IF;
    IF _status IN ('resolved','false_positive') AND note IS NULL THEN RAISE EXCEPTION 'Add a note explaining how this was closed'; END IF;
    UPDATE public.soc_incidents SET status = _status,
      resolved_at = CASE WHEN _status IN ('resolved','false_positive') THEN now() ELSE NULL END, updated_at = now() WHERE id = _id;
    INSERT INTO public.soc_incident_events (incident_id, kind, from_value, to_value, note, actor_id, actor_label)
    VALUES (_id, 'status', cur.status, _status, note, uid, label);
    PERFORM public.soc_notify('Incident ' || cur.reference || ' is now ' || replace(_status, '_', ' '), cur.title || ' — updated by ' || label || '.', _id, uid);
    changed := true;
  END IF;

  IF _verification IS NOT NULL AND _verification <> cur.verification THEN
    IF _verification NOT IN ('suspected','confirmed','not_confirmed') THEN RAISE EXCEPTION 'Unknown verification state'; END IF;
    IF _verification <> 'suspected' AND note IS NULL THEN RAISE EXCEPTION 'Describe the evidence that supports this decision'; END IF;
    UPDATE public.soc_incidents SET verification = _verification,
      verified_by = CASE WHEN _verification = 'suspected' THEN NULL ELSE uid END,
      verified_at = CASE WHEN _verification = 'suspected' THEN NULL ELSE now() END, updated_at = now() WHERE id = _id;
    INSERT INTO public.soc_incident_events (incident_id, kind, from_value, to_value, note, actor_id, actor_label)
    VALUES (_id, 'verification', cur.verification, _verification, note, uid, label);
    changed := true;
  END IF;

  IF _assigned_to IS NOT NULL THEN
    IF _assigned_to = '00000000-0000-0000-0000-000000000000'::uuid THEN
      IF cur.assigned_to IS NOT NULL THEN
        UPDATE public.soc_incidents SET assigned_to = NULL, assigned_to_label = NULL, updated_at = now() WHERE id = _id;
        INSERT INTO public.soc_incident_events (incident_id, kind, from_value, to_value, actor_id, actor_label)
        VALUES (_id, 'assigned', cur.assigned_to_label, 'Unassigned', uid, label);
        changed := true;
      END IF;
    ELSIF _assigned_to IS DISTINCT FROM cur.assigned_to THEN
      IF NOT public.soc_is_viewer(_assigned_to) THEN RAISE EXCEPTION 'Incidents can only be assigned to Security Operations administrators'; END IF;
      who := public.soc_actor_label(_assigned_to);
      UPDATE public.soc_incidents SET assigned_to = _assigned_to, assigned_to_label = who, updated_at = now() WHERE id = _id;
      INSERT INTO public.soc_incident_events (incident_id, kind, from_value, to_value, actor_id, actor_label)
      VALUES (_id, 'assigned', coalesce(cur.assigned_to_label, 'Unassigned'), who, uid, label);
      IF _assigned_to <> uid THEN
        INSERT INTO public.notifications (user_id, title, message, type, reference_id)
        VALUES (_assigned_to, 'Incident assigned to you: ' || cur.reference, left(cur.title, 400), 'security', _id);
      END IF;
      changed := true;
    END IF;
  END IF;

  IF NOT changed THEN
    IF note IS NULL THEN RAISE EXCEPTION 'Nothing to update'; END IF;
    INSERT INTO public.soc_incident_events (incident_id, kind, note, actor_id, actor_label) VALUES (_id, 'note', note, uid, label);
    UPDATE public.soc_incidents SET updated_at = now() WHERE id = _id;
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.soc_update_incident(uuid, text, text, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soc_update_incident(uuid, text, text, uuid, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.soc_link_alert(_incident_id uuid, _alert_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := public.soc_require_viewer(); a public.security_monitor_alerts;
BEGIN
  PERFORM 1 FROM public.soc_incidents WHERE id = _incident_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Incident not found'; END IF;
  SELECT * INTO a FROM public.security_monitor_alerts WHERE id = _alert_id FOR UPDATE;
  IF a.id IS NULL THEN RAISE EXCEPTION 'Alert not found'; END IF;
  IF a.incident_id IS NOT NULL THEN RAISE EXCEPTION 'This alert is already linked to an incident'; END IF;
  UPDATE public.security_monitor_alerts SET incident_id = _incident_id WHERE id = _alert_id;
  INSERT INTO public.soc_incident_events (incident_id, kind, to_value, actor_id, actor_label)
  VALUES (_incident_id, 'alert_linked', a.rule_key || ' — ' || coalesce(a.subject_label, 'unknown'), uid, public.soc_actor_label(uid));
END $$;
REVOKE ALL ON FUNCTION public.soc_link_alert(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soc_link_alert(uuid, uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.soc_assignable_admins() RETURNS TABLE (user_id uuid, label text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM public.soc_require_viewer();
  RETURN QUERY
    SELECT v.user_id, public.soc_actor_label(v.user_id) FROM (
      SELECT r.user_id FROM public.user_roles r WHERE r.role = 'admin'
      UNION SELECT g.user_id FROM public.command_tier_grants g WHERE g.capability = 'soc' AND g.revoked_at IS NULL
    ) v WHERE public.soc_is_viewer(v.user_id) ORDER BY 2;
END $$;
REVOKE ALL ON FUNCTION public.soc_assignable_admins() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soc_assignable_admins() TO authenticated;

-- ───────────────────────── 6. AI-assisted insights (advisory only) ─────────────────────────
CREATE TABLE IF NOT EXISTS public.soc_ai_insights (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  target_kind text NOT NULL CHECK (target_kind IN ('alert','incident','window')),
  target_id uuid,
  window_hours integer,
  model text NOT NULL,
  summary text NOT NULL,
  suggested_priority text CHECK (suggested_priority IN ('low','medium','high','critical')),
  likely_benign boolean,
  recommendations jsonb NOT NULL DEFAULT '[]'::jsonb,
  indicators jsonb NOT NULL DEFAULT '[]'::jsonb,
  related_alert_ids uuid[] NOT NULL DEFAULT '{}',
  event_count integer NOT NULL DEFAULT 0,
  requested_by uuid NOT NULL,
  requested_by_label text,
  review_outcome text CHECK (review_outcome IN ('useful','not_useful','misleading')),
  review_note text,
  reviewed_by uuid,
  reviewed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS soc_ai_insights_target_idx ON public.soc_ai_insights (target_kind, target_id, created_at DESC);
GRANT SELECT ON public.soc_ai_insights TO authenticated;
GRANT ALL ON public.soc_ai_insights TO service_role;
ALTER TABLE public.soc_ai_insights ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "SOC viewers read AI insights" ON public.soc_ai_insights;
CREATE POLICY "SOC viewers read AI insights" ON public.soc_ai_insights FOR SELECT TO authenticated USING (public.can_view_soc());

CREATE OR REPLACE FUNCTION public.soc_record_ai_insight(_target_kind text, _target_id uuid, _window_hours integer, _model text, _summary text,
  _suggested_priority text, _likely_benign boolean, _recommendations jsonb, _indicators jsonb, _related_alert_ids uuid[], _event_count integer)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := public.soc_require_viewer(); new_id uuid; related uuid[];
BEGIN
  IF char_length(btrim(coalesce(_summary, ''))) = 0 THEN RAISE EXCEPTION 'Empty analysis'; END IF;
  -- Keep only references to alerts that really exist.
  SELECT coalesce(array_agg(a.id), '{}') INTO related FROM public.security_monitor_alerts a WHERE a.id = ANY(coalesce(_related_alert_ids, '{}'));
  INSERT INTO public.soc_ai_insights (target_kind, target_id, window_hours, model, summary, suggested_priority, likely_benign,
    recommendations, indicators, related_alert_ids, event_count, requested_by, requested_by_label)
  VALUES (_target_kind, _target_id, _window_hours, left(_model, 120), left(_summary, 6000),
    CASE WHEN _suggested_priority IN ('low','medium','high','critical') THEN _suggested_priority END, _likely_benign,
    CASE WHEN jsonb_typeof(_recommendations) = 'array' THEN _recommendations ELSE '[]'::jsonb END,
    CASE WHEN jsonb_typeof(_indicators) = 'array' THEN _indicators ELSE '[]'::jsonb END,
    related, greatest(coalesce(_event_count, 0), 0), uid, public.soc_actor_label(uid))
  RETURNING id INTO new_id;
  RETURN new_id;
END $$;
REVOKE ALL ON FUNCTION public.soc_record_ai_insight(text, uuid, integer, text, text, text, boolean, jsonb, jsonb, uuid[], integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soc_record_ai_insight(text, uuid, integer, text, text, text, boolean, jsonb, jsonb, uuid[], integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.soc_review_ai_insight(_id uuid, _outcome text, _note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := public.soc_require_viewer();
BEGIN
  IF _outcome NOT IN ('useful','not_useful','misleading') THEN RAISE EXCEPTION 'Unknown review outcome'; END IF;
  UPDATE public.soc_ai_insights SET review_outcome = _outcome, review_note = nullif(btrim(left(_note, 1000)), ''), reviewed_by = uid, reviewed_at = now() WHERE id = _id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Analysis not found'; END IF;
END $$;
REVOKE ALL ON FUNCTION public.soc_review_ai_insight(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soc_review_ai_insight(uuid, text, text) TO authenticated;

-- ───────────────────────── 7. SOC overview ─────────────────────────
CREATE OR REPLACE FUNCTION public.soc_overview() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE t timestamptz := now();
BEGIN
  PERFORM public.soc_require_viewer();
  RETURN jsonb_build_object(
    'as_of', t,
    'last_scan_at', (SELECT max(last_run_at) FROM public.security_monitor_settings),
    'alerts', jsonb_build_object(
      'open', (SELECT count(*) FROM public.security_monitor_alerts WHERE acknowledged_at IS NULL),
      'open_by_severity', coalesce((SELECT jsonb_object_agg(severity, c) FROM (SELECT severity, count(*) c FROM public.security_monitor_alerts WHERE acknowledged_at IS NULL GROUP BY severity) s), '{}'::jsonb),
      'last_24h', (SELECT count(*) FROM public.security_monitor_alerts WHERE created_at >= t - interval '24 hours'),
      'last_7d', (SELECT count(*) FROM public.security_monitor_alerts WHERE created_at >= t - interval '7 days'),
      'by_category_7d', coalesce((SELECT jsonb_object_agg(k, c) FROM (SELECT coalesce(category, rule_key) k, count(*) c FROM public.security_monitor_alerts WHERE created_at >= t - interval '7 days' GROUP BY 1) s), '{}'::jsonb),
      'by_day_7d', coalesce((SELECT jsonb_agg(jsonb_build_object('day', d::date, 'count', (SELECT count(*) FROM public.security_monitor_alerts a WHERE a.created_at >= d AND a.created_at < d + interval '1 day')) ORDER BY d)
                    FROM generate_series(date_trunc('day', t) - interval '6 days', date_trunc('day', t), interval '1 day') d), '[]'::jsonb)),
    'incidents', jsonb_build_object(
      'by_status', coalesce((SELECT jsonb_object_agg(status, c) FROM (SELECT status, count(*) c FROM public.soc_incidents GROUP BY status) s), '{}'::jsonb),
      'active', (SELECT count(*) FROM public.soc_incidents WHERE status IN ('open','investigating','contained')),
      'confirmed', (SELECT count(*) FROM public.soc_incidents WHERE verification = 'confirmed'),
      'unassigned', (SELECT count(*) FROM public.soc_incidents WHERE status IN ('open','investigating','contained') AND assigned_to IS NULL)),
    'events', jsonb_build_object(
      'failed_signins', jsonb_build_object(
        'h1', (SELECT count(*) FROM public.failed_login_attempts WHERE attempted_at >= t - interval '1 hour'),
        'h24', (SELECT count(*) FROM public.failed_login_attempts WHERE attempted_at >= t - interval '24 hours'),
        'd7', (SELECT count(*) FROM public.failed_login_attempts WHERE attempted_at >= t - interval '7 days')),
      'firewall', jsonb_build_object(
        'h1', (SELECT count(*) FROM public.firewall_events WHERE action::text <> 'allow' AND created_at >= t - interval '1 hour'),
        'h24', (SELECT count(*) FROM public.firewall_events WHERE action::text <> 'allow' AND created_at >= t - interval '24 hours'),
        'd7', (SELECT count(*) FROM public.firewall_events WHERE action::text <> 'allow' AND created_at >= t - interval '7 days')),
      'security_audit', jsonb_build_object(
        'h1', (SELECT count(*) FROM public.security_audit_log WHERE severity IN ('high','critical') AND created_at >= t - interval '1 hour'),
        'h24', (SELECT count(*) FROM public.security_audit_log WHERE severity IN ('high','critical') AND created_at >= t - interval '24 hours'),
        'd7', (SELECT count(*) FROM public.security_audit_log WHERE severity IN ('high','critical') AND created_at >= t - interval '7 days'))));
END $$;
REVOKE ALL ON FUNCTION public.soc_overview() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soc_overview() TO authenticated;

-- ───────────────────────── 8. API security ─────────────────────────
CREATE TABLE IF NOT EXISTS public.api_inventory (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind text NOT NULL CHECK (kind IN ('server_function','database_function','third_party')),
  name text NOT NULL,
  description text,
  auth_mode text NOT NULL DEFAULT 'unclassified' CHECK (auth_mode IN ('signed_in','admin','scheduled','signed_request','before_sign_in','public','outbound','unclassified')),
  data_sensitivity text NOT NULL DEFAULT 'unclassified' CHECK (data_sensitivity IN ('unclassified','low','personal','restricted')),
  risk_level text NOT NULL DEFAULT 'unassessed' CHECK (risk_level IN ('unassessed','low','medium','high','critical')),
  active boolean NOT NULL DEFAULT true,
  last_reviewed_at timestamptz,
  last_reviewed_by uuid,
  last_reviewed_by_label text,
  review_note text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (kind, name)
);
GRANT SELECT ON public.api_inventory TO authenticated;
GRANT ALL ON public.api_inventory TO service_role;
ALTER TABLE public.api_inventory ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "SOC viewers read API inventory" ON public.api_inventory;
CREATE POLICY "SOC viewers read API inventory" ON public.api_inventory FOR SELECT TO authenticated USING (public.can_view_soc());

CREATE TABLE IF NOT EXISTS public.api_risk_assessments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owasp_id text CHECK (owasp_id ~ '^API(10|[1-9])$'),
  inventory_id uuid REFERENCES public.api_inventory(id) ON DELETE RESTRICT,
  status text NOT NULL CHECK (status IN ('pass','attention','fail','not_applicable','reviewed')),
  risk_level text CHECK (risk_level IN ('unassessed','low','medium','high','critical')),
  evidence text NOT NULL CHECK (char_length(btrim(evidence)) >= 3),
  recommendation text,
  assessed_by uuid NOT NULL,
  assessed_by_label text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (owasp_id IS NOT NULL OR inventory_id IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS api_risk_assessments_owasp_idx ON public.api_risk_assessments (owasp_id, created_at DESC);
CREATE INDEX IF NOT EXISTS api_risk_assessments_inventory_idx ON public.api_risk_assessments (inventory_id, created_at DESC);
GRANT SELECT ON public.api_risk_assessments TO authenticated;
GRANT ALL ON public.api_risk_assessments TO service_role;
ALTER TABLE public.api_risk_assessments ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "SOC viewers read API assessments" ON public.api_risk_assessments;
CREATE POLICY "SOC viewers read API assessments" ON public.api_risk_assessments FOR SELECT TO authenticated USING (public.can_view_soc());
DROP TRIGGER IF EXISTS api_risk_assessments_immutable ON public.api_risk_assessments;
CREATE TRIGGER api_risk_assessments_immutable BEFORE UPDATE OR DELETE ON public.api_risk_assessments
  FOR EACH ROW EXECUTE FUNCTION public.soc_block_change();

CREATE OR REPLACE FUNCTION public.api_record_review(_inventory_id uuid, _risk_level text, _data_sensitivity text, _note text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := public.soc_require_viewer(); label text := public.soc_actor_label(uid); note text := nullif(btrim(left(coalesce(_note, ''), 2000)), '');
BEGIN
  IF _risk_level NOT IN ('low','medium','high','critical') THEN RAISE EXCEPTION 'Choose a risk level'; END IF;
  IF _data_sensitivity NOT IN ('low','personal','restricted') THEN RAISE EXCEPTION 'Choose the kind of data this handles'; END IF;
  IF note IS NULL OR char_length(note) < 3 THEN RAISE EXCEPTION 'Describe what was checked'; END IF;
  UPDATE public.api_inventory SET risk_level = _risk_level, data_sensitivity = _data_sensitivity, review_note = note,
    last_reviewed_at = now(), last_reviewed_by = uid, last_reviewed_by_label = label, updated_at = now() WHERE id = _inventory_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Entry not found'; END IF;
  INSERT INTO public.api_risk_assessments (inventory_id, status, risk_level, evidence, assessed_by, assessed_by_label)
  VALUES (_inventory_id, 'reviewed', _risk_level, note, uid, label);
END $$;
REVOKE ALL ON FUNCTION public.api_record_review(uuid, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.api_record_review(uuid, text, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.api_record_assessment(_owasp_id text, _status text, _evidence text, _recommendation text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := public.soc_require_viewer(); new_id uuid;
BEGIN
  IF _owasp_id !~ '^API(10|[1-9])$' THEN RAISE EXCEPTION 'Unknown OWASP item'; END IF;
  IF _status NOT IN ('pass','attention','fail','not_applicable') THEN RAISE EXCEPTION 'Choose a result'; END IF;
  IF char_length(btrim(coalesce(_evidence, ''))) < 3 THEN RAISE EXCEPTION 'Describe the evidence for this result'; END IF;
  INSERT INTO public.api_risk_assessments (owasp_id, status, evidence, recommendation, assessed_by, assessed_by_label)
  VALUES (_owasp_id, _status, btrim(left(_evidence, 4000)), nullif(btrim(left(_recommendation, 4000)), ''), uid, public.soc_actor_label(uid))
  RETURNING id INTO new_id;
  RETURN new_id;
END $$;
REVOKE ALL ON FUNCTION public.api_record_assessment(text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.api_record_assessment(text, text, text, text) TO authenticated;

-- Lists the database procedures the app's users can actually call, from the live catalogue.
CREATE OR REPLACE FUNCTION public.api_sync_database_functions() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE n integer;
BEGIN
  IF auth.uid() IS NOT NULL THEN PERFORM public.soc_require_viewer(); END IF;
  WITH live AS (
    SELECT p.proname AS name, bool_or(has_function_privilege('anon', p.oid, 'EXECUTE')) AS anon_ok,
           bool_or(p.prosecdef) AS definer
    FROM pg_proc p JOIN pg_namespace ns ON ns.oid = p.pronamespace
    WHERE ns.nspname = 'public' AND p.prokind = 'f'
      AND p.prorettype <> 'pg_catalog.trigger'::regtype
      AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE'))
    GROUP BY p.proname
  ), up AS (
    INSERT INTO public.api_inventory (kind, name, description, auth_mode)
    SELECT 'database_function', l.name,
           CASE WHEN l.definer THEN 'Database procedure that runs with elevated rights and checks the caller itself.' ELSE 'Database procedure that runs with the caller''s own rights.' END,
           CASE WHEN l.anon_ok THEN 'public' ELSE 'signed_in' END
    FROM live l
    ON CONFLICT (kind, name) DO UPDATE SET auth_mode = EXCLUDED.auth_mode, active = true, updated_at = now()
      WHERE public.api_inventory.auth_mode IS DISTINCT FROM EXCLUDED.auth_mode OR NOT public.api_inventory.active
    RETURNING 1
  )
  SELECT count(*) INTO n FROM up;
  UPDATE public.api_inventory i SET active = false, updated_at = now()
   WHERE i.kind = 'database_function' AND i.active
     AND NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace ns ON ns.oid = p.pronamespace WHERE ns.nspname = 'public' AND p.proname = i.name
                     AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE')));
  RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.api_sync_database_functions() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.api_sync_database_functions() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.api_security_overview() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE t timestamptz := now();
BEGIN
  PERFORM public.soc_require_viewer();
  RETURN jsonb_build_object(
    'as_of', t,
    'inventory', jsonb_build_object(
      'total', (SELECT count(*) FROM public.api_inventory WHERE active),
      'by_kind', coalesce((SELECT jsonb_object_agg(kind, c) FROM (SELECT kind, count(*) c FROM public.api_inventory WHERE active GROUP BY kind) s), '{}'::jsonb),
      'by_risk', coalesce((SELECT jsonb_object_agg(risk_level, c) FROM (SELECT risk_level, count(*) c FROM public.api_inventory WHERE active GROUP BY risk_level) s), '{}'::jsonb),
      'by_auth', coalesce((SELECT jsonb_object_agg(auth_mode, c) FROM (SELECT auth_mode, count(*) c FROM public.api_inventory WHERE active GROUP BY auth_mode) s), '{}'::jsonb),
      'never_reviewed', (SELECT count(*) FROM public.api_inventory WHERE active AND last_reviewed_at IS NULL),
      'review_overdue', (SELECT count(*) FROM public.api_inventory WHERE active AND last_reviewed_at < t - interval '90 days'),
      'open_without_sign_in', (SELECT count(*) FROM public.api_inventory WHERE active AND auth_mode IN ('public','before_sign_in'))),
    'signals', jsonb_build_object(
      'failed_signins_24h', (SELECT count(*) FROM public.failed_login_attempts WHERE attempted_at >= t - interval '24 hours'),
      'failed_signins_7d', (SELECT count(*) FROM public.failed_login_attempts WHERE attempted_at >= t - interval '7 days'),
      'authorization_failures_7d', (SELECT count(*) FROM public.security_audit_log l WHERE l.created_at >= t - interval '7 days'
          AND l.action ~* '(denied|unauthorized|forbidden|not[_ ]?authorized|permission)'),
      'authorization_alerts_7d', (SELECT count(*) FROM public.security_monitor_alerts WHERE rule_key = 'authorization_failure_burst' AND created_at >= t - interval '7 days'),
      'flood_alerts_7d', (SELECT count(*) FROM public.security_monitor_alerts WHERE category = 'dos' AND created_at >= t - interval '7 days'),
      'injection_alerts_7d', (SELECT count(*) FROM public.security_monitor_alerts WHERE category IN ('sqli','xss','rce','lfi','rfi') AND created_at >= t - interval '7 days'),
      'refused_requests_7d', (SELECT count(*) FROM public.firewall_events WHERE action::text IN ('block','quarantine') AND created_at >= t - interval '7 days'),
      'refused_by_layer_7d', coalesce((SELECT jsonb_object_agg(layer, c) FROM (SELECT layer::text layer, count(*) c FROM public.firewall_events WHERE action::text IN ('block','quarantine') AND created_at >= t - interval '7 days' GROUP BY 1) s), '{}'::jsonb),
      'sensitive_exports_7d', (SELECT count(*) FROM public.sensitive_table_access_log WHERE action = 'export' AND created_at >= t - interval '7 days'),
      'open_vulnerabilities', (SELECT count(*) FROM public.vulnerabilities WHERE status IN ('open','in_progress')),
      'open_dependency_vulnerabilities', (SELECT count(*) FROM public.vulnerabilities WHERE status IN ('open','in_progress') AND source = 'dependency_scan'),
      'last_system_check', (SELECT jsonb_build_object('at', started_at, 'warnings', warn_count, 'errors', error_count, 'status', status) FROM public.security_scan_runs ORDER BY started_at DESC LIMIT 1)),
    'owasp', coalesce((SELECT jsonb_object_agg(owasp_id, jsonb_build_object('status', status, 'evidence', evidence, 'recommendation', recommendation, 'by', assessed_by_label, 'at', created_at))
              FROM (SELECT DISTINCT ON (owasp_id) * FROM public.api_risk_assessments WHERE owasp_id IS NOT NULL ORDER BY owasp_id, created_at DESC) s), '{}'::jsonb));
END $$;
REVOKE ALL ON FUNCTION public.api_security_overview() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.api_security_overview() TO authenticated;

-- ───────────────────────── 9. Vulnerability register ─────────────────────────
CREATE SEQUENCE IF NOT EXISTS public.soc_vulnerability_seq;
CREATE TABLE IF NOT EXISTS public.vulnerabilities (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reference text NOT NULL UNIQUE,
  title text NOT NULL CHECK (char_length(btrim(title)) BETWEEN 3 AND 300),
  severity text NOT NULL CHECK (severity IN ('info','low','medium','high','critical')),
  source text NOT NULL CHECK (source IN ('manual','assessment','config_check','dependency_scan','code_scan','secret_scan')),
  scanner text NOT NULL DEFAULT 'manual',
  external_id text,
  component text NOT NULL,
  description text,
  impact text,
  remediation text,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','in_progress','fixed','accepted_risk','false_positive')),
  owner_id uuid,
  owner_label text,
  due_date date,
  detected_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  fixed_at timestamptz,
  created_by uuid,
  created_by_label text,
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS vulnerabilities_scanner_external_idx ON public.vulnerabilities (scanner, external_id) WHERE external_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS vulnerabilities_status_idx ON public.vulnerabilities (status, severity);
CREATE INDEX IF NOT EXISTS vulnerabilities_owner_idx ON public.vulnerabilities (owner_id);
GRANT SELECT ON public.vulnerabilities TO authenticated;
GRANT ALL ON public.vulnerabilities TO service_role;
ALTER TABLE public.vulnerabilities ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "SOC viewers read vulnerabilities" ON public.vulnerabilities;
CREATE POLICY "SOC viewers read vulnerabilities" ON public.vulnerabilities FOR SELECT TO authenticated USING (public.can_view_soc());

CREATE TABLE IF NOT EXISTS public.vulnerability_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  vulnerability_id uuid NOT NULL REFERENCES public.vulnerabilities(id) ON DELETE RESTRICT,
  kind text NOT NULL CHECK (kind IN ('detected','edited','status','reopened','no_longer_detected')),
  from_value text,
  to_value text,
  note text,
  actor_id uuid,
  actor_label text NOT NULL DEFAULT 'Automated check',
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS vulnerability_events_vuln_idx ON public.vulnerability_events (vulnerability_id, created_at);
GRANT SELECT ON public.vulnerability_events TO authenticated;
GRANT ALL ON public.vulnerability_events TO service_role;
ALTER TABLE public.vulnerability_events ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "SOC viewers read vulnerability history" ON public.vulnerability_events;
CREATE POLICY "SOC viewers read vulnerability history" ON public.vulnerability_events FOR SELECT TO authenticated USING (public.can_view_soc());
DROP TRIGGER IF EXISTS vulnerability_events_immutable ON public.vulnerability_events;
CREATE TRIGGER vulnerability_events_immutable BEFORE UPDATE OR DELETE ON public.vulnerability_events
  FOR EACH ROW EXECUTE FUNCTION public.soc_block_change();

CREATE OR REPLACE FUNCTION public.vuln_upsert(_id uuid, _title text, _severity text, _source text, _component text, _description text,
  _impact text, _remediation text, _owner_id uuid DEFAULT NULL, _due_date date DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := public.soc_require_viewer(); label text := public.soc_actor_label(uid); cur public.vulnerabilities; out_id uuid; owner text;
BEGIN
  IF char_length(btrim(coalesce(_title, ''))) < 3 THEN RAISE EXCEPTION 'Enter a title'; END IF;
  IF _severity NOT IN ('info','low','medium','high','critical') THEN RAISE EXCEPTION 'Choose a severity'; END IF;
  IF char_length(btrim(coalesce(_component, ''))) < 2 THEN RAISE EXCEPTION 'Name the affected component'; END IF;
  IF _owner_id IS NOT NULL THEN
    IF NOT public.soc_is_viewer(_owner_id) THEN RAISE EXCEPTION 'The owner must be a Security Operations administrator'; END IF;
    owner := public.soc_actor_label(_owner_id);
  END IF;
  IF _id IS NULL THEN
    IF _source NOT IN ('manual','assessment') THEN RAISE EXCEPTION 'Only manual or assessment findings can be entered by hand'; END IF;
    INSERT INTO public.vulnerabilities (reference, title, severity, source, scanner, component, description, impact, remediation, owner_id, owner_label, due_date, created_by, created_by_label)
    VALUES ('VUL-' || to_char(now(), 'YYYY') || '-' || lpad(nextval('public.soc_vulnerability_seq')::text, 5, '0'),
      btrim(left(_title, 300)), _severity, _source, 'manual', btrim(left(_component, 300)), nullif(btrim(left(_description, 6000)), ''),
      nullif(btrim(left(_impact, 4000)), ''), nullif(btrim(left(_remediation, 4000)), ''), _owner_id, owner, _due_date, uid, label)
    RETURNING id INTO out_id;
    INSERT INTO public.vulnerability_events (vulnerability_id, kind, to_value, actor_id, actor_label) VALUES (out_id, 'detected', 'open', uid, label);
    RETURN out_id;
  END IF;
  SELECT * INTO cur FROM public.vulnerabilities WHERE id = _id FOR UPDATE;
  IF cur.id IS NULL THEN RAISE EXCEPTION 'Vulnerability not found'; END IF;
  -- Scanner findings keep their scanner-provided identity; people manage the response fields.
  UPDATE public.vulnerabilities SET
    title = CASE WHEN cur.scanner = 'manual' THEN btrim(left(_title, 300)) ELSE title END,
    component = CASE WHEN cur.scanner = 'manual' THEN btrim(left(_component, 300)) ELSE component END,
    description = CASE WHEN cur.scanner = 'manual' THEN nullif(btrim(left(_description, 6000)), '') ELSE description END,
    severity = _severity, impact = nullif(btrim(left(_impact, 4000)), ''), remediation = nullif(btrim(left(_remediation, 4000)), ''),
    owner_id = _owner_id, owner_label = owner, due_date = _due_date, updated_at = now()
  WHERE id = _id;
  INSERT INTO public.vulnerability_events (vulnerability_id, kind, from_value, to_value, actor_id, actor_label)
  VALUES (_id, 'edited', cur.severity, _severity, uid, label);
  RETURN _id;
END $$;
REVOKE ALL ON FUNCTION public.vuln_upsert(uuid, text, text, text, text, text, text, text, uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.vuln_upsert(uuid, text, text, text, text, text, text, text, uuid, date) TO authenticated;

CREATE OR REPLACE FUNCTION public.vuln_set_status(_id uuid, _status text, _note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE uid uuid := public.soc_require_viewer(); cur public.vulnerabilities; note text := nullif(btrim(left(coalesce(_note, ''), 4000)), '');
BEGIN
  IF _status NOT IN ('open','in_progress','fixed','accepted_risk','false_positive') THEN RAISE EXCEPTION 'Unknown status'; END IF;
  SELECT * INTO cur FROM public.vulnerabilities WHERE id = _id FOR UPDATE;
  IF cur.id IS NULL THEN RAISE EXCEPTION 'Vulnerability not found'; END IF;
  IF cur.status = _status THEN RAISE EXCEPTION 'Already marked %', replace(_status, '_', ' '); END IF;
  IF _status IN ('fixed','accepted_risk','false_positive') AND note IS NULL THEN RAISE EXCEPTION 'Add a note explaining this decision'; END IF;
  UPDATE public.vulnerabilities SET status = _status, fixed_at = CASE WHEN _status = 'fixed' THEN now() ELSE NULL END, updated_at = now() WHERE id = _id;
  INSERT INTO public.vulnerability_events (vulnerability_id, kind, from_value, to_value, note, actor_id, actor_label)
  VALUES (_id, 'status', cur.status, _status, note, uid, public.soc_actor_label(uid));
END $$;
REVOKE ALL ON FUNCTION public.vuln_set_status(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.vuln_set_status(uuid, text, text) TO authenticated;

-- Shared intake for automated findings. Never overrides a human "accepted risk" or
-- "false positive"; a finding that returns after being fixed is reopened.
CREATE OR REPLACE FUNCTION public.vuln_record_finding(_scanner text, _source text, _external_id text, _title text, _severity text,
  _component text, _description text, _impact text, _remediation text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE cur public.vulnerabilities; new_id uuid; sev text := CASE WHEN _severity IN ('info','low','medium','high','critical') THEN _severity ELSE 'medium' END;
BEGIN
  SELECT * INTO cur FROM public.vulnerabilities WHERE scanner = _scanner AND external_id = _external_id FOR UPDATE;
  IF cur.id IS NULL THEN
    INSERT INTO public.vulnerabilities (reference, title, severity, source, scanner, external_id, component, description, impact, remediation, created_by_label)
    VALUES ('VUL-' || to_char(now(), 'YYYY') || '-' || lpad(nextval('public.soc_vulnerability_seq')::text, 5, '0'),
      btrim(left(_title, 300)), sev, _source, _scanner, _external_id, btrim(left(coalesce(nullif(btrim(_component), ''), 'Unknown component'), 300)),
      nullif(btrim(left(_description, 6000)), ''), nullif(btrim(left(_impact, 4000)), ''), nullif(btrim(left(_remediation, 4000)), ''), 'Automated check')
    RETURNING id INTO new_id;
    INSERT INTO public.vulnerability_events (vulnerability_id, kind, to_value, note) VALUES (new_id, 'detected', 'open', 'Reported by ' || _scanner);
    RETURN 'created';
  END IF;
  UPDATE public.vulnerabilities SET last_seen_at = now(), severity = sev, title = btrim(left(_title, 300)),
    component = btrim(left(coalesce(nullif(btrim(_component), ''), component), 300)),
    description = coalesce(nullif(btrim(left(_description, 6000)), ''), description), updated_at = now() WHERE id = cur.id;
  IF cur.status = 'fixed' THEN
    UPDATE public.vulnerabilities SET status = 'open', fixed_at = NULL WHERE id = cur.id;
    INSERT INTO public.vulnerability_events (vulnerability_id, kind, from_value, to_value, note) VALUES (cur.id, 'reopened', 'fixed', 'open', 'Detected again by ' || _scanner);
    RETURN 'reopened';
  END IF;
  RETURN 'seen';
END $$;
REVOKE ALL ON FUNCTION public.vuln_record_finding(text, text, text, text, text, text, text, text, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.vuln_close_missing(_scanner text, _seen text[]) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v record; n integer := 0;
BEGIN
  FOR v IN SELECT id, status FROM public.vulnerabilities WHERE scanner = _scanner AND status IN ('open','in_progress')
           AND external_id IS NOT NULL AND NOT (external_id = ANY(coalesce(_seen, '{}'))) FOR UPDATE LOOP
    UPDATE public.vulnerabilities SET status = 'fixed', fixed_at = now(), updated_at = now() WHERE id = v.id;
    INSERT INTO public.vulnerability_events (vulnerability_id, kind, from_value, to_value, note)
    VALUES (v.id, 'no_longer_detected', v.status, 'fixed', 'No longer reported by ' || _scanner);
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.vuln_close_missing(text, text[]) FROM PUBLIC, anon, authenticated;

-- Intake for the CI security scan; reachable only with the service key held by the intake function.
CREATE OR REPLACE FUNCTION public.vuln_ingest(_scanner text, _source text, _findings jsonb, _complete boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE f jsonb; res text; created integer := 0; reopened integer := 0; seen integer := 0; closed integer := 0; ids text[] := '{}'; ext text;
BEGIN
  IF auth.uid() IS NOT NULL THEN RAISE EXCEPTION 'Automated intake only' USING ERRCODE = '42501'; END IF;
  IF _scanner !~ '^[a-z0-9][a-z0-9_-]{1,39}$' OR _scanner IN ('manual','config_check') THEN RAISE EXCEPTION 'Invalid scanner name'; END IF;
  IF _source NOT IN ('dependency_scan','code_scan','secret_scan') THEN RAISE EXCEPTION 'Invalid source'; END IF;
  IF jsonb_typeof(_findings) <> 'array' OR jsonb_array_length(_findings) > 2000 THEN RAISE EXCEPTION 'Findings must be a list of at most 2000 items'; END IF;
  FOR f IN SELECT * FROM jsonb_array_elements(_findings) LOOP
    ext := left(btrim(coalesce(f->>'id', '')), 200);
    CONTINUE WHEN ext = '' OR char_length(btrim(coalesce(f->>'title', ''))) < 3;
    ids := ids || ext;
    res := public.vuln_record_finding(_scanner, _source, ext, f->>'title', f->>'severity', f->>'component', f->>'description', f->>'impact', f->>'remediation');
    IF res = 'created' THEN created := created + 1; ELSIF res = 'reopened' THEN reopened := reopened + 1; ELSE seen := seen + 1; END IF;
  END LOOP;
  IF _complete THEN closed := public.vuln_close_missing(_scanner, ids); END IF;
  IF created + reopened > 0 THEN
    PERFORM public.soc_notify('New vulnerabilities reported', (created + reopened) || ' finding(s) from ' || _scanner || '. Review in Vulnerability Management.', NULL, NULL);
  END IF;
  RETURN jsonb_build_object('created', created, 'reopened', reopened, 'seen', seen, 'closed', closed);
END $$;
REVOKE ALL ON FUNCTION public.vuln_ingest(text, text, jsonb, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.vuln_ingest(text, text, jsonb, boolean) TO service_role;

-- Configuration review run against the live database catalogue.
CREATE OR REPLACE FUNCTION public.vuln_run_config_checks() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE names text[]; seen text[] := '{}'; found integer := 0; closed integer;
BEGIN
  IF auth.uid() IS NOT NULL THEN PERFORM public.soc_require_viewer(); END IF;

  SELECT array_agg(c.relname::text ORDER BY c.relname) INTO names FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
   WHERE ns.nspname = 'public' AND c.relkind = 'r' AND NOT c.relrowsecurity;
  IF names IS NOT NULL THEN
    seen := seen || 'rls_disabled'; found := found + 1;
    PERFORM public.vuln_record_finding('config_check', 'config_check', 'rls_disabled', cardinality(names) || ' table(s) without row-level access rules', 'high',
      'Database access rules', 'Tables: ' || array_to_string(names[1:60], ', '),
      'Anyone granted access to these tables can read or change every row.', 'Turn on row-level access rules and add policies for each table.');
  END IF;

  SELECT array_agg(c.relname::text ORDER BY c.relname) INTO names FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
   WHERE ns.nspname = 'public' AND c.relkind = 'r' AND c.relrowsecurity
     AND NOT EXISTS (SELECT 1 FROM pg_policy p WHERE p.polrelid = c.oid)
     AND (has_table_privilege('authenticated', c.oid, 'SELECT') OR has_table_privilege('anon', c.oid, 'SELECT'));
  IF names IS NOT NULL THEN
    seen := seen || 'rls_no_policy'; found := found + 1;
    PERFORM public.vuln_record_finding('config_check', 'config_check', 'rls_no_policy', cardinality(names) || ' protected table(s) with no access policy', 'low',
      'Database access rules', 'Tables: ' || array_to_string(names[1:60], ', '),
      'These tables are locked to app users; features that read them directly will fail.', 'Confirm each is meant to be reached only through server procedures, or add a policy.');
  END IF;

  SELECT array_agg(c.relname::text ORDER BY c.relname) INTO names FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
   WHERE ns.nspname = 'public' AND c.relkind = 'r'
     AND (has_table_privilege('anon', c.oid, 'INSERT') OR has_table_privilege('anon', c.oid, 'UPDATE') OR has_table_privilege('anon', c.oid, 'DELETE'));
  IF names IS NOT NULL THEN
    seen := seen || 'anon_write_grants'; found := found + 1;
    PERFORM public.vuln_record_finding('config_check', 'config_check', 'anon_write_grants', cardinality(names) || ' table(s) writable without sign-in at the grant level', 'medium',
      'Database grants', 'Tables: ' || array_to_string(names[1:60], ', '),
      'If a policy on one of these tables is ever loosened, visitors who are not signed in could change data.', 'Remove write grants for signed-out visitors unless a public form needs them.');
  END IF;

  SELECT array_agg(DISTINCT p.proname::text ORDER BY p.proname::text) INTO names FROM pg_proc p JOIN pg_namespace ns ON ns.oid = p.pronamespace
   WHERE ns.nspname = 'public' AND p.prosecdef AND p.prokind = 'f' AND p.prorettype <> 'pg_catalog.trigger'::regtype
     AND has_function_privilege('anon', p.oid, 'EXECUTE');
  IF names IS NOT NULL THEN
    seen := seen || 'anon_definer_functions'; found := found + 1;
    PERFORM public.vuln_record_finding('config_check', 'config_check', 'anon_definer_functions', cardinality(names) || ' elevated procedure(s) callable without sign-in', 'medium',
      'Database procedures', 'Procedures: ' || array_to_string(names[1:80], ', '),
      'Each of these runs with elevated rights for callers who are not signed in, so it must validate its own inputs and reveal nothing private.',
      'Confirm each one is needed before sign-in (for example sign-in helpers); remove the public grant from the rest.');
  END IF;

  SELECT array_agg(DISTINCT (pol.tablename || ' → ' || pol.policyname) ORDER BY (pol.tablename || ' → ' || pol.policyname)) INTO names FROM pg_policies pol
   WHERE pol.schemaname = 'public' AND pol.cmd IN ('ALL','INSERT','UPDATE','DELETE')
     AND (pol.roles && ARRAY['public','anon','authenticated']::name[])
     AND coalesce(pol.qual, 'true') = 'true' AND coalesce(pol.with_check, 'true') = 'true';
  IF names IS NOT NULL THEN
    seen := seen || 'open_write_policies'; found := found + 1;
    PERFORM public.vuln_record_finding('config_check', 'config_check', 'open_write_policies', cardinality(names) || ' write policy(ies) with no condition', 'high',
      'Database access rules', 'Policies: ' || array_to_string(names[1:60], '; '),
      'Any signed-in user (or visitor) covered by the policy can add, change or remove any row.', 'Add an ownership, role or command-scope condition to each policy.');
  END IF;

  closed := public.vuln_close_missing('config_check', seen);
  RETURN jsonb_build_object('ran_at', now(), 'checks', 5, 'findings', found, 'closed', closed);
END $$;
REVOKE ALL ON FUNCTION public.vuln_run_config_checks() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.vuln_run_config_checks() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.vuln_overview() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM public.soc_require_viewer();
  RETURN jsonb_build_object(
    'as_of', now(),
    'total', (SELECT count(*) FROM public.vulnerabilities),
    'open', (SELECT count(*) FROM public.vulnerabilities WHERE status IN ('open','in_progress')),
    'overdue', (SELECT count(*) FROM public.vulnerabilities WHERE status IN ('open','in_progress') AND due_date < current_date),
    'unowned', (SELECT count(*) FROM public.vulnerabilities WHERE status IN ('open','in_progress') AND owner_id IS NULL),
    'fixed_30d', (SELECT count(*) FROM public.vulnerabilities WHERE status = 'fixed' AND fixed_at >= now() - interval '30 days'),
    'by_status', coalesce((SELECT jsonb_object_agg(status, c) FROM (SELECT status, count(*) c FROM public.vulnerabilities GROUP BY status) s), '{}'::jsonb),
    'open_by_severity', coalesce((SELECT jsonb_object_agg(severity, c) FROM (SELECT severity, count(*) c FROM public.vulnerabilities WHERE status IN ('open','in_progress') GROUP BY severity) s), '{}'::jsonb),
    'open_by_source', coalesce((SELECT jsonb_object_agg(source, c) FROM (SELECT source, count(*) c FROM public.vulnerabilities WHERE status IN ('open','in_progress') GROUP BY source) s), '{}'::jsonb),
    'ageing', (SELECT jsonb_build_object(
        'd0_7', count(*) FILTER (WHERE detected_at >= now() - interval '7 days'),
        'd8_30', count(*) FILTER (WHERE detected_at < now() - interval '7 days' AND detected_at >= now() - interval '30 days'),
        'd31_90', count(*) FILTER (WHERE detected_at < now() - interval '30 days' AND detected_at >= now() - interval '90 days'),
        'd90_plus', count(*) FILTER (WHERE detected_at < now() - interval '90 days'))
      FROM public.vulnerabilities WHERE status IN ('open','in_progress')),
    'last_seen_by_scanner', coalesce((SELECT jsonb_object_agg(scanner, m) FROM (SELECT scanner, max(last_seen_at) m FROM public.vulnerabilities GROUP BY scanner) s), '{}'::jsonb));
END $$;
REVOKE ALL ON FUNCTION public.vuln_overview() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.vuln_overview() TO authenticated;
