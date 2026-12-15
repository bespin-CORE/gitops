# `base`

- **담당:** EKS · CI/CD
- **쓰는 곳:** `overlays/aws-prod`, `overlays/gcp-prod` 가 `../../base` 로 가져다 씀 (직접 배포하지 않음)

AWS 와 GCP 가 **똑같이 쓰는 앱 최소 구성**만 둡니다. 클라우드마다 다른 것(Ingress, Rollout, KEDA, ExternalSecret, NEG 등)은 전부 오버레이로 보냅니다.

## 만드는 것

| 파일 | 리소스 | 내용 |
| --- | --- | --- |
| `namespace.yaml` | Namespace `vetcore-prod` | 앱 네임스페이스 |
| `web/deployment.yaml` | Deployment `vetcore-web` | Nginx :80, replicas 2, `/healthz` 프로브, preStop 15초 |
| `web/service.yaml` | Service `vetcore-web` | ClusterIP 80 → 80 |
| `was/deployment.yaml` | Deployment `vetcore-was` | Spring Boot :8080(업무) · :8081(Actuator), replicas 2, startup·readiness·liveness 프로브, preStop 15초 |
| `was/service.yaml` | Service `vetcore-was` | ClusterIP 8080 만 (8081 은 열지 않음) |
| `was/configmap.yaml` | ConfigMap `vetcore-was-config` | Spring 프로필·세션 모드·메일·타임존 |

## WAS 설정 (`was/configmap.yaml`)

| 키 | 값 | 뜻 |
| --- | --- | --- |
| `SPRING_PROFILES_ACTIVE` | `mysql` | AWS 기본. GCP 는 오버레이에서 `gcp-prod` 로 덮어씀 |
| `SPRING_SQL_INIT_MODE` | `never` | 스키마 초기화 안 함 (최초 1회만 `always` 로 패치) |
| `MANAGEMENT_SERVER_PORT` | `8081` | Actuator 를 업무 포트와 분리 |
| `VETCORE_SESSION_MODE` | `valkey` | 세션을 ElastiCache(Valkey)에 저장. GCP 는 `jdbc`(Cloud SQL) |
| `VETCORE_MAIL_ENABLED` / `VETCORE_MAIL_BASE_URL` | `true` / `https://bespin-core.cloud` | 메일 발송과 메일 속 링크 주소 |
| `TZ`, `JAVA_TOOL_OPTIONS` | `Asia/Seoul` | 시간대 |

## WAS 가 읽는 시크릿

`envFrom` 으로 아래 Secret 을 읽습니다. Secret 은 오버레이의 ExternalSecret 이 만듭니다.

| Secret | 필수 | 만드는 곳 |
| --- | --- | --- |
| `vetcore-db-app` | 필수 | AWS: Secrets Manager `vetcore/prod/db/app` / GCP: `vetcore-prod-db-app` |
| `vetcore-mail` | 선택 | AWS: `vetcore/prod/mail` / GCP: `vetcore-prod-mail` |
| `vetcore-redis` | 선택 | AWS: `vetcore/prod/redis` / GCP 는 오버레이에서 참조를 지움 |

키 이름은 루트 `CONFIG_AND_SECRET_SPEC.md` 를 따릅니다.

## 공통 배치 규칙

- **AZ 분산:** `topologySpreadConstraints` (zone, `maxSkew: 1`). base 는 `ScheduleAnyway`, aws-prod 는 `DoNotSchedule` 로 강제합니다 (GKE 는 단일 존이라 base 값 유지).
- **무중단 교체:** `maxSurge: 1`, `maxUnavailable: 0`, `preStop sleep 15` + `terminationGracePeriodSeconds: 35`. ALB 대상 해제(25초)보다 파드가 늦게 내려가도록 맞춘 값입니다.
- **이미지:** `vetcore/web:latest`, `vetcore/was:latest` 는 **자리표시자**입니다. 실제 레지스트리와 SHA 태그는 오버레이 `images:` 가 덮어씁니다.

## 주의

- `was/deployment.yaml` 을 고치면 **GKE 에도 바로 반영**됩니다. AWS 만 바꿀 것은 `overlays/aws-prod` 에 패치로 넣습니다.
- aws-prod 에서는 이 Deployment 가 Rollout 의 템플릿(`workloadRef`)으로만 쓰이고 replicas 는 0 입니다. 실제 WAS 파드는 Rollout 이 띄웁니다.
- `envFrom` 순서를 바꾸면 gcp-prod 의 `envFrom/3` 삭제 패치가 다른 항목을 지웁니다. 순서를 바꿀 때 gcp-prod 패치도 같이 고칩니다.
