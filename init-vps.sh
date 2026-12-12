#!/usr/bin/env bash
set -Eeuo pipefail

# VPS first-login initializer.
# Defaults:
#   - run as root
#   - create user "nini"
#   - fetch SSH public keys from https://github.com/telly3e.keys
#   - move SSH to port 22222
#   - disable root login and password login
#   - enable time sync
#   - configure swap
#   - install UFW and SSHGuard by default
#   - optionally install Caddy with the Cloudflare DNS plugin

DEFAULT_DOOKI_EDGE_URL="https://dooki.cloud/edge-nodes.php"
SCRIPT_PATH="${BASH_SOURCE[0]:-}"
if [[ -n "$SCRIPT_PATH" && "$SCRIPT_PATH" != "-" ]]; then
  SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_PATH")" >/dev/null 2>&1 && pwd -P)"
else
  SCRIPT_DIR="$(pwd -P)"
fi
NEW_USER="nini"
SSH_PORT="22222"
GITHUB_USER="telly3e"
PUBKEY_URL=""
PUBKEY_INLINE=""
SWAP_SIZE="2G"
ENABLE_SWAP="yes"
ENABLE_UFW="yes"
ENABLE_SSHGUARD="yes"
INSTALL_CADDY="ask"
ASSUME_YES="no"
DOOKI_EDGE_URL="${VPS_INIT_DOOKI_EDGE_URL:-$DEFAULT_DOOKI_EDGE_URL}"
CLOUDFLARE_IPV4_URL="${VPS_INIT_CLOUDFLARE_IPV4_URL:-https://www.cloudflare.com/ips-v4}"
CLOUDFLARE_IPV6_URL="${VPS_INIT_CLOUDFLARE_IPV6_URL:-https://www.cloudflare.com/ips-v6}"
CDN_SYNC_DIR="/opt/cdn-ip-sync"
CDN_SYNC_SCRIPT="${CDN_SYNC_DIR}/sync-cdn-ips.sh"

OS_FAMILY=""
INIT_SYSTEM=""
SUDO_GROUP=""
TIME_SYNC_LABEL=""

SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
SSHD_DROPIN_FILE="${SSHD_DROPIN_DIR}/99-vps-init-hardening.conf"
BACKUP_DIR="/root/vps-init-backups"
CAN_PROMPT="no"
if [[ -t 0 ]]; then
  CAN_PROMPT="yes"
fi

log() {
  printf '\n[+] %s\n' "$*"
}

warn() {
  printf '\n[!] %s\n' "$*" >&2
}

die() {
  printf '\n[ERROR] %s\n' "$*" >&2
  exit 1
}

detect_platform() {
  local os_id=""

  if [[ -r /etc/os-release ]]; then
    os_id="$(awk -F= '$1 == "ID" {gsub(/\"/, "", $2); print $2; exit}' /etc/os-release)"
  fi

  if [[ "$os_id" == "alpine" || -e /etc/alpine-release ]]; then
    OS_FAMILY="alpine"
    INIT_SYSTEM="openrc"
    SUDO_GROUP="wheel"
    TIME_SYNC_LABEL="chrony/OpenRC"
  elif [[ "$os_id" == "debian" || "$os_id" == "ubuntu" || -n "$(command -v apt-get 2>/dev/null || true)" ]]; then
    OS_FAMILY="debian"
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
      INIT_SYSTEM="systemd"
    else
      INIT_SYSTEM="sysvinit"
    fi
    SUDO_GROUP="sudo"
    TIME_SYNC_LABEL="systemd-timesyncd"
  else
    die "Unsupported operating system. This script supports Alpine, Debian, and Ubuntu."
  fi
}

enable_alpine_community_repo() {
  [[ "$OS_FAMILY" == "alpine" ]] || return 0
  [[ -f /etc/apk/repositories ]] || die "/etc/apk/repositories not found. Cannot enable Alpine community repository."

  if grep -Eq '/community([[:space:]]|$)' /etc/apk/repositories; then
    return 0
  fi

  if command -v setup-apkrepos >/dev/null 2>&1; then
    setup-apkrepos -c || true
    if grep -Eq '/community([[:space:]]|$)' /etc/apk/repositories; then
      return 0
    fi
  fi

  local main_repo=""
  main_repo="$(awk '!/^[[:space:]]*#/ && /\/main([[:space:]]|$)/ {sub(/[[:space:]]+$/, "", $1); sub(/\/main$/, "", $1); print $1; exit}' /etc/apk/repositories)"
  [[ -n "$main_repo" ]] || die "Alpine community repository is required, but no main repository was found in /etc/apk/repositories."

  backup_file /etc/apk/repositories
  printf '%s/community\n' "$main_repo" >> /etc/apk/repositories
}

run_package_update() {
  if [[ "$OS_FAMILY" == "alpine" ]]; then
    apk update
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
  fi
}

usage() {
  cat <<EOF
Usage: bash init-vps.sh [options]

Options:
  --user USER              Linux sudo user to create, default: nini
  --ssh-port PORT          SSH port after hardening, default: 22222
  --github-user USER       Fetch keys from https://github.com/USER.keys, default: telly3e
  --pubkey-url URL         Fetch SSH public keys from custom URL
  --pubkey KEY             Add one inline SSH public key
  --swap-size SIZE         Swap file size, default: 2G
  --no-swap                Skip swap setup
  --no-ufw                 Skip UFW installation and configuration
  --no-sshguard            Skip SSHGuard installation and service enablement
  --install-caddy          Install Caddy, Cloudflare DNS plugin, and daily CDN IP sync
  --no-caddy               Skip Caddy without prompt
  --yes                    Non-interactive mode; answers yes to safe prompts
  -h, --help               Show this help

Examples:
  bash init-vps.sh
  curl -fsSL https://raw.githubusercontent.com/telly3e/vps-first-initializer/main/init-vps.sh | bash
  apk add --no-cache bash curl && bash init-vps.sh --yes --no-caddy
  bash init-vps.sh --yes --install-caddy
  bash init-vps.sh --github-user telly3e --ssh-port 22222 --no-caddy
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)
      NEW_USER="${2:?missing user}"
      shift 2
      ;;
    --ssh-port)
      SSH_PORT="${2:?missing port}"
      shift 2
      ;;
    --github-user)
      GITHUB_USER="${2:?missing GitHub user}"
      shift 2
      ;;
    --pubkey-url)
      PUBKEY_URL="${2:?missing public key URL}"
      shift 2
      ;;
    --pubkey)
      if [[ -n "$PUBKEY_INLINE" ]]; then
        PUBKEY_INLINE="${PUBKEY_INLINE}"$'\n'"${2:?missing public key}"
      else
        PUBKEY_INLINE="${2:?missing public key}"
      fi
      shift 2
      ;;
    --swap-size)
      SWAP_SIZE="${2:?missing swap size}"
      shift 2
      ;;
    --no-swap)
      ENABLE_SWAP="no"
      shift
      ;;
    --no-ufw)
      ENABLE_UFW="no"
      shift
      ;;
    --no-sshguard)
      ENABLE_SSHGUARD="no"
      shift
      ;;
    --install-caddy)
      INSTALL_CADDY="yes"
      shift
      ;;
    --no-caddy)
      INSTALL_CADDY="no"
      shift
      ;;
    --yes)
      ASSUME_YES="yes"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      die "Unknown option: $1"
      ;;
  esac
done

need_root() {
  [[ "$(id -u)" -eq 0 ]] || die "Please run this script as root."
}

validate_inputs() {
  [[ "$NEW_USER" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || die "Invalid Linux user name: $NEW_USER"
  [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || die "Invalid SSH port: $SSH_PORT"
  (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || die "Invalid SSH port: $SSH_PORT"

  if [[ -z "$PUBKEY_URL" && -z "$PUBKEY_INLINE" ]]; then
    PUBKEY_URL="https://github.com/${GITHUB_USER}.keys"
  fi
}

confirm_plan() {
  local cdn_sync_summary="disabled"
  if [[ "$INSTALL_CADDY" == "yes" ]]; then
    cdn_sync_summary="${CDN_SYNC_SCRIPT} (${DOOKI_EDGE_URL} + Cloudflare IPv4/IPv6)"
  fi

  cat <<EOF

This script will initialize the VPS with:
  User                  : ${NEW_USER}
  Passwordless sudo     : enabled for ${NEW_USER}
  SSH port              : ${SSH_PORT}
  Public key source     : ${PUBKEY_URL:-inline key}
  Root SSH login        : disabled
  Password SSH login    : disabled
  Platform              : ${OS_FAMILY} (${INIT_SYSTEM})
  Time sync             : ${TIME_SYNC_LABEL}
  Swap                  : ${ENABLE_SWAP}, size=${SWAP_SIZE}
  UFW                   : ${ENABLE_UFW}
  SSHGuard              : ${ENABLE_SSHGUARD}
  Caddy                 : ${INSTALL_CADDY}
  CDN IP auto-sync      : ${cdn_sync_summary}

EOF

  if [[ "$ASSUME_YES" != "yes" ]]; then
    if [[ "$CAN_PROMPT" != "yes" ]]; then
      warn "Non-interactive stdin detected; continuing with default choices. Pass --yes to silence this warning."
      return 0
    fi
    read -r -p "Continue? Type YES to proceed: " answer
    [[ "$answer" == "YES" ]] || die "Cancelled."
  fi
}

run_apt_update() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
}

install_base_packages() {
  log "Installing base packages"

  if [[ "$OS_FAMILY" == "alpine" ]]; then
    enable_alpine_community_repo

    run_package_update
    local packages=(
      bash
      ca-certificates
      chrony
      chrony-openrc
      curl
      e2fsprogs
      e2fsprogs-extra
      findmnt
      musl-utils
      openssh-server
      openssh-server-common-openrc
      sudo
      util-linux-misc
    )

    if [[ "$ENABLE_UFW" == "yes" ]]; then
      packages+=(ip6tables ufw)
    fi

    if [[ "$ENABLE_SSHGUARD" == "yes" ]]; then
      packages+=(sshguard sshguard-openrc)
    fi

    apk add --no-cache "${packages[@]}"
    return 0
  fi

  run_package_update
  local packages=(
    ca-certificates
    curl
    gnupg
    openssh-server
    sudo
    e2fsprogs
    util-linux
  )

  if [[ "$ENABLE_UFW" == "yes" ]]; then
    packages+=(ufw)
  fi

  if [[ "$ENABLE_SSHGUARD" == "yes" ]]; then
    packages+=(sshguard)
  fi

  apt-get install -y "${packages[@]}"
}

backup_file() {
  local file="$1"
  [[ -e "$file" ]] || return 0
  mkdir -p "$BACKUP_DIR"
  cp -a "$file" "${BACKUP_DIR}/$(basename "$file").bak.$(date +%F-%H%M%S)"
}

ensure_user() {
  log "Creating sudo user: ${NEW_USER}"

  if ! getent passwd "$NEW_USER" >/dev/null; then
    if [[ "$OS_FAMILY" == "alpine" ]]; then
      adduser -D -s /bin/ash "$NEW_USER"
    else
      adduser --disabled-password --gecos "" "$NEW_USER"
    fi
  fi

  if [[ "$OS_FAMILY" == "alpine" ]]; then
    adduser "$NEW_USER" "$SUDO_GROUP" >/dev/null 2>&1 || true
    passwd -u "$NEW_USER" >/dev/null 2>&1 || warn "Could not unlock ${NEW_USER}; Alpine may reject SSH key login for a locked account."
  else
    usermod -aG "$SUDO_GROUP" "$NEW_USER"
  fi

  local sudoers_file="/etc/sudoers.d/90-${NEW_USER}-nopasswd"
  install -d -m 0750 /etc/sudoers.d
  printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$NEW_USER" > "$sudoers_file"
  chmod 0440 "$sudoers_file"
  visudo -cf "$sudoers_file" >/dev/null
}

valid_public_keys() {
  awk '
    /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519|sk-ecdsa-sha2-nistp256)[[:space:]]/ {
      print
    }
  '
}

install_public_keys() {
  log "Installing SSH public keys for ${NEW_USER}"

  local home group
  home="$(getent passwd "$NEW_USER" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || die "Home directory for ${NEW_USER} not found."
  group="$(id -gn "$NEW_USER")"
  [[ -n "$group" ]] || die "Primary group for ${NEW_USER} not found."

  local ssh_dir="${home}/.ssh"
  local auth_keys="${ssh_dir}/authorized_keys"
  local tmp_keys
  tmp_keys="$(mktemp)"

  if [[ -n "$PUBKEY_URL" ]]; then
    curl -fsSL "$PUBKEY_URL" | valid_public_keys > "$tmp_keys"
  else
    printf '%s\n' "$PUBKEY_INLINE" | valid_public_keys > "$tmp_keys"
  fi

  [[ -s "$tmp_keys" ]] || die "No valid SSH public key found from ${PUBKEY_URL:-inline key}."

  install -d -m 0700 -o "$NEW_USER" -g "$group" "$ssh_dir"
  touch "$auth_keys"
  chmod 0600 "$auth_keys"

  cat "$tmp_keys" >> "$auth_keys"
  awk '!seen[$0]++' "$auth_keys" > "${auth_keys}.tmp"
  mv "${auth_keys}.tmp" "$auth_keys"
  chown -R "$NEW_USER:$group" "$ssh_dir"
  chmod 0700 "$ssh_dir"
  chmod 0600 "$auth_keys"
  rm -f "$tmp_keys"

  [[ -s "$auth_keys" ]] || die "${auth_keys} is empty; refusing to harden SSH."
}

detect_sshd_service() {
  if [[ "$INIT_SYSTEM" == "openrc" ]]; then
    if [[ -x /etc/init.d/sshd ]]; then
      echo "sshd"
    elif [[ -x /etc/init.d/ssh ]]; then
      echo "ssh"
    else
      echo ""
    fi
  elif command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q '^ssh\.service'; then
    echo "ssh"
  elif command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q '^sshd\.service'; then
    echo "sshd"
  else
    echo ""
  fi
}

ensure_sshd_include() {
  if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
  fi
}

comment_managed_sshd_directives() {
  local file="$1"
  sed -i -E \
    -e 's/^([[:space:]]*)Port[[:space:]]+/\1# Managed by init-vps: Port /' \
    -e 's/^([[:space:]]*)PubkeyAuthentication[[:space:]]+/\1# Managed by init-vps: PubkeyAuthentication /' \
    -e 's/^([[:space:]]*)PasswordAuthentication[[:space:]]+/\1# Managed by init-vps: PasswordAuthentication /' \
    -e 's/^([[:space:]]*)KbdInteractiveAuthentication[[:space:]]+/\1# Managed by init-vps: KbdInteractiveAuthentication /' \
    -e 's/^([[:space:]]*)ChallengeResponseAuthentication[[:space:]]+/\1# Managed by init-vps: ChallengeResponseAuthentication /' \
    -e 's/^([[:space:]]*)UsePAM[[:space:]]+/\1# Managed by init-vps: UsePAM /' \
    -e 's/^([[:space:]]*)PermitRootLogin[[:space:]]+/\1# Managed by init-vps: PermitRootLogin /' \
    -e 's/^([[:space:]]*)PermitEmptyPasswords[[:space:]]+/\1# Managed by init-vps: PermitEmptyPasswords /' \
    "$file"
}

comment_existing_sshd_directives() {
  log "Disabling conflicting SSH directives"

  local file
  backup_file /etc/ssh/sshd_config
  comment_managed_sshd_directives /etc/ssh/sshd_config

  if [[ -d "$SSHD_DROPIN_DIR" ]]; then
    while IFS= read -r -d '' file; do
      [[ "$file" == "$SSHD_DROPIN_FILE" ]] && continue
      backup_file "$file"
      comment_managed_sshd_directives "$file"
    done < <(find "$SSHD_DROPIN_DIR" -maxdepth 1 -type f -name '*.conf' -print0)
  fi
}

write_sshd_hardening() {
  log "Writing SSH hardening config"

  local use_pam_line
  if [[ "$OS_FAMILY" == "alpine" ]]; then
    use_pam_line="# PAM is intentionally disabled; Alpine's default OpenSSH server has no PAM support"
  else
    use_pam_line="UsePAM yes"
  fi

  install -d -m 0755 "$SSHD_DROPIN_DIR"
  backup_file "$SSHD_DROPIN_FILE"

  cat > "$SSHD_DROPIN_FILE" <<EOF
# Generated by init-vps.sh
Port ${SSH_PORT}

PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin no
PermitEmptyPasswords no

${use_pam_line}
X11Forwarding no
MaxAuthTries 3
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
}

open_firewall_port() {
  local port="$1"

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi active; then
    log "Allowing ${port}/tcp in ufw"
    ufw allow "${port}/tcp" >/dev/null || true
  fi

  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    log "Allowing ${port}/tcp in firewalld"
    firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null || true
    firewall-cmd --reload >/dev/null || true
  fi
}

restart_sshd() {
  log "Testing and restarting SSH"
  sshd -t

  local service=""
  service="$(detect_sshd_service)"

  if [[ "$INIT_SYSTEM" == "openrc" ]]; then
    [[ -n "$service" ]] || die "Could not find an OpenRC SSH service script."
    rc-update add "$service" default >/dev/null 2>&1 || true
    rc-service "$service" restart || rc-service "$service" start || die "Could not restart SSH service: ${service}."
  elif [[ "$INIT_SYSTEM" == "systemd" && -n "$service" ]]; then
    systemctl restart "$service"
  else
    service ssh restart 2>/dev/null || service sshd restart 2>/dev/null || die "Could not restart SSH service."
  fi
}

harden_ssh() {
  [[ -f /etc/ssh/sshd_config ]] || die "/etc/ssh/sshd_config not found."
  command -v sshd >/dev/null 2>&1 || die "sshd command not found."

  backup_file /etc/ssh/sshd_config
  ensure_sshd_include
  comment_existing_sshd_directives
  write_sshd_hardening
  open_firewall_port "$SSH_PORT"
  restart_sshd
}

enable_time_sync() {
  log "Configuring time sync"

  if [[ "$OS_FAMILY" == "alpine" ]]; then
    rc-update add chronyd default >/dev/null 2>&1 || true
    rc-service chronyd restart || rc-service chronyd start || warn "Could not start chronyd automatically."
    chronyc tracking 2>/dev/null || true
    return 0
  fi

  if [[ "$INIT_SYSTEM" == "systemd" ]]; then
    if ! systemctl list-unit-files 2>/dev/null | grep -q '^systemd-timesyncd\.service'; then
      run_package_update
      apt-get install -y systemd-timesyncd
    fi

    systemctl enable --now systemd-timesyncd || true
    timedatectl set-ntp true || true
    timedatectl status || true
  else
    run_package_update
    apt-get install -y chrony
    service chrony restart 2>/dev/null || service chrony start 2>/dev/null || warn "Could not start chrony automatically."
  fi
}

swap_size_to_mb() {
  local value="$1"
  case "$value" in
    *G|*g)
      echo $(( ${value%[Gg]} * 1024 ))
      ;;
    *M|*m)
      echo "${value%[Mm]}"
      ;;
    *)
      echo $(( value / 1024 / 1024 ))
      ;;
  esac
}

configure_swap() {
  [[ "$ENABLE_SWAP" == "yes" ]] || return 0
  log "Configuring swap file: ${SWAP_SIZE}"

  local fs_type swap_mb
  fs_type="$(findmnt -no FSTYPE / 2>/dev/null || echo unknown)"
  swap_mb="$(swap_size_to_mb "$SWAP_SIZE")"

  swapoff /swapfile 2>/dev/null || true
  rm -f /swapfile

  if [[ "$fs_type" == "btrfs" ]]; then
    truncate -s 0 /swapfile
    chattr +C /swapfile || warn "Could not set chattr +C on /swapfile; btrfs swap may fail."
    dd if=/dev/zero of=/swapfile bs=1M count="$swap_mb"
  else
    fallocate -l "$SWAP_SIZE" /swapfile || dd if=/dev/zero of=/swapfile bs=1M count="$swap_mb"
  fi

  chmod 0600 /swapfile
  mkswap /swapfile
  swapon /swapfile

  if grep -qE '^[^#[:space:]]+[[:space:]]+none[[:space:]]+swap[[:space:]]' /etc/fstab; then
    sed -i -E '/[[:space:]]+none[[:space:]]+swap[[:space:]]/d' /etc/fstab
  fi
  printf '/swapfile none swap sw 0 0\n' >> /etc/fstab

  swapon --show || true
}

prompt_caddy() {
  [[ "$INSTALL_CADDY" != "ask" ]] && return 0

  if [[ "$ASSUME_YES" == "yes" ]]; then
    INSTALL_CADDY="no"
    return 0
  fi

  if [[ "$CAN_PROMPT" != "yes" ]]; then
    INSTALL_CADDY="no"
    warn "Non-interactive stdin detected; skipping Caddy prompt. Pass --install-caddy to install Caddy."
    return 0
  fi

  read -r -p "Install Caddy with Cloudflare DNS plugin? [y/N]: " answer
  case "$answer" in
    y|Y|yes|YES)
      INSTALL_CADDY="yes"
      ;;
    *)
      INSTALL_CADDY="no"
      ;;
  esac
}

install_caddy_cloudflare() {
  [[ "$INSTALL_CADDY" == "yes" ]] || return 0
  log "Installing Caddy with Cloudflare DNS plugin"

  if [[ "$OS_FAMILY" == "alpine" ]]; then
    enable_alpine_community_repo
    run_package_update
    apk add --no-cache caddy caddy-openrc

    if ! caddy help add-package >/dev/null 2>&1; then
      die "The Alpine Caddy package does not support 'caddy add-package'. Use a newer Alpine release or install a custom Caddy build with the Cloudflare module."
    fi

    caddy add-package github.com/caddy-dns/cloudflare
    rc-update add caddy default >/dev/null 2>&1 || true
    rc-service caddy restart || rc-service caddy start || die "Could not start Caddy through OpenRC."
    return 0
  fi

  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl gnupg

  install -d -m 0755 /usr/share/keyrings
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list

  run_apt_update
  apt-get install -y caddy
  caddy add-package github.com/caddy-dns/cloudflare
  systemctl restart caddy
}

install_cdn_ip_sync() {
  [[ "$INSTALL_CADDY" == "yes" ]] || return 0
  log "Deploying CDN IP auto-sync script to ${CDN_SYNC_SCRIPT}"

  install -d -m 0755 "$CDN_SYNC_DIR"
  cat > "$CDN_SYNC_SCRIPT" <<EOF
#!/usr/bin/env bash
# Sync Cloudflare and DookiNet CDN origin IPs to Caddy trusted_proxies and UFW.
set -Eeuo pipefail

CLOUDFLARE_IPV4_URL="${CLOUDFLARE_IPV4_URL}"
CLOUDFLARE_IPV6_URL="${CLOUDFLARE_IPV6_URL}"
DOOKI_EDGE_URL="${DOOKI_EDGE_URL}"
EOF
  cat >> "$CDN_SYNC_SCRIPT" <<'EOF'

CADDY_TRUSTED_FILE="/etc/caddy/trusted_proxies.caddy"
CADDYFILE="/etc/caddy/Caddyfile"
SECRETS_ENV="/etc/caddy/secrets.env"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

die() {
  printf '[error] %s\n' "$*" >&2
  exit 1
}

normalize_cidr() {
  local raw="$1"
  raw="$(printf '%s' "$raw" | tr 'A-F' 'a-f')"
  if [[ "$raw" == *:* ]]; then
    printf '%s\n' "${raw%/128}"
  else
    printf '%s\n' "${raw%/32}"
  fi
}

fetch_and_validate() {
  local name="$1"
  local url="$2"
  local min_count="$3"
  local out_file="$4"
  local raw_file="${TMP_DIR}/${name}.raw"
  local count

  curl -fsSL --retry 3 --connect-timeout 10 --max-time 20 \
    -A "cdn-ip-sync/1.0" "$url" -o "$raw_file" \
    || die "${name}: failed to fetch ${url}"

  awk '
    function valid_ipv4(ip,    a, n, i) {
      n = split(ip, a, ".")
      if (n != 4) return 0
      for (i = 1; i <= 4; i++) {
        if (a[i] !~ /^[0-9]+$/ || a[i] + 0 < 0 || a[i] + 0 > 255) return 0
      }
      return 1
    }
    function valid_cidr(s,    parts, addr, pfx) {
      if (index(s, "/") > 0) {
        if (split(s, parts, "/") != 2) return 0
        addr = parts[1]
        pfx = parts[2]
        if (pfx !~ /^[0-9]+$/) return 0
      } else {
        addr = s
        pfx = ""
      }
      if (index(addr, ":") > 0) {
        if (addr !~ /^[0-9a-fA-F:]+$/) return 0
        if (pfx != "" && (pfx + 0 < 0 || pfx + 0 > 128)) return 0
        return 1
      }
      if (!valid_ipv4(addr)) return 0
      if (pfx != "" && (pfx + 0 < 0 || pfx + 0 > 32)) return 0
      return 1
    }
    {
      sub(/\r$/, "", $0)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
      if ($0 == "" || $0 ~ /^#/) next
      if (!valid_cidr($0)) {
        printf "[error] %s: invalid IP/CIDR: %s\n", name, $0 > "/dev/stderr"
        exit 2
      }
      print tolower($0)
    }
  ' name="$name" "$raw_file" > "$out_file" || die "${name}: validation failed for ${url}"

  count="$(wc -l < "$out_file" | tr -d '[:space:]')"
  if (( count < min_count )); then
    die "${name}: expected at least ${min_count} entries, got ${count}"
  fi
  printf '[fetch] %s: %s entries\n' "$name" "$count"
}

reload_caddy() {
  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl reload caddy
  elif command -v rc-service >/dev/null 2>&1; then
    rc-service caddy reload
  elif command -v caddy >/dev/null 2>&1; then
    caddy reload --config "$CADDYFILE"
  fi
}

sync_caddy() {
  local merged_file="$1"
  local validate_and_reload="$2"
  local entries desired_file backup_file count
  local -a validate_cmd

  entries="$(awk '{
    if (index($0, ":") > 0) {
      print $0
    } else if (index($0, "/") > 0) {
      print $0
    } else {
      print $0 "/32"
    }
  }' "$merged_file" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"

  desired_file="${TMP_DIR}/trusted_proxies.caddy"
  {
    printf '%s\n' '# Managed automatically by /opt/cdn-ip-sync/sync-cdn-ips.sh'
    printf 'trusted_proxies static %s\n' "$entries"
  } > "$desired_file"

  mkdir -p "$(dirname "$CADDY_TRUSTED_FILE")"
  if [[ -f "$CADDY_TRUSTED_FILE" ]] && cmp -s "$desired_file" "$CADDY_TRUSTED_FILE"; then
    printf '[caddy] trusted_proxies.caddy unchanged\n'
    return 0
  fi

  backup_file="${CADDY_TRUSTED_FILE}.bak"
  if [[ -f "$CADDY_TRUSTED_FILE" ]]; then
    cp -a "$CADDY_TRUSTED_FILE" "$backup_file"
  fi

  chmod 0644 "$desired_file"
  mv "$desired_file" "$CADDY_TRUSTED_FILE"
  count="$(wc -l < "$merged_file" | tr -d '[:space:]')"
  printf '[caddy] updated %s with %s entries\n' "$CADDY_TRUSTED_FILE" "$count"

  if [[ "$validate_and_reload" != "yes" || ! -f "$CADDYFILE" ]] || ! command -v caddy >/dev/null 2>&1; then
    return 0
  fi

  validate_cmd=(caddy validate --config "$CADDYFILE")
  if [[ -f "$SECRETS_ENV" ]]; then
    validate_cmd+=(--envfile "$SECRETS_ENV")
  fi

  if ! "${validate_cmd[@]}" >/dev/null 2>&1; then
    printf '[caddy] validation failed, restoring backup\n' >&2
    if [[ -f "$backup_file" ]]; then
      mv "$backup_file" "$CADDY_TRUSTED_FILE"
    fi
    die "caddy validate failed"
  fi

  reload_caddy
  printf '[caddy] reloaded successfully\n'
}

parse_ufw_cdn_rules() {
  ufw status numbered | awk '
    function norm(s) {
      s = tolower(s)
      if (index(s, ":") > 0) {
        sub(/\/128$/, "", s)
      } else {
        sub(/\/32$/, "", s)
      }
      return s
    }
    /^[[:space:]]*\[[[:space:]]*[0-9]+\]/ {
      line = $0
      sub(/^[[:space:]]*\[[[:space:]]*/, "", line)
      num = line
      sub(/\].*$/, "", num)
      rest = line
      sub(/^[0-9]+\][[:space:]]*/, "", rest)

      idx = index(rest, "#")
      if (idx == 0) next
      comment = substr(rest, idx + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", comment)
      if (comment != "allow caddy cdn http" && comment != "allow caddy cdn https") next

      body = substr(rest, 1, idx - 1)
      gsub(/[[:space:]]+/, " ", body)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", body)
      n = split(body, f, " ")
      port = f[1]
      if (port != "80/tcp" && port != "443/tcp") next

      src = ""
      for (i = 2; i <= n; i++) {
        if (f[i] == "ALLOW" && f[i+1] == "IN" && (i + 2) <= n) {
          src = f[i+2]
          break
        }
      }
      if (src == "") next
      printf "%s\t%s\t%s\t%s\n", num, port, norm(src), comment
    }
  '
}

sync_ufw() {
  local merged_file="$1"
  local existing_file="${TMP_DIR}/ufw_existing.tsv"
  local desired_norm_file="${TMP_DIR}/desired_norm.txt"
  local delete_nums_file="${TMP_DIR}/ufw_delete.txt"
  local added=0 deleted=0 addr port comment port_num num

  if ! command -v ufw >/dev/null 2>&1; then
    printf '[ufw] ufw not installed; skipping\n'
    return 0
  fi

  if ! ufw status 2>/dev/null | grep -qi 'Status: active'; then
    printf '[ufw] ufw is not active; skipping\n'
    return 0
  fi

  while IFS= read -r addr; do
    [[ -n "$addr" ]] || continue
    normalize_cidr "$addr"
  done < "$merged_file" | sort -u > "$desired_norm_file"

  parse_ufw_cdn_rules > "$existing_file"

  # 1. Add missing IPs first (zero downtime)
  while IFS= read -r addr; do
    [[ -n "$addr" ]] || continue
    for pair in "80/tcp:allow caddy cdn http" "443/tcp:allow caddy cdn https"; do
      port="${pair%%:*}"
      comment="${pair#*:}"
      if ! awk -F'\t' -v p="$port" -v a="$addr" -v c="$comment" \
        '$2 == p && $3 == a && $4 == c { found = 1; exit } END { exit !found }' "$existing_file"; then
        port_num="${port%/tcp}"
        ufw allow proto tcp from "$addr" to any port "$port_num" comment "$comment" >/dev/null
        added=$((added + 1))
      fi
    done
  done < "$desired_norm_file"

  # 2. Delete obsolete CDN rules in reverse order (only matching our comments)
  parse_ufw_cdn_rules | awk -F'\t' '
    NR == FNR { desired[$0] = 1; next }
    !($3 in desired) { print $1 }
  ' "$desired_norm_file" - | sort -rn > "$delete_nums_file"

  while IFS= read -r num; do
    [[ -n "$num" ]] || continue
    ufw --force delete "$num" >/dev/null
    deleted=$((deleted + 1))
  done < "$delete_nums_file"

  printf '[ufw] sync complete: added=%s, deleted=%s\n' "$added" "$deleted"
}

main() {
  if [[ "$(id -u)" -ne 0 ]]; then
    die "This script must be run as root."
  fi

  local caddy_only_init="no"
  if [[ "${1:-}" == "--init-caddy-file-only" ]]; then
    caddy_only_init="yes"
  fi

  local cf4_file="${TMP_DIR}/cf4.txt"
  local cf6_file="${TMP_DIR}/cf6.txt"
  local dooki_file="${TMP_DIR}/dooki.txt"
  local merged_file="${TMP_DIR}/merged.txt"

  fetch_and_validate "cloudflare_v4" "$CLOUDFLARE_IPV4_URL" 5 "$cf4_file"
  fetch_and_validate "cloudflare_v6" "$CLOUDFLARE_IPV6_URL" 3 "$cf6_file"
  fetch_and_validate "dooki" "$DOOKI_EDGE_URL" 5 "$dooki_file"

  cat "$cf4_file" "$cf6_file" "$dooki_file" | sort -u > "$merged_file"

  if [[ "$caddy_only_init" == "yes" ]]; then
    sync_caddy "$merged_file" "no"
    return 0
  fi

  sync_caddy "$merged_file" "yes"
  sync_ufw "$merged_file"
}

main "$@"
EOF
  chmod 0755 "$CDN_SYNC_SCRIPT"

  if [[ "$INIT_SYSTEM" == "systemd" ]]; then
    cat > /etc/systemd/system/sync-cdn-ips.service <<EOF
[Unit]
Description=Sync Cloudflare and DookiNet CDN IPs to Caddy and UFW
After=network-online.target caddy.service ufw.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${CDN_SYNC_SCRIPT}
EOF
    cat > /etc/systemd/system/sync-cdn-ips.timer <<'EOF'
[Unit]
Description=Daily sync of Cloudflare and DookiNet CDN IPs to Caddy and UFW

[Timer]
OnCalendar=*-*-* 04:30:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now sync-cdn-ips.timer
  elif [[ -d /etc/periodic/daily ]]; then
    cat > /etc/periodic/daily/sync-cdn-ips <<EOF
#!/bin/sh
exec ${CDN_SYNC_SCRIPT}
EOF
    chmod 0755 /etc/periodic/daily/sync-cdn-ips
  elif [[ -d /etc/cron.daily ]]; then
    cat > /etc/cron.daily/sync-cdn-ips <<EOF
#!/bin/sh
exec ${CDN_SYNC_SCRIPT}
EOF
    chmod 0755 /etc/cron.daily/sync-cdn-ips
  else
    warn "No supported daily scheduler found; run ${CDN_SYNC_SCRIPT} manually or configure cron."
  fi

  log "Running initial CDN IP sync"
  if ! "$CDN_SYNC_SCRIPT"; then
    warn "Initial CDN IP sync failed; retry manually with: ${CDN_SYNC_SCRIPT}"
  fi
}

configure_ufw() {
  [[ "$ENABLE_UFW" == "yes" ]] || return 0
  log "Configuring UFW"

  command -v ufw >/dev/null 2>&1 || die "ufw command not found after installation."

  ufw default deny incoming
  ufw default allow outgoing
  ufw allow "${SSH_PORT}/tcp" comment 'allow ssh'

  ufw --force enable
  if [[ "$INIT_SYSTEM" == "openrc" ]]; then
    rc-update add ufw default >/dev/null 2>&1 || true
  fi
  ufw status verbose || true
}

enable_sshguard() {
  [[ "$ENABLE_SSHGUARD" == "yes" ]] || return 0
  log "Enabling SSHGuard"

  command -v sshguard >/dev/null 2>&1 || die "sshguard command not found after installation."

  if [[ "$INIT_SYSTEM" == "openrc" ]]; then
    if [[ -x /etc/init.d/sshguard ]]; then
      rc-update add sshguard default >/dev/null 2>&1 || true
      rc-service sshguard restart || rc-service sshguard start || warn "Could not start sshguard automatically."
    else
      warn "sshguard is installed but its OpenRC service script was not found."
    fi
  elif command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q '^sshguard\.service'; then
    systemctl enable --now sshguard
    systemctl restart sshguard || true
  else
    service sshguard restart 2>/dev/null || service sshguard start 2>/dev/null || warn "Could not start sshguard automatically."
  fi
}

show_final_notes() {
  cat <<EOF

Done.

Important:
  1. Keep this current SSH session open.
  2. Open a second terminal and test:
       ssh -p ${SSH_PORT} ${NEW_USER}@YOUR_SERVER_IP
  3. Only close the root session after the new key login works.

Files changed:
  Platform      : ${OS_FAMILY} (${INIT_SYSTEM})
  SSH hardening : ${SSHD_DROPIN_FILE}
  UFW           : ${ENABLE_UFW}
  SSHGuard      : ${ENABLE_SSHGUARD}
  Backups       : ${BACKUP_DIR}
EOF

  if [[ "$INSTALL_CADDY" == "yes" ]]; then
    cat <<EOF
  CDN IP sync   : ${CDN_SYNC_SCRIPT}
  Caddy proxies : /etc/caddy/trusted_proxies.caddy (use 'import /etc/caddy/trusted_proxies.caddy' in Caddyfile)
EOF
  fi

  printf '\n'
}

main() {
  need_root
  detect_platform
  validate_inputs
  prompt_caddy
  confirm_plan

  install_base_packages
  ensure_user
  install_public_keys
  enable_time_sync
  configure_swap
  install_caddy_cloudflare
  harden_ssh
  configure_ufw
  install_cdn_ip_sync
  enable_sshguard
  show_final_notes
}

main "$@"
