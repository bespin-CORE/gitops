# `platform/aws/grafana`

- **담당:** 모니터링
- **설치:** `bootstrap-monitoring.sh` 4단계 (ExternalSecret → 대시보드 ConfigMap → Helm `grafana/grafana` **10.5.15** → Ingress, `monitoring`)
- **인증:** Pod Identity `monitoring/kube-prometheus-stack-grafana` → `vetcore-aws-prod-sec-app-iam-monitoring` (CloudWatch 읽기)
- **접속:** `https://grafana.ops.bespin-core.cloud` (관리 EC2 / SSM 포트 포워딩으로만)

## 만드는 것

| 파일 | 내용 |
| --- | --- |
| `values.yaml` | 데이터소스 2개, 대시보드 sidecar, 관리자 계정 Secret 참조, 가입 금지, 시스템 노드, memory limit 512Mi |
| `externalsecret.yaml` | `vetcore/prod/grafana` → Secret `vetcore-grafana-admin` (`admin-user`, `admin-password`) |
| `ingress.yaml` | 운영 전용 내부 ALB `vetcore-aws-prod-pri-cmn-alb-ops` (group `vetcore-ops`, order 100). Argo CD 와 같은 ALB |
| `dashboards/*.yaml` | 대시보드 ConfigMap 6개 (라벨 `grafana_dashboard: "1"`) |

## 데이터소스

| 이름 | 종류 | 대상 |
| --- | --- | --- |
| VictoriaMetrics (기본) | prometheus | `victoria-metrics.monitoring.svc...:8428` |
| CloudWatch | cloudwatch | 서울 기본. Pod Identity 권한은 서울 + us-east-1 (CloudFront·WAF·Route 53 지표) |

## 대시보드

| 파일 | 제목 | 내용 |
| --- | --- | --- |
| `vetcore-overview-dashboard.yaml` | VetCore AWS 운영 종합 | 노드·파드, WEB, WAS(Rollout ReplicaSet 포함), RDS |
| `vetcore-apm-dashboard.yaml` | VetCore Spring Boot APM 상세 | HTTP·히트맵·Apdex·P95/P99·JPA·HikariCP·JVM·CloudWatch 로그 |
| `vetcore-topology-dashboard.yaml` | VetCore 실시간 서비스 토폴로지 | CloudFront → ALB → WEB → WAS → RDS 흐름 |
| `vetcore-k6-loadtest-dashboard.yaml` | VetCore EKS k6 부하테스트 모니터링 | k6 RPS·지연·에러·예약 결과 및 WAS/RDS 상관관계 |
| `vetcore-perf-aws-edge-data-dashboard.yaml` | VetCore AWS 인프라 · Edge & Data | CloudFront·ALB·RDS·Valkey 성능 지표 |
| `vetcore-perf-eks-was-dashboard.yaml` | VetCore 성능테스트 · EKS & WAS | EKS 노드·파드·WAS JVM·HikariCP 상세 |

새 대시보드는 같은 형식의 ConfigMap 을 `dashboards/` 에 추가하면 sidecar 가 자동으로 불러옵니다 (`monitoring` 네임스페이스만 봄).

## 확인

```bash
kubectl get pod,ingress -n monitoring -l app.kubernetes.io/name=grafana
kubectl get externalsecret vetcore-grafana-admin -n monitoring
kubectl -n monitoring port-forward svc/grafana 3000:80     # Ingress 가 안 될 때
```

## 주의

- ServiceAccount 이름 `kube-prometheus-stack-grafana` 는 infra Pod Identity 변수 `eks_monitoring_service_account` 와 같아야 합니다. 바꾸면 CloudWatch 데이터소스가 권한 없이 동작합니다.
- 메모리 256Mi 에서 OOMKilled 가 나서 512Mi 로 올렸습니다 (2026-11-30).
- 대시보드는 Git 이 원본입니다. 화면에서 고친 내용은 재설치하면 사라지므로 JSON 을 내보내 ConfigMap 에 반영합니다.
