# VetCore GitOps 매니페스트 (`petclinic/gitops`)

실제 AWS 라이브 조회 결과(`vetcore-aws-prod-pri-web-sg-alb`, `vetcore-aws-prod-pri-app-eks`, `vetcore/prod/db/app`)와 팀 확정 기준(`WEB Rolling + WAS 파드 비율 Canary(workloadRef)`, `KEDA CPU/Prometheus 반응형`, `Karpenter m6i 8 GiB+`, `GCP Pilot Light`)을 반영해 구성한 매니페스트입니다.

## 적용 전 확인 및 채워야 할 항목
1. **`app` 이미지 빌드 반영 (`port 8081` · `/dr-health`)**: `base/was/deployment.yaml`의 `8081` 프로브와 `overlays/aws-prod/podmonitor-was.yaml`은 `app`에 반영된 `management.server.port=8081`·`readinessState,db`·`/dr-health`가 포함된 이미지 기준으로 동작합니다.
2. **자리표시자 교체**:
   * `<AWS_ACCOUNT_ID>` (`overlays/aws-prod/kustomization.yaml`, `configmap-account.yaml`), `<GCP_PROJECT_ID>` (`overlays/gcp-prod/kustomization.yaml`, `configmap-project.yaml`)
     * **Public 레포 + Argo CD 배포 방식(확정)**: Git에는 `<AWS_ACCOUNT_ID>`·`<GCP_PROJECT_ID>`를 유지하고, AWS 부트스트랩(`platform/aws/bootstrap-eks.sh`) 시 클러스터 내부 `Application/vetcore-aws-prod`에 `spec.source.kustomize.patches`로 `ConfigMap(vetcore-aws-account)`의 `account_id`만 1회 주입합니다. 이후 CI가 `overlays/aws-prod/kustomization.yaml`의 `newTag`만 커밋하면 Kustomize `replacements`가 첫 세그먼트(`<AWS_ACCOUNT_ID>`)를 자동 치환합니다. *(주의: Kustomize는 `images` 변환 후 `replacements`를 실행하므로 `aws-prod`에 `kustomize.images`를 남기면 CI `newTag` 갱신이 차단되며 `ConfigMap` 미패치 시 `<AWS_ACCOUNT_ID>`로 덮어씌워집니다. 수동 재주입이 필요할 때도 아래처럼 `ConfigMap` 패치만 사용하고 레거시 `images`는 제거합니다. 향후 `configmap-account.yaml` 구조를 `git revert`할 때는 `overlays/aws-prod/kustomization.yaml`의 `configmap-account.yaml` 리소스 참조·`replacements` 블록과 라이브 `Application`의 `spec.source.kustomize.patches`를 함께 제거하고 대체 계정 ID 주입 방식을 복구해야 합니다.)*
       ```bash
       AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
       test -n "${AWS_ACCOUNT_ID}" && test "${AWS_ACCOUNT_ID}" != "None"
       export AWS_ACCOUNT_ID
       kubectl -n argocd patch application vetcore-aws-prod --type merge -p "{\"spec\":{\"source\":{\"kustomize\":{\"images\":null,\"patches\":[{\"target\":{\"kind\":\"ConfigMap\",\"name\":\"vetcore-aws-account\"},\"patch\":\"- op: replace\\n  path: /data/account_id\\n  value: \\\"${AWS_ACCOUNT_ID}\\\"\"}]}}}}"
       ```
       *(GCP DR `vetcore-gcp-prod` 는 `ConfigMap(vetcore-gcp-project)` 외에도 `SecretStore(gcp-secretmanager)`·`ServiceAccount(vetcore-db-backup)` 패치 3종을 함께 유지해야 합니다. 수동 단일 패치 대신 `GCP_PROJECT_ID=<프로젝트ID> ./platform/gcp/bootstrap-gke.sh` 로 적용·재주입하세요.)*
   * *(참고: `overlays/aws-prod/ingress.yaml`은 공개 레포 보안상 `security-groups`에 `vetcore-aws-prod-pri-web-sg-alb` 이름, ACM은 `spec.tls.hosts` 자동 탐색을 사용함)*
   * `<VPC_ID>` (`platform/aws/lbc/values.yaml` — `modules/aws/vpc`의 VPC ID 적용)
   * *(참고: `base/was/configmap.yaml`의 `VETCORE_MAIL_BASE_URL`은 `https://bespin-core.cloud`로 반영됨)*
   * `<GCP_PROJECT_ID>` (`overlays/gcp-prod/{kustomization.yaml,secretstore.yaml,serviceaccount-db-backup.yaml}`, `platform/gcp/eso/values.yaml`)
   * *(참고: `overlays/gcp-prod/cronjob-pilotlight-check.yaml`은 주 1회 DR 무결성 점검, `cronjob-db-failback-{dump,restore}.yaml`은 `suspend: true` 상태의 1회 페일백 전용)*
   * `platform/aws/karpenter/ec2nodeclass.yaml`에는 `vetcore-aws-prod-sec-app-iam-karpenter-node`가 반영됨 (앱 서브넷·보안그룹 `karpenter.sh/discovery: vetcore-aws-prod-pri-app-eks` 태그는 네트워크 모듈에서 필수 부여)
   * Secrets Manager `vetcore/prod/db/app`, `vetcore/prod/mail`, `vetcore/prod/redis` (`overlays/aws-prod/externalsecret.yaml`) 및 `vetcore/prod/grafana`, `vetcore/prod/db/exporter` (`platform/aws/{grafana,mysqld-exporter}/externalsecret.yaml`) 생성 및 JSON 키 일치 확인 (`CONFIG_AND_SECRET_SPEC.md` 참조)
3. **EKS 애드온 및 시스템 노드 배치 사전 확인**:
   * **시스템 노드 Taint (`node-role=system:NoSchedule`)**: 플랫폼 Helm 차트(`Argo CD`, `LBC`, `Karpenter`, `KEDA`, `ESO`, `Argo Rollouts`, `VictoriaMetrics`, `Prometheus Agent`, `Grafana`, `mysqld-exporter`, `aws-for-fluent-bit`) 배치 기준은 [`platform/aws/README.md`](platform/aws/README.md)를 따릅니다.
   * **External Secrets Operator (ESO)**: `external-secrets.io/v1` CRD 지원 버전(v0.17+) 설치 및 [`platform/aws/eso/clustersecretstore.yaml`](platform/aws/eso/clustersecretstore.yaml)(`ClusterSecretStore`) 적용, ESO 컨트롤러 ServiceAccount에 Pod Identity + Secrets Manager 읽기 IAM 정책 연결
   * **VictoriaMetrics · Prometheus Agent · Grafana**: [`platform/aws/victoria-metrics/storageclass-gp3.yaml`](platform/aws/victoria-metrics/storageclass-gp3.yaml) 적용(`ebs-csi` 애드온 필수). ⑤ 파트와 Helm 차트·릴리스 확정 후 `<VICTORIA_METRICS_SERVICE_NAME>`, `<VICTORIA_METRICS_URL>`, `<PROMETHEUS_AGENT_RELEASE>` 자리표시자를 치환해 `PodMonitor` · KEDA/Rollouts PromQL 주소를 일치시켜야 합니다(`monitoring` Pod Identity SA `kube-prometheus-stack-grafana`와 운영 B안 Ingress `platform/aws/{grafana,argocd}/ingress.yaml`는 반영 완료).
4. **구문 및 CRD 검증** (관리 EC2 또는 CI, `gcp-prod`는 DR 파트 진행 시 추후 조정 가능):
   ```bash
   kustomize build overlays/aws-prod | kubeconform -strict -summary \
     -schema-location default \
     -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
   kustomize build overlays/gcp-prod | kubeconform -strict -summary \
     -schema-location default \
     -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
   ```
