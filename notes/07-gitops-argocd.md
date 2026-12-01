# 07. GitOps with ArgoCD (pull 방식)

## 한 줄 요약
클러스터 **안의** ArgoCD가 Git(`k8s/`)을 지켜보다가, 클러스터가 Git과 다르면 Git에 맞춥니다.
**배포 = Git 머지, 롤백 = git revert.** 사람도 CI도 클러스터에 직접 손대지 않습니다.

```
6단계 (push)                              7단계 (pull, GitOps)
내 맥 ──kubectl apply──▶ 클러스터          Git k8s/ ◀──주기적으로 확인── ArgoCD (클러스터 안)
                                                                     └─ 다르면 맞춤 ─▶ 파드
```

## 왜 필요한가 (6단계의 한계)
| push 방식의 문제 | GitOps에서는 |
|---|---|
| 누가, 언제, 무엇을 배포했는지 기록이 없음 | 모든 배포가 Git 커밋. PR, 리뷰, CI 기록까지 남음 |
| Git과 클러스터가 어긋나도 모름 (drift) | ArgoCD가 OutOfSync로 표시하고, selfHeal이면 되돌림 |
| 배포하는 쪽(CI, 사람)이 클러스터 권한을 가져야 함 | 클러스터 안에서 Git을 **가져옴**. 외부에 kubeconfig를 줄 필요가 없음 |
| GitHub runner는 로컬 kind에 접근조차 못 함 | 접근할 필요가 없음. runner는 Git과 GHCR까지만 |

## 구성
- ArgoCD v3.6.3 (`argocd` namespace). 버전 고정, CRD가 커서 `kubectl apply --server-side`
- [../argocd/application.yaml](../argocd/application.yaml): "이 저장소 main의 `k8s/`를 `cicd-study` namespace에 맞춰라"
  - `k8s/` 밖에 둠: 감시 대상 폴더에 자기 설정이 섞이지 않게

| 용어 | 의미 |
|---|---|
| Application | 감시할 Git 위치(source) + 적용할 클러스터 위치(destination) |
| Sync status | Synced = Git과 같음 / OutOfSync = 다름 |
| Health status | Healthy = 파드가 Ready 등 정상 / Progressing / Degraded |
| Refresh | Git을 지금 다시 확인 (기본은 약 3분마다) |
| Sync | Git 상태를 클러스터에 적용 |

## 실습 기록

### A. 첫 등록: 내용이 같은데 OutOfSync
- 6단계에서 `kubectl`로 만든 리소스에는 ArgoCD의 추적 표시(`argocd.argoproj.io/tracking-id`)가 없음 → "내 것이 아니다 = 다르다"
- 첫 Sync로 표시를 붙여 **관리 주체를 kubectl에서 ArgoCD로 넘김**. 파드 틀은 안 바뀌므로 파드 재시작 없음

### B. 배포 = Git 커밋 (수동 Sync)
`deployment.yaml` 태그를 바꾸는 PR #24 머지 → Refresh → **Deployment만 OutOfSync** (파드는 그대로) → Sync → 롤링 업데이트.
수동 모드에서는 ArgoCD가 **알려 주기만** 하고 사람의 Sync를 기다립니다.

### C. 자동 Sync + selfHeal
```yaml
syncPolicy:
  automated:
    selfHeal: true   # 클러스터를 직접 바꾸면 Git으로 되돌림
    prune: true      # Git에서 지운 리소스는 클러스터에서도 지움
```
`kubectl set image`로 일부러 옛 태그로 바꿈 → **3초 안에** Git의 태그로 복구. drift가 생길 틈이 없음.
→ 이제 `kubectl edit/set/scale`로 하는 "긴급 수정"은 통하지 않습니다. 고치려면 Git을 고쳐야 합니다.

### D. 롤백 = git revert
배포 커밋(`deploy: sha-3b4a3df`)을 revert하는 PR #27 머지 → **10초 만에** `sha-defefcd`로 복귀 (`/version` → 404, 옛 버전엔 없는 엔드포인트).
롤백도 커밋이라 "누가, 언제, 왜 되돌렸나"가 남습니다. `kubectl rollout undo`와 달리 Git과 클러스터가 어긋나지 않습니다.

### E. CD가 배포 PR까지 자동으로
```
코드 PR 머지 → CD: 이미지 sha-xxxxxxx push → 배포 PR 생성 (k8s/ 태그 한 줄)
  → 사람: ① CI 실행 승인(Approve and run) ② 머지 → ArgoCD 자동 Sync
```
[../.github/workflows/cd.yml](../.github/workflows/cd.yml)의 `open-deploy-pr` job.

**방식을 고른 과정**
| 방식 | 결과 |
|---|---|
| CD가 main에 직접 push | ruleset이 막음 (main은 PR + CI 필수) |
| deploy key를 ruleset 예외로 등록하고 push | 가능하지만 **CI 없이 main을 바꾸는 통로**가 생김. 이번에는 쓰지 않음 |
| **CD가 배포 PR을 만듦** (채택) | 보호 규칙 그대로. 배포 전에 사람이 승인 = **Continuous Delivery** |
| 설정 저장소 분리, ArgoCD Image Updater | 실무에서 흔함. 미적용 |

**부딪힌 것들**
- `GITHUB_TOKEN`(봇)이 만든 PR의 CI는 바로 돌지 않고 **`action_required`(Approve and run 대기)** → 사람이 승인해야 실행. 봇이 만든 코드를 함부로 실행하지 않게 하는 GitHub의 안전장치.
- 처음엔 `gh workflow run`(workflow_dispatch)으로 CI를 돌렸는데 **성공해도 PR의 필수 체크로 인정되지 않음**. 필수 체크는 PR에 연결된 실행(pull_request)만 봄 → 이 step과 `actions: write` 권한은 제거.
- 저장소 설정 "Allow GitHub Actions to create and approve pull requests"를 켜야 봇이 PR을 만들 수 있음.
- `GITHUB_TOKEN`으로 한 push는 새 워크플로우를 트리거하지 않음 → 무한 반복 방지. 배포 PR 머지는 `k8s/`만 바꾸므로 `paths-ignore`로 CD도 건너뜀.
- 이전 배포 PR이 아직 열려 있으면 새 배포 PR이 대체하므로 자동으로 닫음 (Dependabot과 같은 방식).

### 회사망 TLS 검사 (다시 발생)
배포 PR #26 머지 후 새 파드가 `x509: certificate signed by unknown authority`로 `ImagePullBackOff`.
- 그동안 `maxUnavailable: 0` 덕분에 **옛 파드 2개가 계속 서비스** → 장애로 번지지 않음
- 해결: 맥 시스템 키체인의 회사 CA를 kind 노드에 추가 (`update-ca-certificates` + containerd 재시작). 검증은 그대로 하고, 신뢰할 CA만 추가.
- 노드 컨테이너 안에만 저장되므로 클러스터를 다시 만들면 다시 해야 함

## 확인 질문
1. push 방식과 pull 방식에서 "클러스터 접근 권한"은 각각 누가 가지고 있나요? 보안상 어느 쪽이 유리한가요?
2. selfHeal을 켠 상태에서 운영 중 긴급하게 replicas를 늘려야 한다면 어떻게 해야 하나요? `kubectl scale`을 하면 무슨 일이 생기나요?
3. `kubectl rollout undo`와 `git revert`로 하는 롤백은 무엇이 다른가요?
4. 처음 등록했을 때 내용이 같은데도 OutOfSync였던 이유는 무엇인가요?
5. 봇이 만든 배포 PR의 CI가 "Approve and run"을 기다리는 이유는 무엇일까요? 이 승인을 없애려면 어떤 대가가 있나요?
6. 이번 구성은 Continuous Delivery인가요, Continuous Deployment인가요? Deployment로 바꾸려면 무엇이 필요할까요?
