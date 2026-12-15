# VetCore ConfigMap · ExternalSecret · Secrets Manager 키 통합 명세서

> **문서 목적**: `petclinic/app` (`application*.properties`), `petclinic/gitops` (`ConfigMap`, `ExternalSecret`), AWS/GCP Secrets Manager 사이에 흩어져 있던 **비민감 환경설정(ConfigMap)과 민감 자격증명(Secret)의 키 이름·기본값·주입 경로를 단일 표(SSOT)로 정리**한 문서입니다.

---

## 1. ConfigMap (`vetcore-was-config`) 키 명세표

`petclinic/gitops/base/was/configmap.yaml`이 기본값을 정의하고, GCP DR 환경은 `overlays/gcp-prod/configmap-patch.yaml`로 일부 키만 덮어씁니다.

### 1.1 현재 `ConfigMap`에 등록된 키

| 환경변수 키 | AWS (`base`) 현재값 | GCP DR (`configmap-patch`) | 앱 내 참조 위치 / 용도 |
| :--- | :--- | :--- | :--- |
| `SPRING_PROFILES_ACTIVE` | `"mysql"` | `"gcp-prod"` | Spring Boot 활성 프로필 (`application-mysql.properties` vs `application-gcp-prod.properties`) |
| `SPRING_SQL_INIT_MODE` | `"never"` | `"never"` | 앱 기동 시 `schema.sql`/`data.sql` 자동 실행 차단 (데이터 파트 수동/관리 스키마 전용) |
| `MANAGEMENT_SERVER_PORT` | `"8081"` | *(기본 8081)* | Actuator 관리 포트 분리 (`/actuator/health/*`, `/actuator/prometheus`) |
| `VETCORE_SESSION_MODE` | `"valkey"` | `"jdbc"` | 세션 저장소 모드 (`valkey` AWS 운영 / `jdbc` GCP DR / `memory` 로컬) |
| `SPRING_SESSION_JDBC_CLEANUP_CRON` | *(미사용)* | `"0 */10 * * * *"` | `jdbc` 세션 만료 정리 주기 (기본 1분 → 10분) |
| `VETCORE_MAIL_ENABLED` | `"true"` | `"true"` | 예약·취소·인증 Gmail SMTP 발송 활성 여부 (평시·DR `true`, 부하 테스트 시에만 `false`) |
| `VETCORE_MAIL_BASE_URL` | `"https://bespin-core.cloud"` | *(상속)* | 메일 본문 내 서비스 링크 기본 URL |
| `VETCORE_MAIL_DOMAIN` | `""` | *(상속)* | 선택적 메일 도메인 제한 |
| `VETCORE_SCHEDULING_ENABLED` | *(미지정 ➔ 기본 true)* | `"true"` | Outbox 메일·리마인드 `@Scheduled` 작업 활성 여부 (평시 `replicas: 0`, 승격 후 `PENDING` 인계 발송) |
| `TZ` | `"Asia/Seoul"` | *(상속)* | 컨테이너 OS 타임존 (예약 오픈 시각 KST 정합성) |
| `JAVA_TOOL_OPTIONS` | `"-Duser.timezone=Asia/Seoul"` | *(상속)* | JVM 전역 옵션 (`-XX:+ExitOnOutOfMemoryError` 등 재빌드 없는 JVM 튜닝 시 확장 가능) |

### 1.2 앱에 환경변수가 열려 있으나 `ConfigMap` 미등록 상태인 튜닝 키 (선택 오버라이드)

아래 키들은 `application.properties` 및 `application-{mysql,gcp-prod}.properties`에 `${ENV:기본값}` 형태로 이미 열려 있으므로, 이미지 재빌드 없이 `ConfigMap`에 추가하는 것만으로 런타임 튜닝이 가능합니다.

| 환경변수 키 | 앱 내 기본값 | 용도 및 조정 시점 |
| :--- | :--- | :--- |
| `HIKARI_MAX_POOL_SIZE` | `10` (aws-prod `20`) | 파드당 HikariCP 최대 커넥션 수. aws-prod는 k6 2차 실측으로 `20`(`overlays/aws-prod/kustomization.yaml` 패치, 평시 최대 10 x 20 = 200, 카나리 25% 서지 최대 13 x 20 = 260 <= RDS `max_connections` 633). gcp-prod도 `20`(`overlays/gcp-prod/configmap-patch.yaml`, 벌크헤드 `12`). Cloud SQL `max_connections` 4030(12/15 Cloud Monitoring), WAS 약 5 x 20 = 100 |
| `VETCORE_RESERVATION_MAX_CONCURRENT` | `12` | 파드당 예약·취소·변경 동시 실행 벌크헤드 상한. **`ReservationBulkhead`가 포함된 `app` 릴리스 배포 후부터** aws-prod 풀 `20` 중 조회용 커넥션 8개 보호 및 초과 시 `HTTP 429`가 동작함 (`0`이면 비활성화, 해당 `app` 릴리스 배포 전까지는 미적용) |
| `HIKARI_MIN_IDLE` | `10` | 파드당 최소 유휴 커넥션 수 (고정 풀 유지) |
| `HIKARI_CONNECTION_TIMEOUT` | `3000` | 커넥션 획득 대기 상한(ms). 3초 빠른 실패로 Tomcat 스레드 고갈 방지 |
| `HIKARI_VALIDATION_TIMEOUT` | `2000` | 커넥션 유효성 검증 타임아웃(ms, `connection-timeout` 미만 유지) |
| `HIKARI_MAX_LIFETIME` | `1800000` | 커넥션 최대 수명(30분, ms) |
| `HIKARI_KEEPALIVE_TIME` | `300000` | 유휴 커넥션 주기적 ping 간격(5분, ms) |
| `HIKARI_LEAK_DETECTION_THRESHOLD` | `60000` | 커넥션 60초 이상 점유 시 경고 로그 출력(ms) |
| `PETCLINIC_STAFF_USERNAME` / `PETCLINIC_STAFF_PASSWORD` | `""` | 최초 부팅 시 관리자 계정 자동 생성용 (운영 주입 시 `ConfigMap` 대신 **`Secret` 사용 필수**) |

---

## 2. ExternalSecret · 클라우드 Secrets Manager JSON 키 명세표

`base/was/deployment.yaml`은 클라우드와 무관하게 K8s `Secret` 이름(`vetcore-db-app`, `vetcore-mail`)을 `envFrom.secretRef`로 참조합니다. AWS는 `platform/aws/eso/clustersecretstore.yaml`의 `ClusterSecretStore`(`aws-secretsmanager`)를, GCP는 `overlays/gcp-prod/secretstore.yaml`의 `SecretStore`(`gcp-secretmanager`)를 참조해 외부 저장소 경로(`/` vs `-`)만 다르게 매핑합니다.

| 용도 | AWS Secrets Manager 이름 | GCP Secret Manager 이름 | K8s `Secret` (`target.name`) | 저장소 내부 JSON 필수 키 (Key-Value) |
| :--- | :--- | :--- | :--- | :--- |
| **앱 DB 접속** | `vetcore/prod/db/app` | `vetcore-prod-db-app` | `vetcore-db-app` | `MYSQL_URL`, `MYSQL_USER`, `MYSQL_PASS` |
| **Gmail SMTP 메일** | `vetcore/prod/mail` | `vetcore-prod-mail` | `vetcore-mail` *(현재 `optional: true`)* | `MAIL_USERNAME`, `MAIL_PASSWORD` |
| **ElastiCache Valkey** | `vetcore/prod/redis` | *(미사용 — `jdbc` 모드)* | `vetcore-redis` | `VALKEY_HOST`, `VALKEY_PORT`, `VALKEY_PASSWORD`, `VALKEY_SSL_ENABLED` *(AWS `mysql` 프로필 기본 `true`)*, `VALKEY_TIMEOUT` *(선택, 기본 `2s`)* |
| **DB Exporter 읽기** | `vetcore/prod/db/exporter` | *(미사용)* | `vetcore-db-exporter` | `host`, `port`, `username`, `password` (ESO 템플릿으로 `.my.cnf` 생성·마운트, `v0.15+` 대응) |
| **Grafana 관리자** | `vetcore/prod/grafana` | *(미사용)* | `vetcore-grafana-admin` | `admin-user`, `admin-password` (`GF_USERS_ALLOW_SIGN_UP=false`, 개인 `Viewer` 계정 분리) |
| **Grafana 알림 Slack 웹훅** | `vetcore/prod/grafana` *(관리자 계정과 같은 시크릿)* | *(미사용)* | `vetcore-grafana-cloudfront-slack` | `slack-critical-webhook-url`, `slack-warning-webhook-url` (하나라도 없으면 `bootstrap-monitoring.sh`가 Grafana 설치 전에 중단) |
| **백업 덤프 계정** | *(미사용 — RDS 덤프는 `vetcore/prod/db/repl`로 통합)* | `vetcore-prod-db-dump` | `vetcore-db-dump` | `mysqldump` 전용 계정 (`④` 파트 스펙) |
| **DMS 복제·최종 덤프 계정** | `vetcore/prod/db/repl` | *(DMS 연결 프로필 직접)* | *(K8s 주입 불필요)* | RDS Binlog 복제 + 전환 후 RDS 최종 덤프 공용 계정 (`④` 파트 스펙) |

* **Secret Rotation 주의**: `vetcore-was`는 `envFrom`으로 환경변수를 프로세스 기동 시 복사하므로, 클라우드 Secrets Manager 값 변경 후 ESO(`refreshInterval: 1h`)가 K8s `Secret`을 갱신하더라도 **실행 중인 파드에는 즉시 반영되지 않습니다.** 비밀번호 교체 시에는 AWS(`Rollout`)에서 `kubectl argo rollouts restart vetcore-was -n vetcore-prod`(또는 Argo CD Restart 액션), GCP(`Deployment`)에서는 `kubectl rollout restart deployment/vetcore-was -n vetcore-prod`가 필요합니다. *(DR 절차 확정 시 추후 보완 가능)*

---

## 3. 향후 ConfigMap 분리 개선 후보 (`nginx.conf`)

* 현재 `petclinic/app/docker/web/nginx.conf`는 `petclinic/app/docker/web/Dockerfile`의 `COPY`로 이미지 내부에 구워져 있어 `proxy_read_timeout`, `upstream keepalive`, `limit_req(429)` 조정 시 웹 이미지 재빌드가 필요합니다.
* 향후 `gitops/base/web/`에 `ConfigMap`(또는 Kustomize `configMapGenerator`)으로 분리해 `/etc/nginx/conf.d/default.conf`로 마운트하면 GitOps PR만으로 Nginx 튜닝이 가능해집니다. (단, `app`↔`gitops` 레포 간 Nginx 설정 책임 경계와 `ConfigMap` 변경 시 롤링 재시작 트리거 방식을 함께 맞춰야 합니다.)
