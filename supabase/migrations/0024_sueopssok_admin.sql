-- 0024 — 수업쏙(sueopssok) 관리자, 공지, 문의, 앱 설정.
--
-- 관리자 함수는 두 가지를 함수 안에서 함께 본다: 관리자 표(sq_admins)에 있는지, Google OTP 까지 넣었는지(aal2).
--   - 관리자에게도 학생 이름과 수업 내용은 주지 않는다. 개수만 센다.
--   - 선생님의 회원 정보는 가려서 주고, 가리지 않은 것을 보면 이유와 때를 남긴다.
--   - 오류 코드: SQ006 관리자가 아님, SQ007 OTP 를 넣어야 함. 나머지는 0021 과 같다.
-- 관리자 등록은 화면에 없다. SQL 로만 한다(sueopssok 저장소의 docs/servers.md).
-- 앱 쪽 코드와 시험은 sueopssok 저장소의 src/data/remote/, supabase/admin.test.ts 에 있다.

-- ---------------------------------------------------------------------------
-- 1. 표
-- ---------------------------------------------------------------------------

create table public.sq_admins (
  user_id uuid primary key references auth.users on delete cascade,
  created_at timestamptz not null default now()
);

-- 관리자가 한 일. 고치지 않고 쌓기만 한다. 선생님이 탈퇴하면 누구였는지는 지워지고 한 일만 남는다
create table public.sq_admin_log (
  id bigint generated always as identity primary key,
  admin_id uuid references auth.users on delete set null,
  action text not null check (action in ('reveal', 'stop', 'resume', 'config', 'notice', 'answer')),
  member_id uuid references public.sq_members on delete set null,
  detail text not null default '' check (char_length(detail) <= 300),
  created_at timestamptz not null default now()
);
create index sq_admin_log_member_idx on public.sq_admin_log (member_id);
create index sq_admin_log_admin_idx on public.sq_admin_log (admin_id);

create table public.sq_notices (
  id text primary key check (id ~ '^[0-9a-f]{32}$'),
  title text not null check (char_length(title) between 1 and 60),
  body text not null check (char_length(body) between 1 and 2000),
  place text not null check (place in ('popup', 'list')),
  audience text not null check (audience in ('all', 'android', 'ios')),
  starts_at timestamptz not null,
  ends_at timestamptz not null check (ends_at > starts_at),
  created_at timestamptz not null default now()
);
create index sq_notices_ends_idx on public.sq_notices (ends_at);

-- 누가 어떤 공지 창을 봤는지. 창은 한 사람에게 한 번만 뜬다
create table public.sq_notice_seen (
  user_id uuid not null references public.sq_members on delete cascade,
  notice_id text not null references public.sq_notices on delete cascade,
  primary key (user_id, notice_id)
);
create index sq_notice_seen_notice_idx on public.sq_notice_seen (notice_id);

-- 선생님이 수업쏙에 보낸 문의(학부모의 체험 문의와 다르다)
create table public.sq_questions (
  id text primary key check (id ~ '^[0-9a-f]{32}$'),
  user_id uuid not null references public.sq_members on delete cascade,
  kind text not null check (kind in ('error', 'howto', 'pay', 'etc')),
  body text not null check (char_length(body) between 1 and 1000),
  app text not null default '' check (char_length(app) <= 40),
  screen text not null default '' check (char_length(screen) <= 40),
  state text not null default 'new' check (state in ('new', 'working', 'done')),
  answer text not null default '' check (char_length(answer) <= 2000),
  answered_at timestamptz,
  -- 답을 선생님이 열어 봤는지
  seen boolean not null default false,
  created_at timestamptz not null default now()
);
create index sq_questions_user_idx on public.sq_questions (user_id, created_at desc);
create index sq_questions_state_idx on public.sq_questions (state, created_at desc);

alter table public.sq_admins enable row level security;
alter table public.sq_admin_log enable row level security;
alter table public.sq_notices enable row level security;
alter table public.sq_notice_seen enable row level security;
alter table public.sq_questions enable row level security;
revoke all on public.sq_admins, public.sq_admin_log, public.sq_notices, public.sq_notice_seen, public.sq_questions from anon, authenticated;

-- 어떤 앱을 쓰는지. 업데이트를 막기 전에 몇 명이 옛 버전인지 본다
alter table public.sq_members
  add column platform text check (platform in ('web', 'android', 'ios')),
  add column app_version text check (char_length(app_version) <= 20);

insert into public.sq_app_config (key, value, description) values
  ('latest_version_android', '"0"', '스토어에 있는 안드로이드 앱 버전. 이보다 낮으면 업데이트를 권한다'),
  ('latest_version_ios', '"0"', '스토어에 있는 iPhone 앱 버전. 이보다 낮으면 업데이트를 권한다'),
  ('release_notes', '""', '새 버전에서 바뀐 것. 한 줄에 하나씩')
on conflict (key) do nothing;

-- 관리자 화면이 세는 것: 마친 수업
create index sq_rows_done_idx on public.sq_rows ((data ->> 'date')) where kind = 'lessons' and data ->> 'status' = 'done';

-- ---------------------------------------------------------------------------
-- 2. 안에서만 쓰는 함수
-- ---------------------------------------------------------------------------

-- 부른 사람이 OTP 까지 넣은 관리자면 id 를, 아니면 오류를 낸다
create function public.sq_admin()
returns uuid
language plpgsql stable security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
begin
  if me is null or not exists (select 1 from public.sq_admins a where a.user_id = me) then
    raise exception 'not an admin' using errcode = 'SQ006';
  end if;
  if coalesce(auth.jwt() ->> 'aal', '') <> 'aal2' then raise exception 'otp required' using errcode = 'SQ007'; end if;
  return me;
end;
$$;

create function public.sq_admin_note(p_action text, p_member uuid, p_detail text)
returns void
language sql security definer set search_path = ''
as $$ insert into public.sq_admin_log (admin_id, action, member_id, detail) values (auth.uid(), p_action, p_member, left(p_detail, 300)); $$;

create function public.sq_today()
returns date
language sql stable set search_path = ''
as $$ select (now() at time zone 'Asia/Seoul')::date; $$;

-- 선생님 정보의 과목. 기록은 앱이 준 모양 그대로라 목록이 아닐 수 있다. 그대로 주면 관리자 화면이 멈춘다
create function public.sq_subjects(p_profile jsonb)
returns jsonb
language sql immutable set search_path = ''
as $$ select case when jsonb_typeof(p_profile -> 'subjects') = 'array' then p_profile -> 'subjects' else '[]'::jsonb end; $$;

-- 버전을 크기로 견준다. 1.2 와 1.2.0 은 같다
create function public.sq_version(p_text text)
returns int[]
language sql immutable set search_path = ''
as $$
  select array[split_part(p_text, '.', 1)::int, coalesce(nullif(split_part(p_text, '.', 2), ''), '0')::int, coalesce(nullif(split_part(p_text, '.', 3), ''), '0')::int];
$$;

-- 관리자가 보는 문의 한 줄
create function public.sq_question_json(q public.sq_questions)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('id', q.id, 'kind', q.kind, 'body', q.body, 'app', q.app, 'screen', q.screen, 'state', q.state,
    'answer', q.answer, 'answeredAt', q.answered_at, 'at', q.created_at);
$$;

create function public.sq_notice_json(n public.sq_notices)
returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_build_object('id', n.id, 'title', n.title, 'body', n.body, 'place', n.place, 'audience', n.audience, 'startsAt', n.starts_at, 'endsAt', n.ends_at);
$$;

-- ---------------------------------------------------------------------------
-- 3. 선생님 앱이 부르는 함수
-- ---------------------------------------------------------------------------

-- 지금 보일 공지와 내 문의. 어떤 앱인지도 함께 남긴다
create function public.sq_news(p_platform text, p_version text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
begin
  if p_platform is null or p_platform not in ('web', 'android', 'ios') or char_length(coalesce(p_version, '')) > 20 then
    raise exception 'invalid value' using errcode = 'SQ003';
  end if;
  -- 앱을 켜 둔 채 쓰면 sq_me 를 다시 부르지 않으므로 쓴 때는 여기서도 남긴다
  update public.sq_members set last_seen_at = now()
    where user_id = me and last_seen_at < now() - interval '1 hour';
  -- 앱과 웹을 같이 쓰면 앱을 남긴다. 웹이 덮으면 옛 버전을 막을 때 세는 수에서 빠진다
  update public.sq_members set platform = p_platform, app_version = nullif(p_version, '')
    where user_id = me and (platform, app_version) is distinct from (p_platform, nullif(p_version, ''))
      and (p_platform <> 'web' or platform is null);
  return jsonb_build_object(
    'notices', (
      select coalesce(jsonb_agg(public.sq_notice_json(n) || jsonb_build_object('seen', s.user_id is not null) order by n.starts_at desc, n.id), '[]'::jsonb)
      from public.sq_notices n
      left join public.sq_notice_seen s on s.notice_id = n.id and s.user_id = me
      where now() >= n.starts_at and now() < n.ends_at and n.audience in ('all', p_platform)
    ),
    'questions', (
      select coalesce(jsonb_agg(q.item order by q.created_at desc), '[]'::jsonb)
      from (
        select public.sq_question_json(x) || jsonb_build_object('seen', x.seen) as item, x.created_at
        from public.sq_questions x where x.user_id = me order by x.created_at desc limit 50
      ) q
    )
  );
end;
$$;

-- 공지 창을 확인했다. 두 번 눌러도 같다
create function public.sq_see_notice(p_id text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
begin
  insert into public.sq_notice_seen (user_id, notice_id)
    select me, n.id from public.sq_notices n where n.id = p_id
    on conflict do nothing;
end;
$$;

-- 답을 읽었다. 화면에 있던 답이 그사이 고쳐졌으면(p_answered_at 이 다르면) 읽은 것으로 하지 않는다
create function public.sq_see_answer(p_id text, p_answered_at timestamptz)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
begin
  update public.sq_questions set seen = true where id = p_id and user_id = me and answered_at = p_answered_at and not seen;
end;
$$;

-- 문의를 보낸다. p_id 가 같으면 여러 번 보내도 하나다.
-- 돌려주는 값: saved 저장함, full 오늘 보낼 수 있는 수(10개)를 넘음, used 같은 번호로 다른 글이 이미 있음(새 번호로 다시 보낸다)
create function public.sq_ask(p_id text, p_kind text, p_body text, p_app text, p_screen text)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
begin
  perform pg_advisory_xact_lock(hashtextextended('sq_ask:' || me::text, 0));
  if exists (select 1 from public.sq_questions q where q.id = p_id and q.user_id = me) then
    -- 응답을 못 받은 뒤 글이 달라졌으면 고친 것인지 새 문의인지 알 수 없다. 앞의 것을 덮지 않는다
    return case when exists (select 1 from public.sq_questions q where q.id = p_id and q.kind = p_kind and q.body = btrim(p_body)) then 'saved' else 'used' end;
  end if;
  if (select count(*) from public.sq_questions q where q.user_id = me and q.created_at > now() - interval '1 day') >= 10 then
    return 'full';
  end if;
  insert into public.sq_questions (id, user_id, kind, body, app, screen)
    values (p_id, me, p_kind, btrim(p_body), coalesce(p_app, ''), coalesce(p_screen, ''));
  return 'saved';
exception when check_violation or not_null_violation or unique_violation then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

-- 0021 의 것에 새 버전과 바뀐 것을 더한다. 옛 앱은 모르는 칸을 버린다
create or replace function public.sq_app_policy(p_platform text)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'minVersion', coalesce((select c.value from public.sq_app_config c where c.key = 'min_version_' || p_platform), '"0"'::jsonb),
    'latestVersion', coalesce((select c.value from public.sq_app_config c where c.key = 'latest_version_' || p_platform), '"0"'::jsonb),
    'releaseNotes', coalesce((select c.value from public.sq_app_config c where c.key = 'release_notes'), '""'::jsonb),
    'maintenance', (select c.value from public.sq_app_config c where c.key = 'maintenance'),
    'freeStudents', (select c.value from public.sq_app_config c where c.key = 'free_students'),
    'showTools', (select c.value from public.sq_app_config c where c.key = 'show_tools'),
    'billingOpen', (select c.value from public.sq_app_config c where c.key = 'billing_open')
  );
$$;

-- 0021 의 것에서 한 가지만 바꾼다: 수업쏙 관리자의 로그인 계정도 남긴다
create or replace function public.sq_leave()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
  was_member int;
begin
  delete from public.sq_members where user_id = me;
  get diagnostics was_member = row_count;
  if was_member = 1
    and not exists (select 1 from public.admins a where a.user_id = me)
    and not exists (select 1 from public.lc_admins a where a.user_id = me)
    and not exists (select 1 from public.sq_admins a where a.user_id = me)
    and not exists (select 1 from public.lc_devices d where d.id = me)
  then
    delete from auth.users where id = me;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. 관리자 화면이 부르는 함수
-- ---------------------------------------------------------------------------

-- 관리자 표에 있는지만 답한다. OTP 를 넣기 전에 화면이 무엇을 보일지 정하는 데 쓴다
create function public.sq_admin_known()
returns boolean
language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.sq_admins a where a.user_id = auth.uid()); $$;

create function public.sq_admin_dashboard()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  today date := public.sq_today();
begin
  perform public.sq_admin();
  return jsonb_build_object(
    'members', (select count(*) from public.sq_members),
    'joinedToday', (select count(*) from public.sq_members m where (m.joined_at at time zone 'Asia/Seoul')::date = today),
    'joinedYesterday', (select count(*) from public.sq_members m where (m.joined_at at time zone 'Asia/Seoul')::date = today - 1),
    'doneToday', (select count(*) from public.sq_rows r where r.kind = 'lessons' and r.data ->> 'status' = 'done' and r.data ->> 'date' = today::text),
    'doneYesterday', (select count(*) from public.sq_rows r where r.kind = 'lessons' and r.data ->> 'status' = 'done' and r.data ->> 'date' = (today - 1)::text),
    'activeWeek', (select count(*) from public.sq_members m where m.last_seen_at > now() - interval '7 days'),
    'newQuestions', (select count(*) from public.sq_questions q where q.state = 'new'),
    'withStudent', (select count(*) from public.sq_members m where exists (select 1 from public.sq_rows r where r.user_id = m.user_id and r.kind = 'students' and r.data is not null)),
    'withDone', (select count(*) from public.sq_members m where exists (select 1 from public.sq_rows r where r.user_id = m.user_id and r.kind = 'lessons' and r.data ->> 'status' = 'done')),
    'withNotice', (select count(*) from public.sq_members m where exists (
      select 1 from public.sq_rows r where r.user_id = m.user_id
        and ((r.kind = 'lessons' and r.data ->> 'sentAt' is not null) or (r.kind = 'bills' and jsonb_typeof(r.data -> 'notices') = 'array' and r.data -> 'notices' <> '[]'::jsonb))))
  );
end;
$$;

-- 선생님 목록. 보이는 이름(선생님 정보의 이름)으로만 찾는다. 회원 정보의 이름·번호·이메일로는 찾지 못한다
create function public.sq_admin_teachers(p_search text, p_state text, p_skip int)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  word text := btrim(coalesce(p_search, ''));
begin
  perform public.sq_admin();
  if char_length(word) > 40 or p_state is null or p_state not in ('all', 'active', 'stopped') then
    raise exception 'invalid value' using errcode = 'SQ003';
  end if;
  return (
    with found as (
      select m.user_id, m.state, m.last_seen_at, p.data as profile
      from public.sq_members m
      left join public.sq_rows p on p.user_id = m.user_id and p.kind = 'profile' and p.id = 'me'
      where (p_state = 'all' or m.state = p_state) and (word = '' or position(lower(word) in lower(p.data ->> 'name')) > 0)
    ), page as (
      select * from found order by last_seen_at desc, user_id offset greatest(coalesce(p_skip, 0), 0) limit 40
    )
    select jsonb_build_object(
      'total', (select count(*) from found),
      'items', coalesce(jsonb_agg(jsonb_build_object(
        'id', page.user_id, 'name', coalesce(page.profile ->> 'name', ''), 'subjects', public.sq_subjects(page.profile), 'state', page.state, 'seenAt', page.last_seen_at,
        'students', (select count(*) from public.sq_rows r where r.user_id = page.user_id and r.kind = 'students' and r.data is not null)
      ) order by page.last_seen_at desc, page.user_id), '[]'::jsonb)
    ) from page
  );
end;
$$;

-- 가운데를 가린 회원 정보. 짧아도 전부 보이지 않게 한 글자는 꼭 가린다
create function public.sq_mask(p_text text, p_kind text)
returns text
language sql immutable set search_path = ''
as $$
  select case p_kind
    when 'name' then case when char_length(p_text) > 1 then left(p_text, 1) else '' end || repeat('*', greatest(char_length(p_text) - 2, 1)) || case when char_length(p_text) > 2 then right(p_text, 1) else '' end
    when 'phone' then left(p_text, 3) || '-****-' || right(p_text, 4)
    else left(p_text, greatest(least(char_length(split_part(p_text, '@', 1)) - 1, 2), 0)) || '**@' || split_part(p_text, '@', 2)
  end;
$$;

create function public.sq_admin_teacher(p_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  return (
    select jsonb_build_object(
      'id', m.user_id, 'name', coalesce(p.data ->> 'name', ''), 'subjects', public.sq_subjects(p.data), 'state', m.state, 'seenAt', m.last_seen_at, 'joinedAt', m.joined_at,
      'member', jsonb_build_object('name', public.sq_mask(m.name, 'name'), 'phone', public.sq_mask(m.phone, 'phone'), 'email', public.sq_mask(m.email, 'email')),
      'providers', (select coalesce(jsonb_agg(distinct i.provider), '[]'::jsonb) from auth.identities i where i.user_id = m.user_id),
      'marketing', m.marketing, 'platform', m.platform, 'version', m.app_version,
      'agreedAt', (select max(c.created_at) from public.sq_consents c where c.user_id = m.user_id and c.kind = 'terms' and c.agreed),
      'students', (select count(*) from public.sq_rows r where r.user_id = m.user_id and r.kind = 'students' and r.data is not null),
      'done', (select count(*) from public.sq_rows r where r.user_id = m.user_id and r.kind = 'lessons' and r.data ->> 'status' = 'done'),
      'questions', (select count(*) from public.sq_questions q where q.user_id = m.user_id),
      'log', (
        select coalesce(jsonb_agg(jsonb_build_object('action', l.action, 'detail', l.detail, 'at', l.created_at) order by l.id desc), '[]'::jsonb)
        from (select * from public.sq_admin_log x where x.member_id = m.user_id order by x.id desc limit 10) l
      )
    )
    from public.sq_members m
    left join public.sq_rows p on p.user_id = m.user_id and p.kind = 'profile' and p.id = 'me'
    where m.user_id = p_id
  );
end;
$$;

-- 가리지 않은 회원 정보. 이유가 있어야 하고, 본 것이 남는다
create function public.sq_admin_reveal(p_id uuid, p_reason text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  shown jsonb;
begin
  perform public.sq_admin();
  if char_length(btrim(coalesce(p_reason, ''))) not between 2 and 100 then raise exception 'invalid value' using errcode = 'SQ003'; end if;
  select jsonb_build_object('name', m.name, 'phone', m.phone, 'email', m.email) into shown from public.sq_members m where m.user_id = p_id;
  if shown is not null then perform public.sq_admin_note('reveal', p_id, btrim(p_reason)); end if;
  return shown;
end;
$$;

-- 계정을 멈추거나 다시 연다. 기록은 지우지 않는다
create function public.sq_admin_set_state(p_id uuid, p_state text, p_reason text)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  if p_state is null or p_state not in ('active', 'stopped') or char_length(btrim(coalesce(p_reason, ''))) not between 2 and 100 then
    raise exception 'invalid value' using errcode = 'SQ003';
  end if;
  update public.sq_members set state = p_state where user_id = p_id and state <> p_state;
  if found then perform public.sq_admin_note(case p_state when 'stopped' then 'stop' else 'resume' end, p_id, btrim(p_reason)); end if;
end;
$$;

-- 문의 목록. p_member 를 주면 그 선생님 것만
create function public.sq_admin_questions(p_state text, p_member uuid, p_skip int)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  return jsonb_build_object(
    'counts', (select jsonb_build_object('new', count(*) filter (where q.state = 'new'), 'working', count(*) filter (where q.state = 'working'), 'done', count(*) filter (where q.state = 'done'))
      from public.sq_questions q where p_member is null or q.user_id = p_member),
    'items', (
      select coalesce(jsonb_agg(page.item order by page.created_at desc, page.id), '[]'::jsonb) from (
        select q.id, q.created_at, public.sq_question_json(q) || jsonb_build_object('teacherId', q.user_id, 'teacher', coalesce(p.data ->> 'name', '')) as item
        from public.sq_questions q
        left join public.sq_rows p on p.user_id = q.user_id and p.kind = 'profile' and p.id = 'me'
        where (p_state is null or q.state = p_state) and (p_member is null or q.user_id = p_member)
        order by q.created_at desc, q.id offset greatest(coalesce(p_skip, 0), 0) limit 40
      ) page
    )
  );
end;
$$;

-- 답을 보내거나 상태만 바꾼다. 답이 바뀌면 선생님에게 다시 새 답으로 보인다
create function public.sq_admin_answer(p_id text, p_state text, p_answer text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  text_now text := btrim(coalesce(p_answer, ''));
begin
  perform public.sq_admin();
  update public.sq_questions q set
      state = p_state,
      seen = case when q.answer is distinct from text_now then false else q.seen end,
      answered_at = case when text_now = '' then null when q.answer is distinct from text_now then now() else q.answered_at end,
      answer = text_now
    where q.id = p_id and (q.state, q.answer) is distinct from (p_state, text_now);
  if found then perform public.sq_admin_note('answer', (select q.user_id from public.sq_questions q where q.id = p_id), p_state); end if;
exception when check_violation or not_null_violation then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

create function public.sq_admin_notices()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  return (select coalesce(jsonb_agg(public.sq_notice_json(n) || jsonb_build_object('seen', (select count(*) from public.sq_notice_seen s where s.notice_id = n.id)) order by n.starts_at desc, n.id), '[]'::jsonb)
    from (select * from public.sq_notices x order by x.starts_at desc, x.id limit 200) n);
end;
$$;

-- 공지를 올리거나 고친다. 같은 id 로 다시 보내도 하나다
create function public.sq_admin_save_notice(p_notice jsonb)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  insert into public.sq_notices as n (id, title, body, place, audience, starts_at, ends_at)
    values (p_notice ->> 'id', btrim(p_notice ->> 'title'), btrim(p_notice ->> 'body'), p_notice ->> 'place', p_notice ->> 'audience',
      (p_notice ->> 'startsAt')::timestamptz, (p_notice ->> 'endsAt')::timestamptz)
    on conflict (id) do update set title = excluded.title, body = excluded.body, place = excluded.place, audience = excluded.audience,
      starts_at = excluded.starts_at, ends_at = excluded.ends_at;
  perform public.sq_admin_note('notice', null, '올림: ' || btrim(p_notice ->> 'title'));
exception when check_violation or not_null_violation or invalid_datetime_format or datetime_field_overflow then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

create function public.sq_admin_remove_notice(p_id text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  removed text;
begin
  perform public.sq_admin();
  delete from public.sq_notices where id = p_id returning title into removed;
  if removed is not null then perform public.sq_admin_note('notice', null, '지움: ' || removed); end if;
end;
$$;

create function public.sq_admin_config()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  return jsonb_build_object(
    'values', (select jsonb_object_agg(c.key, c.value) from public.sq_app_config c),
    'versions', (
      select coalesce(jsonb_agg(jsonb_build_object('platform', v.platform, 'version', v.app_version, 'count', v.total) order by v.platform, v.total desc), '[]'::jsonb)
      from (select m.platform, m.app_version, count(*) as total from public.sq_members m
        where m.platform in ('android', 'ios') and m.app_version is not null and m.last_seen_at > now() - interval '30 days' group by 1, 2) v
    ),
    'log', (
      select coalesce(jsonb_agg(jsonb_build_object('action', l.action, 'detail', l.detail, 'at', l.created_at) order by l.id desc), '[]'::jsonb)
      from (select * from public.sq_admin_log x where x.action = 'config' order by x.id desc limit 20) l
    )
  );
end;
$$;

-- 앱 설정 하나를 바꾼다. 값의 모양이 틀리면 모든 앱이 막힐 수 있어 종류마다 확인한다
create function public.sq_admin_set_config(p_key text, p_value jsonb)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  -- API 로 온 null 은 jsonb 의 null 이 아니라 SQL 의 NULL 이다. 점검 안내를 끌 때 그렇게 온다
  val jsonb := coalesce(p_value, 'null'::jsonb);
  kind text := jsonb_typeof(val);
  body text := val #>> '{}';
  fine boolean;
  app text := substring(p_key from '^(?:min|latest)_version_(.+)$');
  low text;
  high text;
begin
  perform public.sq_admin();
  fine := case
    when p_key ~ '^(min|latest)_version_(android|ios)$' then kind = 'string' and body ~ '^[0-9]{1,4}(\.[0-9]{1,4}){0,2}$'
    when p_key = 'maintenance' then kind = 'null' or (kind = 'string' and char_length(body) between 1 and 300)
    when p_key = 'release_notes' then kind = 'string' and char_length(body) <= 500
    when p_key = 'free_students' then kind = 'number' and body ~ '^[0-9]{1,3}$'
    when p_key in ('show_tools', 'billing_open') then kind = 'boolean'
    else false
  end;
  if fine is not true then raise exception 'invalid value' using errcode = 'SQ003'; end if;
  if app is not null then
    -- 스토어에 없는 버전으로 막으면 업데이트해도 풀리지 않는다. 두 줄을 잠그고 견준다
    perform 1 from public.sq_app_config c where c.key in ('min_version_' || app, 'latest_version_' || app) order by c.key for update;
    low := case when p_key like 'min%' then body else (select c.value #>> '{}' from public.sq_app_config c where c.key = 'min_version_' || app) end;
    high := case when p_key like 'latest%' then body else (select c.value #>> '{}' from public.sq_app_config c where c.key = 'latest_version_' || app) end;
    if public.sq_version(low) > public.sq_version(high) then raise exception 'invalid value' using errcode = 'SQ003'; end if;
  end if;
  update public.sq_app_config set value = val where key = p_key and value is distinct from val;
  if found then perform public.sq_admin_note('config', null, p_key || ' → ' || coalesce(body, '끔')); end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. 실행 권한 — Supabase 는 새 함수를 anon 에게도 열어 주므로 먼저 모두 닫는다
-- ---------------------------------------------------------------------------

revoke all on function
  public.sq_admin(), public.sq_admin_note(text, uuid, text), public.sq_today(), public.sq_question_json(public.sq_questions), public.sq_notice_json(public.sq_notices), public.sq_mask(text, text), public.sq_subjects(jsonb), public.sq_version(text),
  public.sq_news(text, text), public.sq_see_notice(text), public.sq_see_answer(text, timestamptz), public.sq_ask(text, text, text, text, text), public.sq_app_policy(text),
  public.sq_admin_known(), public.sq_admin_dashboard(), public.sq_admin_teachers(text, text, int), public.sq_admin_teacher(uuid), public.sq_admin_reveal(uuid, text),
  public.sq_admin_set_state(uuid, text, text), public.sq_admin_questions(text, uuid, int), public.sq_admin_answer(text, text, text),
  public.sq_admin_notices(), public.sq_admin_save_notice(jsonb), public.sq_admin_remove_notice(text), public.sq_admin_config(), public.sq_admin_set_config(text, jsonb)
from public, anon, authenticated;

grant execute on function
  public.sq_news(text, text), public.sq_see_notice(text), public.sq_see_answer(text, timestamptz), public.sq_ask(text, text, text, text, text),
  public.sq_admin_known(), public.sq_admin_dashboard(), public.sq_admin_teachers(text, text, int), public.sq_admin_teacher(uuid), public.sq_admin_reveal(uuid, text),
  public.sq_admin_set_state(uuid, text, text), public.sq_admin_questions(text, uuid, int), public.sq_admin_answer(text, text, text),
  public.sq_admin_notices(), public.sq_admin_save_notice(jsonb), public.sq_admin_remove_notice(text), public.sq_admin_config(), public.sq_admin_set_config(text, jsonb)
to authenticated;
grant execute on function public.sq_app_policy(text) to anon, authenticated;
