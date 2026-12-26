-- 0022 — 수업쏙(sueopssok) 학부모 링크.
--
-- 학부모는 로그인하지 않는다. 링크의 토큰(192비트 난수) 하나로 그 학생의 정해 둔 칸만 돌려준다.
--   - 돌려주지 않는 것: 학생 메모·장소·동의한 날, 나만 보는 메모, 횟수를 고친 까닭, 다른 학생의 어떤 것도.
--   - 새 표는 없다. sq_rows 는 여전히 아무에게도 열지 않는다.
--   - 링크가 틀렸거나, 바꿨거나, 학생을 지웠거나, 선생님 계정이 멈췄으면 모두 null 이다. 까닭을 구분해 주지 않는다.
-- 앱 쪽 코드와 시험은 sueopssok 저장소의 src/data/remote/parent.ts, supabase/parent.test.ts 에 있다.

-- 토큰은 앱이 만들어 보내므로 길이를 믿을 수 없다. 긴 값도 받는 hash 로 만든다
create index sq_rows_link_idx on public.sq_rows using hash ((data ->> 'linkToken')) where kind = 'students';

-- ---------------------------------------------------------------------------
-- 1. 안에서만 쓰는 함수
-- ---------------------------------------------------------------------------

-- 토큰의 학생. 같은 토큰이 두 줄이면 누구 것인지 알 수 없으므로 아무것도 주지 않는다(남의 계좌를 보이는 것보다 낫다).
create function public.sq_parent_student(p_token text)
returns table (user_id uuid, student_id text, student jsonb)
language sql stable security definer set search_path = ''
as $$
  with found as (
    select r.user_id, r.id, r.data, count(*) over () as total
    from public.sq_rows r
    join public.sq_members m on m.user_id = r.user_id and m.state = 'active'
    where r.kind = 'students' and r.data ->> 'linkToken' = p_token
      and p_token ~ '^[A-Za-z0-9_-]{32}$'
  )
  select f.user_id, f.id, f.data from found f where f.total = 1;
$$;

create function public.sq_minutes_of(p_time text)
returns int
language sql immutable set search_path = ''
as $$ select left(p_time, 2)::int * 60 + substr(p_time, 4, 2)::int; $$;

-- 그 시간에 선생님의 다른 일이 없는지. 수업을 세는 법은 앱의 src/domain/lessons.ts 와 같다.
-- 다른 보강에 이미 고른 시간도 찬 것으로 본다.
create function public.sq_slot_open(p_user uuid, p_makeup text, p_date text, p_start text, p_minutes int)
returns boolean
language sql stable security definer set search_path = ''
as $$
  with mine as (
    select r.kind, r.id, r.data from public.sq_rows r where r.user_id = p_user and r.data is not null
  ), paused as (
    select id from mine where kind = 'students' and data ->> 'status' = 'paused'
  ), busy as (
    select s.data ->> 'start' as start, (s.data ->> 'minutes')::int as minutes
    from mine s
    where s.kind = 'schedules'
      and s.data ->> 'studentId' not in (select id from paused)
      and p_date >= s.data ->> 'from'
      and (s.data ->> 'until' is null or p_date <= s.data ->> 'until')
      and case s.data ->> 'repeat'
        when 'once' then p_date = s.data ->> 'from'
        else extract(isodow from p_date::date)::int - 1 = (s.data ->> 'weekday')::int
          and (s.data ->> 'repeat' = 'weekly'
            or ((date_trunc('week', p_date::timestamp)::date - date_trunc('week', (s.data ->> 'from')::timestamp)::date) / 7) % 2 = 0)
        end
      and not exists (select 1 from mine l where l.kind = 'lessons' and l.id = s.id || '@' || p_date)
    union all
    select l.data ->> 'start', (l.data ->> 'minutes')::int
    from mine l
    where l.kind = 'lessons' and l.data ->> 'date' = p_date and l.data ->> 'status' <> 'cancelled'
      and (l.data ->> 'status' = 'done' or l.data ->> 'studentId' not in (select id from paused))
    union all
    select k.data #>> '{answer,start}', p_minutes
    from mine k
    where k.kind = 'makeups' and k.id <> p_makeup and k.data ->> 'state' = 'answered' and k.data #>> '{answer,date}' = p_date
  )
  select not exists (
    select 1 from busy b
    where public.sq_minutes_of(b.start) < public.sq_minutes_of(p_start) + p_minutes
      and public.sq_minutes_of(p_start) < public.sq_minutes_of(b.start) + b.minutes
  );
$$;

-- 빠진 수업. 기록이 없으면 시간표에서 길이를 찾고, 그것도 없으면 50분으로 본다.
create function public.sq_missed_lesson(p_user uuid, p_lesson text)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'date', coalesce(l.data ->> 'date', split_part(p_lesson, '@', 2)),
    'start', coalesce(l.data ->> 'start', s.data ->> 'start'),
    'minutes', coalesce((l.data ->> 'minutes')::int, (s.data ->> 'minutes')::int, 50)
  )
  from (select 1) one
  left join public.sq_rows l on l.user_id = p_user and l.kind = 'lessons' and l.id = p_lesson
  left join public.sq_rows s on s.user_id = p_user and s.kind = 'schedules' and s.id = split_part(p_lesson, '@', 1);
$$;

-- ---------------------------------------------------------------------------
-- 2. 학부모 화면이 부르는 함수
-- ---------------------------------------------------------------------------

-- 링크로 볼 수 있는 모든 것. 열리지 않는 링크면 null.
create function public.sq_parent_view(p_token text)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  me uuid;
  sid text;
  student jsonb;
  teacher jsonb;
  today date := (now() at time zone 'Asia/Seoul')::date;
  since text := to_char((now() at time zone 'Asia/Seoul')::date - interval '3 months', 'YYYY-MM-DD');
  counted boolean;
  remaining int;
begin
  select s.user_id, s.student_id, s.student into me, sid, student from public.sq_parent_student(p_token) s;
  if me is null then return null; end if;

  select r.data into teacher from public.sq_rows r where r.user_id = me and r.kind = 'profile' and r.id = 'me';
  counted := student ->> 'feeType' = 'count';
  select coalesce(sum((r.data ->> 'delta')::int), 0) into remaining
    from public.sq_rows r where r.user_id = me and r.kind = 'ledger' and r.data ->> 'studentId' = sid;

  return jsonb_build_object(
    'teacher', coalesce(teacher ->> 'name', ''),
    'student', jsonb_build_object('name', student ->> 'name', 'subject', student ->> 'subject', 'feeType', student ->> 'feeType', 'status', student ->> 'status'),
    'remaining', case when counted then remaining end,
    'since', since,
    -- 낸 횟수보다 더 한 수업의 날짜. 수강료 안내에 어느 수업인지 적는 데 쓴다
    'overused', (
      select coalesce(jsonb_agg(u.date order by u.date), '[]'::jsonb) from (
        select r.data ->> 'date' as date from public.sq_rows r
        where counted and r.user_id = me and r.kind = 'ledger' and r.data ->> 'studentId' = sid
          and r.data ->> 'kind' = 'lesson' and (r.data ->> 'delta')::int < 0
        order by r.data ->> 'date' desc limit greatest(-remaining, 0)
      ) u
    ),
    'hasOlder', exists (
      select 1 from public.sq_rows r where r.user_id = me and r.kind = 'lessons' and r.data ->> 'studentId' = sid
        and r.data ->> 'status' = 'done' and r.data ->> 'date' < since
    ),
    'schedules', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', r.id, 'weekday', r.data -> 'weekday', 'start', r.data -> 'start', 'minutes', r.data -> 'minutes',
        'repeat', r.data -> 'repeat', 'from', r.data -> 'from', 'until', r.data -> 'until')), '[]'::jsonb)
      from public.sq_rows r where r.user_id = me and r.kind = 'schedules' and r.data ->> 'studentId' = sid
    ),
    -- 마치지 않은 수업(옮김·취소)은 날짜만 준다. 기록을 취소한 수업에는 적던 글이 남아 있을 수 있다
    'lessons', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', r.id, 'scheduleId', r.data -> 'scheduleId', 'plannedOn', r.data -> 'plannedOn', 'date', r.data -> 'date',
        'start', r.data -> 'start', 'minutes', r.data -> 'minutes', 'status', r.data -> 'status')
        || case when r.data ->> 'status' = 'done'
          then jsonb_build_object('attendance', r.data -> 'attendance', 'content', r.data -> 'content', 'homework', r.data -> 'homework')
          else '{}'::jsonb end), '[]'::jsonb)
      from public.sq_rows r where r.user_id = me and r.kind = 'lessons' and r.data ->> 'studentId' = sid
        and (r.data ->> 'date' >= since or (r.data ->> 'status' <> 'done' and r.data ->> 'plannedOn' >= since))
    ),
    'account', case when exists (
        select 1 from public.sq_rows r where r.user_id = me and r.kind = 'bills' and r.data ->> 'studentId' = sid
      ) then jsonb_build_object('bank', teacher -> 'bank', 'holder', teacher -> 'holder', 'number', teacher -> 'account') end,
    -- 최근 12개. 적은 방법(현금 등)은 주지 않는다
    'bills', (
      select coalesce(jsonb_agg(b.bill order by b.month desc, b.id desc), '[]'::jsonb) from (
        select r.id, r.data ->> 'month' as month, jsonb_build_object(
          'month', r.data -> 'month', 'title', r.data -> 'title', 'amount', r.data -> 'amount', 'count', r.data -> 'count', 'dueOn', r.data -> 'dueOn',
          'extras', (select coalesce(jsonb_agg(jsonb_build_object('title', e -> 'title', 'amount', e -> 'amount')), '[]'::jsonb) from jsonb_array_elements(r.data -> 'extras') e),
          'payments', (select coalesce(jsonb_agg(jsonb_build_object('amount', p.value -> 'amount', 'date', p.value -> 'date') order by p.ordinality), '[]'::jsonb)
            from jsonb_array_elements(r.data -> 'payments') with ordinality p)
        ) as bill
        from public.sq_rows r where r.user_id = me and r.kind = 'bills' and r.data ->> 'studentId' = sid
        order by r.data ->> 'month' desc, r.id desc limit 12
      ) b
    ),
    -- 물어본 것과 답한 것, 앞으로 할 정해진 보강
    'makeups', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', r.id, 'state', r.data -> 'state', 'missed', public.sq_missed_lesson(me, r.data ->> 'lessonId'),
        'answer', case when r.data ->> 'state' = 'answered' then r.data -> 'answer' end,
        'note', case when r.data ->> 'state' = 'answered' then coalesce(r.data ->> 'note', '') else '' end,
        'asked', md5((r.data -> 'options')::text),
        'booked', case when r.data ->> 'state' = 'booked' then r.data -> 'scheduleId' end,
        'options', (
          select coalesce(jsonb_agg(jsonb_build_object('date', o -> 'date', 'start', o -> 'start',
            'open', public.sq_slot_open(me, r.id, o ->> 'date', o ->> 'start', (public.sq_missed_lesson(me, r.data ->> 'lessonId') ->> 'minutes')::int))
            order by o ->> 'date', o ->> 'start'), '[]'::jsonb)
          from jsonb_array_elements(r.data -> 'options') o
          where o ->> 'date' >= to_char(today, 'YYYY-MM-DD')
        )) order by r.data ->> 'lessonId'), '[]'::jsonb)
      from public.sq_rows r where r.user_id = me and r.kind = 'makeups' and r.data ->> 'studentId' = sid
        and student ->> 'status' = 'active'
        and (r.data ->> 'state' in ('asked', 'answered') or (r.data ->> 'state' = 'booked' and exists (
          select 1 from public.sq_rows s where s.user_id = me and s.kind = 'schedules' and s.id = r.data ->> 'scheduleId'
            and s.data ->> 'from' >= to_char(today, 'YYYY-MM-DD'))))
    )
  );
end;
$$;

-- 보강 시간에 답한다. p_date 가 null 이면 맞는 시간이 없다는 뜻이다. 선생님이 정하기 전까지는 다시 답할 수 있다.
-- p_asked 는 sq_parent_view 가 준 asked 다. 옛 화면에서 보낸 "맞는 시간이 없어요"가 새로 물어본 시간의 답이 되지 않게 한다.
-- 돌려주는 값: saved 저장함, taken 그 시간이 찼음, gone 이제 답할 수 없음(정했거나 지웠거나 다시 물어봄), closed 닫힌 링크
create function public.sq_parent_answer(p_token text, p_makeup text, p_asked text, p_date text, p_start text, p_note text)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid;
  sid text;
  makeup jsonb;
  slot jsonb;
  now_text text := to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD HH24:MI');
begin
  if char_length(p_note) > 200 then raise exception 'invalid value' using errcode = 'SQ003'; end if;
  select s.user_id, s.student_id into me, sid from public.sq_parent_student(p_token) s where s.student ->> 'status' = 'active';
  if me is null then return 'closed'; end if;
  -- 선생님 앱의 쓰기와 한 줄로 세운다. 같은 시간을 두 학부모가 함께 고르는 것도 여기서 갈린다
  perform pg_advisory_xact_lock(hashtextextended('sq_rows:' || me::text, 0));

  select r.data into makeup from public.sq_rows r
    where r.user_id = me and r.kind = 'makeups' and r.id = p_makeup and r.data ->> 'studentId' = sid;
  if makeup is null or makeup ->> 'state' not in ('asked', 'answered') then return 'gone'; end if;

  if p_date is not null then
    slot := jsonb_build_object('date', p_date, 'start', p_start);
    if not coalesce(makeup -> 'options' @> jsonb_build_array(slot), false) then return 'gone'; end if;
    if p_date || ' ' || p_start <= now_text then return 'taken'; end if;
    if not public.sq_slot_open(me, p_makeup, p_date, p_start, (public.sq_missed_lesson(me, makeup ->> 'lessonId') ->> 'minutes')::int) then
      return 'taken';
    end if;
  elsif p_asked is distinct from md5((makeup -> 'options')::text) then
    return 'gone';
  end if;

  update public.sq_rows r
    set data = n.data, seq = nextval('public.sq_rows_seq'), updated_at = now()
    from (select makeup || jsonb_build_object('state', 'answered', 'answer', slot, 'note', btrim(coalesce(p_note, ''))) as data) n
    where r.user_id = me and r.kind = 'makeups' and r.id = p_makeup and r.data is distinct from n.data;
  return 'saved';
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. 실행 권한 — Supabase 는 새 함수를 anon 에게도 열어 주므로 먼저 모두 닫는다
-- ---------------------------------------------------------------------------

revoke all on function
  public.sq_parent_student(text), public.sq_minutes_of(text), public.sq_slot_open(uuid, text, text, text, int),
  public.sq_missed_lesson(uuid, text), public.sq_parent_view(text), public.sq_parent_answer(text, text, text, text, text, text)
from public, anon, authenticated;

-- 선생님이 로그인한 브라우저로 링크를 열어 볼 수도 있어 둘 다 연다
grant execute on function public.sq_parent_view(text), public.sq_parent_answer(text, text, text, text, text, text) to anon, authenticated;
