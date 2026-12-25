-- 0019 — 크론이 부르는 Edge Function 주소를 서버마다 다르게.
--
-- 0007 은 운영 주소를 박아 두어, 같은 마이그레이션으로 만든 개발 DB 의 크론도 운영 함수를 불렀다.
-- Vault 에 'lc_functions_url' 이 있으면 그 주소를, 없으면 지금처럼 운영 주소를 쓴다. 운영에는 넣을 것이 없다.
-- 개발 서버에서만:
--   select vault.create_secret('https://<개발 ref>.supabase.co/functions/v1/', 'lc_functions_url');

create or replace function public.lc_call_function(p_name text)
returns bigint
language sql security definer set search_path = public, extensions
as $$
  select net.http_post(
    url := coalesce(
      (select decrypted_secret from vault.decrypted_secrets where name = 'lc_functions_url'),
      'https://xsbdwhbrrvmdmpgzjdnm.supabase.co/functions/v1/'
    ) || p_name,
    headers := jsonb_build_object(
      'content-type', 'application/json',
      'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'lc_cron_secret')
    ),
    body := '{}'::jsonb,
    timeout_milliseconds := 120000
  );
$$;

revoke all on function public.lc_call_function(text) from public, anon, authenticated;
