-- 0021 — 수업쏙(sueopssok) 회원과 기록 동기화.
--
-- 이 프로젝트의 auth.users 는 하차각 콘솔·런디캐스트와 같이 쓴다. 로그인했다는 것만으로는 아무것도 열지 않고,
-- 수업쏙 회원(sq_members)인지 함수 안에서 확인한다.
--   - 표는 앱에 직접 열지 않는다. RLS 를 켜고 정책을 두지 않으며, 앱은 sq_* 함수만 부른다.
--   - 사용자 id 는 늘 토큰(auth.uid())에서 꺼낸다.
--   - 오류는 코드로 가른다: SQ001 회원이 아님, SQ002 멈춘 계정, SQ003 받을 수 없는 값, SQ004 동의 없음, SQ005 SNS 로그인이 아님.
-- 앱 쪽 코드와 시험은 sueopssok 저장소의 src/data/remote/, supabase/ 에 있다.

-- ---------------------------------------------------------------------------
-- 1. 표
-- ---------------------------------------------------------------------------

create table public.sq_members (
  user_id uuid primary key references auth.users on delete cascade,
  name text not null check (char_length(name) between 1 and 30),
  phone text not null check (phone ~ '^01[0-9]{8,9}$'),
  email text not null check (char_length(email) <= 200 and email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  marketing boolean not null default false,
  state text not null default 'active' check (state in ('active', 'stopped')),
  joined_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now()
);

-- 무엇에 언제 동의했는지. 고치지 않고 쌓기만 한다.
create table public.sq_consents (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.sq_members on delete cascade,
  kind text not null check (kind in ('age14', 'terms', 'privacy', 'marketing')),
  agreed boolean not null,
  version text not null check (char_length(version) between 1 and 20),
  created_at timestamptz not null default now()
);
create index sq_consents_user_idx on public.sq_consents (user_id, created_at);

-- 선생님 기록 한 줄. data 가 null 이면 지운 것이다(다른 기기에도 지웠다고 알려야 해서 줄은 남긴다).
create sequence public.sq_rows_seq;
create table public.sq_rows (
  user_id uuid not null references public.sq_members on delete cascade,
  kind text not null check (kind in ('profile', 'settings', 'students', 'schedules', 'lessons', 'ledger', 'makeups', 'bills', 'plans', 'templates')),
  id text not null check (char_length(id) between 1 and 200),
  data jsonb,
  seq bigint not null default nextval('public.sq_rows_seq'),
  updated_at timestamptz not null default now(),
  primary key (user_id, kind, id)
);
create index sq_rows_pull_idx on public.sq_rows (user_id, seq);

-- 앱을 다시 올리지 않고 바꾸는 값
create table public.sq_app_config (
  key text primary key check (key ~ '^[a-z][a-z0-9_]{0,63}$'),
  value jsonb not null,
  description text,
  updated_at timestamptz not null default now()
);
create trigger sq_app_config_touch before update on public.sq_app_config
  for each row execute function public.touch_updated_at();
insert into public.sq_app_config (key, value, description) values
  ('min_version_android', '"0"', '이보다 낮은 안드로이드 앱은 업데이트해야 쓸 수 있다'),
  ('min_version_ios', '"0"', '이보다 낮은 iPhone 앱은 업데이트해야 쓸 수 있다'),
  ('maintenance', 'null', '점검 안내 글. null 이면 점검이 아니다'),
  ('free_students', '3', '무료로 쓰는 학생 수'),
  ('show_tools', 'true', '도구 메뉴를 보일지'),
  ('billing_open', 'false', '이용권을 팔기 시작했는지. false 면 학생 수를 막지 않는다');

alter table public.sq_members enable row level security;
alter table public.sq_consents enable row level security;
alter table public.sq_rows enable row level security;
alter table public.sq_app_config enable row level security;
revoke all on public.sq_members, public.sq_consents, public.sq_rows, public.sq_app_config from anon, authenticated;
revoke all on sequence public.sq_rows_seq from anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2. 안에서만 쓰는 함수
-- ---------------------------------------------------------------------------

-- 부른 사람이 쓸 수 있는 회원이면 id 를, 아니면 오류를 낸다.
create function public.sq_active_member()
returns uuid
language plpgsql stable security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
  found_state text;
begin
  select m.state into found_state from public.sq_members m where m.user_id = me;
  if found_state is null then raise exception 'not a member' using errcode = 'SQ001'; end if;
  if found_state <> 'active' then raise exception 'stopped' using errcode = 'SQ002'; end if;
  return me;
end;
$$;

create function public.sq_member_json(p_user uuid)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'name', m.name, 'phone', m.phone, 'email', m.email, 'marketing', m.marketing, 'state', m.state,
    'joinedAt', m.joined_at,
    'agreedAt', (select max(c.created_at) from public.sq_consents c where c.user_id = m.user_id and c.kind = 'terms' and c.agreed)
  )
  from public.sq_members m where m.user_id = p_user;
$$;

-- ---------------------------------------------------------------------------
-- 3. 앱이 부르는 함수 — 회원
-- ---------------------------------------------------------------------------

-- 내 회원 정보. 회원이 아니면 null.
create function public.sq_me()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
begin
  update public.sq_members set last_seen_at = now()
    where user_id = me and last_seen_at < now() - interval '1 hour';
  return public.sq_member_json(me);
end;
$$;

-- 가입. 응답을 못 받아 다시 불러도 회원은 한 명이고 동의 기록은 한 번만 남는다.
create function public.sq_join(p_name text, p_phone text, p_email text, p_agreed boolean, p_marketing boolean, p_version text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
  added int;
begin
  -- 런디캐스트의 익명 계정이나 콘솔의 이메일 계정으로는 가입하지 못한다
  if not exists (select 1 from auth.identities i where i.user_id = me and i.provider in ('kakao', 'google', 'apple')) then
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

create function public.sq_save_member(p_name text, p_phone text, p_email text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
begin
  begin
    update public.sq_members set name = btrim(p_name), phone = p_phone, email = btrim(p_email) where user_id = me;
  exception when check_violation or not_null_violation then
    raise exception 'invalid value' using errcode = 'SQ003';
  end;
  return public.sq_member_json(me);
end;
$$;

-- 소식 받기를 켜고 끈다. 바뀔 때만 기록을 남긴다.
create function public.sq_set_marketing(p_on boolean, p_version text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
  changed int;
begin
  begin
    update public.sq_members set marketing = p_on where user_id = me and marketing is distinct from p_on;
    get diagnostics changed = row_count;
    if changed = 1 then
      insert into public.sq_consents (user_id, kind, agreed, version) values (me, 'marketing', p_on, p_version);
    end if;
  exception when check_violation or not_null_violation then
    raise exception 'invalid value' using errcode = 'SQ003';
  end;
  return public.sq_member_json(me);
end;
$$;

-- 탈퇴. 회원 정보·동의 기록·수업 기록을 모두 지운다. 두 번 불러도 된다. 멈춘 계정도 탈퇴할 수 있다.
-- 하차각·런디캐스트에서도 쓰는 계정이면 로그인 계정은 남긴다. 지우면 그쪽 정보까지 함께 사라진다.
create function public.sq_leave()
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
    and not exists (select 1 from public.lc_devices d where d.id = me)
  then
    delete from auth.users where id = me;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. 앱이 부르는 함수 — 기록 맞추기
-- ---------------------------------------------------------------------------

-- 바뀐 줄을 받는다(한 번에 200줄). 같은 줄을 다시 보내도 결과가 같다.
-- 받을 수 없는 줄은 건너뛰고 이름을 돌려준다. 한 줄 때문에 뒤의 기록까지 막히지 않게 한다.
create function public.sq_push(p_rows jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
  item jsonb;
  body jsonb;
  rejected jsonb := '[]';
begin
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 200 then
    raise exception 'invalid rows' using errcode = 'SQ003';
  end if;
  -- 한 사람의 쓰기와 읽기를 한 줄로 세운다. 번호(seq)가 작은 줄이 늦게 저장되면 다른 기기가 그 줄을 놓친다
  perform pg_advisory_xact_lock(hashtextextended('sq_rows:' || me::text, 0));

  for item in select value from jsonb_array_elements(p_rows) loop
    begin
      body := nullif(item -> 'data', 'null'::jsonb);
      if octet_length(body::text) > 65536 or (body is not null and jsonb_typeof(body) <> 'object') then
        raise exception 'invalid row' using errcode = 'check_violation';
      end if;
      insert into public.sq_rows as r (user_id, kind, id, data) values (me, item ->> 'kind', item ->> 'id', body)
        on conflict (user_id, kind, id) do update
          set data = excluded.data, seq = nextval('public.sq_rows_seq'), updated_at = now()
          where r.data is distinct from excluded.data;
    exception when check_violation or not_null_violation then
      rejected := rejected || to_jsonb(coalesce(item ->> 'kind', '') || ':' || coalesce(item ->> 'id', ''));
    end;
  end loop;
  return jsonb_build_object('rejected', rejected);
end;
$$;

-- p_since 뒤에 바뀐 줄을 순서대로 준다. 돌려준 cursor 를 다음에 p_since 로 넣는다.
create function public.sq_pull(p_since text, p_page int)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
  since bigint;
  result jsonb;
begin
  if p_since is not null and p_since !~ '^[0-9]{1,18}$' then
    raise exception 'invalid cursor' using errcode = 'SQ003';
  end if;
  since := coalesce(p_since::bigint, 0);
  perform pg_advisory_xact_lock(hashtextextended('sq_rows:' || me::text, 0));

  select jsonb_build_object(
    'rows', coalesce(jsonb_agg(jsonb_build_object('kind', page.kind, 'id', page.id, 'data', page.data) order by page.seq), '[]'::jsonb),
    'cursor', coalesce(max(page.seq), since)::text
  ) into result
  from (
    select r.kind, r.id, r.data, r.seq from public.sq_rows r
    where r.user_id = me and r.seq > since
    order by r.seq
    limit least(greatest(coalesce(p_page, 500), 1), 500)
  ) page;
  return result;
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. 앱이 부르는 함수 — 점검·업데이트(로그인 전에도 읽는다)
-- ---------------------------------------------------------------------------

create function public.sq_app_policy(p_platform text)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'minVersion', coalesce((select c.value from public.sq_app_config c where c.key = 'min_version_' || p_platform), '"0"'::jsonb),
    'maintenance', (select c.value from public.sq_app_config c where c.key = 'maintenance'),
    'freeStudents', (select c.value from public.sq_app_config c where c.key = 'free_students'),
    'showTools', (select c.value from public.sq_app_config c where c.key = 'show_tools'),
    'billingOpen', (select c.value from public.sq_app_config c where c.key = 'billing_open')
  );
$$;

-- ---------------------------------------------------------------------------
-- 6. 실행 권한 — Supabase 는 새 함수를 anon 에게도 열어 주므로 먼저 모두 닫는다
-- ---------------------------------------------------------------------------

revoke all on function
  public.sq_active_member(), public.sq_member_json(uuid), public.sq_me(), public.sq_join(text, text, text, boolean, boolean, text),
  public.sq_save_member(text, text, text), public.sq_set_marketing(boolean, text), public.sq_leave(),
  public.sq_push(jsonb), public.sq_pull(text, int), public.sq_app_policy(text)
from public, anon, authenticated;

grant execute on function
  public.sq_me(), public.sq_join(text, text, text, boolean, boolean, text), public.sq_save_member(text, text, text),
  public.sq_set_marketing(boolean, text), public.sq_leave(), public.sq_push(jsonb), public.sq_pull(text, int)
to authenticated;
grant execute on function public.sq_app_policy(text) to anon, authenticated;
