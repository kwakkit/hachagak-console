-- 0034 — 수업쏙(sueopssok) 1.0.2 전에 마저 고치는 것.
--
--   - sq_push: 두 기기에서 같은 청구를 고치면 입금 기록이 사라지지 않게 합친다. 지운 학생·청구가 늦은 기기 때문에 되살아나지 않게 한다.
--     매달 받는 청구의 횟수를 0으로 맞춘다. 한 사람이 저장할 수 있는 양에 한도를 둔다.
--   - sq_join·sq_leave·sq_unlink_kakao: 이용이 멈춘 계정이 탈퇴했다가 다시 가입해도 멈춘 채로 둔다.
--   - sq_watch: 해결로 표시한 뒤에 늦게 도착한 오류도 센다.
--
-- 앱은 학생과 청구 줄에 base(고치기 전에 서버에서 받은 것)를 더 보낸다. 새로 만든 줄이면 null 이다.
-- again 은 보내지 못한 지우기 위에 되돌리거나 새로 만든 줄이라는 표시다.
-- 1.0.1 은 base 를 보내지 않는다. 지운 것과 아직 못 본 것을 가를 수 없어 전처럼 보낸 것으로 덮는다.
-- 앱 쪽 코드와 시험은 sueopssok 저장소의 src/data/rows.ts, supabase/leftovers.test.ts 에 있다.

-- ---------------------------------------------------------------------------
-- 1. 청구 합치기
-- ---------------------------------------------------------------------------

-- 목록 하나를 합친다. p_saved 서버, p_mine 보낸 것, p_base 그 기기가 고치기 전에 본 것, p_key 같은 것인지 보는 칸.
-- 서버에 있는 것은 그 기기가 보고서 뺀 것만 빠지고, 보낸 것은 서버에서 이미 뺀 것만 빠진다
create function public.sq_merge_list(p_saved jsonb, p_mine jsonb, p_base jsonb, p_key text)
returns jsonb
language sql immutable set search_path = ''
as $$
  with saved as (select value, ordinality as at, value ->> p_key as k from jsonb_array_elements(coalesce(p_saved, '[]')) with ordinality),
    mine as (select value, ordinality as at, value ->> p_key as k from jsonb_array_elements(coalesce(p_mine, '[]')) with ordinality),
    base as (select value ->> p_key as k from jsonb_array_elements(coalesce(p_base, '[]')))
  select coalesce(jsonb_agg(x.value order by x.part, x.at), '[]'::jsonb) from (
    select 1 as part, s.at, s.value from saved s where s.k in (select k from mine) or s.k not in (select k from base)
    union all
    select 2, m.at, m.value from mine m where m.k not in (select k from saved) and m.k not in (select k from base)
  ) x;
$$;

-- 칸마다 합친다. 보낸 기기가 바꾼 칸은 그것을, 바꾸지 않은 칸은 서버의 것을 둔다
create function public.sq_merge_fields(p_saved jsonb, p_mine jsonb, p_base jsonb)
returns jsonb
language sql immutable set search_path = ''
as $$
  select (p_saved - coalesce((select array_agg(k) from jsonb_object_keys(coalesce(p_base, '{}')) k where not p_mine ? k), '{}'))
    || coalesce((select jsonb_object_agg(m.key, m.value) from jsonb_each(p_mine) m where m.value is distinct from p_base -> m.key), '{}');
$$;

create function public.sq_merge_bill(p_saved jsonb, p_mine jsonb, p_base jsonb)
returns jsonb
language plpgsql immutable set search_path = ''
as $$
declare
  saved_payments jsonb := coalesce(p_saved -> 'payments', '[]');
  base_payments jsonb := coalesce(p_base -> 'payments', '[]');
  mine_payments jsonb;
  payments jsonb;
  notices jsonb;
  -- 금액과 함께 움직이는 칸
  money constant text[] := array['amount', 'count', 'title', 'full'];
  merged jsonb := public.sq_merge_fields(p_saved, p_mine, p_base);
  source jsonb;
begin
  -- 같은 날 같은 금액을 두 기기에서 따로 적었으면 입금 한 번을 두 번 적은 것이다. 서로 못 본 것끼리 하나씩 짝지어 먼저 온 것만 둔다
  with saved as (select value ->> 'id' as id, value ->> 'amount' as amount, value ->> 'date' as date from jsonb_array_elements(saved_payments)),
    mine as (select value, ordinality as at, value ->> 'id' as id, value ->> 'amount' as amount, value ->> 'date' as date from jsonb_array_elements(coalesce(p_mine -> 'payments', '[]')) with ordinality),
    base as (select value ->> 'id' as id from jsonb_array_elements(base_payments)),
    fresh as (select m.id, m.amount, m.date, row_number() over (partition by m.amount, m.date order by m.at) as n from mine m
      where m.id not in (select id from base) and m.id not in (select id from saved)),
    unseen as (select s.amount, s.date, count(*) as total from saved s where s.id not in (select id from base) and s.id not in (select id from mine) group by 1, 2)
  select coalesce(jsonb_agg(m.value order by m.at), '[]'::jsonb) into mine_payments from mine m
    where not exists (select 1 from fresh f join unseen u on u.amount = f.amount and u.date = f.date where f.id = m.id and f.n <= u.total);
  payments := public.sq_merge_list(saved_payments, mine_payments, base_payments, 'id');
  -- 한쪽은 받은 기록을 지웠고 한쪽은 그 돈을 돌려준 것으로 적었다. 받은 적이 없으니 돌려준 것도 없다
  if (select sum((p ->> 'amount')::bigint) from jsonb_array_elements(payments) p) < 0 then
    select coalesce(jsonb_agg(p.value order by p.ordinality), '[]'::jsonb) into payments
      from jsonb_array_elements(payments) with ordinality p where (p.value ->> 'amount')::bigint > 0;
  end if;

  -- 안내는 날마다 하나다. 합치면 처음 것이 바뀔 수 있어 종류를 다시 적는다
  select coalesce(jsonb_agg(jsonb_set(n.value, '{kind}', case when n.at = 1 then '"first"'::jsonb else '"again"'::jsonb end) order by n.at), '[]'::jsonb) into notices
    from (select value, row_number() over (order by value ->> 'date') as at
      from jsonb_array_elements(public.sq_merge_list(p_saved -> 'notices', p_mine -> 'notices', p_base -> 'notices', 'date'))) n;

  -- 받은 돈이 있으면 금액을 바꾸지 않는다. 그 돈을 적은 쪽의 금액을 쓴다
  if jsonb_array_length(payments) > 0 then
    source := case when exists (select 1 from jsonb_array_elements(payments) p
      where p -> 'id' in (select s -> 'id' from jsonb_array_elements(saved_payments) s)) then p_saved else p_mine end;
    merged := (merged - money) || (select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) from jsonb_each(source) where key = any (money));
  end if;
  return merged || jsonb_build_object('payments', payments, 'notices', notices,
    'extras', public.sq_merge_list(p_saved -> 'extras', p_mine -> 'extras', p_base -> 'extras', 'id'));
end;
$$;

-- 합친 청구에 맞춰 채운 횟수를 다시 적는다. 앱의 fillCount(src/data/actions/fees.ts)와 같은 계산이다.
-- 지금 횟수로 받는 학생이 아니면 건드리지 않는다
create function public.sq_fill_count(p_user uuid, p_bill jsonb)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  entry text := 'payment:' || (p_bill ->> 'id');
  kept jsonb;
  total bigint := (p_bill ->> 'amount')::bigint + (select coalesce(sum((e ->> 'amount')::bigint), 0) from jsonb_array_elements(p_bill -> 'extras') e);
  paid bigint := (select coalesce(sum((p ->> 'amount')::bigint), 0) from jsonb_array_elements(p_bill -> 'payments') p);
  last jsonb := p_bill -> 'payments' -> -1;
  lessons int := (p_bill ->> 'count')::int;
  delta int := 0;
  was_full boolean;
  body jsonb;
begin
  if not exists (select 1 from public.sq_rows s where s.user_id = p_user and s.kind = 'students' and s.id = p_bill ->> 'studentId' and s.data ->> 'feeType' = 'count') then return; end if;
  select r.data into kept from public.sq_rows r where r.user_id = p_user and r.kind = 'ledger' and r.id = entry;
  if lessons > 0 and paid > 0 then
    if (last ->> 'amount')::bigint < 0 then
      -- 모두 받은 적이 있어야 채운 횟수가 있다. 채운 줄은 청구보다 먼저 온 지우기로 이미 없을 수 있다
      select coalesce(bool_or(x.so_far >= total), false) into was_full
        from (select sum((p.value ->> 'amount')::bigint) over (order by p.ordinality) as so_far from jsonb_array_elements(p_bill -> 'payments') with ordinality p) x;
      if kept is not null or was_full then delta := round(lessons * paid::numeric / nullif(total, 0)); end if;
    elsif paid >= total then delta := lessons; end if;
  end if;
  if coalesce(delta, 0) > 0 then
    body := coalesce(kept, jsonb_build_object('id', entry, 'studentId', p_bill -> 'studentId', 'kind', 'payment', 'date', last -> 'date', 'reason', '수강료 받음',
      'at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))) || jsonb_build_object('delta', delta);
  end if;
  if body is null and kept is null then return; end if;
  insert into public.sq_rows as r (user_id, kind, id, data) values (p_user, 'ledger', entry, body)
    on conflict (user_id, kind, id) do update set data = excluded.data, seq = nextval('public.sq_rows_seq'), updated_at = now()
      where r.data is distinct from excluded.data;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. 기록 저장 — 0033 의 것을 바꾼다
-- ---------------------------------------------------------------------------

-- 한 사람이 저장할 수 있는 바이트. DB 를 곽킷의 다른 서비스와 같이 쓴다.
-- 학생 40명을 가르치면 한 해에 1~2MB 라 오래 써도 닿지 않는다
create function public.sq_room_limit()
returns bigint
language sql immutable set search_path = ''
as $$ select 30 * 1024 * 1024::bigint; $$;

create or replace function public.sq_push(p_rows jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
  item jsonb;
  sent jsonb;
  body jsonb;
  base jsonb;
  old jsonb;
  used bigint;
  grown bigint;
  deleted boolean;
  refill boolean;
  rejected jsonb := '[]';
begin
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 200 then
    raise exception 'invalid rows' using errcode = 'SQ003';
  end if;
  -- 한 사람의 쓰기와 읽기를 한 줄로 세운다. 번호(seq)가 작은 줄이 늦게 저장되면 다른 기기가 그 줄을 놓친다
  perform pg_advisory_xact_lock(hashtextextended('sq_rows:' || me::text, 0));
  -- 줄마다 번호와 색인이 차지하는 것을 200바이트로 친다
  select coalesce(sum(coalesce(pg_column_size(r.data), 0) + 200), 0) into used from public.sq_rows r where r.user_id = me;

  for item in select value from jsonb_array_elements(p_rows) loop
    begin
      sent := nullif(item -> 'data', 'null'::jsonb);
      base := nullif(item -> 'base', 'null'::jsonb);
      if octet_length(sent::text) > 65536 or octet_length(base::text) > 65536
        or (sent is not null and jsonb_typeof(sent) <> 'object') or (base is not null and jsonb_typeof(base) <> 'object') then
        raise exception 'invalid row' using errcode = 'check_violation';
      end if;
      old := null;
      select r.data into old from public.sq_rows r where r.user_id = me and r.kind = item ->> 'kind' and r.id = item ->> 'id';
      deleted := found and old is null;
      -- 지우거나 줄이는 것, 크기가 그대로인 것은 언제나 받는다. 자리가 없어도 학부모 링크는 바꿀 수 있어야 한다
      grown := coalesce(octet_length(sent::text), 0) - coalesce(octet_length(old::text), 0);
      if grown > 0 and used + grown > public.sq_room_limit() then
        raise exception 'no room' using errcode = 'check_violation';
      end if;
      body := sent;
      refill := false;

      -- 지운 학생의 기록이다. 인터넷이 없던 기기가 늦게 보냈다. 지운 것으로 두고 그 기기도 지우게 한다.
      -- 지우기를 되돌릴 때는 학생 줄이 먼저 와서 여기에 걸리지 않는다
      if sent ? 'studentId' and exists (
        select 1 from public.sq_rows s where s.user_id = me and s.kind = 'students' and s.id = sent ->> 'studentId' and s.data is null) then
        body := null;
      elsif deleted and item ->> 'kind' = 'inquiries' then
        body := null;
      -- 지운 줄을 그 기기는 아직 있는 줄로 알고 고쳤다. 그 기기가 지웠다가 되돌렸거나 새로 만든 것이면 base 가 없거나 again 이 있다.
      -- 청구는 그사이 적은 입금이 있으면 살린다
      elsif deleted and base is not null and sent is not null and not item ? 'again' and item ->> 'kind' in ('students', 'bills')
        and not (item ->> 'kind' = 'bills' and public.sq_merge_list('[]', sent -> 'payments', base -> 'payments', 'id') <> '[]'::jsonb) then
        body := null;
      -- 응답을 못 받은 앱이 같은 물음을 다시 보냈는데 그사이 학부모가 답했다. askId 는 물을 때마다 새로 만든다.
      -- 1.0.1 은 askId 를 만들지 않고, 받은 것이 있으면 다시 물을 때도 옛것을 그대로 보낸다. 그래서 물은 시간도 같은지 본다
      elsif item ->> 'kind' = 'makeups' and old ->> 'state' = 'answered' and sent ->> 'state' = 'asked'
        and old ->> 'askId' = sent ->> 'askId' and old -> 'options' = sent -> 'options' then
        body := old;
      -- 바꾸지 않은 칸은 서버의 것을 둔다. 새로 만들어 닫은 학부모 링크가 늦은 기기 때문에 다시 열리지 않게 한다
      elsif item ->> 'kind' = 'students' and base is not null and sent is not null and old is not null then
        body := public.sq_merge_fields(old, sent, base);
      elsif item ->> 'kind' = 'bills' and item ? 'base' and old is not null then
        if sent is not null then
          body := public.sq_merge_bill(old, sent, base);
        -- 청구를 지웠는데 그 기기가 못 본 입금이 있다. 지우지 않는다. 학생까지 지웠으면 함께 지운다
        elsif not exists (select 1 from public.sq_rows s where s.user_id = me and s.kind = 'students' and s.id = old ->> 'studentId' and s.data is null)
          and public.sq_merge_list(old -> 'payments', '[]', base -> 'payments', 'id') <> '[]'::jsonb then
          body := old;
        end if;
        refill := body is not null and body is distinct from sent;
      end if;
      -- 매달 받는 청구에는 횟수가 없다. 1.0.1 은 4회로 적는다
      if item ->> 'kind' = 'bills' and body ->> 'title' like '% 한 달' and body -> 'count' <> '0'::jsonb then
        body := jsonb_set(body, '{count}', '0');
      end if;

      -- 보낸 것과 다르게 저장했으면 바뀐 것이 없어도 번호를 올린다. 그래야 보낸 기기가 저장된 것을 다시 받는다
      insert into public.sq_rows as r (user_id, kind, id, data) values (me, item ->> 'kind', item ->> 'id', body)
        on conflict (user_id, kind, id) do update
          set data = excluded.data, seq = nextval('public.sq_rows_seq'), updated_at = now()
          where r.data is distinct from excluded.data or excluded.data is distinct from sent;
      if refill then perform public.sq_fill_count(me, body); end if;
      used := used + grown;
    exception when check_violation or not_null_violation then
      rejected := rejected || to_jsonb(coalesce(item ->> 'kind', '') || ':' || coalesce(item ->> 'id', ''));
    end;
  end loop;
  return jsonb_build_object('rejected', rejected);
end;
$$;

-- 이미 저장된 매달 청구의 횟수. 번호를 올려 기기들도 받게 한다
update public.sq_rows set data = jsonb_set(data, '{count}', '0'), seq = nextval('public.sq_rows_seq'), updated_at = now()
  where kind = 'bills' and data ->> 'title' like '% 한 달' and data -> 'count' <> '0'::jsonb;

-- ---------------------------------------------------------------------------
-- 3. 멈춘 계정이 나갔다 들어와도 멈춘 채로 두기
-- ---------------------------------------------------------------------------

-- 이용이 멈춘 채로 나간 로그인. 누구인지 알 수 없게 바꾼 값만 1년 둔다. 한 사람의 로그인 여러 개는 person 이 같다
create table public.sq_stopped_logins (
  login text primary key,
  person uuid not null,
  created_at timestamptz not null default now()
);
-- 카카오 회원번호는 짧은 숫자라 그냥 바꾸면 모두 넣어 보고 되찾을 수 있다. 서버마다 다른 비밀값을 섞는다
create table public.sq_login_secret (
  id boolean primary key default true check (id),
  secret text not null default gen_random_uuid()::text || gen_random_uuid()::text
);
insert into public.sq_login_secret default values;
alter table public.sq_stopped_logins enable row level security;
alter table public.sq_login_secret enable row level security;
revoke all on public.sq_stopped_logins, public.sq_login_secret from anon, authenticated;

create function public.sq_login_marks(p_user uuid)
returns text[]
language sql stable security definer set search_path = ''
as $$
  select coalesce(array_agg(encode(sha256(convert_to(s.secret || ':' || i.provider || ':' || i.provider_id, 'UTF8')), 'hex')), '{}')
  from auth.identities i cross join public.sq_login_secret s where i.user_id = p_user and i.provider_id is not null;
$$;

create function public.sq_keep_stop(p_user uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  marks text[] := public.sq_login_marks(p_user);
  who uuid;
begin
  if not exists (select 1 from public.sq_members m where m.user_id = p_user and m.state = 'stopped') then return; end if;
  select s.person into who from public.sq_stopped_logins s where s.login = any (marks) limit 1;
  who := coalesce(who, gen_random_uuid());
  insert into public.sq_stopped_logins (login, person) select mark, who from unnest(marks) mark
    on conflict (login) do update set created_at = now(), person = excluded.person;
end;
$$;

-- 0031 의 것에 멈춘 적이 있는지 보는 것을 더한다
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
      -- 멈춘 채로 나간 사람이다. 들어오게 하되 멈춘 상태로 둔다. 까닭을 알리는 화면이 나오고 관리자가 풀 수 있다
      if exists (select 1 from public.sq_stopped_logins s where s.login = any (public.sq_login_marks(me))) then
        update public.sq_members set state = 'stopped' where user_id = me;
      end if;
    end if;
  exception when check_violation or not_null_violation then
    raise exception 'invalid value' using errcode = 'SQ003';
  end;
  return public.sq_member_json(me);
end;
$$;

-- 0031 의 것에 표시를 남기는 것을 더한다
create or replace function public.sq_leave()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
begin
  perform public.sq_check_open();
  perform public.sq_check_login();
  perform public.sq_keep_stop(me);
  delete from public.sq_members where user_id = me;
  if found then perform public.sq_drop_login(me); end if;
end;
$$;

-- 0029 의 것에 표시를 남기는 것을 더한다
create or replace function public.sq_unlink_kakao(p_kakao_id text)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  who uuid;
  was_member boolean;
begin
  -- 카카오 번호를 지우기 전에 적는다
  select i.user_id into who from auth.identities i where i.provider = 'kakao' and i.provider_id = p_kakao_id;
  perform public.sq_keep_stop(who);
  delete from auth.identities i where i.provider = 'kakao' and i.provider_id = p_kakao_id returning i.user_id into who;
  if who is null then return 'none'; end if;

  -- 계정이 남는 경우를 위해 카카오가 준 회원번호·별명·사진 주소를 지우고, 남은 로그인 방법으로 다시 적는다. 앱은 여기의 providers 를 보인다
  update auth.users u set
    raw_app_meta_data = (coalesce(u.raw_app_meta_data, '{}') - 'provider' - 'providers') || coalesce((
      select jsonb_build_object('provider', min(i.provider), 'providers', jsonb_agg(distinct i.provider))
      from auth.identities i where i.user_id = who having count(*) > 0), '{}'),
    raw_user_meta_data = coalesce(
      (select i.identity_data from auth.identities i where i.user_id = who and i.provider in ('google', 'apple') order by i.provider desc limit 1),
      coalesce(u.raw_user_meta_data, '{}') - array['iss', 'sub', 'provider_id', 'name', 'full_name', 'user_name', 'preferred_username', 'nickname',
        'avatar_url', 'picture', 'email', 'email_verified', 'phone_verified'])
  where u.id = who;

  -- 이메일이 같으면 카카오와 Google 이 한 계정으로 묶인다. Google 로 들어올 수 있으면 기록을 지우지 않는다
  if exists (select 1 from auth.identities i where i.user_id = who and i.provider in ('google', 'apple')) then return 'kept'; end if;

  delete from public.sq_members where user_id = who;
  was_member := found;
  -- 가입을 마치지 않은 사람도 들어올 방법이 더 없으면 로그인 계정을 지운다
  if was_member or not exists (select 1 from auth.identities i where i.user_id = who) then
    perform public.sq_drop_login(who);
  end if;
  return 'left';
end;
$$;

-- 0024 의 것에 다시 열 때 표시를 지우는 것을 더한다
create or replace function public.sq_admin_set_state(p_id uuid, p_state text, p_reason text)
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
  if p_state = 'active' then
    delete from public.sq_stopped_logins where person in (select s.person from public.sq_stopped_logins s where s.login = any (public.sq_login_marks(p_id)));
  end if;
end;
$$;

-- 0032 의 것에 1년 지난 표시를 지우는 것을 더한다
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
  delete from public.sq_stopped_logins where created_at < now() - interval '1 year';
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
-- 4. 해결한 뒤에 늦게 도착한 오류
-- ---------------------------------------------------------------------------

-- seen_to 감시가 센 것 가운데 가장 늦게 받은 때, closed_seen 해결로 표시할 때의 seen_to
alter table public.sq_errors add column seen_to timestamptz, add column closed_seen timestamptz;

create or replace function public.sq_admin_close_error(p_id bigint, p_seen timestamptz)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.sq_admin();
  with closed as (
    update public.sq_errors set state = 'done', done_at = now(), 
        -- 늦게 온 것 때문에 다시 열렸으면 last_at 이 앞보다 이르다. 뒤로 돌아가면 이미 해결한 것을 다시 센다
        closed_to = greatest(closed_to, least(coalesce(p_seen, last_at), last_at)), closed_seen = greatest(closed_seen, seen_to)
      where id = p_id and state = 'open' and kind <> 'job' returning id, total
  )
  insert into public.sq_error_log (error_id, what, total) select c.id, 'done', c.total from closed c;
end;
$$;

-- 0031 의 것에서 오류를 고르는 조건을 바꾼다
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
      (array_agg(f.app order by f.id desc))[1] as app, min(f.created_at) as first_at, max(f.created_at) as last_at, max(f.received_at) as seen_to
    from found f
    left join public.sq_errors e on e.key = f.kind || ':' || f.subject
    -- 인터넷이 없던 기기는 난 지 한참 뒤에 보낸다. 난 때가 해결하기 전이라도 해결한 뒤에 받았으면 새로 센다
    where (f.created_at > coalesce(e.closed_to, '-infinity') or f.received_at > e.closed_seen)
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
    update public.sq_errors e set seen_to = one.seen_to where e.key = one.kind || ':' || one.subject;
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
-- 5. 실행 권한 — 고친 함수의 권한은 그대로다. 새 함수는 안에서만 쓴다
-- ---------------------------------------------------------------------------

revoke all on function
  public.sq_merge_list(jsonb, jsonb, jsonb, text), public.sq_merge_fields(jsonb, jsonb, jsonb), public.sq_merge_bill(jsonb, jsonb, jsonb), public.sq_fill_count(uuid, jsonb), public.sq_room_limit(),
  public.sq_login_marks(uuid), public.sq_keep_stop(uuid)
from public, anon, authenticated;
