#!/usr/bin/env bash
# 배포된 앱이 실제로 동작하는지 Ingress를 거쳐 확인합니다 (사용자와 같은 경로).
#   scripts/smoke.sh http://dev.cicd-study.localhost              # dev
#   scripts/smoke.sh http://cicd-study.localhost sha-1ee3e41      # prod + 기대 버전 확인
# 실패하면 exit 1.
set -euo pipefail

BASE=${1:?usage: smoke.sh <base-url> [expected-version]}
EXPECT_VERSION=${2:-}
host=$(sed -E 's|^https?://([^/:]+).*|\1|' <<<"$BASE")

CURL=(curl -sS --max-time 5)
# *.localhost → 127.0.0.1 (curl 버전, OS와 관계없이 같은 동작)
[[ $host == *.localhost ]] && CURL+=(--resolve "${host}:80:127.0.0.1")

fails=0
ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
ng() { printf '  \033[31m✗\033[0m %s\n' "$*"; fails=$((fails + 1)); }

# req METHOD PATH [JSON] → 전역 CODE, BODY
req() {
  local out
  if [ $# -ge 3 ]; then
    out=$("${CURL[@]}" -X "$1" -H 'content-type: application/json' -d "$3" -w '\n%{http_code}' "$BASE$2" || true)
  else
    out=$("${CURL[@]}" -X "$1" -w '\n%{http_code}' "$BASE$2" || true)
  fi
  CODE=$(tail -n1 <<<"$out")
  BODY=$(sed '$d' <<<"$out")
}

expect() { # expect <기대 코드> <설명>
  if [ "$CODE" = "$1" ]; then ok "$2 → $CODE"; else ng "$2 → $CODE (expected $1) $BODY"; fi
}

echo "smoke test: $BASE"

# Ingress 규칙이 막 생긴 직후일 수 있으므로 최대 60초 대기
for _ in $(seq 1 30); do
  req GET /readyz
  [ "$CODE" = 200 ] && break
  sleep 2
done
expect 200 "GET /readyz (DB 연결)"
req GET /livez;   expect 200 "GET /livez"

req GET /version
if [ -n "$EXPECT_VERSION" ]; then
  if [ "$BODY" = "{\"version\":\"${EXPECT_VERSION}\"}" ]; then ok "version = $EXPECT_VERSION"; else ng "version: $BODY (expected $EXPECT_VERSION)"; fi
else
  ok "version: $BODY"
fi

id=$(( (RANDOM << 15 | RANDOM) + 100000 ))
req POST "/items/$id" '{"name":"smoke","price":1.5}'; expect 201 "POST /items/$id"
req POST "/items/$id" '{"name":"smoke","price":1.5}'; expect 409 "POST /items/$id again (duplicate)"
req POST "/items/$((id + 1))" '{"name":"","price":-1}'; expect 422 "POST invalid item"

# 여러 번 조회: 요청이 여러 파드로 나뉘어도 모두 같은 데이터를 봐야 함 (DB 공유)
miss=0
for _ in $(seq 1 20); do
  req GET "/items/$id"
  [ "$CODE" = 200 ] || miss=$((miss + 1))
done
if [ "$miss" = 0 ]; then ok "GET /items/$id × 20 (all replicas see it)"; else ng "GET /items/$id: $miss/20 missing"; fi

req DELETE "/items/$id"; expect 204 "DELETE /items/$id"
req GET "/items/$id";    expect 404 "GET /items/$id after delete"

if [ "$fails" -gt 0 ]; then
  echo "FAILED ($fails)"
  exit 1
fi
echo "PASSED"
