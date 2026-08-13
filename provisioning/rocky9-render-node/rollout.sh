#!/usr/bin/env bash
#
# Flow Postproduction - rollout van de render node install over de farm
#
# Kopieert deze map naar elke node en draait daar install-render-node.sh.
# Meerdere nodes tegelijk, elk met een eigen logbestand. Draait vanaf je
# werkstation of de eerste node, niet als root.
#
#   ./rollout.sh --nodes nodes.txt --dry-run
#   ./rollout.sh --nodes nodes.txt --parallel 4
#   ./rollout.sh --nodes nodes.txt --verify-only
#
# Vereist: ssh key-based login naar de nodes met een account dat sudo mag.
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SELF="${BASH_SOURCE[0]}"

NODES_FILE="${SCRIPT_DIR}/nodes.txt"
PARALLEL=4
SSH_USER="${USER:-root}"
REMOTE_DIR="/var/tmp/flow-render-node"
DRY_RUN=false
VERIFY_ONLY=false
KEEP_CONFIG=false
INSTALL_ARGS=""
LOCAL_LOG_DIR="${SCRIPT_DIR}/logs/$(date +%Y%m%d-%H%M%S)"

readonly C_RESET=$'\033[0m' C_RED=$'\033[31m' C_GREEN=$'\033[32m'
readonly C_YELLOW=$'\033[33m' C_BLUE=$'\033[34m' C_DIM=$'\033[2m'

log()      { printf '%s[%s] %s%s\n' "$C_DIM" "$(date '+%H:%M:%S')" "$*" "$C_RESET"; }
log_step() { printf '%s[%s] ==> %s%s\n' "$C_BLUE" "$(date '+%H:%M:%S')" "$*" "$C_RESET"; }
log_ok()   { printf '%s[%s] OK   %s%s\n' "$C_GREEN" "$(date '+%H:%M:%S')" "$*" "$C_RESET"; }
log_warn() { printf '%s[%s] LET OP %s%s\n' "$C_YELLOW" "$(date '+%H:%M:%S')" "$*" "$C_RESET" >&2; }
log_err()  { printf '%s[%s] FOUT %s%s\n' "$C_RED" "$(date '+%H:%M:%S')" "$*" "$C_RESET" >&2; }

die() { log_err "$*"; exit 1; }

usage() {
  cat <<USAGE
rollout.sh - verdeelt de render node install over de farm

  --nodes <bestand>   lijst met hostnames, een per regel (default: nodes.txt)
  --parallel <n>      hoeveel nodes tegelijk (default: 4)
  --user <naam>       ssh-gebruiker (default: \$USER)
  --args "<opties>"   extra opties door te geven aan install-render-node.sh
  --dry-run           draait de installer op elke node met --dry-run
  --verify-only       alleen verify-node.sh draaien, niets installeren
  --keep-config       node-config.env op de node laten staan na afloop
  --help              dit bericht

Doe altijd eerst een --dry-run over de hele lijst, daarna een echte run op
een enkele node, en pas dan de rest.
USAGE
}

# ---------------------------------------------------------------------------
# Werk per node. Wordt via xargs opnieuw aangeroepen, vandaar de __node mode.
# ---------------------------------------------------------------------------

SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new
          -o ConnectTimeout=15 -o ServerAliveInterval=30)

node_work() {
  local node=$1

  printf '=== %s | start %s ===\n' "$node" "$(date '+%F %T')"

  if ! ssh "${SSH_OPTS[@]}" "${SSH_USER}@${node}" true; then
    printf 'ssh niet bereikbaar\n'
    return 1
  fi

  printf -- '--- kopieren naar %s:%s ---\n' "$node" "$REMOTE_DIR"
  ssh "${SSH_OPTS[@]}" "${SSH_USER}@${node}" "mkdir -p ${REMOTE_DIR}"
  # node-config.env bevat secrets: alleen leesbaar voor de eigenaar.
  rsync -az --delete \
    --exclude 'logs/' --exclude '.git/' \
    --chmod=F600,D700 \
    -e "ssh ${SSH_OPTS[*]}" \
    "${SCRIPT_DIR}/" "${SSH_USER}@${node}:${REMOTE_DIR}/"
  ssh "${SSH_OPTS[@]}" "${SSH_USER}@${node}" "chmod 0700 ${REMOTE_DIR}/*.sh"

  if [[ $VERIFY_ONLY == false ]]; then
    printf -- '--- installeren op %s ---\n' "$node"
    local install_cmd="sudo ${REMOTE_DIR}/install-render-node.sh --config ${REMOTE_DIR}/node-config.env --yes ${INSTALL_ARGS}"
    [[ $DRY_RUN == true ]] && install_cmd+=" --dry-run"
    ssh "${SSH_OPTS[@]}" "${SSH_USER}@${node}" "$install_cmd"
  fi

  if [[ $DRY_RUN == false ]]; then
    printf -- '--- health check %s ---\n' "$node"
    ssh "${SSH_OPTS[@]}" "${SSH_USER}@${node}" \
      "sudo ${REMOTE_DIR}/verify-node.sh --config ${REMOTE_DIR}/node-config.env"
  fi

  if [[ $KEEP_CONFIG == false ]]; then
    ssh "${SSH_OPTS[@]}" "${SSH_USER}@${node}" "rm -f ${REMOTE_DIR}/node-config.env"
  fi

  printf '=== %s | klaar %s ===\n' "$node" "$(date '+%F %T')"
}

do_node() {
  local node=$1
  local log="${LOCAL_LOG_DIR}/${node}.log"
  local status_file="${LOCAL_LOG_DIR}/${node}.status"
  local rc=0
  mkdir -p "$LOCAL_LOG_DIR"

  # Subshell met eigen set -e: stopt bij de eerste fout op deze node zonder
  # de rollout naar de andere nodes af te breken.
  ( set -Eeuo pipefail; node_work "$node" ) >"$log" 2>&1 || rc=$?

  if [[ $rc -eq 0 ]]; then
    printf 'ok\n' >"$status_file"
    log_ok "${node} klaar"
  else
    printf 'failed:%s\n' "$rc" >"$status_file"
    log_err "${node} MISLUKT (exit ${rc}) - zie ${log}"
    tail -n 15 "$log" | sed "s/^/  [${node}] /" >&2 || true
  fi
  return "$rc"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

if [[ ${1:-} == __node ]]; then
  # Her-aanroep vanuit xargs. Instellingen komen via de omgeving.
  NODES_FILE=${ROLLOUT_NODES_FILE}
  PARALLEL=${ROLLOUT_PARALLEL}
  SSH_USER=${ROLLOUT_SSH_USER}
  REMOTE_DIR=${ROLLOUT_REMOTE_DIR}
  DRY_RUN=${ROLLOUT_DRY_RUN}
  VERIFY_ONLY=${ROLLOUT_VERIFY_ONLY}
  KEEP_CONFIG=${ROLLOUT_KEEP_CONFIG}
  INSTALL_ARGS=${ROLLOUT_INSTALL_ARGS}
  LOCAL_LOG_DIR=${ROLLOUT_LOG_DIR}
  do_node "$2"
  exit $?
fi

while [[ $# -gt 0 ]]; do
  case $1 in
    --nodes)       NODES_FILE=$2; shift 2 ;;
    --parallel)    PARALLEL=$2; shift 2 ;;
    --user)        SSH_USER=$2; shift 2 ;;
    --args)        INSTALL_ARGS=$2; shift 2 ;;
    --dry-run)     DRY_RUN=true; shift ;;
    --verify-only) VERIFY_ONLY=true; shift ;;
    --keep-config) KEEP_CONFIG=true; shift ;;
    --help|-h)     usage; exit 0 ;;
    *)             die "onbekende optie: $1 (zie --help)" ;;
  esac
done

[[ -f $NODES_FILE ]] || die "nodelijst niet gevonden: ${NODES_FILE}"
[[ -f "${SCRIPT_DIR}/node-config.env" ]] || \
  die "node-config.env ontbreekt - kopieer node-config.env.example en vul hem in"
command -v rsync >/dev/null || die "rsync is nodig op deze machine"

mapfile -t NODES < <(grep -vE '^\s*(#|$)' "$NODES_FILE" | awk '{print $1}')
[[ ${#NODES[@]} -gt 0 ]] || die "geen nodes in ${NODES_FILE}"

mkdir -p "$LOCAL_LOG_DIR"

log_step "rollout naar ${#NODES[@]} nodes, ${PARALLEL} tegelijk"
log "nodes    : ${NODES[*]}"
log "ssh user : ${SSH_USER}"
log "logs     : ${LOCAL_LOG_DIR}"
[[ $DRY_RUN == true ]]     && log_warn "DRY RUN - installer draait met --dry-run, nodes blijven ongewijzigd"
[[ $VERIFY_ONLY == true ]] && log_warn "VERIFY ONLY - er wordt niets geinstalleerd"

export ROLLOUT_NODES_FILE="$NODES_FILE" ROLLOUT_PARALLEL="$PARALLEL"
export ROLLOUT_SSH_USER="$SSH_USER" ROLLOUT_REMOTE_DIR="$REMOTE_DIR"
export ROLLOUT_DRY_RUN="$DRY_RUN" ROLLOUT_VERIFY_ONLY="$VERIFY_ONLY"
export ROLLOUT_KEEP_CONFIG="$KEEP_CONFIG" ROLLOUT_INSTALL_ARGS="$INSTALL_ARGS"
export ROLLOUT_LOG_DIR="$LOCAL_LOG_DIR"

# xargs -P doet het parallelle werk; elke node krijgt een eigen proces en
# een eigen logbestand, zodat de output niet door elkaar loopt.
printf '%s\n' "${NODES[@]}" | xargs -P "$PARALLEL" -I{} bash "$SELF" __node {} || true

printf '\n'
log_step "resultaat"
FAILED=0
for node in "${NODES[@]}"; do
  status=$(cat "${LOCAL_LOG_DIR}/${node}.status" 2>/dev/null || printf 'onbekend')
  case $status in
    ok) printf '%s  ok      %s%s\n' "$C_GREEN" "$node" "$C_RESET" ;;
    *)  printf '%s  %-7s %s  (%s/%s.log)%s\n' "$C_RED" "$status" "$node" "$LOCAL_LOG_DIR" "$node" "$C_RESET"
        FAILED=$((FAILED + 1)) ;;
  esac
done

printf '\n'
if [[ $FAILED -gt 0 ]]; then
  log_err "${FAILED} van ${#NODES[@]} nodes mislukt"
  exit 1
fi
log_ok "alle ${#NODES[@]} nodes klaar"
