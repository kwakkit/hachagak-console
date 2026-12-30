-- 0031 — 수업쏙(sueopssok) 사고가 났을 때 막기: 서버까지 막는 점검, 강제 로그아웃, 이상한 움직임 알리기.
--
--   - 점검 안내를 켜면 화면만이 아니라 회원·학부모·소개 함수도 답하지 않는다. 관리자 함수와 sq_app_policy 는 열어 둔다.
--   - 로그인 값은 로그아웃한 뒤에도 만료될 때까지(1시간) 통한다. 함수마다 auth.sessions 에 남아 있는 로그인인지 본다.
--   - 오류 코드: SQ008 점검 중, SQ009 끝난 로그인. 나머지는 0021·0024 와 같다.
-- 앱 쪽 코드와 시험은 sueopssok 저장소의 src/data/remote/client.ts, supabase/security.test.ts 에, 쓰는 때는 docs/security.md 에 있다.

-- 로그인 표를 읽지 못하면 아래 함수가 모든 사람을 막는다. 적용하기 전에 멈춘다
do $$
begin
  if not has_table_privilege('auth.sessions', 'select') or not has_table_privilege('auth.sessions', 'delete') then
    raise exception 'auth.sessions 를 읽고 지울 권한이 없다';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 1. 안에서만 쓰는 함수
-- ---------------------------------------------------------------------------

create function public.sq_check_open()
returns void
language plpgsql stable security definer set search_path = ''
as $$
begin
  if exists (select 1 from public.sq_app_config c where c.key = 'maintenance' and c.value <> 'null'::jsonb) then
    raise exception 'closed for maintenance' using errcode = 'SQ008';
  end if;
end;
$$;

-- 지금 부른 로그인의 번호
create function public.sq_session()
returns uuid
language sql stable set search_path = ''
as $$ select nullif(auth.jwt() ->> 'session_id', '')::uuid; $$;

-- 다른 기기에서 탈퇴해 계정까지 지워진 것은 막지 않는다. 볼 기록이 없고, 앱은 SQ001·SQ005 를 받아야 탈퇴한 것을 안다
create function public.sq_check_login()
returns void
language plpgsql stable security definer set search_path = ''
as $$
begin
  if exists (select 1 from auth.users u where u.id = auth.uid())
    and not exists (select 1 from auth.sessions s where s.id = public.sq_session() and s.user_id = auth.uid()) then
    raise exception 'signed out' using errcode = 'SQ009';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. 회원·학부모·소개 — 앞 파일의 것에 위의 확인만 더한다
-- ---------------------------------------------------------------------------

create or replace function public.sq_active_member()
returns uuid
language plpgsql stable security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
  found_state text;
begin
  perform public.sq_check_open();
  perform public.sq_check_login();
  select m.state into found_state from public.sq_members m where m.user_id = me;
  if found_state is null then raise exception 'not a member' using errcode = 'SQ001'; end if;
  if found_state <> 'active' then raise exception 'stopped' using errcode = 'SQ002'; end if;
  return me;
end;
$$;

create or replace function public.sq_me()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
begin
  perform public.sq_check_open();
  perform public.sq_check_login();
  update public.sq_members set last_seen_at = now()
    where user_id = me and last_seen_at < now() - interval '1 hour';
  return public.sq_member_json(me);
end;
$$;

create or replace function public.sq_join(p_name text, p_phone text, p_email text, p_agreed boolean, p_marketing boolean, p_version text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
  added int;
begin
  perform public.sq_check_open();
  perform public.sq_check_login();
  -- 런디캐스트의 익명 계정이나 콘솔의 이메일 계정으로는 가입하지 못한다
  if not exists (select 1 from auth.identities i where i.user_id = me and i.provider in ('kakao', 'google', 'apple'))
    and not exists (select 1 from public.sq_review_logins r where r.user_id = me)
  then
    raise exception 'social login only' using errcode = 'SQ005';
  end if;
  if p_agreed is not true then raise exception 'consent required' using errcode = 'SQ004'; end if;

  begin
    insert into public.sq_members (user_id, name, phone, email, marketing)
      values (me, btrim(p_name), p_phone, btrim(p_email), coalesce(p_marketing, false))
      on conflict (user_id) do nothing;
    get diagnostics added = row_count;
    if added = 1 then
      insert into public.sq_consents (user_id, kind, agreed, version)
        select me, k.kind, k.agreed, p_version
        from (values ('age14', true), ('terms', true), ('privacy', true), ('marketing', coalesce(p_marketing, false))) as k (kind, agreed);
    end if;
  exception when check_violation or not_null_violation then
    raise exception 'invalid value' using errcode = 'SQ003';
  end;
  return public.sq_member_json(me);
end;
$$;

create or replace function public.sq_leave()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
begin
  perform public.sq_check_open();
  perform public.sq_check_login();
  delete from public.sq_members where user_id = me;
  if found then perform public.sq_drop_login(me); end if;
end;
$$;

create or replace function public.sq_parent_student(p_token text)
returns table (user_id uuid, student_id text, student jsonb)
language plpgsql stable security definer set search_path = ''
as $$
#variable_conflict use_column
begin
  perform public.sq_check_open();
  return query
    with found as (
      select r.user_id, r.id, r.data, count(*) over () as total
      from public.sq_rows r
      join public.sq_members m on m.user_id = r.user_id and m.state = 'active'
      where r.kind = 'students' and r.data ->> 'linkToken' = p_token
        and p_token ~ '^[A-Za-z0-9_-]{32}$'
    )
    select f.user_id, f.id, f.data from found f where f.total = 1;
end;
$$;

create or replace function public.sq_intro_owner(p_slug text)
returns uuid
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.sq_check_open();
  return (
    select m.user_id from public.sq_members m
    where public.sq_slug_of(m.user_id) = p_slug and m.state = 'active' and m.intro_open
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. 관리자
-- ---------------------------------------------------------------------------

-- 로그아웃시킨 관리자의 로그인 값도 바로 막는다. 점검 중에도 관리자는 들어온다
create or replace function public.sq_admin()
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
  perform public.sq_check_login();
  return me;
end;
$$;

alter table public.sq_admin_log drop constraint if exists sq_admin_log_action_check;
alter table public.sq_admin_log add constraint sq_admin_log_action_check
  check (action in ('reveal', 'stop', 'resume', 'config', 'notice', 'answer', 'site', 'signout', 'signout_all'));

-- 선생님 한 명(p_id) 또는 모두(null)를 로그아웃시킨다. 모두일 때는 관리자도 넣고, 지금 부른 로그인만 남긴다.
-- 기기의 푸시 번호도 지운다. 잃어버린 기기에 알림이 가지 않고, 다시 로그인하면 앱이 새로 적는다
create function public.sq_admin_sign_out(p_id uuid, p_reason text)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  if char_length(btrim(coalesce(p_reason, ''))) not between 2 and 100
    or (p_id is not null and not exists (select 1 from public.sq_members m where m.user_id = p_id)) then
    raise exception 'invalid value' using errcode = 'SQ003';
  end if;
  -- auth.users 는 곽킷의 다른 서비스와 같이 쓴다. 수업쏙을 쓰는 사람만 고른다
  delete from auth.sessions s
    where s.id is distinct from public.sq_session()
      and (s.user_id = p_id or (p_id is null and (
        exists (select 1 from public.sq_members m where m.user_id = s.user_id) or exists (select 1 from public.sq_admins a where a.user_id = s.user_id))));
  delete from public.sq_devices d where p_id is null or d.user_id = p_id;
  perform public.sq_admin_note(case when p_id is null then 'signout_all' else 'signout' end, p_id, btrim(p_reason));
end;
$$;

-- 0024 의 것에서 바꾼 기록에 모두 로그아웃을 더한다
create or replace function public.sq_admin_config()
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
      from (select * from public.sq_admin_log x where x.action in ('config', 'signout_all') order by x.id desc limit 20) l
    )
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. 이상한 움직임 — 오류 목록과 메일에 guard 로 올린다
-- ---------------------------------------------------------------------------

alter table public.sq_errors drop constraint sq_errors_kind_check;
alter table public.sq_errors add constraint sq_errors_kind_check check (kind in ('screen', 'save', 'reject', 'parent', 'job', 'send', 'guard'));
alter table public.sq_alerts alter column kinds set default '{guard,save,reject,job,screen,parent,send}';
update public.sq_alerts set kinds = array_prepend('guard', kinds) where id and not 'guard' = any (kinds);

-- 0026 의 것에서 받는 종류에 guard 를 더한다
create or replace function public.sq_admin_save_alerts(p_email text, p_kinds text[])
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  address text := coalesce(btrim(p_email), (select a.email from public.sq_alerts a));
begin
  perform public.sq_admin();
  p_kinds := coalesce(p_kinds, (select a.kinds from public.sq_alerts a));
  if not p_kinds <@ array['guard', 'save', 'reject', 'job', 'screen', 'parent', 'send'] or char_length(address) > 100
    or (address <> '' and address !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$') then
    raise exception 'invalid value' using errcode = 'SQ003';
  end if;
  update public.sq_alerts set email = address, kinds = p_kinds where (email, kinds) is distinct from (address, p_kinds);
  -- 이메일 주소는 기록에 남기지 않는다
  if found then perform public.sq_admin_note('config', null, '오류 알림 메일 → ' || case when address = '' then '끔' else '바꿈' end); end if;
end;
$$;

-- reveal 가린 회원 정보를 한 시간에 10번 이상 봄, admin 관리자가 새로 등록됨, send 푸시와 메일이 한 시간에 300건 이상 쌓임
create function public.sq_watch_guard()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  one record;
begin
  for one in
    with seen as (
      select 'reveal' as subject, l.created_at as at, 10 as least_total, interval '1 hour' as span from public.sq_admin_log l where l.action = 'reveal'
      union all select 'admin', a.created_at, 1, interval '1 day' from public.sq_admins a
      union all select 'send', s.created_at, 300, interval '1 hour' from public.sq_sends s
    )
    select x.subject, count(*)::int as total, min(x.at) as first_at, max(x.at) as last_at,
      e.state = 'done' or (x.subject = 'admin' and max(x.at) > e.last_at) as fresh
    from seen x left join public.sq_errors e on e.key = 'guard:' || x.subject
    where x.at > coalesce(e.closed_to, '-infinity') and x.at > now() - x.span
    group by x.subject, x.least_total, e.state, e.last_at
    having count(*) >= x.least_total
  loop
    perform public.sq_open_error('guard', one.subject, 'urgent', one.total, 0, '', one.first_at, one.last_at);
    -- 해결한 뒤 다시 생겼거나 관리자가 또 등록된 것은 새 일이다. 같은 오류를 6시간에 한 번만 보내는 것에 걸리지 않게 한다
    if one.fresh then update public.sq_errors set mailed_at = null where key = 'guard:' || one.subject; end if;
  end loop;
end;
$$;

-- 0026 의 것에 이상한 움직임을 더하고, 점검과 로그아웃으로 막힌 것은 저장 실패로 세지 않는다. 옛 앱은 그것도 오류로 보낸다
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
      select r.*, case when r.kind = 'screen' then r.screen else '' end as subject from public.sq_error_reports r where r.code not in ('SQ008', 'SQ009')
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
  perform public.sq_watch_guard();
  perform public.sq_mail_errors();
  update public.sq_jobs set ran_at = now() where name = 'watch';
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. 실행 권한 — 고친 함수의 권한은 그대로다. 새 함수는 anon 에게도 열리므로 먼저 모두 닫는다
-- ---------------------------------------------------------------------------

revoke all on function
  public.sq_check_open(), public.sq_session(), public.sq_check_login(), public.sq_watch_guard(), public.sq_admin_sign_out(uuid, text)
from public, anon, authenticated;
grant execute on function public.sq_admin_sign_out(uuid, text) to authenticated;
