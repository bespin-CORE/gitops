#!/usr/bin/env bash
# ==============================================================================
# VetCore EKS 플랫폼 1회 부트스트랩 스크립트 (관리형 EC2 SSM 실행용)
# - 역할 1: aws eks update-kubeconfig 및 VPC ID 동적 조회 (<VPC_ID> 하드코딩 방지)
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

echo "[1/4] kubeconfig 갱신, VPC ID·계정 ID 동적 조회 (${EKS_CLUSTER_NAME})"
aws eks update-kubeconfig --region "${AWS_REGION}" --name "${EKS_CLUSTER_NAME}" >/dev/null
VPC_ID="$(aws eks describe-cluster --region "${AWS_REGION}" --name "${EKS_CLUSTER_NAME}" \
  --query "cluster.resourcesVpcConfig.vpcId" --output text)"
AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
echo "  -> VPC ID 및 AWS 계정 ID 조회 완료 (Public 로그 마스킹)"

register_app_with_account_id() {
  kubectl apply -f "${REPO_ROOT}/argocd/eks/vetcore-aws-prod.yaml"
  local patch_json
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
  kubectl -n argocd patch application vetcore-aws-prod --type merge -p "${patch_json}"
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
  -f "${REPO_ROOT}/platform/aws/lbc/values.yaml" \
  --set "vpcId=${VPC_ID}"

helm upgrade --install argocd argo/argo-cd \
  --version 10.20.2 \
  -n argocd --create-namespace \
  --wait --timeout 5m \
  -f "${REPO_ROOT}/platform/aws/argocd/values.yaml"

if [ "${BOOTSTRAP_MODE}" = "app-of-apps" ]; then
  if [ ! -f "${REPO_ROOT}/argocd/eks/root.yaml" ]; then
    echo "[ERROR] argocd/eks/root.yaml 이 아직 없으므로 BOOTSTRAP_MODE=helm-only 를 사용하세요." >&2
    exit 1
  fi
  echo "[4/4] vetcore-aws-prod 계정 ID 패치 선적용 및 Argo CD App-of-Apps 루트 등록"
  register_app_with_account_id
  kubectl apply -f "${REPO_ROOT}/argocd/eks/root.yaml"
  echo "완료: kubectl get applications -n argocd 로 동기화 상태를 확인하세요."
elif [ "${BOOTSTRAP_MODE}" = "helm-only" ]; then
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

  register_app_with_account_id
  echo "완료: helm list -A 및 kubectl get application -n argocd 를 확인하세요."
else
  echo "[ERROR] 지원하지 않는 BOOTSTRAP_MODE=${BOOTSTRAP_MODE} (app-of-apps 또는 helm-only)" >&2
  exit 1
fi
