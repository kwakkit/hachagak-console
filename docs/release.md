# 릴리즈 대기 목록

`main` 에 합쳤지만 아직 운영에 반영하지 않은 일과 그 순서를 적는다. 반영하고 확인했으면 그 항목을 지운다.
이 파일을 만든 2026-12-25 뒤의 변경부터 적는다. 그 전에 남은 일은 [`CLAUDE.md`](../CLAUDE.md) 를 본다.

## 적는 양식

```markdown
## <기능 이름> (PR #<번호>)

1. DB: <마이그레이션 파일> — <적용 확인 방법>
2. Edge Function: <함수 이름>
3. 웹·앱: <배포·스토어 빌드>
```

## 대기 중

### 개발 서버·운영 서버 나누기

1. 운영 DB `0019_laundrycast_functions_url.sql` 은 적용했다. `select status_code, created from net._http_response order by id desc limit 5;` 로 크론 호출이 계속 200 인지 본다.
2. 콘솔 운영 배포: 관리자 비밀번호 변경과 Vercel 저장소 연결은 끝났다(2026-12-25). `main` 에 합쳐 첫 배포가 되면 https://hachagak-console.vercel.app 에서 로그인해 본다.
3. 개발 서버: 스키마·함수 반영, 익명 로그인, 관리자 등록은 끝났다(2026-12-25). 날씨 수집과 푸시는 키를 넣어야 돈다([`servers.md`](servers.md)).

### 하차각 대시보드 즉시 집계 고치기

1. DB `0020_refresh_stats_where.sql` 은 개발·운영에 적용했다. 콘솔 대시보드를 열었을 때 `refresh_daily_stats` 응답이 200 이고, `select max(start_time) from cron.job_run_details where status = 'failed';` 에 새 실패가 없는지 본다.

### 수업쏙 회원과 기록

1. DB 는 개발·운영에 적용했다. 로그인 켜기와 웹·앱은 `sueopssok` 저장소의 `docs/release.md` 를 따른다. 수업쏙이 카카오·Google 가입을 받으므로 신규 가입을 끄지 않는다.

### 수업쏙 관리자와 공지·문의

1. DB(`0024_sueopssok_admin.sql`)는 개발·운영에 적용했다(2026-12-27). 관리자 등록은 `sueopssok` 저장소의 `docs/servers.md` 를 따른다.

### 수업쏙 푸시·메일

1. DB(`0026_sueopssok_sends.sql`)와 Edge Function `sq-send` 는 개발·운영에 반영했다(2026-12-28). 열쇠 넣기는 `sueopssok` 저장소의 `docs/servers.md` "푸시와 메일 켜기"를 따른다.

### 수업쏙 카카오 연결 해제

1. DB: `0029_sueopssok_kakao_unlink.sql` — 카카오에서 연결을 끊은 회원을 지우는 함수를 더한다. 개발에 먼저, 그다음 운영에 적용한다.
2. 적용 뒤 `sq_unlink_kakao` 는 service_role 만, `sq_drop_login` 은 아무도 부를 수 없는지 본다. 열쇠와 웹훅 주소는 `sueopssok` 저장소의 `docs/servers.md` "카카오 연결 해제 받기"를 따른다.

### 수업쏙 이용권

1. DB(`0028_sueopssok_pass.sql`)는 개발·운영에 적용했다(2026-12-28). 결제를 붙이는 순서는 `sueopssok` 저장소의 `docs/release.md` 를 따른다.
