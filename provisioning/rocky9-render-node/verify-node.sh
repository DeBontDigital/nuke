#!/usr/bin/env bash
#
# Flow Postproduction - health check render node (Rocky Linux 9)
#
# Controleert of een node echt render-klaar is. Read-only: dit script
# wijzigt niets. Exit code 0 = alles goed, 1 = minstens een check gefaald.
#
#   sudo ./verify-node.sh --config node-config.env
#
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/node-config.env"
VERBOSE=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --config)  CONFIG_FILE=$2; shift 2 ;;
    --verbose) VERBOSE=true; shift ;;
    --help|-h) printf 'gebruik: %s [--config bestand] [--verbose]\n' "$0"; exit 0 ;;
    *) printf 'onbekende optie: %s\n' "$1" >&2; exit 2 ;;
  esac
done

[[ -f $CONFIG_FILE ]] || { printf 'config niet gevonden: %s\n' "$CONFIG_FILE" >&2; exit 2; }
# shellcheck disable=SC1090
source "$CONFIG_FILE"

: "${RENDER_USER:=render}"
: "${NUKE_VERSION:=}"
: "${NUKE_PREFIX:=/opt}"
: "${DEADLINE_PREFIX:=/opt/Thinkbox/Deadline10}"
: "${PYTHON_VENV_PATH:=/opt/flow/venv}"
: "${PYTHON_VERSION:=3.11}"
: "${PYTHON_SET_DEFAULT:=true}"
: "${FOUNDRY_LICENSE_SERVER:=}"
: "${NODE_EXPORTER_ENABLED:=true}"
declare -p NFS_MOUNTS &>/dev/null || NFS_MOUNTS=()

PASS=0
FAIL=0
declare -a FAILURES=()

readonly C_RESET=$'\033[0m' C_RED=$'\033[31m' C_GREEN=$'\033[32m' C_DIM=$'\033[2m'

check() {
  local label=$1; shift
  local output rc
  output=$("$@" 2>&1); rc=$?
  if [[ $rc -eq 0 ]]; then
    PASS=$((PASS + 1))
    printf '%s  ok  %s%s\n' "$C_GREEN" "$label" "$C_RESET"
    [[ $VERBOSE == true && -n $output ]] && printf '%s      %s%s\n' "$C_DIM" "${output//$'\n'/ }" "$C_RESET"
  else
    FAIL=$((FAIL + 1))
    FAILURES+=("$label")
    printf '%s FAIL %s%s\n' "$C_RED" "$label" "$C_RESET"
    [[ -n $output ]] && printf '%s      %s%s\n' "$C_DIM" "${output//$'\n'/ }" "$C_RESET"
  fi
  return 0
}

# --- helpers die als check-commando gebruikt worden --------------------------

is_rocky9() {
  local id ver
  id=$(. /etc/os-release && printf '%s' "$ID")
  ver=$(. /etc/os-release && printf '%s' "$VERSION_ID")
  [[ $id == rocky && $ver == 9.* ]] || { printf 'gevonden: %s %s' "$id" "$ver"; return 1; }
}

service_active() { systemctl is-active --quiet "$1" || { systemctl is-active "$1"; return 1; }; }

mount_ok() {
  local target=$1
  mountpoint -q "$target" || { printf 'niet gemount'; return 1; }
}

mount_writable() {
  local target=$1 probe
  probe="${target}/.flow-write-test-$$"
  if ! runuser -u "$RENDER_USER" -- touch "$probe" 2>/dev/null; then
    printf 'niet schrijfbaar als %s' "$RENDER_USER"
    return 1
  fi
  rm -f "$probe"
}

nuke_runs() {
  local bin="${NUKE_PREFIX}/nuke-current/Nuke${NUKE_VERSION%v*}"
  [[ -x $bin ]] || { printf 'binary ontbreekt: %s' "$bin"; return 1; }
  "$bin" --version 2>&1 | head -n1
}

nuke_python_ok() {
  local bin="${NUKE_PREFIX}/nuke-current/Nuke${NUKE_VERSION%v*}"
  [[ -x $bin ]] || { printf 'binary ontbreekt: %s' "$bin"; return 1; }
  # -t met een triviaal script: bewijst dat de Python-interpreter in Nuke
  # start en dat alle runtime libs aanwezig zijn. Vraagt wel een licentie.
  "$bin" -t -c 'import nuke; print(nuke.NUKE_VERSION_STRING)' </dev/null 2>&1 | tail -n1
}

license_reachable() {
  [[ -n $FOUNDRY_LICENSE_SERVER ]] || { printf 'geen licentieserver geconfigureerd'; return 1; }
  local port=${FOUNDRY_LICENSE_SERVER%@*} host=${FOUNDRY_LICENSE_SERVER#*@}
  timeout 5 bash -c ">/dev/tcp/${host}/${port}" 2>/dev/null || {
    printf 'geen tcp-verbinding naar %s:%s' "$host" "$port"; return 1; }
}

ulimit_ok() {
  local n
  n=$(runuser -u "$RENDER_USER" -- bash -c 'ulimit -n')
  [[ ${n:-0} -ge 65535 ]] || { printf 'nofile=%s' "$n"; return 1; }
}

time_synced() {
  chronyc tracking 2>/dev/null | grep -q 'Leap status *: Normal' || {
    printf 'chrony niet gesynchroniseerd'; return 1; }
}

user_exists() { id "$1" >/dev/null 2>&1 || { printf 'user %s onbekend' "$1"; return 1; }; }

port_listening() {
  ss -ltn 2>/dev/null | grep -q ":$1 " || { printf 'poort %s luistert niet' "$1"; return 1; }
}

venv_version_ok() {
  local py="${PYTHON_VENV_PATH}/bin/python" out
  [[ -x $py ]] || { printf 'venv ontbreekt: %s' "$py"; return 1; }
  out=$("$py" --version 2>&1)
  [[ $out == "Python ${PYTHON_VERSION}."* ]] || { printf 'venv draait %s' "$out"; return 1; }
  printf '%s' "$out"
}

# python3 zoals een gebruiker of Deadline-job hem via PATH vindt.
default_python_ok() {
  local out
  out=$(python3 --version 2>&1)
  [[ $out == "Python ${PYTHON_VERSION}."* ]] || {
    printf '%s (via %s)' "$out" "$(command -v python3)"; return 1; }
  printf '%s via %s' "$out" "$(command -v python3)"
}

# /usr/bin/python3 moet de systeem-Python blijven, anders werkt dnf niet meer.
system_python_ok() {
  local out
  out=$(/usr/bin/python3 --version 2>&1)
  [[ $out == "Python 3.9."* ]] || { printf 'onverwacht: %s' "$out"; return 1; }
  /usr/bin/python3 -c 'import dnf' 2>/dev/null || {
    printf '%s maar de dnf-module is niet importeerbaar' "$out"; return 1; }
  printf '%s' "$out"
}

# --- checks -----------------------------------------------------------------

printf '\nHealth check %s  (%s)\n\n' "$(hostname -f 2>/dev/null || hostname)" "$(date '+%F %T')"

printf 'Systeem\n'
check "Rocky Linux 9"                is_rocky9
check "tijd gesynchroniseerd"        time_synced
check "service-account ${RENDER_USER}" user_exists "$RENDER_USER"
check "ulimit nofile >= 65535"       ulimit_ok
check "tuned actief"                 service_active tuned
check "firewalld actief"             service_active firewalld

printf '\nStorage\n'
if [[ ${#NFS_MOUNTS[@]} -eq 0 ]]; then
  printf '%s  --  geen mounts geconfigureerd%s\n' "$C_DIM" "$C_RESET"
else
  for entry in "${NFS_MOUNTS[@]}"; do
    IFS='|' read -r _src target _fstype _opts <<<"$entry"
    check "mount ${target}"            mount_ok "$target"
    check "schrijfbaar ${target}"      mount_writable "$target"
  done
fi

printf '\nNuke\n'
check "Nuke ${NUKE_VERSION} start"     nuke_runs
check "Foundry licentieserver bereikbaar" license_reachable
check "nuke -t python"                 nuke_python_ok

printf '\nDeadline\n'
if [[ -x "${DEADLINE_PREFIX}/bin/deadlinelauncher" ]]; then
  check "deadline10launcher actief"    service_active deadline10launcher
  check "deadlinecommand werkt"        "${DEADLINE_PREFIX}/bin/deadlinecommand" -GetRepositoryRoot
else
  printf '%s  --  Deadline niet geinstalleerd%s\n' "$C_DIM" "$C_RESET"
fi

printf '\nPython\n'
check "pipeline venv ${PYTHON_VERSION}"  venv_version_ok
if [[ ${PYTHON_SET_DEFAULT,,} == true ]]; then
  check "python3 is ${PYTHON_VERSION}"   default_python_ok
fi
check "systeem-python 3.9 intact (dnf)"  system_python_ok

printf '\nMonitoring\n'
if [[ ${NODE_EXPORTER_ENABLED,,} == true ]]; then
  check "node_exporter actief"         service_active node_exporter
  check "poort 9100"                   port_listening 9100
else
  printf '%s  --  monitoring uitgeschakeld%s\n' "$C_DIM" "$C_RESET"
fi

printf '\n-----------------------------------------\n'
printf '%d checks ok, %d gefaald\n' "$PASS" "$FAIL"
if [[ $FAIL -gt 0 ]]; then
  printf 'gefaald: %s\n' "${FAILURES[*]}"
  exit 1
fi
printf 'node is render-klaar\n'
