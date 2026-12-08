-- Wellness+ sprint 5b — paste ONCE into the Supabase SQL editor (project ewfqkhfoodijhxaqiome), then Run.
-- NEW empty query tab, nothing highlighted; confirm the "destructive operations" warning (it replaces functions).
-- Contains 20261208000001_person_routines_add_on_top.sql: a routine given to people by name is now ADDED on
-- top of the team / everyone routines, and can say which shared routines it replaces ("instead of").
-- Running by-name rows are back-filled so nobody's list changes. "Already has this routine" names who and when.
-- One transaction: if anything fails, nothing changes. Safe to run again.

BEGIN;

-- Stop if hr_import_routine was changed on the database after this file was
-- built (the file carries a copy of it) — rebuild the file instead.
DO $$
BEGIN
  IF to_regprocedure('public.routine_assignments_for(uuid, uuid, date, uuid)') IS NULL THEN
    RAISE EXCEPTION 'Stopped, nothing changed. Apply sprint 5 (people) first.';
  END IF;
  -- Already applied once: re-running is fine.
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
              AND table_name = 'routine_assignments' AND column_name = 'replaces_routine_ids') THEN RETURN; END IF;
  IF md5(pg_get_functiondef('public.hr_import_routine(jsonb,jsonb,boolean)'::regprocedure))
     <> '7ab6d96df36c9d3372520ac83316448a' THEN
    RAISE EXCEPTION 'Stopped, nothing changed. hr_import_routine changed since this file was built.';
  END IF;
END $$;

-- A person's own routine adds on top (Farah @ UEG, 2026-12-08).
--
-- Before: a routine given to someone by name hid every team / everyone routine
-- from that person. HR had to give the shared routines to them by name again.
-- Now:
--   • the shared layer stays as it was: a team's routines, else everyone's;
--   • routines given to someone by name are added on top of it;
--   • each by-name assignment can say which shared routines it replaces
--     ("instead of"), e.g. Advanced instead of Beginner. Those are hidden for
--     those people while it runs. Routines given to them by name always show.
--
-- Also: "already has this routine" now says who and from when.

-- Keep what people see today (runs once, when the column is new). Until now
-- a by-name routine hid every shared routine from its people. By-name rows
-- still running get, as "instead of", the shared routines those people don't
-- also have by name, so nobody's list changes when this ships. Rows whose
-- routine is itself shared (a by-name copy of Daily Stretches, say) replace
-- nothing.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = 'routine_assignments'
                    AND column_name = 'replaces_routine_ids') THEN
    ALTER TABLE public.routine_assignments ADD COLUMN replaces_routine_ids UUID[];
    UPDATE public.routine_assignments p
       SET replaces_routine_ids = sub.ids
      FROM (
        SELECT p2.id, array_agg(DISTINCT b.routine_id ORDER BY b.routine_id) AS ids
          FROM public.routine_assignments p2
          JOIN public.routine_assignments b
            ON b.company_id = p2.company_id AND b.active AND b.person_emails IS NULL
           AND b.starts_on <= COALESCE(p2.ends_on, 'infinity'::date)
           AND COALESCE(b.ends_on, 'infinity'::date) >= p2.starts_on
         WHERE p2.active AND p2.person_emails IS NOT NULL AND p2.replaces_routine_ids IS NULL
           AND COALESCE(p2.ends_on, 'infinity'::date) >= public.company_today(p2.company_id)
           AND NOT EXISTS (SELECT 1 FROM public.routine_assignments s
                            WHERE s.company_id = p2.company_id AND s.active AND s.person_emails IS NULL
                              AND s.routine_id = p2.routine_id)
           AND NOT EXISTS (SELECT 1 FROM public.routine_assignments o
                            WHERE o.company_id = p2.company_id AND o.active AND o.person_emails && p2.person_emails
                              AND o.routine_id = b.routine_id)
         GROUP BY p2.id
      ) sub
     WHERE p.id = sub.id;
  END IF;
END $$;
ALTER TABLE public.routine_assignments DROP CONSTRAINT IF EXISTS routine_assignments_replaces_ck;
ALTER TABLE public.routine_assignments ADD CONSTRAINT routine_assignments_replaces_ck
  CHECK (replaces_routine_ids IS NULL OR person_emails IS NOT NULL);
COMMENT ON COLUMN public.routine_assignments.replaces_routine_ids IS
  'By-name assignments only: team / everyone routines hidden for these people while this one runs. NULL = add on top.';

-- Clean and check the routines a by-name assignment replaces: routines of the
-- company, not the routine itself, no repeats. NULL when nothing is left.
CREATE OR REPLACE FUNCTION public.routine_replaces_normalize(p_company_id UUID, p_routine_id UUID, p_replaces UUID[])
RETURNS UUID[]
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_out UUID[];
BEGIN
  v_out := ARRAY(SELECT DISTINCT x FROM unnest(COALESCE(p_replaces, '{}'::uuid[])) x
                  WHERE x IS NOT NULL AND x IS DISTINCT FROM p_routine_id ORDER BY 1);
  IF cardinality(v_out) = 0 THEN RETURN NULL; END IF;
  IF cardinality(v_out) > 50 THEN RAISE EXCEPTION 'too_many_replaces' USING ERRCODE = '22023'; END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_out) x
              WHERE NOT EXISTS (SELECT 1 FROM public.routines r WHERE r.id = x AND r.company_id = p_company_id)) THEN
    RAISE EXCEPTION 'replace_not_found' USING ERRCODE = 'P0002';
  END IF;
  RETURN v_out;
END;
$$;

-- Who sees what, per person and per day:
--   shared = routines for their team, else routines for everyone (as before)
--   mine   = routines given to them by name
--   result = mine + (shared minus what mine replace)
CREATE OR REPLACE FUNCTION public.routine_assignments_for(p_company_id UUID, p_team_id UUID, p_day DATE, p_user_id UUID)
RETURNS TABLE (assignment_id UUID, routine_id UUID, team_id UUID)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH me AS (
    SELECT lower(u.email) AS email FROM auth.users u WHERE u.id = p_user_id
  ), a AS (
    SELECT ra.id, ra.routine_id, ra.team_id, ra.created_at, ra.replaces_routine_ids,
           CASE WHEN ra.person_emails IS NOT NULL THEN 2 WHEN ra.team_id IS NOT NULL THEN 1 ELSE 0 END AS lvl
      FROM public.routine_assignments ra
      JOIN public.routines r ON r.id = ra.routine_id AND r.status = 'published'
     WHERE ra.company_id = p_company_id AND ra.active AND ra.starts_on <= p_day
       AND (ra.ends_on IS NULL OR ra.ends_on >= p_day)
       AND CASE WHEN ra.person_emails IS NOT NULL
                  THEN EXISTS (SELECT 1 FROM me WHERE me.email = ANY (ra.person_emails))
                WHEN ra.team_id IS NOT NULL THEN ra.team_id = p_team_id
                ELSE true END
  ), shared AS (
    SELECT a.* FROM a WHERE a.lvl < 2 AND a.lvl = (SELECT max(x.lvl) FROM a x WHERE x.lvl < 2)
  ), gone AS (
    SELECT DISTINCT g.rid FROM a, unnest(a.replaces_routine_ids) AS g(rid) WHERE a.lvl = 2
  ), pick AS (
    SELECT a.* FROM a WHERE a.lvl = 2
    UNION ALL
    SELECT s.* FROM shared s WHERE NOT EXISTS (SELECT 1 FROM gone WHERE gone.rid = s.routine_id)
  )
  SELECT DISTINCT ON (pick.routine_id) pick.id, pick.routine_id, pick.team_id
    FROM pick ORDER BY pick.routine_id, pick.lvl, pick.created_at;
$$;

-- hr_assign_routine gains p_replaces (by-name only), and "already_assigned"
-- carries who already has it and from when (DETAIL, JSON).
DROP FUNCTION IF EXISTS public.hr_assign_routine(UUID, UUID, DATE, DATE, TEXT[]);
CREATE OR REPLACE FUNCTION public.hr_assign_routine(p_routine_id UUID, p_team_id UUID DEFAULT NULL,
                                                    p_starts_on DATE DEFAULT NULL, p_ends_on DATE DEFAULT NULL,
                                                    p_people TEXT[] DEFAULT NULL, p_replaces UUID[] DEFAULT NULL)
RETURNS public.routine_assignments
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_company  UUID := public.auth_company_id();
  v_today    DATE;
  v_start    DATE;
  v_people   TEXT[];
  v_replaces UUID[];
  v_clash    RECORD;
  v_names    TEXT[];
  v_row      public.routine_assignments%ROWTYPE;
BEGIN
  IF v_company IS NULL OR public.auth_role() NOT IN ('hr_admin', 'company_admin') THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  v_today := public.company_today(v_company);
  v_start := COALESCE(p_starts_on, v_today);
  IF NOT EXISTS (SELECT 1 FROM public.routines WHERE id = p_routine_id AND company_id = v_company) THEN
    RAISE EXCEPTION 'routine_not_found' USING ERRCODE = 'P0002';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.routines WHERE id = p_routine_id AND status = 'published') THEN
    RAISE EXCEPTION 'routine_not_published' USING ERRCODE = '22023';
  END IF;
  IF p_team_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.teams WHERE id = p_team_id AND company_id = v_company) THEN
    RAISE EXCEPTION 'team_not_found' USING ERRCODE = 'P0002';
  END IF;
  IF p_people IS NOT NULL THEN
    IF p_team_id IS NOT NULL THEN RAISE EXCEPTION 'team_or_people' USING ERRCODE = '22023'; END IF;
    v_people := public.routine_people_normalize(v_company, p_people);
  END IF;
  IF p_replaces IS NOT NULL AND cardinality(p_replaces) > 0 THEN
    IF v_people IS NULL THEN RAISE EXCEPTION 'replaces_needs_people' USING ERRCODE = '22023'; END IF;
    v_replaces := public.routine_replaces_normalize(v_company, p_routine_id, p_replaces);
  END IF;
  IF v_start < v_today THEN RAISE EXCEPTION 'starts_in_the_past' USING ERRCODE = '22023'; END IF;
  IF p_ends_on IS NOT NULL AND p_ends_on < v_start THEN RAISE EXCEPTION 'bad_dates' USING ERRCODE = '22023'; END IF;

  SELECT a.starts_on, a.ends_on, a.person_emails INTO v_clash
    FROM public.routine_assignments a
   WHERE a.routine_id = p_routine_id AND a.active
     AND CASE WHEN v_people IS NULL
                THEN a.person_emails IS NULL AND a.team_id IS NOT DISTINCT FROM p_team_id
              ELSE a.person_emails && v_people END
     AND a.starts_on <= COALESCE(p_ends_on, 'infinity'::date)
     AND COALESCE(a.ends_on, 'infinity'::date) >= v_start
   ORDER BY a.starts_on LIMIT 1;
  IF FOUND THEN
    IF v_people IS NOT NULL THEN
      v_names := ARRAY(
        SELECT COALESCE(nullif(btrim(pr.display_name), ''), nullif(btrim(inv.display_name), ''), e)
          FROM unnest(v_people) e
          LEFT JOIN LATERAL (SELECT p.display_name FROM auth.users u JOIN public.profiles p ON p.id = u.id
                              WHERE lower(u.email) = e AND p.company_id = v_company AND p.deleted_at IS NULL
                              LIMIT 1) pr ON true
          LEFT JOIN LATERAL (SELECT i.display_name FROM public.pending_company_associations i
                              WHERE i.company_id = v_company AND lower(i.email) = e
                              ORDER BY i.created_at DESC LIMIT 1) inv ON true
         WHERE EXISTS (SELECT 1 FROM public.routine_assignments a
                        WHERE a.routine_id = p_routine_id AND a.active AND e = ANY (a.person_emails)
                          AND a.starts_on <= COALESCE(p_ends_on, 'infinity'::date)
                          AND COALESCE(a.ends_on, 'infinity'::date) >= v_start)
         ORDER BY 1);
    END IF;
    RAISE EXCEPTION 'already_assigned' USING ERRCODE = '23P01',
      DETAIL = jsonb_build_object('names', to_jsonb(v_names), 'starts_on', v_clash.starts_on,
                                  'ends_on', v_clash.ends_on)::text;
  END IF;

  INSERT INTO public.routine_assignments (routine_id, company_id, team_id, person_emails, replaces_routine_ids,
                                          starts_on, ends_on, created_by)
  VALUES (p_routine_id, v_company, p_team_id, v_people, v_replaces, v_start, p_ends_on, auth.uid())
  RETURNING * INTO v_row;
  INSERT INTO public.audit_log (actor_email, actor_id, action, target, target_id, severity, details)
  VALUES (COALESCE(auth.jwt() ->> 'email', 'system'), auth.uid(), 'routine.assigned', 'routine',
          p_routine_id, 'info', jsonb_build_object('team_id', p_team_id, 'people', cardinality(v_people),
                                                   'replaces', to_jsonb(v_replaces),
                                                   'starts_on', v_start, 'ends_on', p_ends_on));
  RETURN v_row;
END;
$$;

-- Same list as before plus `replaces`: [{id, title_en, title_ar}] for by-name routines.
CREATE OR REPLACE FUNCTION public.hr_routine_assignments()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_company UUID := public.auth_company_id();
  v_today   DATE;
  v_out     JSONB;
BEGIN
  IF v_company IS NULL OR public.auth_role() NOT IN ('hr_admin', 'company_admin', 'manager') THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  v_today := public.company_today(v_company);
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', a.id, 'routine_id', a.routine_id, 'routine_title_en', r.title_en, 'routine_title_ar', r.title_ar,
           'routine_status', r.status, 'team_id', a.team_id, 'team_name', t.name,
           'people', CASE WHEN a.person_emails IS NOT NULL THEN (
               SELECT jsonb_agg(jsonb_build_object('email', e, 'name', COALESCE(pr.display_name, inv.display_name),
                                                   'joined', pr.id IS NOT NULL)
                                ORDER BY lower(COALESCE(pr.display_name, inv.display_name, e)))
                 FROM unnest(a.person_emails) e
                 LEFT JOIN LATERAL (SELECT p.id, p.display_name FROM auth.users u
                                      JOIN public.profiles p ON p.id = u.id
                                     WHERE lower(u.email) = e AND p.company_id = v_company AND p.deleted_at IS NULL
                                     LIMIT 1) pr ON true
                 LEFT JOIN LATERAL (SELECT i.display_name FROM public.pending_company_associations i
                                     WHERE i.company_id = v_company AND lower(i.email) = e
                                     ORDER BY i.created_at DESC LIMIT 1) inv ON true) END,
           'replaces', CASE WHEN a.replaces_routine_ids IS NOT NULL THEN (
               SELECT jsonb_agg(jsonb_build_object('id', rr.id, 'title_en', rr.title_en, 'title_ar', rr.title_ar)
                                ORDER BY lower(rr.title_en))
                 FROM public.routines rr WHERE rr.id = ANY (a.replaces_routine_ids)) END,
           'starts_on', a.starts_on, 'ends_on', a.ends_on, 'active', a.active, 'created_at', a.created_at,
           'status', CASE WHEN NOT a.active THEN 'cancelled'
                          WHEN a.starts_on > v_today THEN 'upcoming'
                          WHEN a.ends_on IS NOT NULL AND a.ends_on < v_today THEN 'ended'
                          ELSE 'active' END)
         ORDER BY a.active DESC, a.starts_on DESC), '[]'::jsonb)
    INTO v_out
    FROM public.routine_assignments a
    JOIN public.routines r ON r.id = a.routine_id
    LEFT JOIN public.teams t ON t.id = a.team_id
   WHERE a.company_id = v_company;
  RETURN v_out;
END;
$$;

-- hr_import_routine: copied from live; "Some people" can also say which shared routines it replaces.
CREATE OR REPLACE FUNCTION public.hr_import_routine(p_routine jsonb, p_rows jsonb, p_dry_run boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_company   UUID := public.auth_company_id();
  v_title     TEXT := public.jtxt(p_routine, 'title_en');
  v_workdays  SMALLINT[] := '{0,1,2,3,4}';
  v_routine   UUID;
  v_problems  JSONB := '[]'::jsonb;
  v_warnings  JSONB := '[]'::jsonb;
  v_new_names JSONB := '[]'::jsonb;
  v_items     INT := 0;
  v_matched   INT := 0;
  v_created   INT := 0;
  v_idx       INT := 0;
  v_assign    UUID;
  r           JSONB;
  v_rowno     INT;
  v_name      TEXT;
  v_raw       TEXT;
  v_at        TIME;
  v_wd        SMALLINT;
  v_yt        TEXT;
  v_vpath     TEXT;
  v_vmime     TEXT;
  v_mtype     TEXT;
  v_areas     TEXT[];
  v_ex        UUID;
  v_ex_media  TEXT;
  v_ex_owner  UUID;
  v_today     DATE;
  v_start     DATE;
  v_team      UUID;
  v_people    TEXT[];
  v_replaces  UUID[];
  v_summary   JSONB;
BEGIN
  IF v_company IS NULL OR public.auth_role() NOT IN ('hr_admin', 'company_admin') THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  IF v_title IS NULL THEN RAISE EXCEPTION 'title_required' USING ERRCODE = '22023'; END IF;
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' THEN RAISE EXCEPTION 'invalid_input' USING ERRCODE = '22023'; END IF;
  IF jsonb_array_length(p_rows) > 100 THEN RAISE EXCEPTION 'too_many_items' USING ERRCODE = '22023'; END IF;
  IF jsonb_typeof(p_routine -> 'workdays') = 'array' THEN
    v_workdays := ARRAY(SELECT DISTINCT x::smallint FROM jsonb_array_elements_text(p_routine -> 'workdays') x ORDER BY 1);
    IF cardinality(v_workdays) = 0 OR NOT v_workdays <@ '{0,1,2,3,4,5,6}'::smallint[] THEN
      RAISE EXCEPTION 'bad_workdays' USING ERRCODE = '22023';
    END IF;
  END IF;
  v_today := public.company_today(v_company);
  v_team := nullif(p_routine ->> 'team_id', '')::uuid;
  v_start := COALESCE(nullif(p_routine ->> 'starts_on', '')::date, v_today);
  IF jsonb_typeof(p_routine -> 'people') = 'array' AND jsonb_array_length(p_routine -> 'people') > 0 THEN
    IF v_team IS NOT NULL THEN RAISE EXCEPTION 'team_or_people' USING ERRCODE = '22023'; END IF;
    v_people := public.routine_people_normalize(v_company,
                  ARRAY(SELECT jsonb_array_elements_text(p_routine -> 'people')));
  END IF;
  IF jsonb_typeof(p_routine -> 'replaces') = 'array' AND jsonb_array_length(p_routine -> 'replaces') > 0 THEN
    IF v_people IS NULL THEN RAISE EXCEPTION 'replaces_needs_people' USING ERRCODE = '22023'; END IF;
    v_replaces := public.routine_replaces_normalize(v_company, NULL,
                    ARRAY(SELECT jsonb_array_elements_text(p_routine -> 'replaces'))::uuid[]);
  END IF;

  BEGIN
    INSERT INTO public.routines (company_id, title_en, title_ar, note_en, note_ar, workdays, day_titles, created_by)
    VALUES (v_company, v_title, public.jtxt(p_routine, 'title_ar'), public.jtxt(p_routine, 'note_en'),
            public.jtxt(p_routine, 'note_ar'), v_workdays,
            CASE WHEN jsonb_typeof(p_routine -> 'day_titles') = 'object' THEN p_routine -> 'day_titles' ELSE '{}'::jsonb END,
            auth.uid())
    RETURNING id INTO v_routine;

    FOR r IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
      v_idx := v_idx + 1;
      v_rowno := CASE WHEN (r ->> 'row') ~ '^\d{1,6}$' THEN (r ->> 'row')::int ELSE v_idx END;
      v_name := public.jtxt(r, 'exercise');
      IF v_name IS NULL THEN
        v_problems := v_problems || jsonb_build_object('row', v_rowno, 'reason', 'missing_exercise');
        CONTINUE;
      END IF;
      IF length(v_name) > 120 THEN
        v_problems := v_problems || jsonb_build_object('row', v_rowno, 'reason', 'name_too_long');
        CONTINUE;
      END IF;

      v_raw := public.jtxt(r, 'time');
      v_at := public.parse_clock(v_raw);
      IF v_raw IS NOT NULL AND v_at IS NULL THEN
        v_problems := v_problems || jsonb_build_object('row', v_rowno, 'reason', 'bad_time', 'value', v_raw);
        CONTINUE;
      END IF;

      v_raw := public.jtxt(r, 'weekday');
      v_wd := public.parse_weekday(v_raw);
      IF v_wd = -1 THEN
        v_problems := v_problems || jsonb_build_object('row', v_rowno, 'reason', 'bad_weekday', 'value', v_raw);
        CONTINUE;
      END IF;
      IF v_wd IS NOT NULL AND NOT (v_wd = ANY (v_workdays)) THEN
        v_problems := v_problems || jsonb_build_object('row', v_rowno, 'reason', 'weekday_not_workday', 'value', v_raw);
        CONTINUE;
      END IF;

      v_raw := public.jtxt(r, 'youtube');
      v_yt := public.parse_youtube_id(v_raw);
      IF v_raw IS NOT NULL AND v_yt IS NULL THEN
        v_warnings := v_warnings || jsonb_build_object('row', v_rowno, 'reason', 'bad_youtube', 'value', v_raw);
      END IF;

      v_vpath := public.jtxt(r, 'video_path');
      v_vmime := CASE lower(substring(COALESCE(v_vpath, '') FROM '\.([A-Za-z0-9]+)$'))
                   WHEN 'mp4' THEN 'video/mp4' WHEN 'mov' THEN 'video/quicktime'
                   WHEN 'png' THEN 'image/png' WHEN 'jpg' THEN 'image/jpeg' WHEN 'jpeg' THEN 'image/jpeg' END;
      IF v_vpath IS NOT NULL AND (split_part(v_vpath, '/', 1) <> v_company::text OR v_vpath ~ '\.\.'
                                  OR length(v_vpath) > 300 OR v_vmime IS NULL) THEN
        v_warnings := v_warnings || jsonb_build_object('row', v_rowno, 'reason', 'bad_video_path', 'value', v_vpath);
        v_vpath := NULL;
      END IF;
      v_mtype := CASE WHEN v_vpath IS NOT NULL THEN split_part(v_vmime, '/', 1)
                      WHEN v_yt IS NOT NULL THEN 'youtube' END;

      IF jsonb_typeof(r -> 'body_areas') = 'array' THEN
        v_areas := ARRAY(SELECT DISTINCT lower(btrim(x)) FROM jsonb_array_elements_text(r -> 'body_areas') x WHERE btrim(x) <> '');
      ELSE
        v_areas := ARRAY(SELECT DISTINCT replace(lower(btrim(x)), ' ', '_')
                           FROM regexp_split_to_table(COALESCE(r ->> 'body_areas', ''), '[,;،/]') x WHERE btrim(x) <> '');
      END IF;
      IF NOT v_areas <@ public.exercise_body_areas() THEN
        v_warnings := v_warnings || jsonb_build_object('row', v_rowno, 'reason', 'unknown_body_area',
                        'value', array_to_string(ARRAY(SELECT unnest(v_areas) EXCEPT SELECT unnest(public.exercise_body_areas())), ', '));
        v_areas := ARRAY(SELECT unnest(v_areas) INTERSECT SELECT unnest(public.exercise_body_areas()));
      END IF;

      v_ex := NULL;
      SELECT e.id, e.media_type, e.company_id INTO v_ex, v_ex_media, v_ex_owner
        FROM public.exercises e
       WHERE lower(btrim(e.name_en)) = lower(v_name)
         AND ((e.company_id = v_company AND e.status <> 'archived') OR (e.company_id IS NULL AND e.status = 'published'))
       ORDER BY (e.company_id IS NULL), e.created_at
       LIMIT 1;
      IF v_ex IS NULL THEN
        INSERT INTO public.exercises (company_id, name_en, name_ar, how_en, how_ar, body_areas,
                                      default_sets_reps, default_sets_reps_ar, media_type, media_bucket,
                                      media_path, media_mime, media_youtube_id, created_by)
        VALUES (v_company, v_name, public.jtxt(r, 'exercise_ar'), public.jtxt(r, 'how_en'), public.jtxt(r, 'how_ar'),
                COALESCE(v_areas, '{}'), public.jtxt(r, 'sets_reps'), public.jtxt(r, 'sets_reps_ar'),
                v_mtype,
                CASE WHEN v_vpath IS NOT NULL THEN 'company-media' END, v_vpath,
                CASE WHEN v_vpath IS NOT NULL THEN v_vmime END,
                CASE WHEN v_mtype = 'youtube' THEN v_yt END, auth.uid())
        RETURNING id INTO v_ex;
        v_created := v_created + 1;
        v_new_names := v_new_names || to_jsonb(v_name);
      ELSE
        v_matched := v_matched + 1;
        -- Fill in a video on our own exercise that has none yet.
        IF v_mtype IS NOT NULL AND v_ex_media IS NULL AND v_ex_owner = v_company THEN
          UPDATE public.exercises SET
            media_type = v_mtype,
            media_bucket = CASE WHEN v_vpath IS NOT NULL THEN 'company-media' END,
            media_path = v_vpath,
            media_mime = CASE WHEN v_vpath IS NOT NULL THEN v_vmime END,
            media_youtube_id = CASE WHEN v_mtype = 'youtube' THEN v_yt END,
            updated_at = now()
          WHERE id = v_ex;
        END IF;
      END IF;

      INSERT INTO public.routine_items (routine_id, exercise_id, weekday, at_time, sets_reps, sets_reps_ar,
                                        note_en, note_ar, sort_order)
      VALUES (v_routine, v_ex, v_wd, v_at, public.jtxt(r, 'sets_reps'), public.jtxt(r, 'sets_reps_ar'),
              public.jtxt(r, 'note_en'), public.jtxt(r, 'note_ar'), v_idx);
      v_items := v_items + 1;
    END LOOP;

    IF COALESCE((p_routine ->> 'assign')::boolean, false) AND v_items > 0 THEN
      IF v_start < v_today THEN RAISE EXCEPTION 'starts_in_the_past' USING ERRCODE = '22023'; END IF;
      INSERT INTO public.routine_assignments (routine_id, company_id, team_id, person_emails, replaces_routine_ids,
                                              starts_on, created_by)
      VALUES (v_routine, v_company, v_team, v_people, v_replaces, v_start, auth.uid())
      RETURNING id INTO v_assign;
    END IF;

    -- saved: false for a preview, and when no row could be imported (nothing
    -- is kept then, not even an empty routine).
    v_summary := jsonb_build_object(
      'dry_run', COALESCE(p_dry_run, false),
      'saved', NOT COALESCE(p_dry_run, false) AND v_items > 0,
      'routine_id', CASE WHEN COALESCE(p_dry_run, false) OR v_items = 0 THEN NULL ELSE v_routine END,
      'assignment_id', CASE WHEN COALESCE(p_dry_run, false) OR v_items = 0 THEN NULL ELSE v_assign END,
      'rows', jsonb_array_length(p_rows), 'items', v_items,
      'exercises_matched', v_matched, 'exercises_created', v_created, 'new_exercises', v_new_names,
      'problems', v_problems, 'warnings', v_warnings);

    IF COALESCE(p_dry_run, false) OR v_items = 0 THEN
      RAISE EXCEPTION 'wellness_dry_run_rollback';
    END IF;
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'wellness_dry_run_rollback' THEN RAISE; END IF;
  END;

  RETURN v_summary;
END;
$function$;


REVOKE EXECUTE ON FUNCTION public.routine_replaces_normalize(UUID, UUID, UUID[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.routine_replaces_normalize(UUID, UUID, UUID[]) TO service_role;

REVOKE EXECUTE ON FUNCTION public.hr_assign_routine(UUID, UUID, DATE, DATE, TEXT[], UUID[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.hr_assign_routine(UUID, UUID, DATE, DATE, TEXT[], UUID[]) TO authenticated, service_role;

COMMIT;
NOTIFY pgrst, 'reload schema';

-- Done if this returns one row with all three = true.
SELECT
  EXISTS (SELECT 1 FROM information_schema.columns
           WHERE table_schema = 'public' AND table_name = 'routine_assignments'
             AND column_name = 'replaces_routine_ids')                                         AS replaces_column,
  to_regprocedure('public.hr_assign_routine(uuid, uuid, date, date, text[], uuid[])') IS NOT NULL AS assign_ready,
  to_regprocedure('public.routine_replaces_normalize(uuid, uuid, uuid[])') IS NOT NULL         AS helper_ready;
