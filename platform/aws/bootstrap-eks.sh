#!/usr/bin/env bash
# ==============================================================================
# VetCore EKS 플랫폼 1회 부트스트랩 스크립트 (관리형 EC2 SSM 실행용)
# - 역할 1: 실행 전 모드·필수 도구·매니페스트 검증 후 VPC ID / AWS 계정 ID 동적 조회
# - 역할 2: 모드 선택에 따라 자동 설치 수행
#   * helm-only (기본)  : 코어 플랫폼 7종(LBC·ArgoCD·ESO·Karpenter·Rollouts·KEDA·FluentBit) Helm 설치 + 앱 Application 등록
#   * app-of-apps (선택): argocd/eks/root.yaml 추가 후 AWS LBC + Argo CD Helm 설치 ➔ root.yaml 적용
# - 모니터링 스택(VictoriaMetrics·Prometheus Agent·Grafana·mysqld-exporter)은 ⑤ 확정 후 별도/확장 적용
# ==============================================================================
set -euo pipefail
export HOME="${HOME:-/root}"

AWS_REGION="${AWS_REGION:-ap-northeast-2}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-vetcore-aws-prod-pri-app-eks}"
BOOTSTRAP_MODE="${BOOTSTRAP_MODE:-helm-only}" # helm-only | app-of-apps
INSTALL_MONITORING="${INSTALL_MONITORING:-auto}" # auto | true | false

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

for cmd in aws kubectl helm jq; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "[ERROR] 필수 명령어가 없습니다: ${cmd}" >&2
    exit 1
  fi
done

case "${BOOTSTRAP_MODE}" in
  helm-only) ;;
  app-of-apps)
    if [ ! -f "${REPO_ROOT}/argocd/eks/root.yaml" ]; then
      echo "[ERROR] argocd/eks/root.yaml 이 아직 없으므로 BOOTSTRAP_MODE=helm-only 를 사용하세요." >&2
      exit 1
    fi
    ;;
  *)
    echo "[ERROR] 지원하지 않는 BOOTSTRAP_MODE=${BOOTSTRAP_MODE} (app-of-apps 또는 helm-only)" >&2
    exit 1
    ;;
esac

case "${INSTALL_MONITORING}" in
  auto|true|false) ;;
  *)
    echo "[ERROR] 지원하지 않는 INSTALL_MONITORING=${INSTALL_MONITORING} (auto, true, false)" >&2
    exit 1
    ;;
esac

echo "[1/4] kubeconfig 갱신, VPC ID·계정 ID 동적 조회 (${EKS_CLUSTER_NAME})"
aws eks update-kubeconfig --region "${AWS_REGION}" --name "${EKS_CLUSTER_NAME}" >/dev/null
VPC_ID="$(aws eks describe-cluster --region "${AWS_REGION}" --name "${EKS_CLUSTER_NAME}" \
  --query "cluster.resourcesVpcConfig.vpcId" --output text)"
AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
if [ -z "${VPC_ID}" ] || [ "${VPC_ID}" = "None" ] || [ -z "${AWS_ACCOUNT_ID}" ] || [ "${AWS_ACCOUNT_ID}" = "None" ]; then
  echo "[ERROR] VPC ID 또는 AWS 계정 ID를 조회하지 못했습니다." >&2
  exit 1
fi
echo "  -> VPC ID 및 AWS 계정 ID 조회 완료 (Public 로그 마스킹)"

register_app_with_account_id() {
  local patch_json vm_ready_ip
  if grep -qE '^[[:space:]]*[^#[:space:]].*podmonitor-' "${REPO_ROOT}/overlays/aws-prod/kustomization.yaml"; then
    vm_ready_ip="$(kubectl -n monitoring get endpoints victoria-metrics -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null || true)"
    if ! kubectl get crd podmonitors.monitoring.coreos.com >/dev/null 2>&1 || [ -z "${vm_ready_ip}" ]; then
      echo "[ERROR] overlays/aws-prod 에 PodMonitor 가 활성화되어 있으나 podmonitors.monitoring.coreos.com CRD 또는 VictoriaMetrics 엔드포인트 준비가 끝나지 않아 vetcore-aws-prod 등록을 중단합니다." >&2
      exit 1
    fi
  fi
  # 최초 등록 시 account_id 패치가 빠진 상태로 Auto-Sync가 돌지 않도록 단일 apply로 원자적 반영
  patch_json="$(jq -nc --arg acct "${AWS_ACCOUNT_ID}" '{
    spec: {
      source: {
        kustomize: {
          patches: [
            {
              target: { kind: "ConfigMap", name: "vetcore-aws-account" },
              patch: ("- op: replace\n  path: /data/account_id\n  value: \"" + $acct + "\"")
            }
          ]
        }
      }
    }
  }')"
  kubectl patch --local -f "${REPO_ROOT}/argocd/eks/vetcore-aws-prod.yaml" --type merge -p "${patch_json}" -o json |
    kubectl apply -f -

  # 기존 환경에서 수동 kustomize.images 패치를 적용했던 이력이 남아 있으면 무조건 제거(멱등·실패 시 중단)
  kubectl -n argocd patch application vetcore-aws-prod --type merge \
    -p '{"spec":{"source":{"kustomize":{"images":null}}}}' >/dev/null
}

echo "[2/4] Helm 저장소 등록 및 최신화"
helm repo add eks https://aws.github.io/eks-charts >/dev/null
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
if [ "${BOOTSTRAP_MODE}" = "helm-only" ]; then
  helm repo add external-secrets https://charts.external-secrets.io >/dev/null
  helm repo add kedacore https://kedacore.github.io/charts >/dev/null
fi
helm repo update >/dev/null

echo "[3/4] AWS Load Balancer Controller (v3.7.0) 및 Argo CD (v10.20.2) 설치"
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --version 3.7.0 \
  -n kube-system \
  --wait --timeout 5m \
  -f "${REPO_ROOT}/platform/aws/lbc/values.yaml" \
  --set "vpcId=${VPC_ID}"

helm upgrade --install argocd argo/argo-cd \
  --version 10.20.2 \
  -n argocd --create-namespace \
  --wait --timeout 5m \
  -f "${REPO_ROOT}/platform/aws/argocd/values.yaml"

# 운영 B안 Argo CD Ingress는 Argo CD 설치 직후 생성하되,
# 실패하더라도 port-forward 우회 접속이 가능하므로 전체 부트스트랩을 중단하지 않음
if ! kubectl apply -f "${REPO_ROOT}/platform/aws/argocd/ingress.yaml"; then
  echo "[WARN] argocd/ingress.yaml 적용 실패 — 운영 ALB SG(vetcore-aws-prod-pri-cmn-sg-alb-ops) 또는 LBC 준비 상태를 확인하세요." >&2
fi

if [ "${BOOTSTRAP_MODE}" = "app-of-apps" ]; then
  echo "[4/4] vetcore-aws-prod 계정 ID 패치 선적용 및 Argo CD App-of-Apps 루트 등록"
  register_app_with_account_id
  kubectl apply -f "${REPO_ROOT}/argocd/eks/root.yaml"
  echo "완료: kubectl get applications -n argocd 로 동기화 상태를 확인하세요."
else
  echo "[4/4] 코어 플랫폼 Helm 직접 설치 (ESO · Karpenter · Rollouts · KEDA · Fluent Bit)"
  helm upgrade --install external-secrets external-secrets/external-secrets \
    --version 2.15.0 -n external-secrets --create-namespace \
    --wait --timeout 5m \
    -f "${REPO_ROOT}/platform/aws/eso/values.yaml"
  kubectl apply -f "${REPO_ROOT}/platform/aws/eso/clustersecretstore.yaml"

  helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
    --version 1.15.3 -n kube-system \
    --wait --timeout 5m \
    -f "${REPO_ROOT}/platform/aws/karpenter/values.yaml"
  kubectl apply -f "${REPO_ROOT}/platform/aws/karpenter/ec2nodeclass.yaml"
  kubectl apply -f "${REPO_ROOT}/platform/aws/karpenter/nodepool.yaml"

  helm upgrade --install argo-rollouts argo/argo-rollouts \
    --version 2.43.12 -n argo-rollouts --create-namespace \
    -f "${REPO_ROOT}/platform/aws/argo-rollouts/values.yaml"

  helm upgrade --install keda kedacore/keda \
    --version 2.21.1 -n keda --create-namespace \
    -f "${REPO_ROOT}/platform/aws/keda/values.yaml"

  helm upgrade --install aws-for-fluent-bit eks/aws-for-fluent-bit \
    --version 0.2.1 -n monitoring --create-namespace \
    -f "${REPO_ROOT}/platform/aws/fluent-bit/values.yaml"

  if [ "${INSTALL_MONITORING}" = "true" ]; then
    bash "${SCRIPT_DIR}/bootstrap-monitoring.sh"
  elif [ "${INSTALL_MONITORING}" = "auto" ]; then
    if awk '!/^[[:space:]]*#/ && /<VICTORIA_METRICS_|<PROMETHEUS_AGENT_RELEASE>/ { found=1 } END { exit !found }' \
      "${SCRIPT_DIR}/victoria-metrics/values.yaml" \
      "${SCRIPT_DIR}/prometheus-agent/values.yaml" \
      "${SCRIPT_DIR}/mysqld-exporter/values.yaml"; then
      echo "[INFO] 모니터링 values.yaml 미치환 자리표시자가 남아 있어 모니터링 설치를 건너뜁니다."
    else
      echo "[+] 모니터링 values 치환 확인 완료 — bootstrap-monitoring.sh 이어서 실행"
      bash "${SCRIPT_DIR}/bootstrap-monitoring.sh"
    fi
  else
    echo "[INFO] INSTALL_MONITORING=false — 모니터링 설치를 건너뜁니다."
  fi

  register_app_with_account_id
  echo "완료: helm list -A 및 kubectl get application -n argocd 를 확인하세요."
fi
