# 06. 로컬 Kubernetes 배포 (push 방식)

## 한 줄 요약
GHCR에 올라간 이미지를 kind 클러스터에 **사람이 직접 `kubectl apply`로** 배포했습니다.
Kubernetes는 "원하는 상태"를 적은 파일(매니페스트)을 받아, 실제 상태를 그 모습에 **계속 맞춥니다** (선언적 배포).

```
GitHub (CI → CD) ──push──▶ GHCR: sha-7f83685
                               │ 노드가 이미지 pull
내 맥: kubectl apply -f k8s/ ──▶ kind 클러스터 cicd
                               Namespace cicd-study
                               ├─ Deployment (파드 2개)
                               └─ Service (고정 주소) ◀── port-forward ◀── curl
```
- GitHub는 `k8s/` 파일을 실행하지 않습니다. CD는 이미지를 올리는 데까지만 하고, 클러스터와는 **이미지로만** 이어집니다.
- 무엇이 언제 실행되는지는 [../docs/pipeline-trigger-map.pptx](../docs/pipeline-trigger-map.pptx) 참고.

## 준비
```bash
kind create cluster --name cicd      # 이 스터디 전용, 노드 1개
kubectl config current-context       # kind-cicd
```
- 클러스터를 만들면 kubectl이 바라보는 대상(context)이 바뀝니다. **apply 전에 항상 context를 확인**합니다. 엉뚱한 클러스터에 배포하는 것이 push 방식의 대표적인 사고입니다.

## 매니페스트 ([../k8s/](../k8s/))
| 파일 | 리소스 | 하는 일 |
|---|---|---|
| `00-namespace.yaml` | Namespace | 앱 전용 칸막이. `00-`은 apply가 파일 이름 순서라서 먼저 만들어지게 하려는 것 |
| `deployment.yaml` | Deployment | "이 이미지로 파드 2개"라는 원하는 상태 |
| `service.yaml` | Service | 파드 앞의 고정 주소. **Ready인 파드에만** 트래픽 전달 |

셋은 이름이 아니라 **라벨 `app: cicd-study`** 로 연결됩니다. 파드는 교체될 때마다 이름과 IP가 바뀌기 때문입니다.

### Deployment 핵심 설정
| 설정 | 의미 |
|---|---|
| `image: ...:sha-7f83685` | `latest`가 아닌 불변 태그. 무엇이 떠 있는지, 어디로 롤백할지 분명함 |
| `replicas: 2` | 하나가 죽거나 교체 중이어도 서비스 유지 |
| `maxUnavailable: 0`, `maxSurge: 1` | 새 파드를 하나 더 띄워 **Ready가 된 뒤에** 옛 파드를 내림 → 무중단 |
| `readinessProbe` (`/health`) | 실패하면 트래픽에서 제외 (재시작 안 함). 롤링 업데이트의 "Ready" 판단 기준 |
| `livenessProbe` (`/health`) | 연속 실패하면 컨테이너 재시작 |
| `requests` / `limits` | 배치 기준 / 상한 (메모리를 넘으면 OOMKilled) |
| `runAsNonRoot`, `readOnlyRootFilesystem`, `drop: ALL` | Dockerfile의 non-root를 클러스터에서 한 번 더 강제 (5단계와 연결) |

## 실습에서 본 것

### 1. 이미지 pull 실패: 회사망 TLS 검사
```
ImagePullBackOff
x509: certificate signed by unknown authority
```
- 회사 보안 게이트웨이(Cloudflare Gateway)가 HTTPS를 가로채 **자기 CA로 다시 서명**하고 있었습니다.
- 맥은 그 CA를 키체인에 신뢰하고 있어 `docker pull`이 됐지만, kind 노드(맥 안의 리눅스 컨테이너)는 맥 키체인을 모릅니다.
- 이번에는 TLS 검사를 꺼서 해결했습니다. 켜진 상태라면 **검증을 끄지 말고** 회사 CA를 노드에 추가합니다.
  ```bash
  security find-certificate -a -c "<CA 이름>" -p /Library/Keychains/System.keychain > ~/corp-ca.pem
  docker cp ~/corp-ca.pem cicd-control-plane:/usr/local/share/ca-certificates/corp-ca.crt
  docker exec cicd-control-plane update-ca-certificates
  docker exec cicd-control-plane systemctl restart containerd
  ```
- 5단계 로컬 Trivy 실패와 같은 원인입니다. 7단계 ArgoCD는 파드 안에서 github.com에 접속하므로 같은 문제가 다시 생길 수 있습니다.

### 2. 파드를 지워도 다시 생긴다 (reconcile)
```bash
kubectl -n cicd-study delete pod --all    # 이름이 다른 새 파드 2개가 곧바로 생김
```
```
Deployment (원하는 상태) → ReplicaSet (개수 맞추기) → Pod, Pod
```
ReplicaSet이 "원하는 2개 ≠ 실제 0개"를 보고 새로 만듭니다. Kubernetes는 원하는 상태와 실제 상태를 **계속 비교해 맞추는 루프**(reconcile)로 동작합니다. 정말 없애려면 파드가 아니라 원하는 상태(Deployment)를 지우거나 `replicas: 0`으로 바꿉니다.

### 3. 같은 파일을 다시 apply → `unchanged`
선언적 배포는 "무엇을 하라"가 아니라 "이런 상태여야 한다"입니다. 이미 그 상태면 아무 일도 일어나지 않습니다. 같은 apply를 몇 번 해도 결과가 같습니다 (멱등성).

### 4. 롤링 업데이트와 롤백
```bash
kubectl -n cicd-study set image deploy/cicd-study app=ghcr.io/hsbhin01/cicd-study:sha-7f83685
kubectl -n cicd-study rollout undo deploy/cicd-study
```
- 새 파드가 Ready가 된 뒤에 옛 파드가 종료되는 순서를 확인했습니다.
- 파드가 새로 뜨면 `/items` 데이터가 사라집니다. 앱이 메모리에 저장하기 때문입니다. **파드는 언제든 교체되는 일회용**이고, 남겨야 할 데이터는 DB 같은 외부 저장소에 둬야 합니다.
- `rollout history`의 번호가 1, 3, 4처럼 비어 있었습니다. undo는 옛 버전을 **새 번호로 다시 올리고** 옛 번호를 지우기 때문입니다.
- 이미지 태그가 바뀌는 것이 롤링 업데이트의 계기입니다. 파드 틀(template)이 바뀌어야 교체가 일어납니다.

### 5. 없는 태그로 배포 → 기존 파드가 서비스를 지킴
```
새 파드 1개: ErrImagePull → ImagePullBackOff
기존 파드 2개: Running, 서비스 정상 응답
```
- `maxUnavailable: 0` 덕분에 새 파드가 Ready가 되지 않으면 옛 파드를 내리지 않습니다. **잘못된 배포가 장애로 번지지 않습니다.**
- 대신 rollout은 끝나지 않고 멈춰 있습니다. 누군가 알아채고 `rollout undo`를 해야 합니다.
- 처음 배포(옛 파드가 없음)에서 pull이 실패하면 지켜 줄 파드가 없어 서비스가 아예 안 됩니다 (TLS 문제 때 상황).

### 6. drift: Git과 클러스터가 어긋남
```bash
kubectl -n cicd-study set image ... :sha-7f83685
kubectl diff -f k8s/
-      - image: ghcr.io/hsbhin01/cicd-study:sha-7f83685   ← 클러스터
+      - image: ghcr.io/hsbhin01/cicd-study:sha-4a77e65   ← Git의 파일
```
- `set image`, `rollout undo`, `scale` 같은 명령은 **클러스터만 바꾸고 Git에는 아무것도 남기지 않습니다.**
- 그 상태에서 누군가 `kubectl apply -f k8s/`를 하면 의도치 않게 옛 버전으로 돌아갑니다.
- 해결: 원하는 버전을 **Git의 파일에 먼저 적고** 그 파일을 apply합니다 (`deployment.yaml`을 `sha-7f83685`로 수정). Git이 기준(source of truth)입니다.

## push 방식 배포의 한계 → 7단계로
| 문제 | 이번 실습에서 |
|---|---|
| 누가, 언제, 무엇을 배포했는지 Git에 남지 않음 | `set image`, `undo` 기록은 클러스터에만 |
| Git과 클러스터가 어긋나도 아무도 모름 | `kubectl diff`를 직접 돌려야 보임 |
| 배포하는 쪽이 클러스터 접근 권한을 가져야 함 | 내 맥의 kubeconfig. GitHub runner는 로컬 kind에 접근조차 못 함 |
| 사람의 실수 | 잘못된 context, 잘못된 태그 |

7단계 ArgoCD(GitOps)는 **클러스터 안에서 Git을 지켜보다가** Git과 다르면 맞춥니다. 배포 = Git 커밋, 롤백 = git revert가 됩니다.

## 확인 질문
1. Deployment와 ReplicaSet은 각각 무엇을 책임지나요? 파드를 `delete`했을 때 다시 생기는 이유는?
2. readinessProbe와 livenessProbe가 실패하면 각각 무슨 일이 일어나나요? `/health`가 DB 연결까지 확인한다면 liveness로 쓸 때 어떤 문제가 생길 수 있을까요?
3. `maxUnavailable: 0`, `maxSurge: 1`이 아니라 `maxUnavailable: 1`, `maxSurge: 0`이었다면 없는 태그로 배포했을 때 어떻게 됐을까요?
4. 롤링 업데이트 후 `/items` 데이터가 사라진 이유는? 운영 환경이라면 어떻게 해야 하나요?
5. `kubectl set image`로 배포하는 방식의 문제를 두 가지 이상 말해 보세요.
6. kind 노드에서 `x509: certificate signed by unknown authority`가 났을 때, 인증서 검증을 끄는 것과 회사 CA를 추가하는 것은 무엇이 다른가요?
