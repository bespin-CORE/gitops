# `platform/aws/mysqld-exporter`

- **담당:** 모니터링
- **설치:** `bootstrap-monitoring.sh` 5단계 (ExternalSecret → Helm `prometheus-community/prometheus-mysql-exporter` **2.17.1**, `monitoring`)

RDS MySQL 지표(연결 수, 쿼리, InnoDB 등)를 Prometheus 형식으로 내보냅니다.

## 만드는 것

| 파일 | 내용 |
| --- | --- |
| `externalsecret.yaml` | `vetcore/prod/db/exporter` (`host`, `port`, `username`, `password`) → Secret `vetcore-db-exporter` 의 `.my.cnf` 파일로 변환 |
| `values.yaml` | 위 Secret 을 `.my.cnf` 로 마운트, ServiceMonitor 켬(`release: prometheus-agent`), 시스템 노드 |

## 왜 `.my.cnf` 인가

mysqld_exporter v0.15 부터 `DATA_SOURCE_NAME` 환경 변수를 지원하지 않습니다. 그래서 ESO 템플릿으로 접속 정보를 파일 형태로 만들어 마운트합니다. Secret 이 없으면 기본값(localhost)으로 붙지 않고 **기동에 실패**해서 원인을 바로 알 수 있게 했습니다.

## DB 계정

앱 계정(`vetcore_app`)을 쓰지 않고 **읽기 전용 계정**을 따로 씁니다. 필요한 권한은 `PROCESS`, `REPLICATION CLIENT`, `SELECT ON performance_schema.*` 입니다. 계정은 DB 담당이 만들고 Secrets Manager 에 넣습니다.

## 확인

```bash
kubectl get pod,servicemonitor -n monitoring -l app.kubernetes.io/name=prometheus-mysql-exporter
kubectl get externalsecret vetcore-db-exporter -n monitoring
# Grafana 에서
mysql_up                                   # 1 이면 정상
mysql_global_status_threads_connected      # 현재 연결 수 (최대 약 130 기준)
```

## 주의

- `mysql_up` 이 0이면 exporter 는 떠 있어도 DB 에 못 붙은 것입니다. 계정·비밀번호·RDS SG 를 확인합니다.
- TLS 는 `skip-verify` 입니다 (RDS 인증서 검증 생략).
