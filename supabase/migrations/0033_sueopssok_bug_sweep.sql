-- 0033 — 수업쏙(sueopssok) 1.0.2 전에 찾은 버그 고치기. 표는 바꾸지 않고 함수 네 개의 내용만 바꾼다.
--
--   - sq_push: 학부모가 답한 뒤 늦게 다시 온 "물어보기"가 답을 지우지 않게 한다. 지운 학생의 기록이 다른 기기에서 되살아나지 않게 한다.
--   - sq_slot_open: 다른 보강에 고른 시간의 길이를 그 보강의 길이로 센다.
--   - sq_parent_view: 결석·휴강에 적힌 글과 숙제를 주지 않는다. 뒤로 옮긴 보강이 원래 날짜가 지났다고 빠지지 않게 한다.
--   - sq_rows_notify: 한 보강의 답 알림을 하루 10번까지만 쌓는다. 답은 그 뒤에도 저장한다.
-- 입력과 응답의 모양은 그대로라 설치된 1.0.1 도 쓴다. 앱 쪽 시험은 sueopssok 저장소의 supabase/fixes.test.ts 에 있다.

-- 0023 의 것에 두 가지를 더한다
create or replace function public.sq_push(p_rows jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := public.sq_active_member();
  item jsonb;
  body jsonb;
  orphan boolean;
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
      -- 지운 학생의 기록이다. 인터넷이 없던 기기가 늦게 보냈다. 지운 것으로 두고 번호를 올려 그 기기도 지우게 한다.
      -- 지우기를 되돌릴 때는 학생 줄이 먼저 와서 여기에 걸리지 않는다
      orphan := body ? 'studentId' and exists (
        select 1 from public.sq_rows s where s.user_id = me and s.kind = 'students' and s.id = body ->> 'studentId' and s.data is null);
      if orphan then body := null; end if;
      insert into public.sq_rows as r (user_id, kind, id, data) values (me, item ->> 'kind', item ->> 'id', body)
        on conflict (user_id, kind, id) do update
          set data = case
              when r.kind = 'inquiries' and r.data is null then null
              -- 응답을 못 받은 앱이 같은 물음을 다시 보냈는데 그사이 학부모가 답했다. askId 는 물을 때마다 새로 만든다.
              -- 1.0.1 은 askId 를 만들지 않고, 받은 것이 있으면 다시 물을 때도 옛것을 그대로 보낸다. 그래서 물은 시간도 같은지 본다
              when r.kind = 'makeups' and r.data ->> 'state' = 'answered' and excluded.data ->> 'state' = 'asked'
                and r.data ->> 'askId' = excluded.data ->> 'askId' and r.data -> 'options' = excluded.data -> 'options' then r.data
              else excluded.data end,
            seq = nextval('public.sq_rows_seq'), updated_at = now()
          where orphan or r.data is distinct from excluded.data;
    exception when check_violation or not_null_violation then
      rejected := rejected || to_jsonb(coalesce(item ->> 'kind', '') || ':' || coalesce(item ->> 'id', ''));
    end;
  end loop;
  return jsonb_build_object('rejected', rejected);
end;
$$;

-- 0022 의 것에서 마지막 묶음의 길이만 바꾼다
create or replace function public.sq_slot_open(p_user uuid, p_makeup text, p_date text, p_start text, p_minutes int)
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
    select k.data #>> '{answer,start}', (public.sq_missed_lesson(p_user, k.data ->> 'lessonId') ->> 'minutes')::int
    from mine k
    where k.kind = 'makeups' and k.id <> p_makeup and k.data ->> 'state' = 'answered' and k.data #>> '{answer,date}' = p_date
  )
  select not exists (
    select 1 from busy b
    where public.sq_minutes_of(b.start) < public.sq_minutes_of(p_start) + p_minutes
      and public.sq_minutes_of(p_start) < public.sq_minutes_of(b.start) + b.minutes
  );
$$;

-- 0022 의 것에서 lessons 의 글과 makeups 의 정해진 보강만 바꾼다
create or replace function public.sq_parent_view(p_token text)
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
    -- 마치지 않은 수업(옮김·취소)은 날짜만 준다. 기록을 취소한 수업에는 적던 글이 남아 있을 수 있다.
    -- 결석·휴강은 글을 빈 글자로 준다. 1.0.1 은 출석일 때 적던 글을 지우지 않고 저장한다
    'lessons', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', r.id, 'scheduleId', r.data -> 'scheduleId', 'plannedOn', r.data -> 'plannedOn', 'date', r.data -> 'date',
        'start', r.data -> 'start', 'minutes', r.data -> 'minutes', 'status', r.data -> 'status')
        || case
          when r.data ->> 'status' = 'done' and r.data ->> 'attendance' in ('present', 'late')
            then jsonb_build_object('attendance', r.data -> 'attendance', 'content', r.data -> 'content', 'homework', r.data -> 'homework')
          when r.data ->> 'status' = 'done'
            then jsonb_build_object('attendance', r.data -> 'attendance', 'content', '', 'homework', '')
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
    -- 물어본 것과 답한 것, 앞으로 할 정해진 보강(옮겼으면 옮긴 날짜로 본다)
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
        and (r.data ->> 'state' in ('asked', 'answered') or (r.data ->> 'state' = 'booked' and (
          exists (
            select 1 from public.sq_rows s where s.user_id = me and s.kind = 'schedules' and s.id = r.data ->> 'scheduleId'
              and s.data ->> 'from' >= to_char(today, 'YYYY-MM-DD'))
          or exists (
            select 1 from public.sq_rows l where l.user_id = me and l.kind = 'lessons' and l.data ->> 'scheduleId' = r.data ->> 'scheduleId'
              and l.data ->> 'status' = 'planned' and l.data ->> 'date' >= to_char(today, 'YYYY-MM-DD')))))
    )
  );
end;
$$;

-- 0026 의 것에 하루 한도를 더한다. 링크를 아는 사람이 답을 계속 바꿔 선생님의 폰을 울리지 못하게 한다
create or replace function public.sq_rows_notify()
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
      and (select count(*) from public.sq_sends x where x.user_id = new.user_id and x.token = d.token and x.kind = topic
        and x.payload ->> 'id' = new.id and x.created_at > now() - interval '1 day') < 10
    on conflict (key) do nothing;
  return null;
exception when others then
  -- 알림은 부가 기능이다. 쌓지 못해도 문의와 답은 저장한다
  raise warning 'sq_rows_notify: % %', sqlstate, sqlerrm;
  return null;
end;
$$;

-- 실행 권한은 그대로다. create or replace 는 있던 권한을 바꾸지 않는다
