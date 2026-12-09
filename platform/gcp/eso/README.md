# `platform/gcp/eso`

- **담당:** DR
- **설치:** GKE 에 Helm `external-secrets/external-secrets` 로 1회 설치 (`external-secrets`)
- **인증:** Workload Identity. KSA `external-secrets/external-secrets` → GSA `vetcore-prod-eso@<GCP_PROJECT_ID>.iam.gserviceaccount.com` (infra `modules/gcp/iam`)

GCP Secret Manager 값을 쿠버네티스 Secret 으로 옮겨 줍니다.

## 설정 (`values.yaml`)

- CRD 설치, SA 이름 `external-secrets` + Workload Identity 어노테이션
- 컨트롤러·webhook·certController 작은 requests·limits
- 컨트롤러·webhook·certController `nodeSelector`(`node-role: system`)·`tolerations`로 `np-system` 고정 배치

## AWS 와 다른 점

| 항목 | AWS | GCP |
| --- | --- | --- |
| 인증 | Pod Identity | Workload Identity (SA 어노테이션) |
| 스토어 | ClusterSecretStore `aws-secretsmanager` (`platform/aws/eso`) | SecretStore `gcp-secretmanager` (`overlays/gcp-prod/secretstore.yaml`, `vetcore-prod` 전용) |
| 시크릿 이름 | `vetcore/prod/db/app` | `vetcore-prod-db-app` (`/` 사용 불가) |
| 만드는 Secret | `vetcore-db-app`, `vetcore-mail`, `vetcore-redis` | `vetcore-db-app`, `vetcore-mail` (Redis 없음) |

Secret 이름을 AWS 와 같게 맞춰서 `base/was/deployment.yaml` 을 고치지 않고 양쪽에서 씁니다.

## 확인

```bash
kubectl get pods -n external-secrets
kubectl get secretstore,externalsecret -n vetcore-prod     # Valid / SecretSynced
```

## 주의

- `<GCP_PROJECT_ID>` 는 공개 레포라 자리표시자로 둡니다. 설치할 때 `--set` 으로 넣습니다.
- 주 1회 Pilot Light 점검 CronJob 이 이 시크릿 주입을 확인합니다. 실패하면 ESO 부터 봅니다.
