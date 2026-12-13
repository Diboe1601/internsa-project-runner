-- Run this once in the SQL editor for InternSA's existing database.
-- First create or identify the administrator account in Authentication.
-- Then assign that account the admin role with the commented query at the end.

CREATE TABLE IF NOT EXISTS public.user_roles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role text NOT NULL CHECK (role IN ('admin', 'student')),
  UNIQUE (user_id, role)
);

GRANT SELECT ON TABLE public.user_roles TO authenticated;
GRANT ALL ON TABLE public.user_roles TO service_role;
GRANT USAGE ON SCHEMA public TO anon, authenticated;
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS internsa_user_roles_read_own ON public.user_roles;
CREATE POLICY internsa_user_roles_read_own
  ON public.user_roles FOR SELECT TO authenticated
  USING (user_id = auth.uid());

CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.user_roles
    WHERE user_id = _user_id AND role::text = _role
  );
$$;

REVOKE ALL ON FUNCTION public.has_role(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, text) TO authenticated, service_role;

CREATE TABLE IF NOT EXISTS public.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  recipient_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  event_type text NOT NULL CHECK (event_type IN (
    'student_profile_created', 'student_profile_updated',
    'admin_profile_updated',
    'opportunity_published', 'opportunity_updated',
    'guide_published', 'guide_updated'
  )),
  title text NOT NULL,
  body text NOT NULL,
  href text NOT NULL,
  related_id text,
  created_at timestamptz NOT NULL DEFAULT now(),
  read_at timestamptz
);

GRANT SELECT ON TABLE public.notifications TO authenticated;
GRANT UPDATE (read_at) ON TABLE public.notifications TO authenticated;
GRANT ALL ON TABLE public.notifications TO service_role;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
CREATE INDEX IF NOT EXISTS notifications_recipient_created_idx
  ON public.notifications (recipient_id, created_at DESC);

DROP POLICY IF EXISTS internsa_notifications_read_own ON public.notifications;
CREATE POLICY internsa_notifications_read_own
  ON public.notifications FOR SELECT TO authenticated
  USING (recipient_id = auth.uid());

DROP POLICY IF EXISTS internsa_notifications_mark_own_read ON public.notifications;
CREATE POLICY internsa_notifications_mark_own_read
  ON public.notifications FOR UPDATE TO authenticated
  USING (recipient_id = auth.uid())
  WITH CHECK (recipient_id = auth.uid());

CREATE TABLE IF NOT EXISTS public.admin_profiles (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  name text NOT NULL DEFAULT '',
  email text NOT NULL DEFAULT '',
  phone text NOT NULL DEFAULT '',
  job_title text NOT NULL DEFAULT 'Content administrator',
  department text NOT NULL DEFAULT 'Opportunities & partnerships',
  organisation text NOT NULL DEFAULT 'InternSA',
  notify_reports boolean NOT NULL DEFAULT true,
  notify_closing boolean NOT NULL DEFAULT true,
  weekly_summary boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT, INSERT, UPDATE ON TABLE public.admin_profiles TO authenticated;
GRANT ALL ON TABLE public.admin_profiles TO service_role;
ALTER TABLE public.admin_profiles ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS internsa_admins_manage_own_profile ON public.admin_profiles;
CREATE POLICY internsa_admins_manage_own_profile
  ON public.admin_profiles FOR ALL TO authenticated
  USING (id = auth.uid() AND public.has_role(auth.uid(), 'admin'))
  WITH CHECK (id = auth.uid() AND public.has_role(auth.uid(), 'admin'));

GRANT SELECT ON TABLE public.opportunities, public.guides TO anon, authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.opportunities, public.guides FROM anon;
GRANT INSERT, UPDATE, DELETE ON TABLE public.opportunities, public.guides TO authenticated;
ALTER TABLE public.opportunities ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.guides ENABLE ROW LEVEL SECURITY;

-- Remove older, broader listing policies before installing the public-read and
-- administrator-only write policies below.
DO $$
DECLARE existing_policy record;
BEGIN
  FOR existing_policy IN
    SELECT schemaname, tablename, policyname
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN ('opportunities', 'guides')
  LOOP
    EXECUTE format('DROP POLICY %I ON %I.%I',
      existing_policy.policyname, existing_policy.schemaname, existing_policy.tablename);
  END LOOP;
END;
$$;

DROP POLICY IF EXISTS internsa_public_read_published_opportunities ON public.opportunities;
CREATE POLICY internsa_public_read_published_opportunities
  ON public.opportunities FOR SELECT TO anon, authenticated
  USING (status = 'published');

DROP POLICY IF EXISTS internsa_admin_manage_opportunities ON public.opportunities;
CREATE POLICY internsa_admin_manage_opportunities
  ON public.opportunities FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

DROP POLICY IF EXISTS internsa_public_read_published_guides ON public.guides;
CREATE POLICY internsa_public_read_published_guides
  ON public.guides FOR SELECT TO anon, authenticated
  USING (status = 'published');

DROP POLICY IF EXISTS internsa_admin_manage_guides ON public.guides;
CREATE POLICY internsa_admin_manage_guides
  ON public.guides FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

CREATE OR REPLACE FUNCTION public.notify_profile_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  profile_data jsonb := to_jsonb(NEW);
  event_name text;
BEGIN
  IF TG_OP = 'UPDATE' AND profile_data = to_jsonb(OLD) THEN
    RETURN NEW;
  END IF;

  IF public.has_role((profile_data ->> 'id')::uuid, 'admin') THEN
    RETURN NEW;
  END IF;

  event_name := CASE WHEN TG_OP = 'INSERT'
    THEN 'student_profile_created'
    ELSE 'student_profile_updated'
  END;

  INSERT INTO public.notifications (recipient_id, event_type, title, body, href, related_id)
  SELECT user_roles.user_id, event_name, 'Student profile updated',
    'A student account has updated its profile.', '/admin', profile_data ->> 'id'
  FROM public.user_roles
  WHERE user_roles.role = 'admin';

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.notify_published_content()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  content_data jsonb := to_jsonb(NEW);
  previous_data jsonb := '{}'::jsonb;
  content_kind text := TG_ARGV[0];
  content_id text;
  content_title text;
  content_href text;
  was_published boolean := false;
  notification_type text;
  notification_title text;
  notification_body text;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    previous_data := to_jsonb(OLD);
    was_published := previous_data ->> 'status' = 'published';
    IF content_data = previous_data
      OR (previous_data ->> 'status' IS DISTINCT FROM 'published'
        AND content_data ->> 'status' IS DISTINCT FROM 'published') THEN
      RETURN NEW;
    END IF;
  END IF;

  IF content_data ->> 'status' IS DISTINCT FROM 'published' THEN
    RETURN NEW;
  END IF;

  content_id := content_data ->> 'id';
  IF content_id IS NULL THEN
    RETURN NEW;
  END IF;

  content_title := COALESCE(content_data ->> 'title', 'New content');
  IF content_kind = 'opportunity' THEN
    content_href := '/opportunities/' || content_id;
    notification_type := CASE WHEN was_published THEN 'opportunity_updated' ELSE 'opportunity_published' END;
    notification_title := CASE WHEN was_published THEN 'Opportunity updated' ELSE 'New opportunity posted' END;
    notification_body := CASE WHEN was_published
      THEN content_title || ' has been updated.'
      ELSE content_title || ' is now available.'
    END;
  ELSE
    content_href := '/guides';
    notification_type := CASE WHEN was_published THEN 'guide_updated' ELSE 'guide_published' END;
    notification_title := CASE WHEN was_published THEN 'Guide updated' ELSE 'New guide posted' END;
    notification_body := CASE WHEN was_published
      THEN content_title || ' has been updated.'
      ELSE content_title || ' is now available.'
    END;
  END IF;

  INSERT INTO public.notifications (recipient_id, event_type, title, body, href, related_id)
  SELECT profiles.id, notification_type, notification_title, notification_body, content_href, content_id
  FROM public.profiles
  WHERE NOT public.has_role(profiles.id, 'admin');

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS internsa_notify_profile_change ON public.profiles;
CREATE TRIGGER internsa_notify_profile_change
  AFTER INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.notify_profile_change();

CREATE OR REPLACE FUNCTION public.notify_admin_profile_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND to_jsonb(NEW) = to_jsonb(OLD) THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.notifications (recipient_id, event_type, title, body, href, related_id)
  SELECT profiles.id, 'admin_profile_updated', 'Administrator profile updated',
    'InternSA administrator settings have been updated.', '/dashboard', NEW.id::text
  FROM public.profiles
  WHERE NOT public.has_role(profiles.id, 'admin');

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS internsa_notify_admin_profile_change ON public.admin_profiles;
CREATE TRIGGER internsa_notify_admin_profile_change
  AFTER INSERT OR UPDATE ON public.admin_profiles
  FOR EACH ROW EXECUTE FUNCTION public.notify_admin_profile_change();

DROP TRIGGER IF EXISTS internsa_notify_opportunity_publication ON public.opportunities;
CREATE TRIGGER internsa_notify_opportunity_publication
  AFTER INSERT OR UPDATE ON public.opportunities
  FOR EACH ROW EXECUTE FUNCTION public.notify_published_content('opportunity');

DROP TRIGGER IF EXISTS internsa_notify_guide_publication ON public.guides;
CREATE TRIGGER internsa_notify_guide_publication
  AFTER INSERT OR UPDATE ON public.guides
  FOR EACH ROW EXECUTE FUNCTION public.notify_published_content('guide');

REVOKE ALL ON FUNCTION public.notify_profile_change() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.notify_admin_profile_change() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.notify_published_content() FROM PUBLIC, anon, authenticated;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
    AND NOT EXISTS (
      SELECT 1 FROM pg_publication_tables
      WHERE pubname = 'supabase_realtime'
        AND schemaname = 'public'
        AND tablename = 'notifications'
    ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.notifications;
  END IF;
END;
$$;

-- Create or identify this account in Authentication, then run this query to grant
-- the separate admin role. Administrator accounts are not created by signup.
-- INSERT INTO public.user_roles (user_id, role)
-- SELECT id, 'admin' FROM auth.users WHERE lower(email) = lower('sellompho160011@gmail.com')
-- ON CONFLICT (user_id, role) DO NOTHING;