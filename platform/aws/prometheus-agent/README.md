# `platform/aws/prometheus-agent`

- **담당:** 모니터링
- **설치:** `bootstrap-monitoring.sh` 3단계 (Helm `prometheus-community/kube-prometheus-stack` **94.4.1**, 릴리스 `prometheus-agent`, `monitoring`). `values.yaml` 뒤에 `rollout-alerting-values.yaml`을 항상 함께 넘깁니다.

지표 **수집기**입니다. 저장은 하지 않고(Agent 모드) 모은 지표를 VictoriaMetrics 로 보냅니다. PodMonitor·ServiceMonitor CRD 도 이 차트가 설치합니다.

## 켜고 끈 것 (`values.yaml`)

| 컴포넌트 | 상태 | 배치 |
| --- | --- | --- |
| Prometheus (`agentMode: true`) | 켬 → `remote_write` VictoriaMetrics | 시스템 노드 |
| Prometheus Operator | 켬 (PodMonitor·ServiceMonitor 처리) | 시스템 노드 |
| kube-state-metrics | 켬 (파드·디플로이먼트·노드 상태 + `rollout-alerting-values.yaml`의 Argo Rollouts 상태 `vetcore_rollout_*`) | 시스템 노드 |
| node-exporter | 켬 (노드 CPU·메모리·디스크) | **모든 노드** (`tolerations: Exists`) |
| Grafana | 끔 (`platform/aws/grafana` 로 따로 설치) | |
| Alertmanager | 끔 | |

## 무엇을 수집하나

`release: prometheus-agent` 라벨이 붙은 PodMonitor·ServiceMonitor 만 수집합니다.

| 대상 | 정의 | 엔드포인트 |
| --- | --- | --- |
| WAS | `overlays/aws-prod/podmonitor-was.yaml` | `:8081/actuator/prometheus` |
| WEB (Nginx exporter) | `overlays/aws-prod/podmonitor-web.yaml` | `:9113/metrics` |
| mysqld-exporter | `platform/aws/mysqld-exporter` (ServiceMonitor) | |
| kube-state-metrics, node-exporter | 차트 기본 | |

## 확인

```bash
kubectl get prometheusagent,podmonitor,servicemonitor -A
kubectl get svc -n monitoring | grep prometheus        # Agent 서비스 이름 확인
kubectl -n monitoring port-forward svc/<위 서비스> 9090:9090
# 브라우저 localhost:9090/targets 에서 down 대상 확인
```

## 주의

- PodMonitor 에 `release: prometheus-agent` 라벨이 없으면 **조용히 수집되지 않습니다.** 릴리스 이름을 바꾸면 모든 PodMonitor 라벨도 바꿔야 합니다.
- WAS 8081 은 NetworkPolicy 로 이 파드(`app.kubernetes.io/name: prometheus-agent` 또는 `prometheus`)만 허용합니다. 라벨이 바뀌면 WAS 수집이 막힙니다.
- `rollout-alerting-values.yaml`을 빼고 Helm을 실행하면 `vetcore_rollout_*` 지표가 사라져 Grafana의 WAS Rollout 알림(#8)이 No Data가 됩니다.
- 메모리 limit 512Mi 에서 OOMKilled 가 반복되어 1Gi(request 512Mi)로 올렸습니다 (2026-12-11). 파드가 한꺼번에 교체되는 부하 시험·배포 때 시계열이 늘고, 재시작 시 WAL 재생 메모리가 더해집니다. 이 파드가 죽으면 앱 지표가 끊기고, nginx 지표를 쓰는 WEB KEDA 가 fallback(`currentReplicasIfHigher`)으로 현재 대수에 고정됩니다.
- 이 차트가 PodMonitor CRD 를 설치하므로, 이 설치 전에는 `overlays/aws-prod` 를 등록할 수 없습니다 (`bootstrap-eks.sh` 가 확인).
