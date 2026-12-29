-- 수업쏙: 스토어에서 심사하는 사람이 아이디와 비밀번호로 들어올 계정을 둔다.
-- 수업쏙은 카카오·Google 로만 가입하므로, 여기에 등록한 로그인 계정만 예외로 가입할 수 있게 한다.

create table public.sq_review_logins (
  user_id uuid primary key references auth.users on delete cascade
);
alter table public.sq_review_logins enable row level security;
revoke all on public.sq_review_logins from anon, authenticated;

-- 0021 의 것에서 심사용 계정을 받는 조건만 더했다
create or replace function public.sq_join(p_name text, p_phone text, p_email text, p_agreed boolean, p_marketing boolean, p_version text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
  added int;
begin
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

-- 0029 의 것에 심사용 계정을 더했다. 심사하는 사람이 탈퇴를 눌러 봐도 다음 심사 때 다시 들어올 수 있어야 한다
create or replace function public.sq_drop_login(p_user uuid)
returns void
language sql security definer set search_path = ''
as $$
  delete from auth.users u
  where u.id = p_user
    and not exists (select 1 from public.admins a where a.user_id = p_user)
    and not exists (select 1 from public.lc_admins a where a.user_id = p_user)
    and not exists (select 1 from public.sq_admins a where a.user_id = p_user)
    and not exists (select 1 from public.sq_review_logins r where r.user_id = p_user)
    and not exists (select 1 from public.lc_devices d where d.id = p_user);
$$;

-- 이 파일을 적용하기 전에 Supabase 화면에서 만들어 둔 심사용 계정을 등록한다. 없으면 아무 일도 하지 않는다.
-- 메일을 받을 수 없는 주소라, 서버의 "Confirm email" 이 켜져 있으면 밖에서 스스로 가입한 계정은 확인된 상태가 될 수 없다
insert into public.sq_review_logins (user_id)
  select u.id from auth.users u where u.email like '%@review.sueopssok.invalid' and u.email_confirmed_at is not null
  on conflict do nothing;
