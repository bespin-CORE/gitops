# `platform/aws/argocd`

- **담당:** EKS · CI/CD
- **설치:** `bootstrap-eks.sh` (Helm `argo/argo-cd` **10.20.2**, `argocd`) → 이어서 `ingress.yaml` 적용
- **접속:** `https://argocd.ops.bespin-core.cloud` (관리 EC2 / SSM 포트 포워딩으로만)

EKS 의 Argo CD 입니다. 지금은 앱 Application `vetcore-aws-prod` 하나만 관리합니다 (`argocd/README.md`).

## 만드는 것

| 파일 | 내용 |
| --- | --- |
| `values.yaml` | 모든 컴포넌트 `global` 로 시스템 노드 배치, dex·notifications 끔, `server.insecure: true`, URL `https://argocd.ops.bespin-core.cloud`, 컴포넌트별 requests·limits |
| `ingress.yaml` | 운영 전용 내부 ALB `vetcore-aws-prod-pri-cmn-alb-ops` (group `vetcore-ops`, order 200). HTTPS 443 → `argocd-server:80` |

## 왜 `server.insecure: true` 인가

TLS 는 ALB 가 끝냅니다 (ACM `*.ops.bespin-core.cloud`). ALB → argocd-server 는 VPC 안 HTTP 입니다. 이걸 끄면 ALB 와 서버가 둘 다 TLS 를 하려다 리다이렉트가 반복됩니다.

## 외부와의 약속

| 값 | 맞춰야 하는 곳 |
| --- | --- |
| SG `vetcore-aws-prod-pri-cmn-sg-alb-ops` | infra `modules/aws/edge` (`ops.tf`) |
| `argocd.ops.bespin-core.cloud` | infra edge 의 PHZ `ops.bespin-core.cloud` 레코드 + ACM `*.ops` |
| ALB 이름 | Grafana Ingress 와 같은 ALB 공유 (group `vetcore-ops`) |

## 확인

```bash
kubectl get pods -n argocd
kubectl get ingress -n argocd
argocd app list
# 첫 관리자 비밀번호
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

## 주의

- Ingress 적용이 실패해도 부트스트랩은 계속됩니다 (`[WARN]`). 그때는 `kubectl port-forward svc/argocd-server -n argocd 8080:80` 으로 접속합니다.
- dex(SSO)가 꺼져 있어 로그인은 admin 계정뿐입니다. 첫 로그인 후 비밀번호를 바꾸고 initial secret 을 지웁니다.
