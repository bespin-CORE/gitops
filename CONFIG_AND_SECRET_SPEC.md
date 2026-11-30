# CONFIG_AND_SECRET_SPEC

ConfigMap · ExternalSecret · Secrets Manager 키 이름과 출처 명세 (SSOT). **비밀 값은 적지 않는다.**

## WAS ConfigMap (`vetcore-was-config`)

| 키 | 공통(base) | aws-prod | gcp-prod | 비고 |
| --- | --- | --- | --- | --- |
| SPRING_PROFILES_ACTIVE | | mysql | gcp-prod | |
| SPRING_SQL_INIT_MODE | never | (최초 1회 always) | never | |
| VETCORE_SESSION_MODE | | valkey (Valkey 전 jdbc) | (프로필 고정 memory) | |
| VETCORE_SCHEDULING_ENABLED | | true | true | 부하 테스트 시 false |
| VETCORE_MAIL_ENABLED | | true | true | 부하 테스트 시 false |
| VETCORE_MAIL_BASE_URL | https://bespin-core.cloud | | | |
| VETCORE_MAIL_DOMAIN | "" | | | |
| DB 접속 주소 | | RDS 엔드포인트 | Cloud SQL 사설 IP | |

## Secret (ESO 결과 이름은 양쪽 동일)

| K8s Secret | AWS Secrets Manager | GCP Secret Manager | 사용처 |
| --- | --- | --- | --- |
| vetcore-db-app | vetcore/prod/db/app | vetcore-prod-db-app | WAS |
| vetcore-mail | vetcore/prod/mail | vetcore-prod-mail | WAS |
| vetcore-redis | vetcore/prod/redis | (없음) | WAS (Valkey) |
| vetcore-db-exporter | vetcore/prod/db/exporter | (없음) | mysqld-exporter (.my.cnf) |
| vetcore-grafana-admin | vetcore/prod/grafana | (없음) | Grafana admin |
