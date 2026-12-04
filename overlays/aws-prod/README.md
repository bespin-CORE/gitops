# `overlays/aws-prod`

- **담당:** EKS · CI/CD · 모니터링(PodMonitor·분석 쿼리)
- **배포:** Argo CD Application `vetcore-aws-prod` 가 `main` 의 이 경로를 자동 동기화 (prune · selfHeal). **머지 = 배포**
- **승인:** PR 1명 (main 직접 push 금지)

`base` 위에 AWS 운영에만 필요한 것을 얹습니다. 트래픽 경로는 **CloudFront → VPC origin → 내부 ALB(443) → `vetcore-web`(80) → `vetcore-was`(8080)** 입니다.

## 만드는 것

| 구분 | 파일 | 리소스 | 내용 |
| --- | --- | --- | --- |
| 진입 | `ingress.yaml` | Ingress `vetcore-web-ingress` | LBC 가 내부 ALB `vetcore-aws-prod-pri-web-alb` 생성. HTTPS 443 만, 대상 `ip`, 헬스체크 `/healthz` |
| 배포 | `rollout-was.yaml` | Rollout `vetcore-was` | base Deployment 를 `workloadRef` 로 참조하는 canary |
| 배포 | `analysistemplate-was.yaml` | AnalysisTemplate `vetcore-was-5xx-check` | canary 파드 5xx 비율 < 5% 검사 (VictoriaMetrics) |
| 배포 | `service-was-canary.yaml` | Service `vetcore-was-canary` | canary 단독 확인용 |
| 확장 | `scaledobject-was.yaml` | ScaledObject `vetcore-was-scaler` | CPU 60%, 2~10 파드 (Rollout 대상) |
| 확장 | `scaledobject-web.yaml` | ScaledObject `vetcore-web-scaler` | Nginx 요청 수 100 rps/파드, 2~6 파드, 지표 누락 시 3 파드로 fallback |
| 가용성 | `pdb.yaml` | PDB ×2 | web·was 각각 `minAvailable: 1` |
| 보안 | `networkpolicy-was.yaml` | NetworkPolicy | WAS 8080 ← web 파드만, 8081 ← monitoring 의 Prometheus 만 |
| 시크릿 | `externalsecret.yaml` | ExternalSecret ×3 | `vetcore/prod/{db/app, mail, redis}` → `vetcore-{db-app, mail, redis}` |
| 관측 | `podmonitor-was.yaml` | PodMonitor | WAS `:8081/actuator/prometheus`, `rollouts-pod-template-hash` 라벨 보존 |
| 관측 | `podmonitor-web.yaml` | PodMonitor | Nginx exporter `:9113/metrics` |
| 관측 | `patch-web-exporter.yaml` | Deployment 패치 | web 에 `nginx-prometheus-exporter` 사이드카 추가 |
| 계정 ID | `configmap-account.yaml` | ConfigMap `vetcore-aws-account` | `<AWS_ACCOUNT_ID>` 자리표시자 (아래 참고) |
| DR | `serviceaccount-db-backup.yaml` | ServiceAccount `vetcore-db-backup` | Pod Identity `...-sec-app-iam-dbbackup` → GCP WIF |
| DR | `cronjob-db-failback-restore.yaml` | CronJob (`suspend: true`) | 페일백 때 GCS 덤프 → 새 RDS 복원. 수동 1회 실행 |

## `kustomization.yaml` 이 하는 일

1. **이미지:** `images:` 에서 `<AWS_ACCOUNT_ID>.dkr.ecr.ap-northeast-2.amazonaws.com/vetcore/{web,was}` + `newTag: sha-xxxxxxx`. CI 는 **`newTag` 만** 커밋합니다.
2. **계정 ID 치환:** `replacements` 가 ConfigMap `vetcore-aws-account` 의 `account_id` 로 이미지 주소 첫 칸을 바꿉니다. 실제 값은 Git 이 아니라 **클러스터 안 Application 의 `kustomize.patches`** 에만 있습니다 (`bootstrap-eks.sh` 가 1회 주입).
3. **패치:**
   - web·was 의 AZ 분산을 `DoNotSchedule` 로 강제 (2a·2c 고르게)
   - base WAS Deployment 는 `replicas: 0` (Rollout 이 대신 띄움)
   - web 에 exporter 사이드카 추가

> ⚠️ Application 에 `kustomize.images` 를 남기면 `replacements` 보다 먼저 적용되어 CI 의 `newTag` 갱신이 막힙니다. 계정 ID 를 다시 넣을 때도 ConfigMap 패치만 씁니다 (루트 `README.md`).

## canary 흐름 (`rollout-was.yaml`)

```
25% → 2분 대기 → 5xx 분석(30초 × 3회) → 50% → 2분 대기 → 5xx 분석 → 100%
```

- 분석 1회라도 5% 이상이면 중단(Abort)하고 이전 버전 유지
- `vetcore-was` Service 는 `stableService` 로 지정하지 않습니다. 그래야 Nginx 트래픽이 구·신 파드 수 비율대로 나뉩니다.
- **트래픽이 0이면 분석이 Error** 로 끝납니다 (분모 `> 0` 조건). 배포 중에는 트래픽이 있어야 하고, 없으면 확인 후 `kubectl argo rollouts promote vetcore-was -n vetcore-prod --full`

## 외부와의 약속

| 이 폴더 값 | 맞춰야 하는 곳 |
| --- | --- |
| Ingress `load-balancer-name: vetcore-aws-prod-pri-web-alb` | infra `modules/aws/edge` 가 이 이름으로 ALB 를 조회해 CloudFront VPC origin 을 붙임 |
| Ingress `security-groups: vetcore-aws-prod-pri-web-sg-alb` | infra edge 가 만든 SG 이름 (CloudFront → 443 만 허용) |
| Ingress `tls.hosts` | infra edge 서울 ACM 인증서 도메인 (LBC 가 자동 탐색) |
| `release: prometheus-agent` 라벨 | `platform/aws/prometheus-agent` 의 `podMonitorSelector` |
| VictoriaMetrics 주소 `victoria-metrics.monitoring.svc...:8428` | `platform/aws/victoria-metrics` 의 `fullnameOverride` |
| ServiceAccount `vetcore-prod/vetcore-db-backup` | infra `modules/aws/pod-identity` 연결 |
| Secrets Manager 키 `vetcore/prod/*` | infra ESO 정책 `eks_eso_secret_prefixes` |

## 확인

```bash
argocd app get vetcore-aws-prod                                   # Synced / Healthy
kubectl argo rollouts get rollout vetcore-was -n vetcore-prod     # Healthy, 이미지 태그
kubectl get scaledobject,hpa,pdb -n vetcore-prod
kubectl get externalsecret -n vetcore-prod                        # SecretSynced
kustomize build overlays/aws-prod | kubeconform -strict -summary  # CI 와 같은 검사
```

## 주의

- `kubectl edit/apply` 로 고치면 selfHeal 이 Git 값으로 되돌립니다. 바꿀 것은 PR 로 올립니다.
- replicas 는 Argo CD 가 비교하지 않습니다 (`ignoreDifferences`). KEDA 가 바꾼 값을 되돌리지 않기 위해서입니다.
- KEDA·Rollout 은 GKE 에 CRD 가 없어서 `base` 로 옮기면 안 됩니다.
- DR 전환 때 WAS 를 멈출 때는 `scaledobject-was.yaml` 에 `autoscaling.keda.sh/paused-replicas: "0"` 을 넣습니다.
