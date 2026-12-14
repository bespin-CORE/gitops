# `platform/gcp/argocd`

- **담당:** DR
- **설치:** GKE 시스템 노드풀(`np-system`)에 Helm `argo/argo-cd` 로 1회 설치 후 `argocd/gke/vetcore-gcp-prod.yaml` 적용

GKE 의 **독립 Argo CD** 입니다. AWS 가 통째로 죽어도 GCP 쪽 배포를 조정할 수 있게 EKS 와 따로 둡니다.

## 설정 (`values.yaml`)

- dex·notifications 끔
- 컴포넌트(controller·server·repoServer·redis·applicationSet)마다 작은 requests·limits. `e2-standard-2` 1대에 ESO 와 같이 올리는 기준입니다.
- `global.nodeSelector`(`node-role: system`)·`tolerations`로 시스템 노드풀(`np-system`)에 고정 배치 (DR 중 `np-app` 노드에 올라가 축소를 막는 현상 방지)
- `configs.cm.timeout.reconciliation: 60s` (기본 180초에서 단축해 GitOps 변경 반영 지연 최소화)

## 관리하는 것

Application `vetcore-gcp-prod` → `overlays/gcp-prod` (초기 replicas 0). `Deployment` `/spec/replicas`는 `ignoreDifferences`와 `RespectIgnoreDifferences=true`로 제외되어, DR 전환 시 `kubectl scale`로 파드를 기동해도 `selfHeal`이 되돌리지 않습니다.

## 확인

```bash
kubectl get pods -n argocd
argocd app get vetcore-gcp-prod     # Synced / Healthy (파드 0개가 정상)
```

## 주의

- 프로젝트 ID(`<GCP_PROJECT_ID>`)는 클러스터 안 Application 의 ConfigMap 패치로만 넣고, 이미지 태그는 Git `overlays/gcp-prod` `newTag` 를 따릅니다 (`argocd/gke/vetcore-gcp-prod.yaml` 주석 참고).
- AWS 이미지 승격 때 GCP 쪽도 **같은 SHA** 로 맞춰야 DR 전환 때 구버전이 뜨지 않습니다.
