# 개발 서버와 운영 서버

하차각·런디캐스트의 앱과 콘솔이 같이 쓰는 서버 구성이다. DB 이력이 이 저장소에 있어 여기에 적는다.

| | 운영 | 개발 |
|---|---|---|
| Supabase 프로젝트 | `kwakkit` (ref `xsbdwhbrrvmdmpgzjdnm`) | `kwakkit-dev` (ref `fyclbxamwtbfhcplqztk`) |
| 하차각 콘솔 (Vercel) | https://hachagak-console.vercel.app | `stage/` 브랜치마다 만들어지는 미리보기 주소 |
| 런디캐스트 콘솔 (Vercel) | https://laundrycast-console.vercel.app | `stage/` 브랜치마다 만들어지는 미리보기 주소 |
| 콘솔이 배포되는 때 | `main` 에 합칠 때 | `stage/<작업>-<YY-MM-DD>` 브랜치를 push 할 때 |
| 앱이 붙는 값 | 하차각 `dart_defines/seoul.json`, 런디캐스트 `dart_defines/local.json` | `dart_defines/dev.json` |

- 미리보기 주소는 Vercel 프로젝트의 Deployments 에서 연다. Vercel 에 로그인해야 열릴 수 있다. 개발 쪽이 실패해도 운영은 그대로다.
- Vercel 프로젝트의 첫 배포는 옵션이 없어도 운영으로 나간다. 새 프로젝트를 만들 때 미리보기를 먼저 올릴 수 없다.
- 운영 데이터를 개발 서버로 복사하지 않는다. 시험 데이터는 새로 만든다.
- 무료 플랜 프로젝트는 한동안 쓰지 않으면 멈춘다. 개발 서버가 응답하지 않으면 대시보드에서 다시 켠다.

명령은 Supabase CLI 3 기준이다(`supabase --version`). CLI 3 은 `--remote` 가 없으면 로컬 DB 를 대상으로 하고, 원격을 바꾸기 전에 물어본다.

## 개발 서버에 반영하기 (사람이 돌린다)

```bash
node scripts/apply-dev-server.mjs
```

크론용 값, 마이그레이션, 함수 비밀값, Edge Function 을 순서대로 개발 프로젝트에 반영한다. 여러 번 돌려도 되고, 운영 프로젝트로는 돌지 않는다. 운영에 연결된 `supabase link` 도 바뀌지 않는다.

- `~/.config/kwakkit/dev-supabase.json` 의 `ref`·`dbPassword`·`cronSecret` 을 읽는다.
- 날씨를 받으려면 키를 같이 준다: `KMA_SERVICE_KEY='<키>' AIRKOREA_SERVICE_KEY='<키>' node scripts/apply-dev-server.mjs`. 운영과 같은 키를 쓰면 하루 호출 한도도 같이 쓴다.
- `FCM_SERVICE_ACCOUNT` 는 개발 서버에서 실제 푸시를 시험할 때만 따로 넣는다.

### 대시보드에서 할 것 (한 번)

1. Authentication → Sign In / Providers 에서 **익명 로그인**을 켠다(런디캐스트 앱이 쓴다).
2. Authentication → Users 에서 관리자 계정을 만들고 SQL Editor 에서 등록한다. 운영과 다른 비밀번호를 쓴다.

   ```sql
   insert into public.admins (user_id) select id from auth.users where email = 'YOUR_EMAIL';
   insert into public.lc_admins (user_id) select id from auth.users where email = 'YOUR_EMAIL';
   ```

## 새 컴퓨터에서 쓸 값 (모두 git 제외)

- 앱 2개와 하차각 콘솔: `dart_defines/dev.json` (`example.json` 과 같은 모양)
- 런디캐스트 콘솔: `.env.development.local` — `npm run dev`·`npm run app:dev` 가 쓴다
- 콘솔 배포용 값은 두 Vercel 프로젝트의 환경 변수에 있다(Production = 운영, Preview = 개발). Publishable key 만 넣는다.

## 스키마·함수를 바꿀 때

개발 서버에 먼저 적용해 확인하고, 합친 뒤 운영에 적용한다.

| | 개발 | 운영 |
|---|---|---|
| 마이그레이션 | `node scripts/apply-dev-server.mjs` | 이 저장소 `supabase db push --remote`, 또는 Actions 의 Deploy Database Migrations |
| Edge Function | 위와 같다 | `supabase functions deploy <이름> --remote=xsbdwhbrrvmdmpgzjdnm --use-api --no-verify-jwt`, 또는 `laundrycast` Actions 의 Deploy Edge Function |

운영에 적용할 것과 순서는 [`release.md`](release.md) 에 적는다.
