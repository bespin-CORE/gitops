# AWS EKS 플랫폼 컨트롤러 배치 및 Taint 정렬 기준 (`platform/aws`)

시스템 노드 그룹(`ng-system`)에 `node-role=system:NoSchedule` Taint가 적용될 경우, 아래 모든 클러스터 컨트롤러 및 모니터링 컴포넌트의 Helm values에 동일한 **`nodeSelector` 및 `tolerations`** 를 반영해야 합니다. 누락 시 파드가 `Pending` 상태에 머물거나 앱 노드로 잘못 스케줄링됩니다.

---

## 1. 공통 Helm 배치 블록 (모든 플랫폼 차트 필수 적용)

```yaml
nodeSelector:
  node-role: system

tolerations:
  - key: node-role
    operator: Equal
    value: system
    effect: NoSchedule
```

### 적용 대상 목록 (총 11종)
1. **Argo CD** (`argocd` 네임스페이스 — [`argocd/values.yaml`](argocd/values.yaml), 관리 EC2 SSM에서 최초 1회 Helm 설치 시 적용)
2. **AWS Load Balancer Controller (LBC)** (`kube-system` — [`lbc/values.yaml`](lbc/values.yaml), Pod Identity · `defaultTags` 11대 소문자 태그 포함)
   * **관리 주체 규칙**: Public 레포에 `<VPC_ID>`를 커밋하지 않기 위해 Argo CD가 아닌 **`platform/aws/bootstrap-eks.sh` (Helm)가 단독으로 설치·업그레이드**합니다. (추후 Argo CD App-of-Apps로 이전하려면 반드시 기존 Helm 릴리스를 `helm uninstall`로 정리한 뒤 옮겨야 충돌을 방지할 수 있습니다.)
3. **Karpenter** (`kube-system` — [`karpenter/values.yaml`](karpenter/values.yaml) · [`ec2nodeclass.yaml`](karpenter/ec2nodeclass.yaml) · [`nodepool.yaml`](karpenter/nodepool.yaml), 컨트롤러 2 replica HA)
4. **KEDA** (`keda` — [`keda/values.yaml`](keda/values.yaml), `operator`, `metricsServer`, `webhooks` 전부 적용)
5. **External Secrets Operator (ESO)** (`external-secrets` — [`eso/values.yaml`](eso/values.yaml) · [`eso/clustersecretstore.yaml`](eso/clustersecretstore.yaml), `webhook`, `certController` 포함)
6. **Argo Rollouts** (`argo-rollouts` — [`argo-rollouts/values.yaml`](argo-rollouts/values.yaml))
7. **VictoriaMetrics** (`monitoring` — [`victoria-metrics/values.yaml`](victoria-metrics/values.yaml) · [`victoria-metrics/storageclass-gp3.yaml`](victoria-metrics/storageclass-gp3.yaml), 7일 보관 `gp3` PVC, `<VICTORIA_METRICS_SERVICE_NAME>` / `<VICTORIA_METRICS_URL>`)
8. **Prometheus Agent** (`monitoring` — [`prometheus-agent/values.yaml`](prometheus-agent/values.yaml), `Agent` 모드 + `VictoriaMetrics` `remote_write` + `kube-state-metrics` + `prometheus-node-exporter` DaemonSet `tolerations: [{operator: Exists}]`, `<PROMETHEUS_AGENT_RELEASE>`)
9. **Grafana** (`monitoring` — [`grafana/values.yaml`](grafana/values.yaml), ServiceAccount `<GRAFANA_SERVICE_ACCOUNT>`와 `monitoring` Pod Identity 연결, `vetcore-grafana-admin` ESO 주입)
   * **대시보드 ConfigMap 관리**: [`grafana/dashboards/`](grafana/dashboards)의 대시보드 3종(`vetcore-overview`, `vetcore-apm`, `vetcore-topology`)은 Argo CD(`vetcore-aws-prod`)가 아니라 **`bootstrap-monitoring.sh`가 직접 `kubectl apply`로 배포**합니다. PR revert 시에도 클러스터에 남아 있는 ConfigMap은 별도로 `kubectl delete -f platform/aws/grafana/dashboards/`로 정리해야 합니다.
10. **mysqld-exporter** (`monitoring` — [`mysqld-exporter/values.yaml`](mysqld-exporter/values.yaml), `release: <PROMETHEUS_AGENT_RELEASE>` ServiceMonitor)
11. **aws-for-fluent-bit** (`monitoring` — [`fluent-bit/values.yaml`](fluent-bit/values.yaml), DaemonSet이므로 `tolerations: [{operator: Exists}]`, Pod Identity `fluent_bit`로 `/aws/eks/vetcore-aws-prod-pri-app-eks/application` 적재)

---

## 2. Terraform EKS 애드온(`aws_eks_addon`) 및 노드 연동 확인 항목

1. **`coredns` / `metrics-server` Taint 대응**:
   * `ng-system`에 `node-role=system:NoSchedule`을 적용할 경우, Terraform `aws_eks_addon`의 `coredns`와 `metrics-server`에도 `configuration_values`로 위 `tolerations` 및 `nodeSelector`를 지정해야 하며, 의존성 순서를 `eks ➔ ng-system ➔ coredns/metrics-server`로 맞춰 타임아웃을 방지합니다.
2. **MNG `desired_size` Drift 방지**:
   * `aws_eks_node_group`에 `lifecycle { ignore_changes = [scaling_config[0].desired_size] }`를 적용해 일과 후 노드 축소/복구와 충돌하지 않게 합니다.
3. **Karpenter `EC2NodeClass` AMI 고정**:
   * [`karpenter/ec2nodeclass.yaml`](karpenter/ec2nodeclass.yaml)은 `amiSelectorTerms`를 `al2023@v20261119` 등 검증된 버전 별칭으로 고정하며, `@latest`를 사용하지 않습니다.
