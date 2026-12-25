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
2. 콘솔 운영 배포: 관리자 비밀번호 변경과 Vercel 저장소 연결은 끝났다(2026-12-25). `main` 에 합쳐 첫 배포가 되면 https://hachagak-console.vercel.app 에서 로그인해 본다.
3. 개발 서버: 프로젝트와 Vercel 환경 변수는 만들었다. [`servers.md`](servers.md) '개발 서버에 반영하기'와 '대시보드에서 할 것'이 남았다.
