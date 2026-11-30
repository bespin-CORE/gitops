# gitops

VetCore 쿠버네티스 매니페스트 (Kustomize + Argo CD). 규칙과 디렉터리 기준은 `AGENTS.md`(B2), 설정·시크릿 키는 `CONFIG_AND_SECRET_SPEC.md`.

```
base/            EKS·GKE 공통 (namespace, web/, was/)
overlays/
  aws-prod/      EKS vetcore-prod (Ingress HTTPS, KEDA, Rollout, PDB, PodMonitor, NetworkPolicy, ESO, 복귀 복원 CronJob)
  gcp-prod/      GKE vetcore-prod (replicas 0, Redis 제거, NEG, ESO, 복귀 덤프 CronJob, 주 1회 Pilot Light 점검)
platform/
  aws/           argocd, lbc, eso, karpenter, keda, argo-rollouts, victoria-metrics, prometheus-agent, grafana, fluent-bit, mysqld-exporter
  gcp/           argocd, eso
argocd/
  eks/           root(app-of-apps) → platform-aws → vetcore-aws-prod
  gke/           root(app-of-apps) → platform-gcp → vetcore-gcp-prod
```

각 폴더는 `.gitkeep`만 있는 상태입니다. 파일 목록과 역할은 `AGENTS.md` B2 트리를 따르며, 담당자가 자기 폴더에 **실제로 동작하는 YAML**을 PR로 추가합니다 (주석만 있는 YAML은 `kustomize build`·Argo CD 동기화를 깨뜨리므로 커밋하지 않음).

클러스터 기본 애드온(vpc-cni, kube-proxy, coredns, eks-pod-identity-agent, metrics-server, ebs-csi)은 infra `modules/aws/eks`에서 관리한다.
