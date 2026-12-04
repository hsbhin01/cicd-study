#!/usr/bin/env bash
# 로컬 환경 전체를 명령 하나로 만듭니다 (여러 번 실행해도 결과가 같음).
#   1. kind 클러스터 생성 (kind-config.yaml)
#   2. ArgoCD 설치 (버전 고정)
#   3. root Application 등록 → 나머지(Argo Rollouts, CloudNativePG, Traefik, cicd-study dev/prod)는
#      ArgoCD가 Git을 보고 설치
#
# 사람이 손으로 하는 일은 여기까지. 이후의 모든 변경은 Git PR → ArgoCD.
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER=cicd
ARGOCD_VERSION=v3.6.3
CTX="kind-${CLUSTER}"
k() { kubectl --context "$CTX" "$@"; }   # 다른 클러스터에 실수로 적용하지 않도록 context 고정

step() { printf '\n==> %s\n' "$*"; }

step "1/4 kind 클러스터 '${CLUSTER}'"
if kind get clusters | grep -qx "$CLUSTER"; then
  echo "이미 있음 (건너뜀)"
else
  kind create cluster --config kind-config.yaml
fi

step "2/4 ArgoCD ${ARGOCD_VERSION} 설치"
k create namespace argocd --dry-run=client -o yaml | k apply -f -
# CRD가 커서 server-side apply 사용
k apply -n argocd --server-side --force-conflicts \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
k -n argocd rollout status deploy/argocd-repo-server --timeout=300s
k -n argocd rollout status statefulset/argocd-application-controller --timeout=300s

step "3/4 root Application 등록 (app-of-apps)"
k apply -f argocd/root.yaml

step "4/4 모든 Application이 Synced + Healthy가 될 때까지 대기"
# argocd/apps/*.yaml + root (파일을 추가하면 자동으로 포함)
expected="root $(sed -nE 's/^  name: (.+)$/\1/p' argocd/apps/*.yaml | tr '\n' ' ')"
total=$(echo $expected | wc -w | tr -d ' ')
for i in $(seq 1 120); do
  status=$(k -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}={.status.sync.status}/{.status.health.status}{" "}{end}' 2>/dev/null || true)
  ready=0
  for app in $expected; do
    [[ " $status " == *" ${app}=Synced/Healthy "* ]] && ready=$((ready + 1))
  done
  printf '\r  %d/%d ready  ' "$ready" "$total"
  [ "$ready" -eq "$total" ] && break
  sleep 5
done
echo
k -n argocd get applications
[ "$ready" -eq "$total" ] || { echo "시간 안에 준비되지 않았습니다. 위 상태를 확인하세요." >&2; exit 1; }

cat <<EOF

완료. 앱:
  http://dev.cicd-study.localhost   (dev)
  http://cicd-study.localhost       (prod)
ArgoCD UI:
  kubectl --context $CTX -n argocd port-forward svc/argocd-server 8080:443
  https://localhost:8080  (admin / 아래 명령의 출력)
  kubectl --context $CTX -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
EOF
