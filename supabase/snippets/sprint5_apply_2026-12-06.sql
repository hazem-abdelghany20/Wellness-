-- Wellness+ sprint 5 — paste ONCE into the Supabase SQL editor (project ewfqkhfoodijhxaqiome), then Run.
-- NEW empty query tab, nothing highlighted; confirm the "destructive operations" warning (it replaces functions).
-- Contains 20261206000001_assign_routine_to_people.sql: HR can give a routine to named people (by email,
-- joined or only invited). A person's own routine replaces the team / everyone routine for that person.
-- Also my_reminder_schedule: what the phone app schedules as its own routine reminders.
-- One transaction: if anything fails, nothing changes. Safe to run again.

BEGIN;

-- Stop if a function this file re-creates was changed on the database after the
-- file was built (it carries copies of them) — rebuild the file instead.
DO $$
DECLARE
  v_expected JSONB := '{
    "check_routine_item": "90246bc434719c20f817dbe6f07f3035",
    "due_routine_reminders": "ff3ef0085d8fcd12e9e1806a602fb1b7",
    "habit_challenge_state": "6d451e9da7503c43d7898cb32fd86f68",
    "hr_import_routine": "c8161741d7144918ad2bb46d50cb45ad",
    "hr_participation_overview": "cb737798d094f969db3bb6364e0a1ac5",
    "hr_routine_report": "4bd3f9613351c65f399d7f71fd359aa6",
    "log_habit": "e427033b55f0c4a2189a3a0f892a0e27",
    "my_habit_challenge": "0c30ce107dcbac4b3c1f6d6bb8f3dd0b",
    "my_habit_challenges": "0a26b7a73df1074173f5db00b93ca532",
    "my_routine_week": "a10e853c306efa3de9cad9039b5ab784",
    "my_today": "43556a3c8324df819b797dd62004c384",
    "recognition_board": "e959c9fbedb7ddb7136ee2778d51fcc1",
    "refresh_routine_day": "7bb2aba3010da2726cbce06233b562f9",
    "sync_routine_challenges": "f2c45369cefebee560544f5580e824ca"
  }'::jsonb;
  v_changed TEXT[];
BEGIN
  IF to_regclass('public.routine_assignments') IS NULL THEN
    RAISE EXCEPTION 'Stopped, nothing changed. Routines (sprint 2) are not on this database.';
  END IF;
  -- Already applied once: the person layer exists, re-running is fine.
  IF to_regprocedure('public.routine_assignments_for(uuid, uuid, date, uuid)') IS NOT NULL THEN RETURN; END IF;
  SELECT array_agg(k.key ORDER BY k.key) INTO v_changed
    FROM jsonb_each_text(v_expected) k
   WHERE NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                      WHERE n.nspname = 'public' AND p.proname = k.key
                        AND md5(pg_get_functiondef(p.oid)) = k.value);
  IF cardinality(v_changed) > 0 THEN
    RAISE EXCEPTION 'Stopped, nothing changed. Changed since this file was built: %', array_to_string(v_changed, ', ');
  END IF;
END $$;

-- Assign a routine to named people (Farah @ UEG, 2026-12-06).
--
-- A routine can now go to: everyone, one team, or a list of people. People are
-- stored by email, so HR can pick someone who was invited but has not joined
-- yet; the routine shows up the day they join.
--
-- Who sees what, per person and per day (most specific wins):
--   1. routines assigned to them by name  → only these
--   2. otherwise routines for their team  → only these
--   3. otherwise routines for everyone
--
-- The 3-argument resolvers stay as thin wrappers (no person layer) so nothing
-- that still calls them breaks; every caller is moved to the 4-argument form.

ALTER TABLE public.routine_assignments ADD COLUMN IF NOT EXISTS person_emails TEXT[];
ALTER TABLE public.routine_assignments DROP CONSTRAINT IF EXISTS routine_assignments_people_ck;
ALTER TABLE public.routine_assignments ADD CONSTRAINT routine_assignments_people_ck
  CHECK (person_emails IS NULL OR (team_id IS NULL AND cardinality(person_emails) > 0));
COMMENT ON COLUMN public.routine_assignments.person_emails IS
  'Lower-case emails of the people this routine is assigned to by name. NULL = everyone or a team.';

-- Clean, check and de-duplicate the emails HR picked. Each must belong to the
-- company: a member, or someone with an invite.
CREATE OR REPLACE FUNCTION public.routine_people_normalize(p_company_id UUID, p_people TEXT[])
RETURNS TEXT[]
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_out TEXT[];
  v_bad TEXT[];
BEGIN
  v_out := ARRAY(SELECT DISTINCT lower(btrim(x)) FROM unnest(COALESCE(p_people, '{}'::text[])) x
                  WHERE nullif(btrim(x), '') IS NOT NULL ORDER BY 1);
  IF cardinality(v_out) = 0 THEN RAISE EXCEPTION 'people_required' USING ERRCODE = '22023'; END IF;
  IF cardinality(v_out) > 1000 THEN RAISE EXCEPTION 'too_many_people' USING ERRCODE = '22023'; END IF;
  v_bad := ARRAY(SELECT e FROM unnest(v_out) e
                  WHERE NOT EXISTS (SELECT 1 FROM auth.users u JOIN public.profiles p ON p.id = u.id
                                     WHERE lower(u.email) = e AND p.company_id = p_company_id
                                       AND p.deleted_at IS NULL)
                    AND NOT EXISTS (SELECT 1 FROM public.pending_company_associations i
                                     WHERE i.company_id = p_company_id AND lower(i.email) = e));
  IF cardinality(v_bad) > 0 THEN
    RAISE EXCEPTION 'person_not_in_company' USING ERRCODE = 'P0002', DETAIL = array_to_string(v_bad, ', ');
  END IF;
  RETURN v_out;
END;
$$;

-- The user's id when any live person-routine in the company names them, else
-- NULL. Reports group people by (team, this key): people without a person
-- routine still share one group per team, so reports stay as fast as before.
CREATE OR REPLACE FUNCTION public.routine_person_key(p_company_id UUID, p_user_id UUID)
RETURNS UUID
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT p_user_id
   WHERE EXISTS (SELECT 1 FROM public.routine_assignments ra
                   JOIN auth.users u ON u.id = p_user_id
                  WHERE ra.company_id = p_company_id AND ra.active
                    AND ra.person_emails IS NOT NULL
                    AND lower(u.email) = ANY (ra.person_emails));
$$;

CREATE OR REPLACE FUNCTION public.routine_assignments_for(p_company_id UUID, p_team_id UUID, p_day DATE, p_user_id UUID)
RETURNS TABLE (assignment_id UUID, routine_id UUID, team_id UUID)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH me AS (
    SELECT lower(u.email) AS email FROM auth.users u WHERE u.id = p_user_id
  ), a AS (
    SELECT ra.id, ra.routine_id, ra.team_id, ra.created_at,
           CASE WHEN ra.person_emails IS NOT NULL THEN 2 WHEN ra.team_id IS NOT NULL THEN 1 ELSE 0 END AS lvl
      FROM public.routine_assignments ra
      JOIN public.routines r ON r.id = ra.routine_id AND r.status = 'published'
     WHERE ra.company_id = p_company_id AND ra.active AND ra.starts_on <= p_day
       AND (ra.ends_on IS NULL OR ra.ends_on >= p_day)
       AND CASE WHEN ra.person_emails IS NOT NULL
                  THEN EXISTS (SELECT 1 FROM me WHERE me.email = ANY (ra.person_emails))
                WHEN ra.team_id IS NOT NULL THEN ra.team_id = p_team_id
                ELSE true END
  ), pick AS (
    SELECT a.* FROM a WHERE a.lvl = (SELECT max(x.lvl) FROM a x)
  )
  SELECT DISTINCT ON (pick.routine_id) pick.id, pick.routine_id, pick.team_id
    FROM pick ORDER BY pick.routine_id, pick.created_at;
$$;

CREATE OR REPLACE FUNCTION public.routine_assignments_for(p_company_id UUID, p_team_id UUID, p_day DATE)
RETURNS TABLE (assignment_id UUID, routine_id UUID, team_id UUID)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT * FROM public.routine_assignments_for(p_company_id, p_team_id, p_day, NULL::uuid);
$$;

CREATE OR REPLACE FUNCTION public.routine_due_items(p_company_id UUID, p_team_id UUID, p_day DATE, p_user_id UUID)
RETURNS TABLE (item_id UUID, routine_id UUID, assignment_id UUID)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT i.id, i.routine_id, a.assignment_id
    FROM public.routine_assignments_for(p_company_id, p_team_id, p_day, p_user_id) a
    JOIN public.routines r ON r.id = a.routine_id
    JOIN public.routine_items i ON i.routine_id = r.id
   WHERE EXTRACT(DOW FROM p_day)::smallint = ANY (r.workdays)
     AND (i.weekday IS NULL OR i.weekday = EXTRACT(DOW FROM p_day)::int)
     AND i.created_at < (SELECT (p_day + 1)::timestamp AT TIME ZONE public.company_tz(p_company_id))
     AND (i.hidden_at IS NULL
          OR i.hidden_at >= (SELECT (p_day + 1)::timestamp AT TIME ZONE public.company_tz(p_company_id)));
$$;

CREATE OR REPLACE FUNCTION public.routine_due_items(p_company_id UUID, p_team_id UUID, p_day DATE)
RETURNS TABLE (item_id UUID, routine_id UUID, assignment_id UUID)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT * FROM public.routine_due_items(p_company_id, p_team_id, p_day, NULL::uuid);
$$;

CREATE OR REPLACE FUNCTION public.default_habit_paused(p_company_id UUID, p_team_id UUID, p_day DATE, p_user_id UUID)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.routine_assignments_for(p_company_id, p_team_id, p_day, p_user_id));
$$;

CREATE OR REPLACE FUNCTION public.default_habit_paused(p_company_id UUID, p_team_id UUID, p_day DATE)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT public.default_habit_paused(p_company_id, p_team_id, p_day, NULL::uuid);
$$;

-- hr_assign_routine gains p_people (emails). Dropped and re-created because the
-- argument list changes; the old 4 named arguments still work as before.
DROP FUNCTION IF EXISTS public.hr_assign_routine(UUID, UUID, DATE, DATE);
CREATE OR REPLACE FUNCTION public.hr_assign_routine(p_routine_id UUID, p_team_id UUID DEFAULT NULL,
                                                    p_starts_on DATE DEFAULT NULL, p_ends_on DATE DEFAULT NULL,
                                                    p_people TEXT[] DEFAULT NULL)
RETURNS public.routine_assignments
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_company UUID := public.auth_company_id();
  v_today   DATE;
  v_start   DATE;
  v_people  TEXT[];
  v_row     public.routine_assignments%ROWTYPE;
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
  IF v_start < v_today THEN RAISE EXCEPTION 'starts_in_the_past' USING ERRCODE = '22023'; END IF;
  IF p_ends_on IS NOT NULL AND p_ends_on < v_start THEN RAISE EXCEPTION 'bad_dates' USING ERRCODE = '22023'; END IF;
  IF EXISTS (SELECT 1 FROM public.routine_assignments a
              WHERE a.routine_id = p_routine_id AND a.active
                AND CASE WHEN v_people IS NULL
                           THEN a.person_emails IS NULL AND a.team_id IS NOT DISTINCT FROM p_team_id
                         ELSE a.person_emails && v_people END
                AND a.starts_on <= COALESCE(p_ends_on, 'infinity'::date)
                AND COALESCE(a.ends_on, 'infinity'::date) >= v_start) THEN
    RAISE EXCEPTION 'already_assigned' USING ERRCODE = '23P01';
  END IF;
  INSERT INTO public.routine_assignments (routine_id, company_id, team_id, person_emails, starts_on, ends_on, created_by)
  VALUES (p_routine_id, v_company, p_team_id, v_people, v_start, p_ends_on, auth.uid())
  RETURNING * INTO v_row;
  INSERT INTO public.audit_log (actor_email, actor_id, action, target, target_id, severity, details)
  VALUES (COALESCE(auth.jwt() ->> 'email', 'system'), auth.uid(), 'routine.assigned', 'routine',
          p_routine_id, 'info', jsonb_build_object('team_id', p_team_id, 'people', cardinality(v_people),
                                                   'starts_on', v_start, 'ends_on', p_ends_on));
  RETURN v_row;
END;
$$;

-- Same list as before plus `people`: [{email, name, joined}] for by-name routines.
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

-- Everyone HR can pick: members (joined) and invited people who have not joined.
CREATE OR REPLACE FUNCTION public.hr_assignable_people()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_company UUID := public.auth_company_id();
  v_out     JSONB;
BEGIN
  IF v_company IS NULL OR public.auth_role() NOT IN ('hr_admin', 'company_admin') THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  WITH joined AS (
    SELECT lower(u.email) AS email, p.display_name AS name, t.name AS team, true AS joined
      FROM public.profiles p
      JOIN auth.users u ON u.id = p.id
      LEFT JOIN public.teams t ON t.id = p.team_id
     WHERE p.company_id = v_company AND p.deleted_at IS NULL AND u.email IS NOT NULL
  ), invited AS (
    SELECT DISTINCT ON (lower(i.email)) lower(i.email) AS email, i.display_name AS name, t.name AS team, false AS joined
      FROM public.pending_company_associations i
      LEFT JOIN public.teams t ON t.id = i.team_id
     WHERE i.company_id = v_company
       AND NOT EXISTS (SELECT 1 FROM joined j WHERE j.email = lower(i.email))
     ORDER BY lower(i.email), i.created_at DESC
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object('email', x.email, 'name', x.name, 'team', x.team, 'joined', x.joined)
                            ORDER BY lower(COALESCE(x.name, x.email))), '[]'::jsonb)
    INTO v_out
    FROM (SELECT * FROM joined UNION ALL SELECT * FROM invited) x;
  RETURN v_out;
END;
$$;

-- Phone app (iOS / Android) reminders: the app schedules them on the phone
-- itself. This is the plan it schedules — my next p_days days of timed rows
-- (not muted, not ticked yet), as exact instants. Empty while my reminders
-- switch is off.
CREATE OR REPLACE FUNCTION public.my_reminder_schedule(p_days INT DEFAULT 7)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_uid     UUID := auth.uid();
  v_company UUID := public.auth_company_id();
  v_team    UUID;
  v_tz      TEXT;
  v_today   DATE;
  v_now     TIMESTAMPTZ := public.clock_now();
  v_on      BOOLEAN;
  v_muted   UUID[];
  v_out     JSONB;
BEGIN
  IF v_uid IS NULL OR v_company IS NULL THEN
    RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501';
  END IF;
  SELECT p.team_id INTO v_team FROM public.profiles p
   WHERE p.id = v_uid AND p.company_id = v_company AND p.deleted_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501'; END IF;
  SELECT pp.routine_reminders, pp.muted_item_ids INTO v_on, v_muted
    FROM public.profile_prefs pp WHERE pp.user_id = v_uid;
  v_tz    := public.company_tz(v_company);
  v_today := public.company_today(v_company);
  IF NOT COALESCE(v_on, false) THEN
    RETURN jsonb_build_object('enabled', false, 'timezone', v_tz, 'items', '[]'::jsonb);
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'item_id', x.item_id, 'day', x.day, 'at', x.at, 'at_time', to_char(x.at_time, 'HH24:MI'),
           'title_en', x.title_en, 'title_ar', x.title_ar,
           'sets_reps', x.sets_reps, 'sets_reps_ar', x.sets_reps_ar)
         ORDER BY x.at), '[]'::jsonb)
    INTO v_out
    FROM (
      SELECT d.item_id, cal.day, i.at_time,
             ((cal.day + i.at_time) AT TIME ZONE v_tz) AS at,
             COALESCE(nullif(btrim(i.title_en), ''), e.name_en) AS title_en,
             COALESCE(nullif(btrim(i.title_ar), ''), e.name_ar) AS title_ar,
             COALESCE(i.sets_reps, e.default_sets_reps) AS sets_reps,
             COALESCE(i.sets_reps_ar, e.default_sets_reps_ar) AS sets_reps_ar
        FROM (SELECT (v_today + k)::date AS day
                FROM generate_series(0, LEAST(GREATEST(COALESCE(p_days, 7), 1), 14) - 1) k) cal
       CROSS JOIN LATERAL public.routine_due_items(v_company, v_team, cal.day, v_uid) d
        JOIN public.routine_items i ON i.id = d.item_id
        LEFT JOIN public.exercises e ON e.id = i.exercise_id
       WHERE i.at_time IS NOT NULL
         AND NOT (d.item_id = ANY (COALESCE(v_muted, '{}'::uuid[])))
         AND NOT EXISTS (SELECT 1 FROM public.routine_checks c
                          WHERE c.user_id = v_uid AND c.item_id = d.item_id AND c.check_date = cal.day)
    ) x
   WHERE x.at > v_now;

  RETURN jsonb_build_object('enabled', true, 'timezone', v_tz, 'items', v_out);
END;
$$;

-- check_routine_item: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.check_routine_item(p_item_id uuid, p_checked boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid     UUID := auth.uid();
  v_company UUID := public.auth_company_id();
  v_team    UUID;
  v_today   DATE;
  v_item    public.routine_items%ROWTYPE;
  v_ex      public.exercises%ROWTYPE;
BEGIN
  IF v_uid IS NULL OR v_company IS NULL THEN
    RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501';
  END IF;
  SELECT p.team_id INTO v_team FROM public.profiles p
   WHERE p.id = v_uid AND p.company_id = v_company AND p.deleted_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501'; END IF;
  v_today := public.company_today(v_company);

  IF NOT EXISTS (SELECT 1 FROM public.routine_due_items(v_company, v_team, v_today, v_uid) d
                  WHERE d.item_id = p_item_id) THEN
    RAISE EXCEPTION 'item_not_due_today' USING ERRCODE = 'P0002';
  END IF;

  IF COALESCE(p_checked, true) THEN
    SELECT * INTO v_item FROM public.routine_items WHERE id = p_item_id;
    SELECT * INTO v_ex FROM public.exercises WHERE id = v_item.exercise_id;
    INSERT INTO public.routine_checks (company_id, user_id, routine_id, item_id, exercise_id,
                                       item_title, item_title_ar, check_date, checked_at)
    VALUES (v_company, v_uid, v_item.routine_id, v_item.id, v_item.exercise_id,
            COALESCE(nullif(btrim(v_item.title_en), ''), v_ex.name_en),
            COALESCE(nullif(btrim(v_item.title_ar), ''), v_ex.name_ar),
            v_today, public.clock_now())
    ON CONFLICT (user_id, item_id, check_date) DO NOTHING;
  ELSE
    DELETE FROM public.routine_checks
     WHERE user_id = v_uid AND item_id = p_item_id AND check_date = v_today;
  END IF;

  PERFORM public.refresh_routine_day(v_uid, v_today);
  PERFORM public.sync_routine_challenges(v_uid, v_today);
  RETURN public.my_today();
END;
$function$;

-- my_today: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.my_today()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid       UUID := auth.uid();
  v_company   UUID := public.auth_company_id();
  v_team      UUID;
  v_now       TIMESTAMP;
  v_today     DATE;
  v_time      TIME;
  v_reminders BOOLEAN;
  v_muted     UUID[];
  v_items     JSONB;
  v_routines  JSONB;
  v_total     INT;
  v_done      INT;
  v_next      UUID;
  v_streak    INT;
BEGIN
  IF v_uid IS NULL OR v_company IS NULL THEN
    RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501';
  END IF;
  SELECT p.team_id INTO v_team FROM public.profiles p WHERE p.id = v_uid;
  v_now := public.company_now(v_company);
  v_today := v_now::date;
  v_time := v_now::time;
  SELECT pp.routine_reminders, pp.muted_item_ids INTO v_reminders, v_muted
    FROM public.profile_prefs pp WHERE pp.user_id = v_uid;
  v_muted := COALESCE(v_muted, '{}');

  WITH it AS (
    SELECT i.id, i.routine_id, i.at_time, i.weekday, i.sort_order, i.note_en, i.note_ar,
           COALESCE(nullif(btrim(i.title_en), ''), e.name_en) AS title_en,
           COALESCE(nullif(btrim(i.title_ar), ''), e.name_ar, nullif(btrim(i.title_en), ''), e.name_en) AS title_ar,
           COALESCE(i.sets_reps, e.default_sets_reps) AS sets_reps,
           COALESCE(i.sets_reps_ar, e.default_sets_reps_ar, i.sets_reps, e.default_sets_reps) AS sets_reps_ar,
           c.checked_at,
           e.id AS ex_id,
           CASE WHEN e.id IS NULL THEN NULL
                ELSE to_jsonb(e) - ARRAY['created_by', 'copied_from', 'created_at', 'updated_at'] END AS ex
      FROM public.routine_due_items(v_company, v_team, v_today, v_uid) d
      JOIN public.routine_items i ON i.id = d.item_id
      LEFT JOIN public.exercises e ON e.id = i.exercise_id
      LEFT JOIN public.routine_checks c
        ON c.item_id = i.id AND c.user_id = v_uid AND c.check_date = v_today
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id',           it.id,
           'routine_id',   it.routine_id,
           'at_time',      to_char(it.at_time, 'HH24:MI'),
           'weekday',      it.weekday,
           'title_en',     it.title_en,
           'title_ar',     it.title_ar,
           'sets_reps',    it.sets_reps,
           'sets_reps_ar', it.sets_reps_ar,
           'note_en',      it.note_en,
           'note_ar',      it.note_ar,
           'checked',      it.checked_at IS NOT NULL,
           'checked_at',   it.checked_at,
           'is_past',      it.at_time IS NOT NULL AND it.at_time <= v_time,
           'muted',        it.id = ANY (v_muted),
           'exercise',     it.ex)
         ORDER BY it.at_time NULLS LAST, it.sort_order, it.title_en), '[]'::jsonb),
         count(*)::int,
         count(it.checked_at)::int
    INTO v_items, v_total, v_done
    FROM it;

  -- Next up: the soonest unticked item still ahead, then untimed ones, then
  -- the earliest one already past.
  SELECT i.id INTO v_next
    FROM public.routine_due_items(v_company, v_team, v_today, v_uid) d
    JOIN public.routine_items i ON i.id = d.item_id
   WHERE NOT EXISTS (SELECT 1 FROM public.routine_checks c
                      WHERE c.item_id = i.id AND c.user_id = v_uid AND c.check_date = v_today)
   ORDER BY CASE WHEN i.at_time >= v_time THEN 0 WHEN i.at_time IS NULL THEN 1 ELSE 2 END,
            i.at_time, i.sort_order
   LIMIT 1;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id',                 r.id,
           'title_en',           r.title_en,
           'title_ar',           r.title_ar,
           'note_en',            r.note_en,
           'note_ar',            r.note_ar,
           'day_title',          r.day_titles -> (EXTRACT(DOW FROM v_today)::int)::text,
           'source_file_bucket', r.source_file_bucket,
           'source_file_path',   r.source_file_path,
           'source_file_mime',   r.source_file_mime,
           'assignment_id',      a.assignment_id,
           'team_id',            a.team_id)
         ORDER BY r.title_en), '[]'::jsonb)
    INTO v_routines
    FROM public.routine_assignments_for(v_company, v_team, v_today, v_uid) a
    JOIN public.routines r ON r.id = a.routine_id;

  SELECT s.streak INTO v_streak FROM public.routine_streaks(v_company, v_today, v_uid) s;

  RETURN jsonb_build_object(
    'date',         v_today,
    'weekday',      EXTRACT(DOW FROM v_today)::int,
    'now',          to_char(v_now, 'HH24:MI'),
    'timezone',     public.company_tz(v_company),
    'is_workday',   EXTRACT(DOW FROM v_today)::int < 5,
    'assigned',     jsonb_array_length(v_routines) > 0,
    'routines',     v_routines,
    'items',        v_items,
    'progress',     jsonb_build_object(
                      'done',     v_done,
                      'total',    v_total,
                      'pct',      CASE WHEN v_total > 0 THEN round(100.0 * v_done / v_total) END,
                      'all_done', v_total > 0 AND v_done >= v_total,
                      'points',   LEAST(20, 2 * v_done)
                                  + CASE WHEN v_total > 0 AND v_done >= v_total THEN 10 ELSE 0 END),
    'next_item_id', v_next,
    'streak',       COALESCE(v_streak, 0),
    'reminders',    jsonb_build_object('enabled', COALESCE(v_reminders, false),
                                       'muted_item_ids', to_jsonb(v_muted))
  );
END;
$function$;

-- my_routine_week: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.my_routine_week(p_week_start date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid      UUID := auth.uid();
  v_company  UUID := public.auth_company_id();
  v_team     UUID;
  v_today    DATE;
  v_week     DATE;
  v_days     JSONB;
  v_routines JSONB;
  v_totals   JSONB;
BEGIN
  IF v_uid IS NULL OR v_company IS NULL THEN
    RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501';
  END IF;
  SELECT p.team_id INTO v_team FROM public.profiles p WHERE p.id = v_uid;
  v_today := public.company_today(v_company);
  v_week := COALESCE(p_week_start, v_today);
  v_week := v_week - EXTRACT(DOW FROM v_week)::int;

  WITH cal AS (
    SELECT (v_week + g)::date AS day FROM generate_series(0, 4) g
  ), due AS (
    SELECT cal.day, d.item_id FROM cal
     CROSS JOIN LATERAL public.routine_due_items(v_company, v_team, cal.day, v_uid) d
  ), it AS (
    SELECT due.day, i.id, i.routine_id, i.at_time, i.sort_order, i.exercise_id, i.note_en, i.note_ar,
           COALESCE(nullif(btrim(i.title_en), ''), e.name_en) AS title_en,
           COALESCE(nullif(btrim(i.title_ar), ''), e.name_ar, nullif(btrim(i.title_en), ''), e.name_en) AS title_ar,
           COALESCE(i.sets_reps, e.default_sets_reps) AS sets_reps,
           COALESCE(i.sets_reps_ar, e.default_sets_reps_ar, i.sets_reps, e.default_sets_reps) AS sets_reps_ar,
           c.id IS NOT NULL AS checked,
           CASE WHEN e.id IS NULL THEN NULL
                ELSE to_jsonb(e) - ARRAY['created_by', 'copied_from', 'created_at', 'updated_at'] END AS ex
      FROM due
      JOIN public.routine_items i ON i.id = due.item_id
      LEFT JOIN public.exercises e ON e.id = i.exercise_id
      LEFT JOIN public.routine_checks c
        ON c.item_id = i.id AND c.user_id = v_uid AND c.check_date = due.day
  )
  SELECT jsonb_agg(jsonb_build_object(
           'date',      cal.day,
           'weekday',   EXTRACT(DOW FROM cal.day)::int,
           'is_today',  cal.day = v_today,
           'is_past',   cal.day < v_today,
           'is_future', cal.day > v_today,
           'due',       (SELECT count(*) FROM it WHERE it.day = cal.day),
           'done',      (SELECT count(*) FROM it WHERE it.day = cal.day AND it.checked),
           'all_done',  (SELECT count(*) > 0 AND bool_and(it.checked) FROM it WHERE it.day = cal.day),
           'day_title', (SELECT r.day_titles -> (EXTRACT(DOW FROM cal.day)::int)::text
                           FROM public.routine_assignments_for(v_company, v_team, cal.day, v_uid) a
                           JOIN public.routines r ON r.id = a.routine_id
                          WHERE r.day_titles ? (EXTRACT(DOW FROM cal.day)::int)::text
                          ORDER BY r.title_en LIMIT 1),
           'items',     (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                                  'id',           it.id,
                                  'routine_id',   it.routine_id,
                                  'exercise_id',  it.exercise_id,
                                  'at_time',      to_char(it.at_time, 'HH24:MI'),
                                  'title_en',     it.title_en,
                                  'title_ar',     it.title_ar,
                                  'sets_reps',    it.sets_reps,
                                  'sets_reps_ar', it.sets_reps_ar,
                                  'note_en',      it.note_en,
                                  'note_ar',      it.note_ar,
                                  'checked',      it.checked,
                                  'exercise',     it.ex)
                                ORDER BY it.at_time NULLS LAST, it.sort_order, it.title_en), '[]'::jsonb)
                           FROM it WHERE it.day = cal.day))
         ORDER BY cal.day),
         jsonb_build_object(
           'due',           (SELECT count(*) FROM it),
           'done',          (SELECT count(*) FROM it WHERE it.checked),
           'all_done_days', (SELECT count(*) FROM public.routine_days rd
                              WHERE rd.user_id = v_uid AND rd.all_done
                                AND rd.day BETWEEN v_week AND v_week + 4))
    INTO v_days, v_totals
    FROM cal;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', r.id, 'title_en', r.title_en, 'title_ar', r.title_ar,
           'note_en', r.note_en, 'note_ar', r.note_ar, 'day_titles', r.day_titles,
           'source_file_bucket', r.source_file_bucket, 'source_file_path', r.source_file_path,
           'source_file_mime', r.source_file_mime)
         ORDER BY r.title_en), '[]'::jsonb)
    INTO v_routines
    FROM public.routines r
   WHERE r.id IN (SELECT a.routine_id FROM generate_series(0, 4) g
                   CROSS JOIN LATERAL public.routine_assignments_for(v_company, v_team, (v_week + g)::date, v_uid) a);

  RETURN jsonb_build_object(
    'week_start', v_week,
    'today',      v_today,
    'days',       COALESCE(v_days, '[]'::jsonb),
    'totals',     v_totals,
    'routines',   v_routines);
END;
$function$;

-- refresh_routine_day: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.refresh_routine_day(p_user_id uuid, p_day date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_company  UUID;
  v_team     UUID;
  v_checked  INT;
  v_due      INT;
  v_due_done INT;
BEGIN
  SELECT company_id, team_id INTO v_company, v_team FROM public.profiles WHERE id = p_user_id;
  IF v_company IS NULL THEN RETURN; END IF;
  SELECT count(*) INTO v_checked FROM public.routine_checks
   WHERE user_id = p_user_id AND check_date = p_day;
  IF v_checked = 0 THEN
    DELETE FROM public.routine_days WHERE user_id = p_user_id AND day = p_day;
    RETURN;
  END IF;
  SELECT count(*), count(c.id) INTO v_due, v_due_done
    FROM public.routine_due_items(v_company, v_team, p_day, p_user_id) d
    LEFT JOIN public.routine_checks c
      ON c.item_id = d.item_id AND c.user_id = p_user_id AND c.check_date = p_day;
  INSERT INTO public.routine_days (user_id, company_id, day, checked, due, all_done, updated_at)
  VALUES (p_user_id, v_company, p_day, v_checked, v_due, v_due > 0 AND v_due_done >= v_due, now())
  ON CONFLICT (user_id, day) DO UPDATE SET
    company_id = EXCLUDED.company_id, checked = EXCLUDED.checked, due = EXCLUDED.due,
    all_done = EXCLUDED.all_done, updated_at = now();
END;
$function$;

-- sync_routine_challenges: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.sync_routine_challenges(p_user_id uuid, p_day date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_company UUID;
  v_team    UUID;
  c         RECORD;
  v_ids     UUID[];
  v_due     INT;
  v_done    INT;
BEGIN
  SELECT company_id, team_id INTO v_company, v_team FROM public.profiles WHERE id = p_user_id;
  IF v_company IS NULL OR EXTRACT(DOW FROM p_day) >= 5 THEN RETURN; END IF;

  FOR c IN
    SELECT ch.id, ch.payload FROM public.challenges ch
     WHERE ch.company_id = v_company AND ch.kind = 'habit' AND ch.active
       AND ch.payload ? 'routine_item_ids'
       AND ch.start_date <= p_day AND ch.end_date >= p_day
       AND (ch.team_id IS NULL OR ch.team_id = v_team)
  LOOP
    v_ids := ARRAY(SELECT x::uuid FROM jsonb_array_elements_text(c.payload -> 'routine_item_ids') x);
    SELECT count(*), count(k.id) INTO v_due, v_done
      FROM public.routine_due_items(v_company, v_team, p_day, p_user_id) d
      LEFT JOIN public.routine_checks k
        ON k.item_id = d.item_id AND k.user_id = p_user_id AND k.check_date = p_day
     WHERE d.item_id = ANY (v_ids);
    IF v_due > 0 AND v_done >= v_due THEN
      INSERT INTO public.habit_logs (challenge_id, user_id, company_id, log_date)
      VALUES (c.id, p_user_id, v_company, p_day)
      ON CONFLICT (challenge_id, user_id, log_date) DO NOTHING;
      INSERT INTO public.challenge_participants (challenge_id, user_id, company_id)
      VALUES (c.id, p_user_id, v_company)
      ON CONFLICT (challenge_id, user_id) DO NOTHING;
    ELSE
      DELETE FROM public.habit_logs
       WHERE challenge_id = c.id AND user_id = p_user_id AND log_date = p_day;
    END IF;
  END LOOP;
END;
$function$;

-- habit_challenge_state: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.habit_challenge_state(p_challenge_id uuid, p_user_id uuid, p_status text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c         public.challenges%ROWTYPE;
  v_company UUID;
  v_team    UUID;
  v_today   DATE;
  v_target  DATE;
  v_days    DATE[];
  v_elapsed INT;
  v_members INT;
  v_logs    INT;
  v_dates   JSONB;
  v_auto    BOOLEAN;
  v_ids     UUID[] := '{}';
  v_items   JSONB := '[]'::jsonb;
BEGIN
  SELECT * INTO c FROM public.challenges WHERE id = p_challenge_id;
  IF c.id IS NULL THEN RETURN NULL; END IF;
  SELECT company_id, team_id INTO v_company, v_team FROM public.profiles WHERE id = p_user_id;
  v_today   := public.company_today(c.company_id);
  v_auto    := c.payload ? 'routine_item_ids';
  v_target  := CASE WHEN v_auto THEN v_today ELSE public.habit_target_date(c.payload, v_today) END;
  v_days    := public.habit_workdays(c.start_date, c.end_date);
  v_elapsed := (SELECT count(*)::int FROM unnest(v_days) d WHERE d <= v_target);
  v_members := public.habit_members(c.company_id, c.team_id);

  SELECT COALESCE(jsonb_agg(log_date ORDER BY log_date), '[]'::jsonb) INTO v_dates
    FROM public.habit_logs WHERE challenge_id = c.id AND user_id = p_user_id;
  SELECT COUNT(*) INTO v_logs FROM public.habit_logs
   WHERE challenge_id = c.id AND log_date <= LEAST(v_target, c.end_date);

  IF v_auto THEN
    v_ids := ARRAY(SELECT x::uuid FROM jsonb_array_elements_text(c.payload -> 'routine_item_ids') x);
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
             'id',        i.id,
             'title_en',  COALESCE(nullif(btrim(i.title_en), ''), e.name_en),
             'title_ar',  COALESCE(nullif(btrim(i.title_ar), ''), e.name_ar, nullif(btrim(i.title_en), ''), e.name_en),
             'due_today', EXISTS (SELECT 1 FROM public.routine_due_items(v_company, v_team, v_today, p_user_id) d
                                   WHERE d.item_id = i.id),
             'checked',   EXISTS (SELECT 1 FROM public.routine_checks k
                                   WHERE k.item_id = i.id AND k.user_id = p_user_id AND k.check_date = v_today))
           ORDER BY i.at_time NULLS LAST, i.sort_order), '[]'::jsonb)
      INTO v_items
      FROM public.routine_items i
      LEFT JOIN public.exercises e ON e.id = i.exercise_id
     WHERE i.id = ANY (v_ids);
  END IF;

  RETURN jsonb_build_object(
    'status',        p_status,
    'challenge',     jsonb_build_object(
                       'id', c.id, 'title_en', c.title_en, 'title_ar', c.title_ar,
                       'start_date', c.start_date, 'end_date', c.end_date,
                       'team_id', c.team_id, 'payload', c.payload),
    'target_date',   v_target,
    'can_log',       NOT v_auto AND p_status = 'active' AND v_target BETWEEN c.start_date AND c.end_date
                     AND EXTRACT(DOW FROM v_target) < 5,
    'logged_target', v_dates @> to_jsonb(v_target),
    'my_dates',      v_dates,
    'my_count',      jsonb_array_length(v_dates),
    'success_days',  COALESCE((c.payload ->> 'success_days')::INT, 4),
    'days_total',    cardinality(v_days),
    'days',          to_jsonb(v_days),
    'weeks',         public.habit_weeks(c.payload),
    'elapsed',       v_elapsed,
    'team_pct',      CASE WHEN v_members >= public.hr_min_cohort(c.company_id) AND v_elapsed > 0
                          THEN round(100.0 * v_logs / (v_members * v_elapsed)) END,
    'auto_from_routine', v_auto,
    'routine_items', v_items
  );
END;
$function$;

-- log_habit: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.log_habit(p_challenge_id uuid, p_done boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid     UUID := auth.uid();
  v_company UUID := public.auth_company_id();
  v_team    UUID;
  c         public.challenges%ROWTYPE;
  v_target  DATE;
BEGIN
  IF v_uid IS NULL OR v_company IS NULL THEN
    RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501';
  END IF;
  SELECT team_id INTO v_team FROM public.profiles WHERE id = v_uid;
  SELECT * INTO c FROM public.challenges
   WHERE id = p_challenge_id AND kind = 'habit' AND active
     AND company_id = v_company AND (team_id IS NULL OR team_id = v_team);
  IF c.id IS NULL THEN RAISE EXCEPTION 'challenge_not_found' USING ERRCODE = 'P0002'; END IF;
  IF c.payload ? 'routine_item_ids' THEN
    RAISE EXCEPTION 'challenge_is_automatic' USING ERRCODE = '22023';
  END IF;
  -- A paused default week can't be logged (it isn't shown either).
  IF COALESCE(c.payload ->> 'auto', 'false') = 'true'
     AND public.default_habit_paused(v_company, v_team, public.company_today(v_company), v_uid) THEN
    RAISE EXCEPTION 'challenge_not_found' USING ERRCODE = 'P0002';
  END IF;

  v_target := public.habit_target_date(c.payload, public.company_today(v_company));
  IF v_target < c.start_date OR v_target > c.end_date THEN
    RAISE EXCEPTION 'outside_challenge_window' USING ERRCODE = '22023';
  END IF;
  IF EXTRACT(DOW FROM v_target) >= 5 THEN
    RAISE EXCEPTION 'not_a_workday' USING ERRCODE = '22023';
  END IF;

  IF p_done THEN
    INSERT INTO public.habit_logs (challenge_id, user_id, company_id, log_date)
    VALUES (c.id, v_uid, v_company, v_target)
    ON CONFLICT (challenge_id, user_id, log_date) DO NOTHING;
    INSERT INTO public.challenge_participants (challenge_id, user_id, company_id)
    VALUES (c.id, v_uid, v_company)
    ON CONFLICT (challenge_id, user_id) DO NOTHING;
  ELSE
    DELETE FROM public.habit_logs
     WHERE challenge_id = c.id AND user_id = v_uid AND log_date = v_target;
  END IF;

  RETURN public.my_habit_challenge();
END;
$function$;

-- my_habit_challenge: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.my_habit_challenge()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid     UUID := auth.uid();
  v_company UUID := public.auth_company_id();
  v_team    UUID;
  v_today   DATE;
  c         public.challenges%ROWTYPE;
  v_status  TEXT;
  v_target  DATE;
  v_days    DATE[];
  v_elapsed INT;
  v_members INT;
  v_logs    INT;
  v_dates   JSONB;
  v_ended   RECORD;
BEGIN
  IF v_uid IS NULL OR v_company IS NULL THEN
    RETURN jsonb_build_object('status', 'none');
  END IF;
  SELECT team_id INTO v_team FROM public.profiles WHERE id = v_uid;
  v_today := public.company_today(v_company);

  -- No challenge picked for this week? Put in the default one (HR can still
  -- swap it before anyone logs a day, or cancel an upcoming one).
  PERFORM public.ensure_default_habit_week(v_company);

  -- Settle any finished week for this company first (gives out rewards).
  FOR v_ended IN
    SELECT id FROM public.challenges
     WHERE company_id = v_company AND kind = 'habit'
       AND COALESCE(payload ->> 'finalized', 'false') <> 'true'
       AND end_date < v_today
  LOOP
    PERFORM public.finalize_habit_challenge(v_ended.id);
  END LOOP;

  -- The default (auto) week gives way while a routine runs for the caller.
  SELECT * INTO c FROM public.challenges
   WHERE company_id = v_company AND kind = 'habit' AND active
     AND (team_id IS NULL OR team_id = v_team)
     AND start_date <= v_today
     AND end_date + CASE WHEN payload ->> 'check_mode' = 'next_morning' THEN 1 ELSE 0 END >= v_today
     AND NOT (COALESCE(payload ->> 'auto', 'false') = 'true'
              AND public.default_habit_paused(v_company, v_team, v_today, v_uid))
   ORDER BY start_date DESC LIMIT 1;

  IF c.id IS NOT NULL THEN
    v_status := 'active';
  ELSE
    SELECT * INTO c FROM public.challenges
     WHERE company_id = v_company AND kind = 'habit' AND active
       AND (team_id IS NULL OR team_id = v_team)
       AND start_date > v_today
       AND NOT (COALESCE(payload ->> 'auto', 'false') = 'true'
                AND public.default_habit_paused(v_company, v_team, start_date, v_uid))
     ORDER BY start_date LIMIT 1;
    IF c.id IS NULL THEN RETURN jsonb_build_object('status', 'none'); END IF;
    v_status := 'upcoming';
  END IF;

  v_target  := public.habit_target_date(c.payload, v_today);
  v_days    := public.habit_workdays(c.start_date, c.end_date);
  v_elapsed := (SELECT count(*)::int FROM unnest(v_days) d WHERE d <= v_target);
  v_members := public.habit_members(v_company, c.team_id);

  SELECT COALESCE(jsonb_agg(log_date ORDER BY log_date), '[]'::jsonb) INTO v_dates
    FROM public.habit_logs WHERE challenge_id = c.id AND user_id = v_uid;
  SELECT COUNT(*) INTO v_logs FROM public.habit_logs
   WHERE challenge_id = c.id AND log_date <= LEAST(v_target, c.end_date);

  RETURN jsonb_build_object(
    'status',       v_status,
    'challenge',    jsonb_build_object(
                      'id', c.id, 'title_en', c.title_en, 'title_ar', c.title_ar,
                      'start_date', c.start_date, 'end_date', c.end_date,
                      'team_id', c.team_id, 'payload', c.payload),
    'target_date',  v_target,
    'can_log',      v_status = 'active' AND v_target BETWEEN c.start_date AND c.end_date
                    AND EXTRACT(DOW FROM v_target) < 5,
    'logged_target', v_dates @> to_jsonb(v_target),
    'my_dates',     v_dates,
    'my_count',     jsonb_array_length(v_dates),
    'success_days', COALESCE((c.payload ->> 'success_days')::INT, 4),
    'days_total',   cardinality(v_days),
    'days',         to_jsonb(v_days),
    'weeks',        public.habit_weeks(c.payload),
    'elapsed',      v_elapsed,
    -- Shared progress only when the group is big enough to stay anonymous.
    'team_pct',     CASE WHEN v_members >= public.hr_min_cohort(v_company) AND v_elapsed > 0
                         THEN round(100.0 * v_logs / (v_members * v_elapsed)) END
  );
END;
$function$;

-- my_habit_challenges: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.my_habit_challenges()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid     UUID := auth.uid();
  v_company UUID := public.auth_company_id();
  v_team    UUID;
  v_today   DATE;
  v_ended   RECORD;
  v_out     JSONB;
BEGIN
  IF v_uid IS NULL OR v_company IS NULL THEN
    RETURN jsonb_build_object('challenges', '[]'::jsonb);
  END IF;
  SELECT team_id INTO v_team FROM public.profiles WHERE id = v_uid;
  v_today := public.company_today(v_company);

  PERFORM public.ensure_default_habit_week(v_company);
  FOR v_ended IN
    SELECT id FROM public.challenges
     WHERE company_id = v_company AND kind = 'habit'
       AND COALESCE(payload ->> 'finalized', 'false') <> 'true'
       AND end_date < v_today
  LOOP
    PERFORM public.finalize_habit_challenge(v_ended.id);
  END LOOP;

  WITH pool AS (
    SELECT c.id, c.start_date,
           CASE WHEN c.start_date <= v_today THEN 'active' ELSE 'upcoming' END AS status
      FROM public.challenges c
     WHERE c.company_id = v_company AND c.kind = 'habit' AND c.active
       AND (c.team_id IS NULL OR c.team_id = v_team)
       AND c.end_date + CASE WHEN c.payload ->> 'check_mode' = 'next_morning'
                              AND NOT (c.payload ? 'routine_item_ids') THEN 1 ELSE 0 END >= v_today
       AND NOT (COALESCE(c.payload ->> 'auto', 'false') = 'true'
                AND public.default_habit_paused(v_company, v_team, GREATEST(c.start_date, v_today), v_uid))
     ORDER BY (c.start_date > v_today), c.start_date DESC, c.created_at DESC
     LIMIT 20
  )
  SELECT COALESCE(jsonb_agg(public.habit_challenge_state(pool.id, v_uid, pool.status)
                            ORDER BY (pool.status = 'upcoming'), pool.start_date DESC), '[]'::jsonb)
    INTO v_out FROM pool;

  RETURN jsonb_build_object('challenges', v_out, 'today', v_today);
END;
$function$;

-- due_routine_reminders: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.due_routine_reminders(p_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_window_minutes integer DEFAULT 1, p_claim boolean DEFAULT true)
 RETURNS TABLE(user_id uuid, company_id uuid, item_id uuid, day date, at_time text, title_en text, title_ar text, sets_reps text, sets_reps_ar text, subscriptions jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
#variable_conflict use_column
DECLARE
  v_at  TIMESTAMPTZ := COALESCE(p_at, public.clock_now());
  v_win INT := LEAST(GREATEST(COALESCE(p_window_minutes, 1), 1), 15);
BEGIN
  RETURN QUERY
  WITH co AS (
    SELECT c.id AS cid, date_trunc('minute', v_at AT TIME ZONE public.company_tz(c.id)) AS lmin
      FROM public.companies c
     WHERE EXISTS (SELECT 1 FROM public.routine_assignments a WHERE a.company_id = c.id AND a.active)
  ), ppl AS (
    SELECT p.id AS uid, p.company_id AS cid, p.team_id AS tid, pp.muted_item_ids AS muted,
           public.routine_person_key(p.company_id, p.id) AS pk
      FROM public.profiles p
      JOIN public.profile_prefs pp ON pp.user_id = p.id AND pp.routine_reminders
     WHERE p.deleted_at IS NULL AND p.onboarded
       AND p.company_id IN (SELECT co.cid FROM co)
       AND EXISTS (SELECT 1 FROM public.push_subscriptions s WHERE s.user_id = p.id)
  ), grp AS (
    SELECT DISTINCT ppl.cid, ppl.tid, ppl.pk FROM ppl
  ), due AS (
    SELECT g.cid, g.tid, g.pk, co.lmin::date AS d, i.id AS iid
      FROM grp g
      JOIN co ON co.cid = g.cid
     CROSS JOIN LATERAL public.routine_due_items(g.cid, g.tid, co.lmin::date, g.pk) di
      JOIN public.routine_items i ON i.id = di.item_id
     WHERE i.at_time IS NOT NULL
       AND (co.lmin::date + i.at_time) <= co.lmin
       AND (co.lmin::date + i.at_time) > co.lmin - make_interval(mins => v_win)
  ), cand AS (
    SELECT DISTINCT ppl.uid, ppl.cid, due.iid, due.d
      FROM due
      JOIN ppl ON ppl.cid = due.cid AND ppl.tid IS NOT DISTINCT FROM due.tid AND ppl.pk IS NOT DISTINCT FROM due.pk
     WHERE NOT (due.iid = ANY (ppl.muted))
       AND NOT EXISTS (SELECT 1 FROM public.routine_checks rc
                        WHERE rc.user_id = ppl.uid AND rc.item_id = due.iid AND rc.check_date = due.d)
       AND NOT EXISTS (SELECT 1 FROM public.reminder_log l
                        WHERE l.user_id = ppl.uid AND l.item_id = due.iid AND l.day = due.d)
  ), claimed AS (
    INSERT INTO public.reminder_log AS l (user_id, item_id, day, company_id, sent_at)
    SELECT cand.uid, cand.iid, cand.d, cand.cid, v_at FROM cand WHERE COALESCE(p_claim, true)
    ON CONFLICT DO NOTHING
    RETURNING l.user_id AS uid, l.company_id AS cid, l.item_id AS iid, l.day AS d
  ), picked AS (
    SELECT claimed.uid, claimed.cid, claimed.iid, claimed.d FROM claimed
    UNION ALL
    SELECT cand.uid, cand.cid, cand.iid, cand.d FROM cand WHERE NOT COALESCE(p_claim, true)
  )
  SELECT pk.uid, pk.cid, pk.iid, pk.d, to_char(i.at_time, 'HH24:MI'),
         COALESCE(nullif(btrim(i.title_en), ''), e.name_en),
         COALESCE(nullif(btrim(i.title_ar), ''), e.name_ar),
         COALESCE(i.sets_reps, e.default_sets_reps),
         COALESCE(i.sets_reps_ar, e.default_sets_reps_ar),
         (SELECT jsonb_agg(jsonb_build_object('id', s.id, 'endpoint', s.endpoint, 'p256dh', s.p256dh,
                                              'auth', s.auth, 'lang', s.lang)
                           ORDER BY s.last_seen_at DESC)
            FROM public.push_subscriptions s WHERE s.user_id = pk.uid)
    FROM picked pk
    JOIN public.routine_items i ON i.id = pk.iid
    LEFT JOIN public.exercises e ON e.id = i.exercise_id
   ORDER BY pk.cid, i.at_time, pk.uid;
END;
$function$;

-- hr_routine_report: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.hr_routine_report(p_range text DEFAULT '14d'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_company  UUID := public.auth_company_id();
  v_days     INT := CASE p_range WHEN '7d' THEN 7 WHEN '30d' THEN 30 WHEN '90d' THEN 90 ELSE 14 END;
  v_tz       TEXT;
  v_today    DATE;
  v_from     DATE;
  v_floor    INT;
  v_members  INT;
  v_sup      BOOLEAN;
  v_out      JSONB;
BEGIN
  IF v_company IS NULL OR public.auth_role() NOT IN ('hr_admin', 'company_admin', 'manager') THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  v_tz      := public.company_tz(v_company);
  v_today   := public.company_today(v_company);
  v_from    := v_today - (v_days - 1);
  v_floor   := public.hr_min_cohort(v_company);
  v_members := public.habit_members(v_company, NULL);
  v_sup     := v_members < v_floor;

  WITH tmp AS (
    SELECT p.team_id, public.routine_person_key(v_company, p.id) AS pk, count(*)::int AS members
      FROM public.profiles p
     WHERE p.company_id = v_company AND p.deleted_at IS NULL AND p.onboarded
     GROUP BY 1, 2
  ), tm AS (
    SELECT tmp.team_id, sum(tmp.members)::int AS members FROM tmp GROUP BY tmp.team_id
  ), cal AS (
    SELECT d::date AS day FROM generate_series(v_from, v_today, interval '1 day') d
  ), grid AS (
    SELECT tmp.team_id, tmp.pk, tmp.members, cal.day, di.item_id
      FROM tmp CROSS JOIN cal
     CROSS JOIN LATERAL public.routine_due_items(v_company, tmp.team_id, cal.day, tmp.pk) di
  ), gi AS (
    SELECT g.*, COALESCE(i.exercise_id, i.id) AS ex_key, i.exercise_id,
           COALESCE(nullif(btrim(i.title_en), ''), e.name_en) AS title_en,
           COALESCE(nullif(btrim(i.title_ar), ''), e.name_ar) AS title_ar
      FROM grid g
      JOIN public.routine_items i ON i.id = g.item_id
      LEFT JOIN public.exercises e ON e.id = i.exercise_id
  ), td AS (
    SELECT team_id, pk, day, max(members)::int AS members, count(*)::int AS items
      FROM grid GROUP BY team_id, pk, day
  ), chk AS (
    SELECT c.user_id, c.check_date, c.checked_at, c.item_id, c.exercise_id, p.team_id
      FROM public.routine_checks c
      JOIN public.profiles p ON p.id = c.user_id
     WHERE c.company_id = v_company AND c.check_date BETWEEN v_from AND v_today
       AND p.company_id = v_company AND p.deleted_at IS NULL AND p.onboarded
  ), fulls AS (
    SELECT d.day, count(*)::int AS n
      FROM public.routine_days d
      JOIN public.profiles p ON p.id = d.user_id
     WHERE d.company_id = v_company AND d.all_done AND d.day BETWEEN v_from AND v_today
       AND p.company_id = v_company AND p.deleted_at IS NULL AND p.onboarded
     GROUP BY d.day
  ), by_day AS (
    SELECT cal.day,
           COALESCE((SELECT sum(td.members) FROM td WHERE td.day = cal.day), 0)::int AS assigned,
           COALESCE((SELECT sum(td.members * td.items) FROM td WHERE td.day = cal.day), 0)::int AS due,
           (SELECT count(*) FROM chk WHERE chk.check_date = cal.day)::int AS done,
           (SELECT count(DISTINCT chk.user_id) FROM chk WHERE chk.check_date = cal.day)::int AS active,
           COALESCE((SELECT f.n FROM fulls f WHERE f.day = cal.day), 0)::int AS full_days
      FROM cal
  ), ts0 AS (
    SELECT tm.team_id, tm.members,
           COALESCE((SELECT sum(td.members * td.items) FROM td WHERE td.team_id IS NOT DISTINCT FROM tm.team_id), 0)::int AS due,
           (SELECT count(DISTINCT td.day) FROM td WHERE td.team_id IS NOT DISTINCT FROM tm.team_id)::int AS due_days,
           (SELECT count(*) FROM chk WHERE chk.team_id IS NOT DISTINCT FROM tm.team_id)::int AS done,
           (SELECT count(DISTINCT chk.user_id) FROM chk WHERE chk.team_id IS NOT DISTINCT FROM tm.team_id)::int AS active
      FROM tm
  ), fold AS (
    SELECT public.cohort_shown_keys(COALESCE(jsonb_agg(jsonb_build_object(
             'key', COALESCE(ts0.team_id::text, 'none'), 'size', ts0.members)), '[]'::jsonb), v_floor) AS keys
      FROM ts0 WHERE ts0.due_days > 0
  ), ts AS (
    SELECT ts0.*,
           COALESCE(ts0.team_id::text, 'none') = ANY (fold.keys) AS shown,
           ts0.team_id IS NULL AS no_team
      FROM ts0 CROSS JOIN fold
  ), small AS (
    SELECT (count(*) FILTER (WHERE ts.team_id IS NOT NULL))::int AS teams,
           COALESCE(sum(members), 0)::int AS members, COALESCE(sum(due), 0)::int AS due,
           COALESCE(sum(done), 0)::int AS done, COALESCE(sum(active), 0)::int AS active,
           COALESCE(sum(members * due_days), 0)::int AS person_days
      FROM ts WHERE NOT ts.shown AND ts.due_days > 0
  ), team_rows AS (
    SELECT jsonb_build_object(
             'team_id', ts.team_id, 'name', t.name, 'department', t.department,
             'small', false, 'no_team', ts.no_team, 'teams', 1,
             'members', ts.members, 'active', ts.active,
             'active_pct', round(100.0 * ts.active / ts.members),
             'done', ts.done, 'due', ts.due,
             'completion_pct', CASE WHEN ts.due > 0 THEN LEAST(100, round(100.0 * ts.done / ts.due)) END,
             'avg_items_per_day', CASE WHEN ts.due_days > 0 THEN round(ts.done::numeric / (ts.members * ts.due_days), 1) END
           ) AS j,
           CASE WHEN ts.due > 0 THEN ts.done::numeric / ts.due ELSE -1 END AS rank_key
      FROM ts LEFT JOIN public.teams t ON t.id = ts.team_id
     WHERE ts.shown AND ts.due_days > 0
    UNION ALL
    SELECT jsonb_build_object(
             'team_id', NULL, 'name', NULL, 'department', NULL,
             'small', true, 'no_team', false, 'teams', s.teams,
             'members', s.members, 'active', s.active,
             'active_pct', round(100.0 * s.active / s.members),
             'done', s.done, 'due', s.due,
             'completion_pct', CASE WHEN s.due > 0 THEN LEAST(100, round(100.0 * s.done / s.due)) END,
             'avg_items_per_day', CASE WHEN s.person_days > 0 THEN round(s.done::numeric / s.person_days, 1) END),
           -2
      FROM small s WHERE s.members >= v_floor
  ), ex_due AS (
    SELECT gi.ex_key, (array_agg(gi.exercise_id))[1] AS exercise_id,
           (array_agg(gi.title_en))[1] AS title_en, (array_agg(gi.title_ar))[1] AS title_ar,
           sum(gi.members)::int AS due
      FROM gi GROUP BY gi.ex_key
  ), ex_done AS (
    SELECT COALESCE(chk.exercise_id, chk.item_id) AS ex_key, count(*)::int AS done
      FROM chk GROUP BY 1
  ), hours AS (
    SELECT EXTRACT(HOUR FROM chk.checked_at AT TIME ZONE v_tz)::int AS hr, count(*)::int AS n
      FROM chk GROUP BY 1
  )
  SELECT jsonb_build_object(
    'range',       p_range,
    'from',        v_from,
    'to',          v_today,
    'timezone',    v_tz,
    'min_cohort',  v_floor,
    'members',     v_members,
    'suppressed',  v_sup,
    'has_routine', EXISTS (SELECT 1 FROM public.routine_assignments a
                            WHERE a.company_id = v_company AND a.active
                              AND (a.ends_on IS NULL OR a.ends_on >= v_today)),
    'today', (SELECT jsonb_build_object(
                'date', b.day, 'assigned', b.assigned, 'active', b.active, 'done', b.done, 'due', b.due,
                'full_days', b.full_days,
                'pct', CASE WHEN NOT v_sup AND b.due > 0 THEN LEAST(100, round(100.0 * b.done / b.due)) END,
                'active_pct', CASE WHEN NOT v_sup AND b.assigned > 0 THEN round(100.0 * b.active / b.assigned) END)
                FROM by_day b WHERE b.day = v_today),
    'totals', (SELECT jsonb_build_object(
                 'done', COALESCE(sum(b.done), 0), 'due', COALESCE(sum(b.due), 0),
                 'full_days', COALESCE(sum(b.full_days), 0),
                 'active_people', (SELECT count(DISTINCT chk.user_id) FROM chk),
                 'completion_pct', CASE WHEN NOT v_sup AND sum(b.due) > 0
                                        THEN LEAST(100, round(100.0 * sum(b.done) / sum(b.due))) END)
                 FROM by_day b),
    'by_day', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                 'date', b.day, 'weekday', EXTRACT(DOW FROM b.day)::int,
                 'assigned', b.assigned, 'active', b.active, 'done', b.done, 'due', b.due, 'full_days', b.full_days,
                 'pct', CASE WHEN NOT v_sup AND b.due > 0 THEN LEAST(100, round(100.0 * b.done / b.due)) END,
                 'active_pct', CASE WHEN NOT v_sup AND b.assigned > 0 THEN round(100.0 * b.active / b.assigned) END)
               ORDER BY b.day), '[]'::jsonb)
                 FROM by_day b WHERE b.due > 0 OR b.done > 0),
    'by_team', (SELECT COALESCE(jsonb_agg(tr.j ORDER BY tr.rank_key DESC, tr.j ->> 'name'), '[]'::jsonb) FROM team_rows tr),
    'small_teams_hidden', EXISTS (SELECT 1 FROM small s WHERE s.members > 0 AND s.members < v_floor),
    'teams_folded', (SELECT count(*) FROM ts
                      WHERE NOT ts.shown AND ts.due_days > 0 AND ts.team_id IS NOT NULL AND ts.members >= v_floor),
    'breakdown_suppressed', EXISTS (SELECT 1 FROM ts WHERE ts.due_days > 0)
                            AND NOT EXISTS (SELECT 1 FROM ts WHERE ts.due_days > 0 AND ts.shown),
    'by_exercise', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                      'key', d.ex_key, 'exercise_id', d.exercise_id, 'title_en', d.title_en, 'title_ar', d.title_ar,
                      'done', COALESCE(x.done, 0), 'due', d.due,
                      'pct', CASE WHEN d.due > 0 THEN LEAST(100, round(100.0 * COALESCE(x.done, 0) / d.due)) END)
                    ORDER BY CASE WHEN d.due > 0 THEN COALESCE(x.done, 0)::numeric / d.due END DESC NULLS LAST,
                             COALESCE(x.done, 0) DESC, d.title_en), '[]'::jsonb)
                      FROM ex_due d LEFT JOIN ex_done x ON x.ex_key = d.ex_key),
    'by_hour', (SELECT jsonb_agg(jsonb_build_object('hour', h, 'checks', COALESCE(hours.n, 0)) ORDER BY h)
                  FROM generate_series(0, 23) h LEFT JOIN hours ON hours.hr = h))
    INTO v_out;
  RETURN v_out;
END;
$function$;

-- hr_participation_overview: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.hr_participation_overview(p_range text DEFAULT '30d'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_company UUID := public.auth_company_id();
  v_days    INT  := CASE p_range WHEN '7d' THEN 7 WHEN '90d' THEN 90 ELSE 30 END;
  v_today   DATE;
  v_start   DATE;
  v_floor   INT;
  v_members INT;
  v_took    INT;
  v_done    INT;
  v_readers INT;
  v_reads   INT;
  v_fin     INT;
  v_current JSONB;
  v_top     JSONB;
  v_weekly  JSONB;
  v_routine JSONB;
BEGIN
  IF v_company IS NULL OR public.auth_role() NOT IN ('hr_admin', 'company_admin', 'manager') THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  v_today   := public.company_today(v_company);
  v_start   := v_today - v_days;
  v_floor   := public.hr_min_cohort(v_company);
  v_members := public.habit_members(v_company, NULL);

  SELECT COUNT(DISTINCT l.user_id) INTO v_took
    FROM public.habit_logs l
   WHERE l.company_id = v_company AND l.log_date >= v_start;

  SELECT COUNT(DISTINCT x.user_id) INTO v_done FROM (
    SELECT l.user_id
      FROM public.habit_logs l
      JOIN public.challenges c ON c.id = l.challenge_id
     WHERE l.company_id = v_company AND c.end_date >= v_start
     GROUP BY l.challenge_id, l.user_id, c.payload
    HAVING COUNT(*) >= COALESCE((c.payload ->> 'success_days')::INT, 4)
  ) x;

  SELECT COUNT(DISTINCT p.user_id), COUNT(*), COUNT(*) FILTER (WHERE p.completed)
    INTO v_readers, v_reads, v_fin
    FROM public.content_progress p
    JOIN public.content_items i ON i.id = p.item_id AND i.kind = 'article'
   WHERE p.company_id = v_company AND p.started_at >= v_start;

  SELECT to_jsonb(h) INTO v_current FROM (
    SELECT r.id, r.title_en, r.title_ar, r.team_name, r.start_date, r.end_date,
           r.status, r.members, r.participants, r.completed, r.completion_pct
      FROM public.hr_habit_challenges() r
     WHERE r.status IN ('active', 'upcoming')
     ORDER BY (r.status = 'active') DESC, r.start_date
     LIMIT 1
  ) h;

  SELECT COALESCE(jsonb_agg(t ORDER BY t.reads DESC, t.title_en), '[]'::jsonb) INTO v_top FROM (
    SELECT i.id, i.title_en, i.title_ar, COUNT(*) AS reads
      FROM public.content_progress p
      JOIN public.content_items i ON i.id = p.item_id AND i.kind = 'article'
     WHERE p.company_id = v_company AND p.started_at >= v_start
     GROUP BY i.id, i.title_en, i.title_ar
     ORDER BY COUNT(*) DESC
     LIMIT 5
  ) t;

  SELECT jsonb_agg(jsonb_build_object(
           'week_start', w.wk,
           'took_part', (SELECT COUNT(DISTINCT l.user_id) FROM public.habit_logs l
                          WHERE l.company_id = v_company AND l.log_date >= w.wk AND l.log_date < w.wk + 7),
           'readers',   (SELECT COUNT(DISTINCT p.user_id) FROM public.content_progress p
                          WHERE p.company_id = v_company AND p.started_at >= w.wk AND p.started_at < w.wk + 7),
           'routine_active', (SELECT COUNT(DISTINCT c.user_id) FROM public.routine_checks c
                               WHERE c.company_id = v_company AND c.check_date >= w.wk AND c.check_date < w.wk + 7))
         ORDER BY w.wk)
    INTO v_weekly
    FROM (SELECT (v_today - EXTRACT(DOW FROM v_today)::INT - 7 * g)::DATE AS wk
            FROM generate_series(0, 7) g) w;

  -- Today's routine numbers (people counted, not named).
  WITH tm AS (
    SELECT p.team_id, public.routine_person_key(v_company, p.id) AS pk, count(*)::int AS members
      FROM public.profiles p
     WHERE p.company_id = v_company AND p.deleted_at IS NULL AND p.onboarded GROUP BY 1, 2
  ), td AS (
    SELECT tm.team_id, tm.members,
           (SELECT count(*) FROM public.routine_due_items(v_company, tm.team_id, v_today, tm.pk))::int AS items
      FROM tm
  )
  SELECT jsonb_build_object(
    'has_routine',     EXISTS (SELECT 1 FROM public.routine_assignments a
                                WHERE a.company_id = v_company AND a.active
                                  AND (a.ends_on IS NULL OR a.ends_on >= v_today)),
    'assigned_today',  COALESCE((SELECT sum(members) FROM td WHERE items > 0), 0),
    'due_today',       COALESCE((SELECT sum(members * items) FROM td), 0),
    'done_today',      (SELECT count(*) FROM public.routine_checks c
                         WHERE c.company_id = v_company AND c.check_date = v_today),
    'active_today',    (SELECT count(DISTINCT c.user_id) FROM public.routine_checks c
                         WHERE c.company_id = v_company AND c.check_date = v_today),
    'active_in_range', (SELECT count(DISTINCT c.user_id) FROM public.routine_checks c
                         WHERE c.company_id = v_company AND c.check_date >= v_start))
    INTO v_routine;
  v_routine := v_routine || jsonb_build_object('pct_today',
    CASE WHEN v_members >= v_floor AND (v_routine ->> 'due_today')::int > 0
         THEN LEAST(100, round(100.0 * (v_routine ->> 'done_today')::int / (v_routine ->> 'due_today')::int)) END);

  RETURN jsonb_build_object(
    'range',             p_range,
    'members',           v_members,
    'took_part',         v_took,
    'completed',         v_done,
    'readers',           v_readers,
    'reads',             v_reads,
    'finished_reads',    v_fin,
    'participation_pct', CASE WHEN v_members >= v_floor AND v_members > 0
                              THEN round(100.0 * v_took / v_members) END,
    'min_cohort',        v_floor,
    'current',           v_current,
    'top_articles',      v_top,
    'weekly',            COALESCE(v_weekly, '[]'::jsonb),
    'routine',           v_routine
  );
END;
$function$;

-- recognition_board: copied from live, now passes the user so person routines apply.
CREATE OR REPLACE FUNCTION public.recognition_board(p_period text DEFAULT 'today'::text, p_limit integer DEFAULT 5)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid     UUID := auth.uid();
  v_company UUID := public.auth_company_id();
  v_mode    TEXT;
  v_today   DATE;
  v_from    DATE;
  v_floor   INT;
  v_limit   INT := LEAST(GREATEST(COALESCE(p_limit, 5), 1), 20);
  v_opt     BOOLEAN;
  v_all     BOOLEAN;
  v_teams   JSONB;
  v_named   JSONB;
  v_me      JSONB;
BEGIN
  IF v_uid IS NULL OR v_company IS NULL THEN
    RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501';
  END IF;
  IF COALESCE(p_period, 'today') NOT IN ('today', 'week') THEN
    RAISE EXCEPTION 'bad_period' USING ERRCODE = '22023';
  END IF;
  v_mode  := public.company_settings_json(v_company) ->> 'recognition';
  v_today := public.company_today(v_company);
  v_from  := CASE WHEN p_period = 'week' THEN v_today - EXTRACT(DOW FROM v_today)::int ELSE v_today END;
  v_floor := public.hr_min_cohort(v_company);
  SELECT COALESCE(pp.recognition_opt_in, false) INTO v_opt FROM public.profile_prefs pp WHERE pp.user_id = v_uid;
  v_all := COALESCE((public.company_settings_json(v_company) ->> 'everyone_visible')::boolean, false);
  v_opt := COALESCE(v_opt, false) OR v_all;

  SELECT jsonb_build_object(
           'opted_in',   v_opt,
           'items_done', (SELECT count(*) FROM public.routine_checks c
                           WHERE c.user_id = v_uid AND c.check_date BETWEEN v_from AND v_today),
           'streak',     COALESCE((SELECT s.streak FROM public.routine_streaks(v_company, v_today, v_uid) s), 0))
    INTO v_me;

  IF v_mode = 'off' THEN
    RETURN jsonb_build_object('enabled', false, 'mode', 'off', 'period', COALESCE(p_period, 'today'),
                              'from', v_from, 'to', v_today, 'teams', '[]'::jsonb, 'named', NULL, 'me', v_me);
  END IF;

  WITH tmp AS (
    SELECT p.team_id, public.routine_person_key(v_company, p.id) AS pk, count(*)::int AS members
      FROM public.profiles p
     WHERE p.company_id = v_company AND p.deleted_at IS NULL AND p.onboarded
     GROUP BY 1, 2
  ), tm AS (
    SELECT tmp.team_id, sum(tmp.members)::int AS members FROM tmp GROUP BY tmp.team_id
  ), cal AS (
    SELECT d::date AS day FROM generate_series(v_from, v_today, interval '1 day') d
  ), td AS (
    SELECT tmp.team_id, tmp.members, cal.day,
           (SELECT count(*) FROM public.routine_due_items(v_company, tmp.team_id, cal.day, tmp.pk))::int AS items
      FROM tmp CROSS JOIN cal
  ), chk AS (
    SELECT c.user_id, p.team_id FROM public.routine_checks c
      JOIN public.profiles p ON p.id = c.user_id
     WHERE c.company_id = v_company AND c.check_date BETWEEN v_from AND v_today
       AND p.company_id = v_company AND p.deleted_at IS NULL AND p.onboarded
  ), ts AS (
    SELECT tm.team_id, tm.members,
           COALESCE((SELECT sum(td.members * td.items) FROM td WHERE td.team_id IS NOT DISTINCT FROM tm.team_id), 0)::int AS due,
           (SELECT count(*) FROM chk WHERE chk.team_id IS NOT DISTINCT FROM tm.team_id)::int AS done,
           (SELECT count(DISTINCT chk.user_id) FROM chk WHERE chk.team_id IS NOT DISTINCT FROM tm.team_id)::int AS active
      FROM tm
  ), fold AS (
    SELECT public.cohort_shown_keys(COALESCE(jsonb_agg(jsonb_build_object(
             'key', COALESCE(ts.team_id::text, 'none'), 'size', ts.members,
             'showable', ts.team_id IS NOT NULL)), '[]'::jsonb), v_floor) AS keys
      FROM ts WHERE ts.due > 0
  ), ranked AS (
    SELECT ts.*, t.name,
           round(100.0 * ts.active / ts.members) AS active_pct,
           CASE WHEN ts.due > 0 THEN LEAST(100, round(100.0 * ts.done / ts.due)) END AS completion_pct
      FROM ts JOIN public.teams t ON t.id = ts.team_id CROSS JOIN fold
     WHERE ts.due > 0 AND ts.team_id::text = ANY (fold.keys)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'team_id', r.team_id, 'name', r.name, 'members', r.members, 'active', r.active,
           'active_pct', r.active_pct, 'completion_pct', r.completion_pct,
           'rank', dense_rank_val)
         ORDER BY r.active_pct DESC, r.completion_pct DESC NULLS LAST, r.name), '[]'::jsonb)
    INTO v_teams
    FROM (SELECT ranked.*, dense_rank() OVER (ORDER BY ranked.active_pct DESC, ranked.completion_pct DESC NULLS LAST) AS dense_rank_val
            FROM ranked) r;

  IF v_mode = 'named' THEN
    WITH opted AS (
      SELECT p.id, p.display_name, p.initials, p.avatar_kind
        FROM public.profiles p
        LEFT JOIN public.profile_prefs pp ON pp.user_id = p.id
       WHERE p.company_id = v_company AND p.deleted_at IS NULL AND p.onboarded
         AND (v_all OR COALESCE(pp.recognition_opt_in, false))
    ), strk AS (
      SELECT * FROM public.routine_streaks(v_company, v_today)
    ), stats AS (
      SELECT o.*,
             (SELECT count(*) FROM public.routine_checks c
               WHERE c.user_id = o.id AND c.company_id = v_company
                 AND c.check_date BETWEEN v_from AND v_today)::int AS items_done,
             (SELECT count(*) FROM public.routine_days d
               WHERE d.user_id = o.id AND d.all_done AND d.day BETWEEN v_from AND v_today)::int AS full_days,
             EXISTS (SELECT 1 FROM public.routine_days d
                      WHERE d.user_id = o.id AND d.all_done AND d.day = v_today) AS full_today,
             COALESCE(s.streak, 0) AS streak
        FROM opted o
        LEFT JOIN strk s ON s.user_id = o.id
    ), did_all AS (
      SELECT count(*)::int AS n FROM public.routine_days d
        JOIN public.profiles p ON p.id = d.user_id
       WHERE d.company_id = v_company AND d.all_done AND d.day = v_today
         AND p.deleted_at IS NULL AND p.onboarded
    ), shown AS (
      SELECT s.* FROM stats s WHERE s.full_today ORDER BY s.display_name LIMIT v_limit
    )
    SELECT jsonb_build_object(
      'opted_in', (SELECT count(*) FROM opted),
      'top', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'user_id', s.id, 'display_name', s.display_name, 'initials', s.initials, 'avatar_kind', s.avatar_kind,
                'items_done', s.items_done, 'full_days', s.full_days, 'streak', s.streak)
              ORDER BY s.items_done DESC, s.streak DESC, s.display_name), '[]'::jsonb)
                FROM (SELECT * FROM stats WHERE items_done > 0
                       ORDER BY items_done DESC, streak DESC, display_name LIMIT v_limit) s),
      'did_everything', jsonb_build_object(
        'names', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                    'user_id', s.id, 'display_name', s.display_name, 'initials', s.initials,
                    'avatar_kind', s.avatar_kind) ORDER BY s.display_name), '[]'::jsonb) FROM shown s),
        'more',  GREATEST((SELECT n FROM did_all) - (SELECT count(*) FROM shown), 0)),
      'longest_streak', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                           'user_id', s.id, 'display_name', s.display_name, 'initials', s.initials,
                           'avatar_kind', s.avatar_kind, 'streak', s.streak)
                         ORDER BY s.streak DESC, s.display_name), '[]'::jsonb)
                           FROM (SELECT * FROM stats WHERE streak > 0
                                  ORDER BY streak DESC, display_name LIMIT v_limit) s))
      INTO v_named;
  END IF;

  RETURN jsonb_build_object('enabled', true, 'mode', v_mode, 'period', COALESCE(p_period, 'today'),
                            'from', v_from, 'to', v_today, 'teams', v_teams, 'named', v_named, 'me', v_me);
END;
$function$;

-- hr_import_routine: copied from live, now passes the user so person routines apply.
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
      INSERT INTO public.routine_assignments (routine_id, company_id, team_id, person_emails, starts_on, created_by)
      VALUES (v_routine, v_company, v_team, v_people, v_start, auth.uid())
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

-- Internal helpers: server-side only, like the 3-argument resolvers.
REVOKE EXECUTE ON FUNCTION public.routine_assignments_for(UUID, UUID, DATE, UUID),
                           public.routine_due_items(UUID, UUID, DATE, UUID),
                           public.default_habit_paused(UUID, UUID, DATE, UUID),
                           public.routine_person_key(UUID, UUID),
                           public.routine_people_normalize(UUID, TEXT[])
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.routine_assignments_for(UUID, UUID, DATE, UUID),
                          public.routine_due_items(UUID, UUID, DATE, UUID),
                          public.default_habit_paused(UUID, UUID, DATE, UUID),
                          public.routine_person_key(UUID, UUID),
                          public.routine_people_normalize(UUID, TEXT[])
  TO service_role;

-- App calls (each function checks the caller itself).
REVOKE EXECUTE ON FUNCTION public.hr_assign_routine(UUID, UUID, DATE, DATE, TEXT[]),
                           public.hr_assignable_people(),
                           public.my_reminder_schedule(INT)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.hr_assign_routine(UUID, UUID, DATE, DATE, TEXT[]),
                          public.hr_assignable_people(),
                          public.my_reminder_schedule(INT)
  TO authenticated, service_role;


COMMIT;
NOTIFY pgrst, 'reload schema';

-- Done if this returns one row with all four = true.
SELECT
  EXISTS (SELECT 1 FROM information_schema.columns
           WHERE table_schema = 'public' AND table_name = 'routine_assignments'
             AND column_name = 'person_emails')                                              AS people_column,
  to_regprocedure('public.hr_assign_routine(uuid, uuid, date, date, text[])') IS NOT NULL
    AND to_regprocedure('public.hr_assignable_people()') IS NOT NULL                          AS hr_calls_ready,
  to_regprocedure('public.routine_assignments_for(uuid, uuid, date, uuid)') IS NOT NULL      AS resolver_ready,
  to_regprocedure('public.my_reminder_schedule(integer)') IS NOT NULL                        AS phone_reminders_ready;
