#!/usr/bin/env bash
# =============================================================================
# set_rhel_network.sh
#
# Sets the IPv4 address, gateway and DNS on a RHEL 8/9 host (or Rocky/Alma)
# with NetworkManager (nmcli). Optionally saves those settings and installs a
# boot service that re-applies them on every reboot.
#
# Default:     asks for (or takes as flags) the IP, prefix, gateway, DNS
#              servers and search domain, and applies them once.
# --persist:   also saves them to /etc/rhel-network-setup.conf and enables
#              rhel-network-setup.service, which reads that file at every boot
#              and puts the static IP, gateway and DNS back if anything (DHCP,
#              cloud-init, etc.) changed them. The service never reboots.
# --reboot:    reboots once when the script finishes.
#
# AZURE NOTE: On Azure the NIC's IP is assigned by the platform. If you set a
# static IP inside the guest that does not match the NIC's IP configuration in
# Azure, the VM can lose connectivity and you'll need the serial console to fix
# it. Before using --static on Azure, set the NIC's private IP to "Static" in
# the portal with the SAME address. If you only need DNS to stick, use
# --dns-only, which keeps the IP and gateway on DHCP.
#
# Usage examples:
#   # Interactive: prompts for every value and applies once
#   sudo ./set_rhel_network.sh
#
#   # Interactive, keep the settings through reboots, then reboot to prove it
#   sudo ./set_rhel_network.sh --persist --reboot
#
#   # Non-interactive static IP, held through reboots, then reboot
#   sudo ./set_rhel_network.sh --static --ip 10.0.1.10 --cidr 24 \
#        --gateway 10.0.1.1 --dns1 10.0.0.4 --dns2 10.0.0.5 \
#        --search example.internal --persist --yes --reboot
#
#   # DNS only (IP stays on DHCP)
#   sudo ./set_rhel_network.sh --dns-only --dns1 10.0.0.4 --dns2 10.0.0.5 --yes
#
#   # Re-apply the saved settings now (what the boot service runs)
#   sudo ./set_rhel_network.sh --from-config
#
#   # Show saved settings and boot-service status
#   sudo ./set_rhel_network.sh --status
#
#   # Remove the boot service and saved settings (network is left as-is)
#   sudo ./set_rhel_network.sh --uninstall
#
# Options:
#   --static | --dns-only       Mode (default: static)
#   --ip ADDR --cidr N          Static IPv4 address and prefix length (default 24)
#   --gateway ADDR              Default gateway (static mode)
#   --dns1 ADDR [--dns2 ADDR]   DNS servers (dns1 required)
#   --search DOMAIN             DNS search domain(s), comma separated
#   --con NAME                  NetworkManager connection (auto-detected)
#   --test-host NAME            Hostname to resolve as a check after applying
#   --persist                   Save settings and re-apply them at every boot
#   --keep-cloud-init-net       Don't disable cloud-init network management
#   -y, --yes                   Don't ask for confirmation
#   --reboot                    Reboot when finished (first run only)
#   --from-config               Re-apply saved settings (used at boot)
#   --status | --uninstall | -h, --help
# =============================================================================
set -euo pipefail

# ----------------------------- Defaults --------------------------------------
MODE="static"            # static | dns-only
CON_NAME=""              # NetworkManager connection name; auto-detected if empty
IP_ADDR=""               # e.g. 10.0.1.10
CIDR="24"
GATEWAY=""               # e.g. 10.0.1.1
DNS1=""                  # e.g. 10.0.0.4
DNS2=""                  # optional
DNS_SEARCH=""            # optional, e.g. example.internal
TEST_HOST=""             # optional hostname to resolve after applying
DISABLE_CLOUDINIT_NET="yes"
PERSIST="no"
ASSUME_YES="no"
DO_REBOOT="no"
ACTION="apply"           # apply | from-config | status | uninstall

CONF_FILE="/etc/rhel-network-setup.conf"
INSTALL_PATH="/usr/local/sbin/set_rhel_network.sh"
UNIT_NAME="rhel-network-setup.service"
UNIT_FILE="/etc/systemd/system/$UNIT_NAME"
LOG_TAG="rhel-network-setup"

# ------------------------------- Helpers -------------------------------------
log()  { echo "[$(date '+%F %T')] $*"; logger -t "$LOG_TAG" -- "$*" 2>/dev/null || true; }
die()  { log "ERROR: $*"; exit 1; }
valid_ip() {
  local ip=$1 n IFS=.
  local -a o
  [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  read -r -a o <<<"$ip"
  for n in "${o[@]}"; do (( 10#$n <= 255 )) || return 1; done
}
usage() { awk 'NR>2 && /^# =====/ {exit} NR>2 {sub(/^# ?/,""); print}' "$0"; exit "${1:-0}"; }
ask() {  # ask VAR "Prompt" [required]
  local var=$1 prompt=$2 req=${3:-} cur val
  cur=${!var}
  while :; do
    read -r -p "$prompt${cur:+ [$cur]}: " val || true
    val=${val:-$cur}
    if [[ -z $val && -n $req ]]; then echo "  This value is required."; continue; fi
    printf -v "$var" '%s' "$val"; return
  done
}
load_config() { # shellcheck disable=SC1090
  [[ -f $CONF_FILE ]] && source "$CONF_FILE"
}

# -------------------------------- Args ---------------------------------------
# Prompt for values unless a value flag (--ip, --dns1, ...) was passed.
ARGS_GIVEN="no"
for a in "$@"; do
  case "$a" in --ip|--cidr|--gateway|--dns1|--dns2|--search|--static|--dns-only) ARGS_GIVEN="yes" ;; esac
done
# Load saved values first so flags override them and prompts show them.
[[ $EUID -eq 0 ]] && load_config || true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --static)            MODE="static" ;;
    --dns-only)          MODE="dns-only" ;;
    --con|--iface)       CON_NAME="$2"; shift ;;
    --ip)                IP_ADDR="$2"; shift ;;
    --cidr)              CIDR="$2"; shift ;;
    --gateway)           GATEWAY="$2"; shift ;;
    --dns1)              DNS1="$2"; shift ;;
    --dns2)              DNS2="$2"; shift ;;
    --search)            DNS_SEARCH="$2"; shift ;;
    --test-host)         TEST_HOST="$2"; shift ;;
    --keep-cloud-init-net) DISABLE_CLOUDINIT_NET="no" ;;
    --persist|--hold)    PERSIST="yes" ;;
    -y|--yes)            ASSUME_YES="yes" ;;
    --reboot)            DO_REBOOT="yes" ;;
    --from-config)       ACTION="from-config" ;;
    --status)            ACTION="status" ;;
    --uninstall)         ACTION="uninstall" ;;
    -h|--help)           usage 0 ;;
    *) echo "Unknown option: $1"; usage 1 ;;
  esac
  shift
done

[[ $EUID -eq 0 ]] || die "Run as root (sudo)."
command -v nmcli >/dev/null || die "nmcli not found; this script needs NetworkManager."

# ------------------------------ Status / uninstall ---------------------------
if [[ $ACTION == status ]]; then
  echo "--- Saved settings ($CONF_FILE) ---"
  [[ -f $CONF_FILE ]] && cat "$CONF_FILE" || echo "(none)"
  echo "--- Boot service ---"
  systemctl is-enabled "$UNIT_NAME" 2>/dev/null || echo "not installed"
  systemctl status "$UNIT_NAME" --no-pager -n 5 2>/dev/null || true
  echo "--- Current network ---"
  ip -4 -brief addr show; ip -4 route show default
  grep -vE '^\s*#' /etc/resolv.conf || true
  exit 0
fi
if [[ $ACTION == uninstall ]]; then
  systemctl disable "$UNIT_NAME" 2>/dev/null || true
  rm -f "$UNIT_FILE" "$CONF_FILE" "$INSTALL_PATH"
  systemctl daemon-reload
  log "Removed $UNIT_NAME, $CONF_FILE and $INSTALL_PATH. Network settings were left as they are."
  exit 0
fi
if [[ $ACTION == from-config ]]; then
  [[ -f $CONF_FILE ]] || die "$CONF_FILE not found. Run the script once without --from-config first."
  ASSUME_YES="yes"; DO_REBOOT="no"; PERSIST="no"
fi

# ------------------------ Interactive prompts --------------------------------
if [[ $ACTION == apply && $ARGS_GIVEN == no && -t 0 ]]; then
  echo "Enter the network settings (press Enter to keep the value in brackets)."
  ask MODE "Mode: static or dns-only" req
  if [[ $MODE == static ]]; then
    ask IP_ADDR "Static IP address" req
    ask CIDR    "Prefix length (e.g. 24 for 255.255.255.0)" req
    ask GATEWAY "Default gateway" req
  fi
  ask DNS1       "Primary DNS server" req
  ask DNS2       "Secondary DNS server (optional)"
  ask DNS_SEARCH "DNS search domain (optional)"
  ask TEST_HOST  "Hostname to test DNS with (optional)"
fi


# ------------------------------ Validate -------------------------------------
[[ $MODE == static || $MODE == dns-only ]] || die "Mode must be static or dns-only"
valid_ip "$DNS1" || die "dns1 must be a valid IPv4 address (got '$DNS1')"
[[ -z $DNS2 ]] || valid_ip "$DNS2" || die "dns2 must be a valid IPv4 address"
if [[ $MODE == static ]]; then
  valid_ip "$IP_ADDR" || die "ip is required in static mode (got '$IP_ADDR')"
  valid_ip "$GATEWAY" || die "gateway is required in static mode (got '$GATEWAY')"
  [[ $CIDR =~ ^[0-9]+$ ]] && (( CIDR >= 1 && CIDR <= 32 )) || die "cidr must be 1-32"
fi
DNS_STR="$DNS1${DNS2:+ $DNS2}"

# ------------------------- Detect connection ---------------------------------
if [[ -z $CON_NAME ]]; then
  DEV=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
  [[ -n ${DEV:-} ]] && CON_NAME=$(nmcli -g GENERAL.CONNECTION device show "$DEV" 2>/dev/null || true)
  [[ -n $CON_NAME ]] || CON_NAME=$(nmcli -t -f NAME,TYPE connection show --active | awk -F: '$2 ~ /ethernet/ {print $1; exit}')
  [[ -n $CON_NAME ]] || CON_NAME=$(nmcli -t -f NAME,TYPE connection show | awk -F: '$2 ~ /ethernet/ {print $1; exit}')
  [[ -n $CON_NAME ]] || die "Could not detect the connection. Pass --con '<name>' (see: nmcli con show)."
fi
nmcli -t connection show "$CON_NAME" >/dev/null 2>&1 || die "Connection '$CON_NAME' not found"

# ------------------------------ Confirm --------------------------------------
if [[ $ACTION == apply ]]; then
  echo "--------------------------------------------------------------"
  echo " Connection   : $CON_NAME"
  echo " Mode         : $MODE"
  if [[ $MODE == static ]]; then
    echo " IP/prefix    : $IP_ADDR/$CIDR"
    echo " Gateway      : $GATEWAY"
  else
    echo " IP/Gateway   : unchanged (DHCP)"
  fi
  echo " DNS          : $DNS_STR"
  echo " Search       : ${DNS_SEARCH:-<none>}"
  echo " Save + reapply on every boot: $PERSIST"
  echo " Reboot after : $DO_REBOOT"
  echo "--------------------------------------------------------------"
  if [[ $MODE == static ]] && grep -qi microsoft /sys/class/dmi/id/sys_vendor 2>/dev/null; then
    echo "WARNING: This looks like an Azure VM. If $IP_ADDR is not the NIC's private IP"
    echo "         in Azure (set to Static there), this VM will lose connectivity."
  fi
  if [[ $ASSUME_YES != yes ]]; then
    read -r -p "Apply these settings? [y/N] " ans
    [[ $ans =~ ^[Yy]$ ]] || { echo "Aborted."; exit 1; }
  fi

  BK_DIR="/root/network-backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BK_DIR"
  nmcli connection show "$CON_NAME" >"$BK_DIR/nmcli-connection.txt" 2>&1 || true
  cp -a /etc/resolv.conf "$BK_DIR/" 2>/dev/null || true
  cp -a /etc/NetworkManager/system-connections "$BK_DIR/" 2>/dev/null || true
  cp -a /etc/sysconfig/network-scripts "$BK_DIR/" 2>/dev/null || true
  log "Backed up current config to $BK_DIR"
fi

# ------------------------------- Apply ---------------------------------------
profile() { nmcli -g ipv4.method,ipv4.addresses,ipv4.gateway,ipv4.dns,ipv4.ignore-auto-dns,ipv4.dns-search,connection.autoconnect connection show "$CON_NAME" 2>/dev/null; }
BEFORE=$(profile)

if [[ $MODE == static ]]; then
  nmcli connection modify "$CON_NAME" \
    ipv4.method manual \
    ipv4.addresses "$IP_ADDR/$CIDR" \
    ipv4.gateway "$GATEWAY"
fi
# ignore-auto-dns stops DHCP from overwriting DNS on reboot or lease renewal.
nmcli connection modify "$CON_NAME" \
  ipv4.dns "$DNS_STR" \
  ipv4.ignore-auto-dns yes \
  ipv4.dns-search "$DNS_SEARCH" \
  connection.autoconnect yes

AFTER=$(profile)

if grep -rqsE '^\s*dns\s*=\s*none' /etc/NetworkManager/NetworkManager.conf /etc/NetworkManager/conf.d/ 2>/dev/null; then
  log "WARNING: NetworkManager has dns=none set, so it won't write /etc/resolv.conf. Review /etc/NetworkManager."
fi
if command -v lsattr >/dev/null && lsattr /etc/resolv.conf 2>/dev/null | cut -d' ' -f1 | grep -q i; then
  log "Removing immutable flag from /etc/resolv.conf so NetworkManager can manage it"
  chattr -i /etc/resolv.conf
fi
if [[ $DISABLE_CLOUDINIT_NET == yes && -d /etc/cloud/cloud.cfg.d ]]; then
  CI=/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
  if [[ ! -f $CI ]]; then
    echo 'network: {config: disabled}' >"$CI"
    log "Disabled cloud-init network management ($CI)"
  fi
fi

# Re-activate only when something is actually different (profile or live state).
NEED_UP="no"
[[ $BEFORE != "$AFTER" ]] && NEED_UP="yes"
if [[ $MODE == static ]] && ! ip -4 -o addr show | grep -q " $IP_ADDR/$CIDR "; then NEED_UP="yes"; fi
if [[ $MODE == static ]] && ! ip -4 route show default | grep -q "via $GATEWAY "; then NEED_UP="yes"; fi
if ! grep -qE "^nameserver\s+$DNS1\b" /etc/resolv.conf 2>/dev/null; then NEED_UP="yes"; fi
[[ $ACTION == apply ]] && NEED_UP="yes"

if [[ $NEED_UP == yes ]]; then
  log "Activating $CON_NAME with the saved settings ..."
  nmcli connection up "$CON_NAME" >/dev/null
  sleep 3
else
  log "Settings already in place; nothing to change."
fi

# ------------------------------- Verify --------------------------------------
echo "--- Addresses ---";        ip -4 -brief addr show
echo "--- Default route ---";    ip -4 route show default
echo "--- /etc/resolv.conf ---"; grep -vE '^\s*#' /etc/resolv.conf || true
if [[ -n $TEST_HOST ]]; then
  if getent hosts "$TEST_HOST" >/dev/null; then log "DNS OK: $TEST_HOST resolves"
  else log "WARNING: $TEST_HOST did not resolve"; fi
fi
log "Done. Mode=$MODE DNS=$DNS_STR${IP_ADDR:+ IP=$IP_ADDR/$CIDR GW=$GATEWAY}"

# --------------------- Save settings + boot service --------------------------
if [[ $PERSIST == yes ]]; then
  [[ "$(readlink -f "$0")" == "$INSTALL_PATH" ]] || install -m 0755 "$0" "$INSTALL_PATH"
  umask 077
  cat >"$CONF_FILE" <<EOF
# Saved by set_rhel_network.sh on $(date '+%F %T'). Re-applied at every boot.
# Edit this file and run: sudo $INSTALL_PATH --from-config
MODE="$MODE"
CON_NAME="$CON_NAME"
IP_ADDR="$IP_ADDR"
CIDR="$CIDR"
GATEWAY="$GATEWAY"
DNS1="$DNS1"
DNS2="$DNS2"
DNS_SEARCH="$DNS_SEARCH"
TEST_HOST="$TEST_HOST"
DISABLE_CLOUDINIT_NET="$DISABLE_CLOUDINIT_NET"
EOF
  cat >"$UNIT_FILE" <<EOF
[Unit]
Description=Re-apply saved static IP, gateway and DNS at boot
After=NetworkManager.service cloud-init.service
Wants=NetworkManager.service
Before=network-online.target

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH --from-config
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$UNIT_NAME" >/dev/null 2>&1
  log "Saved settings to $CONF_FILE and enabled $UNIT_NAME (runs at every boot)."
fi

if [[ $DO_REBOOT == yes ]]; then
  log "Rebooting in 5 seconds (Ctrl+C to cancel)..."
  sleep 5
  systemctl reboot
fi
