# `platform/aws/lbc`

- **담당:** EKS
- **설치:** `bootstrap-eks.sh` (Helm `eks/aws-load-balancer-controller` **3.7.0**, `kube-system`). Argo CD 가 관리하지 않음
- **인증:** Pod Identity `kube-system/aws-load-balancer-controller` → `vetcore-aws-prod-sec-app-iam-lbc`

Ingress 를 보고 **내부 ALB·대상 그룹을 만들고 지우는** 컨트롤러입니다.

## 설정 (`values.yaml`)

| 항목 | 값 | 이유 |
| --- | --- | --- |
| `clusterName` | `vetcore-aws-prod-pri-app-eks` | |
| `vpcId` | `<VPC_ID>` | 공개 레포라 자리표시자. 스크립트가 `aws eks describe-cluster` 로 찾아 `--set vpcId=` 로 넣음 |
| `replicaCount` | 2 | 하나가 죽어도 ALB 관리 유지 |
| 배치 | `node-role=system` + toleration | 시스템 노드에만 |
| `defaultTags` | 공통 태그 11개 (`tier: web`, `part: k8s`) | LBC 가 만드는 ALB·대상 그룹에도 태그가 붙게 |

## 이 컨트롤러가 만드는 ALB

| Ingress | ALB 이름 | group | SG | 용도 |
| --- | --- | --- | --- | --- |
| `overlays/aws-prod/ingress.yaml` | `vetcore-aws-prod-pri-web-alb` | `vetcore` | `...-pri-web-sg-alb` | 서비스 (CloudFront VPC origin 뒤) |
| `platform/aws/argocd/ingress.yaml`, `grafana/ingress.yaml` | `vetcore-aws-prod-pri-cmn-alb-ops` | `vetcore-ops` | `...-pri-cmn-sg-alb-ops` | 운영 도구 (관리 EC2 에서만) |

SG 는 infra `modules/aws/edge` 가 만들고, Ingress 에는 **SG 이름**만 적습니다. 인증서는 `spec.tls.hosts` 로 ACM 에서 자동으로 찾습니다 (ARN 을 적지 않음).

## 확인

```bash
kubectl get deploy -n kube-system aws-load-balancer-controller
kubectl get ingress -A                                     # ADDRESS 에 ALB 주소
kubectl logs -n kube-system deploy/aws-load-balancer-controller --since=30m | grep -iE 'error|denied'
```

## 주의

- ALB 이름은 infra edge 가 `data "aws_lb"` 로 조회합니다. **Ingress 의 `load-balancer-name` 을 바꾸면 CloudFront 연결이 깨집니다.**
- 클러스터를 지울 때는 Ingress 를 먼저 지워 LBC 가 ALB 를 정리하게 합니다. 안 그러면 ALB 가 남아 VPC 삭제가 막힙니다.
- Pod Identity 정책은 AWS 공식 정책 원본입니다. 권한 오류가 나면 infra `modules/aws/pod-identity/policies/lbc.json` 을 확인합니다.
