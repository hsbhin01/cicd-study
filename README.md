# cicd-study

FastAPI 앱을 **GitHub Actions(CI) → GHCR → GitOps(ArgoCD) → Kubernetes(kind)** 로 배포하는 프로젝트입니다.
dev에서 먼저 확인한 이미지만 prod로 승격하고, canary 배포 중 자동 검사에 실패하면 자동으로 롤백합니다.

▶ 동작 영상: [docs/demo.mp4](docs/demo.mp4)

## 구성

```mermaid
flowchart LR
  dev([개발자]) -->|PR| gh[GitHub main]
  gh -->|CI: lint, test, 이미지 스캔, e2e| gh
  gh -->|CD: 빌드| ghcr[(GHCR<br/>sha-xxxxxxx)]
  gh -->|CD: 배포 PR<br/>overlays/dev newTag| gh
  gh -->|Promote: 승격 PR<br/>overlays/prod newTag| gh

  subgraph kind["kind 클러스터 (bootstrap.sh)"]
    argocd[ArgoCD<br/>root app-of-apps]
    subgraph platform["플랫폼 (Helm)"]
      rollouts[Argo Rollouts]
      cnpg[CloudNativePG]
      traefik[Traefik]
    end
    subgraph devns["cicd-study-dev"]
      dapp[app ×2] --> ddb[(PostgreSQL ×1)]
    end
    subgraph prodns["cicd-study"]
      papp[app ×4] --> pdb[(PostgreSQL ×2<br/>primary + standby)]
    end
  end

  argocd -->|Git 감시, sync| platform & devns & prodns
  ghcr -.->|pull| dapp & papp
  user([브라우저/curl]) -->|localhost:80| traefik --> dapp & papp
```

| 구성 요소 | 역할 | 위치 |
|---|---|---|
| 앱 | FastAPI, `/items` CRUD, `/livez`, `/readyz`, `/version` | [app/](app/) |
| CI | ruff, pytest(커버리지 90%↑), Trivy, manifest 렌더링, **kind e2e** | [.github/workflows/ci.yml](.github/workflows/ci.yml) |
| CD | 멀티 아키텍처 이미지 → GHCR, dev 배포 PR 생성 | [.github/workflows/cd.yml](.github/workflows/cd.yml) |
| Promote | dev 태그를 prod로 복사하는 PR (재빌드 없음) | [.github/workflows/promote.yml](.github/workflows/promote.yml) |
| 매니페스트 | Kustomize base + overlays(dev, prod, e2e) | [k8s/](k8s/) |
| GitOps | ArgoCD app-of-apps | [argocd/](argocd/) |
| DB | CloudNativePG `Cluster` (비밀번호는 클러스터가 생성, Git에 없음) | [k8s/base/postgres.yaml](k8s/base/postgres.yaml) |
| 배포 전략 | canary + 자동 검사(AnalysisTemplate) + 시간 초과 시 abort | [k8s/base/rollout.yaml](k8s/base/rollout.yaml) |

### 환경

| | dev | prod |
|---|---|---|
| 주소 | http://dev.cicd-study.localhost | http://cicd-study.localhost |
| namespace | `cicd-study-dev` | `cicd-study` |
| 앱 파드 | 2 | 4 |
| canary | 50% → 20초 → 100% | 25% → 60초 → 50% → 60초 → 100% |
| PostgreSQL | 1대 | 2대 (primary + standby, 자동 failover) |
| 배포 | CD가 만든 배포 PR 머지 | Promote 워크플로가 만든 승격 PR 머지 |

## 빠른 시작

필요: Docker, [kind](https://kind.sigs.k8s.io/), kubectl (선택: gh, uv)

```bash
./bootstrap.sh          # 클러스터 + ArgoCD + 전체 앱 (약 3~5분, 여러 번 실행해도 안전)
scripts/smoke.sh http://dev.cicd-study.localhost
scripts/smoke.sh http://cicd-study.localhost
```

```bash
curl -X POST http://cicd-study.localhost/items/1 -H 'content-type: application/json' -d '{"name":"pen","price":1.5}'
curl http://cicd-study.localhost/items
curl http://cicd-study.localhost/version
```

ArgoCD UI: `kubectl -n argocd port-forward svc/argocd-server 8080:443` → https://localhost:8080
(admin / `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`)

## 배포 흐름

1. 코드 PR → CI 통과 → 머지
2. CD: 이미지 `ghcr.io/hsbhin01/cicd-study:sha-<커밋>` 빌드, **dev 배포 PR** 생성
3. 배포 PR 머지 → ArgoCD가 dev에 canary 배포 (자동 검사 포함)
4. dev 확인 후 `gh workflow run promote.yml` → **승격 PR** → 머지 → prod canary
5. 문제가 있으면 자동 abort, 또는 승격 PR을 `git revert` (= 이전 태그로 되돌리는 PR)

봇이 만든 PR(배포, 승격)의 CI는 저장소 관리자가 **Approve and run**을 눌러야 실행됩니다 (GitHub 안전장치).
`main`은 ruleset으로 보호: PR + `lint-and-test` 통과 + 최신 main 포함이 필요합니다.

## 안전장치

| 상황 | 동작 |
|---|---|
| 새 버전 파드가 Ready가 되지 못함 (이미지 오류, probe 실패) | `progressDeadlineSeconds: 120` 초과 → **자동 abort**, 옛 버전 유지 |
| 새 버전이 떴지만 `/readyz`가 실패 | AnalysisRun 실패 → **자동 abort** |
| DB 장애 | `/readyz` 503 → Service에서만 빠짐 (`/livez`는 DB와 무관 → 재시작 폭주 없음) |
| 파드 종료 | `preStop` 5초 대기 → 진행 중 요청 처리 후 종료 |
| 노드 점검(drain) | PodDisruptionBudget: 한 번에 1개만 |
| 누가 클러스터를 직접 수정 | ArgoCD `selfHeal`이 Git 상태로 되돌림 |
| prod DB primary 장애 | CloudNativePG가 standby를 승격 |

## 테스트

| 종류 | 명령 | 내용 |
|---|---|---|
| 단위 | `uv run pytest --cov` | API, DB 장애 시 동작 (메모리 SQLite) |
| 스모크 | `scripts/smoke.sh <url> [버전]` | Ingress → 앱 → DB, 생성, 중복, 검증, 여러 파드 일관성, 삭제 |
| e2e | `scripts/e2e.sh [태그]` | 별도 namespace에 배포 → 스모크 → 파드 전체 재시작 후 데이터 유지 → 정상 canary(무중단) → **깨진 버전 자동 abort**(무중단) |

e2e는 PR마다 CI에서도 실행됩니다 (runner에서 이미지 빌드 → kind → [scripts/ci-platform.sh](scripts/ci-platform.sh)가 `argocd/apps`와 같은 Helm 차트 설치).

## 운영

```bash
# 상태
kubectl -n argocd get applications
kubectl -n cicd-study get rollout,pods,cluster
kubectl -n cicd-study get analysisrun

# abort된 배포 다시 시도 (원인을 고친 새 태그를 배포하는 것이 원칙)
kubectl -n cicd-study patch rollout cicd-study --subresource status --type merge -p '{"status":{"abort":false}}'

# DB 접속
kubectl -n cicd-study exec -it cicd-study-db-1 -- psql -U postgres app

# prod 버전 되돌리기: 마지막 승격 PR을 revert하는 PR → 머지
```

| 증상 | 확인 |
|---|---|
| 이미지 pull `x509: certificate signed by unknown authority` | 회사망 TLS 검사(Cloudflare 등). 끄거나 노드에 회사 CA 추가 |
| `*.localhost` 접속 안 됨 | `docker port cicd-control-plane` → `30080/tcp -> 127.0.0.1:80`이어야 함. kind-config를 바꿨다면 클러스터 재생성 |
| 앱 파드 `CreateContainerConfigError` | DB Secret(`cicd-study-db-app`)이 아직 없음 → `kubectl get cluster -A`로 DB 상태 확인 |
| Application `Progressing`이 계속 | `kubectl -n argocd get application <이름> -o jsonpath='{.status.health.message}'` |

## 저장소 구조

```
app/                  FastAPI 앱 (main.py, db.py)
tests/                단위 테스트
Dockerfile            멀티스테이지, non-root, 읽기 전용 파일시스템에서 동작
k8s/base/             Rollout, Service(+canary), AnalysisTemplate, Ingress, PDB, PostgreSQL
k8s/overlays/         dev, prod (ArgoCD), e2e (테스트)
argocd/root.yaml      app-of-apps (사람이 등록하는 유일한 Application)
argocd/apps/          Argo Rollouts, CloudNativePG, Traefik (Helm), cicd-study dev/prod
bootstrap.sh          로컬 환경 전체 구성
kind-config.yaml      클러스터 (노드 이미지 digest 고정, localhost:80 매핑)
scripts/              smoke.sh, e2e.sh, ci-platform.sh
notes/                학습 기록 (00~10단계)
docs/                 발표 자료, 동작 영상
```
