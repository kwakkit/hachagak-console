-- 0032 — 수업쏙(sueopssok) 신고와 차단, 문의 종류에 제안 더하기.
--
--   - 신고는 두 곳에서 온다: 선생님이 받은 체험 문의(inquiry), 누구나 여는 선생님 소개(intro).
--   - 신고한 때의 글을 함께 남긴다. 선생님이 문의를 지우거나 소개를 고친 뒤에도 무엇을 신고했는지 볼 수 있다. 문의의 연락처는 남기지 않는다.
--   - 차단은 연락처로 한다. 체험 문의는 로그인하지 않고 보내므로 연락처를 바꿔 보내면 막지 못한다.
-- 앱 쪽 코드와 시험은 sueopssok 저장소의 src/data/remote/safety.ts, supabase/report.test.ts 에 있다.

alter table public.sq_questions drop constraint sq_questions_kind_check;
alter table public.sq_questions add constraint sq_questions_kind_check check (kind in ('error', 'howto', 'pay', 'idea', 'etc'));

-- ---------------------------------------------------------------------------
-- 1. 표
-- ---------------------------------------------------------------------------

create table public.sq_reports (
  id text primary key check (id ~ '^[0-9a-f]{32}$'),
  kind text not null check (kind in ('inquiry', 'intro')),
  -- inquiry 면 신고한 선생님, intro 면 신고당한 선생님
  user_id uuid not null references public.sq_members on delete cascade,
  reason text not null check (reason in ('ad', 'abuse', 'false', 'etc')),
  body text not null default '' check (char_length(body) <= 500),
  -- 신고한 때의 글
  shown text not null default '',
  state text not null default 'new' check (state in ('new', 'done')),
  done_at timestamptz,
  created_at timestamptz not null default now()
);
create index sq_reports_state_idx on public.sq_reports (state, created_at desc);
create index sq_reports_user_idx on public.sq_reports (user_id, created_at);
create index sq_reports_time_idx on public.sq_reports (created_at);

create table public.sq_blocks (
  user_id uuid not null references public.sq_members on delete cascade,
  -- sq_contact_key 를 거친 것
  contact text not null check (char_length(contact) between 5 and 100),
  created_at timestamptz not null default now(),
  primary key (user_id, contact)
);

alter table public.sq_reports enable row level security;
alter table public.sq_blocks enable row level security;
revoke all on public.sq_reports, public.sq_blocks from anon, authenticated;

alter table public.sq_admin_log drop constraint if exists sq_admin_log_action_check;
alter table public.sq_admin_log add constraint sq_admin_log_action_check
  check (action in ('reveal', 'stop', 'resume', 'config', 'notice', 'answer', 'site', 'signout', 'signout_all', 'report'));

-- ---------------------------------------------------------------------------
-- 2. 차단
-- ---------------------------------------------------------------------------

-- 010-0000-0000 과 01000000000, 대문자로 쓴 이메일을 같은 것으로 본다
create function public.sq_contact_key(p_contact text)
returns text
language sql immutable set search_path = ''
as $$
  select case when p_contact like '%@%' then lower(btrim(p_contact)) else regexp_replace(coalesce(p_contact, ''), '[^0-9]', '', 'g') end;
$$;

create function public.sq_my_blocks()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(b.contact order by b.created_at desc, b.contact), '[]'::jsonb)
  from public.sq_blocks b where b.user_id = public.sq_active_member();
$$;

-- 막거나(true) 푼다(false). 두 번 눌러도 같다. 바뀐 목록을 돌려준다
create function public.sq_set_block(p_contact text, p_on boolean)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
  target text := public.sq_contact_key(p_contact);
begin
  if p_on is null then raise exception 'invalid value' using errcode = 'SQ003'; end if;
  perform pg_advisory_xact_lock(hashtextextended('sq_blocks:' || me::text, 0));
  if not p_on then
    delete from public.sq_blocks b where b.user_id = me and b.contact = target;
  else
    if (select count(*) from public.sq_blocks b where b.user_id = me and b.contact <> target) >= 500 then
      raise exception 'too many blocks' using errcode = 'SQ010';
    end if;
    insert into public.sq_blocks (user_id, contact) values (me, target) on conflict do nothing;
  end if;
  return (select coalesce(jsonb_agg(b.contact order by b.created_at desc, b.contact), '[]'::jsonb) from public.sq_blocks b where b.user_id = me);
exception when check_violation then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

-- 0023 의 것에 차단한 연락처를 더한다. 막힌 사람에게는 closed(지금은 받지 않음)로 답한다.
-- 저장했다고 하면 오지 않을 답을 기다리고, 막혔다고 하면 연락처를 바꿔 다시 보낸다.
-- 숫자가 거의 없는 번호(0-------1)는 차단할 수 없어 받지 않는다
create or replace function public.sq_inquire(p_slug text, p_id text, p_who text, p_subject text, p_wants text, p_message text, p_contact text, p_agreed boolean)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  owner uuid;
  contact text := btrim(coalesce(p_contact, ''));
  today date := (now() at time zone 'Asia/Seoul')::date;
  content jsonb;
begin
  if p_agreed is not true then raise exception 'consent required' using errcode = 'SQ004'; end if;
  if p_id is null or p_id !~ '^[0-9a-f]{32}$'
    or char_length(btrim(coalesce(p_who, ''))) not between 1 and 20
    or char_length(coalesce(p_subject, '')) > 40
    or char_length(btrim(coalesce(p_wants, ''))) not between 1 and 100
    or char_length(coalesce(p_message, '')) > 500
    or char_length(contact) > 100
    or not ((contact ~ '^0[0-9 -]{8,15}$' and char_length(public.sq_contact_key(contact)) >= 9) or contact ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$')
  then
    raise exception 'invalid value' using errcode = 'SQ003';
  end if;
  owner := public.sq_intro_owner(p_slug);
  if owner is null then return 'closed'; end if;
  if exists (select 1 from public.sq_blocks b where b.user_id = owner and b.contact = public.sq_contact_key(p_contact)) then return 'closed'; end if;
  -- 선생님 앱의 쓰기와 한 줄로 세운다(sq_push 와 같은 잠금)
  perform pg_advisory_xact_lock(hashtextextended('sq_rows:' || owner::text, 0));
  content := jsonb_build_object('who', btrim(p_who), 'subject', btrim(coalesce(p_subject, '')), 'wants', btrim(p_wants),
    'message', btrim(coalesce(p_message, '')), 'contact', contact);

  if exists (select 1 from public.sq_rows r where r.user_id = owner and r.kind = 'inquiries' and r.id = p_id) then
    -- 응답을 못 받은 사람이 연락처를 고쳐 다시 보낼 수 있다. 이미 답했거나 지운 문의는 그대로 둔다
    update public.sq_rows r set data = r.data || content, seq = nextval('public.sq_rows_seq'), updated_at = now()
      where r.user_id = owner and r.kind = 'inquiries' and r.id = p_id and r.data ->> 'state' = 'new' and not r.data @> content;
    return 'saved';
  end if;
  -- 장난 문의가 기록을 채우지 못하게 한다
  if (select count(*) from public.sq_rows r where r.user_id = owner and r.kind = 'inquiries' and r.data ->> 'state' = 'new') >= 500 then
    return 'crowded';
  end if;
  update public.sq_members m
    set inquiry_day = today, inquiry_count = case when m.inquiry_day = today then m.inquiry_count + 1 else 1 end
    where m.user_id = owner and (m.inquiry_day is distinct from today or m.inquiry_count < 30);
  if not found then return 'full'; end if;
  insert into public.sq_rows (user_id, kind, id, data) values (owner, 'inquiries', p_id,
    content || jsonb_build_object('id', p_id, 'state', 'new', 'at', to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD"T"HH24:MI')));
  return 'saved';
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. 신고
-- ---------------------------------------------------------------------------

-- 받은 체험 문의를 신고한다. 문의 하나에 신고도 하나다. 끝내지 않은 신고를 다시 보내면 까닭과 글을 고친다.
-- 돌려주는 값: saved 저장함, known 관리자가 이미 끝낸 신고, gone 지운 문의, full 하루에 할 수 있는 수(30개)를 넘음
create function public.sq_report_inquiry(p_inquiry text, p_reason text, p_body text)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
  report_id text := md5('sueopssok-report:' || me::text || ':' || coalesce(p_inquiry, ''));
  found_data jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('sq_reports:' || me::text, 0));
  if exists (select 1 from public.sq_reports r where r.id = report_id) then
    update public.sq_reports r set reason = p_reason, body = btrim(coalesce(p_body, '')) where r.id = report_id and r.state = 'new';
    return case when found then 'saved' else 'known' end;
  end if;
  select r.data into found_data from public.sq_rows r where r.user_id = me and r.kind = 'inquiries' and r.id = p_inquiry;
  if found_data is null then return 'gone'; end if;
  if (select count(*) from public.sq_reports r where r.user_id = me and r.kind = 'inquiry' and r.created_at > now() - interval '1 day') >= 30 then
    return 'full';
  end if;
  insert into public.sq_reports (id, kind, user_id, reason, body, shown) values (report_id, 'inquiry', me, p_reason, btrim(coalesce(p_body, '')),
    left(concat_ws(E'\n', nullif(found_data ->> 'subject', ''), nullif(found_data ->> 'wants', ''), nullif(found_data ->> 'message', '')), 1000));
  return 'saved';
exception when check_violation or not_null_violation then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

-- 선생님 소개를 신고한다. 로그인이 없어 누구나 보낸다. p_id 가 같으면 여러 번 보내도 하나이고, 끝내지 않은 신고면 까닭과 글을 고친다.
-- 같은 글은 하루 10개까지만 쌓는다. 글을 바꾸면 새로 센다. 멀쩡한 소개를 스스로 신고해 수를 채운 뒤 나쁜 글로 바꾸는 것을 막는다.
-- 돌려주는 값: saved 저장함, known 이 글은 관리자가 이미 받았거나 끝냄, closed 닫힌 소개, full 하루에 받을 수 있는 수(한 선생님 100개, 모두 1000개)를 넘음
create function public.sq_report_intro(p_slug text, p_id text, p_reason text, p_body text)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  owner uuid := public.sq_intro_owner(p_slug);
  seen jsonb;
  seen_text text;
begin
  if owner is null then return 'closed'; end if;
  perform pg_advisory_xact_lock(hashtextextended('sq_report_intro', 0));
  if exists (select 1 from public.sq_reports r where r.id = p_id and r.user_id = owner and r.kind = 'intro') then
    update public.sq_reports r set reason = p_reason, body = btrim(coalesce(p_body, '')) where r.id = p_id and r.state = 'new';
    return case when found then 'saved' else 'known' end;
  end if;
  seen := public.sq_intro_view(p_slug);
  -- 소개 화면에 보이는 글 모두
  seen_text := left(concat_ws(E'\n', nullif(seen ->> 'teacher', ''),
    (select string_agg(s.word, ', ' order by s.nth) from jsonb_array_elements_text(seen -> 'subjects') with ordinality s(word, nth)),
    nullif(seen ->> 'line', ''), nullif(seen ->> 'area', ''), nullif(seen ->> 'times', ''),
    (select string_agg(concat_ws(' ', p.item ->> 'title', (p.item ->> 'price') || '원'), E'\n' order by p.nth) from jsonb_array_elements(seen -> 'plans') with ordinality p(item, nth))), 2000);
  if (select count(*) from public.sq_reports r where r.kind = 'intro' and r.user_id = owner and r.shown = seen_text and r.created_at > now() - interval '1 day') >= 10 then
    return 'known';
  end if;
  if (select count(*) from public.sq_reports r where r.kind = 'intro' and r.created_at > now() - interval '1 day') >= 1000
    or (select count(*) from public.sq_reports r where r.kind = 'intro' and r.user_id = owner and r.created_at > now() - interval '1 day') >= 100 then
    return 'full';
  end if;
  insert into public.sq_reports (id, kind, user_id, reason, body, shown) values (p_id, 'intro', owner, p_reason, btrim(coalesce(p_body, '')), seen_text);
  return 'saved';
exception when check_violation or not_null_violation or unique_violation then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. 관리자
-- ---------------------------------------------------------------------------

create function public.sq_admin_reports(p_state text, p_skip int)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  return jsonb_build_object(
    'total', (select count(*) from public.sq_reports r where r.state = p_state),
    'items', (
      select coalesce(jsonb_agg(page.item order by page.created_at desc, page.id), '[]'::jsonb) from (
        select r.id, r.created_at, jsonb_build_object('id', r.id, 'kind', r.kind, 'reason', r.reason, 'body', r.body, 'shown', r.shown, 'state', r.state, 'at', r.created_at,
          'teacherId', r.user_id, 'teacher', coalesce(p.data ->> 'name', '')) as item
        from public.sq_reports r
        left join public.sq_rows p on p.user_id = r.user_id and p.kind = 'profile' and p.id = 'me'
        where r.state = p_state
        order by r.created_at desc, r.id offset greatest(coalesce(p_skip, 0), 0) limit 40
      ) page
    )
  );
end;
$$;

create function public.sq_admin_report_state(p_id text, p_state text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  about uuid;
begin
  perform public.sq_admin();
  update public.sq_reports r set state = p_state, done_at = case when p_state = 'done' then now() end
    where r.id = p_id and r.state is distinct from p_state returning r.user_id into about;
  if found then perform public.sq_admin_note('report', about, p_state); end if;
exception when check_violation or not_null_violation then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

-- 0028 의 것에서 새 문의 수에 새 신고를 더한다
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
    'newQuestions', (select count(*) from public.sq_questions q where q.state = 'new') + (select count(*) from public.sq_site_questions q where q.state = 'new' and q.kind <> 'release')
      + (select count(*) from public.sq_reports r where r.state = 'new'),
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

-- 0027 의 것에 끝난 신고 지우기를 더한다
create or replace function public.sq_nightly()
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  delete from public.sq_error_reports where created_at < now() - interval '14 days';
  delete from public.sq_errors where state = 'done' and done_at < now() - interval '90 days';
  delete from public.sq_sends where created_at < now() - interval '14 days';
  delete from public.sq_site_questions where state = 'done' and done_at < now() - interval '1 year';
  delete from public.sq_reports where state = 'done' and done_at < now() - interval '1 year';
  -- Google 은 아홉 달 동안 쓰지 않은 기기의 번호를 없앤다
  delete from public.sq_devices where seen_at < now() - interval '270 days';
  -- 예약 작업이 돈 기록. 저절로 지워지지 않는다
  if to_regclass('cron.job_run_details') is not null then
    execute $q$ delete from cron.job_run_details d using cron.job j where j.jobid = d.jobid and j.jobname like 'sueopssok-%' and d.end_time < now() - interval '7 days' $q$;
  end if;
  update public.sq_jobs set ran_at = now() where name = 'nightly';
end;
$$;

-- 실행 권한 — 고친 함수의 권한은 그대로다. 새 함수는 anon 에게도 열리므로 먼저 모두 닫는다
revoke all on function
  public.sq_contact_key(text), public.sq_my_blocks(), public.sq_set_block(text, boolean), public.sq_report_inquiry(text, text, text), public.sq_report_intro(text, text, text, text),
  public.sq_admin_reports(text, int), public.sq_admin_report_state(text, text)
from public, anon, authenticated;
grant execute on function public.sq_my_blocks(), public.sq_set_block(text, boolean), public.sq_report_inquiry(text, text, text),
  public.sq_admin_reports(text, int), public.sq_admin_report_state(text, text) to authenticated;
grant execute on function public.sq_report_intro(text, text, text, text) to anon, authenticated;
