#!/usr/bin/env bash
# Vercel 빌드 서버에는 Flutter 가 없어 받아서 쓴다. vercel.json 이 부른다.
set -euo pipefail

FLUTTER_VERSION=3.47.9
export PATH="$HOME/flutter/bin:$PATH"

case "$1" in
  install)
    git clone --quiet --depth 1 --branch "$FLUTTER_VERSION" https://github.com/flutter/flutter.git "$HOME/flutter"
    flutter config --no-analytics >/dev/null
    flutter pub get
    ;;
  build)
    # 값이 비어도 빌드는 되고 화면만 설정 없음으로 뜬다. 배포 전에 멈춘다.
    : "${SUPABASE_URL:?Vercel 환경 변수 SUPABASE_URL 이 없다}"
    : "${SUPABASE_PUBLISHABLE_KEY:?Vercel 환경 변수 SUPABASE_PUBLISHABLE_KEY 가 없다}"
    flutter analyze
    flutter test
    flutter build web --release \
      --dart-define=SUPABASE_URL="$SUPABASE_URL" \
      --dart-define=SUPABASE_PUBLISHABLE_KEY="$SUPABASE_PUBLISHABLE_KEY"
    ;;
  *)
    echo "사용법: vercel-build.sh <install|build>" >&2
    exit 2
    ;;
esac
