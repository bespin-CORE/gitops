# `overlays/gcp-prod`

- **담당:** DR
- **배포:** GKE 의 Argo CD Application `vetcore-gcp-prod` 가 자동 동기화
- **승인:** PR 1명 + **PR 본문에 DR 영향 분석 필수**. 장애 중에는 `incident` 라벨로 빠른 머지

GCP DR(Pilot Light)용입니다. 평소에는 **앱 파드 0개로 형상만 맞춰 두고**, DR 전환 때 replicas 를 올립니다.

## 만드는 것

| 파일 | 리소스 | 내용 |
| --- | --- | --- |
| `secretstore.yaml` | SecretStore `gcp-secretmanager` | GCP Secret Manager 연결 (ESO Workload Identity) |
| `externalsecret.yaml` | ExternalSecret ×2 | `vetcore-prod-db-app`, `vetcore-prod-mail` → `vetcore-db-app`, `vetcore-mail` (AWS 와 Secret 이름 같게) |
| `configmap-patch.yaml` | ConfigMap 패치 | 프로필 `gcp-prod`, 세션 `jdbc`(Cloud SQL), 만료 세션 정리 10분 간격, Hikari 20 / 벌크헤드 12, 스케줄러·메일 켬 |
| `service-neg-patch.yaml` | Service 패치 | web 에 독립형 NEG `vetcore-gcp-prod-pri-app-neg-web` (GCP LB 백엔드) |
| `serviceaccount-db-backup.yaml` | ServiceAccount | Workload Identity → `vetcore-prod-dr-dbbackup` GSA |
| `cronjob-pilotlight-check.yaml` | CronJob (주 1회) | 월요일 13:00 KST. 이미지 풀·시크릿 주입 확인 |
| `cronjob-db-failback-dump.yaml` | CronJob (`suspend: true`) | AWS 복귀 직전 Cloud SQL → GCS 덤프. 수동 1회 실행 |

## `kustomization.yaml` 이 하는 일

- **이미지:** Artifact Registry `asia-northeast3-docker.pkg.dev/<GCP_PROJECT_ID>/vetcore-gcp-prod-pri-cmn-ar/{web,was}:<newTag>` (저장소 이름은 infra naming `gcp_ar_repo`). AWS 장애 때 ECR 을 못 쓰므로 따로 둡니다. 프로젝트 ID 는 `configmap-project.yaml` + `replacements` 로 클러스터 안에서만 치환하고(aws-prod 와 같은 방식), `newTag` 는 app CI 자동 갱신 연동 전까지 AWS 승격 시 운영자가 `kustomization.yaml` 의 두 태그를 같은 SHA 로 수동 갱신합니다. Application 에 `kustomize.images` 를 넣지 않습니다(넣으면 Git `newTag` 가 무시됨).
- **replicas 0:** web·was 둘 다
- **Redis 참조 제거:** WAS `envFrom[3]`(`vetcore-redis`) 삭제

## AWS 와 다른 점

| 항목 | AWS | GCP |
| --- | --- | --- |
| 진입 | Ingress → 내부 ALB | 독립형 NEG (LB 는 Terraform 이 소유) |
| WAS 배포 | Rollout canary | Deployment (base 그대로) |
| 확장 | KEDA + Karpenter | GKE Cluster Autoscaler |
| 세션 | Valkey | Cloud SQL `SPRING_SESSION` 테이블 (`jdbc`). WAS 고정 없음 |
| 시크릿 키 | `vetcore/prod/...` | `vetcore-prod-...` (GCP 는 `/` 불가) |
| 이미지 태그 | CI 가 커밋 | 승격 때 **AWS 와 같은 SHA** 로 맞춤 |

## 세션 (`jdbc`)

- 세션을 Cloud SQL 에 두므로 어느 WAS 로 가도 로그인이 유지됩니다. 그래서 WAS Service 에 `ClientIP` 고정을 두지 않고, WAS 를 늘린 만큼 처리량이 늘어납니다. 메모리 세션 + `ClientIP` 고정 때는 WAS 가 보는 IP 가 WEB 파드 IP 라 WEB 하나가 WAS 하나에 30분 묶여, WAS 를 늘려도 처음 2개만 일했습니다(12/11 GCP 시험).
- **전제:** `SPRING_SESSION`, `SPRING_SESSION_ATTRIBUTES` 테이블이 RDS 에 있어야 DMS 가 Cloud SQL 로 복제합니다. 앱은 테이블을 만들지 않습니다(`spring.session.jdbc.initialize-schema=never`). 없으면 GCP 로그인 때 오류가 납니다. 정의는 app `src/main/resources/db/mysql/schema.sql`.
- 승격 전(복제본, 읽기 전용) WAS 가 먼저 뜨면 만료 세션 정리 DELETE 가 실패해 오류 로그가 남습니다. 사용자 트래픽 전이라 서비스 영향은 없습니다.
- AWS 는 Valkey 세션이라 AWS -> GCP, GCP -> AWS 전환 때 재로그인 1회는 그대로입니다. 페일백 덤프에서는 두 세션 테이블의 데이터를 빼고 구조만 넘깁니다(`--ignore-table` + `--no-data`).

## DR 전환 때 (요약)

RDS SG 차단 → DMS 지연 0 확인 → Cloud SQL 승격 → **GKE `kubectl scale`로 web·was `0 → 2` 기동** → LB 백엔드 NEG 전환 → 헬스체크 반전으로 트래픽 전환. 자세한 순서는 Notion DR 런북을 따릅니다. (`vetcore-gcp-prod` Application은 `Deployment` `/spec/replicas`를 `ignoreDifferences`로 제외해 자동 동기화를 켠 채 수동 확장을 유지합니다.)

## 확인

```bash
kustomize build overlays/gcp-prod | kubeconform -strict -summary
kubectl get cronjob -n vetcore-prod       # pilotlight-check 마지막 성공 시각
kubectl get externalsecret -n vetcore-prod
```

## 주의

- 자리표시자 `<GCP_PROJECT_ID>` 는 Git 에 그대로 둡니다 (공개 레포). 태그는 실제 값(`newTag`)을 커밋합니다.
- 주 1회 점검이 8일 넘게 성공하지 않으면 Cloud Monitoring 알람이 갑니다.
- `base/was/deployment.yaml` 의 `envFrom` 순서가 바뀌면 Redis 삭제 패치가 엉뚱한 항목을 지웁니다.
