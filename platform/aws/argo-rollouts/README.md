# `platform/aws/argo-rollouts`

- **담당:** CI/CD · EKS
- **설치:** `bootstrap-eks.sh` (Helm `argo/argo-rollouts` **2.43.12**, `argo-rollouts`)

WAS 를 canary 로 배포하는 컨트롤러입니다. 실제 배포 단계와 분석 조건은 `overlays/aws-prod/rollout-was.yaml`, `analysistemplate-was.yaml` 에 있습니다.

## 설정 (`values.yaml`)

| 항목 | 값 |
| --- | --- |
| 컨트롤러 | replicas 2, 시스템 노드, requests 100m / 128Mi |
| 대시보드 | 끔 (CLI 플러그인 사용) |

## 배포 흐름 (요약)

```
새 이미지 → 25% → 2분 → 5xx 분석 → 50% → 2분 → 5xx 분석 → 100%
                                    └ 5% 이상이면 Abort, 이전 버전 유지
```

분석은 VictoriaMetrics 에서 canary 파드(`rollouts_pod_template_hash`)의 5xx 비율을 봅니다.

## 자주 쓰는 명령 (관리 EC2)

```bash
kubectl argo rollouts get rollout vetcore-was -n vetcore-prod --watch
kubectl argo rollouts promote vetcore-was -n vetcore-prod          # 다음 단계로
kubectl argo rollouts promote vetcore-was -n vetcore-prod --full   # 바로 100%
kubectl argo rollouts abort   vetcore-was -n vetcore-prod          # 중단, stable 로
kubectl argo rollouts retry rollout vetcore-was -n vetcore-prod    # Abort 후 다시
```

`kubectl argo rollouts` 플러그인은 관리 EC2 설치 스크립트(infra `scripts/setup-mgmt-ec2.sh`)에 포함되어 있습니다. 없으면 `kubectl-argo-rollouts` 바이너리를 `/usr/local/bin` 에 설치합니다.

## 주의

- **트래픽이 없으면 분석이 Error** 입니다 (분모가 0이면 결과가 비어서). 한가할 때 배포하면 Degraded 가 될 수 있으니, 원인이 트래픽 부족인지 확인하고 `promote --full` 합니다.
- Degraded 상태에서도 기존 stable 파드는 계속 서비스합니다.
