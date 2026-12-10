#!/usr/bin/env bash
# ==============================================================================
# VetCore 예약 오픈 사전 확장 스크립트 (관리형 EC2 SSM 실행용)
# - 목적: 예약 오픈 전에 WAS·WEB 최소 개수(KEDA minReplicaCount)를 미리 올려, 오픈 시각에는 노드 기동·JVM 기동·
#         StartupWarmup·DB 커넥션 연결이 끝난 파드가 트래픽을 받게 함 (오픈 시각이 바뀌므로 cron 대신 수동 실행)
# - 실행 시점: 오픈 15분 전 권장 (Karpenter 노드 기동 약 1분 + WAS 기동·워밍업 + 여유)
# - 원리: ScaledObject minReplicaCount 변경 → KEDA가 HPA 최소값 갱신 → 파드 Pending → Karpenter 노드 생성
# - 되돌리기: --hold 시간이 지나면 백그라운드 타이머가 평시 값으로 자동 복원(기본 60분). 즉시 복원은 down
#             최소값을 내려도 실제 축소는 HPA scaleDown 안정화(300초)·cooldown 이후 점진적으로 진행
# - 선행 조건: Argo CD Application(vetcore-aws-prod)에 ScaledObject /spec/minReplicaCount ignoreDifferences 반영
#              (없으면 selfHeal이 몇 분 안에 Git 값으로 되돌림 → `prewarm.sh setup` 으로 1회 반영)
#
# 사용법:
#   prewarm.sh setup                               # Argo CD 예외(ignoreDifferences) 라이브 1회 반영 (멱등)
#   prewarm.sh up [--was N] [--web N] [--hold 60m] [--timeout 15m] [--no-wait]
#   prewarm.sh down                                # 즉시 평시 값으로 복원 + 예약된 자동 복원 취소
#   prewarm.sh status                              # 현재 최소/최대, Ready 수, 앱 노드 수, 자동 복원 예정 시각
# ==============================================================================
set -euo pipefail

NAMESPACE="${NAMESPACE:-vetcore-prod}"
ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
ARGOCD_APP="${ARGOCD_APP:-vetcore-aws-prod}"
WAS_SCALER="${WAS_SCALER:-vetcore-was-scaler}"
WEB_SCALER="${WEB_SCALER:-vetcore-web-scaler}"
WAS_WORKLOAD="${WAS_WORKLOAD:-rollout/vetcore-was}"
WEB_WORKLOAD="${WEB_WORKLOAD:-deployment/vetcore-web}"

# 평시 값: overlays/aws-prod/scaledobject-{was,web}.yaml 의 minReplicaCount 와 같아야 함
WAS_BASE_MIN="${WAS_BASE_MIN:-2}"
WEB_BASE_MIN="${WEB_BASE_MIN:-2}"
# 사전 확장 기본값: WAS 8 x Hikari 20 = 160 연결 (RDS max_connections 633 이내), WEB 4
WAS_PREWARM_DEFAULT="${WAS_PREWARM_DEFAULT:-8}"
WEB_PREWARM_DEFAULT="${WEB_PREWARM_DEFAULT:-4}"

STATE_DIR="${PREWARM_STATE_DIR:-${HOME:-/tmp}/.vetcore-prewarm}"
TIMER_PID_FILE="${STATE_DIR}/restore.pid"
TIMER_AT_FILE="${STATE_DIR}/restore.at"
TIMER_LOG="${STATE_DIR}/restore.log"

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

log() { echo "[$(date '+%H:%M:%S')] $*"; }
die() { echo "[ERROR] $*" >&2; exit 1; }

usage() {
  sed -n '/^# 사용법:/,/^# =====/p' "${SCRIPT_PATH}" | sed '$d' | sed 's/^# \{0,1\}//'
}

require_kubectl() {
  command -v kubectl >/dev/null 2>&1 || die "kubectl 이 없습니다"
  kubectl -n "${NAMESPACE}" get scaledobject "${WAS_SCALER}" >/dev/null 2>&1 ||
    die "ScaledObject ${NAMESPACE}/${WAS_SCALER} 를 찾을 수 없습니다 (kubeconfig·클러스터 확인)"
}

# "90", "90s", "15m", "2h" → 초
to_seconds() {
  local v="$1"
  [[ "${v}" =~ ^[0-9]+[smh]?$ ]] || { echo "invalid"; return; }
  case "${v}" in
    *h) echo $(( ${v%h} * 3600 )) ;;
    *m) echo $(( ${v%m} * 60 )) ;;
    *s) echo "${v%s}" ;;
    *) echo "${v}" ;;
  esac
}

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }

so_field() { kubectl -n "${NAMESPACE}" get scaledobject "$1" -o jsonpath="{$2}"; }

ready_of() {
  local r
  r="$(kubectl -n "${NAMESPACE}" get "$1" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  echo "${r:-0}"
}

app_nodes() {
  kubectl get nodes -l node-role=app --no-headers 2>/dev/null | wc -l | tr -d ' '
}

ignore_rule_present() {
  kubectl -n "${ARGOCD_NAMESPACE}" get application "${ARGOCD_APP}" \
    -o jsonpath='{range .spec.ignoreDifferences[?(@.kind=="ScaledObject")]}{.jsonPointers}{"\n"}{end}' 2>/dev/null |
    grep -q '/spec/minReplicaCount'
}

check_not_paused() {
  local so paused
  for so in "${WAS_SCALER}" "${WEB_SCALER}"; do
    paused="$(so_field "${so}" '.metadata.annotations.autoscaling\.keda\.sh/paused-replicas' 2>/dev/null || true)"
    if [ -n "${paused}" ]; then
      die "${so} 에 KEDA 일시정지(paused-replicas=${paused})가 걸려 있습니다. 축소 루틴 해제 후 다시 실행하세요"
    fi
  done
}

set_min() {
  local so="$1" min="$2"
  kubectl -n "${NAMESPACE}" patch scaledobject "${so}" --type merge \
    -p "{\"spec\":{\"minReplicaCount\":${min}}}" >/dev/null
  log "${so} minReplicaCount=${min}"
}

cancel_timer() {
  if [ -f "${TIMER_PID_FILE}" ]; then
    local pid
    pid="$(cat "${TIMER_PID_FILE}")"
    if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      log "예약된 자동 복원(PID ${pid})을 취소했습니다"
    fi
    rm -f "${TIMER_PID_FILE}" "${TIMER_AT_FILE}"
  fi
}

schedule_restore() {
  local secs="$1"
  mkdir -p "${STATE_DIR}"
  cancel_timer
  # SSM 세션이 끊겨도 살아 있도록 새 세션(setsid) + HUP 무시(nohup)로 분리
  setsid nohup bash -c "sleep ${secs} && PREWARM_FROM_TIMER=1 '${SCRIPT_PATH}' down" \
    >>"${TIMER_LOG}" 2>&1 < /dev/null &
  echo $! > "${TIMER_PID_FILE}"
  date -d "+${secs} seconds" '+%Y-%m-%d %H:%M:%S' > "${TIMER_AT_FILE}"
  log "자동 복원 예약: $(cat "${TIMER_AT_FILE}") (로그 ${TIMER_LOG})"
  log "관리 EC2가 재부팅되면 예약이 사라지므로 그 경우 직접 down 을 실행하세요"
}

cmd_setup() {
  require_kubectl
  if ignore_rule_present; then
    log "Argo CD ${ARGOCD_APP} 에 ScaledObject minReplicaCount 예외가 이미 있습니다"
    return
  fi
  local has_list
  has_list="$(kubectl -n "${ARGOCD_NAMESPACE}" get application "${ARGOCD_APP}" -o jsonpath='{.spec.ignoreDifferences}')"
  local rule='{"group":"keda.sh","kind":"ScaledObject","jsonPointers":["/spec/minReplicaCount"]}'
  if [ -z "${has_list}" ]; then
    kubectl -n "${ARGOCD_NAMESPACE}" patch application "${ARGOCD_APP}" --type json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/ignoreDifferences\",\"value\":[${rule}]}]" >/dev/null
  else
    kubectl -n "${ARGOCD_NAMESPACE}" patch application "${ARGOCD_APP}" --type json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/ignoreDifferences/-\",\"value\":${rule}}]" >/dev/null
  fi
  ignore_rule_present || die "예외 반영 확인 실패"
  log "Argo CD ${ARGOCD_APP} 에 ScaledObject /spec/minReplicaCount 예외를 반영했습니다"
}

cmd_up() {
  local was="${WAS_PREWARM_DEFAULT}" web="${WEB_PREWARM_DEFAULT}" hold="60m" timeout="15m" wait=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --was) was="${2:-}"; shift 2 ;;
      --web) web="${2:-}"; shift 2 ;;
      --hold) hold="${2:-}"; shift 2 ;;
      --timeout) timeout="${2:-}"; shift 2 ;;
      --no-wait) wait=0; shift ;;
      *) die "알 수 없는 옵션: $1 (prewarm.sh help 참고)" ;;
    esac
  done
  is_uint "${was}" && is_uint "${web}" || die "--was, --web 는 0 이상의 정수여야 합니다"
  local hold_s timeout_s
  hold_s="$(to_seconds "${hold}")"; timeout_s="$(to_seconds "${timeout}")"
  is_uint "${hold_s}" && is_uint "${timeout_s}" || die "--hold, --timeout 형식: 90s, 15m, 2h"

  require_kubectl
  ignore_rule_present || die "Argo CD 예외가 없어 selfHeal이 값을 되돌립니다. 먼저 'prewarm.sh setup' 을 실행하세요"
  check_not_paused

  local was_max web_max
  was_max="$(so_field "${WAS_SCALER}" '.spec.maxReplicaCount')"
  web_max="$(so_field "${WEB_SCALER}" '.spec.maxReplicaCount')"
  [ "${was}" -ge "${WAS_BASE_MIN}" ] && [ "${was}" -le "${was_max}" ] ||
    die "--was 는 ${WAS_BASE_MIN}~${was_max} 범위여야 합니다 (상한은 KEDA maxReplicaCount = Hikari 연결 예산)"
  [ "${web}" -ge "${WEB_BASE_MIN}" ] && [ "${web}" -le "${web_max}" ] ||
    die "--web 는 ${WEB_BASE_MIN}~${web_max} 범위여야 합니다"

  log "사전 확장 시작: WAS ${was}개, WEB ${web}개 (앱 노드 현재 $(app_nodes)대)"
  set_min "${WAS_SCALER}" "${was}"
  set_min "${WEB_SCALER}" "${web}"

  if [ "${hold_s}" -gt 0 ]; then
    schedule_restore "${hold_s}"
  else
    log "--hold 0: 자동 복원 없음. 피크가 끝나면 반드시 'prewarm.sh down' 을 실행하세요 (노드 비용 지속)"
  fi

  [ "${wait}" -eq 1 ] || { log "--no-wait: Ready 대기 없이 종료"; return; }

  local start now was_ready web_ready
  start="$(date +%s)"
  while :; do
    was_ready="$(ready_of "${WAS_WORKLOAD}")"
    web_ready="$(ready_of "${WEB_WORKLOAD}")"
    now="$(date +%s)"
    log "WAS Ready ${was_ready}/${was}, WEB Ready ${web_ready}/${web}, 앱 노드 $(app_nodes)대, 경과 $(( now - start ))초"
    if [ "${was_ready}" -ge "${was}" ] && [ "${web_ready}" -ge "${web}" ]; then
      log "사전 확장 완료 ($(( now - start ))초). 오픈 전까지 유지됩니다"
      return
    fi
    if [ $(( now - start )) -ge "${timeout_s}" ]; then
      log "[WARN] ${timeout} 안에 Ready 미도달. Pending 원인 확인:"
      kubectl -n "${NAMESPACE}" get pods -l 'app in (vetcore-was,vetcore-web)' --field-selector status.phase=Pending 2>/dev/null || true
      kubectl get nodeclaims 2>/dev/null || true
      exit 2
    fi
    sleep 10
  done
}

cmd_down() {
  require_kubectl
  # 타이머가 스스로 down 을 부른 경우에는 자기 자신을 죽이지 않도록 파일만 정리
  if [ "${PREWARM_FROM_TIMER:-0}" = "1" ]; then
    rm -f "${TIMER_PID_FILE}" "${TIMER_AT_FILE}"
    log "자동 복원 실행"
  else
    cancel_timer
  fi
  set_min "${WAS_SCALER}" "${WAS_BASE_MIN}"
  set_min "${WEB_SCALER}" "${WEB_BASE_MIN}"
  log "평시 값(WAS ${WAS_BASE_MIN}, WEB ${WEB_BASE_MIN})으로 복원. 실제 축소는 HPA 안정화(300초) 이후 점진 진행"
}

cmd_status() {
  require_kubectl
  local so
  for so in "${WAS_SCALER}" "${WEB_SCALER}"; do
    echo "${so}: min $(so_field "${so}" '.spec.minReplicaCount') / max $(so_field "${so}" '.spec.maxReplicaCount')"
  done
  echo "WAS Ready $(ready_of "${WAS_WORKLOAD}"), WEB Ready $(ready_of "${WEB_WORKLOAD}"), 앱 노드 $(app_nodes)대"
  if [ -f "${TIMER_PID_FILE}" ] && kill -0 "$(cat "${TIMER_PID_FILE}")" 2>/dev/null; then
    echo "자동 복원 예정: $(cat "${TIMER_AT_FILE}")"
  else
    echo "자동 복원 예정: 없음"
  fi
  if ignore_rule_present; then echo "Argo CD 예외: 있음"; else echo "Argo CD 예외: 없음 (setup 필요)"; fi
}

case "${1:-help}" in
  setup) shift; cmd_setup "$@" ;;
  up) shift; cmd_up "$@" ;;
  down) shift; cmd_down "$@" ;;
  status) shift; cmd_status "$@" ;;
  help|-h|--help) usage ;;
  *) usage; exit 1 ;;
esac
