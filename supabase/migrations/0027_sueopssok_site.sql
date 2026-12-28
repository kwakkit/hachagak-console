-- 수업쏙 소개 사이트의 문의. 가입하지 않은 사람이 보내므로 선생님의 문의(sq_questions)와 표를 나눈다.
-- 답은 관리자가 메일로 보낸다. 이메일은 답장에만 쓰고, 끝난 문의는 1년 뒤에 지운다.

create table public.sq_site_questions (
  id text primary key check (id ~ '^[0-9a-f]{32}$'),
  -- release: 앱이 나오면 알려 달라는 것
  kind text not null check (kind in ('before', 'error', 'idea', 'release')),
  email text not null check (char_length(email) <= 100 and email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  body text not null check (char_length(body) between 1 and 1000),
  state text not null default 'new' check (state in ('new', 'done')),
  agreed_at timestamptz not null default now(),
  done_at timestamptz,
  created_at timestamptz not null default now()
);
create index sq_site_questions_state_idx on public.sq_site_questions (state, created_at desc);
create index sq_site_questions_time_idx on public.sq_site_questions (created_at);

alter table public.sq_site_questions enable row level security;
revoke all on public.sq_site_questions from anon, authenticated;

-- 관리 기록에 남길 일을 하나 더한다
alter table public.sq_admin_log drop constraint if exists sq_admin_log_action_check;
alter table public.sq_admin_log add constraint sq_admin_log_action_check
  check (action in ('reveal', 'stop', 'resume', 'config', 'notice', 'answer', 'site'));

-- 문의를 보낸다. p_id 가 같으면 여러 번 보내도 하나다.
-- 돌려주는 값: saved 저장함, full 오늘 받을 수 있는 수를 넘음, used 같은 번호로 다른 글이 이미 있음(새 번호로 다시 보낸다)
create function public.sq_site_ask(p_id text, p_kind text, p_email text, p_body text, p_agreed boolean)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  reply text := lower(btrim(coalesce(p_email, '')));
  content text := btrim(coalesce(p_body, ''));
  found_row public.sq_site_questions;
begin
  if p_agreed is not true then raise exception 'consent required' using errcode = 'SQ004'; end if;
  perform pg_advisory_xact_lock(hashtextextended('sq_site_ask', 0));
  select * into found_row from public.sq_site_questions q where q.id = p_id;
  if found then
    return case when (found_row.kind, found_row.email, found_row.body) = (p_kind, reply, content) then 'saved' else 'used' end;
  end if;
  -- 로그인이 없어 누구나 보낼 수 있다. 장난이 표를 채우지 못하게 한다
  if (select count(*) from public.sq_site_questions q where q.created_at > now() - interval '1 day') >= 100
    or (select count(*) from public.sq_site_questions q where q.email = reply and q.created_at > now() - interval '1 day') >= 5 then
    return 'full';
  end if;
  insert into public.sq_site_questions (id, kind, email, body) values (p_id, p_kind, reply, content);
  return 'saved';
exception when check_violation or not_null_violation then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

-- p_box: new 답할 문의, release 앱이 나오기를 기다리는 신청, done 끝난 것.
-- 출시 신청은 앱이 나올 때까지 끝낼 수 없어, 답할 문의와 섞으면 진짜 질문이 묻힌다
create function public.sq_admin_site_questions(p_box text, p_skip int)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  return jsonb_build_object(
    'counts', (select jsonb_build_object('new', count(*) filter (where q.state = 'new' and q.kind <> 'release'), 'release', count(*) filter (where q.state = 'new' and q.kind = 'release'), 'done', count(*) filter (where q.state = 'done'))
      from public.sq_site_questions q),
    'items', (
      select coalesce(jsonb_agg(page.item order by page.created_at desc, page.id), '[]'::jsonb) from (
        select q.id, q.created_at, jsonb_build_object('id', q.id, 'kind', q.kind, 'email', q.email, 'body', q.body, 'state', q.state, 'at', q.created_at) as item
        from public.sq_site_questions q
        where case p_box when 'done' then q.state = 'done' when 'release' then q.state = 'new' and q.kind = 'release' else q.state = 'new' and q.kind <> 'release' end
        order by q.created_at desc, q.id offset greatest(coalesce(p_skip, 0), 0) limit 40
      ) page
    )
  );
end;
$$;

-- 답했거나(done) 다시 새 문의로 돌린다(new). 두 번 눌러도 처음 끝낸 때가 남는다
create function public.sq_admin_site_state(p_id text, p_state text)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  update public.sq_site_questions q set state = p_state, done_at = case when p_state = 'done' then now() end
    where q.id = p_id and q.state is distinct from p_state;
  if found then perform public.sq_admin_note('site', null, p_state); end if;
exception when check_violation or not_null_violation then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

-- 지워 달라는 요청과 장난 문의를 바로 지운다
create function public.sq_admin_site_remove(p_id text)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  delete from public.sq_site_questions q where q.id = p_id;
  if found then perform public.sq_admin_note('site', null, 'removed'); end if;
end;
$$;

-- 0025 의 것에서 새 문의 수에 소개 사이트의 것을 더한다. 출시 신청은 답할 것이 아니라 세지 않는다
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

-- 0026 의 것에 끝난 문의 지우기를 더한다
create or replace function public.sq_nightly()
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  delete from public.sq_error_reports where created_at < now() - interval '14 days';
  delete from public.sq_errors where state = 'done' and done_at < now() - interval '90 days';
  delete from public.sq_sends where created_at < now() - interval '14 days';
  delete from public.sq_site_questions where state = 'done' and done_at < now() - interval '1 year';
  -- Google 은 아홉 달 동안 쓰지 않은 기기의 번호를 없앤다
  delete from public.sq_devices where seen_at < now() - interval '270 days';
  -- 예약 작업이 돈 기록. 저절로 지워지지 않는다
  if to_regclass('cron.job_run_details') is not null then
    execute $q$ delete from cron.job_run_details d using cron.job j where j.jobid = d.jobid and j.jobname like 'sueopssok-%' and d.end_time < now() - interval '7 days' $q$;
  end if;
  update public.sq_jobs set ran_at = now() where name = 'nightly';
end;
$$;

-- 실행 권한 — Supabase 는 새 함수를 anon 에게도 열어 주므로 먼저 모두 닫는다
revoke all on function
  public.sq_site_ask(text, text, text, text, boolean), public.sq_admin_site_questions(text, int), public.sq_admin_site_state(text, text), public.sq_admin_site_remove(text),
  public.sq_admin_dashboard(), public.sq_nightly()
from public, anon, authenticated;
grant execute on function public.sq_site_ask(text, text, text, text, boolean) to anon, authenticated;
grant execute on function public.sq_admin_site_questions(text, int), public.sq_admin_site_state(text, text), public.sq_admin_site_remove(text), public.sq_admin_dashboard() to authenticated;
