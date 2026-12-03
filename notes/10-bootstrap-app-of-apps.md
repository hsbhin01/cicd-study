# 10. 명령 하나로 환경 재현 (bootstrap + app-of-apps)

## 한 줄 요약
사람이 손으로 하는 일을 **클러스터 생성, ArgoCD 설치, root Application 등록** 세 가지로 줄이고(`bootstrap.sh`),
나머지는 모두 Git에 선언해 ArgoCD가 설치하게 했습니다. 클러스터를 지우고 다시 만들어 같은 상태가 되는지 확인했습니다.

## 왜 필요한가
7~9단계 동안 클러스터에 손으로 한 일이 쌓였습니다:
`kind create`, ArgoCD 설치, Argo Rollouts 설치, `kubectl apply -f argocd/...`, 회사 CA 추가.
→ 어디에도 순서대로 적혀 있지 않음. 클러스터가 망가지거나 다른 사람이 같은 환경을 만들려면 기억에 의존해야 함.

| 손으로 하던 것 | 이제 |
|---|---|
| `kind create cluster` | [../kind-config.yaml](../kind-config.yaml) (노드 이미지 digest 고정) |
| ArgoCD 설치 | [../bootstrap.sh](../bootstrap.sh) (버전 고정) |
| Argo Rollouts 설치 (kubectl apply) | [../argocd/apps/argo-rollouts.yaml](../argocd/apps/argo-rollouts.yaml) (Helm 차트, ArgoCD가 설치) |
| dev, prod Application 등록 | [../argocd/apps/](../argocd/apps/) (root가 관리) |

## app-of-apps
```
bootstrap.sh ──apply──▶ root (Application)
                          │  Git: argocd/apps/
                          ├─▶ argo-rollouts     (wave -1)  Helm 차트 2.43.12 → argo-rollouts ns
                          ├─▶ cicd-study-dev    (wave 0)   k8s/overlays/dev  → cicd-study-dev ns
                          └─▶ cicd-study-prod   (wave 0)   k8s/overlays/prod → cicd-study ns
```
- **root는 "Application을 만드는 Application".** `argocd/apps/`에 파일을 추가하는 PR = 새 앱 설치, 지우는 PR = 앱 제거
- 사람이 `kubectl apply`하는 Application은 root 하나뿐
- **sync-wave**: 숫자가 작은 것부터 적용. Rollout CRD(argo-rollouts)가 먼저 있어야 cicd-study의 Rollout을 만들 수 있음
- 안전장치: `SkipDryRunOnMissingResource`(CRD가 아직 없어도 진행) + `retry`(실패하면 10초, 20초, … 재시도)

### Helm은 어디에 썼나
| | 방식 | 이유 |
|---|---|---|
| 우리 앱 (cicd-study) | Kustomize | YAML 3개뿐. 환경 차이만 겹쳐 쓰면 충분 |
| 남의 앱 (Argo Rollouts) | Helm 차트 | 제작자가 관리하는 패키지를 버전과 값(`valuesObject`)만 정해 설치 |
ArgoCD는 Git 폴더(Kustomize, 일반 YAML)와 Helm 차트 저장소를 모두 source로 쓸 수 있음.

## 실습 기록

### 재현 테스트: 클러스터 삭제 → `./bootstrap.sh`
1회차: **실패.** ArgoCD 이미지 pull에서 `x509: certificate signed by unknown authority`
- 회사망 TLS 검사가 켜져 있었음. 7단계에서 노드에 손으로 넣은 회사 CA가 클러스터와 함께 사라짐
- **재현 테스트가 숨어 있던 수작업 의존성을 찾아낸 것.** "기존 클러스터에서는 됐는데 새로 만들면 안 됨"의 전형
- TLS 검사를 끄고 다시 실행

2회차: **153초 만에 성공** (bootstrap이 이미 있는 단계는 건너뜀)
```
NAME              SYNC STATUS   HEALTH STATUS
argo-rollouts     Synced        Healthy
cicd-study-dev    Synced        Healthy
cicd-study-prod   Synced        Healthy
root              Synced        Healthy
```
| 확인 항목 | 결과 |
|---|---|
| dev | 파드 2개, `/version` = sha-67a4ea1 |
| prod | 파드 4개, `/version` = sha-67a4ea1 |
| Argo Rollouts | Helm 차트 `argo-rollouts-2.43.12`, 이미지 v1.10.2 |
| 순서 | Rollout CRD 생성(:54) → dev, prod sync 시작(:57, :58), 재시도 0회 |

→ 지우기 전과 같은 상태. **클러스터에 대한 정보가 모두 Git에 있다**는 뜻 (Git이 단일 진실 공급원).

### 다시 실행해도 안전한가 (idempotent)
- `./bootstrap.sh` 재실행 → 2초, 변화 없음 (클러스터 있음 → 건너뜀, 나머지 apply는 unchanged)
- `kubectl delete application cicd-study-dev` → **1초 만에 root가 다시 만듦**. 파드는 재시작 없음 (finalizer가 없으므로 리소스는 남아 있었음)

## 남은 수작업과 한계
- 회사망 TLS 검사가 켜져 있으면 실패함. 필요해지면 bootstrap에 "맥 키체인에 회사 CA가 있으면 노드에 추가" 단계를 넣으면 됨
- ArgoCD 자체는 bootstrap이 kubectl로 설치 (ArgoCD가 없으면 ArgoCD로 설치할 수 없으므로). 실무에서는 설치 후 ArgoCD가 자기 자신도 Git으로 관리하게 하기도 함 (self-managed)
- 클러스터를 다시 만들면 ArgoCD admin 비밀번호가 바뀜. 실무에서는 SSO

## 확인 질문
1. bootstrap.sh가 하는 일과 ArgoCD가 하는 일의 경계는 어디인가요? 왜 거기서 나눴나요?
2. root Application이 있으면 새 앱을 추가하는 방법이 어떻게 바뀌나요?
3. sync-wave가 없다면 처음 설치할 때 무슨 일이 생길 수 있나요? 이번 구성에서는 무엇이 그것을 보완하나요?
4. 1회차 실패는 무엇을 알려 주었나요? 기존 클러스터만 계속 썼다면 언제 이 문제를 발견했을까요?
5. Argo Rollouts는 Helm으로, 우리 앱은 Kustomize로 배포한 이유는 무엇인가요?
