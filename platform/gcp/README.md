# GCP GKE 플랫폼 배치 기준 (`platform/gcp`)

GCP DR Standby 클러스터(`vetcore-gcp-prod-pri-app-gke`, `asia-northeast3-a`)는 **Pilot Light 경량 원칙**에 따라 시스템 노드풀(`np-system`, `e2-standard-2` 1대)에 꼭 필요한 플랫폼 도구만 상주시키고, 앱 노드풀(`np-app`)은 평시 `0`대로 유지합니다.

---

## 1. GKE `np-system` 상시 배치 대상 (총 2종)

> **1회 부트스트랩 실행**: GCP 관리 VM에서 [`bootstrap-gke.sh`](bootstrap-gke.sh) 로 Argo CD·ESO 설치 및 `vetcore-gcp-prod` 등록을 한 번에 수행합니다. (`GCP_PROJECT_ID=<프로젝트ID> ./platform/gcp/bootstrap-gke.sh`. 이미지 태그는 Git `overlays/gcp-prod` `newTag` 기준)

1. **Argo CD** (`argocd` 네임스페이스 — [`argocd/values.yaml`](argocd/values.yaml), [`../../argocd/gke/vetcore-gcp-prod.yaml`](../../argocd/gke/vetcore-gcp-prod.yaml))
   - AWS EKS Argo CD와 독립 설치해 AWS 리전 장애 시에도 GCP 배포 제어권을 유지합니다.
   - 평시에는 `overlays/gcp-prod`를 `replicas: 0` 상태로 동기화하고, DR 전환 시 `kubectl scale`로 `0 ➔ 2`대 기동합니다(`/spec/replicas`는 `ignoreDifferences`로 예외 처리).
2. **External Secrets Operator (ESO)** (`external-secrets` 네임스페이스 — [`eso/values.yaml`](eso/values.yaml))
   - Workload Identity(`iam.gke.io/gcp-service-account: vetcore-prod-eso@<GCP_PROJECT_ID>.iam.gserviceaccount.com`)로 GCP Secret Manager 시크릿을 동기화합니다.

---

## 2. GKE에 설치하지 않는 항목 (AWS와 의도적 차이)

- **LBC 미설치**: GCP 전역 외부 Application LB는 Terraform(`modules/gcp/traffic`)이 소유하며, GKE는 `vetcore-web` Service의 **독립형 NEG**만 생성합니다.
- **Karpenter / KEDA 미설치**: GKE 내장 Cluster Autoscaler(`min=0`)를 사용하며, DR 전환 시 `kubectl scale`로 파드 기동 후 노드 확장을 위임합니다.
- **Prometheus / Grafana 미설치**: `e2-standard-2` 1대 경량화 및 SPOF 방지를 위해 GCP 관제는 **Managed Cloud Monitoring + Cloud Logging**을 단독 사용합니다.
