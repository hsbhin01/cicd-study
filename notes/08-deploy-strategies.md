# 08. 배포 전략과 전체 회고

## 한 줄 요약
"새 버전을 **어떻게** 내보낼까"를 고르는 것이 배포 전략입니다. 새 버전에 문제가 있을 때 **피해 범위**와 **되돌리는 속도**가 전략마다 다릅니다.

## 세 가지 전략
```
Rolling (6~7단계)     옛 ████ → ███▒ → ██▒▒ → █▒▒▒ → ▒▒▒▒ 새      파드를 하나씩 교체
Blue/Green            옛 ████ (Blue)  +  새 ▒▒▒▒ (Green) 대기 → 트래픽을 한 번에 전환
Canary (8단계)        옛 ████ → 새 25% (관찰) → 새 50% (관찰) → 새 100%
```

| | Rolling | Blue/Green | Canary |
|---|---|---|---|
| 방식 | 하나씩 교체 | 새 환경을 다 띄우고 한 번에 전환 | 소량부터 늘려 가며 관찰 |
| 문제가 있을 때 피해 | 교체가 진행된 만큼 | 전환 순간 **전부** | 관찰 단계의 비율만큼 (예: 25%) |
| 되돌리기 | 다시 롤링 (느림) | 트래픽만 Blue로 (즉시) | abort → 즉시 옛 버전 |
| 자원 | +1 정도 | **2배** | 약간 더 |
| 옛/새 버전 동시 존재 | 있음 | 없음 (전환 순간만) | 있음 → API, DB 호환성 필요 |
| 도구 | Deployment 기본 | Argo Rollouts `blueGreen`, Service 전환 | Argo Rollouts `canary`, 서비스 메시 |

## 실습: Argo Rollouts canary
- Argo Rollouts v1.10.2 설치 (`argo-rollouts` namespace)
- [../k8s/rollout.yaml](../k8s/rollout.yaml): `Deployment` → `Rollout`. 파드 틀은 그대로, `strategy`만 바꿈
  ```yaml
  strategy:
    canary:
      steps:
        - setWeight: 25
        - pause: {duration: 60s}
        - setWeight: 50
        - pause: {duration: 60s}
  ```
- 교체 PR #28: Deployment를 지우고 Rollout을 추가. ArgoCD `PruneLast=true` 덕분에 **Rollout 파드가 Ready가 된 뒤에** Deployment를 지움 → 서비스 중단 없음

### 측정 결과 (배포 PR #29, `sha-defefcd` → `sha-84503cf`)
클러스터 안에 curl 파드를 띄워 Service로 초당 10번 `/version` 요청. 옛 버전에는 `/version`이 없어 404, 새 버전은 `{"version":"sha-84503cf"}`.

| 구간 | 파드 (새/전체) | 새 버전 응답 비율 |
|---|---|---|
| 머지 전 | 0/4 | 0% (0/210) |
| setWeight 25 + 60초 대기 | 1/4 | **26%** (164/620) |
| setWeight 50 + 60초 대기 | 2/4 | **47%** (277/590) |
| 완료 | 4/4 | 100% |

머지에서 완료까지 약 2분 20초. 걸린 시간은 대부분 pause(60초 × 2)입니다.

**알게 된 것**
- 트래픽 분배 장치(Ingress, 서비스 메시)가 없으면 Service가 파드에 고르게 보내므로 **파드 수 비율 ≈ 트래픽 비율**. 그래서 replicas를 4로 맞춤 (1개 = 25%). 10초 단위로 보면 20~40%로 흔들림 → 정확한 비율(예: 1%)이 필요하면 트래픽 라우터가 필요
- 이번 pause는 "시간만 기다림". 실무에서는 이 자리에 **AnalysisTemplate**(에러율, 지연 시간 지표 확인)을 넣어 나쁘면 자동 abort
- GitOps 흐름은 그대로: 배포 PR 머지 → ArgoCD Sync → **그다음 단계 진행은 Argo Rollouts가 담당**. ArgoCD는 "무엇을", Rollouts는 "어떻게"
- 문제가 보이면 `kubectl argo rollouts abort cicd-study` (옛 버전으로 즉시 복귀). 단 Git은 여전히 새 태그 → 결국 git revert로 Git도 맞춰야 함

## 전체 파이프라인 회고
```
 개발자
   │ 브랜치 + PR
   ▼
 GitHub ── ci.yml (pull_request) ─────────────── 1~5단계: 품질 게이트
   │  ruff, pytest + 커버리지, Docker 빌드, Trivy 스캔
   │  ruleset: 필수 체크 통과 + PR 없이는 main 변경 불가
   │ 머지
   ▼
 main ── cd.yml (push) ───────────────────────── 4·7단계: 산출물 + 배포 요청
   │  ① 이미지 빌드 → GHCR push (sha-xxxxxxx, 불변 태그)
   │  ② k8s/rollout.yaml 태그 변경 → 배포 PR 자동 생성
   ▼
 배포 PR ── 사람: Approve and run → CI 통과 → 머지 ── Continuous Delivery
   │
   ▼
 Git k8s/ ◀── ArgoCD (클러스터 안, pull) ─────── 7단계: GitOps
   │  다르면 Sync, selfHeal로 drift 복구, 롤백 = git revert
   ▼
 Argo Rollouts ── canary 25% → 50% → 100% ──── 8단계: 배포 전략
   │
   ▼
 파드 (readiness/liveness probe, 비루트, 읽기 전용 파일시스템) ── 6단계
```

| 단계 | 핵심 개념 | 이 저장소에서 |
|---|---|---|
| 0 | CI / Delivery / Deployment | 마지막에 사람이 머지 → Delivery |
| 1 | 자동 테스트가 CI의 전제 | pytest, ruff |
| 2~3 | 워크플로우, 필수 체크, 캐시 | ci.yml, ruleset |
| 4 | 불변 산출물, 한 번 빌드 여러 번 배포 | GHCR `sha-` 태그, digest 고정 |
| 5 | 최소 권한, 공급망 보안 | `permissions`, Trivy, Dependabot |
| 6 | 선언적 배포, 롤링, probe | k8s/ 매니페스트 |
| 7 | pull 방식, desired state, drift | ArgoCD, 배포 PR |
| 8 | 피해 범위를 줄이는 배포 | Argo Rollouts canary |

**더 해 볼 만한 것**
- 설정 저장소 분리 (앱 코드와 배포 설정의 권한, 이력 분리)
- 환경 분리 (dev → prod 승격, 같은 이미지 태그를 그대로 올림)
- AnalysisTemplate으로 자동 판정 + 자동 abort
- ArgoCD Image Updater로 배포 PR 생성 자동화

## 확인 질문
1. Blue/Green이 Canary보다 되돌리기는 빠른데도 피해 범위가 더 클 수 있는 이유는 무엇인가요?
2. 이번 실습에서 트래픽 비율이 정확히 25%가 아니라 20~40%로 흔들린 이유는 무엇인가요? 1%만 보내려면 무엇이 필요한가요?
3. Canary와 Rolling에서 "옛 버전과 새 버전이 동시에 요청을 받는다"는 점이 왜 문제가 될 수 있나요? (예: DB 스키마 변경)
4. canary 도중 `abort`로 되돌린 뒤 Git은 어떤 상태인가요? 그대로 두면 ArgoCD는 무엇을 하나요?
5. 전체 파이프라인에서 사람이 개입하는 지점은 어디인가요? 각각을 자동화하면 무엇을 잃나요?
