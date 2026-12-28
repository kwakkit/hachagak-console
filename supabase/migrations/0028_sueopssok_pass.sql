-- 수업쏙 월 이용권. 결제는 스토어 계정이 생긴 뒤에 붙인다. 여기서는 상태를 둘 곳과 읽는 쪽만 만든다.
-- 이 표에 쓰는 함수는 아직 없다. 구매를 스토어에 확인하는 Edge Function 을 만들 때 같이 더한다.

create table public.sq_passes (
  user_id uuid primary key references public.sq_members on delete cascade,
  -- 이때까지 쓸 수 있다. 스토어가 결제를 다시 시도하는 동안도 들어 있다
  until timestamptz not null,
  -- 자동 결제가 안 돼 스토어가 다시 시도하는 중
  failing boolean not null default false,
  -- 해지하지 않아 다음 달에도 이어지는지
  renews boolean not null default true,
  store text not null check (store in ('play', 'appstore')),
  updated_at timestamptz not null default now()
);
alter table public.sq_passes enable row level security;
revoke all on public.sq_passes from anon, authenticated;

create function public.sq_has_pass(p_user uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.sq_passes p where p.user_id = p_user and p.until > now());
$$;

-- 0021 의 것에 이용권을 더한다. 산 적이 없으면 null
create or replace function public.sq_member_json(p_user uuid)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'name', m.name, 'phone', m.phone, 'email', m.email, 'marketing', m.marketing, 'state', m.state,
    'joinedAt', m.joined_at,
    'agreedAt', (select max(c.created_at) from public.sq_consents c where c.user_id = m.user_id and c.kind = 'terms' and c.agreed),
    'pass', (select jsonb_build_object('until', p.until, 'failing', p.failing, 'renews', p.renews, 'store', p.store) from public.sq_passes p where p.user_id = m.user_id)
  )
  from public.sq_members m where m.user_id = p_user;
$$;

-- ---------------------------------------------------------------------------
-- 공지를 무료·유료 선생님에게만 보내기
-- ---------------------------------------------------------------------------

alter table public.sq_notices drop constraint sq_notices_audience_check;
alter table public.sq_notices add constraint sq_notices_audience_check check (audience in ('all', 'android', 'ios', 'free', 'paid'));

-- 0024 의 것에서 받는 사람에 무료·유료를 더한다
create or replace function public.sq_news(p_platform text, p_version text)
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
      where now() >= n.starts_at and now() < n.ends_at
        and n.audience in ('all', p_platform, case when public.sq_has_pass(me) then 'paid' else 'free' end)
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

-- ---------------------------------------------------------------------------
-- 관리자 화면
-- ---------------------------------------------------------------------------

-- 0024 의 것에서 무료·유료로 거르기와 유료 표시를 더한다. 멈춘 계정은 '멈춤'에서만 센다
create or replace function public.sq_admin_teachers(p_search text, p_state text, p_skip int)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  word text := btrim(coalesce(p_search, ''));
begin
  perform public.sq_admin();
  if char_length(word) > 40 or p_state is null or p_state not in ('all', 'active', 'stopped', 'free', 'paid') then
    raise exception 'invalid value' using errcode = 'SQ003';
  end if;
  return (
    with found as (
      select m.user_id, m.state, m.last_seen_at, p.data as profile, public.sq_has_pass(m.user_id) as paid
      from public.sq_members m
      left join public.sq_rows p on p.user_id = m.user_id and p.kind = 'profile' and p.id = 'me'
      where (word = '' or position(lower(word) in lower(p.data ->> 'name')) > 0)
        and case when p_state in ('free', 'paid') then m.state = 'active' and public.sq_has_pass(m.user_id) = (p_state = 'paid') else p_state in ('all', m.state) end
    ), page as (
      select * from found order by last_seen_at desc, user_id offset greatest(coalesce(p_skip, 0), 0) limit 40
    )
    select jsonb_build_object(
      'total', (select count(*) from found),
      'items', coalesce(jsonb_agg(jsonb_build_object(
        'id', page.user_id, 'name', coalesce(page.profile ->> 'name', ''), 'subjects', public.sq_subjects(page.profile), 'state', page.state, 'seenAt', page.last_seen_at, 'paid', page.paid,
        'students', (select count(*) from public.sq_rows r where r.user_id = page.user_id and r.kind = 'students' and r.data is not null)
      ) order by page.last_seen_at desc, page.user_id), '[]'::jsonb)
    ) from page
  );
end;
$$;

-- 0024 의 것에 이용권을 더한다
create or replace function public.sq_admin_teacher(p_id uuid)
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
      'paid', public.sq_has_pass(m.user_id),
      'passUntil', (select s.until from public.sq_passes s where s.user_id = m.user_id),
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

-- 0027 의 것에 유료 선생님 수를 더한다
create or replace function public.sq_admin_dashboard()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  today date := public.sq_today();
begin
  perform public.sq_admin();
  return jsonb_build_object(
    'members', (select count(*) from public.sq_members),
    'paid', (select count(*) from public.sq_passes p where p.until > now()),
    'joinedToday', (select count(*) from public.sq_members m where (m.joined_at at time zone 'Asia/Seoul')::date = today),
    'joinedYesterday', (select count(*) from public.sq_members m where (m.joined_at at time zone 'Asia/Seoul')::date = today - 1),
    'doneToday', (select count(*) from public.sq_rows r where r.kind = 'lessons' and r.data ->> 'status' = 'done' and r.data ->> 'date' = today::text),
    'doneYesterday', (select count(*) from public.sq_rows r where r.kind = 'lessons' and r.data ->> 'status' = 'done' and r.data ->> 'date' = (today - 1)::text),
    'activeWeek', (select count(*) from public.sq_members m where m.last_seen_at > now() - interval '7 days'),
    'newQuestions', (select count(*) from public.sq_questions q where q.state = 'new') + (select count(*) from public.sq_site_questions q where q.state = 'new' and q.kind <> 'release'),
    'withStudent', (select count(*) from public.sq_members m where exists (select 1 from public.sq_rows r where r.user_id = m.user_id and r.kind = 'students' and r.data is not null)),
    'withDone', (select count(*) from public.sq_members m where exists (select 1 from public.sq_rows r where r.user_id = m.user_id and r.kind = 'lessons' and r.data ->> 'status' = 'done')),
    'withNotice', (select count(*) from public.sq_members m where exists (
      select 1 from public.sq_rows r where r.user_id = m.user_id
        and ((r.kind = 'lessons' and r.data ->> 'sentAt' is not null) or (r.kind = 'bills' and jsonb_typeof(r.data -> 'notices') = 'array' and r.data -> 'notices' <> '[]'::jsonb)))),
    'openErrors', (select count(*) from public.sq_errors e where e.state = 'open'),
    'urgentErrors', (select count(*) from public.sq_errors e where e.state = 'open' and e.level = 'urgent'),
    'parentFails', (select count(*) from public.sq_error_reports r where r.kind = 'parent' and (r.created_at at time zone 'Asia/Seoul')::date = today),
    'watchedAt', (select j.ran_at from public.sq_jobs j where j.name = 'watch'),
    'now', now()
  );
end;
$$;

-- 실행 권한 — 새 함수는 안에서만 쓴다. 고친 함수의 권한은 그대로 남는다
revoke all on function public.sq_has_pass(uuid) from public, anon, authenticated;
