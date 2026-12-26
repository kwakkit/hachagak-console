# 하차각 콘솔

하차각을 운영하는 관리자 대시보드. Flutter Web + Supabase.

| 화면      | 내용                                                                   |
| --------- | ---------------------------------------------------------------------- |
| 대시보드  | 오늘 여정·기기·API 호출·도착 완료율·폴백 비율·새 제보, 최근 14일 표    |
| 공지      | 작성·수정·삭제, 게시 기간                                              |
| 원격 설정 | `min_version` / `latest_version` / `realtime_enabled`(방법 A 긴급 OFF) |
| 제보함    | 상태(새 제보·확인 중·완료) 변경, 관리자 메모                           |

## 기술 스택

| 영역       | 사용 기술                                                                        |
| ---------- | -------------------------------------------------------------------------------- |
| 프론트엔드 | Flutter 3.47 (Web) · Dart 3.13 · Material 3                                      |
| 상태관리   | Riverpod 3 (`flutter_riverpod`, 코드 생성 없음)                                  |
| 백엔드     | Supabase — Postgres · Auth(이메일/비밀번호) · PostgREST (`supabase_flutter` 2)   |
| DB·권한    | PostgreSQL SQL 마이그레이션, Row Level Security 정책, `security_invoker` 집계 뷰 |
| 도구       | Supabase CLI 3(`supabase db push --remote`), `flutter_lints`, `intl`(한국어 날짜) |
| 폰트       | Orbit · IBM Plex Sans KR(KS X 1001 서브셋) · IBM Plex Mono — OFL 1.1             |

별도 서버 코드는 없다. 콘솔은 브라우저에서 Supabase 에 직접 붙고, 누가 무엇을 읽고 쓸 수 있는지는
전부 Postgres RLS 정책이 정한다.

| 테이블        | 용도                                 | 하차각 앱(anon)          | 관리자       |
| ------------- | ------------------------------------ | ------------------------ | ------------ |
| `admins`      | 콘솔 접근 허용 계정                  | —                        | 본인 행 읽기 |
| `notices`     | 홈 배너 공지                         | 게시 중인 것만 읽기      | 전체         |
| `app_config`  | 원격 설정 (key / jsonb value)        | 읽기                     | 전체         |
| `feedback`    | 문의·오류 제보                       | 추가만 (기기당 하루 10건) | 전체         |
| `events`      | 익명 사용 이벤트 (90일 보관)         | 추가만 (기기당 시간당 300건) | 읽기     |
| `daily_stats` | Asia/Seoul 일별 집계 (매시 갱신, 영구) | —                      | 읽기         |
| `daily_line_stats` | 노선별 일별 이용 여정 수 (0004)  | —                        | 읽기         |

앱 쓰기 검증(0003): `events`·`feedback` 의 BEFORE INSERT 트리거가 형식 이상·횟수 초과 행을
**오류 없이 버린다** — 앱의 일괄 전송 배치가 400 으로 통째 막히지 않게. 집계·보관은 pg_cron
(`refresh_daily_stats` 매시 5분, `purge_old_events` 매일 03:30 KST), 대시보드는 조회 직전에도 갱신.

## 처음 세팅

1. [supabase.com](https://supabase.com) 에서 프로젝트 생성 (Region: Seoul).
2. 스키마 적용 — Supabase CLI 3 으로 `supabase link --project-ref <ref>` → `supabase db push --remote`.
   (CLI 없이 하려면 SQL Editor 에 [`supabase/migrations/0001_init.sql`](supabase/migrations/0001_init.sql) 전체를 붙여 실행.)
   이후 스키마 변경은 새 마이그레이션 파일을 추가하고 `supabase db push --remote`.
3. Authentication → Users → **Add user** 로 관리자 계정 생성 (Auto Confirm 체크).
4. SQL Editor 에서 관리자 등록:
   ```sql
   insert into public.admins (user_id)
   select id from auth.users where email = 'YOUR_EMAIL';
   ```
5. Authentication → Sign In / Providers 의 **Allow new users to sign up 은 켜 둔다**
   (같은 프로젝트를 쓰는 수업쏙이 카카오·Google 가입을, 런디캐스트가 익명 로그인을 받는다. 콘솔은 관리자 표로 막는다).
6. Project Settings → API Keys 의 URL·Publishable key 를 `dart_defines/local.json` 에 입력
   (`example.json` 참고, `local.json` 은 git 제외).

## 실행

VS Code: 실행 및 디버그 → **하차각 콘솔 (Chrome)**. 또는

```bash
flutter run -d chrome --dart-define-from-file=dart_defines/local.json
git config core.hooksPath .githooks   # 처음 한 번 — push 전 자동 검사 켜기 (Node 필요)
```

## 배포 (Vercel)

| | 주소 | 배포되는 때 | 붙는 DB |
|---|---|---|---|
| 운영 서버 | https://hachagak-console.vercel.app | `main` 에 합칠 때 | 운영 (Vercel Production 환경 변수) |
| 개발 서버 | 브랜치마다 따로 — Vercel 프로젝트의 Deployments 에서 연다 | `stage/<작업>-<YY-MM-DD>` 를 push 할 때 | 개발 (Vercel Preview 환경 변수) |

- 설정은 `vercel.json` 에 있다. Vercel 에는 Flutter 가 없어 `scripts/vercel-build.sh` 가 받아서 검사하고 빌드한다. Flutter 버전을 올리면 이 파일의 `FLUTTER_VERSION` 도 바꾼다.
- 환경 변수는 `SUPABASE_URL`·`SUPABASE_PUBLISHABLE_KEY` 두 개다. 값을 바꾸면 다시 배포해야 반영된다.
- `main`·`stage/` push 로 배포되려면 Vercel 프로젝트가 이 GitHub 저장소에 연결돼 있어야 한다.
- 방문 속도는 Vercel 의 Speed Insights 로 본다.

처음 켜는 순서는 [`docs/release.md`](docs/release.md), 개발 서버를 만드는 순서와 DB·함수 반영은 [`docs/servers.md`](docs/servers.md) 에 있다. DB 마이그레이션은 자동으로 적용되지 않는다.

## 푸시 전 확인

규칙 전체는 [`AGENTS.md`](AGENTS.md)에 있다. push 하면 `.githooks/pre-push` 가 1번을 다시 돌려 실패하면 멈춘다.

1. 검사 — 내 변경으로 새로 생긴 실패가 0 이어야 한다.
   ```bash
   dart format --output=none --set-exit-if-changed lib
   flutter analyze
   flutter test
   ```
2. 커밋 — `git status` 로 이번 작업 파일만 들어갔는지 본다. 메시지는 `type: 제목`(제목은 한글). 공개 저장소라 비밀값·실제 운영 데이터가 없는지 한 번 더 본다.
3. 문서 — 문서를 쓰는 곳과 양식은 [`docs/README.md`](docs/README.md)를 따른다. 적용할 마이그레이션은 [`docs/release.md`](docs/release.md)에 순서대로 적는다.
4. 화면 — 화면을 바꿨으면 실제로 띄워 폰·태블릿·웹 폭, 라이트·다크를 본다. 못 본 조건은 "화면 확인 필요"로 적는다.

> AI 에게 시킬 때 — "푸시 전 프로젝트 규칙, README.md 규칙 준수 확인해"

## PR 처리

1. 작업 브랜치를 push 하고 `main` 으로 PR 을 만든다. PR 하나에는 요청한 변경 하나만 담는다.
2. 설명에는 무엇을 왜 바꿨는지, 확인한 것, 배포할 때 할 일(없으면 "없음")을 쓴다.
3. Actions 의 Web Build Check 결과를 보고 실패하면 원인을 고친다.
4. 머지한 뒤 `docs/release.md` 순서대로 반영하고, 끝난 항목은 지운다.

> AI 에게 시킬 때 — "PR 처리하기"

## 구조

```
lib/
 ├── main.dart                 # Supabase 초기화
 ├── app/
 │    ├── app.dart             # MaterialApp
 │    ├── gate/                # 인증 게이트·로딩·안내 화면
 │    ├── theme/               # 관제실 콘솔 팔레트·폰트·테마, 라이트/다크 전환
 │    └── ui/                  # 공통 위젯(AsyncView·PageScaffold·ConsolePanel…)
 ├── core/                     # env(dart-define), supabase 클라이언트·세션·관리자 확인
 └── features/<name>/          # dashboard / notices / config / feedback / auth / shell
      ├── <name>_page.dart     # 화면 + 조회 provider
      ├── <name>_repository.dart  # Supabase 호출은 여기에만
      └── <name>_page/         # 화면 전용 하위 위젯
supabase/migrations/           # 스키마 + RLS (SQL)
```

## 보안 원칙

- 앱(anon)은 공지·설정 **읽기만**, 제보·이벤트 **쓰기만**. 나머지는 `admins` 에 있는 계정만 (RLS).
- 역 이름·경로·위치 등 이동 정보는 저장하지 않는다. 기기 식별은 앱이 만든 랜덤 UUID.
- Publishable key 는 공개돼도 되는 키. **secret key 는 절대 앱·콘솔에 넣지 않는다.**
