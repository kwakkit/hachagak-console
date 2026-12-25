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

1. 운영 DB: `0019_laundrycast_functions_url.sql` — 운영 동작은 그대로다. 적용 뒤 `select status_code, created from net._http_response order by id desc limit 5;` 로 크론 호출이 계속 200 인지 본다.
2. 콘솔 운영 배포 켜기 — 순서대로 한다. Vercel 프로젝트와 환경 변수는 만들었다.
   1. 관리자 비밀번호를 바꾼다(로그인 화면이 인터넷에 공개된다).
   2. Vercel GitHub 앱(https://github.com/apps/vercel)을 `kwakkit` 조직에 설치하고 두 콘솔 저장소를 허용한다.
   3. 두 콘솔 폴더에서 `vercel git connect` 로 저장소를 연결한다. 그 뒤로 `main` 에 합치면 운영에 배포된다.
   4. `vercel --prod` 로 첫 배포를 하고 https://hachagak-console.vercel.app 에서 로그인해 본다.
3. 개발 서버: 프로젝트와 Vercel 환경 변수는 만들었다. [`servers.md`](servers.md) '개발 서버에 반영하기'와 '대시보드에서 할 것'이 남았다.
