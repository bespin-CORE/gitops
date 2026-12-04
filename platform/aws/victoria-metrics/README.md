# `platform/aws/victoria-metrics`

- **담당:** 모니터링
- **설치:** `bootstrap-monitoring.sh` 1~2단계 (StorageClass → Helm `vm/victoria-metrics-single` **0.52.0**, `monitoring`)
- **주소:** `http://victoria-metrics.monitoring.svc.cluster.local:8428`

지표 저장소입니다. Prometheus Agent 가 모은 지표를 받아(`remote_write`) 보관하고, Grafana·KEDA·Argo Rollouts 가 PromQL 로 읽습니다.

## 만드는 것

| 파일 | 내용 |
| --- | --- |
| `storageclass-gp3.yaml` | StorageClass `gp3` (EBS CSI, 암호화, 확장 가능, `WaitForFirstConsumer`) |
| `values.yaml` | 단일 서버, 보관 7일, PVC gp3 10Gi, 시스템 노드, requests 250m / 768Mi |

## 이 주소를 쓰는 곳

| 쓰는 곳 | 용도 |
| --- | --- |
| `platform/aws/prometheus-agent` | `/api/v1/write` 로 지표 저장 |
| `platform/aws/grafana` | 기본 데이터소스 |
| `overlays/aws-prod/scaledobject-web.yaml` | KEDA WEB 요청 수 트리거 |
| `overlays/aws-prod/analysistemplate-was.yaml` | canary 5xx 분석 |

`fullnameOverride: victoria-metrics` 로 서비스 이름을 고정해 두었습니다. **바꾸면 위 네 곳이 모두 끊깁니다.**

## 확인

```bash
kubectl get pod,pvc -n monitoring -l app.kubernetes.io/name=victoria-metrics-single
kubectl -n monitoring port-forward svc/victoria-metrics 8428:8428
curl -s 'localhost:8428/api/v1/query?query=up' | head
```

## 주의

- **PVC(EBS)는 AZ 에 묶여 있습니다.** 파드는 PVC 와 같은 AZ 의 시스템 노드에만 뜰 수 있습니다. 그 노드에 CPU 여유가 없으면 Pending 이 됩니다.
- 시스템 노드 CPU request 가 꽉 차서 Pending 이 난 적이 있습니다 (2026-12-03). 그때 `kubectl patch` 로 CPU request 를 100m 으로 낮췄는데, **이 `values.yaml` 은 아직 250m** 입니다. Helm 을 다시 설치하면 250m 으로 돌아가므로 값을 정해 반영해야 합니다.
- 단일 서버라 이 파드가 죽으면 지표 수집·KEDA WEB·canary 분석이 같이 멈춥니다. 이 파드 자체는 클러스터 밖(CloudWatch)에서 감시하는 것이 좋습니다.
