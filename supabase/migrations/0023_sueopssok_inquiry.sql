-- 0023 — 수업쏙(sueopssok) 선생님 소개 링크와 체험 문의.
--
-- 소개 링크는 누구나 여는 화면이다. 선생님이 켜 둔 동안만 정해 둔 칸을 보인다.
--   - 돌려주지 않는 것: 전화번호·이메일·계좌·학생 정보·안내 글.
--   - 주소는 회원 번호에서 만든다. 앱이 정한 주소를 믿으면 남의 주소를 자기 것으로 적어 그 링크를 막을 수 있다.
--   - 켜짐은 기록 줄이 아니라 회원 표에 둔다. 기록 줄은 다른 기기의 옛 값이 덮을 수 있어, 닫은 링크가 다시 열린다.
--   - 문의는 선생님의 기록 줄(sq_rows)로 바로 넣는다. 선생님 앱에는 지금의 기록 맞추기로 간다.
-- 앱 쪽 코드와 시험은 sueopssok 저장소의 src/data/remote/intro.ts, supabase/inquiry.test.ts 에 있다.

alter table public.sq_rows drop constraint sq_rows_kind_check;
alter table public.sq_rows add constraint sq_rows_kind_check
  check (kind in ('profile', 'settings', 'students', 'schedules', 'lessons', 'ledger', 'makeups', 'bills', 'plans', 'templates', 'inquiries'));

-- 소개를 켰는지와 그날 받은 문의 수. 수를 따로 세야 문의를 지워도 한도가 흔들리지 않는다
alter table public.sq_members
  add column intro_open boolean not null default false,
  add column inquiry_day date,
  add column inquiry_count int not null default 0;

-- 회원마다 하나로 정해진 소개 주소
create function public.sq_slug_of(p_user uuid)
returns text
language sql immutable set search_path = ''
as $$ select left(md5('sueopssok-intro:' || p_user::text), 12); $$;
create unique index sq_members_slug_idx on public.sq_members (public.sq_slug_of(user_id));

-- 링크가 열려 있는 선생님. 틀린 주소, 꺼 둔 링크, 멈춘 계정은 모두 null 이다
create function public.sq_intro_owner(p_slug text)
returns uuid
language sql stable security definer set search_path = ''
as $$
  select m.user_id from public.sq_members m
  where public.sq_slug_of(m.user_id) = p_slug and m.state = 'active' and m.intro_open;
$$;

-- 내 소개 링크의 주소와 켜짐
create function public.sq_my_intro()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('slug', public.sq_slug_of(m.user_id), 'open', m.intro_open)
  from public.sq_members m where m.user_id = public.sq_active_member();
$$;

-- 소개 링크를 켜고 끈다. 답을 받으면 바로 적용된 것이다
create function public.sq_open_intro(p_open boolean)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  if p_open is null then raise exception 'invalid value' using errcode = 'SQ003'; end if;
  update public.sq_members set intro_open = p_open where user_id = public.sq_active_member();
  return public.sq_my_intro();
end;
$$;

-- 소개 화면에 보이는 모든 것. 열려 있지 않으면 null
create function public.sq_intro_view(p_slug text)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  owner uuid := public.sq_intro_owner(p_slug);
  settings jsonb;
  teacher jsonb;
begin
  if owner is null then return null; end if;
  select r.data into settings from public.sq_rows r where r.user_id = owner and r.kind = 'settings' and r.id = 'me';
  select r.data into teacher from public.sq_rows r where r.user_id = owner and r.kind = 'profile' and r.id = 'me';
  return jsonb_build_object(
    'teacher', coalesce(teacher ->> 'name', ''),
    'subjects', coalesce(teacher -> 'subjects', '[]'::jsonb),
    'line', coalesce(settings ->> 'introLine', ''),
    'area', coalesce(settings ->> 'introArea', ''),
    'times', coalesce(settings ->> 'introTimes', ''),
    'plans', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', r.id, 'title', r.data -> 'title', 'feeType', r.data -> 'feeType', 'count', r.data -> 'count', 'minutes', r.data -> 'minutes', 'price', r.data -> 'price')
        order by (r.data ->> 'price')::numeric, r.id), '[]'::jsonb)
      from public.sq_rows r where r.user_id = owner and r.kind = 'plans' and r.data is not null
    )
  );
end;
$$;

-- 체험 문의를 남긴다. p_id 는 화면이 만든 번호다. 응답을 못 받아 다시 보내도 문의는 하나다.
-- 돌려주는 값: saved 저장함, closed 지금은 받지 않음, full 오늘 받을 수 있는 수를 넘음, crowded 답하지 않은 문의가 너무 많음
create function public.sq_inquire(p_slug text, p_id text, p_who text, p_subject text, p_wants text, p_message text, p_contact text, p_agreed boolean)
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
    or not (contact ~ '^0[0-9 -]{8,15}$' or contact ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$')
  then
    raise exception 'invalid value' using errcode = 'SQ003';
  end if;
  owner := public.sq_intro_owner(p_slug);
  if owner is null then return 'closed'; end if;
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

-- 0021 의 것에서 한 가지만 바꾼다: 지운 문의는 다시 채우지 않는다.
-- 인터넷이 없던 기기가 옛 줄을 늦게 보내면, 지워 달라고 한 사람의 연락처가 되살아난다. 번호는 올려 그 기기도 지우게 한다.
create or replace function public.sq_push(p_rows jsonb)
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
          set data = case when r.kind = 'inquiries' and r.data is null then null else excluded.data end,
            seq = nextval('public.sq_rows_seq'), updated_at = now()
          where r.data is distinct from excluded.data;
    exception when check_violation or not_null_violation then
      rejected := rejected || to_jsonb(coalesce(item ->> 'kind', '') || ':' || coalesce(item ->> 'id', ''));
    end;
  end loop;
  return jsonb_build_object('rejected', rejected);
end;
$$;

-- 실행 권한 — Supabase 는 새 함수를 anon 에게도 열어 주므로 먼저 모두 닫는다
revoke all on function
  public.sq_slug_of(uuid), public.sq_intro_owner(text), public.sq_my_intro(), public.sq_open_intro(boolean), public.sq_intro_view(text),
  public.sq_inquire(text, text, text, text, text, text, text, boolean), public.sq_push(jsonb)
from public, anon, authenticated;
grant execute on function public.sq_my_intro(), public.sq_open_intro(boolean), public.sq_push(jsonb) to authenticated;
grant execute on function public.sq_intro_view(text), public.sq_inquire(text, text, text, text, text, text, text, boolean) to anon, authenticated;
