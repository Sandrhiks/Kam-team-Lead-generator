-- Disciples Workbook: cell leaders, admins and leader access codes.
-- Run after pages.sql: Supabase → SQL Editor → New query → paste → Run. Safe to run again,
-- and run it again whenever this file changes.
--
-- How it works:
--   1. An admin opens the Leader tab and taps "New access code". Each code is
--      used once.
--   2. The new leader signs in to their own account, opens the Leader tab and
--      enters the code. That makes them a cell leader.
--   3. The Leader tab then shows their cell code. Members enter it under
--      Me → My cell leader to join that leader's cell, and the leader sees
--      their progress.
--
-- Make yourself the first admin by running this once with your email:
--   INSERT INTO public.kbs_roles (user_id, role)
--     SELECT id, 'admin' FROM auth.users WHERE email = 'you@example.com'
--     ON CONFLICT (user_id) DO UPDATE SET role = 'admin';

/* ---------------- Tables ---------------- */
CREATE TABLE IF NOT EXISTS public.kbs_roles (
  user_id UUID PRIMARY KEY REFERENCES auth.users (id) ON DELETE CASCADE,
  role TEXT NOT NULL CHECK (role IN ('leader', 'admin')),
  code TEXT NOT NULL UNIQUE DEFAULT upper(substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 6)),
  created TIMESTAMPTZ NOT NULL DEFAULT now());

-- One row per member who joined a cell.
CREATE TABLE IF NOT EXISTS public.kbs_members (
  member_id UUID PRIMARY KEY REFERENCES auth.users (id) ON DELETE CASCADE,
  leader_id UUID NOT NULL REFERENCES public.kbs_roles (user_id) ON DELETE CASCADE,
  joined TIMESTAMPTZ NOT NULL DEFAULT now());
CREATE INDEX IF NOT EXISTS kbs_members_leader ON public.kbs_members (leader_id);

-- Leader access codes made by admins. Each one activates one leader.
CREATE TABLE IF NOT EXISTS public.kbs_access_codes (
  code TEXT PRIMARY KEY,
  note TEXT NOT NULL DEFAULT '',
  created_by UUID REFERENCES auth.users (id) ON DELETE SET NULL,
  created TIMESTAMPTZ NOT NULL DEFAULT now(),
  used_by UUID REFERENCES auth.users (id) ON DELETE SET NULL,
  used TIMESTAMPTZ);

-- Wrong access codes per account, so codes can't be guessed by trying many.
CREATE TABLE IF NOT EXISTS public.kbs_code_tries (
  user_id UUID NOT NULL REFERENCES auth.users (id) ON DELETE CASCADE,
  at TIMESTAMPTZ NOT NULL DEFAULT now());
CREATE INDEX IF NOT EXISTS kbs_code_tries_user ON public.kbs_code_tries (user_id, at);

ALTER TABLE public.kbs_roles        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kbs_members      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kbs_access_codes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kbs_code_tries   ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.kbs_roles, public.kbs_members, public.kbs_access_codes, public.kbs_code_tries FROM anon, authenticated;

/* ---------------- Helpers ---------------- */
-- Earlier versions asked leaders for an authenticator app (two-step sign-in).
-- Leaders now activate with an access code instead.
DROP FUNCTION IF EXISTS public.kbs_aal2();

-- The caller's role; an error if they aren't a leader (or, with p_admin, an admin).
CREATE OR REPLACE FUNCTION public.kbs_require_role(p_admin BOOLEAN)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE r TEXT := (SELECT role FROM public.kbs_roles WHERE user_id = auth.uid());
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not signed in' USING ERRCODE = '28000'; END IF;
  IF r IS NULL OR (p_admin AND r <> 'admin') THEN RAISE EXCEPTION 'not allowed' USING ERRCODE = '42501'; END IF;
  RETURN r;
END $$;

-- A display name for an account.
CREATE OR REPLACE FUNCTION public.kbs_name(p_user UUID)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce(nullif(raw_user_meta_data ->> 'name', ''), split_part(email, '@', 1)) FROM auth.users WHERE id = p_user;
$$;

/* ---------------- Everyone ---------------- */
-- { role, code, leader: { name } }
CREATE OR REPLACE FUNCTION public.kbs_me()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'role', (SELECT role FROM public.kbs_roles WHERE user_id = auth.uid()),
    'code', (SELECT code FROM public.kbs_roles WHERE user_id = auth.uid()),
    'leader', (SELECT jsonb_build_object('name', public.kbs_name(m.leader_id))
               FROM public.kbs_members m WHERE m.member_id = auth.uid()));
$$;

-- Turns the caller into a cell leader with an access code from an admin.
-- Returns { ok: true } or { ok: false, error: 'unknown' | 'too many' }.
CREATE OR REPLACE FUNCTION public.kbs_activate_leader(p_code TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  uid UUID := auth.uid();
  c TEXT := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  hit TEXT;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'not signed in' USING ERRCODE = '28000'; END IF;
  IF EXISTS (SELECT 1 FROM public.kbs_roles WHERE user_id = uid) THEN RETURN jsonb_build_object('ok', true, 'already', true); END IF;
  IF (SELECT count(*) FROM public.kbs_code_tries WHERE user_id = uid AND at > now() - interval '1 hour') >= 10 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'too many');
  END IF;
  SELECT code INTO hit FROM public.kbs_access_codes WHERE code = c AND used_by IS NULL FOR UPDATE;
  IF hit IS NULL THEN
    INSERT INTO public.kbs_code_tries (user_id) VALUES (uid);
    RETURN jsonb_build_object('ok', false, 'error', 'unknown');
  END IF;
  UPDATE public.kbs_access_codes SET used_by = uid, used = now() WHERE code = hit;
  INSERT INTO public.kbs_roles (user_id, role) VALUES (uid, 'leader') ON CONFLICT (user_id) DO NOTHING;
  DELETE FROM public.kbs_code_tries WHERE user_id = uid;
  RETURN jsonb_build_object('ok', true);
END $$;

-- Joins the cell that owns this code. Returns { name } of the leader, or
-- { error: 'unknown' | 'too many' }. Wrong codes count towards the same limit
-- as access codes, so cell codes can't be guessed either.
CREATE OR REPLACE FUNCTION public.kbs_join_leader(p_code TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  uid UUID := auth.uid();
  lid UUID;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'not signed in' USING ERRCODE = '28000'; END IF;
  IF (SELECT count(*) FROM public.kbs_code_tries WHERE user_id = uid AND at > now() - interval '1 hour') >= 10 THEN
    RETURN jsonb_build_object('error', 'too many');
  END IF;
  SELECT user_id INTO lid FROM public.kbs_roles WHERE code = upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  IF lid IS NULL THEN
    INSERT INTO public.kbs_code_tries (user_id) VALUES (uid);
    RETURN jsonb_build_object('error', 'unknown');
  END IF;
  IF lid = uid THEN RAISE EXCEPTION 'that is your own code' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.kbs_members (member_id, leader_id) VALUES (uid, lid)
  ON CONFLICT (member_id) DO UPDATE SET leader_id = EXCLUDED.leader_id, joined = now();
  RETURN jsonb_build_object('name', public.kbs_name(lid));
END $$;

CREATE OR REPLACE FUNCTION public.kbs_leave_leader()
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  DELETE FROM public.kbs_members WHERE member_id = auth.uid();
$$;

/* ---------------- Leaders ---------------- */
-- The caller's members with a progress summary (not their answers or journal).
CREATE OR REPLACE FUNCTION public.kbs_my_members()
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM public.kbs_require_role(false);
  RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', u.id,
      'name', coalesce(u.raw_user_meta_data ->> 'name', ''),
      'email', u.email,
      'joined', (extract(epoch FROM m.joined) * 1000)::BIGINT,
      'updated', p.updated,
      'streak', CASE WHEN jsonb_typeof(p.data -> 'streak') = 'number' THEN (p.data ->> 'streak')::NUMERIC::INT ELSE 0 END,
      'done', CASE WHEN jsonb_typeof(p.data -> 'lessons') = 'object' THEN coalesce(
                (SELECT jsonb_agg(e.key) FROM jsonb_each(p.data -> 'lessons') e
                 WHERE jsonb_typeof(e.value) = 'object' AND jsonb_typeof(e.value -> 'done') = 'number'
                   AND (e.value ->> 'done')::NUMERIC > 0), '[]'::JSONB) ELSE '[]'::JSONB END,
      'read', CASE WHEN jsonb_typeof(p.data -> 'reading' -> 'done') = 'object'
                THEN (SELECT count(*) FROM jsonb_object_keys(p.data -> 'reading' -> 'done')) ELSE 0 END
    ) ORDER BY p.updated DESC NULLS LAST), '[]'::JSONB)
    FROM public.kbs_members m
    JOIN auth.users u ON u.id = m.member_id
    LEFT JOIN public.kbs_progress p ON p.user_id = m.member_id
    WHERE m.leader_id = auth.uid());
END $$;

CREATE OR REPLACE FUNCTION public.kbs_remove_member(p_member UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM public.kbs_require_role(false);
  DELETE FROM public.kbs_members WHERE member_id = p_member AND leader_id = auth.uid();
END $$;

/* ---------------- Admins ---------------- */
-- Leaders and admins with their member counts.
-- Earlier versions also returned "twoStep"; the return type is unchanged (JSONB).
CREATE OR REPLACE FUNCTION public.kbs_team()
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM public.kbs_require_role(true);
  RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object(
      'email', u.email,
      'name', coalesce(u.raw_user_meta_data ->> 'name', ''),
      'role', r.role,
      'members', (SELECT count(*) FROM public.kbs_members m WHERE m.leader_id = r.user_id),
      'self', r.user_id = auth.uid()
    ) ORDER BY r.role, u.email), '[]'::JSONB)
    FROM public.kbs_roles r JOIN auth.users u ON u.id = r.user_id);
END $$;

-- Gives a member the role 'leader' or 'admin', or removes it (p_role NULL).
-- Removing a leader also releases their members, who can then join another cell.
CREATE OR REPLACE FUNCTION public.kbs_set_role(p_email TEXT, p_role TEXT)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE target UUID;
BEGIN
  PERFORM public.kbs_require_role(true);
  IF p_role IS NOT NULL AND p_role NOT IN ('leader', 'admin') THEN
    RAISE EXCEPTION 'role must be leader or admin' USING ERRCODE = '22023';
  END IF;
  SELECT id INTO target FROM auth.users WHERE lower(email) = lower(btrim(coalesce(p_email, '')));
  IF target IS NULL THEN RAISE EXCEPTION 'no account with that email' USING ERRCODE = '22023'; END IF;
  IF target = auth.uid() THEN RAISE EXCEPTION 'you can''t change your own role' USING ERRCODE = '22023'; END IF;
  IF p_role IS NULL THEN
    DELETE FROM public.kbs_roles WHERE user_id = target;
  ELSE
    INSERT INTO public.kbs_roles (user_id, role) VALUES (target, p_role)
    ON CONFLICT (user_id) DO UPDATE SET role = EXCLUDED.role;
  END IF;
END $$;

-- Makes a new leader access code: 8 letters and digits, without look-alikes (0/O, 1/I).
CREATE OR REPLACE FUNCTION public.kbs_new_access_code(p_note TEXT)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  abc CONSTANT TEXT := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  b BYTEA;
  c TEXT;
  i INT;
BEGIN
  PERFORM public.kbs_require_role(true);
  LOOP
    b := uuid_send(gen_random_uuid());
    c := '';
    -- Bytes 6 and 8 of a v4 UUID carry fixed version bits, so use the random ones.
    FOREACH i IN ARRAY ARRAY[0, 1, 2, 3, 4, 5, 10, 11] LOOP
      c := c || substr(abc, get_byte(b, i) % 32 + 1, 1);
    END LOOP;
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.kbs_access_codes WHERE code = c);
  END LOOP;
  INSERT INTO public.kbs_access_codes (code, note, created_by) VALUES (c, left(btrim(coalesce(p_note, '')), 80), auth.uid());
  RETURN c;
END $$;

-- The 100 newest access codes, with who used each one.
CREATE OR REPLACE FUNCTION public.kbs_access_codes()
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM public.kbs_require_role(true);
  RETURN (SELECT coalesce(jsonb_agg(x ORDER BY x ->> 'created' DESC), '[]'::JSONB) FROM (
    SELECT jsonb_build_object(
      'code', a.code,
      'note', a.note,
      'created', (extract(epoch FROM a.created) * 1000)::BIGINT,
      'used', (extract(epoch FROM a.used) * 1000)::BIGINT,
      'usedBy', CASE WHEN a.used_by IS NOT NULL THEN public.kbs_name(a.used_by) END) AS x
    FROM public.kbs_access_codes a ORDER BY a.created DESC LIMIT 100) t);
END $$;

-- Deletes an access code nobody has used yet.
CREATE OR REPLACE FUNCTION public.kbs_delete_access_code(p_code TEXT)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM public.kbs_require_role(true);
  DELETE FROM public.kbs_access_codes WHERE code = upper(btrim(coalesce(p_code, ''))) AND used_by IS NULL;
END $$;

/* ---------------- Who can call what ---------------- */
REVOKE EXECUTE ON FUNCTION public.kbs_require_role(BOOLEAN), public.kbs_name(UUID), public.kbs_me(),
  public.kbs_activate_leader(TEXT), public.kbs_join_leader(TEXT), public.kbs_leave_leader(),
  public.kbs_my_members(), public.kbs_remove_member(UUID), public.kbs_team(), public.kbs_set_role(TEXT, TEXT),
  public.kbs_new_access_code(TEXT), public.kbs_access_codes(), public.kbs_delete_access_code(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.kbs_me(), public.kbs_activate_leader(TEXT), public.kbs_join_leader(TEXT),
  public.kbs_leave_leader(), public.kbs_my_members(), public.kbs_remove_member(UUID), public.kbs_team(),
  public.kbs_set_role(TEXT, TEXT), public.kbs_new_access_code(TEXT), public.kbs_access_codes(),
  public.kbs_delete_access_code(TEXT) TO authenticated;
-- kbs_require_role and kbs_name run inside the functions above, as their owner.
-- Supabase grants EXECUTE on new public functions to "authenticated" directly,
-- so revoking from PUBLIC alone isn't enough: take the helpers away from it too.
REVOKE EXECUTE ON FUNCTION public.kbs_require_role(BOOLEAN), public.kbs_name(UUID) FROM authenticated;
