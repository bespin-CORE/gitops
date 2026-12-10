# `platform/aws/keda`

- **담당:** EKS · 모니터링(지표 쿼리)
- **설치:** `bootstrap-eks.sh` (Helm `kedacore/keda` **2.21.1**, `keda`)

파드 수를 자동으로 늘리고 줄이는 컨트롤러입니다. 실제 기준은 `overlays/aws-prod/scaledobject-{was,web}.yaml` 에 있습니다. 파드가 늘어 자리가 없으면 Karpenter 가 노드를 추가합니다.

## 설정 (`values.yaml`)

operator · metricsServer · webhooks 각 1개, 전부 시스템 노드. 차트가 최상위 `resources.<컴포넌트>` 를 읽어서 resources 를 그 형태로 적었습니다.

## 스케일 기준 (overlays/aws-prod)

| 대상 | 트리거 | 파드 수 | 늘리기 / 줄이기 |
| --- | --- | --- | --- |
| Rollout `vetcore-was` | CPU 60% | 2 ~ 10 | 60초 안정화 후 분당 +2 / 300초 안정화 |
| Deployment `vetcore-web` | Nginx 요청 수 200 rps/파드 (VictoriaMetrics) | 2 ~ 6 | 30초 후 분당 +2 / 300초 후 분당 −1 |

- WEB 은 지표가 일부 빠지면 0으로 보지 않고 **에러로 처리해 현재 개수를 유지**합니다 (`fallback`: `replicas: 2` + `currentReplicasIfHigher`). 지표 누락 때문에 줄어드는 사고를 막습니다. 폴백이 파드를 늘리지 않게 해(12/10, 3 → 2) 새 파드 기동 중 가드가 다시 실패해 3개로 고정되는 연쇄를 막습니다.
- WAS 상한 10은 RDS 연결 수(파드당 HikariCP 10)를 고려한 값입니다. 부하 테스트 후 확정합니다.

## 확인

```bash
kubectl get scaledobject -n vetcore-prod        # READY True, ACTIVE
kubectl get hpa -n vetcore-prod                 # KEDA 가 만든 HPA, 현재/목표 값
kubectl describe scaledobject vetcore-web-scaler -n vetcore-prod
```

## 잠시 멈추기

```bash
# 멈춤 (현재 파드 수 유지)
kubectl annotate scaledobject vetcore-was-scaler -n vetcore-prod autoscaling.keda.sh/paused=true
# 0으로 멈춤 (DR 전환 때)
kubectl annotate scaledobject vetcore-was-scaler -n vetcore-prod autoscaling.keda.sh/paused-replicas="0"
# 해제
kubectl annotate scaledobject vetcore-was-scaler -n vetcore-prod autoscaling.keda.sh/paused- autoscaling.keda.sh/paused-replicas-
```

Argo CD 가 selfHeal 로 주석을 지울 수 있으니, 오래 멈출 때는 Git 에 넣습니다.

## 주의

- VictoriaMetrics 가 죽으면 WEB 트리거가 에러가 되어 fallback(현재 개수 유지, 최소 2개)으로 고정됩니다.
- KEDA CRD 는 GKE 에 없습니다. ScaledObject 를 `base` 에 두면 안 됩니다.
