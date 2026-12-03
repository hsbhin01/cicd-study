# 09. Kustomize로 환경 나누기 (dev → prod 승격)

## 한 줄 요약
공통 매니페스트는 `base`에 한 벌, 환경마다 다른 부분만 `overlays/{dev,prod}`에 적습니다.
새 이미지는 **dev에 먼저** 배포하고, 확인되면 **같은 태그를 prod overlay에 복사**해서 올립니다 (승격, promote).

## 왜 필요한가
| 환경이 하나일 때 | 환경을 나누면 |
|---|---|
| 머지하면 바로 운영에 나감 | dev에서 먼저 돌려 보고 prod로 |
| 환경을 늘리려면 YAML 전체 복사 → 고칠 때 여러 군데 | 공통은 base 한 곳, 차이만 overlay |
| "운영에 뭐가 떠 있나"를 보려면 클러스터를 봐야 함 | Git의 `overlays/prod` 한 줄(`newTag`)이 곧 운영 버전 |

## 구성
```
k8s/
├─ base/                      공통: rollout.yaml(replicas 4, canary 25→50%), service.yaml
│  └─ kustomization.yaml      (namespace, 이미지 태그는 비워 둠)
└─ overlays/
   ├─ dev/                    namespace cicd-study-dev, patch: replicas 2, canary 50% → 10초
   │  ├─ kustomization.yaml   newTag ← CD의 배포 PR이 바꿈
   │  ├─ namespace.yaml
   │  └─ rollout-patch.yaml
   └─ prod/                   namespace cicd-study, patch 없음 (= base)
      ├─ kustomization.yaml   newTag ← Promote의 승격 PR이 바꿈
      └─ namespace.yaml
argocd/dev.yaml, prod.yaml    환경마다 Application 1개 (path: k8s/overlays/<env>)
.github/workflows/promote.yml dev 태그를 prod에 복사하는 PR (수동 실행)
```

| kustomization.yaml 필드 | 하는 일 |
|---|---|
| `resources` | 포함할 파일, 폴더 (`../../base` + 환경 전용 파일) |
| `namespace` | 모든 리소스의 namespace를 이 값으로 |
| `images[].newTag` | 이름이 같은 이미지에 태그를 붙임. **배포 = 이 한 줄 변경** |
| `patches` | 지정한 리소스(kind + name)에 바꿀 필드만 덮어씀. 목록(steps)은 통째로 교체 |

- 미리보기: `kubectl kustomize k8s/overlays/dev`, 클러스터와 비교: `kubectl diff -k k8s/overlays/prod`
- ArgoCD는 path에 `kustomization.yaml`이 있으면 자동으로 Kustomize로 렌더링
- CI의 `manifests` job이 PR에서 두 overlay를 렌더링해 봄 (깨진 채 머지되는 것 방지)

## 실습 기록

### A. 구조 변경을 무중단으로 (PR #32)
1. 머지 전 `kubectl diff -k k8s/overlays/prod` → spec 차이 없음 (ArgoCD 추적 표시만 다름)
2. 옛 Application `cicd-study` 삭제. **finalizer가 없으므로 리소스와 파드는 그대로**
   - finalizer(`resources-finalizer.argocd.argoproj.io`)가 있었다면 Application과 함께 파드까지 지워짐
   - 먼저 지우지 않고 머지했다면, 옛 Application이 보던 `k8s/`에 매니페스트가 없어져 `prune: true`가 **전부 삭제**했을 것
3. PR 머지 → `kubectl apply -f argocd/prod.yaml -f argocd/dev.yaml`
4. 결과: prod 파드는 45시간 전 그대로 (재시작 없음), 관리 주체만 `cicd-study-prod`로. dev는 새로 생성

### B. dev 배포 (PR #33, CD가 자동 생성)
머지 → dev만 `sha-84503cf` → `sha-67a4ea1` (50% → 10초 → 완료, 약 16초). prod는 그대로.

**막힌 것**: 첫 머지가 `Required status check "lint-and-test" is expected`로 거부됨.
- ruleset의 `strict_required_status_checks_policy: true` = **PR 브랜치가 main 최신을 포함해야** 머지 가능
- PR이 열린 사이 다른 PR(#34)이 먼저 머지되어 BEHIND 상태
- `gh pr update-branch 33` → 사람이 만든 커밋이라 CI가 승인 없이 바로 실행 → 통과 후 머지
- 의미: 승인 대기 중에 main이 바뀌면, **바뀐 main과 합친 상태로 다시 검증**해야 배포됨

### C. prod 승격 (PR #35, Promote가 생성)
`gh workflow run promote.yml` → `promote(prod): sha-67a4ea1` PR (prod `newTag` 한 줄) → 승인, 머지
→ prod canary 1/4 → 2/4 → 4/4 (약 2분 10초)

| | `/version` | 이미지 digest |
|---|---|---|
| dev | sha-67a4ea1 | `sha256:8aa152fc…f4cf0` |
| prod | sha-67a4ea1 | `sha256:8aa152fc…f4cf0` |

**dev와 prod의 digest가 같음** = 다시 빌드하지 않고 dev에서 확인한 바로 그 이미지가 prod에 나감 (빌드는 한 번, 배포는 여러 번).

## 주의할 점
- **`k8s/base`를 고치면 dev와 prod가 동시에 바뀜.** 승격 단계를 거치지 않음
  → 위험한 변경은 먼저 dev overlay의 patch로 시험하고, 확인 후 base로 옮기는 식으로
- dev와 prod가 같은 클러스터에 있음 (namespace만 다름). 실무에서는 클러스터, 계정 자체를 나누는 경우가 많음
- 승격 PR은 한 저장소 안에서 파일 간 복사. 저장소를 분리하면(설정 저장소) 저장소 간 쓰기 권한이 필요

## 확인 질문
1. base와 overlay를 나누지 않고 dev용, prod용 YAML을 따로 복사해 두면 어떤 문제가 생기나요?
2. 승격할 때 이미지를 다시 빌드하지 않는 이유는 무엇인가요? 이번 실습에서 이를 어떻게 확인했나요?
3. 옛 Application을 지우지 않고 PR #32를 먼저 머지했다면 무슨 일이 생겼을까요?
4. ruleset의 "브랜치 최신 상태 요구"가 배포 PR에서 특히 의미 있는 이유는 무엇인가요?
5. `k8s/base`의 probe 설정을 바꾸고 싶습니다. dev에서 먼저 확인하려면 어떻게 해야 하나요?
