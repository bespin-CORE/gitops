#!/usr/bin/env bash
# ==============================================================================
# VetCore EKS 모니터링 스택 1회 부트스트랩 스크립트 (관리형 EC2 SSM 실행용)
# - 실행 순서: StorageClass(gp3) ➔ VictoriaMetrics ➔ Prometheus Agent(CRD 생성, Rollout 상태 지표 포함) ➔ Grafana(알림 규칙·Slack 수신처 포함) ➔ mysqld-exporter
# - 선행 조건:
#   1) AWS Secrets Manager: vetcore/prod/grafana, vetcore/prod/db/exporter 존재
#      - vetcore/prod/grafana 필수 속성: admin-user, admin-password, slack-critical-webhook-url, slack-warning-webhook-url
#      - Slack 속성이 없으면 4단계에서 Grafana를 건드리기 전에 중단합니다 (알림 없는 Grafana가 조용히 설치되는 것을 방지)
#   2) platform/aws/{victoria-metrics,prometheus-agent,mysqld-exporter}/values.yaml 내 <...> 자리표시자 치환 완료
#   3) ESO(ClusterSecretStore aws-secretsmanager) 및 aws-ebs-csi-driver 정상 기동
# - 클러스터나 ALB를 새로 만든 경우: 앱 배포로 ALB가 생긴 뒤 grafana/cloudfront-alerting-values.yaml의 ALB·타깃 그룹 값을
#   갱신하고 다시 실행합니다 (grafana/README.md "클러스터를 다시 만들 때" 참조)
# ==============================================================================
set -euo pipefail
export HOME="${HOME:-/root}"

AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-vetcore-aws-prod-pri-app-eks}"
MONITORING_NAMESPACE="${MONITORING_NAMESPACE:-monitoring}"
VICTORIA_METRICS_RELEASE="${VICTORIA_METRICS_RELEASE:-victoria-metrics}"
PROMETHEUS_AGENT_RELEASE="${PROMETHEUS_AGENT_RELEASE:-prometheus-agent}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

for cmd in aws kubectl helm; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "[ERROR] 필수 명령어가 없습니다: ${cmd}" >&2
    exit 1
  fi
done

if [ "${MONITORING_NAMESPACE}" != "monitoring" ]; then
  echo "[ERROR] MONITORING_NAMESPACE는 monitoring만 지원합니다 (ExternalSecret·Ingress·ClusterSecretStore 조건과 일치 필수): ${MONITORING_NAMESPACE}" >&2
  exit 1
fi

if awk '!/^[[:space:]]*#/ && /<VICTORIA_METRICS_|<PROMETHEUS_AGENT_RELEASE>/ { found=1 } END { exit !found }' \
  "${SCRIPT_DIR}/victoria-metrics/values.yaml" \
  "${SCRIPT_DIR}/prometheus-agent/values.yaml" \
  "${SCRIPT_DIR}/mysqld-exporter/values.yaml"; then
  echo "[ERROR] 모니터링 values.yaml 에 미치환 자리표시자(<VICTORIA_METRICS_*>, <PROMETHEUS_AGENT_RELEASE>)가 남아 있습니다." >&2
  exit 1
fi

# 단독 실행 시에도 항상 의도한 EKS 클러스터 컨텍스트로 고정
aws eks update-kubeconfig --region "${AWS_REGION}" --name "${EKS_CLUSTER_NAME}" >/dev/null

if ! kubectl get clustersecretstore aws-secretsmanager >/dev/null 2>&1; then
  echo "[ERROR] ClusterSecretStore(aws-secretsmanager)가 없습니다. bootstrap-eks.sh 를 먼저 실행하세요." >&2
  exit 1
fi

echo "[M 1/5] StorageClass(gp3), monitoring 네임스페이스 및 Helm 저장소 준비"
kubectl apply -f "${SCRIPT_DIR}/victoria-metrics/storageclass-gp3.yaml"
kubectl create namespace "${MONITORING_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

helm repo add vm https://victoriametrics.github.io/helm-charts >/dev/null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo add grafana https://grafana.github.io/helm-charts >/dev/null
helm repo update >/dev/null

echo "[M 2/5] VictoriaMetrics Single 설치 (${VICTORIA_METRICS_RELEASE})"
helm upgrade --install "${VICTORIA_METRICS_RELEASE}" vm/victoria-metrics-single \
  --version 0.52.0 \
  -n "${MONITORING_NAMESPACE}" \
  --wait --timeout 5m \
  -f "${SCRIPT_DIR}/victoria-metrics/values.yaml"

# rollout-alerting-values.yaml: kube-state-metrics가 Argo Rollouts 상태를 vetcore_rollout_* 지표로 내보내게 합니다.
# Grafana의 "WAS Rollout Degraded 또는 Aborted" 알림이 이 지표만 사용하므로 빼면 해당 알림이 No Data가 됩니다.
# Rollout CRD는 bootstrap-eks.sh가 먼저 설치합니다. CRD가 없어도 설치는 실패하지 않고, CRD가 생기면 수집을 시작합니다.
echo "[M 3/5] Prometheus Agent 설치 및 PodMonitor CRD 등록 (${PROMETHEUS_AGENT_RELEASE})"
helm upgrade --install "${PROMETHEUS_AGENT_RELEASE}" prometheus-community/kube-prometheus-stack \
  --version 94.4.1 \
  -n "${MONITORING_NAMESPACE}" \
  --wait --timeout 5m \
  -f "${SCRIPT_DIR}/prometheus-agent/values.yaml" \
  -f "${SCRIPT_DIR}/prometheus-agent/rollout-alerting-values.yaml"

echo "[M 4/5] Grafana 시크릿 동기화, Helm 설치, 대시보드 ConfigMap 및 운영 B안 Ingress 적용"
kubectl apply -f "${SCRIPT_DIR}/grafana/externalsecret.yaml"
kubectl wait --for=condition=Ready externalsecret/vetcore-grafana-admin -n "${MONITORING_NAMESPACE}" --timeout=90s
# Grafana 파드는 Slack 웹훅을 이 Secret에서 환경변수로 읽으므로 Helm보다 먼저 동기화되어야 합니다.
# 준비되지 않으면 여기서 중단합니다. 알림 values를 빼고 계속하면 운영 중인 알림 규칙까지 릴리스에서 사라집니다.
kubectl apply -f "${SCRIPT_DIR}/grafana/cloudfront-slack-externalsecret.yaml"
if ! kubectl wait --for=condition=Ready externalsecret/vetcore-grafana-cloudfront-slack -n "${MONITORING_NAMESPACE}" --timeout=90s; then
  cat >&2 <<EOF
[ERROR] Slack 웹훅 ExternalSecret(vetcore-grafana-cloudfront-slack)이 Ready가 아니어서 Grafana 설치 전에 중단합니다. Grafana 릴리스는 변경하지 않았습니다.
  1) 원인 확인: kubectl describe externalsecret vetcore-grafana-cloudfront-slack -n ${MONITORING_NAMESPACE}
  2) AWS Secrets Manager vetcore/prod/grafana 에 slack-critical-webhook-url, slack-warning-webhook-url 속성이 모두 있는지 확인하고 없으면 추가
  3) 즉시 재동기화: kubectl annotate externalsecret vetcore-grafana-cloudfront-slack -n ${MONITORING_NAMESPACE} force-sync=\$(date +%s) --overwrite
  4) 이 스크립트 재실행 (완료된 단계는 다시 실행해도 됩니다)
EOF
  exit 1
fi
helm upgrade --install grafana grafana/grafana \
  --version 10.5.15 \
  -n "${MONITORING_NAMESPACE}" \
  --wait --timeout 5m \
  -f "${SCRIPT_DIR}/grafana/values.yaml" \
  -f "${SCRIPT_DIR}/grafana/cloudfront-alerting-values.yaml"
if ! kubectl apply -f "${SCRIPT_DIR}/grafana/dashboards/"; then
  echo "[WARN] grafana/dashboards/ 적용 실패 — Grafana 및 mysqld-exporter 설치는 계속 진행합니다." >&2
fi
if ! kubectl apply -f "${SCRIPT_DIR}/grafana/ingress.yaml"; then
  echo "[WARN] grafana/ingress.yaml 적용 실패 — 운영 ALB SG(vetcore-aws-prod-pri-cmn-sg-alb-ops) 또는 LBC 준비 상태를 확인하세요." >&2
fi

echo "[M 5/5] mysqld-exporter 시크릿 동기화 및 Helm 설치"
kubectl apply -f "${SCRIPT_DIR}/mysqld-exporter/externalsecret.yaml"
kubectl wait --for=condition=Ready externalsecret/vetcore-db-exporter -n "${MONITORING_NAMESPACE}" --timeout=90s
helm upgrade --install mysqld-exporter prometheus-community/prometheus-mysql-exporter \
  --version 2.17.1 \
  -n "${MONITORING_NAMESPACE}" \
  --wait --timeout 5m \
  -f "${SCRIPT_DIR}/mysqld-exporter/values.yaml"

echo "모니터링 스택 설치 완료 (${EKS_CLUSTER_NAME} / namespace=${MONITORING_NAMESPACE})"
