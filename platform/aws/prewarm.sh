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
TIMER_TOKEN_FILE="${STATE_DIR}/restore.token"   # 타이머 소유권: 현재 유효한 타이머의 토큰만 복원 가능
RESTORE_FAILED_FILE="${STATE_DIR}/restore.failed"
LOCK_FILE="${STATE_DIR}/lock"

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

# up 과 down(수동·타이머)이 동시에 minReplicaCount 를 바꾸지 못하게 직렬화
take_lock() {
  mkdir -p "${STATE_DIR}"
  exec 9>"${LOCK_FILE}"
  if command -v flock >/dev/null 2>&1; then
    flock -w 60 9 || die "다른 prewarm 작업이 진행 중입니다 (${LOCK_FILE})"
  fi
}
release_lock() { exec 9>&- 2>/dev/null || true; }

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

cron_ignore_rule_present() {
  local name="$1"
  kubectl -n "${ARGOCD_NAMESPACE}" get application "${ARGOCD_APP}" -o json 2>/dev/null |
    jq -e --arg name "${name}" --arg ns "${NAMESPACE}" '
      [.spec.ignoreDifferences[]? |
        select(.group == "batch" and .kind == "CronJob" and .name == $name and .namespace == $ns and
          ((.jsonPointers // []) | (
            index("/spec/schedule") != null and
            index("/spec/suspend") != null and
            index("/metadata/annotations/vetcore.io~1manual-hold") != null
          )))
      ] | length > 0' >/dev/null 2>&1
}

upsert_cron_ignore_rule() {
  local name="$1" new_list
  new_list="$(kubectl -n "${ARGOCD_NAMESPACE}" get application "${ARGOCD_APP}" -o json |
    jq -c --arg name "${name}" --arg ns "${NAMESPACE}" '
      (.spec.ignoreDifferences // [])
      | map(select((.kind == "CronJob" and .name == $name) | not))
      + [{group: "batch", kind: "CronJob", name: $name, namespace: $ns, jsonPointers: ["/spec/schedule", "/spec/suspend", "/metadata/annotations/vetcore.io~1manual-hold"]}]
    ')" || return 1
  kubectl -n "${ARGOCD_NAMESPACE}" patch application "${ARGOCD_APP}" --type merge \
    -p "{\"spec\":{\"ignoreDifferences\":${new_list}}}" >/dev/null
}

add_ignore_rule() {
  local rule="$1" has_list
  has_list="$(kubectl -n "${ARGOCD_NAMESPACE}" get application "${ARGOCD_APP}" -o jsonpath='{.spec.ignoreDifferences}')"
  if [ -z "${has_list}" ]; then
    kubectl -n "${ARGOCD_NAMESPACE}" patch application "${ARGOCD_APP}" --type json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/ignoreDifferences\",\"value\":[${rule}]}]" >/dev/null
  else
    kubectl -n "${ARGOCD_NAMESPACE}" patch application "${ARGOCD_APP}" --type json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/ignoreDifferences/-\",\"value\":${rule}}]" >/dev/null
  fi
}

check_not_paused() {
  local so paused frozen
  for so in "${WAS_SCALER}" "${WEB_SCALER}"; do
    paused="$(so_field "${so}" '.metadata.annotations.autoscaling\.keda\.sh/paused-replicas' 2>/dev/null || true)"
    if [ -n "${paused}" ]; then
      die "${so} 에 KEDA 일시정지(paused-replicas=${paused})가 걸려 있습니다. 축소 루틴 해제 후 다시 실행하세요"
    fi
    # paused=true 는 현재 파드 수로 고정 → 최소값만 바뀌고 확장은 일어나지 않음 (platform/aws/keda/README.md "잠시 멈추기")
    frozen="$(so_field "${so}" '.metadata.annotations.autoscaling\.keda\.sh/paused' 2>/dev/null || true)"
    if [ "${frozen}" = "true" ]; then
      die "${so} 에 KEDA 일시정지(paused=true)가 걸려 있어 확장이 일어나지 않습니다. 해제 후 다시 실행하세요"
    fi
  done
}

set_min() {
  local so="$1" min="$2"
  # 실패를 호출자에게 돌려줌 (if/|| 안에서는 set -e 가 꺼지므로 명시적으로 반환)
  kubectl -n "${NAMESPACE}" patch scaledobject "${so}" --type merge \
    -p "{\"spec\":{\"minReplicaCount\":${min}}}" >/dev/null || return 1
  log "${so} minReplicaCount=${min}"
}

clear_timer_state() { rm -f "${TIMER_PID_FILE}" "${TIMER_AT_FILE}" "${TIMER_TOKEN_FILE}"; }

# 호출 전 take_lock 필수. 토큰 파일을 먼저 지우므로, 이미 깨어나 실행 중인 이전 타이머도 복원하지 못함
cancel_timer() {
  local pid=""
  [ -f "${TIMER_PID_FILE}" ] && pid="$(cat "${TIMER_PID_FILE}")"
  if [ -f "${TIMER_PID_FILE}" ] || [ -f "${TIMER_TOKEN_FILE}" ]; then
    if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      log "예약된 자동 복원(PID ${pid})을 취소했습니다"
    fi
    clear_timer_state
  fi
}

schedule_restore() {
  local secs="$1" token
  command -v setsid >/dev/null 2>&1 || { echo "[ERROR] setsid 가 없어 자동 복원을 예약할 수 없습니다" >&2; return 1; }
  mkdir -p "${STATE_DIR}"
  token="$(date +%s)-$$-${RANDOM}"
  echo "${token}" > "${TIMER_TOKEN_FILE}" || return 1
  # SSM 세션이 끊겨도 살아 있도록 새 세션(setsid) + HUP 무시(nohup)로 분리
  # 실행 권한에 의존하지 않도록 bash 로 직접 실행 (git 파일 모드가 644로 풀려도 복원 동작)
  # 9>&-: take_lock 의 잠금 파일 핸들(fd 9)을 타이머에 물려주지 않음. 물려주면 타이머가 hold 시간 내내 잠금을 쥐고 있어
  #       수동 down·새 up 이 잠금 대기 후 실패하고, 타이머 자신의 down 도 자기 잠금에 막힘 (flock 은 열린 파일 단위 잠금)
  setsid nohup bash -c "sleep ${secs} && PREWARM_FROM_TIMER=1 PREWARM_TOKEN='${token}' bash '${SCRIPT_PATH}' down" \
    >>"${TIMER_LOG}" 2>&1 < /dev/null 9>&- &
  echo $! > "${TIMER_PID_FILE}" || return 1
  date -d "+${secs} seconds" '+%Y-%m-%d %H:%M:%S' > "${TIMER_AT_FILE}" || return 1
  log "자동 복원 예약: $(cat "${TIMER_AT_FILE}") (로그 ${TIMER_LOG})"
  log "관리 EC2가 재부팅되면 예약이 사라지므로 그 경우 직접 down 을 실행하세요"
}

cmd_setup() {
  require_kubectl
  command -v jq >/dev/null 2>&1 || die "jq 가 없습니다"
  if ignore_rule_present; then
    log "Argo CD ${ARGOCD_APP} 에 ScaledObject minReplicaCount 예외가 이미 있습니다"
  else
    add_ignore_rule '{"group":"keda.sh","kind":"ScaledObject","jsonPointers":["/spec/minReplicaCount"]}'
    ignore_rule_present || die "ScaledObject 예외 반영 확인 실패"
    log "Argo CD ${ARGOCD_APP} 에 ScaledObject /spec/minReplicaCount 예외를 반영했습니다"
  fi

  local cname
  for cname in vetcore-prewarm-up vetcore-prewarm-down; do
    if cron_ignore_rule_present "${cname}"; then
      log "Argo CD ${ARGOCD_APP} 에 CronJob ${cname} 예외가 이미 있습니다"
    else
      upsert_cron_ignore_rule "${cname}" || die "CronJob ${cname} 예외 반영 실패"
      cron_ignore_rule_present "${cname}" || die "CronJob ${cname} 예외 반영 확인 실패"
      log "Argo CD ${ARGOCD_APP} 에 CronJob ${cname} (/spec/schedule, /spec/suspend, manual-hold) 예외를 반영했습니다"
    fi
  done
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
  if command -v jq >/dev/null 2>&1; then
    (cron_ignore_rule_present vetcore-prewarm-up && cron_ignore_rule_present vetcore-prewarm-down) ||
      die "Argo CD CronJob 예외(/spec/schedule, /spec/suspend, manual-hold)가 없습니다. 먼저 'prewarm.sh setup' 을 실행하세요"
  fi
  check_not_paused

  local was_max web_max
  was_max="$(so_field "${WAS_SCALER}" '.spec.maxReplicaCount')"
  web_max="$(so_field "${WEB_SCALER}" '.spec.maxReplicaCount')"
  [ "${was}" -ge "${WAS_BASE_MIN}" ] && [ "${was}" -le "${was_max}" ] ||
    die "--was 는 ${WAS_BASE_MIN}~${was_max} 범위여야 합니다 (상한은 KEDA maxReplicaCount = Hikari 연결 예산)"
  [ "${web}" -ge "${WEB_BASE_MIN}" ] && [ "${web}" -le "${web_max}" ] ||
    die "--web 는 ${WEB_BASE_MIN}~${web_max} 범위여야 합니다"

  take_lock
  local prev_was prev_web
  prev_was="$(so_field "${WAS_SCALER}" '.spec.minReplicaCount')"
  prev_web="$(so_field "${WEB_SCALER}" '.spec.minReplicaCount')"

  # 대기 중인 자동 prewarm-up/down CronJob 조회 후 중지 및 수동 hold 소유권 표시
  # 09:30 일일 sync 가 수동 hold(custom --was/--web, --hold)를 덮어쓰지 않도록 vetcore.io/manual-hold="true" 기록
  # NotFound 외 조회 오류·패치 실패 시 즉시 중단, 롤백 시에는 기존 suspend·manual-hold 상태로 복구
  local prev_up_suspend="" prev_up_hold="" prev_down_suspend="" prev_down_hold="" cj out rc cur cur_hold
  restore_one_cron() {
    local name="$1" susp="$2" hold="$3"
    [ -n "${susp}" ] || return 0
    kubectl -n "${NAMESPACE}" patch cronjob "${name}" --type merge \
      -p "{\"metadata\":{\"annotations\":{\"vetcore.io/manual-hold\":\"${hold}\"}},\"spec\":{\"suspend\":${susp}}}" \
      >/dev/null 2>&1 ||
      echo "[WARN] ${name} 복구(suspend=${susp}, manual-hold=${hold}) 실패" >&2
  }
  restore_cron_state() {
    restore_one_cron vetcore-prewarm-up "${prev_up_suspend}" "${prev_up_hold}"
    restore_one_cron vetcore-prewarm-down "${prev_down_suspend}" "${prev_down_hold}"
  }
  for cj in vetcore-prewarm-up vetcore-prewarm-down; do
    out="$(kubectl -n "${NAMESPACE}" get cronjob "${cj}" -o jsonpath='{.spec.suspend}{"\t"}{.metadata.annotations.vetcore\.io/manual-hold}' 2>&1)" && rc=0 || rc=$?
    if [ "${rc}" -ne 0 ]; then
      case "${out}" in
        *NotFound*|*"not found"*) continue ;;
        *) restore_cron_state; die "CronJob ${cj} 조회 실패: ${out}" ;;
      esac
    fi
    IFS=$'\t' read -r cur cur_hold <<< "${out}"
    cur="${cur:-false}"
    cur_hold="${cur_hold:-false}"
    if [ "${cur}" != "true" ] || [ "${cur_hold}" != "true" ]; then
      if ! kubectl -n "${NAMESPACE}" patch cronjob "${cj}" --type merge \
        -p '{"metadata":{"annotations":{"vetcore.io/manual-hold":"true"}},"spec":{"suspend":true}}' >/dev/null; then
        restore_cron_state
        die "자동 ${cj} 중지(suspend) 및 수동 hold 표시 실패 — 수동 확장을 중단합니다"
      fi
      log "자동 ${cj} 을 중지(suspend)하고 수동 hold 소유권을 표시했습니다"
    fi
    if [ "${cj}" = "vetcore-prewarm-up" ]; then
      prev_up_suspend="${cur}"
      prev_up_hold="${cur_hold}"
    else
      prev_down_suspend="${cur}"
      prev_down_hold="${cur_hold}"
    fi
  done

  # 이전 수동 예약(타이머) 무효화
  cancel_timer

  log "사전 확장 시작: WAS ${was}개, WEB ${web}개 (앱 노드 현재 $(app_nodes)대)"
  rollback() {
    set_min "${WAS_SCALER}" "${prev_was:-${WAS_BASE_MIN}}" || true
    set_min "${WEB_SCALER}" "${prev_web:-${WEB_BASE_MIN}}" || true
    restore_cron_state
    if [ "${prev_down_suspend}" = "false" ]; then
      log "이전 자동 vetcore-prewarm-down(suspend=false)을 복구했습니다"
    elif [ "${prev_was:-0}" -gt "${WAS_BASE_MIN}" ] || [ "${prev_web:-0}" -gt "${WEB_BASE_MIN}" ]; then
      echo "[WARN] 이전 사전 확장 값(WAS ${prev_was}, WEB ${prev_web})으로 되돌렸지만 자동 복원 예약은 없습니다. 'prewarm.sh down' 을 실행하세요" >&2
    fi
    die "$1"
  }
  set_min "${WAS_SCALER}" "${was}" || rollback "WAS minReplicaCount 변경 실패"
  set_min "${WEB_SCALER}" "${web}" || rollback "WEB minReplicaCount 변경 실패. WAS 를 이전 값으로 되돌렸습니다"

  if [ "${hold_s}" -gt 0 ]; then
    schedule_restore "${hold_s}" || { clear_timer_state; rollback "자동 복원 예약 실패. 변경을 되돌렸습니다"; }
  else
    log "--hold 0: 자동 복원 없음(이전 예약도 취소됨). 피크가 끝나면 반드시 'prewarm.sh down' 을 실행하세요 (노드 비용 지속)"
  fi
  rm -f "${RESTORE_FAILED_FILE}"
  # Ready 대기(최대 timeout) 동안 타이머·down 이 막히지 않도록 잠금 해제
  release_lock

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
  take_lock
  if [ "${PREWARM_FROM_TIMER:-0}" = "1" ]; then
    # 타이머 소유권 확인: 그 사이 새 up 이 예약을 바꿨다면(토큰 불일치) 이 타이머는 아무것도 하지 않음
    local current=""
    [ -f "${TIMER_TOKEN_FILE}" ] && current="$(cat "${TIMER_TOKEN_FILE}")"
    if [ -z "${PREWARM_TOKEN:-}" ] || [ "${current}" != "${PREWARM_TOKEN}" ]; then
      log "이전 예약의 타이머라 복원을 건너뜁니다 (현재 예약이 새 up 으로 바뀜)"
      return 0
    fi
    log "자동 복원 실행"
  else
    cancel_timer
  fi
  local ok=1 cj out rc
  set_min "${WAS_SCALER}" "${WAS_BASE_MIN}" || { echo "[ERROR] ${WAS_SCALER} 복원 실패" >&2; ok=0; }
  set_min "${WEB_SCALER}" "${WEB_BASE_MIN}" || { echo "[ERROR] ${WEB_SCALER} 복원 실패" >&2; ok=0; }
  if [ "${ok}" -eq 1 ]; then
    for cj in vetcore-prewarm-up vetcore-prewarm-down; do
      out="$(kubectl -n "${NAMESPACE}" patch cronjob "${cj}" --type merge \
        -p '{"metadata":{"annotations":{"vetcore.io/manual-hold":"false"}}}' 2>&1)" && rc=0 || rc=$?
      if [ "${rc}" -ne 0 ]; then
        case "${out}" in
          *NotFound*|*"not found"*) ;;
          *) echo "[ERROR] ${cj} manual-hold 해제 실패: ${out}" >&2; ok=0 ;;
        esac
      fi
    done
  fi
  if [ "${ok}" -ne 1 ]; then
    # 실패 사실을 남겨 status 에 표시 (타이머 예약 기록은 지우지 않음)
    date '+%Y-%m-%d %H:%M:%S' > "${RESTORE_FAILED_FILE}"
    die "평시 값 복원이 일부 실패했습니다. 'prewarm.sh down' 을 다시 실행하세요"
  fi
  clear_timer_state
  rm -f "${RESTORE_FAILED_FILE}"
  log "평시 값(WAS ${WAS_BASE_MIN}, WEB ${WEB_BASE_MIN})으로 복원. 실제 축소는 HPA 안정화(300초) 이후 점진 진행"
}

cmd_status() {
  require_kubectl
  local so
  for so in "${WAS_SCALER}" "${WEB_SCALER}"; do
    echo "${so}: min $(so_field "${so}" '.spec.minReplicaCount') / max $(so_field "${so}" '.spec.maxReplicaCount')"
  done
  echo "WAS Ready $(ready_of "${WAS_WORKLOAD}"), WEB Ready $(ready_of "${WEB_WORKLOAD}"), 앱 노드 $(app_nodes)대"
  if [ -f "${RESTORE_FAILED_FILE}" ]; then
    echo "자동 복원: 실패($(cat "${RESTORE_FAILED_FILE}")) → 'prewarm.sh down' 을 다시 실행하세요"
  elif [ -f "${TIMER_PID_FILE}" ] && kill -0 "$(cat "${TIMER_PID_FILE}")" 2>/dev/null; then
    echo "자동 복원 예정: $(cat "${TIMER_AT_FILE}")"
  elif [ -f "${TIMER_AT_FILE}" ]; then
    echo "자동 복원: 예약 기록($(cat "${TIMER_AT_FILE}"))은 있으나 타이머 프로세스가 없습니다(재부팅 등) → 'prewarm.sh down' 을 직접 실행하세요"
  else
    echo "자동 복원 예정: 없음"
  fi
  if ignore_rule_present && { ! command -v jq >/dev/null 2>&1 || { cron_ignore_rule_present vetcore-prewarm-up && cron_ignore_rule_present vetcore-prewarm-down; }; }; then
    echo "Argo CD 예외: 있음"
  else
    echo "Argo CD 예외: 없음 또는 보정 필요 (setup 필요)"
  fi
}

case "${1:-help}" in
  setup) shift; cmd_setup "$@" ;;
  up) shift; cmd_up "$@" ;;
  down) shift; cmd_down "$@" ;;
  status) shift; cmd_status "$@" ;;
  help|-h|--help) usage ;;
  *) usage; exit 1 ;;
esac
