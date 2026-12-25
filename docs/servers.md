# 개발 서버와 운영 서버

하차각·런디캐스트의 앱과 콘솔이 같이 쓰는 서버 구성이다. DB 이력이 이 저장소에 있어 여기에 적는다.

| | 운영 | 개발 |
|---|---|---|
| Supabase 프로젝트 | `kwakkit` (ref `xsbdwhbrrvmdmpgzjdnm`) | `kwakkit-dev` — **아직 없음.** 아래 '처음 만들기' |
| 하차각 콘솔 | https://kwakkit.github.io/hachagak-console/ | https://kwakkit.github.io/hachagak-console/dev/ |
| 런디캐스트 콘솔 | https://kwakkit.github.io/laundrycast-console/ | https://kwakkit.github.io/laundrycast-console/dev/ |
| 콘솔이 배포되는 때 | `main` 에 합칠 때 | `stage/<작업>-<YY-MM-DD>` 브랜치를 push 할 때 |
| 앱이 붙는 값 | 하차각 `dart_defines/seoul.json`, 런디캐스트 `dart_defines/local.json` | `dart_defines/dev.json` |

- `/dev/` 는 가장 마지막에 커밋된 `stage/` 브랜치를 보여 준다. 개발 서버 변수가 없으면 `stage/` 배포는 실패로 멈추고 운영은 그대로다.
- 운영 데이터를 개발 서버로 복사하지 않는다. 시험 데이터는 새로 만든다.

명령은 Supabase CLI 3 기준이다(`supabase --version` 으로 본다. 올리기: `brew upgrade supabase`). CLI 3 은 `--remote` 가 없으면 로컬 DB 를 대상으로 하고, 원격을 바꾸기 전에 물어본다.

## 처음 만들기 (한 번, 사람이 한다)

1. Supabase 대시보드에서 프로젝트 `kwakkit-dev` 를 만든다(Region: Seoul). 무료 플랜은 활성 프로젝트 수에 제한이 있다.
2. SQL Editor 에서 크론용 값을 **마이그레이션보다 먼저** 넣는다. 순서가 바뀌면 그동안 개발 크론이 운영 함수를 부른다(비밀값이 달라 401 로 거절된다).

   ```sql
   select vault.create_secret('https://<개발 ref>.supabase.co/functions/v1/', 'lc_functions_url');
   select vault.create_secret('<새로 만든 임의의 긴 값>', 'lc_cron_secret');
   ```

3. 이 저장소에서 스키마를 적용한다. `--remote=<주소>` 로 넘기면 운영에 연결된 `supabase link` 가 바뀌지 않는다. 주소는 개발 프로젝트의 Connect → Session pooler 에 있다.

   ```bash
   supabase db push --dry-run --remote='<개발 DB 주소>'
   supabase db push --remote='<개발 DB 주소>'
   ```

4. Authentication → Sign In / Providers 에서 **익명 로그인**을 켠다(런디캐스트 앱이 쓴다).
5. Authentication → Users 에서 관리자 계정을 만들고 등록한다. 운영과 다른 비밀번호를 쓴다.

   ```sql
   insert into public.admins (user_id) select id from auth.users where email = 'YOUR_EMAIL';
   insert into public.lc_admins (user_id) select id from auth.users where email = 'YOUR_EMAIL';
   ```

6. `../laundrycast` 에서 함수를 배포한다. `CRON_SECRET` 은 2번과 같은 값이다.

   ```bash
   supabase secrets set CRON_SECRET='<2번 값>' KMA_SERVICE_KEY='<키>' AIRKOREA_SERVICE_KEY='<키>' --remote=<개발 ref>
   supabase functions deploy lc-collect-forecast lc-collect-mid lc-collect-dust lc-send-push \
     --remote=<개발 ref> --use-api --no-verify-jwt
   ```

   기상청·에어코리아 키를 운영과 같이 쓰면 하루 호출 한도도 같이 쓴다. `FCM_SERVICE_ACCOUNT` 는 개발 서버에서 실제 푸시를 시험할 때만 넣는다.
7. 내 컴퓨터에 개발 서버 값을 둔다(모두 git 제외).
   - 앱 2개와 하차각 콘솔: `dart_defines/dev.json` (`example.json` 과 같은 모양)
   - 런디캐스트 콘솔: `.env.development.local` — `npm run dev` 만 이 값을 쓴다
8. 콘솔 두 저장소의 GitHub 변수에 개발 서버 값을 넣는다. Publishable key 만 넣는다.

   ```bash
   for r in hachagak-console laundrycast-console; do
     gh variable set DEV_SUPABASE_URL -R kwakkit/$r --body 'https://<개발 ref>.supabase.co'
     gh variable set DEV_SUPABASE_PUBLISHABLE_KEY -R kwakkit/$r --body '<개발 Publishable key>'
   done
   ```

9. 이 문서의 표에 개발 프로젝트 ref 를 적는다.

## 스키마·함수를 바꿀 때

개발 서버에 먼저 적용해 확인하고, 합친 뒤 운영에 적용한다.

| | 개발 | 운영 |
|---|---|---|
| 마이그레이션 | `supabase db push --remote='<개발 DB 주소>'` | 이 저장소 `supabase db push --remote`, 또는 Actions 의 Deploy Database Migrations |
| Edge Function | `supabase functions deploy <이름> --remote=<개발 ref> --use-api --no-verify-jwt` | 같은 명령에 `--remote=xsbdwhbrrvmdmpgzjdnm`, 또는 `laundrycast` Actions 의 Deploy Edge Function |

운영에 적용할 것과 순서는 [`release.md`](release.md) 에 적는다.
