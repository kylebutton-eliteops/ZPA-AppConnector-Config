#!/usr/bin/env bash
# =============================================================================
# set_rhel_network.sh
#
# Sets the IPv4 address, gateway and DNS on a RHEL 8/9 host with NetworkManager
# (nmcli), and makes the DNS settings survive a reboot.
#
# Fill in the defaults below or pass the values as flags.
#
# AZURE NOTE: On Azure the NIC's IP is assigned by the platform. If you set a
# static IP inside the guest that does not match the NIC's IP configuration in
# Azure, the VM can lose connectivity and you'll need the serial console to fix
# it. Use --dns-only (the default mode) on Azure: it keeps DHCP for the IP and
# gateway and pins only the DNS servers, which is what stops DNS resetting on
# reboot. Set the private IP as "Static" on the NIC in Azure instead.
#
# Usage examples:
#   # Azure (recommended): keep DHCP IP, pin DNS, apply now
#   sudo ./set_rhel_network.sh --dns1 10.0.0.4 --dns2 10.0.0.5 --search example.internal
#
#   # Same, no prompts, then reboot to prove it sticks
#   sudo ./set_rhel_network.sh --dns1 10.0.0.4 --dns2 10.0.0.5 --yes --reboot
#
#   # Full static (non-Azure, or IP matches the Azure NIC exactly)
#   sudo ./set_rhel_network.sh --static --ip 10.0.1.10 --cidr 24 \
#        --gateway 10.0.1.1 --dns1 10.0.0.4 --dns2 10.0.0.5 --yes --reboot
#
#   # Install a one-shot service that applies at next boot, reboots once,
#   # then disables itself (good for images/templates)
#   sudo ./set_rhel_network.sh --dns1 10.0.0.4 --dns2 10.0.0.5 --install-oneshot
# =============================================================================
set -euo pipefail

# ----------------------------- Defaults (edit) -------------------------------
MODE="dns-only"          # dns-only | static
CON_NAME=""              # NetworkManager connection name; auto-detected if empty
IP_ADDR=""               # static mode only, e.g. 10.0.1.10
CIDR="24"                # static mode only
GATEWAY=""               # static mode only, e.g. 10.0.1.1
DNS1=""                  # required, e.g. <PRIMARY_DNS_IP>
DNS2=""                  # optional, e.g. <SECONDARY_DNS_IP>
DNS_SEARCH=""            # optional, e.g. example.internal
TEST_HOST=""             # optional hostname to resolve after applying
DISABLE_CLOUDINIT_NET="auto"       # auto (yes in static mode) | yes | no
ASSUME_YES="no"
DO_REBOOT="no"
INSTALL_ONESHOT="no"
FROM_CONFIG="no"

CONF_FILE="/etc/rhel-network-setup.conf"
INSTALL_PATH="/usr/local/sbin/set_rhel_network.sh"
UNIT_NAME="rhel-network-setup.service"
MARKER="/var/lib/rhel-network-setup/applied"
LOG_TAG="rhel-network-setup"

# ------------------------------- Helpers -------------------------------------
log()  { echo "[$(date '+%F %T')] $*"; logger -t "$LOG_TAG" -- "$*" 2>/dev/null || true; }
die()  { log "ERROR: $*"; exit 1; }
valid_ip() {
  local ip=$1 IFS=.; local -a o
  [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  read -r -a o <<<"$ip"
  for n in "${o[@]}"; do (( n <= 255 )) || return 1; done
}
usage() { awk 'NR>2 && /^# =====/ {exit} NR>2 {sub(/^# ?/,""); print}' "$0"; exit "${1:-0}"; }

# -------------------------------- Args ---------------------------------------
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
    --disable-cloud-init-net) DISABLE_CLOUDINIT_NET="yes" ;;
    --keep-cloud-init-net)    DISABLE_CLOUDINIT_NET="no" ;;
    -y|--yes)            ASSUME_YES="yes" ;;
    --reboot)            DO_REBOOT="yes" ;;
    --install-oneshot)   INSTALL_ONESHOT="yes" ;;
    --from-config)       FROM_CONFIG="yes" ;;
    -h|--help)           usage 0 ;;
    *) echo "Unknown option: $1"; usage 1 ;;
  esac
  shift
done

if [[ $FROM_CONFIG == yes ]]; then
  [[ -f $CONF_FILE ]] || die "$CONF_FILE not found"
  # shellcheck disable=SC1090
  source "$CONF_FILE"
  ASSUME_YES="yes"
fi

[[ $EUID -eq 0 ]] || die "Run as root (sudo)."
command -v nmcli >/dev/null || die "nmcli not found; this script needs NetworkManager."

# ------------------------------ Validate -------------------------------------
valid_ip "$DNS1" || die "--dns1 must be a valid IPv4 address"
[[ -z $DNS2 ]] || valid_ip "$DNS2" || die "--dns2 must be a valid IPv4 address"
if [[ $MODE == static ]]; then
  valid_ip "$IP_ADDR" || die "--ip is required in static mode"
  valid_ip "$GATEWAY" || die "--gateway is required in static mode"
  [[ $CIDR =~ ^[0-9]+$ ]] && (( CIDR >= 1 && CIDR <= 32 )) || die "--cidr must be 1-32"
fi
[[ $DISABLE_CLOUDINIT_NET == auto ]] && { [[ $MODE == static ]] && DISABLE_CLOUDINIT_NET=yes || DISABLE_CLOUDINIT_NET=no; }

DNS_STR="$DNS1${DNS2:+ $DNS2}"

# ---------------------- Install one-shot service -----------------------------
if [[ $INSTALL_ONESHOT == yes ]]; then
  install -m 0755 "$0" "$INSTALL_PATH"
  cat >"$CONF_FILE" <<EOF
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
DO_REBOOT="yes"
EOF
  chmod 0600 "$CONF_FILE"
  rm -f "$MARKER"
  cat >"/etc/systemd/system/$UNIT_NAME" <<EOF
[Unit]
Description=Apply IP/gateway/DNS once, then reboot
After=NetworkManager.service network-online.target
Wants=network-online.target
ConditionPathExists=!$MARKER

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH --from-config
RemainAfterExit=no

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$UNIT_NAME"
  log "Installed $UNIT_NAME. It will apply settings on next boot, reboot once, then stay disabled."
  if [[ $DO_REBOOT == yes ]]; then log "Rebooting now..."; systemctl reboot; fi
  exit 0
fi

# ------------------------- Detect connection ---------------------------------
if [[ -z $CON_NAME ]]; then
  DEV=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
  [[ -n $DEV ]] && CON_NAME=$(nmcli -g GENERAL.CONNECTION device show "$DEV" 2>/dev/null || true)
  [[ -n $CON_NAME ]] || CON_NAME=$(nmcli -t -f NAME,TYPE connection show --active | awk -F: '$2 ~ /ethernet/ {print $1; exit}')
  [[ -n $CON_NAME ]] || die "Could not detect the connection. Pass --con '<name>' (see: nmcli con show)."
fi
nmcli -t connection show "$CON_NAME" >/dev/null 2>&1 || die "Connection '$CON_NAME' not found"

# ------------------------------ Summary --------------------------------------
echo "--------------------------------------------------------------"
echo " Connection : $CON_NAME"
echo " Mode       : $MODE"
if [[ $MODE == static ]]; then
  echo " IP/CIDR    : $IP_ADDR/$CIDR"
  echo " Gateway    : $GATEWAY"
else
  echo " IP/Gateway : unchanged (DHCP)"
fi
echo " DNS        : $DNS_STR"
echo " Search     : ${DNS_SEARCH:-<none>}"
echo " cloud-init network config disabled: $DISABLE_CLOUDINIT_NET"
echo " Reboot after: $DO_REBOOT"
echo "--------------------------------------------------------------"
if [[ $MODE == static ]] && [[ -f /sys/class/dmi/id/sys_vendor ]] && grep -qi microsoft /sys/class/dmi/id/sys_vendor; then
  echo "WARNING: This looks like an Azure VM. A static IP that doesn't match the"
  echo "         NIC's Azure IP config will cut connectivity. Prefer --dns-only."
fi
if [[ $ASSUME_YES != yes ]]; then
  read -r -p "Apply these settings? [y/N] " ans
  [[ $ans =~ ^[Yy]$ ]] || { echo "Aborted."; exit 1; }
fi

# ------------------------------ Backup ---------------------------------------
BK_DIR="/root/network-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BK_DIR"
nmcli connection show "$CON_NAME" >"$BK_DIR/nmcli-connection.txt" 2>&1 || true
cp -a /etc/resolv.conf "$BK_DIR/" 2>/dev/null || true
cp -a /etc/NetworkManager/system-connections "$BK_DIR/" 2>/dev/null || true
cp -a /etc/sysconfig/network-scripts "$BK_DIR/" 2>/dev/null || true
log "Backed up current config to $BK_DIR"

# ------------------------------- Apply ---------------------------------------
if [[ $MODE == static ]]; then
  nmcli connection modify "$CON_NAME" \
    ipv4.method manual \
    ipv4.addresses "$IP_ADDR/$CIDR" \
    ipv4.gateway "$GATEWAY"
fi
# ignore-auto-dns stops DHCP from overwriting DNS on reboot/lease renewal.
nmcli connection modify "$CON_NAME" \
  ipv4.dns "$DNS_STR" \
  ipv4.ignore-auto-dns yes \
  ipv4.dns-search "$DNS_SEARCH" \
  connection.autoconnect yes

# Make sure NetworkManager owns /etc/resolv.conf (not a stale manual file).
if grep -rqsE '^\s*dns\s*=\s*none' /etc/NetworkManager/NetworkManager.conf /etc/NetworkManager/conf.d/ 2>/dev/null; then
  log "WARNING: NetworkManager has dns=none set; it will not write /etc/resolv.conf. Review /etc/NetworkManager."
fi
if command -v lsattr >/dev/null && lsattr /etc/resolv.conf 2>/dev/null | cut -d' ' -f1 | grep -q i; then
  log "Removing immutable flag from /etc/resolv.conf so NetworkManager can manage it"
  chattr -i /etc/resolv.conf
fi

if [[ $DISABLE_CLOUDINIT_NET == yes ]] && [[ -d /etc/cloud/cloud.cfg.d ]]; then
  echo 'network: {config: disabled}' >/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
  log "Disabled cloud-init network config (/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg)"
fi

log "Re-activating $CON_NAME ..."
nmcli connection up "$CON_NAME" >/dev/null

# ------------------------------- Verify --------------------------------------
sleep 3
echo "--- Addresses ---";      ip -4 -brief addr show
echo "--- Default route ---";  ip -4 route show default
echo "--- /etc/resolv.conf ---"; grep -vE '^\s*#' /etc/resolv.conf || true
if [[ -n $TEST_HOST ]]; then
  if getent hosts "$TEST_HOST" >/dev/null; then log "DNS OK: $TEST_HOST resolves"
  else log "WARNING: $TEST_HOST did not resolve"; fi
fi
log "Done. Mode=$MODE DNS=$DNS_STR${IP_ADDR:+ IP=$IP_ADDR/$CIDR GW=$GATEWAY}"

# ---------------------------- One-shot cleanup -------------------------------
if [[ $FROM_CONFIG == yes ]]; then
  mkdir -p "$(dirname "$MARKER")"; touch "$MARKER"
  systemctl disable "$UNIT_NAME" >/dev/null 2>&1 || true
fi

if [[ $DO_REBOOT == yes ]]; then
  log "Rebooting in 5 seconds..."
  sleep 5
  systemctl reboot
fi
