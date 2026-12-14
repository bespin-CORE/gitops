# `argocd`

- **담당:** EKS (`eks/`) · DR (`gke/`)
- **적용:** 관리 EC2 에서 사람이 1회. `eks/` 는 `platform/aws/bootstrap-eks.sh` 가 계정 ID 를 넣어 적용

Argo CD 가 **무엇을 어디에 배포할지** 적은 Application 정의입니다. 각 클러스터 Argo CD 는 자기 Application 하나만 관리합니다.

## 만드는 것

| 파일 | Application | 보는 경로 | 대상 |
| --- | --- | --- | --- |
| `eks/vetcore-aws-prod.yaml` | `vetcore-aws-prod` | `overlays/aws-prod` (`main`) | EKS `vetcore-prod` |
| `gke/vetcore-gcp-prod.yaml` | `vetcore-gcp-prod` | `overlays/gcp-prod` (`main`) | GKE `vetcore-prod` |

공통: 자동 동기화(`prune`, `selfHeal`), `CreateNamespace=true`, 프로젝트 `default`.

## `vetcore-aws-prod` · `vetcore-gcp-prod` 차이 관리 설정

- **`ignoreDifferences` `/spec/replicas` + `RespectIgnoreDifferences=true`**:
  - `vetcore-aws-prod`: Deployment·Rollout의 `/spec/replicas`를 제외해 KEDA가 늘린 replicas를 Argo CD가 되돌리지 않게 합니다.
  - `vetcore-gcp-prod`: Deployment의 `/spec/replicas`를 제외해 DR 전환 시 `kubectl scale`로 올린 replicas를 Argo CD 자동 동기화(`selfHeal`)가 0으로 되돌리지 않게 합니다.
- **계정 ID / 프로젝트 ID 주입 (`vetcore-aws-prod` / `vetcore-gcp-prod`)**: Git 에는 두지 않고, 클러스터 안 Application 에만 `spec.source.kustomize.patches` 로 ConfigMap 값을 넣습니다.

```bash
# 보통은 bootstrap-eks.sh 가 처리. 직접 적용하면 계정 ID 패치가 빠지므로 쓰지 않음
kubectl apply -f argocd/eks/vetcore-aws-prod.yaml   # ✗
```

## 지금 구조: helm-only

| 무엇 | 누가 설치 | 관리 |
| --- | --- | --- |
| 플랫폼 (LBC, Argo CD, ESO, Karpenter, Rollouts, KEDA, Fluent Bit, 모니터링) | `bootstrap-eks.sh` (Helm) | 사람이 스크립트 재실행 |
| 앱 (`overlays/aws-prod`) | Argo CD | Git 머지로 자동 |

app-of-apps(`eks/root.yaml` 로 플랫폼까지 Argo CD 가 관리)는 **아직 없습니다**. 옮길 때는 기존 Helm 릴리스를 `helm uninstall` 한 뒤 옮겨야 충돌하지 않습니다.

## 확인

```bash
kubectl get application -n argocd
argocd app get vetcore-aws-prod
argocd app history vetcore-aws-prod
```

## 주의

- 대상 경로·동기화 옵션 변경은 PR 전에 팀에 먼저 공유합니다 (모든 배포에 영향).
- 동기화를 잠시 멈출 때(노드 정리 등)는 `argocd app set vetcore-aws-prod --sync-policy none`, 끝나면 `--sync-policy automated --auto-prune --self-heal` 로 되돌립니다.
