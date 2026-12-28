-- 수업쏙: 카카오에서 앱 연결을 끊은 회원의 정보를 지운다.
-- 카카오가 Edge Function sq-kakao-unlink 를 부르고, 함수가 카카오가 맞는지 확인한 뒤 sq_unlink_kakao 를 부른다.

-- 로그인 계정을 지운다. 곽킷의 다른 서비스나 관리자로 쓰는 계정이면 남긴다. 지우면 그쪽 정보까지 함께 사라진다.
create function public.sq_drop_login(p_user uuid)
returns void
language sql security definer set search_path = ''
as $$
  delete from auth.users u
  where u.id = p_user
    and not exists (select 1 from public.admins a where a.user_id = p_user)
    and not exists (select 1 from public.lc_admins a where a.user_id = p_user)
    and not exists (select 1 from public.sq_admins a where a.user_id = p_user)
    and not exists (select 1 from public.lc_devices d where d.id = p_user);
$$;

-- 0024 의 것과 하는 일이 같다. 로그인 계정을 남기는 조건만 위 함수로 옮겼다
create or replace function public.sq_leave()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := auth.uid();
begin
  delete from public.sq_members where user_id = me;
  if found then perform public.sq_drop_login(me); end if;
end;
$$;

-- 두 번 불러도 결과가 같다. 모르는 회원번호면 아무것도 하지 않는다.
-- 'none' 모르는 번호, 'kept' 다른 SNS 로 계속 쓰는 회원, 'left' 탈퇴한 것과 같게 지움
create function public.sq_unlink_kakao(p_kakao_id text)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  who uuid;
  was_member boolean;
begin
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

revoke all on function public.sq_drop_login(uuid), public.sq_unlink_kakao(text) from public, anon, authenticated;
grant execute on function public.sq_unlink_kakao(text) to service_role;
