#!/usr/bin/env bash
# 실제 클러스터에 배포해서 확인하는 자동 테스트 (end-to-end).
# k8s/overlays/e2e(= dev 설정)를 별도 namespace에 띄우고:
#   1. 배포: DB(CloudNativePG) + 앱이 뜨는가
#   2. 스모크 테스트: Ingress → 앱 → DB (scripts/smoke.sh)
#   3. 파드를 모두 지워도 데이터가 남는가
#   4. 새 버전 canary + 자동 검사(AnalysisRun) 통과 → 완료, 그동안 요청 실패 0
#   5. 깨진 버전 canary → 자동 abort, 옛 버전이 계속 서비스, 그동안 요청 실패 0
#
# 사용:
#   scripts/e2e.sh                     # dev overlay에 지정된 이미지로
#   scripts/e2e.sh sha-1ee3e41         # 태그 지정
#   IMAGE=ghcr.io/hsbhin01/cicd-study:e2e-local scripts/e2e.sh   # 로컬 빌드 이미지 (CI)
#   KEEP=1 scripts/e2e.sh              # 끝나도 namespace를 지우지 않음 (디버깅)
# 전제: Argo Rollouts, CloudNativePG, Traefik이 설치된 클러스터 (bootstrap.sh 또는 scripts/ci-platform.sh)
set -euo pipefail
cd "$(dirname "$0")/.."

CTX=${KUBE_CONTEXT:-kind-cicd}
NS=cicd-study-e2e
REPO=ghcr.io/hsbhin01/cicd-study
TAG=${1:-$(sed -nE 's/^ *newTag: (.+)$/\1/p' k8s/overlays/dev/kustomization.yaml)}
IMAGE=${IMAGE:-$REPO:$TAG}
VERSION=${EXPECT_VERSION:-${IMAGE##*:}}
# /readyz가 없는 옛 버전: 새로 뜬 파드가 Ready가 되지 못함 = "배포하면 안 되는 버전"의 대역
BAD_IMAGE=${BAD_IMAGE:-$REPO:sha-67a4ea1}
URL=http://e2e.cicd-study.localhost

k() { kubectl --context "$CTX" "$@"; }
step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2; k -n "$NS" get rollout,pods,analysisrun 2>/dev/null >&2 || true; exit 1; }

cleanup() {
  [ -n "${LOAD_PID:-}" ] && kill "$LOAD_PID" 2>/dev/null || true
  if [ "${KEEP:-0}" != 1 ]; then
    step "정리: namespace $NS 삭제"
    k delete namespace "$NS" --wait=false >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

rollout_field() { k -n "$NS" get rollout cicd-study -o jsonpath="$1" 2>/dev/null || true; }

# wait_phase <phase> <초>
wait_phase() {
  local phase
  for _ in $(seq 1 "$2"); do
    phase=$(rollout_field '{.status.phase}')
    [ "$phase" = "$1" ] && { echo "  rollout phase: $phase"; return 0; }
    sleep 1
  done
  die "rollout phase is '$phase', expected '$1' within $2s"
}

# 배포가 진행되는 동안 0.2초마다 요청을 보내 실패 횟수를 셈 (무중단 확인)
start_load() {
  : >/tmp/e2e-load.log
  (
    while true; do
      curl -s -o /dev/null -w '%{http_code}\n' --max-time 3 \
        --resolve "e2e.cicd-study.localhost:80:127.0.0.1" "$URL/items/$1" >>/tmp/e2e-load.log || echo 000 >>/tmp/e2e-load.log
      sleep 0.2
    done
  ) &
  LOAD_PID=$!
}
stop_load() {
  kill "$LOAD_PID" 2>/dev/null || true
  wait "$LOAD_PID" 2>/dev/null || true
  LOAD_PID=
  local total failed
  total=$(wc -l </tmp/e2e-load.log | tr -d ' ')
  failed=$(grep -cv '^200$' /tmp/e2e-load.log || true)
  echo "  requests during rollout: $total, failed: $failed"
  [ "$failed" = 0 ] || die "$failed requests failed during rollout"
}

post_item() {
  curl -sS -o /dev/null -w '%{http_code}' --resolve "e2e.cicd-study.localhost:80:127.0.0.1" \
    -X POST -H 'content-type: application/json' -d '{"name":"e2e","price":9}' "$URL/items/$1"
}
get_item_code() {
  curl -sS -o /dev/null -w '%{http_code}' --resolve "e2e.cicd-study.localhost:80:127.0.0.1" "$URL/items/$1" || true
}

echo "image: $IMAGE (expect version $VERSION), context: $CTX, namespace: $NS"
k delete namespace "$NS" --ignore-not-found --wait=true >/dev/null

step "1/5 배포 (DB + 앱)"
k kustomize k8s/overlays/e2e | sed "s|image: $REPO:e2e\$|image: $IMAGE|" | k apply -f - >/dev/null
k -n "$NS" wait cluster/cicd-study-db --for=condition=Ready --timeout=300s
wait_phase Healthy 300

step "2/5 스모크 테스트 (Ingress → 앱 → DB)"
scripts/smoke.sh "$URL" "$VERSION"

step "3/5 파드를 모두 지워도 데이터가 남는가"
keep_id=900001
[ "$(post_item $keep_id)" = 201 ] || die "could not create item $keep_id"
k -n "$NS" delete pod -l app=cicd-study --wait=true >/dev/null
k -n "$NS" wait pod -l app=cicd-study --for=condition=Ready --timeout=120s >/dev/null
# 파드를 한꺼번에 지웠으므로(= 일부러 만든 전체 중단) Traefik이 새 파드 주소를 받을 때까지 503일 수 있음
for _ in $(seq 1 30); do
  code=$(get_item_code $keep_id)
  [ "$code" = 503 ] || break
  sleep 1
done
[ "$code" = 200 ] || die "item $keep_id after pod restart: $code"
echo "  item $keep_id after restarting all app pods: $code ✓"

step "4/5 새 버전 canary + 자동 검사 (정상 → 완료)"
start_load $keep_id
k -n "$NS" patch rollout cicd-study --type merge \
  -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"e2e/revision\":\"$(date +%s)\"}}}}}" >/dev/null
wait_phase Paused 120          # setWeight 50 → pause (이때 자동 검사 실행 중)
echo "  canary step $(rollout_field '{.status.currentStepIndex}'), analysis: $(k -n "$NS" get analysisrun -o jsonpath='{.items[-1:].status.phase}')"
wait_phase Healthy 180
stop_load
run=$(k -n "$NS" get analysisrun -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase}{"\n"}{end}' | tail -1)
echo "  analysis: $run"
[[ $run == *=Successful ]] || die "analysis run not successful: $run"

step "5/5 깨진 버전 canary → 자동 abort (옛 버전 유지)"
start_load $keep_id
k -n "$NS" set image rollout/cicd-study "app=$BAD_IMAGE" >/dev/null 2>&1 \
  || k -n "$NS" patch rollout cicd-study --type json \
       -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/image\",\"value\":\"$BAD_IMAGE\"}]" >/dev/null
echo "  deployed $BAD_IMAGE (no /readyz → never Ready); waiting for progressDeadline..."
wait_phase Degraded 240
stop_load
echo "  message: $(rollout_field '{.status.message}')"
[ "$(rollout_field '{.status.abort}')" = true ] || die "rollout was not aborted"
stable=$(k -n "$NS" get pods -l app=cicd-study -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==true)]}{.spec.containers[0].image}{"\n"}{end}' | sort -u)
echo "  ready pods run: $stable"
[ "$stable" = "$IMAGE" ] || die "ready pods are not the previous good image"
scripts/smoke.sh "$URL" "$VERSION"

printf '\n\033[32mE2E PASSED\033[0m\n'
