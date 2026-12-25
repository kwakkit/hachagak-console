---
paths:
  - "supabase/**"
---

# 마이그레이션

- 하차각(`notices`·`events` 등)과 런디캐스트(`lc_*`)가 같이 쓰는 운영 DB 다. 개발용 DB 가 따로 없다. 적용은 사용자 승인을 받는다.
- 이미 적용한 파일은 고치지 않는다. 새 번호의 파일을 더한다(`0019_<이름>.sql` 처럼 차례로).
- 새 표에는 같은 파일에서 RLS 를 켜고 정책을 만든다. 하차각 관리자는 `is_admin()`, 런디캐스트 관리자는 `lc_is_admin()` 이다. 서로의 표에 권한을 주지 않는다.
- 앱의 옛 버전이 계속 남아 있다. 컬럼·함수를 지우거나 이름을 바꾸기 전에 `../hacha-gak`·`../laundrycast`·`../laundrycast-console` 에서 쓰는 곳을 찾는다.
- 이벤트 이름을 더하면 가드(`guard_event_insert`·`lc_guard_event_insert`)의 허용 목록도 고친다. 안 고치면 오류 없이 버려진다.
- 적용은 `supabase db push --dry-run --remote` 로 미리 본 뒤 `supabase db push --remote`(CLI 3. `--remote` 가 없으면 로컬 DB 가 대상이다), 또는 Actions 의 `deploy-db.yml` 로 한다. 순서는 `docs/release.md` 에 적는다.
