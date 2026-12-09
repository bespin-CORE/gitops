#!/usr/bin/env bash
# ==============================================================================
# VetCore GKE 플랫폼 1회 부트스트랩 스크립트 (GCP 관리 VM 실행용)
# - 대상: GKE Pilot Light (np-system 1대 기준, Argo CD + ESO 2종만 설치)
# - 역할:
#   1) 프라이빗 엔드포인트(--internal-ip) kubeconfig 갱신 및 필수 값 검증
#   2) Argo CD(v10.20.2) · ESO(v2.15.0) Helm 설치 (Workload Identity SA 주입)
#   3) argocd/gke/vetcore-gcp-prod.yaml 에 GCP 프로젝트 ID(ConfigMap·SecretStore·백업 SA)만
#      원자적으로 패치해 등록 (자리표시자 상태로 Auto-Sync 실행 방지)
#      - 이미지 태그는 주입하지 않음: overlays/gcp-prod newTag(Git, app CI 갱신)가 단일 기준
#      - 이미지 경로의 프로젝트 ID 는 overlay replacements 가 ConfigMap(vetcore-gcp-project)으로 치환
#
# 사용 예:
#   GCP_PROJECT_ID=<프로젝트ID> ./platform/gcp/bootstrap-gke.sh
# ==============================================================================
set -euo pipefail
export HOME="${HOME:-/root}"

GKE_CLUSTER_NAME="${GKE_CLUSTER_NAME:-vetcore-gcp-prod-pri-app-gke}"
GKE_ZONE="${GKE_ZONE:-asia-northeast3-a}"
GCP_PROJECT_ID="${GCP_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

for cmd in gcloud kubectl helm jq; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "[ERROR] 필수 명령어가 없습니다: ${cmd}" >&2
    exit 1
  fi
done

if [ -z "${GCP_PROJECT_ID}" ] || [ "${GCP_PROJECT_ID}" = "(unset)" ] || [ "${GCP_PROJECT_ID}" = "<GCP_PROJECT_ID>" ]; then
  echo "[ERROR] GCP_PROJECT_ID 환경변수를 지정하세요 (예: GCP_PROJECT_ID=my-project $0)." >&2
  exit 1
fi

echo "[1/4] GKE 프라이빗 엔드포인트 kubeconfig 갱신 (${GKE_CLUSTER_NAME} / ${GKE_ZONE})"
gcloud container clusters get-credentials "${GKE_CLUSTER_NAME}" \
  --zone "${GKE_ZONE}" \
  --project "${GCP_PROJECT_ID}" \
  --internal-ip >/dev/null

echo "[2/4] Helm 저장소 등록 및 최신화"
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
helm repo add external-secrets https://charts.external-secrets.io >/dev/null
helm repo update >/dev/null

echo "[3/4] Argo CD (v10.20.2) 및 ESO (v2.15.0) Helm 설치"
helm upgrade --install argocd argo/argo-cd \
  --version 10.20.2 \
  -n argocd --create-namespace \
  --wait --timeout 5m \
  -f "${REPO_ROOT}/platform/gcp/argocd/values.yaml"

helm upgrade --install external-secrets external-secrets/external-secrets \
  --version 2.15.0 \
  -n external-secrets --create-namespace \
  --wait --timeout 5m \
  -f "${REPO_ROOT}/platform/gcp/eso/values.yaml" \
  --set "serviceAccount.annotations.iam\.gke\.io/gcp-service-account=vetcore-prod-eso@${GCP_PROJECT_ID}.iam.gserviceaccount.com"

echo "[4/4] vetcore-gcp-prod Application 등록 (GCP 프로젝트 ID 주입, 이미지 태그는 Git newTag)"
patch_json="$(jq -nc \
  --arg proj "${GCP_PROJECT_ID}" \
  --arg backup_sa "vetcore-prod-dr-dbbackup@${GCP_PROJECT_ID}.iam.gserviceaccount.com" \
  '{
    spec: {
      source: {
        kustomize: {
          patches: [
            {
              target: { kind: "ConfigMap", name: "vetcore-gcp-project" },
              patch: ("- op: replace\n  path: /data/project_id\n  value: \"" + $proj + "\"")
            },
            {
              target: { kind: "SecretStore", name: "gcp-secretmanager" },
              patch: ("- op: replace\n  path: /spec/provider/gcpsm/projectID\n  value: " + $proj)
            },
            {
              target: { kind: "ServiceAccount", name: "vetcore-db-backup" },
              patch: ("- op: replace\n  path: /metadata/annotations/iam.gke.io~1gcp-service-account\n  value: " + $backup_sa)
            }
          ]
        }
      }
    }
  }')"

kubectl patch --local -f "${REPO_ROOT}/argocd/gke/vetcore-gcp-prod.yaml" --type merge -p "${patch_json}" -o json |
  kubectl apply -f -

# 이전 방식(kustomize.images 로 이미지·태그 주입) 흔적 제거 → Git newTag 가 무시되는 문제(R24) 방지 (멱등)
kubectl -n argocd patch application vetcore-gcp-prod --type merge \
  -p '{"spec":{"source":{"kustomize":{"images":null}}}}' >/dev/null

echo "완료: kubectl get pods -A && kubectl get application -n argocd && kubectl get secretstore,externalsecret -n vetcore-prod 로 확인하세요."
