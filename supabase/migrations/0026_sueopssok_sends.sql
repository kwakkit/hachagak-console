-- 0026 — 수업쏙(sueopssok) 푸시와 메일.
--
-- 보낼 것을 sq_sends 에 한 줄씩 쌓고, 1분마다 도는 예약 작업이 Edge Function sq-send 를 깨워 보낸다.
--   - 열쇠(Firebase, Resend)가 없으면 그 통로만 꺼져 있다. 다른 기능은 그대로 돈다.
--   - 결과를 보냄·거절·결과 모름으로 남긴다. 결과를 모르면 다시 보내지 않는다. 두 번 가는 것을 막는다.
--   - 푸시 글에는 학생과 문의한 사람의 이름·연락처를 넣지 않는다.
-- 보내는 코드와 시험은 sueopssok 저장소의 supabase/functions/sq-send, supabase/sends.test.ts 에 있다.

-- ---------------------------------------------------------------------------
-- 1. 표
-- ---------------------------------------------------------------------------

-- 보내는 함수의 상태 한 줄. url 과 stage 는 서버마다 달라 배포할 때 적는다(docs/release.md)
create table public.sq_sender (
  id boolean primary key default true check (id),
  url text,
  -- 예약 작업이 부른 것인지 확인하는 값. 이 DB 안에서 만들고 밖에 적지 않는다
  secret text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  stage text not null default 'prod' check (stage in ('prod', 'dev')),
  -- 개발 서버에서는 이 주소로만 메일을 보낸다
  test_email text,
  -- 할 수 있는 것. 함수가 돌 때 스스로 적는다. push 푸시, mail 메일,
  -- help 아무에게나 메일을 보낼 수 있음(내 도메인을 연결하기 전에는 Resend 가 내 주소로만 보내 준다)
  channels text[] not null default '{}',
  checked_at timestamptz not null default '-infinity'
);
insert into public.sq_sender default values;

-- 푸시를 받을 기기. 한 기기는 한 계정에만 이어진다
create table public.sq_devices (
  token text primary key check (char_length(token) between 20 and 4096),
  user_id uuid not null references public.sq_members on delete cascade,
  platform text not null check (platform in ('android', 'ios')),
  seen_at timestamptz not null default now()
);
create index sq_devices_user_idx on public.sq_devices (user_id, seen_at desc);

create table public.sq_sends (
  id bigint generated always as identity primary key,
  -- 메일 회사에 다시 부탁할 때 같은 메일인지 알리는 값. id 는 개발과 운영에서 겹친다
  uid uuid not null default gen_random_uuid(),
  -- 같은 일은 한 번만 보낸다
  key text not null unique,
  channel text not null check (channel in ('push', 'mail')),
  kind text not null check (kind in ('inquiry', 'makeup', 'errors', 'login', 'test')),
  user_id uuid references public.sq_members on delete cascade,
  -- 로그아웃하면 기기가 지워지고 기다리던 것도 같이 지워진다
  token text references public.sq_devices on delete cascade,
  email text,
  payload jsonb not null default '{}',
  -- waiting 기다림, sending 보내는 중, sent 보냄, refused 보내지 못함, unknown 갔는지 모름
  state text not null default 'waiting' check (state in ('waiting', 'sending', 'sent', 'refused', 'unknown')),
  tries int not null default 0,
  next_at timestamptz not null default now(),
  reason text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((channel = 'push') = (token is not null) and (channel = 'mail') = (email is not null))
);
create index sq_sends_state_idx on public.sq_sends (state, next_at);
create index sq_sends_user_idx on public.sq_sends (user_id);
create index sq_sends_token_idx on public.sq_sends (token);

-- 오류 알림 메일 설정 한 줄
create table public.sq_alerts (
  id boolean primary key default true check (id),
  email text not null default '',
  kinds text[] not null default '{save,reject,job,screen,parent,send}'
);
insert into public.sq_alerts default values;

alter table public.sq_sender enable row level security;
alter table public.sq_devices enable row level security;
alter table public.sq_sends enable row level security;
alter table public.sq_alerts enable row level security;
revoke all on public.sq_sender, public.sq_devices, public.sq_sends, public.sq_alerts from anon, authenticated;

-- 0025 의 오류에 '보내지 못함'과 메일 기록을 더한다
alter table public.sq_errors drop constraint sq_errors_kind_check;
alter table public.sq_errors add constraint sq_errors_kind_check check (kind in ('screen', 'save', 'reject', 'parent', 'job', 'send'));
alter table public.sq_errors add column mailed_at timestamptz, add column muted_until timestamptz;
alter table public.sq_error_log drop constraint sq_error_log_what_check;
alter table public.sq_error_log add constraint sq_error_log_what_check check (what in ('opened', 'grew', 'done', 'recovered', 'mailed'));
insert into public.sq_jobs (name, every_minutes) values ('send', 1);

-- ---------------------------------------------------------------------------
-- 2. 푸시 쌓기
-- ---------------------------------------------------------------------------

create function public.sq_save_device(p_token text, p_platform text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
begin
  -- 앞 사람에게 가려던 것이 이 기기에 울리지 않게 지우고 새로 만든다
  delete from public.sq_devices d where d.token = p_token and d.user_id <> me;
  insert into public.sq_devices (token, user_id, platform) values (p_token, me, p_platform)
    on conflict (token) do update set seen_at = now(), platform = excluded.platform;
  delete from public.sq_devices d where d.user_id = me
    and d.token not in (select x.token from public.sq_devices x where x.user_id = me order by x.seen_at desc, x.token limit 10);
exception when check_violation or not_null_violation then
  raise exception 'invalid value' using errcode = 'SQ003';
end;
$$;

create function public.sq_drop_device(p_token text)
returns void
-- 번호는 그 기기만 안다. 로그아웃한 뒤에도 지울 수 있게 로그인을 보지 않는다. 인터넷이 없을 때 로그아웃하면 나중에 지운다
language sql security definer set search_path = ''
as $$ delete from public.sq_devices d where d.token = p_token; $$;

-- 늦은 밤(22시~8시)에 끄기를 골랐으면 아침 8시에 보낸다
create function public.sq_push_time(p_settings jsonb, p_now timestamptz)
returns timestamptz
language sql immutable set search_path = ''
as $$
  select case
    when p_settings -> 'quietNight' = 'false'::jsonb then p_now
    when extract(hour from k.at) >= 22 then (date_trunc('day', k.at) + interval '32 hours') at time zone 'Asia/Seoul'
    when extract(hour from k.at) < 8 then (date_trunc('day', k.at) + interval '8 hours') at time zone 'Asia/Seoul'
    else p_now
  end
  from (select p_now at time zone 'Asia/Seoul' as at) k;
$$;

-- 새 체험 문의와 학부모의 보강 답. 선생님이 스스로 저장한 것은 알리지 않는다
create function public.sq_rows_notify()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  settings jsonb;
  topic text;
begin
  if auth.uid() is not distinct from new.user_id then return null; end if;
  if new.kind = 'inquiries' then
    if tg_op <> 'INSERT' or new.data ->> 'state' is distinct from 'new' then return null; end if;
    topic := 'inquiry';
  else
    if new.data ->> 'state' is distinct from 'answered' then return null; end if;
    -- 답이 그대로면 알리지 않는다. 다시 물어 같은 답이 왔을 때는 앞의 상태가 answered 가 아니라서 알린다
    if tg_op = 'UPDATE' and old.data ->> 'state' = 'answered'
      and old.data -> 'answer' is not distinct from new.data -> 'answer' and old.data -> 'note' is not distinct from new.data -> 'note' then return null; end if;
    topic := 'makeup';
  end if;
  select r.data into settings from public.sq_rows r where r.user_id = new.user_id and r.kind = 'settings' limit 1;
  if topic = 'inquiry' and settings -> 'remindInquiry' = 'false'::jsonb then return null; end if;
  insert into public.sq_sends (key, channel, kind, user_id, token, payload, next_at)
    -- seq 는 저장할 때마다 는다
    select topic || ':' || new.user_id || ':' || new.id || ':' || new.seq || ':' || md5(d.token),
      'push', topic, new.user_id, d.token, jsonb_build_object('id', new.id), public.sq_push_time(settings, now())
    from public.sq_devices d where d.user_id = new.user_id
    on conflict (key) do nothing;
  return null;
exception when others then
  -- 알림은 부가 기능이다. 쌓지 못해도 문의와 답은 저장한다
  raise warning 'sq_rows_notify: % %', sqlstate, sqlerrm;
  return null;
end;
$$;
create trigger sq_rows_notify after insert or update on public.sq_rows
  for each row when (new.kind in ('inquiries', 'makeups') and new.data is not null) execute function public.sq_rows_notify();

-- ---------------------------------------------------------------------------
-- 3. 메일 쌓기
-- ---------------------------------------------------------------------------

-- 가입한 로그인 방법을 회원 정보의 이메일로만 알린다. 가입했는지는 답하지 않는다
create function public.sq_login_help(p_email text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  asked text := lower(btrim(coalesce(p_email, '')));
begin
  if char_length(asked) > 100 or asked !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid value' using errcode = 'SQ003'; end if;
  if not exists (select 1 from public.sq_sender s where 'help' = any (s.channels)) then return; end if;
  perform pg_advisory_xact_lock(hashtextextended('sq_login_help', 0));
  -- 무료 메일은 하루 100통이다. 장난으로 다 쓰지 못하게 한다
  if (select count(*) from public.sq_sends s where s.kind = 'login' and s.created_at > now() - interval '1 day') >= 30 then return; end if;
  insert into public.sq_sends (key, channel, kind, user_id, email, payload)
    select 'login:' || m.user_id || ':' || floor(extract(epoch from now()) / 600), 'mail', 'login', m.user_id, m.email,
      jsonb_build_object('providers', (
        select coalesce(jsonb_agg(distinct i.provider), '[]'::jsonb) from auth.identities i where i.user_id = m.user_id and i.provider in ('kakao', 'google', 'apple')))
    from public.sq_members m
    where lower(m.email) = asked
      and (select count(*) from public.sq_sends s where s.kind = 'login' and s.user_id = m.user_id and s.created_at > now() - interval '1 day') < 3
    order by m.joined_at limit 3
    on conflict (key) do nothing;
end;
$$;

-- 확인할 오류를 메일 한 통으로 묶는다. 같은 오류는 6시간에 한 번이고, 급한 것이 새로 없으면 한 시간에 한 통이다.
-- 로그인하지 않은 사람도 급하지 않은 오류는 얼마든지 만들 수 있어, 무료 메일(하루 100통)을 다 쓰지 못하게 한다
create function public.sq_mail_errors()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  alerts public.sq_alerts;
  picked bigint[];
begin
  select * into alerts from public.sq_alerts;
  if alerts.email = '' or not exists (select 1 from public.sq_sender s where 'mail' = any (s.channels)) then return; end if;
  if exists (select 1 from public.sq_sends s where s.kind = 'errors' and s.state in ('waiting', 'sending')) then return; end if;
  select array_agg(e.id) into picked from public.sq_errors e
    where e.state = 'open' and e.kind = any (alerts.kinds) and coalesce(e.muted_until, '-infinity') < now();
  if not exists (
    select 1 from public.sq_errors e where e.id = any (picked) and coalesce(e.mailed_at, '-infinity') < now() - interval '6 hours'
      and (e.level = 'urgent' or not exists (select 1 from public.sq_sends s where s.kind = 'errors' and s.created_at > now() - interval '1 hour'))
  ) then return; end if;
  insert into public.sq_sends (key, channel, kind, email, payload) values (
    'errors:' || floor(extract(epoch from now()) / 60), 'mail', 'errors', alerts.email,
    jsonb_build_object(
      'open', cardinality(picked),
      'urgent', (select count(*) from public.sq_errors e where e.id = any (picked) and e.level = 'urgent'),
      'ids', to_jsonb(picked),
      'items', (select jsonb_agg(public.sq_error_json(x) order by x.level desc, x.last_at desc) from (
        select * from public.sq_errors e where e.id = any (picked) order by e.level desc, e.last_at desc limit 20) x)
    )
  ) on conflict (key) do nothing;
  if found then update public.sq_errors set mailed_at = now() where id = any (picked); end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. 보내기 — Edge Function 만 부른다
-- ---------------------------------------------------------------------------

-- 1분마다. 보낼 것이 있을 때만 함수를 깨운다
create function public.sq_send_due()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  sender public.sq_sender;
  due boolean;
begin
  select * into sender from public.sq_sender;
  -- 함수를 깨우지 않는 때에도 본다. 멈춘 것이 남아 있으면 다음 오류 메일이 쌓이지 않는다. 보내다 멈춘 것은 갔는지 모른다
  update public.sq_sends set state = 'unknown', reason = 'stopped', updated_at = now() where state = 'sending' and updated_at < now() - interval '10 minutes';
  update public.sq_sends set state = 'refused', reason = 'late', updated_at = now() where state = 'waiting' and created_at < now() - interval '1 day';
  due := exists (select 1 from public.sq_sends s where s.state = 'waiting' and s.next_at <= now()
    -- 열쇠가 없는 통로는 10분에 한 번만 다시 본다
    and (s.channel = any (sender.channels) or sender.checked_at < now() - interval '10 minutes'));
  if due and sender.url is not null and to_regnamespace('net') is not null then
    execute 'select net.http_post(url := $1, headers := $2, body := ''{}''::jsonb, timeout_milliseconds := 60000)'
      using sender.url, jsonb_build_object('content-type', 'application/json', 'x-sq-secret', sender.secret);
  else
    -- 보낼 것이 있는데 함수가 답하지 않으면 이 때가 바뀌지 않아 감시가 안다
    update public.sq_jobs set ran_at = now() where name = 'send';
  end if;
end;
$$;

-- 보낼 것을 꺼낸다. 꺼낸 것은 보내는 중이 되어 함수가 겹쳐 돌아도 한 번만 나간다
create function public.sq_take_sends(p_secret text, p_channels text[])
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  sender public.sq_sender;
  picked jsonb;
begin
  select * into sender from public.sq_sender;
  if p_secret is distinct from sender.secret then raise exception 'not allowed' using errcode = '42501'; end if;
  -- Supabase 의 API 는 where 가 없는 update 를 막는다
  update public.sq_sender set channels = coalesce(p_channels, '{}'), checked_at = now() where id;
  update public.sq_jobs set ran_at = now() where name = 'send';
  -- 다시 보내거나 밀리는 사이 늦은 밤이 됐으면 아침으로 미룬다
  update public.sq_sends s set next_at = q.at from (
    select x.id, public.sq_push_time((select r.data from public.sq_rows r where r.user_id = x.user_id and r.kind = 'settings' limit 1), now()) as at
    from public.sq_sends x where x.state = 'waiting' and x.channel = 'push' and x.next_at <= now()
  ) q where s.id = q.id and q.at > now();
  with taken as (
    update public.sq_sends s set state = 'sending', tries = s.tries + 1, updated_at = now()
      where s.id in (select x.id from public.sq_sends x where x.state = 'waiting' and x.next_at <= now() and x.channel = any (p_channels)
        order by x.next_at, x.id limit 50 for update skip locked)
      returning s.id, s.uid, s.channel, s.kind, s.token, s.email, s.payload, s.created_at
  )
  select coalesce(jsonb_agg(to_jsonb(t) order by t.id), '[]'::jsonb) into picked from taken t;
  return jsonb_build_object('stage', sender.stage, 'testEmail', sender.test_email, 'items', picked);
end;
$$;

-- 결과를 적는다. p_result: sent 보냄, retry 받지 않았으니 다시, refused 다시 보내도 같음, unknown 갔는지 모름, gone 앱을 지운 기기
create function public.sq_finish_send(p_secret text, p_id bigint, p_result text, p_reason text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  one public.sq_sends;
begin
  if p_secret is distinct from (select s.secret from public.sq_sender s) then raise exception 'not allowed' using errcode = '42501'; end if;
  update public.sq_sends s set
      state = case when p_result = 'retry' and s.tries < 5 then 'waiting' when p_result in ('retry', 'gone') then 'refused' else p_result end,
      next_at = case when p_result = 'retry' then now() + make_interval(mins => 5 * s.tries) else s.next_at end,
      reason = left(coalesce(p_reason, ''), 100), updated_at = now()
    where s.id = p_id and s.state = 'sending'
    returning * into one;
  if one.id is null then return; end if;
  if p_result = 'gone' then delete from public.sq_devices d where d.token = one.token; end if;
  if one.kind = 'errors' and one.state = 'sent' then
    insert into public.sq_error_log (error_id, what, total)
      select e.id, 'mailed', e.total from public.sq_errors e where one.payload -> 'ids' @> to_jsonb(e.id);
  elsif one.kind = 'errors' and one.state = 'refused' then
    -- 메일이 가지 않았다. 6시간을 기다리지 않고 한 시간 뒤에 다시 만든다
    update public.sq_errors e set mailed_at = now() - interval '5 hours' where one.payload -> 'ids' @> to_jsonb(e.id);
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. 0025 의 감시와 정리에 더한다
-- ---------------------------------------------------------------------------

create or replace function public.sq_watch()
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

  -- 보내지 못한 푸시와 메일. 개발 서버가 일부러 보내지 않은 것(dev)과 앱을 지운 기기는 세지 않는다
  for one in
    select s.channel, count(*)::int as total, min(s.updated_at) as first_at, max(s.updated_at) as last_at
    from public.sq_sends s left join public.sq_errors e on e.key = 'send:' || s.channel
    where s.state in ('refused', 'unknown') and s.kind <> 'test' and s.reason <> 'dev' and s.updated_at > coalesce(e.closed_to, '-infinity')
    group by s.channel
  loop
    perform public.sq_open_error('send', one.channel, 'normal', one.total, 0, '', one.first_at, one.last_at);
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
  perform public.sq_mail_errors();
  update public.sq_jobs set ran_at = now() where name = 'watch';
end;
$$;

create or replace function public.sq_nightly()
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  delete from public.sq_error_reports where created_at < now() - interval '14 days';
  delete from public.sq_errors where state = 'done' and done_at < now() - interval '90 days';
  delete from public.sq_sends where created_at < now() - interval '14 days';
  -- Google 은 아홉 달 동안 쓰지 않은 기기의 번호를 없앤다
  delete from public.sq_devices where seen_at < now() - interval '270 days';
  -- 예약 작업이 돈 기록. 저절로 지워지지 않는다
  if to_regclass('cron.job_run_details') is not null then
    execute $q$ delete from cron.job_run_details d using cron.job j where j.jobid = d.jobid and j.jobname like 'sueopssok-%' and d.end_time < now() - interval '7 days' $q$;
  end if;
  update public.sq_jobs set ran_at = now() where name = 'nightly';
end;
$$;

-- ---------------------------------------------------------------------------
-- 6. 화면이 부르는 함수
-- ---------------------------------------------------------------------------

-- 0024 의 것에 helpMail 을 더한다. 메일을 보낼 수 없을 때 화면이 보낸다고 하지 않게 한다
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
    'billingOpen', (select c.value from public.sq_app_config c where c.key = 'billing_open'),
    'helpMail', (select 'help' = any (s.channels) from public.sq_sender s)
  );
$$;

create or replace function public.sq_error_json(e public.sq_errors)
returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_build_object('id', e.id, 'kind', e.kind, 'subject', e.subject, 'level', e.level, 'state', e.state, 'total', e.total, 'people', e.people,
    'app', e.app, 'firstAt', e.first_at, 'lastAt', e.last_at, 'doneAt', e.done_at, 'mutedUntil', case when e.muted_until > now() then e.muted_until end);
$$;

-- 0025 의 것에 메일 상태를 더한다
create or replace function public.sq_admin_errors(p_state text, p_skip int)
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
    'mail', (select jsonb_build_object('on', a.email <> '' and 'mail' = any (s.channels),
      'sentAt', (select max(x.updated_at) from public.sq_sends x where x.kind = 'errors' and x.state = 'sent')) from public.sq_alerts a, public.sq_sender s),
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

-- 한 시간 동안 메일에 넣지 않는다. 목록에는 그대로 보인다
create function public.sq_admin_mute_error(p_id bigint)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  update public.sq_errors set muted_until = now() + interval '1 hour' where id = p_id and state = 'open';
end;
$$;

create function public.sq_admin_alerts()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  return (select jsonb_build_object('email', a.email, 'kinds', to_jsonb(a.kinds), 'channels', to_jsonb(s.channels), 'stage', s.stage,
      'test', (select jsonb_build_object('state', x.state, 'reason', x.reason, 'at', x.updated_at) from public.sq_sends x where x.kind = 'test' order by x.id desc limit 1))
    from public.sq_alerts a, public.sq_sender s);
end;
$$;

-- null 이면 그 칸은 그대로 둔다. 화면이 옛 값을 들고 있어도 다른 칸을 되돌리지 않는다
create function public.sq_admin_save_alerts(p_email text, p_kinds text[])
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  address text := coalesce(btrim(p_email), (select a.email from public.sq_alerts a));
begin
  perform public.sq_admin();
  p_kinds := coalesce(p_kinds, (select a.kinds from public.sq_alerts a));
  if not p_kinds <@ array['save', 'reject', 'job', 'screen', 'parent', 'send'] or char_length(address) > 100
    or (address <> '' and address !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$') then
    raise exception 'invalid value' using errcode = 'SQ003';
  end if;
  update public.sq_alerts set email = address, kinds = p_kinds where (email, kinds) is distinct from (address, p_kinds);
  -- 이메일 주소는 기록에 남기지 않는다
  if found then perform public.sq_admin_note('config', null, '오류 알림 메일 → ' || case when address = '' then '끔' else '바꿈' end); end if;
end;
$$;

-- 시험 메일. 돌려주는 값: queued 곧 보냄, many 한 시간에 5번을 넘음, none 받을 이메일이 없음
create function public.sq_admin_test_mail()
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  address text := (select a.email from public.sq_alerts a);
begin
  perform public.sq_admin();
  if address = '' then return 'none'; end if;
  perform pg_advisory_xact_lock(hashtextextended('sq_test_mail', 0));
  if (select count(*) from public.sq_sends s where s.kind = 'test' and s.created_at > now() - interval '1 hour') >= 5 then return 'many'; end if;
  insert into public.sq_sends (key, channel, kind, email) values ('test:' || gen_random_uuid(), 'mail', 'test', address);
  -- 열쇠를 방금 넣었을 수 있다. 10분을 기다리지 않고 다음 1분에 바로 본다
  update public.sq_sender set checked_at = '-infinity' where id;
  return 'queued';
end;
$$;

-- ---------------------------------------------------------------------------
-- 7. 실행 권한 — Supabase 는 새 함수를 anon 에게도 열어 주므로 먼저 모두 닫는다
-- ---------------------------------------------------------------------------

revoke all on function
  public.sq_save_device(text, text), public.sq_drop_device(text), public.sq_push_time(jsonb, timestamptz), public.sq_rows_notify(), public.sq_login_help(text), public.sq_mail_errors(),
  public.sq_send_due(), public.sq_take_sends(text, text[]), public.sq_finish_send(text, bigint, text, text), public.sq_watch(), public.sq_nightly(), public.sq_app_policy(text), public.sq_error_json(public.sq_errors),
  public.sq_admin_errors(text, int), public.sq_admin_mute_error(bigint), public.sq_admin_alerts(), public.sq_admin_save_alerts(text, text[]), public.sq_admin_test_mail()
from public, anon, authenticated;

grant execute on function public.sq_app_policy(text), public.sq_login_help(text), public.sq_drop_device(text) to anon, authenticated;
grant execute on function
  public.sq_save_device(text, text),
  public.sq_admin_errors(text, int), public.sq_admin_mute_error(bigint), public.sq_admin_alerts(), public.sq_admin_save_alerts(text, text[]), public.sq_admin_test_mail()
to authenticated;
grant execute on function public.sq_take_sends(text, text[]), public.sq_finish_send(text, bigint, text, text) to service_role;

-- ---------------------------------------------------------------------------
-- 8. 예약 — 시험용 DB 에는 pg_cron 이 없다
-- ---------------------------------------------------------------------------

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('sueopssok-send', '* * * * *', 'select public.sq_send_due()');
  end if;
end;
$$;
