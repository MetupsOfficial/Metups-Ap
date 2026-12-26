-- Internal customer support cases for requests received by phone, email, or
-- other channels. Case history is append-only and private to admin RPCs.

CREATE TABLE IF NOT EXISTS public.admin_support_cases (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  subject text NOT NULL CHECK (length(subject) BETWEEN 3 AND 200),
  description text NOT NULL CHECK (length(description) BETWEEN 1 AND 8000),
  requester_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  requester_name text NOT NULL CHECK (length(requester_name) BETWEEN 1 AND 160),
  requester_email text,
  source text NOT NULL DEFAULT 'other' CHECK (source IN ('in_app', 'email', 'phone', 'whatsapp', 'other')),
  category text NOT NULL DEFAULT 'general' CHECK (length(category) BETWEEN 1 AND 60),
  status text NOT NULL DEFAULT 'open'
    CHECK (status IN ('open', 'in_progress', 'waiting_on_customer', 'resolved', 'closed')),
  priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'urgent')),
  assigned_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS admin_support_cases_status_updated_idx
  ON public.admin_support_cases (status, updated_at DESC);
CREATE INDEX IF NOT EXISTS admin_support_cases_assigned_idx
  ON public.admin_support_cases (assigned_to, status, updated_at DESC);
CREATE INDEX IF NOT EXISTS admin_support_cases_requester_idx
  ON public.admin_support_cases (requester_profile_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.admin_support_case_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  case_id uuid NOT NULL REFERENCES public.admin_support_cases(id) ON DELETE CASCADE,
  actor_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  event_type text NOT NULL CHECK (event_type IN ('intake', 'status_changed', 'priority_changed', 'assignment_changed', 'internal_note')),
  body text,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS admin_support_case_events_timeline_idx
  ON public.admin_support_case_events (case_id, created_at, id);

ALTER TABLE public.admin_support_cases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.admin_support_case_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.admin_support_cases, public.admin_support_case_events FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_support_list_cases(
  p_token text,
  p_search text DEFAULT '',
  p_status text DEFAULT 'all',
  p_priority text DEFAULT 'all',
  p_page integer DEFAULT 0,
  p_assigned_admin_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_rows jsonb;
  v_total bigint;
  v_page integer := GREATEST(COALESCE(p_page, 0), 0);
  v_search text := NULLIF(trim(COALESCE(p_search, '')), '');
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR NOT public.mcc_can_access(p_token, 'customer_success', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Customer success read access required');
  END IF;

  SELECT count(*) INTO v_total
  FROM public.admin_support_cases c
  WHERE (p_status IS NULL OR p_status = 'all' OR c.status = p_status)
    AND (p_priority IS NULL OR p_priority = 'all' OR c.priority = p_priority)
    AND (p_assigned_admin_id IS NULL OR c.assigned_to = p_assigned_admin_id)
    AND (v_search IS NULL OR c.subject ILIKE '%' || v_search || '%'
      OR c.requester_name ILIKE '%' || v_search || '%'
      OR COALESCE(c.requester_email, '') ILIKE '%' || v_search || '%'
      OR c.description ILIKE '%' || v_search || '%');

  SELECT COALESCE(jsonb_agg(row_to_json(r) ORDER BY r.updated_at DESC), '[]'::jsonb) INTO v_rows
  FROM (
    SELECT c.id, c.subject, c.requester_name, c.requester_email, c.category,
      c.status, c.priority, c.assigned_to,
      c.source,
      COALESCE(a.full_name, a.email) AS assignee_name,
      c.created_at, c.updated_at
    FROM public.admin_support_cases c
    LEFT JOIN public.profiles a ON a.id = c.assigned_to
    WHERE (p_status IS NULL OR p_status = 'all' OR c.status = p_status)
      AND (p_priority IS NULL OR p_priority = 'all' OR c.priority = p_priority)
      AND (p_assigned_admin_id IS NULL OR c.assigned_to = p_assigned_admin_id)
      AND (v_search IS NULL OR c.subject ILIKE '%' || v_search || '%'
        OR c.requester_name ILIKE '%' || v_search || '%'
        OR COALESCE(c.requester_email, '') ILIKE '%' || v_search || '%'
        OR c.description ILIKE '%' || v_search || '%')
    ORDER BY c.updated_at DESC
    LIMIT 30 OFFSET v_page * 30
  ) r;

  RETURN jsonb_build_object(
    'ok', true, 'cases', v_rows, 'total', v_total, 'page', v_page,
    'summary', (SELECT jsonb_build_object(
      'open', count(*) FILTER (WHERE status = 'open'),
      'in_progress', count(*) FILTER (WHERE status = 'in_progress'),
      'waiting_on_customer', count(*) FILTER (WHERE status = 'waiting_on_customer'),
      'resolved', count(*) FILTER (WHERE status = 'resolved'),
      'urgent', count(*) FILTER (WHERE priority = 'urgent' AND status NOT IN ('resolved', 'closed'))
    ) FROM public.admin_support_cases),
    'assignees', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', id, 'name', COALESCE(full_name, email)) ORDER BY full_name, email), '[]'::jsonb)
      FROM public.profiles WHERE admin_role IS NOT NULL AND NOT COALESCE(is_banned, false))
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_support_get_case(p_token text, p_case_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_case jsonb; v_events jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR NOT public.mcc_can_access(p_token, 'customer_success', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Customer success read access required');
  END IF;

  SELECT to_jsonb(r) INTO v_case
  FROM (
    SELECT c.*, COALESCE(a.full_name, a.email) AS assignee_name
    FROM public.admin_support_cases c
    LEFT JOIN public.profiles a ON a.id = c.assigned_to
    WHERE c.id = p_case_id
  ) r;
  IF v_case IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Case not found'); END IF;

  SELECT COALESCE(jsonb_agg(row_to_json(r) ORDER BY r.created_at, r.id), '[]'::jsonb) INTO v_events
  FROM (
    SELECT e.id, e.event_type, e.body, e.metadata, e.created_at,
      COALESCE(p.full_name, p.email, 'Former admin') AS actor_name
    FROM public.admin_support_case_events e
    LEFT JOIN public.profiles p ON p.id = e.actor_id
    WHERE e.case_id = p_case_id
  ) r;
  RETURN jsonb_build_object('ok', true, 'case', v_case, 'events', v_events);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_support_create_case(
  p_token text,
  p_subject text,
  p_description text,
  p_requester_name text,
  p_requester_email text DEFAULT NULL,
  p_category text DEFAULT 'general',
  p_priority text DEFAULT 'normal',
  p_source text DEFAULT 'other'
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_case_id uuid; v_requester_id uuid; v_name text; v_email text;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR NOT public.mcc_can_access(p_token, 'customer_success', 'create') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Customer success create access required');
  END IF;
  v_name := trim(COALESCE(p_requester_name, ''));
  v_email := NULLIF(lower(trim(COALESCE(p_requester_email, ''))), '');
  IF length(trim(COALESCE(p_subject, ''))) NOT BETWEEN 3 AND 200 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Subject must be 3 to 200 characters');
  END IF;
  IF length(trim(COALESCE(p_description, ''))) NOT BETWEEN 1 AND 8000 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Case details are required and must be under 8000 characters');
  END IF;
  IF v_name = '' OR length(v_name) > 160 THEN RETURN jsonb_build_object('ok', false, 'error', 'Requester name is required'); END IF;
  IF COALESCE(p_priority, '') NOT IN ('low', 'normal', 'high', 'urgent') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid priority');
  END IF;
  IF COALESCE(p_source, '') NOT IN ('in_app', 'email', 'phone', 'whatsapp', 'other') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid intake channel');
  END IF;
  IF length(COALESCE(NULLIF(trim(p_category), ''), 'general')) NOT BETWEEN 1 AND 60 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Category must be 1 to 60 characters');
  END IF;
  IF v_email IS NOT NULL THEN
    SELECT id INTO v_requester_id FROM public.profiles WHERE lower(email) = v_email LIMIT 1;
  END IF;
  INSERT INTO public.admin_support_cases
    (subject, description, requester_profile_id, requester_name, requester_email, source, category, priority, created_by, updated_by)
  VALUES
    (trim(p_subject), trim(p_description), v_requester_id, v_name, v_email, p_source,
     COALESCE(NULLIF(trim(p_category), ''), 'general'), p_priority, v_admin.admin_id, v_admin.admin_id)
  RETURNING id INTO v_case_id;
  INSERT INTO public.admin_support_case_events (case_id, actor_id, event_type, body)
  VALUES (v_case_id, v_admin.admin_id, 'intake', trim(p_description));
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'support_case_created', 'support_case', v_case_id::text,
    jsonb_build_object('category', COALESCE(NULLIF(trim(p_category), ''), 'general'), 'priority', p_priority, 'source', p_source));
  RETURN jsonb_build_object('ok', true, 'case_id', v_case_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_support_update_case(
  p_token text,
  p_case_id uuid,
  p_status text,
  p_priority text,
  p_assigned_admin_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record; v_case public.admin_support_cases%ROWTYPE; v_assignee_name text;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR NOT public.mcc_can_access(p_token, 'customer_success', 'update') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Customer success update access required');
  END IF;
  IF COALESCE(p_status, '') NOT IN ('open', 'in_progress', 'waiting_on_customer', 'resolved', 'closed') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid case status');
  END IF;
  IF COALESCE(p_priority, '') NOT IN ('low', 'normal', 'high', 'urgent') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid case priority');
  END IF;
  IF p_assigned_admin_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.profiles WHERE id = p_assigned_admin_id AND admin_role IS NOT NULL AND NOT COALESCE(is_banned, false)
  ) THEN RETURN jsonb_build_object('ok', false, 'error', 'Assignee must have active administrator access'); END IF;

  SELECT * INTO v_case FROM public.admin_support_cases WHERE id = p_case_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Case not found'); END IF;
  IF v_case.status IS DISTINCT FROM p_status THEN
    INSERT INTO public.admin_support_case_events (case_id, actor_id, event_type, body, metadata)
    VALUES (p_case_id, v_admin.admin_id, 'status_changed',
      'Status changed from ' || replace(v_case.status, '_', ' ') || ' to ' || replace(p_status, '_', ' '),
      jsonb_build_object('from', v_case.status, 'to', p_status));
  END IF;
  IF v_case.priority IS DISTINCT FROM p_priority THEN
    INSERT INTO public.admin_support_case_events (case_id, actor_id, event_type, body, metadata)
    VALUES (p_case_id, v_admin.admin_id, 'priority_changed',
      'Priority changed from ' || v_case.priority || ' to ' || p_priority,
      jsonb_build_object('from', v_case.priority, 'to', p_priority));
  END IF;
  IF v_case.assigned_to IS DISTINCT FROM p_assigned_admin_id THEN
    SELECT COALESCE(full_name, email) INTO v_assignee_name FROM public.profiles WHERE id = p_assigned_admin_id;
    INSERT INTO public.admin_support_case_events (case_id, actor_id, event_type, body, metadata)
    VALUES (p_case_id, v_admin.admin_id, 'assignment_changed',
      CASE WHEN p_assigned_admin_id IS NULL THEN 'Case unassigned'
           ELSE 'Case assigned to ' || COALESCE(v_assignee_name, 'admin') END,
      jsonb_build_object('from', v_case.assigned_to, 'to', p_assigned_admin_id));
  END IF;
  UPDATE public.admin_support_cases SET status = p_status, priority = p_priority,
    assigned_to = p_assigned_admin_id, updated_by = v_admin.admin_id, updated_at = now()
  WHERE id = p_case_id;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'support_case_updated', 'support_case', p_case_id::text,
    jsonb_build_object('status', p_status, 'priority', p_priority, 'assigned_to', p_assigned_admin_id));
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_support_unassign_departed_admin()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_case record;
BEGIN
  IF OLD.admin_role IS NOT NULL AND NEW.admin_role IS NULL THEN
    FOR v_case IN
      UPDATE public.admin_support_cases
      SET assigned_to = NULL, updated_at = now(), updated_by = NULL
      WHERE assigned_to = NEW.id
      RETURNING id
    LOOP
      INSERT INTO public.admin_support_case_events (case_id, actor_id, event_type, body, metadata)
      VALUES (v_case.id, NULL, 'assignment_changed', 'Case unassigned because the administrator lost access',
        jsonb_build_object('from', NEW.id, 'to', NULL, 'reason', 'administrator_access_removed'));
    END LOOP;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS admin_support_unassign_departed_admin ON public.profiles;
CREATE TRIGGER admin_support_unassign_departed_admin
  AFTER UPDATE OF admin_role ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.admin_support_unassign_departed_admin();
REVOKE ALL ON FUNCTION public.admin_support_unassign_departed_admin() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_support_add_note(p_token text, p_case_id uuid, p_note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR NOT public.mcc_can_access(p_token, 'customer_success', 'update') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Customer success update access required');
  END IF;
  IF length(trim(COALESCE(p_note, ''))) NOT BETWEEN 1 AND 8000 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Internal note must be 1 to 8000 characters');
  END IF;
  UPDATE public.admin_support_cases SET updated_at = now(), updated_by = v_admin.admin_id WHERE id = p_case_id;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Case not found'); END IF;
  INSERT INTO public.admin_support_case_events (case_id, actor_id, event_type, body)
  VALUES (p_case_id, v_admin.admin_id, 'internal_note', trim(p_note));
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'support_case_note_added', 'support_case', p_case_id::text);
  RETURN jsonb_build_object('ok', true);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_support_list_cases(text, text, text, text, integer, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_support_get_case(text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_support_create_case(text, text, text, text, text, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_support_update_case(text, uuid, text, text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_support_add_note(text, uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_support_list_cases(text, text, text, text, integer, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_support_get_case(text, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_support_create_case(text, text, text, text, text, text, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_support_update_case(text, uuid, text, text, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_support_add_note(text, uuid, text) TO anon, authenticated;
