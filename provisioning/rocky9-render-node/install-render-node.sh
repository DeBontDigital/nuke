#!/usr/bin/env bash
#
# Flow Postproduction - render node provisioning, Rocky Linux 9
#
# Zet een kale Rocky 9 install om in een werkende Nuke render node met
# Deadline 10 Worker, storage mounts, AD-login, Foundry licensing en
# monitoring. Draait als root op de node zelf.
#
# Gebruik:
#   sudo ./install-render-node.sh --config node-config.env --dry-run
#   sudo ./install-render-node.sh --config node-config.env
#
# Bash in plaats van Python omdat dit script moet draaien op een node
# waar nog geen pipeline-Python staat, en de eerste taak juist is om die
# Python neer te zetten.
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename -- "${BASH_SOURCE[0]}")"
START_TS="$(date +%s)"

CONFIG_FILE="${SCRIPT_DIR}/node-config.env"
DRY_RUN=false
ASSUME_YES=false
declare -a ONLY_PHASES=()
declare -a SKIP_PHASES=()

readonly ALL_PHASES=(base storage auth nuke deadline python monitoring tuning)

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

readonly C_RESET=$'\033[0m'
readonly C_DIM=$'\033[2m'
readonly C_RED=$'\033[31m'
readonly C_GREEN=$'\033[32m'
readonly C_YELLOW=$'\033[33m'
readonly C_BLUE=$'\033[34m'

_ts() { date '+%H:%M:%S'; }

# Alle logging gaat naar stderr. Functies als fetch_payload geven hun
# resultaat via stdout terug; logregels op stdout zouden in de
# command substitution belanden en het pad vervuilen.
log_info()  { printf '%s[%s] %s%s\n' "$C_DIM" "$(_ts)" "$*" "$C_RESET" >&2; }
log_step()  { printf '%s[%s] ==> %s%s\n' "$C_BLUE" "$(_ts)" "$*" "$C_RESET" >&2; }
log_ok()    { printf '%s[%s] OK   %s%s\n' "$C_GREEN" "$(_ts)" "$*" "$C_RESET" >&2; }
log_warn()  { printf '%s[%s] LET OP %s%s\n' "$C_YELLOW" "$(_ts)" "$*" "$C_RESET" >&2; }
log_err()   { printf '%s[%s] FOUT %s%s\n' "$C_RED" "$(_ts)" "$*" "$C_RESET" >&2; }
log_dry()   { printf '%s[%s] DRY  %s%s\n' "$C_YELLOW" "$(_ts)" "$*" "$C_RESET" >&2; }

die() { log_err "$*"; exit 1; }

on_error() {
  local rc=$? line=${1:-?}
  log_err "afgebroken op regel ${line} (exit ${rc})"
  log_err "logs staan in ${LOG_DIR:-/var/log/flow-render-node}"
  exit "$rc"
}
trap 'on_error $LINENO' ERR

# ---------------------------------------------------------------------------
# Uitvoer-helpers, alles respecteert --dry-run
# ---------------------------------------------------------------------------

run() {
  if [[ $DRY_RUN == true ]]; then
    log_dry "$*"
    return 0
  fi
  "$@"
}

# write_file <pad> [mode] <<'EOF' ... EOF
write_file() {
  local path=$1 mode=${2:-0644} content
  content=$(cat)
  if [[ $DRY_RUN == true ]]; then
    log_dry "schrijf ${path} (mode ${mode}, $(printf '%s\n' "$content" | wc -l) regels)"
    return 0
  fi
  install -D -m "$mode" /dev/null "$path"
  printf '%s\n' "$content" >"$path"
}

# Idempotente regel in een bestand.
ensure_line() {
  local line=$1 file=$2
  if [[ -f $file ]] && grep -qxF -- "$line" "$file"; then
    return 0
  fi
  if [[ $DRY_RUN == true ]]; then
    log_dry "voeg toe aan ${file}: ${line}"
    return 0
  fi
  install -D -m 0644 /dev/null "$file"
  printf '%s\n' "$line" >>"$file"
}

# ---------------------------------------------------------------------------
# Parallelle job-runner
#
# Elke job draait in een subshell met eigen logbestand. job_wait_all wacht
# op alles en verzamelt exit codes, zodat een mislukte job niet stilletjes
# verdwijnt tussen de andere.
# ---------------------------------------------------------------------------

declare -A JOB_PID=()
declare -A JOB_LOG=()

job_start() {
  local name=$1; shift
  local log="${LOG_DIR}/${name}.log"
  if [[ $DRY_RUN == true ]]; then
    log_dry "job ${name}: $*"
    ( "$@" ) 2>&1 | sed "s/^/  [${name}] /"
    return 0
  fi
  mkdir -p "$LOG_DIR"
  ( set -Eeuo pipefail; "$@" ) >"$log" 2>&1 &
  JOB_PID["$name"]=$!
  JOB_LOG["$name"]=$log
  log_info "job gestart: ${name} (pid ${JOB_PID[$name]})"
}

job_wait_all() {
  [[ ${#JOB_PID[@]} -eq 0 ]] && return 0
  local name pid rc failed=0
  for name in "${!JOB_PID[@]}"; do
    pid=${JOB_PID[$name]}
    rc=0
    wait "$pid" || rc=$?
    if [[ $rc -eq 0 ]]; then
      log_ok "job klaar: ${name}"
    else
      failed=1
      log_err "job MISLUKT: ${name} (exit ${rc})"
      log_err "laatste 20 regels uit ${JOB_LOG[$name]}:"
      tail -n 20 "${JOB_LOG[$name]}" | sed 's/^/    /' >&2 || true
    fi
  done
  JOB_PID=()
  JOB_LOG=()
  return "$failed"
}

phase_enabled() {
  local phase=$1 p
  if [[ ${#ONLY_PHASES[@]} -gt 0 ]]; then
    for p in "${ONLY_PHASES[@]}"; do [[ $p == "$phase" ]] && return 0; done
    return 1
  fi
  for p in "${SKIP_PHASES[@]}"; do [[ $p == "$phase" ]] && return 1; done
  return 0
}

# ---------------------------------------------------------------------------
# Pakketlijsten
#
# Bewust expliciet en gegroepeerd: bij een render node wil je kunnen zien
# waarom iets erop staat, niet alleen dat het erop staat.
# ---------------------------------------------------------------------------

# Basisgereedschap en diagnostiek. Zonder dit sta je bij het eerste
# probleem op de node zonder tools.
readonly PKG_BASE=(
  bash-completion bc bzip2 ca-certificates chrony coreutils curl dmidecode
  file findutils gawk git grep gzip hwloc iproute jq less lsof lvm2 nano
  net-tools nfs4-acl-tools nmap-ncat numactl openssh-clients openssh-server
  parted pciutils policycoreutils procps-ng psmisc rsync screen sed
  smartmontools strace sysstat tar tcpdump time tmux traceroute tree tuned
  unzip usbutils util-linux vim-enhanced wget which xz zip bind-utils
  firewalld logrotate man-db mlocate
)

# Runtime libs die Nuke 15-17 op RHEL9 nodig heeft. Ook headless (nuke -t)
# laadt een deel van de Qt/X-stack, dus dit kan niet weg op een CPU-node.
readonly PKG_NUKE_RUNTIME=(
  libX11 libXext libXi libXrandr libXrender libXcursor libXinerama libXtst
  libXScrnSaver libXcomposite libXdamage libXfixes libXau libXt libXmu
  libSM libICE libxcb xcb-util xcb-util-image xcb-util-keysyms
  xcb-util-renderutil xcb-util-wm libxkbcommon libxkbcommon-x11
  mesa-libGL mesa-libGLU mesa-libEGL mesa-dri-drivers
  libglvnd-glx libglvnd-opengl libglvnd-egl
  freetype fontconfig dejavu-sans-fonts dejavu-serif-fonts
  liberation-fonts liberation-sans-fonts urw-base35-fonts
  xorg-x11-server-Xvfb xorg-x11-xauth xorg-x11-fonts-misc
  alsa-lib pulseaudio-libs
  nss nspr cups-libs atk at-spi2-atk at-spi2-core gtk3
  libjpeg-turbo libpng libtiff giflib expat zlib bzip2-libs openssl-libs
  ncurses-libs ncurses-compat-libs libnsl libnsl2 libxml2 libxslt
  sqlite-libs libuuid libgcrypt libcap krb5-libs cyrus-sasl-lib
)

# Storage: NFS en SMB naar de NAS.
readonly PKG_STORAGE=(
  nfs-utils rpcbind autofs cifs-utils keyutils
)

# AD/LDAP login op de nodes.
readonly PKG_AUTH=(
  sssd sssd-tools sssd-ad sssd-krb5 realmd oddjob oddjob-mkhomedir adcli
  samba-common-tools krb5-workstation authselect
)

# Python voor pipeline-scripts, los van de Python die in Nuke zit.
readonly PKG_PYTHON=(
  python3.11 python3.11-pip python3.11-devel python3-pip
)

# Compileren van kleine pipeline-dependencies (pip wheels die niet
# prebuilt zijn). Optioneel via INSTALL_DEV_TOOLS.
readonly PKG_DEV=(
  gcc gcc-c++ make cmake pkgconf-pkg-config patch autoconf automake libtool
  rpm-build redhat-rpm-config
)

# EPEL-only. Losse dnf-call met --skip-unavailable zodat een pakket dat in
# een toekomstige EPEL-release hernoemd is niet de hele installatie sloopt.
readonly PKG_EPEL=(
  htop iotop-c ncdu pdsh pdsh-rcmd-ssh git-lfs
)

# Dailies/QC-gereedschap. Optioneel via INSTALL_MEDIA_TOOLS.
readonly PKG_MEDIA=(
  ffmpeg-free OpenImageIO-utils OpenEXR ImageMagick mediainfo
)

readonly PKG_MONITORING=(
  golang-github-prometheus-node-exporter
)

# ---------------------------------------------------------------------------
# Config laden
# ---------------------------------------------------------------------------

usage() {
  cat <<USAGE
${SCRIPT_NAME} - render node provisioning voor Rocky Linux 9

  --config <bestand>   pad naar node-config.env (default: naast dit script)
  --dry-run            toon alles wat er zou gebeuren, verander niets
  --only <fases>       alleen deze fases, komma-gescheiden
  --skip <fases>       deze fases overslaan, komma-gescheiden
  --yes                geen bevestiging vragen
  --help               dit bericht

Fases: ${ALL_PHASES[*]}

Draai altijd eerst met --dry-run.
USAGE
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      --config)  CONFIG_FILE=$2; shift 2 ;;
      --dry-run) DRY_RUN=true; shift ;;
      --only)    IFS=',' read -r -a ONLY_PHASES <<<"$2"; shift 2 ;;
      --skip)    IFS=',' read -r -a SKIP_PHASES <<<"$2"; shift 2 ;;
      --yes|-y)  ASSUME_YES=true; shift ;;
      --help|-h) usage; exit 0 ;;
      *)         die "onbekende optie: $1 (zie --help)" ;;
    esac
  done
}

load_config() {
  [[ -f $CONFIG_FILE ]] || die "config niet gevonden: ${CONFIG_FILE} (kopieer node-config.env.example)"
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"

  : "${RENDER_USER:=render}"
  : "${RENDER_GROUP:=render}"
  : "${RENDER_UID:=4000}"
  : "${RENDER_GID:=4000}"
  : "${SOFTWARE_SHARE:?SOFTWARE_SHARE moet gezet zijn}"
  : "${SOFTWARE_SHARE_AUTH:=}"
  : "${LOCAL_CACHE_DIR:=/var/cache/flow-render-node}"
  : "${LOG_DIR:=/var/log/flow-render-node}"
  : "${NUKE_VERSION:?NUKE_VERSION moet gezet zijn}"
  : "${NUKE_INSTALLER:?NUKE_INSTALLER moet gezet zijn}"
  : "${NUKE_PREFIX:=/opt}"
  : "${FOUNDRY_LICENSE_SERVER:=}"
  : "${NUKE_PATH_EXTRA:=}"
  : "${OCIO_CONFIG:=}"
  : "${NUKE_TEMP_DIR:=/var/tmp/nuke}"
  : "${NUKE_DISK_CACHE:=/var/tmp/nuke/cache}"
  : "${DEADLINE_VERSION:=}"
  : "${DEADLINE_INSTALLER:=}"
  : "${DEADLINE_PREFIX:=/opt/Thinkbox/Deadline10}"
  : "${DEADLINE_CONNECTION_TYPE:=direct}"
  : "${DEADLINE_REPO_PATH:=}"
  : "${DEADLINE_PROXY_ROOT:=}"
  : "${DEADLINE_PROXY_CERT:=}"
  : "${DEADLINE_PROXY_CERT_PASSWORD:=}"
  : "${DEADLINE_WORKER_GROUPS:=linux}"
  : "${DEADLINE_WORKER_POOLS:=none}"
  : "${DEADLINE_WORKERS_PER_NODE:=1}"
  : "${SMB_USERNAME:=}"
  : "${SMB_PASSWORD:=}"
  : "${SMB_DOMAIN:=}"
  : "${AD_DOMAIN:=}"
  : "${AD_JOIN_USER:=}"
  : "${AD_JOIN_PASSWORD:=}"
  : "${AD_ALLOWED_GROUP:=}"
  : "${AD_COMPUTER_OU:=}"
  : "${NODE_EXPORTER_ENABLED:=true}"
  : "${MONITORING_ALLOW_CIDR:=}"
  : "${FARM_ALLOW_CIDR:=}"
  : "${NTP_SERVERS:=}"
  : "${SELINUX_MODE:=permissive}"
  : "${ULIMIT_NOFILE:=65535}"
  : "${INSTALL_DEV_TOOLS:=true}"
  : "${INSTALL_MEDIA_TOOLS:=true}"
  : "${PYTHON_VENV_PATH:=/opt/flow/venv}"
  : "${PYTHON_VERSION:=3.11}"
  : "${PYTHON_SET_DEFAULT:=true}"

  declare -p NFS_MOUNTS &>/dev/null || NFS_MOUNTS=()

  NUKE_HOME="${NUKE_PREFIX}/Nuke${NUKE_VERSION}"
  SOFTWARE_MOUNT="/mnt/.flow-software"
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

preflight() {
  log_step "preflight"

  [[ $EUID -eq 0 ]] || die "draai dit script als root (sudo)"

  local os_id os_ver
  os_id=$(. /etc/os-release && printf '%s' "$ID")
  os_ver=$(. /etc/os-release && printf '%s' "${VERSION_ID%%.*}")
  [[ $os_id == rocky ]] || log_warn "OS is '${os_id}', niet rocky - script is alleen op Rocky 9 getest"
  [[ $os_ver == 9 ]] || die "verwacht Rocky 9, gevonden versie ${os_ver}"

  local free_gb
  free_gb=$(df -BG --output=avail /opt | tail -n1 | tr -dc '0-9')
  [[ ${free_gb:-0} -ge 20 ]] || die "te weinig ruimte op /opt: ${free_gb}G vrij, minimaal 20G nodig voor Nuke + Deadline"

  if [[ $DEADLINE_CONNECTION_TYPE != direct && $DEADLINE_CONNECTION_TYPE != proxy ]]; then
    die "DEADLINE_CONNECTION_TYPE moet 'direct' of 'proxy' zijn"
  fi

  mkdir -p "$LOG_DIR" "$LOCAL_CACHE_DIR"

  log_info "hostname : $(hostname -f 2>/dev/null || hostname)"
  log_info "cores    : $(nproc), geheugen: $(free -g | awk '/^Mem:/{print $2}')G"
  log_info "config   : ${CONFIG_FILE}"
  log_info "fases    : ${ONLY_PHASES[*]:-alle}${SKIP_PHASES:+ (skip: ${SKIP_PHASES[*]})}"
  [[ $DRY_RUN == true ]] && log_warn "DRY RUN - er wordt niets gewijzigd"

  if [[ $DRY_RUN == false && $ASSUME_YES == false ]]; then
    read -r -p "Doorgaan met installeren op $(hostname)? [j/N] " answer
    [[ ${answer,,} == j* ]] || die "afgebroken door gebruiker"
  fi
}

# ---------------------------------------------------------------------------
# Software share: installers ophalen
# ---------------------------------------------------------------------------

mount_software_share() {
  case $SOFTWARE_SHARE in
    nfs://*)
      local spec=${SOFTWARE_SHARE#nfs://}
      if mountpoint -q "$SOFTWARE_MOUNT" 2>/dev/null; then
        log_info "software share al gemount op ${SOFTWARE_MOUNT}"
        return 0
      fi
      run mkdir -p "$SOFTWARE_MOUNT"
      log_info "mount software share ${spec}"
      run mount -t nfs -o ro,soft,timeo=100,retrans=2 "$spec" "$SOFTWARE_MOUNT"
      ;;
    https://*|http://*|file://*) : ;;
    *) die "SOFTWARE_SHARE moet met nfs://, https:// of file:// beginnen" ;;
  esac
}

umount_software_share() {
  case $SOFTWARE_SHARE in
    nfs://*)
      mountpoint -q "$SOFTWARE_MOUNT" 2>/dev/null || return 0
      run umount "$SOFTWARE_MOUNT" || log_warn "kon ${SOFTWARE_MOUNT} niet unmounten"
      ;;
  esac
}

# fetch_payload <bestandsnaam>
# Zet het bestand in LOCAL_CACHE_DIR en echoot het lokale pad.
fetch_payload() {
  local name=$1
  local dest="${LOCAL_CACHE_DIR}/${name}"

  if [[ -s $dest ]]; then
    log_info "al in cache: ${name}"
    printf '%s' "$dest"
    return 0
  fi

  case $SOFTWARE_SHARE in
    nfs://*)
      local src="${SOFTWARE_MOUNT}/${name}"
      [[ -f $src ]] || die "installer niet gevonden op share: ${src}"
      log_info "kopieer ${name} van share"
      run cp -f "$src" "${dest}.part"
      ;;
    file://*)
      local src="${SOFTWARE_SHARE#file://}/${name}"
      [[ -f $src ]] || die "installer niet gevonden: ${src}"
      run cp -f "$src" "${dest}.part"
      ;;
    http://*|https://*)
      local url="${SOFTWARE_SHARE%/}/${name}"
      local -a curl_args=(-fL --retry 4 --retry-delay 2 --retry-connrefused
                          --connect-timeout 20 -o "${dest}.part" "$url")
      [[ -n $SOFTWARE_SHARE_AUTH ]] && curl_args=(-u "$SOFTWARE_SHARE_AUTH" "${curl_args[@]}")
      log_info "download ${name}"
      run curl "${curl_args[@]}"
      ;;
  esac

  run mv -f "${dest}.part" "$dest"
  printf '%s' "$dest"
}

# ---------------------------------------------------------------------------
# Fase: base - repos, pakketten, gebruiker, tijd, firewall
# ---------------------------------------------------------------------------

task_dnf_tuning() {
  log_step "dnf afstellen op parallelle downloads"
  ensure_line "max_parallel_downloads=10" /etc/dnf/dnf.conf
  ensure_line "fastestmirror=True" /etc/dnf/dnf.conf
  ensure_line "keepcache=True" /etc/dnf/dnf.conf
  ensure_line "install_weak_deps=False" /etc/dnf/dnf.conf
}

task_packages() {
  # Alle dnf-werk in een enkele job: dnf houdt een globale lock, parallelle
  # dnf-processen wachten alleen maar op elkaar.
  log_step "repositories inschakelen"
  run dnf -y install dnf-plugins-core
  run dnf config-manager --set-enabled crb
  run dnf -y install epel-release
  run dnf -y makecache

  log_step "systeem bijwerken"
  run dnf -y upgrade --refresh

  log_step "basispakketten (${#PKG_BASE[@]})"
  run dnf -y install "${PKG_BASE[@]}"

  log_step "Nuke runtime libs (${#PKG_NUKE_RUNTIME[@]})"
  run dnf -y install "${PKG_NUKE_RUNTIME[@]}"

  log_step "storage-pakketten (${#PKG_STORAGE[@]})"
  run dnf -y install "${PKG_STORAGE[@]}"

  log_step "auth-pakketten (${#PKG_AUTH[@]})"
  run dnf -y install "${PKG_AUTH[@]}"

  log_step "python (${#PKG_PYTHON[@]})"
  run dnf -y install "${PKG_PYTHON[@]}"

  if [[ ${INSTALL_DEV_TOOLS,,} == true ]]; then
    log_step "build tools (${#PKG_DEV[@]})"
    run dnf -y install "${PKG_DEV[@]}"
  fi

  if [[ ${INSTALL_MEDIA_TOOLS,,} == true ]]; then
    log_step "media/QC tools (${#PKG_MEDIA[@]})"
    run dnf -y --skip-unavailable install "${PKG_MEDIA[@]}" || \
      log_warn "media tools deels mislukt - controleer handmatig"
  fi

  if [[ ${NODE_EXPORTER_ENABLED,,} == true ]]; then
    log_step "monitoring (${#PKG_MONITORING[@]})"
    run dnf -y --skip-unavailable install "${PKG_MONITORING[@]}" || \
      log_warn "node_exporter niet gevonden in EPEL - controleer handmatig"
  fi

  log_step "epel extra's (${#PKG_EPEL[@]})"
  run dnf -y --skip-unavailable install "${PKG_EPEL[@]}" || \
    log_warn "enkele EPEL-extra's ontbreken - niet blokkerend"

  run dnf clean packages
}

task_render_user() {
  log_step "service-account ${RENDER_USER} (uid ${RENDER_UID})"
  if getent group "$RENDER_GROUP" >/dev/null; then
    log_info "groep ${RENDER_GROUP} bestaat al"
  else
    run groupadd -g "$RENDER_GID" "$RENDER_GROUP"
  fi

  if getent passwd "$RENDER_USER" >/dev/null; then
    log_info "gebruiker ${RENDER_USER} bestaat al"
  else
    run useradd -u "$RENDER_UID" -g "$RENDER_GID" -m -s /bin/bash \
      -c "Flow render service account" "$RENDER_USER"
  fi

  run mkdir -p "$NUKE_TEMP_DIR" "$NUKE_DISK_CACHE"
  run chown -R "${RENDER_USER}:${RENDER_GROUP}" "$NUKE_TEMP_DIR"
}

task_time_sync() {
  log_step "tijdsynchronisatie"
  if [[ -n $NTP_SERVERS ]]; then
    local servers="" s
    for s in $NTP_SERVERS; do
      servers+="server ${s} iburst"$'\n'
    done
    write_file /etc/chrony.conf 0644 <<CHRONY
# Beheerd door ${SCRIPT_NAME} - handmatige wijzigingen gaan verloren.
${servers}
driftfile /var/lib/chrony/drift
makestep 1.0 3
rtcsync
keyfile /etc/chrony.keys
logdir /var/log/chrony
CHRONY
  fi
  run systemctl enable --now chronyd
}

task_firewall() {
  log_step "firewall"
  run systemctl enable --now firewalld

  if [[ -n $FARM_ALLOW_CIDR ]]; then
    # Deadline Launcher (17000), Worker (17001), Pulse (17002), Balancer (17003).
    run firewall-cmd --permanent --new-zone=farm 2>/dev/null || true
    run firewall-cmd --permanent --zone=farm --add-source="$FARM_ALLOW_CIDR"
    run firewall-cmd --permanent --zone=farm --add-service=ssh
    run firewall-cmd --permanent --zone=farm --add-port=17000-17003/tcp
  fi

  if [[ ${NODE_EXPORTER_ENABLED,,} == true && -n $MONITORING_ALLOW_CIDR ]]; then
    run firewall-cmd --permanent --new-zone=monitoring 2>/dev/null || true
    run firewall-cmd --permanent --zone=monitoring --add-source="$MONITORING_ALLOW_CIDR"
    run firewall-cmd --permanent --zone=monitoring --add-port=9100/tcp
  fi

  run firewall-cmd --reload
}

phase_base() {
  log_step "FASE base"
  task_dnf_tuning
  # Pakketten (lang, netwerkgebonden) draaien parallel met het ophalen van
  # de installers en het aanmaken van de user.
  job_start packages   task_packages
  job_start payloads   task_fetch_all_payloads
  job_start renderuser task_render_user
  job_wait_all || die "fase base mislukt"

  # chrony/firewalld hebben de pakketten uit de vorige stap nodig.
  job_start timesync task_time_sync
  job_start firewall task_firewall
  job_wait_all || die "fase base (services) mislukt"
}

task_fetch_all_payloads() {
  log_step "installers ophalen"
  local -a names=("$NUKE_INSTALLER")
  [[ -n $DEADLINE_INSTALLER ]] && names+=("$DEADLINE_INSTALLER")

  local n
  for n in "${names[@]}"; do
    fetch_payload "$n" >/dev/null &
  done
  wait
  log_ok "installers staan in ${LOCAL_CACHE_DIR}"
}

# ---------------------------------------------------------------------------
# Fase: storage
# ---------------------------------------------------------------------------

task_smb_credentials() {
  [[ -z $SMB_USERNAME ]] && return 0
  log_step "smb credentials"
  write_file /etc/flow/smb-credentials 0600 <<SMBCRED
username=${SMB_USERNAME}
password=${SMB_PASSWORD}
domain=${SMB_DOMAIN}
SMBCRED
}

phase_storage() {
  log_step "FASE storage"
  [[ ${#NFS_MOUNTS[@]} -eq 0 ]] && { log_info "geen mounts geconfigureerd"; return 0; }

  task_smb_credentials
  run systemctl enable --now rpcbind

  local entry src target fstype opts
  for entry in "${NFS_MOUNTS[@]}"; do
    IFS='|' read -r src target fstype opts <<<"$entry"
    [[ -z $src || -z $target ]] && die "ongeldige NFS_MOUNTS regel: ${entry}"
    log_info "mount ${src} -> ${target} (${fstype})"
    run mkdir -p "$target"
    if [[ $fstype == cifs && $opts != *credentials=* ]]; then
      opts="${opts},credentials=/etc/flow/smb-credentials,uid=${RENDER_UID},gid=${RENDER_GID}"
    fi
    ensure_line "${src} ${target} ${fstype} ${opts} 0 0" /etc/fstab
  done

  run systemctl daemon-reload
  # x-systemd.automount mount pas bij eerste toegang; mount -a valideert
  # wel meteen of de regels kloppen.
  run mount -a || log_warn "mount -a gaf fouten - controleer /etc/fstab en netwerk"
}

# ---------------------------------------------------------------------------
# Fase: auth (SSSD / Active Directory)
# ---------------------------------------------------------------------------

phase_auth() {
  log_step "FASE auth"
  if [[ -z $AD_DOMAIN ]]; then
    log_info "AD_DOMAIN leeg - alleen lokale ${RENDER_USER}, geen domain join"
    return 0
  fi

  if realm list 2>/dev/null | grep -qi "domain-name: ${AD_DOMAIN}"; then
    log_info "node zit al in domein ${AD_DOMAIN}"
  else
    local password=$AD_JOIN_PASSWORD
    if [[ -z $password && $DRY_RUN == false ]]; then
      read -r -s -p "AD wachtwoord voor ${AD_JOIN_USER}: " password
      printf '\n'
    fi
    local -a join_args=(join --user="$AD_JOIN_USER")
    [[ -n $AD_COMPUTER_OU ]] && join_args+=(--computer-ou="$AD_COMPUTER_OU")
    join_args+=("$AD_DOMAIN")

    log_step "domain join ${AD_DOMAIN}"
    if [[ $DRY_RUN == true ]]; then
      log_dry "realm ${join_args[*]} (wachtwoord via stdin)"
    else
      printf '%s' "$password" | realm "${join_args[@]}" --stdin-password
    fi
    unset password
  fi

  run authselect select sssd with-mkhomedir --force
  run systemctl enable --now oddjobd

  # Korte usernames en een vaste home-locatie: Deadline en Nuke gaan slecht
  # om met user@domein in paden.
  write_file /etc/sssd/conf.d/10-flow-render.conf 0600 <<SSSD
# Beheerd door ${SCRIPT_NAME}.
[sssd]
default_domain_suffix = ${AD_DOMAIN}

[domain/${AD_DOMAIN}]
use_fully_qualified_names = False
fallback_homedir = /home/%u
override_shell = /bin/bash
ldap_id_mapping = True
cache_credentials = True
krb5_store_password_if_offline = True
SSSD

  run systemctl restart sssd

  if [[ -n $AD_ALLOWED_GROUP ]]; then
    run realm permit -g "$AD_ALLOWED_GROUP"
  fi
}

# ---------------------------------------------------------------------------
# Fase: nuke
# ---------------------------------------------------------------------------

phase_nuke() {
  log_step "FASE nuke ${NUKE_VERSION}"

  if [[ -x "${NUKE_HOME}/Nuke${NUKE_VERSION%v*}" ]]; then
    log_info "Nuke ${NUKE_VERSION} staat er al op ${NUKE_HOME}"
  else
    local tarball extract_dir
    tarball=$(fetch_payload "$NUKE_INSTALLER")
    extract_dir="${LOCAL_CACHE_DIR}/nuke-${NUKE_VERSION}"

    log_step "uitpakken ${NUKE_INSTALLER}"
    run rm -rf "$extract_dir"
    run mkdir -p "$extract_dir"
    run tar -xzf "$tarball" -C "$extract_dir"

    # Foundry levert een self-extracting installer in de tarball.
    local installer
    if [[ $DRY_RUN == true ]]; then
      installer="${extract_dir}/Nuke${NUKE_VERSION}-linux-x86_64-release-installer"
      log_dry "zoek installer in ${extract_dir}"
    else
      installer=$(find "$extract_dir" -maxdepth 1 -name '*installer*' -type f | head -n1)
      [[ -n $installer ]] || die "geen Foundry installer gevonden in ${extract_dir}"
      chmod +x "$installer"
    fi

    log_step "installeer Nuke naar ${NUKE_HOME}"
    run mkdir -p "$NUKE_PREFIX"
    run "$installer" --accept-foundry-eula --prefix="$NUKE_PREFIX" --exclude-subdir
  fi

  # Versieloze symlink zodat pipeline-scripts en Deadline plugins niet elke
  # upgrade aangepast hoeven te worden.
  run ln -sfn "$NUKE_HOME" "${NUKE_PREFIX}/nuke-current"

  local nuke_bin="${NUKE_HOME}/Nuke${NUKE_VERSION%v*}"
  run ln -sfn "$nuke_bin" /usr/local/bin/nuke

  log_step "systeem-brede environment"
  local ocio_line="" nukepath_line=""
  [[ -n $OCIO_CONFIG ]] && ocio_line="export OCIO=\"${OCIO_CONFIG}\""
  [[ -n $NUKE_PATH_EXTRA ]] && nukepath_line="export NUKE_PATH=\"${NUKE_PATH_EXTRA}\${NUKE_PATH:+:\$NUKE_PATH}\""

  write_file /etc/profile.d/flow-render-node.sh 0644 <<PROFILE
# Beheerd door ${SCRIPT_NAME} - handmatige wijzigingen gaan verloren.

# Foundry RLM licentieserver.
export foundry_LICENSE="${FOUNDRY_LICENSE_SERVER}"
export FOUNDRY_LICENSE_FILE="${FOUNDRY_LICENSE_SERVER}"

# Nuke
export NUKE_HOME="${NUKE_HOME}"
export NUKE_TEMP_DIR="${NUKE_TEMP_DIR}"
export NUKE_DISK_CACHE="${NUKE_DISK_CACHE}"
${nukepath_line}
${ocio_line}

# Qt op een node zonder scherm: voorkomt dat nuke -t alsnog een display zoekt.
export QT_QPA_PLATFORM="\${QT_QPA_PLATFORM:-offscreen}"

# Pipeline Python ${PYTHON_VERSION}. De venv staat voor /usr/bin op PATH, dus
# python en python3 zijn hier ${PYTHON_VERSION} - dezelfde versie die Nuke
# intern draait. /usr/bin/python3 blijft de systeem-Python van Rocky 9.
export FLOW_PYTHON="${PYTHON_VENV_PATH}/bin/python"

# Renderlogs in Deadline lopen anders een buffer achter.
export PYTHONUNBUFFERED=1

export PATH="${PYTHON_VENV_PATH}/bin:${NUKE_PREFIX}/nuke-current:\$PATH"
PROFILE

  # Deadline start als daemon en leest /etc/profile.d niet altijd; dezelfde
  # variabelen ook als systemd environment file.
  write_file /etc/flow/render-node.env 0644 <<ENVFILE
foundry_LICENSE=${FOUNDRY_LICENSE_SERVER}
FOUNDRY_LICENSE_FILE=${FOUNDRY_LICENSE_SERVER}
NUKE_HOME=${NUKE_HOME}
NUKE_TEMP_DIR=${NUKE_TEMP_DIR}
NUKE_DISK_CACHE=${NUKE_DISK_CACHE}
NUKE_PATH=${NUKE_PATH_EXTRA}
OCIO=${OCIO_CONFIG}
QT_QPA_PLATFORM=offscreen
FLOW_PYTHON=${PYTHON_VENV_PATH}/bin/python
PYTHONUNBUFFERED=1
ENVFILE
}

# ---------------------------------------------------------------------------
# Fase: deadline
# ---------------------------------------------------------------------------

phase_deadline() {
  log_step "FASE deadline"
  if [[ -z $DEADLINE_INSTALLER ]]; then
    log_info "geen DEADLINE_INSTALLER opgegeven - overgeslagen"
    return 0
  fi

  if [[ -x "${DEADLINE_PREFIX}/bin/deadlinelauncher" ]]; then
    log_info "Deadline client staat er al"
  else
    local installer
    installer=$(fetch_payload "$DEADLINE_INSTALLER")
    run chmod +x "$installer"

    local -a args=(
      --mode unattended --unattendedmodeui none
      --prefix "$DEADLINE_PREFIX"
      --daemonuser "$RENDER_USER"
      --launcherdaemon true
      --slavestartup true
      --restartstalled true
    )

    if [[ $DEADLINE_CONNECTION_TYPE == direct ]]; then
      [[ -n $DEADLINE_REPO_PATH ]] || die "DEADLINE_REPO_PATH is leeg bij connectiontype direct"
      if [[ $DRY_RUN == false && ! -d $DEADLINE_REPO_PATH ]]; then
        die "repository ${DEADLINE_REPO_PATH} niet bereikbaar - draai eerst fase storage"
      fi
      args+=(--connectiontype Repository --repositorydir "$DEADLINE_REPO_PATH")
    else
      args+=(--connectiontype Remote --proxyrootdir "$DEADLINE_PROXY_ROOT")
      if [[ -n $DEADLINE_PROXY_CERT ]]; then
        args+=(--proxycertificate "$DEADLINE_PROXY_CERT")
        [[ -n $DEADLINE_PROXY_CERT_PASSWORD ]] && \
          args+=(--proxycertificatepassword "$DEADLINE_PROXY_CERT_PASSWORD")
      fi
    fi

    log_step "installeer Deadline ${DEADLINE_VERSION}"
    # Wachtwoord staat in de argumenten, dus niet loggen.
    if [[ $DRY_RUN == true ]]; then
      log_dry "${installer} --mode unattended ... (argumenten met secrets weggelaten)"
    else
      "$installer" "${args[@]}"
    fi
  fi

  # Launcher moet de pipeline-env kennen, anders vindt Nuke de licentie niet.
  write_file /etc/systemd/system/deadline10launcher.service.d/10-flow-env.conf 0644 <<OVERRIDE
[Service]
EnvironmentFile=-/etc/flow/render-node.env
OVERRIDE

  run systemctl daemon-reload
  run systemctl enable --now deadline10launcher

  if [[ ${DEADLINE_WORKERS_PER_NODE} -gt 1 ]]; then
    log_warn "DEADLINE_WORKERS_PER_NODE=${DEADLINE_WORKERS_PER_NODE}: extra Workers worden nog niet automatisch aangemaakt"
    log_warn "voeg ze toe via 'deadlineworker -name \$(hostname)_2 -nogui' of een systemd template unit"
  fi

  log_info "Worker groups/pools zet je centraal in de Monitor: groups=${DEADLINE_WORKER_GROUPS} pools=${DEADLINE_WORKER_POOLS}"
}

# ---------------------------------------------------------------------------
# Fase: python
# ---------------------------------------------------------------------------

phase_python() {
  log_step "FASE python"
  local py="/usr/bin/python${PYTHON_VERSION}"
  if [[ $DRY_RUN == false && ! -x $py ]]; then
    die "python${PYTHON_VERSION} niet gevonden - draai eerst fase base"
  fi

  run mkdir -p "$(dirname "$PYTHON_VENV_PATH")"
  if [[ -x "${PYTHON_VENV_PATH}/bin/python" ]]; then
    log_info "venv bestaat al: ${PYTHON_VENV_PATH}"
  else
    run "$py" -m venv "$PYTHON_VENV_PATH"
  fi

  run "${PYTHON_VENV_PATH}/bin/python" -m pip install --upgrade pip setuptools wheel

  local req="${SCRIPT_DIR}/requirements.txt"
  if [[ -f $req ]]; then
    log_step "pipeline dependencies uit requirements.txt"
    run "${PYTHON_VENV_PATH}/bin/python" -m pip install -r "$req"
  else
    log_warn "requirements.txt niet gevonden naast het script - geen extra packages"
  fi

  run chown -R root:"$RENDER_GROUP" "$PYTHON_VENV_PATH"

  [[ ${PYTHON_SET_DEFAULT,,} == true ]] || {
    log_info "PYTHON_SET_DEFAULT=false - python3 blijft de systeem-Python"
    return 0
  }

  # python en python3 wijzen naar de venv, via /usr/local/bin. Dat staat op
  # RHEL/Rocky voor /usr/bin in de default PATH van zowel logins als systemd
  # services, dus ook Deadline-jobs pakken hiermee ${PYTHON_VERSION} op.
  #
  # /usr/bin/python3 blijft bewust de systeem-Python 3.9: dnf en een reeks
  # RHEL-tools hebben #!/usr/bin/python3 hardcoded in hun shebang. Die
  # symlink omzetten (of 'alternatives --set python3') sloopt dnf, en dan
  # sta je op een node die je niet meer kunt repareren zonder rescue.
  log_step "python${PYTHON_VERSION} als default via /usr/local/bin"
  run ln -sfn "${PYTHON_VENV_PATH}/bin/python" /usr/local/bin/python
  run ln -sfn "${PYTHON_VENV_PATH}/bin/python" /usr/local/bin/python3
  run ln -sfn "${PYTHON_VENV_PATH}/bin/pip" /usr/local/bin/pip3
}

# ---------------------------------------------------------------------------
# Fase: monitoring
# ---------------------------------------------------------------------------

phase_monitoring() {
  log_step "FASE monitoring"
  if [[ ${NODE_EXPORTER_ENABLED,,} != true ]]; then
    log_info "node_exporter uitgeschakeld"
    return 0
  fi

  if [[ $DRY_RUN == false ]] && ! systemctl list-unit-files | grep -q node_exporter; then
    log_warn "node_exporter unit niet gevonden - pakket ontbreekt, monitoring overgeslagen"
    return 0
  fi
  run systemctl enable --now node_exporter

  # Journald op een render node: default volume is te klein om een nacht
  # renderen terug te kunnen kijken.
  write_file /etc/systemd/journald.conf.d/10-flow.conf 0644 <<JOURNAL
[Journal]
Storage=persistent
SystemMaxUse=2G
MaxRetentionSec=1month
JOURNAL
  run systemctl restart systemd-journald
}

# ---------------------------------------------------------------------------
# Fase: tuning
# ---------------------------------------------------------------------------

phase_tuning() {
  log_step "FASE tuning"

  # Nuke met veel Read-nodes en EXR-sequences loopt zo tegen 1024 fd's aan.
  write_file /etc/security/limits.d/90-flow-render.conf 0644 <<LIMITS
# Beheerd door ${SCRIPT_NAME}.
*    soft nofile ${ULIMIT_NOFILE}
*    hard nofile ${ULIMIT_NOFILE}
*    soft nproc  32768
*    hard nproc  32768
root soft nofile ${ULIMIT_NOFILE}
root hard nofile ${ULIMIT_NOFILE}
LIMITS

  write_file /etc/systemd/system.conf.d/10-flow-limits.conf 0644 <<SYSTEMDLIMITS
[Manager]
DefaultLimitNOFILE=${ULIMIT_NOFILE}
SYSTEMDLIMITS

  write_file /etc/sysctl.d/90-flow-render.conf 0644 <<SYSCTL
# Render node tuning - beheerd door ${SCRIPT_NAME}.

# Renders zijn geheugenintensief maar kortlevend: liever cache weggooien
# dan swappen.
vm.swappiness = 10
vm.dirty_ratio = 20
vm.dirty_background_ratio = 5

# Veel gelijktijdige EXR-writes naar de NAS.
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.core.somaxconn = 1024

fs.file-max = 2097152
fs.inotify.max_user_watches = 524288
SYSCTL

  run sysctl --system
  run systemctl daemon-reload

  log_step "tuned profiel throughput-performance"
  run systemctl enable --now tuned
  run tuned-adm profile throughput-performance

  log_step "selinux -> ${SELINUX_MODE}"
  case $SELINUX_MODE in
    enforcing)  run setenforce 1 || true ;;
    permissive) run setenforce 0 || true ;;
    disabled)   log_warn "disabled vereist een reboot; zet nu permissive"; run setenforce 0 || true ;;
  esac
  run sed -i "s/^SELINUX=.*/SELINUX=${SELINUX_MODE}/" /etc/selinux/config

  # Geen GUI op een render node: scheelt geheugen en attack surface.
  if [[ $(systemctl get-default) != multi-user.target ]]; then
    run systemctl set-default multi-user.target
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
  parse_args "$@"
  load_config
  preflight
  mount_software_share
  trap 'umount_software_share' EXIT

  phase_enabled base       && phase_base
  # storage en auth raken elkaar niet, dus parallel.
  if phase_enabled storage || phase_enabled auth; then
    phase_enabled storage && job_start storage phase_storage
    phase_enabled auth    && job_start auth    phase_auth
    job_wait_all || die "storage/auth mislukt"
  fi

  # Nuke en Python raken elkaar niet; Deadline wacht op storage (repository).
  if phase_enabled nuke || phase_enabled python; then
    phase_enabled nuke   && job_start nuke   phase_nuke
    phase_enabled python && job_start python phase_python
    job_wait_all || die "nuke/python mislukt"
  fi

  phase_enabled deadline   && phase_deadline
  if phase_enabled monitoring || phase_enabled tuning; then
    phase_enabled monitoring && job_start monitoring phase_monitoring
    phase_enabled tuning     && job_start tuning     phase_tuning
    job_wait_all || die "monitoring/tuning mislukt"
  fi

  local elapsed=$(( $(date +%s) - START_TS ))
  log_ok "klaar in $((elapsed / 60))m $((elapsed % 60))s"
  if [[ $DRY_RUN == true ]]; then
    log_warn "dit was een dry run - er is niets gewijzigd"
  else
    log_info "draai nu de health check: sudo ${SCRIPT_DIR}/verify-node.sh --config ${CONFIG_FILE}"
    log_warn "een reboot wordt aangeraden voor limits, sysctl en eventuele kernel-updates"
  fi
}

main "$@"
