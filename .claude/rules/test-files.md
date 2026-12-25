---
paths:
  - "test/**"
---

# 테스트 파일

- 전체는 `flutter test`, 파일 하나는 `flutter test <경로>`. `test/` 는 `lib/` 와 같은 폴더 구조를 따른다.
- 테스트가 실제 Supabase 를 부르지 않는다. `<feature>RepositoryProvider` 를 override 해 가짜를 넣는다.
- 마이그레이션(SQL·RLS·트리거)을 검사하는 자동 테스트는 없다. 바꿨으면 확인한 방법을 PR 에 적는다.
