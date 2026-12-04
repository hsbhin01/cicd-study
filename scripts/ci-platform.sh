#!/usr/bin/env bash
# CI(GitHub Actions)에서 e2e용 클러스터를 만듭니다: kind + Helm 차트(Argo Rollouts, CloudNativePG, Traefik).
# 로컬에서는 ArgoCD가 같은 차트를 설치하므로(bootstrap.sh) 이 스크립트가 필요 없음.
#
# 차트 이름, 버전, 값은 argocd/apps/*.yaml에서 읽음 → 로컬(ArgoCD)과 CI가 항상 같은 버전.
# ArgoCD를 CI에 설치하지 않는 이유: ArgoCD는 Git의 main을 보므로 PR 브랜치의 변경을 테스트할 수 없음.
# 필요: kind, helm, yq(mikefarah), kubectl (GitHub ubuntu runner에 kind 외에는 기본 설치)
set -euo pipefail
cd "$(dirname "$0")/.."

kind create cluster --config kind-config.yaml --wait 120s

for f in argocd/apps/*.yaml; do
  chart=$(yq '.spec.source.chart // ""' "$f")
  [ -n "$chart" ] || continue   # Helm 차트가 아닌 앱(cicd-study-dev/prod)은 건너뜀
  repo=$(yq '.spec.source.repoURL' "$f")
  version=$(yq '.spec.source.targetRevision' "$f")
  ns=$(yq '.spec.destination.namespace' "$f")
  values=$(mktemp)
  yq '.spec.source.helm.valuesObject // {}' "$f" >"$values"
  echo "==> $chart $version → namespace $ns"
  helm upgrade --install "$chart" "$chart" --repo "$repo" --version "$version" \
    --namespace "$ns" --create-namespace -f "$values" --wait --timeout 5m
done

kubectl get pods -A
