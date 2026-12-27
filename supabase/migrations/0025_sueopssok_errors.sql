-- 0025 — 수업쏙(sueopssok) 오류 감시.
--
-- 화면이 보낸 오류를 짧게 모으고(sq_error_reports), 10분마다 도는 감시가 할 일이 있는 것만 정리한다(sq_errors).
--   - 이름·연락처·수업 내용·주소의 비밀 번호는 받지 않는다. 정해 둔 말과 모양이 아니면 버린다.
--   - 정기 작업은 끝나면 sq_jobs 에 때를 남긴다. 감시가 그것을 보고 멈춘 것을 찾는다.
--   - 감시가 멈추면 스스로 알릴 수 없다. 관리자 화면이 마지막으로 돈 때를 보인다.
-- 앱 쪽 코드와 시험은 sueopssok 저장소의 src/data/remote/report.ts, supabase/errors.test.ts 에 있다.

-- ---------------------------------------------------------------------------
-- 1. 표
-- ---------------------------------------------------------------------------

-- 화면이 보낸 오류 한 번. 14일만 둔다
create table public.sq_error_reports (
  id bigint generated always as identity primary key,
  -- screen 화면이 멈춤, save 서버에 맞추지 못함, reject 서버가 기록 몇 줄을 받지 않음, parent 학부모 링크를 열지 못함
  kind text not null check (kind in ('screen', 'save', 'reject', 'parent')),
  code text not null check (char_length(code) <= 40),
  screen text not null check (char_length(screen) <= 60),
  app text not null check (char_length(app) <= 30),
  -- 몇 명이 겪었는지 세는 데만 쓴다. 관리자 화면에는 누구인지 주지 않는다
  user_id uuid references public.sq_members on delete cascade,
  -- 난 때. 서버가 멈춘 동안 난 것은 살아난 뒤 늦게 온다
  created_at timestamptz not null,
  received_at timestamptz not null default now()
);
create index sq_error_reports_kind_idx on public.sq_error_reports (kind, created_at);
create index sq_error_reports_user_idx on public.sq_error_reports (user_id, kind, received_at);

-- 너무 많이 와서 버린 때. 버린 것을 관리자가 모르고 지나가지 않게 한다
create table public.sq_report_drops (
  kind text primary key,
  dropped_at timestamptz not null default now()
);

-- 관리자가 확인할 오류. 같은 일은 한 줄이다
create table public.sq_errors (
  id bigint generated always as identity primary key,
  key text not null unique,
  kind text not null check (kind in ('screen', 'save', 'reject', 'parent', 'job')),
  -- screen 이면 화면 주소, job 이면 작업 이름
  subject text not null,
  level text not null check (level in ('urgent', 'normal')),
  state text not null default 'open' check (state in ('open', 'done')),
  total int not null,
  people int not null,
  app text not null default '',
  first_at timestamptz not null,
  last_at timestamptz not null,
  done_at timestamptz,
  -- 관리자가 보고 해결한 마지막 때. 이 뒤에 난 것만 다시 센다. 해결을 누르는 사이 난 것을 놓치지 않게 done_at 과 따로 둔다
  closed_to timestamptz
);
create index sq_errors_state_idx on public.sq_errors (state, last_at desc);

create table public.sq_error_log (
  id bigint generated always as identity primary key,
  error_id bigint not null references public.sq_errors on delete cascade,
  -- opened 처음 났거나 다시 남, grew 두 배로 늘어남, done 관리자가 해결로 표시, recovered 저절로 풀림
  what text not null check (what in ('opened', 'grew', 'done', 'recovered')),
  total int not null,
  created_at timestamptz not null default now()
);
create index sq_error_log_error_idx on public.sq_error_log (error_id);

create table public.sq_jobs (
  name text primary key,
  every_minutes int not null,
  ran_at timestamptz not null default now()
);
insert into public.sq_jobs (name, every_minutes) values ('watch', 10), ('nightly', 1440);

alter table public.sq_error_reports enable row level security;
alter table public.sq_report_drops enable row level security;
alter table public.sq_errors enable row level security;
alter table public.sq_error_log enable row level security;
alter table public.sq_jobs enable row level security;
revoke all on public.sq_error_reports, public.sq_report_drops, public.sq_errors, public.sq_error_log, public.sq_jobs from anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2. 화면이 부르는 함수
-- ---------------------------------------------------------------------------

-- 로그인하지 않은 학부모 화면도 부른다. p_ago 는 난 지 몇 초 지났는지다.
-- 많이 보내면 버리고 때만 남긴다: 종류마다 한 선생님 1시간 30번, 로그인하지 않은 쪽은 모두 합쳐 200번
create function public.sq_report(p_kind text, p_code text, p_screen text, p_app text, p_ago int default 0)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := (select m.user_id from public.sq_members m where m.user_id = auth.uid());
  -- 화면 주소에 쓰는 말. 모르는 말이 있으면 주소를 비운다. 학부모 링크의 비밀 번호가 섞이지 않게 한다
  words constant text[] := array['home', 'start', 'schedule', 'month', 'new', 'lessons', 'finish', 'message', 'move', 'route', 'notices', 'makeups', 'times',
    'students', 'edit', 'hello', 'remaining', 'bulk', 'inquiries', 'fees', 'notice', 'pay', 'pick', 'settings', 'absence', 'alerts', 'intro', 'preview',
    'member', 'messages', 'news', 'ask', 'questions', 'profile', 'plan', 'calendar', 'p', 'fee', 'makeup', 't', 'login', 'help', 'left', 'terms', 'privacy',
    'admin', 'teachers', 'config', 'update', 'errors', ':id'];
  parts text[] := string_to_array(ltrim(coalesce(p_screen, ''), '/'), '/');
  recent int;
begin
  if p_kind is null or p_kind not in ('screen', 'save', 'reject', 'parent') then raise exception 'invalid value' using errcode = 'SQ003'; end if;
  -- 서버와 맞추는 것은 회원만 한다. 회원이 아닌 쪽이 급한 오류를 꾸며 내지 못하게 한다
  if me is null and p_kind in ('save', 'reject') then return; end if;
  if me is null then
    select count(*) into recent from public.sq_error_reports r where r.user_id is null and r.kind = p_kind and r.received_at > now() - interval '1 hour';
  else
    select count(*) into recent from public.sq_error_reports r where r.user_id = me and r.kind = p_kind and r.received_at > now() - interval '1 hour';
  end if;
  if (me is null and recent >= 200) or (me is not null and recent >= 30) then
    insert into public.sq_report_drops as d (kind) values (p_kind)
      on conflict (kind) do update set dropped_at = now() where d.dropped_at < now() - interval '10 minutes';
    return;
  end if;
  insert into public.sq_error_reports (kind, code, screen, app, user_id, created_at) values (
    p_kind,
    case when p_code ~ '^[A-Za-z0-9_]{1,40}$' then p_code else 'unknown' end,
    case when cardinality(parts) between 1 and 4 and parts <@ words then '/' || array_to_string(parts, '/') else '' end,
    case when p_app ~ '^(web|android|ios)( [0-9.]{1,15})?$' then p_app else '' end,
    me,
    now() - make_interval(secs => least(greatest(coalesce(p_ago, 0), 0), 7 * 86400))
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. 정기 작업
-- ---------------------------------------------------------------------------

-- 확인할 오류를 새로 만들거나, 해결한 것을 다시 열거나, 열려 있는 것의 수를 고친다
create function public.sq_open_error(p_kind text, p_subject text, p_level text, p_total int, p_people int, p_app text, p_first timestamptz, p_last timestamptz)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  old public.sq_errors;
begin
  select * into old from public.sq_errors e where e.key = p_kind || ':' || p_subject for update;
  if old.id is null or old.state = 'done' then
    insert into public.sq_errors (key, kind, subject, level, total, people, app, first_at, last_at)
      values (p_kind || ':' || p_subject, p_kind, p_subject, p_level, p_total, p_people, p_app, p_first, p_last)
      on conflict (key) do update set state = 'open', level = excluded.level, total = excluded.total, people = excluded.people, app = excluded.app,
        first_at = excluded.first_at, last_at = excluded.last_at, done_at = null
      returning * into old;
    insert into public.sq_error_log (error_id, what, total) values (old.id, 'opened', p_total);
    return;
  end if;
  -- 보낸 오류는 14일 뒤 지워진다. 줄어든 수로 바꾸지 않는다
  update public.sq_errors set total = greatest(total, p_total), people = greatest(people, p_people), app = p_app,
    first_at = least(first_at, p_first), last_at = greatest(last_at, p_last)
    where id = old.id;
  if p_total >= 2 * (select l.total from public.sq_error_log l where l.error_id = old.id and l.what in ('opened', 'grew') order by l.id desc limit 1) then
    insert into public.sq_error_log (error_id, what, total) values (old.id, 'grew', p_total);
  end if;
end;
$$;

-- 10분마다. 몇 번을 돌려도 결과가 같다
create function public.sq_watch()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  one record;
begin
  perform pg_advisory_xact_lock(hashtextextended('sq_watch', 0));
  for one in
    with found as (
      select r.*, case when r.kind = 'screen' then r.screen else '' end as subject from public.sq_error_reports r
    )
    select f.kind, f.subject, count(*)::int as total, count(distinct f.user_id)::int as people,
      (array_agg(f.app order by f.id desc))[1] as app, min(f.created_at) as first_at, max(f.created_at) as last_at
    from found f
    left join public.sq_errors e on e.key = f.kind || ':' || f.subject
    where f.created_at > coalesce(e.closed_to, '-infinity')
      -- 서버에 맞추지 못한 것은 잠깐이면 저절로 풀린다. 한 시간 안에 몰려 온 것만 본다.
      -- 서버가 멈춘 동안 난 것은 살아난 뒤 한꺼번에 오므로 난 때가 아니라 받은 때로 본다
      and (f.kind <> 'save' or case when e.state = 'open' then f.created_at >= e.first_at else f.received_at > now() - interval '1 hour' end)
    group by f.kind, f.subject
    -- unreachable 은 한 사람의 인터넷 탓일 수 있어 여러 선생님이 겪을 때만 센다
    having f.kind <> 'save' or coalesce(bool_or(e.state = 'open'), false)
      or count(*) filter (where f.code <> 'unreachable') >= 10 or count(distinct f.user_id) >= 3
    -- 로그인하지 않고 보낸 화면 주소가 아무리 많아도 급한 것과 선생님이 겪은 것이 밀리지 않게 한다
    order by f.kind = 'screen', count(distinct f.user_id) = 0, count(*) desc limit 50
  loop
    perform public.sq_open_error(one.kind, one.subject, case when one.kind in ('save', 'reject') then 'urgent' else 'normal' end,
      one.total, one.people, one.app, one.first_at, one.last_at);
  end loop;

  for one in select j.name, j.ran_at, j.ran_at < now() - make_interval(mins => j.every_minutes + 120) as late from public.sq_jobs j where j.name <> 'watch'
  loop
    if one.late then
      perform public.sq_open_error('job', one.name, 'urgent', 1, 0, '', one.ran_at, now());
    else
      with fixed as (
        update public.sq_errors set state = 'done', done_at = now() where key = 'job:' || one.name and state = 'open' returning id, total
      )
      insert into public.sq_error_log (error_id, what, total) select f.id, 'recovered', f.total from fixed f;
    end if;
  end loop;
  update public.sq_jobs set ran_at = now() where name = 'watch';
end;
$$;

-- 매일 새벽 4시 10분. 오래된 것을 지운다
create function public.sq_nightly()
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  delete from public.sq_error_reports where created_at < now() - interval '14 days';
  delete from public.sq_errors where state = 'done' and done_at < now() - interval '90 days';
  -- 예약 작업이 돈 기록. 저절로 지워지지 않는다
  if to_regclass('cron.job_run_details') is not null then
    execute $q$ delete from cron.job_run_details d using cron.job j where j.jobid = d.jobid and j.jobname like 'sueopssok-%' and d.end_time < now() - interval '7 days' $q$;
  end if;
  update public.sq_jobs set ran_at = now() where name = 'nightly';
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. 관리자 화면이 부르는 함수
-- ---------------------------------------------------------------------------

create function public.sq_error_json(e public.sq_errors)
returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_build_object('id', e.id, 'kind', e.kind, 'subject', e.subject, 'level', e.level, 'state', e.state, 'total', e.total, 'people', e.people,
    'app', e.app, 'firstAt', e.first_at, 'lastAt', e.last_at, 'doneAt', e.done_at);
$$;

-- p_state 가 null 이면 모두. 급한 것부터, 그다음 새 것부터
create function public.sq_admin_errors(p_state text, p_skip int)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  return jsonb_build_object(
    -- 감시가 멈췄는지는 보는 기기의 시계가 아니라 서버 시계로 견준다
    'now', now(),
    'watchedAt', (select j.ran_at from public.sq_jobs j where j.name = 'watch'),
    'droppedAt', (select max(d.dropped_at) from public.sq_report_drops d where d.dropped_at > now() - interval '1 day'),
    'counts', (select jsonb_build_object('open', count(*) filter (where e.state = 'open'), 'done', count(*) filter (where e.state = 'done')) from public.sq_errors e),
    'items', (
      select coalesce(jsonb_agg(public.sq_error_json(x) order by x.state desc, x.level desc, x.last_at desc, x.id), '[]'::jsonb)
      from (
        select * from public.sq_errors e where p_state is null or e.state = p_state
        order by e.state desc, e.level desc, e.last_at desc, e.id offset greatest(coalesce(p_skip, 0), 0) limit 40
      ) x
    )
  );
end;
$$;

-- 하나를 자세히. codes 는 고칠 때 볼 오류 이름과 앱 버전이다
create function public.sq_admin_error(p_id bigint)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  return (
    select public.sq_error_json(e) || jsonb_build_object(
      'log', (
        select coalesce(jsonb_agg(jsonb_build_object('what', l.what, 'total', l.total, 'at', l.created_at) order by l.id desc), '[]'::jsonb)
        from (select * from public.sq_error_log x where x.error_id = e.id order by x.id desc limit 20) l
      ),
      'codes', (
        select coalesce(jsonb_agg(jsonb_build_object('code', c.code, 'app', c.app, 'total', c.total) order by c.total desc, c.code, c.app), '[]'::jsonb)
        from (
          select r.code, r.app, count(*) as total from public.sq_error_reports r
          where r.kind = e.kind and (r.kind <> 'screen' or r.screen = e.subject) and r.created_at between e.first_at and e.last_at
          group by 1, 2 order by 3 desc, 1, 2 limit 5
        ) c
      )
    )
    from public.sq_errors e where e.id = p_id
  );
end;
$$;

-- 해결로 표시한다. p_seen 은 관리자가 본 마지막 때(lastAt)다. 그 뒤에 난 것이 있으면 감시가 다시 연다
create function public.sq_admin_close_error(p_id bigint, p_seen timestamptz)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  with closed as (
    update public.sq_errors set state = 'done', done_at = now(), closed_to = least(coalesce(p_seen, last_at), last_at)
      where id = p_id and state = 'open' and kind <> 'job' returning id, total
  )
  insert into public.sq_error_log (error_id, what, total) select c.id, 'done', c.total from closed c;
end;
$$;

-- 감시를 지금 한 번 돌린다
create function public.sq_admin_watch()
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  perform public.sq_watch();
end;
$$;

-- 0024 의 것에 오류 칸을 더한다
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
        and ((r.kind = 'lessons' and r.data ->> 'sentAt' is not null) or (r.kind = 'bills' and jsonb_typeof(r.data -> 'notices') = 'array' and r.data -> 'notices' <> '[]'::jsonb)))),
    'openErrors', (select count(*) from public.sq_errors e where e.state = 'open'),
    'urgentErrors', (select count(*) from public.sq_errors e where e.state = 'open' and e.level = 'urgent'),
    'parentFails', (select count(*) from public.sq_error_reports r where r.kind = 'parent' and (r.created_at at time zone 'Asia/Seoul')::date = today),
    'watchedAt', (select j.ran_at from public.sq_jobs j where j.name = 'watch'),
    'now', now()
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. 실행 권한 — Supabase 는 새 함수를 anon 에게도 열어 주므로 먼저 모두 닫는다
-- ---------------------------------------------------------------------------

revoke all on function
  public.sq_report(text, text, text, text, int), public.sq_open_error(text, text, text, int, int, text, timestamptz, timestamptz), public.sq_watch(), public.sq_nightly(), public.sq_error_json(public.sq_errors),
  public.sq_admin_errors(text, int), public.sq_admin_error(bigint), public.sq_admin_close_error(bigint, timestamptz), public.sq_admin_watch(), public.sq_admin_dashboard()
from public, anon, authenticated;

grant execute on function public.sq_report(text, text, text, text, int) to anon, authenticated;
grant execute on function
  public.sq_admin_errors(text, int), public.sq_admin_error(bigint), public.sq_admin_close_error(bigint, timestamptz), public.sq_admin_watch(), public.sq_admin_dashboard()
to authenticated;

-- ---------------------------------------------------------------------------
-- 6. 예약 — 시험용 DB 에는 pg_cron 이 없다
-- ---------------------------------------------------------------------------

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('sueopssok-watch', '*/10 * * * *', 'select public.sq_watch()');
    perform cron.schedule('sueopssok-nightly', '10 19 * * *', 'select public.sq_nightly()');  -- 매일 04:10 KST
  end if;
end;
$$;
