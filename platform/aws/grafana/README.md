# `platform/aws/grafana`

- **담당:** 모니터링
- **설치:** `bootstrap-monitoring.sh` 4단계 (ExternalSecret 2개 Ready 확인 → Helm `grafana/grafana` **10.5.15**, `values.yaml` + `cloudfront-alerting-values.yaml` → 대시보드 ConfigMap → Ingress, `monitoring`)
- **인증:** Pod Identity `monitoring/kube-prometheus-stack-grafana` → `vetcore-aws-prod-sec-app-iam-monitoring` (CloudWatch 읽기)
- **접속:** `https://grafana.ops.bespin-core.cloud` (관리 EC2 / SSM 포트 포워딩으로만)

## 만드는 것

| 파일 | 내용 |
| --- | --- |
| `values.yaml` | 데이터소스 2개, 대시보드 sidecar, 관리자 계정 Secret 참조, 가입 금지, 시스템 노드, memory limit 512Mi |
| `externalsecret.yaml` | `vetcore/prod/grafana` → Secret `vetcore-grafana-admin` (`admin-user`, `admin-password`) |
| `cloudfront-alerting-values.yaml` | 알림 규칙 11개, Slack 수신처 2개. `values.yaml` 뒤에 항상 함께 적용 |
| `cloudfront-slack-externalsecret.yaml` | `vetcore/prod/grafana` → Secret `vetcore-grafana-cloudfront-slack` (Slack 웹훅 2개) |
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
kubectl get externalsecret vetcore-grafana-admin vetcore-grafana-cloudfront-slack -n monitoring
kubectl -n monitoring port-forward svc/grafana 3000:80     # Ingress 가 안 될 때
```

## 주의

- ServiceAccount 이름 `kube-prometheus-stack-grafana` 는 infra Pod Identity 변수 `eks_monitoring_service_account` 와 같아야 합니다. 바꾸면 CloudWatch 데이터소스가 권한 없이 동작합니다.
- 메모리 256Mi 에서 OOMKilled 가 나서 512Mi 로 올렸습니다 (2026-11-30).
- 대시보드는 Git 이 원본입니다. 화면에서 고친 내용은 재설치하면 사라지므로 JSON 을 내보내 ConfigMap 에 반영합니다.

## 운영 알림 GitOps 전환

`cloudfront-alerting-values.yaml`은 `bootstrap-monitoring.sh`가 기본 Grafana values 뒤에 항상 함께 적용합니다. 1~9번에 해당하는 11개 규칙은 운영 EKS 실환경 프로비저닝 검증 후 모두 `isPaused: false`(활성)로 전환했으며 평가 그룹 간격은 1분입니다. 대상은 AWS EKS의 `monitoring` 및 아래 표의 운영 리소스입니다. 독립 VictoriaMetrics 장애 알림(#10)은 이 파일의 범위 밖입니다.

기준은 첨부 **모니터링 요청 요소 (성능 테스트 지표)**와 후속 승인입니다. #2는 20% 초과 및 1분 대기, #7은 실제 사용률 기준 CPU 80% 초과 10분·메모리 85% 초과 5분, #9 연결 수는 500 초과, #1–2는 Critical, #3–9는 Warning을 적용했습니다. 실제 전체 PromQL 및 데이터소스 쿼리는 `cloudfront-alerting-values.yaml`의 각 규칙 `data[A]`에 있습니다.

| 번호 | 평가 및 대상 | 저장소·업스트림 근거와 한계 |
| --- | --- | --- |
| 1 | `100 × 5xx rate / 전체 rate > 5`, 5분. `vetcore-prod` / `vetcore-was-.*` 전체 복제본의 `http_server_requests_seconds_count[5m]`. | `overlays/aws-prod/podmonitor-was.yaml`의 Actuator :8081 및 `analysistemplate-was.yaml`의 상태코드/분모. `dashboards/vetcore-apm-dashboard.yaml`의 5xx 비율 패널은 같은 WAS 및 전체 status 범위를 사용. WEB·ALB·CloudFront에서 자체 생성한 오류는 범위 밖이며 관측된 WAS URI 전체를 포함. 5xx 시계열이나 트래픽이 0이면 0%, 분모 시계열이 없으면 No Data. |
| 2 | `AWS/CloudFront` `5xxErrorRate` Average, `us-east-1`, `DistributionId=EMRO4VK7RSTJC` / `Region=Global`, 60초 주기, 최근 5분 Reduce Last > 20%, 1분 대기. | 기존 작업의 운영 캡처값과 `dashboards/vetcore-perf-aws-edge-data-dashboard.yaml` 패널 2. 기존 UI 규칙 UID 후보는 `eg6pxcw7fgsn4d`입니다. 운영 인벤토리에 해당 규칙이 있으면 조직 ID와 No Data/Error 설정을 대조합니다. |
| 3 | `AWS/ApplicationELB` `UnHealthyHostCount` Minimum ≥ 1, 5분. 서울, 60초 주기, 최근 3분 Reduce Last, `matchExact: true`인 단일 `LoadBalancer` + `TargetGroup` 쌍. | `overlays/aws-prod/ingress.yaml`에서 `vetcore-aws-prod-pri-web-alb` HTTPS 443 → `vetcore-prod/vetcore-web:80`, IP 타깃과 `/healthz` 검증. 대시보드 `vetcore-perf-aws-edge-data-dashboard.yaml` 패널 3은 App/Ops 공통 ALB 변수와 Maximum을 사용합니다. 경보는 AWS 권장 Minimum으로 모든 보고 ALB 노드 관점의 비정상 타깃 수를 확인합니다. 최근 점이 남아 있으면 한 점이 여러 차례 평가될 수 있고, 창에 점이 없으면 No Data. 타깃 미등록은 별도 감시 범위입니다. [AWS ALB 메트릭 및 통계](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-cloudwatch-metrics.html) |
| 4 | `kube_pod_status_phase{phase="Pending"}` > 0, 동일 namespace/pod/UID가 10분 이상 연속 평가. EKS 전 네임스페이스. | `dashboards/vetcore-k6-loadtest-dashboard.yaml` Pending 패널과 첨부의 `monitoring` 사례. 1분 평가 간격으로 10분 경계가 관측됩니다. |
| 5 | `increase(kube_pod_container_status_restarts_total[15m])`를 UID/컨테이너로 중복 제거 후 파드별 합산 ≥ 3. EKS 전 네임스페이스, 추가 대기 없음. | `dashboards/vetcore-perf-eks-was-dashboard.yaml` 재시작 Top 5 패널의 카운터. 일반 컨테이너만 포함. `increase`는 카운터 리셋을 보정하고 구간 경계로 외삽하는 추정값입니다. |
| 6 | `kube_node_status_condition{condition="Ready",status=~"false\|unknown"}` > 0, 노드별 5분. | `dashboards/vetcore-perf-eks-was-dashboard.yaml` 및 `vetcore-k6-loadtest-dashboard.yaml`의 Ready 노드 수. 명시적인 Ready=False/Unknown을 판정합니다. 사라진 노드 시계열은 그 노드가 NotReady라는 증거가 아닙니다. |
| 7 | 노드별 실제 사용률을 CPU와 메모리 별도 규칙으로 평가합니다. CPU는 `100 × (1 - 코어 평균 idle rate[5m]) > 80`이 10분, 메모리는 `100 × (1 - MemAvailable / MemTotal) > 85`가 5분 연속일 때 알립니다. node-exporter가 수집되는 EKS 전체 노드(시스템 노드 포함)가 대상입니다. | `node_cpu_seconds_total`, `node_memory_MemAvailable_bytes`, `node_memory_MemTotal_bytes`(node-exporter). `node_uname_info`의 `nodename`을 `node` 라벨로 옮겨 Slack 대상에 노드 이름을 표시합니다. 앱 노드는 `c6i.large` 한 대에 WAS 2개를 일부러 채우므로(#57) request/allocatable 90% 초과는 정상 상태에 가까워 알림 기준에서 뺐습니다. request 때문에 파드를 배치할 자리가 부족한 경우는 #4 Pending 파드 알림이 잡고, request 비율은 `dashboards/vetcore-perf-eks-was-dashboard.yaml`의 두 request/allocatable 패널에서 계속 봅니다. 메모리 분모는 allocatable이 아니라 노드 전체 메모리입니다. 규칙 UID `vetcore-node-requests-{cpu,memory}-gitops`는 이전 기준의 이름이지만, 바꾸면 옛 규칙을 `deleteRules`로 따로 지워야 해서 유지합니다. |
| 8 | `vetcore-prod/vetcore-was` Rollout의 `vetcore_rollout_phase{phase="Degraded"}` 또는 `vetcore_rollout_abort` > 0. 같은 스크랩 대상의 generation과 observed generation 일치 시에만 평가. 추가 대기 없음. | `overlays/aws-prod/rollout-was.yaml` 및 `../prometheus-agent/rollout-alerting-values.yaml`(`bootstrap-monitoring.sh` 3단계에서 함께 적용). Argo Rollouts 차트 2.43.12의 네이티브 metrics Service 및 ServiceMonitor 기본값은 꺼져 있고, v1.10.2의 `rollout_info{namespace,name,phase}`는 `Abort` 등 자체 reconcile 상태를 내보냅니다. 이 파일로 설정한 kube-state-metrics v2.20.0 수집기는 CR의 `status.phase`, `status.abort`, `metadata.generation`, `status.observedGeneration`을 직접 노출합니다. [차트 버전의 수집기 코드](https://github.com/argoproj/argo-rollouts/blob/v1.10.2/controller/metrics/rollouts.go), [Rollout 상태 API](https://github.com/argoproj/argo-rollouts/blob/v1.10.2/pkg/apis/rollouts/v1alpha1/types.go), [kube-state-metrics 상태 메트릭 설정](https://github.com/kubernetes/kube-state-metrics/blob/v2.20.0/docs/metrics/extend/customresourcestate-metrics.md) |
| 9 | `min(mysql_up) == 0` 또는 `max(mysql_global_status_threads_connected) > 500`. `namespace=monitoring`, `service=mysqld-exporter-prometheus-mysql-exporter`. 두 규칙, 추가 대기 없음. | 차트 2.17.1의 ServiceMonitor가 단일 `/metrics` 대상을 스크랩하고 `../mysqld-exporter/externalsecret.yaml`과 `values.yaml`이 `vetcore/prod/db/exporter`의 단일 MySQL DSN을 구성합니다. `mysql_up`은 exporter가 대상에 연결하고 ping하는 결과이며 자격 증명이나 네트워크 장애도 포함됩니다. exporter 자체가 안 보이면 시계열이 없고, Prometheus의 `up`은 별개입니다. `Threads_connected`는 현재 열린 연결의 gauge이며 중복 시계열을 합산하지 않습니다. `dashboards/vetcore-topology-dashboard.yaml` 및 `vetcore-k6-loadtest-dashboard.yaml` 참조. 실제 DSN이 운영 RDS인지와 `SHOW GLOBAL STATUS` 수집 성공 여부는 운영에서 확인해야 합니다. [mysqld_exporter v0.21.0 연결 검사](https://github.com/prometheus/mysqld_exporter/blob/v0.21.0/collector/exporter.go), [Threads_connected 수집기](https://github.com/prometheus/mysqld_exporter/blob/v0.21.0/collector/global_status.go) |

#4–6과 #8의 VictoriaMetrics 쿼리는 `job="kube-state-metrics"`에, #7은 `job="node-exporter"`에 한정합니다. 차트 94.4.1 렌더에는 `release: prometheus-agent`, `jobLabel: app.kubernetes.io/name`과 해당 Service의 `app.kubernetes.io/name: kube-state-metrics`, `honorLabels: true`가 표시됩니다. 같은 렌더에서 node-exporter는 ServiceMonitor가 `jobLabel: jobLabel`, Service가 `jobLabel: node-exporter`라서 job 라벨이 `node-exporter`입니다. #5를 포함한 PromQL은 스크랩 샘플을 평가하므로 짧은 이벤트가 스크랩 사이에만 존재하면 놓칠 수 있습니다. 규칙은 No Data와 Error를 별도 Grafana 상태로 평가합니다. 운영 대시보드 및 기존 알림 설정과 상태 경로를 대조한 뒤 활성화합니다. [kube-state-metrics 파드 지표](https://github.com/kubernetes/kube-state-metrics/blob/v2.20.0/docs/metrics/workload/pod-metrics.md), [노드 지표](https://github.com/kubernetes/kube-state-metrics/blob/v2.20.0/docs/metrics/cluster/node-metrics.md)

### 운영 입력과 Slack

| 입력 | 확인 사항 |
| --- | --- |
| 데이터소스 | Grafana 조직 1의 CloudWatch와 VictoriaMetrics 실측 UID를 `VETCORE_CLOUDFRONT_DATASOURCE_UID`, `VETCORE_VM_DATASOURCE_UID`에 반영했습니다. 배포 시점에 조직 1의 실제 UID를 다시 대조합니다. 기본 values는 UID를 고정하지 않지만, Grafana가 데이터소스 이름으로 UID를 계산하므로 이름을 바꾸지 않으면 재설치해도 같은 값입니다. |
| #3 AWS 식별자 | 운영자가 서울의 `vetcore-aws-prod-pri-web-alb` 443 리스너에서 실제 forwarding target group을 읽고, EKS의 `TargetGroupBinding.spec.serviceRef`가 `vetcore-prod/vetcore-web:80`인 매핑과 대조합니다. 실측 ARN 접미사 `app/…` 및 `targetgroup/…`를 `VETCORE_WEB_ALB_DIMENSION`, `VETCORE_WEB_TARGET_GROUP_DIMENSION`에 반영했습니다. 배포 시점에 리스너와 바인딩이 같은 타깃 그룹을 가리키는지 다시 확인합니다. |
| Critical | #1–2 → `vetcore-critical-gitops-slack` → `#vetcore-alerts-critical`. `vetcore/prod/grafana` JSON 속성 `slack-critical-webhook-url` → K8s Secret 동일 키 → `VETCORE_CRITICAL_SLACK_WEBHOOK`. |
| Warning | #3–9 → `vetcore-warning-gitops-slack` → `#vetcore-alerts`. 같은 원격 경로의 독립 JSON 속성 `slack-warning-webhook-url` → K8s Secret 동일 키 → `VETCORE_WARNING_SLACK_WEBHOOK`. |
| ESO 및 기존 경로 | `cloudfront-slack-externalsecret.yaml`이 `aws-secretsmanager`로 두 키를 `monitoring/vetcore-grafana-cloudfront-slack`에 동기화합니다. 실제 webhook과 채널 연결은 운영 확인이 필요합니다. 운영 인벤토리에 기존 수신처 `vetcore-prod-slack` 및 정책이 있으면 export로 확인합니다. 레포의 Agent는 Chart Alertmanager를 끄며 VictoriaMetrics values에는 vmalert·Slack 라우팅 정의가 없습니다. 설계 문서의 vmalert/Alertmanager 및 Route 53 → SNS → Slack 경로를 운영 인벤토리에서 확인해 같은 조건의 중복 발송 여부를 판단합니다. |

신규 규칙은 직접 수신처를 선택합니다. 운영 정책 트리를 파일로 관리하는 설정은 추가하지 않았습니다. 기존 정책의 그룹화·반복·음소거가 필요하면 대상 규칙의 `notification_settings`를 별도로 검토합니다. [Grafana 알림 라우팅](https://grafana.com/docs/grafana/latest/alerting/fundamentals/notifications/)

전용 테스트 수신처는 확인되지 않았습니다. 템플릿의 `notification_test=true` 표시 분기(`[TEST]`)는 로컬 fixture에만 사용하며, 운영 규칙에는 테스트 라벨이나 수신처를 추가하지 않습니다. Critical·Warning 두 수신처 모두 통합 템플릿 `vetcore.slack.title`·`vetcore.slack.text`를 사용합니다. 제목은 `🔴 [발생]`/`🟢 [해제]` + 규칙 이름입니다. 발화 본문은 대상 라벨(node·pod·rollout·CloudFront 배포), 규칙별 `metric_value`(CloudFront는 `error_rate`)와 `summary`, KST 발화 시각, `first_check`, `owner`, Grafana 링크를 표시하며 raw `ValueString`은 노출하지 않습니다. 해제 본문은 대상, KST 해제 시각, 반올림한 지속 시간(초·분)과 링크를 표시합니다. 담당과 런북 주소는 운영 확인이 필요합니다.

### 배포 경로 연결

현재 `platform/aws/bootstrap-monitoring.sh`의 Grafana 단계에서 Helm 차트 10.5.15를 `monitoring`의 `grafana` 릴리스에 설치합니다. `values.yaml` 뒤에 `cloudfront-alerting-values.yaml`을 넘기므로 알림 규칙과 Slack 수신처도 함께 설치됩니다. 이 단계에서 적용하는 `dashboards/*.yaml` ConfigMap은 `grafana_dashboard: "1"` 라벨로 Grafana 대시보드 사이드카가 수집합니다. 저장소의 `argocd/eks`에는 Grafana Application이 없으므로 PR 머지만으로는 반영되지 않고, 관리 EC2에서 스크립트나 같은 `-f` 순서의 Helm 명령을 실행해야 합니다.

Helm 실행 전에 `cloudfront-slack-externalsecret.yaml`을 적용하고 최대 90초 동안 Ready를 기다립니다. `vetcore/prod/grafana`에 Slack 웹훅 속성이 없는 등의 이유로 Ready가 되지 않으면 Grafana 릴리스를 바꾸지 않고 오류로 중단합니다. 알림 없이 계속 설치하면 운영 중인 알림이 조용히 사라지기 때문입니다. `bootstrap-eks.sh`에서 이어서 실행한 경우에는 앱 Application 등록도 하지 않고 멈춥니다. 속성을 채우고 다시 실행하는 것이 기본이고, 앱을 먼저 올려야 하면 VictoriaMetrics와 Prometheus Agent는 이미 설치된 상태이므로 `INSTALL_MONITORING=false`로 `bootstrap-eks.sh`를 다시 실행한 뒤 나중에 `bootstrap-monitoring.sh`를 실행합니다.

#8 규칙에 필요한 `vetcore_rollout_*` 지표는 3단계(Prometheus Agent)가 `platform/aws/prometheus-agent/rollout-alerting-values.yaml`을 두 번째 values로 넘겨 수집합니다. 같은 kube-state-metrics Deployment와 ServiceMonitor가 Rollout 상태를 읽으며, RBAC는 CRD 검색과 Rollouts 수집에 필요한 list/watch를 클러스터 범위에 추가합니다. Argo Rollouts CRD는 `bootstrap-eks.sh`가 먼저 설치합니다. CRD가 없어도 kube-state-metrics는 기동하며 CRD가 설치되면 수집을 시작합니다. [kube-state-metrics v2.20.0 CRD 검색 코드](https://github.com/kubernetes/kube-state-metrics/blob/v2.20.0/internal/discovery/discovery.go)

앞으로 Grafana 릴리스를 Argo CD로 이관한다면 기존 차트 source의 `helm.valueFiles`에 `$values/platform/aws/grafana/values.yaml`, `$values/platform/aws/grafana/cloudfront-alerting-values.yaml` 순서로 지정하고, Git source의 `ref: values`와 먼저 동기화할 ExternalSecret을 연결합니다.

### 클러스터를 다시 만들 때

`cloudfront-alerting-values.yaml`에는 현재 운영 리소스의 식별자가 들어 있습니다. 설치는 그대로 성공하지만 아래 값은 확인이 필요합니다.

| 값 | 다시 만들면 | 할 일 |
| --- | --- | --- |
| `VETCORE_WEB_ALB_DIMENSION`, `VETCORE_WEB_TARGET_GROUP_DIMENSION` | ALB·타깃 그룹을 새로 만들면 식별자가 바뀝니다. 그대로 두면 #3이 없는 리소스를 조회해 No Data가 되고 실제 비정상 타깃을 감지하지 못합니다. | 앱 Ingress로 ALB가 생긴 뒤 위 "#3 AWS 식별자" 행의 방법으로 새 값을 확인해 PR로 고치고 `bootstrap-monitoring.sh`를 다시 실행합니다. |
| #2의 CloudFront `DistributionId` | EKS만 다시 만들면 그대로입니다. 배포(Distribution)를 새로 만들면 바뀝니다. | 배포를 새로 만든 경우에만 규칙의 값을 고칩니다. |
| 데이터소스 UID 2개 | 데이터소스 이름으로 계산되므로 그대로입니다. | `values.yaml`의 데이터소스 이름을 바꿀 때만 함께 고칩니다. |

모니터링은 앱보다 먼저 설치되므로 앱과 ALB가 뜨기 전에는 #1, #3, #8 등이 No Data 상태이고 Slack에 No Data 알림이 올 수 있습니다.

### 적용과 복구 순서

오너는 운영 Grafana 파드 재시작으로 기존 UI 규칙과 Contact Points가 초기화됐다고 전달했습니다. 배포 시점에 운영 인벤토리를 새로 확인합니다. 운영 RDS의 exporter 연결과 MySQL 시계열, Rollout의 네 상태·세대 지표 및 VictoriaMetrics 적재는 별도로 검증합니다.

1. 운영자가 실제 조직의 규칙·수신처·정책을 조회하고 남아 있는 객체를 export해 위 표의 값과 규칙별 중복 경로를 대조합니다. 조직 내 신규 규칙 UID, 폴더/그룹, 수신처 이름과 integration UID, 템플릿 그룹 및 `define` 이름이 비어 있는지 확인합니다. 수신처 이름이 같으면 여러 integration이 한 수신처에 묶여 중복 발송할 수 있습니다. Grafana 12.3.1 로컬 검증에서는 동일 UID와 그룹의 UI 규칙을 파일로 로드했을 때 provenance가 `file`로 바뀌었고, 동일 이름의 UI 템플릿 그룹을 로드했을 때 본문과 provenance가 파일 정의로 교체되었습니다. 기존 UID를 재사용하면 UI로 즉시 복구하는 경로가 사라질 수 있습니다. [Grafana 파일 프로비저닝 문서](https://grafana.com/docs/grafana/latest/alerting/set-up/provision-alerting-resources/file-provisioning/)
2. `bootstrap-monitoring.sh`를 실행하거나, 같은 순서로 ExternalSecret의 Ready를 확인한 뒤 Helm에 두 values를 넘깁니다. 배포 전에 운영 Grafana의 DB 지속성과 기존 UI 규칙 백업을 확인합니다. 저장소의 기본 values에는 PVC 설정이 없으므로 Pod 교체가 UI 규칙·데이터소스·수신처에 미치는 영향을 운영 릴리스 기준으로 확인해야 합니다. Helm을 직접 실행할 때도 `cloudfront-alerting-values.yaml`을 빼면 알림 설정이 릴리스에서 빠집니다.
3. 신규 규칙의 파일 소유권, 전용 수신처, 일시정지 상태를 확인합니다. 운영 인벤토리에 대응하는 UI 규칙이 남아 있으면 이 단계까지 기존 평가를 유지합니다. 운영 규칙이 발화 중이면 전환 시점과 기존 해제 알림 처리 여부를 운영자가 먼저 결정합니다.
4. 대응하는 기존 UI 규칙이 있으면 **Pause evaluation**을 실행하고 일시정지 상태를 확인합니다. Grafana 외 경로에 동일 조건이 있으면 해당 경로의 평가 중지도 확인합니다. 그 뒤에만 해당 신규 파일 규칙의 `isPaused: false`를 반영합니다. 신규 평가, 임계값과 상태, 직접 연결된 수신처를 확인합니다. 두 단계 사이에는 평가 공백이 생길 수 있습니다.
5. 실패하면 파일의 `isPaused: true`를 다시 반영하고 신규 규칙이 일시정지됐는지 확인한 뒤 전환 때 중지한 기존 UI 규칙이 있으면 **Resume evaluation**을 실행합니다. 지속 DB에서는 파일 제거만으로 등록 객체가 삭제되지 않으므로 제거가 필요한 경우 별도 프로비저닝 변경으로 `deleteRules`, `deleteContactPoints`, `deleteTemplates`를 적용합니다.

### 로컬 렌더 확인

```bash
helm pull grafana --repo https://grafana.github.io/helm-charts --version 10.5.15 --untar
helm template grafana ./grafana -n monitoring \
  -f platform/aws/grafana/values.yaml \
  -f platform/aws/grafana/cloudfront-alerting-values.yaml > grafana-rendered.yaml
kubeconform -strict -summary -schema-location default \
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
  grafana-rendered.yaml platform/aws/grafana/cloudfront-slack-externalsecret.yaml
python3 platform/aws/grafana/test-alert-promql.py  # PyYAML 및 promtool 필요
```

이전 작업의 로컬 동작 검증

- `values.yaml`만 쓴 Helm 렌더에는 알림 파일과 webhook 환경변수가 없습니다. 추가 values까지 넣은 렌더의 Grafana/ESO 13개 리소스와 Agent/Rollout 수집 80개 리소스가 `kubeconform -strict`를 통과했습니다. AWS 앱 오버레이 23개 리소스도 통과했습니다. 최신 렌더에서 Grafana main, kube-state-metrics CPU/메모리 requests와 limits를 확인했습니다. 기존 Grafana dashboard sidecar에는 리소스 설정이 없습니다. AWS 앱 Ingress는 WEB:80만 연결하며 WAS :8080/:8081은 외부 Ingress 포트에 포함되지 않습니다.
- Grafana 12.3.1이 Helm 렌더의 규칙 11개를 file provenance 및 일시정지 상태로, Slack 수신처 2개를 file provenance로 등록했습니다. 규칙별 receiver/severity, 두 Secret 참조, 정책 트리 설정이 추가되지 않은 것을 렌더에서 확인했습니다.
- 로컬 Grafana 평가 API에서 11개 규칙의 임계값 경계를 검사했습니다(#7은 실제 사용률로 바꾸기 전의 request 기준). VictoriaMetrics 규칙은 루프백 Prometheus API의 instant 응답을 사용했습니다. CloudFront와 ALB는 실제 모델을 provision한 뒤 평가 검사에만 시계열 fixture를 주입해 Reduce Last와 Threshold를 검사했습니다. AWS API 쿼리는 실행하지 않았습니다.
- CloudFront 발화·해제와 WAS 발화 메시지는 Grafana 템플릿 미리보기 API로 검사했습니다. Slack 전송은 실행하지 않았습니다. [Grafana 알림 템플릿 참조](https://grafana.com/docs/grafana/latest/alerting/configure-notifications/template-notifications/reference/)
- `promtool`은 Grafana values에서 PromQL을 직접 읽어 트래픽 없음/분모 없음, WAS 범위, 파드 중복 시계열, NotReady Unknown, 노드 실제 사용률(멀티코어 평균, `nodename` → `node` 라벨), Rollout 상태/세대, MySQL 시계열 유실과 연결 수를 검사했습니다. 별도로 차트가 지정한 실제 kube-state-metrics v2.20.0 바이너리가 로컬 Kubernetes API fixture에서 Rollout을 읽고 `vetcore_rollout_*` 지표 4개를 내보내는 것을 확인했습니다. 운영 클러스터 스크랩·데이터소스·RDS 연결은 운영 검증 항목입니다.
