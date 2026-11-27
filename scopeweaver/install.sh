#!/usr/bin/env bash
# ScopeWeaver install script: ① all-in-Docker  ② build and run locally
#
# Messages default to English; set SCOPEWEAVER_LANGUAGE to en, ko, zh-Hans,
# zh-Hant, ja or es. ARTEX_LANGUAGE remains supported.
set -euo pipefail
umask 077
cd "$(cd "$(dirname "$0")" && pwd)"

# Interface language only; keep command tokens and operator input unchanged.
normalize_language() (
  set -f
  tag=$(printf '%s' "$1" | tr '[:upper:]_' '[:lower:]-' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  case "$tag" in
    ko|ko-*) printf ko; return ;;
    en|en-*) printf en; return ;;
    ''|*-|*--*|*' '*|*';'*) printf en; return ;;
    ja|ja-*) printf ja; return ;;
    es|es-*) printf es; return ;;
    zh|zh-cn|zh-sg) printf zh-Hans; return ;;
    zh-tw|zh-hk|zh-mo) printf zh-Hant; return ;;
    zh-*)
      script=''
      IFS=-
      set -- $tag
      shift
      for part do
        case "$part" in
          ????) [ -z "$script" ] || [ "$script" = "$part" ] || { printf en; return; }; script="$part" ;;
        esac
      done
      case "$script" in hans) printf zh-Hans ;; hant) printf zh-Hant ;; *) printf en ;; esac
      ;;
    *) printf en ;;
  esac
)
LANG_SEL=$(normalize_language "${SCOPEWEAVER_LANGUAGE:-${ARTEX_LANGUAGE:-en}}")
# msg EN KO HANS HANT JA ES; no runtime catalog or extra packaging dependency.
msg() {
  case "$LANG_SEL" in
    ko) printf '%s' "$2" ;;
    zh-Hans) printf '%s' "$3" ;;
    zh-Hant) printf '%s' "$4" ;;
    ja) printf '%s' "$5" ;;
    es) printf '%s' "$6" ;;
    *) printf '%s' "$1" ;;
  esac
}

info(){ printf '\033[36m[*]\033[0m %s\n' "$*"; }
ok(){   printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn(){ printf '\033[33m[!]\033[0m %s\n' "$*"; }
die(){  printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
ask(){  local p="$1" d="${2:-}" a; read -rp "$p${d:+ [$d]}: " a; echo "${a:-$d}"; }
rand(){ head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24; }

# ── VPN-only ingress (Shadow-Tunel) ─────────────────────────
# Every install is hardened so the app and SSH are reachable only from the
# WireGuard tunnel. The VPN itself is installed separately; see
# docs/ACCESO-SOLO-VPN.md and https://github.com/eliaselp/Shadow-Tunel.
VPN_IP="${ARTEX_VPN_IP:-10.20.30.1}"
VPN_CIDR="${ARTEX_VPN_CIDR:-10.20.30.0/24}"
VPN_IFACE="${ARTEX_VPN_IFACE:-}"
VPN_PORT="${ARTEX_VPN_PORT:-}"
SSH_PORT="${ARTEX_SSH_PORT:-22}"
HTTP_PORT="${ARTEX_HTTP_PORT:-80}"
APP_PORT="${ARTEX_APP_PORT:-8787}"
VPN_ONLY="${ARTEX_VPN_ONLY:-1}"
VPN_DRY_RUN="${ARTEX_VPN_DRY_RUN:-0}"
GUARD_BIN="/usr/local/sbin/artex-vpn-only"
GUARD_UNIT="/etc/systemd/system/artex-vpn-only.service"

vmsg() { # EN, ES
  case "$LANG_SEL" in es) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac
}

need_root(){
  if [ "$(id -u)" -eq 0 ]; then SUDO=""; return; fi
  command -v sudo >/dev/null 2>&1 || die "$(vmsg 'Run as root or install sudo.' 'Ejecuta como root o instala sudo.')"
  SUDO="sudo"
}

# Keep files manageable by the invoking user when install.sh runs through sudo.
fix_owner(){
  local target="$1" group
  [ -n "${SUDO_USER:-}" ] || return 0
  group=$(id -gn "$SUDO_USER" 2>/dev/null) || return 0
  chown "$SUDO_USER:$group" "$target" 2>/dev/null || true
}

validate_vpn_config(){
  case "$VPN_IP" in ''|*[!0-9.]*) die "$(vmsg "Invalid ARTEX_VPN_IP: $VPN_IP" "ARTEX_VPN_IP no válida: $VPN_IP")" ;; esac
  case "$VPN_CIDR" in ''|*[!0-9./]*) die "$(vmsg "Invalid ARTEX_VPN_CIDR: $VPN_CIDR" "ARTEX_VPN_CIDR no válida: $VPN_CIDR")" ;; esac
  case "$VPN_IFACE" in ''|*[!A-Za-z0-9_.:-]*) die "$(vmsg "Invalid ARTEX_VPN_IFACE: $VPN_IFACE" "ARTEX_VPN_IFACE no válida: $VPN_IFACE")" ;; esac
  local p
  for p in "$VPN_PORT" "$SSH_PORT" "$HTTP_PORT" "$APP_PORT"; do
    case "$p" in ''|*[!0-9]*) die "$(vmsg "Invalid port: $p" "Puerto no válido: $p")" ;; esac
    [ "$p" -ge 1 ] && [ "$p" -le 65535 ] || die "$(vmsg "Port out of range: $p" "Puerto fuera de rango: $p")"
  done
}

detect_vpn_iface(){
  if [ -n "$VPN_IFACE" ]; then printf '%s' "$VPN_IFACE"; return; fi
  command -v ip >/dev/null 2>&1 || return 0
  ip -4 -o addr show 2>/dev/null | awk -v ip="$VPN_IP" 'index($4, ip "/")==1 {print $2; exit}'
}

detect_vpn_port(){
  if [ -n "$VPN_PORT" ]; then printf '%s' "$VPN_PORT"; return; fi
  local p f
  if [ -n "$VPN_IFACE" ] && command -v wg >/dev/null 2>&1; then
    p=$(wg show "$VPN_IFACE" listen-port 2>/dev/null | awk 'NR==1{print $1}')
    if [ -n "${p:-}" ]; then printf '%s' "$p"; return; fi
  fi
  if command -v wg >/dev/null 2>&1; then
    p=$(wg show all listen-port 2>/dev/null | awk 'NR==1{print $2}')
    if [ -n "${p:-}" ]; then printf '%s' "$p"; return; fi
  fi
  if [ -n "$VPN_IFACE" ] && [ -f "/etc/wireguard/${VPN_IFACE}.conf" ]; then
    p=$(awk -F= '/^[[:space:]]*ListenPort[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "/etc/wireguard/${VPN_IFACE}.conf")
    if [ -n "${p:-}" ]; then printf '%s' "$p"; return; fi
  fi
  for f in /etc/wireguard/*.conf; do
    [ -f "$f" ] || continue
    p=$(awk -F= '/^[[:space:]]*ListenPort[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "$f")
    if [ -n "${p:-}" ]; then printf '%s' "$p"; return; fi
  done
  printf '51820'
}

check_vpn(){
  if [ "$VPN_DRY_RUN" = 1 ]; then
    info "$(vmsg '[dry-run] VPN checks skipped' '[dry-run] Comprobaciones de VPN omitidas')"
    return
  fi
  VPN_IFACE=$(detect_vpn_iface)
  if [ -z "$VPN_IFACE" ]; then
    warn "$(vmsg "No interface has the IP $VPN_IP." "Ninguna interfaz tiene la IP $VPN_IP.")"
    cat <<EOF
$(vmsg "Install the VPN first (this script does NOT install it):" "Instala primero la VPN (este script NO la instala):")
  git clone https://github.com/eliaselp/Shadow-Tunel.git
  cd Shadow-Tunel
  bash setup-server.sh --subnet 10.20.30.0/24 --ssh
$(vmsg "Then re-run this installer, or override ARTEX_VPN_IP / ARTEX_VPN_CIDR / ARTEX_VPN_IFACE." "Después vuelve a ejecutar este instalador, o ajusta ARTEX_VPN_IP / ARTEX_VPN_CIDR / ARTEX_VPN_IFACE.")
$(vmsg "Full guide: docs/ACCESO-SOLO-VPN.md" "Guía completa: docs/ACCESO-SOLO-VPN.md")
EOF
    if [ "${ARTEX_VPN_ALLOW_MISSING:-0}" = 1 ]; then
      warn "$(vmsg 'ARTEX_VPN_ALLOW_MISSING=1: continuing without the tunnel (unsafe).' 'ARTEX_VPN_ALLOW_MISSING=1: se continúa sin el túnel (inseguro).')"
      VPN_IFACE="${VPN_IFACE:-wg0}"
      VPN_PORT=$(detect_vpn_port)
      return
    fi
    die "$(vmsg 'VPN interface not found; aborting to avoid exposing ports.' 'No se encontró la interfaz VPN; se aborta para no exponer puertos.')"
  fi
  if ! ip -4 addr show dev "$VPN_IFACE" 2>/dev/null | grep -q "inet ${VPN_IP}/"; then
    die "$(vmsg "Interface $VPN_IFACE does not have $VPN_IP; adjust ARTEX_VPN_IFACE / ARTEX_VPN_IP." "La interfaz $VPN_IFACE no tiene $VPN_IP; ajusta ARTEX_VPN_IFACE / ARTEX_VPN_IP.")"
  fi
  VPN_PORT=$(detect_vpn_port)
  ok "$(vmsg "VPN detected: $VPN_IFACE, $VPN_IP, WireGuard UDP/$VPN_PORT" "VPN detectada: $VPN_IFACE, $VPN_IP, WireGuard UDP/$VPN_PORT")"
}

ensure_nft(){
  command -v ip >/dev/null 2>&1 || die "$(vmsg 'iproute2 is required.' 'Se requiere iproute2.')"
  if command -v nft >/dev/null 2>&1; then return; fi
  warn "$(vmsg 'nftables not found; installing it…' 'No se encontró nftables; instalándolo…')"
  if command -v apt-get >/dev/null 2>&1; then
    $SUDO apt-get update -qq
    $SUDO apt-get install -y nftables
  elif command -v dnf >/dev/null 2>&1; then
    $SUDO dnf install -y nftables
  elif command -v yum >/dev/null 2>&1; then
    $SUDO yum install -y nftables
  else
    die "$(vmsg 'Install nftables manually and re-run.' 'Instala nftables manualmente y vuelve a ejecutar.')"
  fi
  command -v nft >/dev/null 2>&1 || die "$(vmsg 'nftables installation failed.' 'La instalación de nftables falló.')"
}

ensure_ufw(){
  command -v ufw >/dev/null 2>&1 || return 0
  if [ "$VPN_DRY_RUN" = 1 ]; then
    echo "ufw allow from $VPN_CIDR to any port $SSH_PORT proto tcp"
    echo "ufw allow from $VPN_CIDR to any port $HTTP_PORT proto tcp"
    echo "ufw allow from $VPN_CIDR to any port 443 proto tcp"
    echo "ufw allow from $VPN_CIDR to any port 53 proto udp"
    echo "ufw allow from $VPN_CIDR to any port 53 proto tcp"
    echo "ufw allow from 172.16.0.0/12 to any port 11434 proto tcp"
    echo "ufw allow $VPN_PORT/udp"
    return 0
  fi
  $SUDO ufw status 2>/dev/null | grep -q '^Status: active' || return 0
  info "$(vmsg 'ufw is active; allowing VPN traffic to SSH/HTTP/HTTPS/DNS.' 'ufw está activo; permitiendo tráfico VPN a SSH/HTTP/HTTPS/DNS.')"
  $SUDO ufw allow from "$VPN_CIDR" to any port "$SSH_PORT" proto tcp >/dev/null
  $SUDO ufw allow from "$VPN_CIDR" to any port "$HTTP_PORT" proto tcp >/dev/null
  $SUDO ufw allow from "$VPN_CIDR" to any port 443 proto tcp >/dev/null
  $SUDO ufw allow from "$VPN_CIDR" to any port 53 proto udp >/dev/null
  $SUDO ufw allow from "$VPN_CIDR" to any port 53 proto tcp >/dev/null
  # Optional host Ollama from the app container; the nftables rule also limits
  # this to docker0/br-* interfaces.
  $SUDO ufw allow from 172.16.0.0/12 to any port 11434 proto tcp >/dev/null
  $SUDO ufw allow "$VPN_PORT"/udp >/dev/null
  ok "$(vmsg 'ufw rules added for the VPN subnet.' 'Reglas de ufw añadidas para la subred VPN.')"
}

ensure_firewalld(){
  command -v firewall-cmd >/dev/null 2>&1 || return 0
  [ "$VPN_DRY_RUN" = 1 ] && return 0
  if $SUDO firewall-cmd --state >/dev/null 2>&1; then
    warn "$(vmsg "firewalld is active; allow $VPN_CIDR to ports $SSH_PORT/$HTTP_PORT/443/53 manually. The nftables policy is already active." "firewalld está activo; permite $VPN_CIDR a los puertos $SSH_PORT/$HTTP_PORT/443/53 manualmente. La política nftables ya está activa.")"
  fi
}

# Refuse to start Docker if any service would publish a port outside the VPN IP.
assert_private_ports(){
  local cfg tmp
  if command -v python3 >/dev/null 2>&1 && cfg=$(docker compose config --format json 2>/dev/null); then
    tmp=$(mktemp "${TMPDIR:-/tmp}/scopeweaver-compose.XXXXXX")
    chmod 600 "$tmp"
    printf '%s' "$cfg" > "$tmp"
    if ! python3 - "$tmp" "$VPN_IP" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
vpn = sys.argv[2]
bad = []
for name, svc in (data.get("services") or {}).items():
    if svc.get("network_mode") == "host":
        bad.append(f"{name}: network_mode=host")
    for p in svc.get("ports") or []:
        host = p.get("host_ip") or ""
        if host != vpn:
            bad.append(f"{name}: {p.get('published')}->{p.get('target')} host_ip={host!r}")
if bad:
    print("Puertos publicados fuera de la VPN:")
    print("\n".join(bad))
    sys.exit(1)
PY
    then
      rm -f "$tmp"
      die "$(vmsg "Docker would publish a port outside $VPN_IP. Fix docker-compose.yml / .env before continuing." "Docker publicaría un puerto fuera de $VPN_IP. Corrige docker-compose.yml / .env antes de continuar.")"
    fi
    rm -f "$tmp"
    ok "$(vmsg "Docker publishes no ports outside $VPN_IP." "Docker no publica puertos fuera de $VPN_IP.")"
  else
    if docker compose config 2>/dev/null | grep -qE 'host_ip: (0\.0\.0\.0|::)|network_mode: host'; then
      die "$(vmsg 'Docker would publish a public port. Fix docker-compose.yml before continuing.' 'Docker publicaría un puerto público. Corrige docker-compose.yml antes de continuar.')"
    fi
    warn "$(vmsg 'Could not verify Docker port bindings (python3/Compose JSON unavailable).' 'No se pudieron verificar los puertos de Docker (python3/Compose JSON no disponible).')"
  fi
}

write_guard(){
  local mode="$1" tmp outdir
  validate_vpn_config
  tmp=$(mktemp "${TMPDIR:-/tmp}/artex-vpn-only.XXXXXX")
  cat > "$tmp" <<'GUARD'
#!/usr/bin/env bash
# Managed by Artex_Tuneado/scopeweaver/install.sh — do not edit by hand.
# Default-drop ingress: only the WireGuard tunnel, Docker bridges and the
# return path are allowed. HTTP is served on the VPN address only.
set -euo pipefail

VPN_IP="@VPN_IP@"
VPN_CIDR="@VPN_CIDR@"
VPN_IFACE="@VPN_IFACE@"
VPN_PORT="@VPN_PORT@"
SSH_PORT="@SSH_PORT@"
HTTP_PORT="@HTTP_PORT@"
APP_PORT="@APP_PORT@"
MODE="@MODE@"

NFT_IN="artex_vpn_only"
NFT_NAT="artex_vpn_nat"

die(){ printf '[artex-vpn-only] %s\n' "$*" >&2; exit 1; }

apply_rules(){
  command -v nft >/dev/null 2>&1 || die "nftables is required (apt-get install nftables)"
  nft delete table inet "$NFT_IN" 2>/dev/null || true
  nft delete table inet "$NFT_NAT" 2>/dev/null || true

  nft -f - <<RULES
table inet $NFT_IN {
  chain input {
    type filter hook input priority 0; policy drop;
    iifname "lo" accept comment "loopback"
    ct state established,related accept comment "return traffic"
    ct state invalid drop
    iifname "docker0" tcp dport 11434 accept comment "containers -> host Ollama only"
    iifname "br-*" tcp dport 11434 accept comment "containers -> host Ollama only"
    iifname "$VPN_IFACE" ip saddr $VPN_CIDR ct mark 0x41525458 accept comment "redirected HTTP"
    iifname "$VPN_IFACE" ip saddr $VPN_CIDR tcp dport $APP_PORT drop comment "app port only via VPN port $HTTP_PORT"
    iifname "$VPN_IFACE" ip saddr $VPN_CIDR tcp dport $SSH_PORT accept comment "SSH over VPN"
    iifname "$VPN_IFACE" ip saddr $VPN_CIDR tcp dport $HTTP_PORT accept comment "HTTP over VPN"
    iifname "$VPN_IFACE" ip saddr $VPN_CIDR tcp dport 443 accept comment "HTTPS over VPN"
    iifname "$VPN_IFACE" ip saddr $VPN_CIDR udp dport 53 accept comment "DNS over VPN"
    iifname "$VPN_IFACE" ip saddr $VPN_CIDR tcp dport 53 accept comment "DNS over VPN"
    iifname "$VPN_IFACE" ip saddr $VPN_CIDR ip protocol icmp accept comment "ICMP over VPN"
    udp dport $VPN_PORT accept comment "WireGuard handshake"
    udp sport 67 udp dport 68 accept comment "DHCPv4 client"
    icmpv6 type { nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept comment "IPv6 neighbor discovery"
    udp sport 547 udp dport 546 accept comment "DHCPv6 client"
  }
}
RULES

  if [ "$MODE" = "local" ]; then
    nft -f - <<RULES
table inet $NFT_NAT {
  chain prerouting {
    type nat hook prerouting priority -100; policy accept;
    ip daddr $VPN_IP tcp dport $HTTP_PORT ct mark set 0x41525458 redirect to :$APP_PORT comment "Artex HTTP via VPN"
  }
}
RULES
  fi
}

remove_rules(){
  nft delete table inet "$NFT_IN" 2>/dev/null || true
  nft delete table inet "$NFT_NAT" 2>/dev/null || true
}

status_rules(){
  echo "mode=$MODE vpn=$VPN_IFACE $VPN_IP http=$HTTP_PORT app=$APP_PORT ssh=$SSH_PORT wireguard=udp/$VPN_PORT"
  nft list table inet "$NFT_IN" 2>/dev/null || echo "table inet $NFT_IN: not loaded"
  nft list table inet "$NFT_NAT" 2>/dev/null || true
  echo "--- listeners ---"
  ss -lntup 2>/dev/null | grep -E ":($SSH_PORT|$HTTP_PORT|$APP_PORT)\b" || true
}

case "${1:-apply}" in
  apply) apply_rules ;;
  remove) remove_rules ;;
  status) status_rules ;;
  *) die "usage: $0 {apply|remove|status}" ;;
esac
GUARD
  sed -i \
    -e "s|@VPN_IP@|$VPN_IP|g" \
    -e "s|@VPN_CIDR@|$VPN_CIDR|g" \
    -e "s|@VPN_IFACE@|$VPN_IFACE|g" \
    -e "s|@VPN_PORT@|$VPN_PORT|g" \
    -e "s|@SSH_PORT@|$SSH_PORT|g" \
    -e "s|@HTTP_PORT@|$HTTP_PORT|g" \
    -e "s|@APP_PORT@|$APP_PORT|g" \
    -e "s|@MODE@|$mode|g" \
    "$tmp"

  if [ "$VPN_DRY_RUN" = 1 ]; then
    outdir="${TMPDIR:-/tmp}/artex-vpn-only-dry-run"
    mkdir -p "$outdir"
    cp "$tmp" "$outdir/artex-vpn-only"
    chmod 0755 "$outdir/artex-vpn-only"
    info "$(vmsg "dry-run guard: $outdir/artex-vpn-only" "guard dry-run: $outdir/artex-vpn-only")"
    echo "----- $outdir/artex-vpn-only -----"
    cat "$tmp"
    echo "----- end guard -----"
    rm -f "$tmp"
    return
  fi

  $SUDO install -m 0755 -o root -g root "$tmp" "$GUARD_BIN"
  rm -f "$tmp"
  ok "$(vmsg "Installed $GUARD_BIN ($mode mode)" "Instalado $GUARD_BIN (modo $mode)")"
}

configure_ssh(){
  local dropin_dir="/etc/ssh/sshd_config.d"
  local dropin="$dropin_dir/99-artex-vpn-only.conf"
  local socket_dir="/etc/systemd/system/ssh.socket.d"
  local socket_dropin="$socket_dir/99-artex-vpn-only.conf"
  local content="# Managed by Artex_Tuneado install.sh
# SSH is reachable only through the Shadow-Tunel WireGuard interface.
ListenAddress $VPN_IP"

  if [ "$VPN_DRY_RUN" = 1 ]; then
    echo "----- $dropin -----"
    printf '%s\n' "$content"
    echo "----- $socket_dropin (only if ssh.socket is enabled) -----"
    printf '[Socket]\nListenStream=\nListenStream=%s:%s\n' "$VPN_IP" "$SSH_PORT"
    echo "----- end ssh -----"
    return
  fi

  $SUDO mkdir -p "$dropin_dir"
  printf '%s\n' "$content" | $SUDO tee "$dropin" >/dev/null

  if ! $SUDO grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config 2>/dev/null; then
    warn "$(vmsg 'sshd_config does not include sshd_config.d; the firewall still blocks SSH from outside.' 'sshd_config no incluye sshd_config.d; el cortafuegos igualmente bloquea SSH desde fuera.')"
  fi

  local sshd_bin=""
  if command -v sshd >/dev/null 2>&1; then sshd_bin=$(command -v sshd); elif [ -x /usr/sbin/sshd ]; then sshd_bin=/usr/sbin/sshd; fi
  if [ -n "$sshd_bin" ]; then
    if ! $SUDO "$sshd_bin" -t; then
      $SUDO rm -f "$dropin"
      warn "$(vmsg 'sshd -t failed; the SSH drop-in was reverted. The firewall still blocks SSH from outside.' 'sshd -t falló; se revirtió el drop-in de SSH. El cortafuegos igualmente bloquea SSH desde fuera.')"
      return
    fi
  else
    warn "$(vmsg 'sshd binary not found; the firewall still blocks SSH from outside.' 'No se encontró el binario sshd; el cortafuegos igualmente bloquea SSH desde fuera.')"
  fi

  # Ubuntu 22.10+ uses socket activation; ListenAddress alone would be ignored.
  if systemctl cat ssh.socket >/dev/null 2>&1; then
    if systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null; then
      $SUDO mkdir -p "$socket_dir"
      printf '[Socket]\nListenStream=\nListenStream=%s:%s\n' "$VPN_IP" "$SSH_PORT" | $SUDO tee "$socket_dropin" >/dev/null
      $SUDO systemctl daemon-reload
      $SUDO systemctl restart ssh.socket 2>/dev/null || $SUDO systemctl start ssh.socket 2>/dev/null || \
        warn "$(vmsg 'Could not restart ssh.socket; check systemctl status ssh.socket.' 'No se pudo reiniciar ssh.socket; revisa systemctl status ssh.socket.')"
    fi
  fi

  $SUDO systemctl reload ssh 2>/dev/null || $SUDO systemctl reload sshd 2>/dev/null || true
  ok "$(vmsg "SSH restricted to $VPN_IP:$SSH_PORT (VPN only)." "SSH restringido a $VPN_IP:$SSH_PORT (solo VPN).")"
}

enable_guard(){
  local unit_content="[Unit]
Description=Artex VPN-only ingress firewall
Documentation=https://github.com/eliaselp/Shadow-Tunel
DefaultDependencies=no
After=network-pre.target nftables.service
Before=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$GUARD_BIN apply
ExecStop=$GUARD_BIN remove

[Install]
WantedBy=sysinit.target"

  if [ "$VPN_DRY_RUN" = 1 ]; then
    echo "----- $GUARD_UNIT -----"
    printf '%s\n' "$unit_content"
    echo "----- end unit -----"
    return
  fi

  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    printf '%s\n' "$unit_content" | $SUDO tee "$GUARD_UNIT" >/dev/null
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable artex-vpn-only.service >/dev/null 2>&1 || \
      warn "$(vmsg 'Could not enable artex-vpn-only.service at boot.' 'No se pudo habilitar artex-vpn-only.service al arranque.')"
    $SUDO systemctl restart artex-vpn-only.service || die "$(vmsg 'Could not apply the nftables policy; check systemctl status artex-vpn-only.' 'No se pudo aplicar la política nftables; revisa systemctl status artex-vpn-only.')"
    ok "$(vmsg 'Firewall applied and enabled at boot (artex-vpn-only.service).' 'Cortafuegos aplicado y habilitado al arranque (artex-vpn-only.service).')"
  else
    $SUDO "$GUARD_BIN" apply || die "$(vmsg 'Could not apply the nftables policy.' 'No se pudo aplicar la política nftables.')"
    warn "$(vmsg 'systemd is not available; reapply after reboot with: sudo artex-vpn-only apply' 'systemd no está disponible; reaplica tras reiniciar con: sudo artex-vpn-only apply')"
  fi
}

install_vpn_only(){
  local mode="$1"
  case "$mode" in docker|local) ;; *) die "$(vmsg "Invalid mode: $mode" "Modo no válido: $mode")" ;; esac
  if [ "$VPN_ONLY" != 1 ]; then
    warn "$(vmsg 'ARTEX_VPN_ONLY=0: VPN-only policy DISABLED. This exposes ports; use it only for isolated testing.' 'ARTEX_VPN_ONLY=0: política VPN-only DESACTIVADA. Esto expone puertos; úsalo solo en pruebas aisladas.')"
    return
  fi
  if [ "$VPN_DRY_RUN" = 1 ]; then
    VPN_IFACE="${VPN_IFACE:-wg0}"
    VPN_PORT="${VPN_PORT:-51820}"
  else
    need_root
    ensure_nft
  fi
  check_vpn
  write_guard "$mode"
  configure_ssh
  enable_guard
  ensure_ufw
  ensure_firewalld
  info "$(vmsg "Access: http://$VPN_IP (VPN only) · ssh <user>@$VPN_IP" "Acceso: http://$VPN_IP (solo VPN) · ssh <usuario>@$VPN_IP")"
}

ensure_env_kv(){
  local key="$1" val="$2"
  [ -f .env ] || return 0
  if grep -q "^[[:space:]]*${key}=" .env; then
    sed -i.bak "s|^[[:space:]]*${key}=.*|${key}=${val}|" .env
    rm -f .env.bak
  else
    printf '\n%s=%s\n' "$key" "$val" >> .env
  fi
  chmod 600 .env 2>/dev/null || true
  fix_owner .env
}

# Detect only; configuring ScopeWeaver never changes the host Ollama daemon.
choose_host_ollama(){
  OLLAMA_MODEL=''
  if command -v curl >/dev/null 2>&1 && curl -fsS --connect-timeout 1 --max-time 2 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then
    info "$(msg 'Detected Ollama on the host' '호스트에서 Ollama를 감지했습니다' "检测到主机上的 Ollama" "偵測到主機上的 Ollama" "ホスト上の Ollama を検出しました" "Se ha detectado Ollama en el equipo")" >&2
    if [ "$(ask "$(msg 'Configure ScopeWeaver to use host Ollama? (y/n)' 'ScopeWeaver에서 호스트 Ollama를 사용할까요? (y/n)' "配置 ScopeWeaver 使用主机上的 Ollama？(y/n)" "設定 ScopeWeaver 使用主機上的 Ollama？(y/n)" "ホスト上の Ollama を ScopeWeaver で使用しますか？(y/n)" "¿Configurar ScopeWeaver para usar Ollama del equipo? (y/n)")" n)" = y ]; then
      OLLAMA_MODEL="$(ask "$(msg 'Downloaded model name (no download will be started)' '이미 다운로드한 모델 이름 (다운로드하지 않습니다)' "已下载的模型名称（不会开始下载）" "已下載的模型名稱（不會開始下載）" "ダウンロード済みのモデル名（ダウンロードは開始しません）" "Nombre del modelo descargado (no se iniciará ninguna descarga)")" 'qwen2.5-coder:7b')"
      case "$OLLAMA_MODEL" in *[!A-Za-z0-9_./:@-]*|'') die "$(msg 'Invalid model name' '잘못된 모델 이름' "模型名称无效" "模型名稱無效" "モデル名が無効です" "Nombre de modelo no válido")" ;; esac
    fi
  fi
}

# ── docker environment detection / auto-install ─────────────
ensure_docker(){
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    ok "$(msg 'Found docker and docker compose' 'docker와 docker compose를 감지했습니다' "已找到 docker 和 docker compose" "已找到 docker 和 docker compose" "docker と docker compose が見つかりました" "Se han encontrado docker y docker compose")"; return
  fi
  warn "$(msg 'docker / docker compose not found' 'docker / docker compose를 찾지 못했습니다' "未找到 docker / docker compose" "找不到 docker / docker compose" "docker / docker compose が見つかりません" "No se ha encontrado docker / docker compose")"
  case "$(uname -s)" in
    Linux)
      if [ "$(ask "$(msg 'Install Docker automatically? (y/n)' 'Docker를 자동으로 설치할까요? (y/n)' "自动安装 Docker？(y/n)" "自動安裝 Docker？(y/n)" "Docker を自動インストールしますか？(y/n)" "¿Instalar Docker automáticamente? (y/n)")" y)" = y ]; then
        curl -fsSL https://get.docker.com | sh
        sudo usermod -aG docker "$USER" || true
        ok "$(msg 'Docker installed (group change needs re-login to use without sudo)' 'Docker 설치 완료 (그룹 변경은 재로그인 후 sudo 없이 적용)' "Docker 已安装（更改用户组后需重新登录才能免 sudo 使用）" "Docker 已安裝（變更使用者群組後須重新登入，才能不使用 sudo 執行）" "Docker をインストールしました（グループ変更後、sudo なしで使用するには再ログインが必要です）" "Docker instalado (hay que volver a iniciar sesión para usarlo sin sudo tras el cambio de grupo)")"
      else
        die "$(msg 'Please install docker yourself and retry' 'docker를 직접 설치한 뒤 다시 시도하세요' "请自行安装 docker 后重试" "請自行安裝 docker 後再試" "docker を手動でインストールしてから再試行してください" "Instala docker manualmente y vuelve a intentarlo")"
      fi ;;
    Darwin) die "$(msg 'On macOS install Docker Desktop: https://www.docker.com/products/docker-desktop/' 'macOS에서는 Docker Desktop을 설치하세요: https://www.docker.com/products/docker-desktop/' "在 macOS 上请安装 Docker Desktop：https://www.docker.com/products/docker-desktop/" "在 macOS 上請安裝 Docker Desktop：https://www.docker.com/products/docker-desktop/" "macOS では Docker Desktop をインストールしてください: https://www.docker.com/products/docker-desktop/" "En macOS, instala Docker Desktop: https://www.docker.com/products/docker-desktop/")" ;;
    *)      die "$(msg 'Please install docker yourself and retry' 'docker를 직접 설치한 뒤 다시 시도하세요' "请自行安装 docker 后重试" "請自行安裝 docker 後再試" "docker を手動でインストールしてから再試行してください" "Instala docker manualmente y vuelve a intentarlo")" ;;
  esac
}

# ── ① all-in-Docker ─────────────────────────────────────────
install_docker(){
  ensure_docker
  if [ ! -f .env ]; then
    cp .env.example .env 2>/dev/null || true
    local pw key
    pw="$(ask "$(msg 'Postgres password (Enter for a random one)' 'Postgres 비밀번호 (Enter 시 무작위 생성)' "Postgres 密码（按 Enter 随机生成）" "Postgres 密碼（按 Enter 隨機產生）" "Postgres のパスワード（Enter でランダム生成）" "Contraseña de Postgres (Enter para generar una aleatoria)")" "$(rand)")"
    if printf '%s' "$pw" | grep -qE '[@:/?#%&|[:space:]\\]|\[|\]'; then
      die "$(vmsg 'Use a Postgres password without spaces or @ : / ? # % & | \\ [ ] (or press Enter for a random one).' 'Usa una contraseña de Postgres sin espacios ni @ : / ? # % & | \\ [ ] (o pulsa Enter para una aleatoria).')"
    fi
    key="$(ask "$(msg 'ANTHROPIC_API_KEY (optional, can set later in the UI)' 'ANTHROPIC_API_KEY (선택, 나중에 UI에서 설정 가능)' "ANTHROPIC_API_KEY（可选，稍后可在界面中设置）" "ANTHROPIC_API_KEY（選填，之後可在介面中設定）" "ANTHROPIC_API_KEY（任意。後から画面で設定できます）" "ANTHROPIC_API_KEY (opcional; se puede configurar después en la interfaz)")" '')"
    sed -i.bak "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=${pw}|" .env
    sed -i.bak "s|^ANTHROPIC_API_KEY=.*|ANTHROPIC_API_KEY=${key}|" .env
    rm -f .env.bak
    choose_host_ollama
    if [ -n "$OLLAMA_MODEL" ]; then
      sed -i.bak 's|^SCOPEWEAVER_LLM_PROVIDER=.*|SCOPEWEAVER_LLM_PROVIDER=ollama|' .env
      sed -i.bak "s|^SCOPEWEAVER_LLM_MODEL=.*|SCOPEWEAVER_LLM_MODEL=${OLLAMA_MODEL}|" .env
      sed -i.bak 's|^SCOPEWEAVER_LLM_BASE_URL=.*|SCOPEWEAVER_LLM_BASE_URL=http://host.docker.internal:11434|' .env
      rm -f .env.bak
    fi
    ok "$(msg '.env generated (POSTGRES_PASSWORD set)' '.env 생성 완료 (POSTGRES_PASSWORD 설정됨)' ".env 已生成（POSTGRES_PASSWORD 已设置）" ".env 已產生（POSTGRES_PASSWORD 已設定）" ".env を生成しました（POSTGRES_PASSWORD 設定済み）" ".env generado (POSTGRES_PASSWORD configurado)")"
  else
    info "$(msg 'Reusing existing .env' '기존 .env를 그대로 사용합니다' "复用现有 .env" "沿用現有的 .env" "既存の .env を再利用します" "Se reutiliza el archivo .env existente")"
  fi
  chmod 600 .env 2>/dev/null || true
  fix_owner .env
  mkdir -p data
  chmod 700 data
  fix_owner data
  ok "$(vmsg 'Secrets protected: .env 600, data/ 700.' 'Secretos protegidos: .env 600, data/ 700.')"
  info "$(msg 'Building ScopeWeaver from this checkout…' '현재 소스로 ScopeWeaver를 빌드합니다…' "正在从当前工作副本构建 ScopeWeaver…" "正在從目前的工作副本建置 ScopeWeaver…" "このチェックアウトから ScopeWeaver をビルドしています…" "Compilando ScopeWeaver desde esta copia de trabajo…")"
  ensure_env_kv "ARTEX_VPN_IP" "$VPN_IP"
  ensure_env_kv "ARTEX_HTTP_PORT" "$HTTP_PORT"
  install_vpn_only docker
  assert_private_ports
  docker compose build scopeweaver
  docker compose up -d
  ok "$(msg "Started → http://${VPN_IP} (VPN only)" "시작 완료 → http://${VPN_IP} (VPN 전용)" "已启动 → http://${VPN_IP}（仅 VPN）" "已啟動 → http://${VPN_IP}（僅 VPN）" "起動しました → http://${VPN_IP}（VPN のみ）" "Iniciado → http://${VPN_IP} (solo VPN)")"
  info "$(msg 'View logs: docker compose logs -f scopeweaver' '로그 보기: docker compose logs -f scopeweaver' "查看日志：docker compose logs -f scopeweaver" "檢視記錄：docker compose logs -f scopeweaver" "ログを表示: docker compose logs -f scopeweaver" "Ver registros: docker compose logs -f scopeweaver")"
}

# ── ② build and run locally ─────────────────────────────────
install_local(){
  echo "$(msg 'Database setup:' '데이터베이스 설치 방식:' "数据库设置：" "資料庫設定：" "データベースの設定:" "Configuración de la base de datos:")"
  echo "  1) $(msg 'Connect to an existing PostgreSQL' '기존 PostgreSQL에 연결' "连接现有 PostgreSQL" "連線至現有的 PostgreSQL" "既存の PostgreSQL に接続" "Conectar a un PostgreSQL existente")"
  echo "  2) $(msg 'Start a PostgreSQL with Docker (needs docker)' 'Docker로 PostgreSQL 하나 띄우기 (docker 필요)' "使用 Docker 启动 PostgreSQL（需要 docker）" "使用 Docker 啟動 PostgreSQL（需要 docker）" "Docker で PostgreSQL を起動（docker が必要）" "Iniciar PostgreSQL con Docker (requiere docker)")"
  case "$(ask "$(msg 'Choose' '선택' "请选择" "請選擇" "選択" "Elige")" 1)" in
    2)
      ensure_docker
      local pw; pw="$(ask "$(msg 'Postgres password (Enter for a random one)' 'Postgres 비밀번호 (Enter 시 무작위 생성)' "Postgres 密码（按 Enter 随机生成）" "Postgres 密碼（按 Enter 隨機產生）" "Postgres のパスワード（Enter でランダム生成）" "Contraseña de Postgres (Enter para generar una aleatoria)")" "$(rand)")"
      case "$pw" in *'"'*|*\\*|*[[:space:]]*) die "$(vmsg 'Use a Postgres password without spaces, double quotes or backslashes (or press Enter for a random one).' 'Usa una contraseña de Postgres sin espacios, comillas dobles ni barras invertidas (o pulsa Enter para una aleatoria).')" ;; esac
      local envf
      envf=$(mktemp "${TMPDIR:-/tmp}/scopeweaver-pg.XXXXXX")
      chmod 600 "$envf"
      printf 'POSTGRES_PASSWORD=%s\n' "$pw" > "$envf"
      docker network create scopeweaver-db-local >/dev/null 2>&1 || true
      if ! docker run -d --name scopeweaver-pg --network scopeweaver-db-local -p 127.0.0.1:5432:5432 \
           --env-file "$envf" -e POSTGRES_USER=artex -e POSTGRES_DB=artex \
           -v scopeweaver-pg:/var/lib/postgresql/data postgres:16-alpine; then
        rm -f "$envf"
        die "$(vmsg 'Could not start PostgreSQL.' 'No se pudo iniciar PostgreSQL.')"
      fi
      rm -f "$envf"
      DB_HOST=127.0.0.1 DB_PORT=5432 DB_USER=artex DB_PASS="$pw" DB_NAME=artex DB_SSL=disable ;;
    *)
      DB_HOST="$(ask "$(msg 'Database host' '데이터베이스 주소' "数据库主机" "資料庫主機" "データベースのホスト" "Servidor de la base de datos")" 127.0.0.1)"
      DB_PORT="$(ask "$(msg 'Port' '포트' "端口" "連接埠" "ポート" "Puerto")" 5432)"
      DB_USER="$(ask "$(msg 'User' '계정' "用户" "使用者" "ユーザー" "Usuario")" artex)"
      DB_PASS="$(ask "$(msg 'Password' '비밀번호' "密码" "密碼" "パスワード" "Contraseña")" '')"
      DB_NAME="$(ask "$(msg 'Database name' '데이터베이스 이름' "数据库名称" "資料庫名稱" "データベース名" "Nombre de la base de datos")" artex)"
      DB_SSL="$(ask "$(msg 'sslmode (disable/require)' 'sslmode (disable/require)' "sslmode（SSL 模式，disable/require）" "sslmode（SSL 模式，disable/require）" "sslmode（SSL モード、disable/require）" "Modo sslmode (disable/require)")" disable)" ;;
  esac

  # Existing configuration belongs to the operator; never overwrite it.
  if [ -f config.json ]; then
    info "$(msg 'Reusing existing config.json' '기존 config.json을 그대로 사용합니다' "复用现有 config.json" "沿用現有的 config.json" "既存の config.json を再利用します" "Se reutiliza el archivo config.json existente")"
  else
    choose_host_ollama
    local llm_json=''
    if [ -n "$OLLAMA_MODEL" ]; then
      llm_json=", \"llm\": {\"provider\": \"ollama\", \"base_url\": \"http://127.0.0.1:11434\", \"model\": \"${OLLAMA_MODEL}\", \"context_window_k\": 32, \"keep_alive\": \"30m\", \"llm_max_concurrent\": 1}"
    fi
  cat > config.json <<JSON
{
  "database": {
    "host": "${DB_HOST}",
    "port": ${DB_PORT},
    "user": "${DB_USER}",
    "password": "${DB_PASS}",
    "dbname": "${DB_NAME}",
    "sslmode": "${DB_SSL}"
  }${llm_json}
}
JSON
  ok "$(msg 'config.json generated' 'config.json 생성 완료' "config.json 已生成" "config.json 已產生" "config.json を生成しました" "config.json generado")"
  fi

  chmod 600 config.json 2>/dev/null || true
  fix_owner config.json
  mkdir -p data
  chmod 700 data
  fix_owner data
  ok "$(vmsg 'Secrets protected: config.json 600, data/ 700.' 'Secretos protegidos: config.json 600, data/ 700.')"

  # go environment check
  command -v go >/dev/null 2>&1 || die "$(msg 'Go not found, install Go (>=1.26): https://go.dev/dl/' 'Go를 찾지 못했습니다. Go(>=1.26)를 먼저 설치하세요: https://go.dev/dl/' "未找到 Go，请先安装 Go (>=1.26)：https://go.dev/dl/" "找不到 Go，請先安裝 Go (>=1.26)：https://go.dev/dl/" "Go が見つかりません。Go (>=1.26) をインストールしてください: https://go.dev/dl/" "No se ha encontrado Go; instala Go (>=1.26): https://go.dev/dl/")"
  ok "Go: $(go version)"

  # Embedding the frontend needs node to produce the static output
  if command -v npm >/dev/null 2>&1; then
    info "$(msg 'Building the frontend static output…' '프런트엔드 정적 산출물을 빌드합니다…' "正在构建前端静态文件…" "正在建置前端靜態檔案…" "フロントエンドの静的ファイルをビルドしています…" "Generando los archivos estáticos del frontend…")"
    ( cd web && npm ci && npm run build:static )
    mkdir -p server/webui && rm -rf server/webui/dist && cp -r web/out server/webui/dist
    info "$(msg 'Compiling the single binary with the frontend embedded…' '프런트엔드가 내장된 단일 바이너리를 컴파일합니다…' "正在编译内嵌前端的单一二进制文件…" "正在編譯內嵌前端的單一執行檔…" "フロントエンドを埋め込んだ単一バイナリをコンパイルしています…" "Compilando un único binario con el frontend integrado…")"
    CGO_ENABLED=0 go build -tags embedui -trimpath -o scopeweaver ./cmd/artex
  else
    warn "$(msg 'npm not found: building the backend WITHOUT the embedded frontend (run npm run dev for the frontend)' 'npm을 찾지 못함: 프런트엔드 미내장 백엔드를 빌드합니다 (프런트엔드는 따로 npm run dev)' "未找到 npm：仅构建不含前端的后端（请运行 npm run dev 启动前端）" "找不到 npm：僅建置未內嵌前端的後端（請執行 npm run dev 啟動前端）" "npm が見つかりません。フロントエンドを含めずバックエンドのみビルドします（フロントエンドは npm run dev で起動してください）" "No se ha encontrado npm: se compila el backend SIN el frontend integrado (ejecuta npm run dev para el frontend)")"
    CGO_ENABLED=0 go build -o scopeweaver ./cmd/artex
  fi
  ok "$(msg 'Build complete → ./scopeweaver' '컴파일 완료 → ./scopeweaver' "构建完成 → ./scopeweaver" "建置完成 → ./scopeweaver" "ビルド完了 → ./scopeweaver" "Compilación terminada → ./scopeweaver")"

  install_vpn_only local
  info "$(msg 'Starting… (Ctrl-C to quit)' '시작합니다… (Ctrl-C로 종료)' "正在启动…（按 Ctrl-C 退出）" "正在啟動…（按 Ctrl-C 結束）" "起動しています…（Ctrl-C で終了）" "Iniciando… (Ctrl-C para salir)")"
  info "$(vmsg "Access: http://$VPN_IP (VPN only) · ssh <user>@$VPN_IP" "Acceso: http://$VPN_IP (solo VPN) · ssh <usuario>@$VPN_IP")"
  ARTEX_LISTEN_ADDR="${VPN_IP}:${APP_PORT}" ./start.sh
}

# Re-apply or inspect the VPN-only policy without reinstalling the app.
case "${1:-}" in
  --vpn-only-apply)
    install_vpn_only "${ARTEX_VPN_MODE:-docker}"
    exit 0 ;;
  --vpn-only-dry-run)
    VPN_DRY_RUN=1
    install_vpn_only "${ARTEX_VPN_MODE:-docker}"
    exit 0 ;;
  --vpn-only-status)
    need_root
    [ -x "$GUARD_BIN" ] || die "$(vmsg "$GUARD_BIN not found; run install.sh first." "No se encontró $GUARD_BIN; ejecuta install.sh primero.")"
    $SUDO "$GUARD_BIN" status
    exit 0 ;;
  --vpn-only-remove)
    need_root
    if [ -x "$GUARD_BIN" ]; then $SUDO "$GUARD_BIN" remove; fi
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
      $SUDO systemctl disable --now artex-vpn-only.service 2>/dev/null || true
      $SUDO rm -f "$GUARD_UNIT"
      $SUDO systemctl daemon-reload
    fi
    warn "$(vmsg 'Firewall removed. The SSH drop-in remains; review it before exposing the host.' 'Cortafuegos eliminado. El drop-in de SSH permanece; revísalo antes de exponer el host.')"
    exit 0 ;;
esac

echo "=============================="
echo "  $(msg 'ScopeWeaver install' 'ScopeWeaver 설치' "安装 ScopeWeaver" "安裝 ScopeWeaver" "ScopeWeaver のインストール" "Instalación de ScopeWeaver")"
echo "  1) $(msg 'All-in-Docker install' '전부 Docker로 설치' "全部使用 Docker 安装" "全部使用 Docker 安裝" "すべて Docker でインストール" "Instalación completa con Docker")"
echo "  2) $(msg 'Local run (go build)' '로컬 실행 (go 컴파일)' "本地运行 (go build)" "本機執行 (go build)" "ローカルで実行 (go build)" "Ejecución local (go build)")"
echo "=============================="
case "$(ask "$(msg 'Choose' '선택' "请选择" "請選擇" "選択" "Elige")" 1)" in
  1) install_docker ;;
  2) install_local ;;
  *) die "$(msg 'Invalid choice' '잘못된 선택' "选项无效" "選項無效" "選択が無効です" "Opción no válida")" ;;
esac
