#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export LC_ALL=C DEBIAN_FRONTEND=noninteractive

UPSTREAM=3fc8b9ee984fc36f52d59b2323735dc8d681864d
runtime=/opt/tg-ws-guard
config_dir=/etc/tg-ws-guard
unit=/etc/systemd/system/tg-ws-proxy.service
service=tg-ws-proxy.service
dpi_service=tg-ws-guard-dpi.service
dpi_unit=/etc/systemd/system/$dpi_service
dpi_file=$config_dir/dpi.nft
dpi_table=tg_ws_guard_dpi
dpi=n
work=''
ufw_backup=''
network_applied=n
network_file=/etc/sysctl.d/91-tg-ws-guard-network.conf
rollback_unit=tg-ws-guard-rollback
log=''
keep_log=n
resume=n
resume_clean=n
self_hosted=n
fake_tls_domain=''
email=''
server=''
proxy_host=0.0.0.0
proxy_port=443
site_root=/srv/tg-ws-site
acme_root=/var/lib/tg-ws-guard-acme
site_conf=/etc/nginx/conf.d/90-tg-ws-guard.conf
stream_conf=/etc/nginx/modules-enabled/99-tg-ws-guard-stream.conf
renew_hook=/etc/letsencrypt/renewal-hooks/deploy/90-tg-ws-guard-nginx
nginx_dropin=/etc/systemd/system/nginx.service.d/90-tg-ws-guard.conf
state=/var/lib/tg-ws-guard/pending-secret
state_dir=${state%/*}
proxy_paths=("$runtime" "$config_dir" "$unit")
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    green=$'\033[32m'; yellow=$'\033[33m'; red=$'\033[31m'; reset=$'\033[0m'
else
    green=''; yellow=''; red=''; reset=''
fi
ok() { printf '%s[OK]%s %s\n' "$green" "$reset" "$*"; }
warn() { printf '%s[!]%s %s\n' "$yellow" "$reset" "$*" >&2; }
die() {
    printf '%s[ERROR]%s %s\n' "$red" "$reset" "$*" >&2
    if [[ -n $log ]]; then printf '[ERROR] %s\n' "$*" >>"$log"; fi
    exit 1
}
restore_ufw() {
    [[ -d $ufw_backup/ufw && -f $ufw_backup/default-ufw ]] || return 1
    ufw --force disable >/dev/null 2>&1 || return 1
    systemctl stop "$rollback_unit.timer" "$rollback_unit.service" >/dev/null 2>&1 || true
    cp -a "$ufw_backup/ufw/." /etc/ufw/ || return 1
    cp -a "$ufw_backup/default-ufw" /etc/default/ufw || return 1
    if [[ -f $ufw_backup/enabled ]]; then
        systemctl enable ufw.service >/dev/null 2>&1 || return 1
    else
        systemctl disable ufw.service >/dev/null 2>&1 || return 1
    fi
    rm -rf -- "$ufw_backup" || return 1
    ufw_backup=''
    warn 'New firewall disabled; original UFW configuration restored.'
}
cleanup() {
    local rc=$?
    trap - EXIT
    if [[ -n $ufw_backup && -d $ufw_backup ]]; then
        restore_ufw || warn "UFW rollback failed. Backup preserved at $ufw_backup."
    fi
    [[ -z $work ]] || rm -rf -- "$work"
    if [[ -n $log ]]; then
        if ((rc != 0)) || [[ $keep_log == y ]]; then
            warn "Diagnostic log: $log"
            if ((rc != 0)) && [[ -f $state ]]; then warn 'A pending installation may be resumed with --resume.'; fi
        else
            rm -f -- "$log"
        fi
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
trap 'die "Installation failed at line $LINENO. Inspect local service logs."' ERR
ask() {
    local prompt=$1 default=$2 answer hint='y/N' deadline=0 remaining
    local -a timeout=()
    if [[ -n ${3:-} ]]; then deadline=$((SECONDS + $3)); fi
    [[ $default == y ]] && hint='Y/n'
    while true; do
        if ((deadline)); then
            remaining=$((deadline - SECONDS))
            ((remaining > 0)) || die 'Input timed out.'
            timeout=(-t "$remaining")
        fi
        printf '%s? [%s]: ' "$prompt" "$hint"
        read -r -u 3 "${timeout[@]}" answer || die 'Input closed or timed out.'
        case ${answer,,} in
            y|yes) return 0;; n|no) return 1;;
            '') [[ $default == y ]] && return 0; return 1;;
        esac
    done
}
valid_fake_tls_domain() {
    local label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?' pattern
    pattern="^(${label}\.)+${label}$"
    [[ ${#1} -le 253 && $1 =~ $pattern && ${1##*.} =~ ^[a-z] ]]
}
valid_email() {
    [[ ${#1} -le 254 && $1 =~ ^[A-Za-z0-9._+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}
active() { systemctl is-active --quiet "$1"; }
write_config() {
    local tmp
    tmp=$(mktemp "${1%/*}/.tg-ws-guard.XXXXXXXX")
    cat >"$tmp"
    chmod 0644 "$tmp"
    mv -T -- "$tmp" "$1"
}
check_ufw() {
    ufw status | grep '^Status: active$' >/dev/null || die 'Firewall is not active.'
    if ! systemctl is-enabled --quiet ufw.service || ! grep -qi '^ENABLED=yes$' /etc/ufw/ufw.conf; then
        if [[ $ufw_mode == new || -d $state_dir/ufw-confirmed ]]; then die 'UFW is not enabled at boot.'; fi
        warn 'Existing UFW is not enabled at boot. Check its configuration.'
    fi
}
run() {
    local attempt=1
    if [[ $1 == apt-get ]]; then
        shift
        set -- apt-get -o DPkg::Lock::Timeout=120 -o Acquire::Retries=3 "$@"
    fi
    until "$@" >"$work/command.log" 2>&1; do
        if [[ $1 == apt-get && $attempt -lt 7 ]] &&
            grep -Eq 'Could not get lock /var/lib/apt/lists/lock|Unable to lock directory /var/lib/apt/lists/' "$work/command.log"; then
            warn 'APT package lists are busy; retrying.'
            attempt=$((attempt + 1))
            sleep 5
            continue
        fi
        [[ -z $log ]] || cat "$work/command.log" >>"$log"
        die "Command failed: $1. Check the diagnostic log."
    done
}

apt_ready=n
declare -A checked_packages=()
package_installed() {
    local status
    status=$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) || return 1
    [[ $status == installed ]]
}
ensure_packages() {
    local pkg mode=keep
    local -a pending=() options=()
    if [[ $1 == --temporary ]]; then
        shift
        if [[ $tidy == y ]]; then mode=temporary; fi
    fi
    for pkg in "$@"; do
        [[ ! -v checked_packages[$pkg] ]] || continue
        if [[ $mode == temporary ]] && package_installed "$pkg"; then
            if [[ $resume == n ]]; then checked_packages[$pkg]=keep; fi
            continue
        fi
        pending+=("$pkg")
    done
    if ((${#pending[@]})); then
        if [[ $apt_ready == n ]]; then
            run apt-get -o APT::Update::Error-Mode=any update
            apt_ready=y
        fi
        printf 'Checking dependencies: %s\n' "${pending[*]}"
        if [[ $mode == temporary ]]; then
            options+=(--mark-auto)
            for pkg in "${pending[@]}"; do options+=(-o "APT::NeverAutoRemove::=^$pkg$"); done
        fi
        run apt-get install -y --no-remove --no-install-recommends "${options[@]}" "${pending[@]}"
        for pkg in "${pending[@]}"; do
            package_installed "$pkg" || die "Dependency not installed: $pkg."
            checked_packages[$pkg]=$mode
        done
    fi
}
require_commands() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null || die "Required command unavailable: $cmd. Check the system packages and PATH."
    done
}

check_firewall_listeners() {
    local proto addr processes port known p current
    current=$(ss -H -lntup) || die 'Cannot inspect listening sockets.'
    while read -r proto _ _ _ addr _ processes; do
        [[ -z $addr || $addr == 127.* || $addr == '[::1]:'* || $addr == '::1:'* ]] && continue
        port=${addr##*:}; known=n
        for p in "${ssh_ports[@]}"; do [[ $proto == tcp && $port == "$p" ]] && known=y; done
        if [[ $proto == udp && ( $port == 68 || $port == 546 ) && $processes =~ (systemd-network|dhclient|dhcpcd|NetworkManager) ]]; then known=y; fi
        [[ $known == y ]] || die "Other listener detected ($proto $addr). Re-run with firewall disabled."
    done <<<"$current"
}
sync_ufw_sysctl() {
    local file=$1 ufw_sysctl
    ufw_sysctl=$(unset IPT_SYSCTL; source /etc/default/ufw; printf '%s' "${IPT_SYSCTL:-}")
    [[ -z $ufw_sysctl || -f $ufw_sysctl ]] || die 'UFW sysctl configuration not found.'
    if [[ -n $ufw_sysctl ]]; then
        run python3 - "$ufw_sysctl" "$file" <<'PY'
import os
import pathlib
import stat
import sys
import tempfile

path = pathlib.Path(sys.argv[1]).resolve(strict=True)
info = path.stat()
if not stat.S_ISREG(info.st_mode) or info.st_uid != 0:
    raise RuntimeError("Untrusted UFW sysctl configuration")
keys = {}
for line in pathlib.Path(sys.argv[2]).read_text().splitlines():
    key, value = line.split("=", 1)
    keys[key.strip()] = value.strip()
original = path.read_text()
lines = []
for line in original.splitlines(keepends=True):
    key, sep, _ = line.partition("=")
    key = key.strip().lstrip("-").strip().replace("/", ".")
    if sep and key in keys:
        continue
    lines.append(line)
updated = "".join(lines)
if updated and not updated.endswith("\n"):
    updated += "\n"
updated += "".join(f"{key.replace('.', '/')}={value}\n" for key, value in keys.items())
if updated != original:
    fd, temp = tempfile.mkstemp(prefix=".tg-ws-guard-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as out:
            os.fchown(out.fileno(), info.st_uid, info.st_gid)
            os.fchmod(out.fileno(), stat.S_IMODE(info.st_mode))
            out.write(updated)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)
PY
    fi
}
verify_sysctl() {
    local key separator value
    while read -r key separator value; do
        [[ $separator == = && $(sysctl -n "$key") == "$value" ]] || die "Sysctl setting not applied: $key."
    done <"$1"
}
apply_sysctl() {
    sync_ufw_sysctl "$1"
    run sysctl -p "$1"
    verify_sysctl "$1"
}
check_resources() {
    local disk memory sync
    disk=$(df -Pk / | awk 'NR==2 {print $4}')
    [[ $disk =~ ^[0-9]+$ ]] && ((disk >= 2097152)) || die 'At least 2 GiB free on / is required; free space and retry.'
    memory=$(awk '/^(MemTotal|SwapTotal):/ {sum+=$2} END {print sum+0}' /proc/meminfo)
    if ((memory < 1048576)); then warn 'Less than 1 GiB RAM plus swap; installation or operation may be unreliable.'; fi
    sync=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
    [[ $sync == yes ]] || warn 'System time synchronization not confirmed. Check the clock before TLS connections.'
}
public_address() {
    local candidate probe
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        read -r _ _ candidate _ <<<"$SSH_CONNECTION"
        if python3 -I -c 'import ipaddress,sys; a=ipaddress.ip_address(sys.argv[1]); sys.exit(not (a.version == 4 and a.is_global))' "$candidate" 2>/dev/null; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi
    candidate=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src") {print $(i+1);exit}}') || candidate=''
    if [[ -n $candidate ]] && python3 -I -c 'import ipaddress,sys; a=ipaddress.ip_address(sys.argv[1]); sys.exit(not (a.version == 4 and a.is_global))' "$candidate" 2>/dev/null; then
        printf '%s\n' "$candidate"
        return 0
    fi
    for probe in https://api.ipify.org https://icanhazip.com; do
        candidate=$(curl -4fsS --noproxy '*' --proto '=https' --max-time 10 "$probe" 2>/dev/null) || continue
        if python3 -I -c 'import ipaddress,sys; a=ipaddress.ip_address(sys.argv[1]); sys.exit(not (a.version == 4 and a.is_global))' "$candidate" 2>/dev/null; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

check_site_dns() {
    local reply records
    server=$(public_address) || die 'Cannot determine public IPv4 for self-hosted mode.'
    if ! ip -4 -o addr show scope global | awk '{sub(/\/.*/,"",$4); print $4}' | grep -Fx "$server" >/dev/null; then
        die 'Self-hosted mode requires the public IPv4 directly assigned to this server (no NAT).'
    fi
    if ! reply=$(dig +time=5 +tries=2 +noall +comments +answer A "$fake_tls_domain") || ! grep -q 'status: NOERROR,' <<<"$reply"; then
        die 'DNS A lookup failed. Check your domain and retry.'
    fi
    records=$(awk '$4=="A" {print $5}' <<<"$reply" | sort -u)
    if [[ $records != "$server" ]]; then
        warn "Server IPv4: $server; DNS A: ${records:-none}"
        die 'DNS A must point directly to the public IPv4 of this VPS.'
    fi
    if ! reply=$(dig +time=5 +tries=2 +noall +comments +answer AAAA "$fake_tls_domain") || ! grep -q 'status: NOERROR,' <<<"$reply"; then
        die 'DNS AAAA lookup failed. Check your domain and retry.'
    fi
    [[ -z $(awk '$4=="AAAA" {print $5}' <<<"$reply") ]] || die 'Remove AAAA records for this IPv4-only setup.'
}

check_proxy_ports() {
    local listeners
    listeners=$(ss -H -ltn) || die 'Cannot inspect listening ports.'
    if [[ $self_hosted == y && -f $state_dir/site-started ]]; then
        if [[ $resume_clean == y ]] && awk '$4 ~ /:1443$/ {found=1} END {exit !found}' <<<"$listeners"; then
            die 'Internal TCP port 1443 is already in use.'
        fi
    elif [[ $resume == n || $resume_clean == y ]]; then
        if awk '$4 ~ /:443$/ {found=1} END {exit !found}' <<<"$listeners"; then
            die 'Required TCP port 443 is already in use.'
        fi
        if [[ $self_hosted == y ]] && awk '$4 ~ /:(80|1443)$/ {found=1} END {exit !found}' <<<"$listeners"; then
            die 'Required TCP port 80 or internal port 1443 is already in use.'
        fi
    fi
}

printf '%sTG WS GUARD%s\n\n' "$green" "$reset"
[[ $EUID -eq 0 ]] || die 'Run with sudo bash install.sh.'
[[ -r /etc/os-release ]] || die 'Unsupported operating system.'
source /etc/os-release
require_commands apt-get dpkg dpkg-query systemctl uname mkdir mktemp dirname rm flock
case $ID in
    ubuntu) minimum=22.04;; debian) minimum=12;; *) die 'Use Ubuntu or Debian.';;
esac
dpkg --compare-versions "$VERSION_ID" ge "$minimum" || die "Requires $ID $minimum or newer."
[[ $(uname -m) == x86_64 ]] || die 'Only x86_64 is supported by this installer.'
[[ -d /run/systemd/system ]] || die 'A systemd host is required.'
exec 3<>/dev/tty || die 'An interactive terminal is required.'
install -d -m 0700 /run/tg-ws-guard
exec 9>/run/tg-ws-guard/install.lock
flock -n 9 || die 'Another installation is running.'
[[ $# -le 1 ]] || die 'Usage: bash install.sh [--resume]'
if [[ $# -eq 1 ]]; then
    [[ $1 == --resume ]] || die 'Usage: bash install.sh [--resume]'
    [[ -d $state_dir && ! -L $state_dir && $(stat -c '%u:%a' "$state_dir") == 0:700 ]] || die 'Invalid installation state directory.'
    [[ -f $state && ! -L $state && $(stat -c '%u:%a' "$state") == 0:600 ]] || die 'No trusted pending installation found.'
    mapfile -t pending <"$state"
    [[ ${#pending[@]} == 4 && ${pending[0]} =~ ^[0-9a-f]{32}$ ]] || die 'Pending state is invalid or from an older installer; finish with that version or use a clean VPS.'
    secret=${pending[0]}
    self_hosted=${pending[1]}
    fake_tls_domain=${pending[2]}
    email=${pending[3]}
    case $self_hosted in
        y) valid_fake_tls_domain "$fake_tls_domain" && valid_email "$email" || die 'Invalid pending domain or email.';;
        n) [[ -z $fake_tls_domain && -z $email ]] || die 'Invalid pending proxy mode.';;
        *) die 'Invalid pending proxy mode.';;
    esac
    resume=y
fi

if [[ $resume == n ]]; then
    [[ ! -e $state_dir && ! -L $state_dir ]] || die 'Installation state already exists. Use --resume if pending, or inspect manually.'
    for path in "${proxy_paths[@]}"; do
        [[ ! -e $path && ! -L $path ]] || die "Existing $path; use a clean proxy host or integrate manually."
    done
    for other in tg-ws-proxy.service tproxy-server.service mtproxy.service; do
        ! active "$other" || die "$other is already active."
    done
    ! systemctl cat "$service" >/dev/null 2>&1 || die 'Existing proxy service; inspect manually.'
else
    if ! active "$service"; then resume_clean=y; fi
fi
if [[ $resume == n ]]; then
    if ask 'Enable self-hosted mode' y; then
        self_hosted=y
        while true; do
            printf 'Domain: '
            read -r -u 3 fake_tls_domain || die 'Input closed.'
            fake_tls_domain=${fake_tls_domain,,}
            if valid_fake_tls_domain "$fake_tls_domain"; then break; fi
            warn 'Enter a DNS hostname without a scheme, port or path.'
        done
        while true; do
            printf 'ACME email: '
            read -r -u 3 email || die 'Input closed.'
            if valid_email "$email"; then break; fi
            warn 'Enter a valid contact email.'
        done
    fi
elif [[ $self_hosted == y ]]; then
    printf 'Domain: %s (retained)\nACME email: %s (retained)\n' "$fake_tls_domain" "$email"
else
    printf 'Self-hosted mode: disabled (retained)\n'
fi
if [[ $self_hosted == y ]]; then
    proxy_host=127.0.0.1
    proxy_port=1443
    source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
    [[ -f $source_dir/index.html && ! -L $source_dir/index.html && -r $source_dir/index.html ]] || die 'index.html must be next to install.sh.'
    if [[ ! -f $state_dir/site-started ]]; then
        for path in /etc/nginx /etc/letsencrypt "$site_root" "$acme_root" "$nginx_dropin"; do
            [[ ! -e $path && ! -L $path ]] || die "Existing $path; use a clean VPS or integrate manually."
        done
        ! command -v nginx >/dev/null && ! command -v certbot >/dev/null || die 'Existing Nginx or Certbot; use a clean VPS.'
    fi
fi
dpi_default=n
[[ ! -f $state_dir/dpi-started ]] || dpi_default=y
if ask 'Enable experimental DPI bypass (MSS + SYN limiting)' "$dpi_default"; then dpi=y; fi
firewall=n; ping=n; ban=n; ssh=n; updates=n; upgrade=n; tidy=n
upgrade_default=y
[[ $resume == n ]] || upgrade_default=n
if ask 'Update system packages' "$upgrade_default"; then upgrade=y; fi
firewall_default=y
if [[ $resume == y && $resume_clean == n ]] && ! { command -v ufw >/dev/null && ufw status | grep '^Status: active$' >/dev/null; }; then
    firewall_default=n
fi
if ask 'Configure firewall' "$firewall_default"; then firewall=y; if ask 'Block ping requests' y; then ping=y; fi; fi
if ask 'Enable Fail2Ban' y; then ban=y; fi
if ask 'Enable SSH hardening' n; then ssh=y; fi
if ask 'Enable security updates' y; then updates=y; fi
if ask 'Remove unused APT packages and clear the package cache' y; then tidy=y; fi

if [[ $upgrade == y ]]; then
    warn 'Updates may restart services. No automatic reboot.'
fi
if [[ $self_hosted == y ]]; then
    warn 'Provider firewall: allow SSH and TCP 80/443 only; keep 1443 private.'
else
    warn 'Provider firewall: allow SSH and TCP 443 only.'
fi
warn 'Existing firewall rules and policies will be retained.'
if [[ $dpi == y ]]; then
    warn 'Experimental DPI bypass: IPv4 TCP 443 only, MSS 96 and one new SYN per source IP per second.'
    warn 'Shared mobile IPs and HTTPS visitors may be affected. No guarantee against IP blocking.'
fi
if [[ $resume == y ]]; then warn 'Resuming the pending installation; proxy service may restart.'; fi
if [[ $resume == y && -d $state_dir/ufw-before ]]; then warn 'Unconfirmed firewall detected. Its original settings will be restored first.'; fi
ask 'Proceed' n || { printf 'Cancelled.\n'; exit 0; }

if [[ $resume == y && -d $state_dir/ufw-before ]]; then
    ufw_backup="$state_dir/ufw-before"
    restore_ufw || die 'Cannot restore the unconfirmed firewall.'
fi
check_resources
for tmpbase in /var/tmp /tmp; do
    [[ -d $tmpbase ]] || continue
    disk=$(df -Pk "$tmpbase" | awk 'NR==2 {print $4}')
    if [[ ! $disk =~ ^[0-9]+$ ]] || ((disk < 786432)); then continue; fi
    work=$(mktemp -d "$tmpbase/tg-ws-guard.XXXXXXXX") || continue
    printf '#!/bin/sh\nexit 0\n' >"$work/exec-test"
    chmod 0700 "$work/exec-test"
    if "$work/exec-test" 2>/dev/null; then break; fi
    rm -rf -- "$work"
    work=''
done
[[ -n $work ]] || die 'Need an executable /var/tmp or /tmp with 768 MiB free.'
install -d -m 0700 /var/log/tg-ws-guard
log=$(mktemp /var/log/tg-ws-guard/install.XXXXXXXX.log)
cat >"$work/apt.conf" <<'APT'
DPkg::Lock::Timeout "120";
Acquire::Retries "3";
APT::Update::Error-Mode "any";
APT::Get::Remove "false";
Dpkg::Options { "--force-confdef"; "--force-confold"; };
APT
export APT_CONFIG="$work/apt.conf"
ensure_packages iproute2 util-linux procps ca-certificates curl python3
if [[ $ban == y ]] && ! apt-cache show fail2ban >/dev/null 2>&1; then
    die 'Fail2Ban unavailable. On Ubuntu check the Universe repository, or retry without Fail2Ban.'
fi
require_commands ss ip flock sysctl systemd-run curl python3
if [[ $self_hosted == y ]]; then
    ensure_packages bind9-dnsutils
    require_commands dig
    check_site_dns
    ok 'DNS configuration'
fi
if [[ $firewall == y ]]; then
    ensure_packages iptables nftables
    require_commands iptables-save ip6tables-save nft
    if active nftables.service || systemctl is-enabled --quiet nftables.service; then
        die 'nftables.service may conflict with UFW. Configure the firewall manually.'
    fi
fi
if [[ $dpi == y || -f $state_dir/dpi-started ]]; then
    ensure_packages nftables
    require_commands nft
    if [[ $dpi == y && ! -f $state_dir/dpi-started ]]; then
        [[ ! -e $dpi_unit && ! -L $dpi_unit && ! -e $dpi_file && ! -L $dpi_file ]] || die 'Existing DPI configuration; inspect manually.'
        ! systemctl cat "$dpi_service" >/dev/null 2>&1 || die 'Existing DPI service; inspect manually.'
        dpi_tables=$(nft list tables) || die 'Cannot inspect nftables.'
        ! grep -Fxq "table ip $dpi_table" <<<"$dpi_tables" || die 'Existing DPI table; inspect manually.'
    fi
    if [[ $dpi == y ]] && { active nftables.service || systemctl is-enabled --quiet nftables.service; }; then
        warn 'External nftables service may replace the DPI table on reload.'
    fi
fi
check_proxy_ports
mapfile -t ssh_ports < <(ss -H -ltnp | awk '/"sshd"/ {sub(/^.*:/,"",$4); print $4}' | sort -un)
if active ssh.socket; then
    while read -r endpoint _; do
        port=${endpoint##*:}
        if [[ $port =~ ^[0-9]+$ && $port -ge 1 && $port -le 65535 ]]; then ssh_ports+=("$port"); fi
    done < <(systemctl show ssh.socket -p Listen --value | sed 's/ (Stream) / (Stream)\n/g')
fi
if [[ -n ${SSH_CONNECTION:-} ]]; then
    read -r _ _ _ session_port <<<"$SSH_CONNECTION"
    if [[ $session_port =~ ^[0-9]+$ && $session_port -ge 1 && $session_port -le 65535 ]]; then ssh_ports+=("$session_port"); fi
fi
if ((${#ssh_ports[@]})); then mapfile -t ssh_ports < <(printf '%s\n' "${ssh_ports[@]}" | sort -un); fi
ufw_mode=none
if [[ $firewall == y ]]; then
    if command -v ufw >/dev/null && ufw status | grep '^Status: active$' >/dev/null; then
        ufw_mode=existing
        warn 'Existing UFW rules and default policies will be preserved.'
    else
        ufw_mode=new
        [[ $resume == n || $resume_clean == y ]] || die 'Cannot initialize a new UFW firewall on a partial proxy installation; resume with firewall disabled.'
        ((${#ssh_ports[@]})) || die 'Cannot identify the SSH port. Re-run with firewall disabled.'
        [[ $(sysctl -n net.ipv4.ip_forward) == 0 && $(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || echo 0) == 0 ]] || die 'IP forwarding is active. Configure the existing VPN firewall manually.'
        check_firewall_listeners
        for tool in iptables-save ip6tables-save iptables-legacy-save ip6tables-legacy-save; do
            if command -v "$tool" >/dev/null; then
                rules=$("$tool") || die "Cannot inspect $tool."
                if grep -Eq '^(-A |:[^ ]+ (DROP|REJECT) )' <<<"$rules"; then die 'Existing firewall rules detected. Configure them manually.'; fi
            fi
        done
        if command -v nft >/dev/null; then
            rules=$(nft list ruleset) || die 'Cannot inspect nftables.'
            [[ -z $rules ]] || die 'Existing nftables rules detected. Configure them manually.'
        fi
        if command -v ufw >/dev/null; then
            added=$(ufw show added) || die 'Cannot inspect UFW.'
            if grep -q '^ufw ' <<<"$added"; then die 'Inactive UFW has saved rules. Configure it manually.'; fi
        fi
        [[ ! -e /etc/sysctl.d/91-tg-ws-guard-network.conf ]] || die 'Existing network hardening configuration; inspect manually.'
        warn "New UFW: allow SSH (${ssh_ports[*]}), TCP 443$([[ $self_hosted == y ]] && printf /80 || true); deny other incoming connections."
    fi
fi
if [[ $ssh == y ]]; then
    [[ -x /usr/sbin/sshd && -d /etc/ssh/sshd_config.d ]] && active ssh.service || die 'OpenSSH service required for SSH hardening.'
    [[ $resume == y || ! -e /etc/ssh/sshd_config.d/00-tg-ws-guard.conf ]] || die 'SSH hardening configuration already exists.'
fi
if [[ $ban == y ]]; then
    ((${#ssh_ports[@]})) || die 'Cannot identify SSH ports for Fail2Ban.'
    [[ $resume == y || ! -e /etc/fail2ban/jail.d/90-tg-ws-guard.local ]] || die 'Fail2Ban configuration already exists.'
fi
if [[ $updates == y && $resume == n && ( -e /etc/apt/apt.conf.d/90-tg-ws-guard-periodic || -e /etc/apt/apt.conf.d/99-tg-ws-guard-security ) ]]; then
    die 'Existing security update configuration; inspect manually.'
fi
if [[ $ping == y && $resume == n && -e /etc/sysctl.d/90-tg-ws-guard-ping.conf ]]; then
    die 'Existing ping configuration; inspect manually.'
fi
if [[ $upgrade == y ]]; then
    printf 'Updating system packages...\n'
    run apt-get upgrade -y --with-new-pkgs --no-remove
    run apt-get check
    ok 'System packages'
    if [[ -e /run/reboot-required ]]; then
        warn 'System updates require a manual reboot.'
    fi
fi
check_proxy_ports
ensure_packages openssl python3-venv
ensure_packages --temporary git
require_commands git curl openssl python3
run apt-get check
held=$(apt-mark showhold)
if [[ -n $held ]]; then warn 'APT package holds are preserved; held packages may not be updated.'; fi
ok 'Dependencies'
if [[ $resume == n ]]; then
    secret=$(openssl rand -hex 16)
    [[ $secret =~ ^[0-9a-f]{32}$ ]] || die 'Could not generate secret.'
    install -d -m 0700 "$state_dir"
    pending_tmp=$(mktemp "$state_dir/pending.XXXXXXXX")
    printf '%s\n%s\n%s\n%s\n' "$secret" "$self_hosted" "$fake_tls_domain" "$email" >"$pending_tmp"
    mv -T -- "$pending_tmp" "$state"
fi

if [[ $ufw_mode != none ]]; then
    if [[ $ufw_mode == existing ]]; then
        ensure_packages ufw
        require_commands ufw
    else
        rules=$(nft list ruleset) || die 'Cannot inspect nftables after dependency installation.'
        [[ -z $rules ]] || die 'Existing nftables rules detected after dependency installation.'
        check_firewall_listeners
        ensure_packages ufw
        require_commands ufw
        grep -Eq '^IPV6=yes$' /etc/default/ufw || die 'UFW IPv6 support is not enabled.'
        [[ ! -e $state_dir/ufw-before && ! -e $state_dir/ufw-confirmed ]] || die 'An earlier UFW backup needs inspection.'
        backup=$(mktemp -d "$state_dir/ufw.XXXXXXXX")
        cp -a /etc/ufw "$backup/ufw"
        cp -a /etc/default/ufw "$backup/default-ufw"
        if systemctl is-enabled --quiet ufw.service; then touch "$backup/enabled"; fi
        mv -T "$backup" "$state_dir/ufw-before"
        ufw_backup="$state_dir/ufw-before"
        run systemctl disable ufw.service
        run ufw default deny incoming
        run ufw default allow outgoing
        for p in "${ssh_ports[@]}"; do run ufw allow "$p/tcp"; done
    fi
    grep -Eq '^IPV6=yes$' /etc/default/ufw || die 'UFW IPv6 support is not enabled.'
    run ufw allow 443/tcp
    if [[ $self_hosted == y ]]; then run ufw allow 80/tcp; fi
    if [[ $ufw_mode == new ]]; then
        systemd-run --quiet --unit="$rollback_unit" --on-active=3min --timer-property=AccuracySec=1s /usr/sbin/ufw --force disable
        run ufw --force enable
        warn 'Open a second SSH session. Confirm within 3 min or UFW disables.'
        ask 'Second SSH session connected' n 180 || die 'Firewall activation cancelled.'
        active "$rollback_unit.timer" || die 'Firewall confirmation timed out.'
        systemctl stop "$rollback_unit.timer"
        if active "$rollback_unit.service"; then die 'Firewall rollback already started.'; fi
        run systemctl enable ufw.service
        check_ufw
        mv -T -- "$ufw_backup" "$state_dir/ufw-confirmed"
        ufw_backup=''
    fi
    ok 'Firewall'
    if [[ $ufw_mode == new || ( $resume == y && -d $state_dir/ufw-confirmed ) ]]; then
        [[ $(sysctl -n net.ipv4.ip_forward) == 0 && $(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || echo 0) == 0 ]] || die 'IP forwarding is active. Inspect network hardening manually.'
        {
            printf '%s\n' 'net.ipv4.tcp_syncookies = 1' \
                'net.ipv4.conf.all.accept_redirects = 0' \
                'net.ipv4.conf.default.accept_redirects = 0' \
                'net.ipv4.conf.all.send_redirects = 0' \
                'net.ipv4.conf.default.send_redirects = 0' \
                'net.ipv4.conf.all.accept_source_route = 0' \
                'net.ipv4.conf.default.accept_source_route = 0'
            if [[ -e /proc/sys/net/ipv6/conf/all/accept_redirects ]]; then
                printf '%s\n' 'net.ipv6.conf.all.accept_redirects = 0' \
                    'net.ipv6.conf.default.accept_redirects = 0' \
                    'net.ipv6.conf.all.accept_source_route = 0' \
                    'net.ipv6.conf.default.accept_source_route = 0'
            fi
        } | write_config "$network_file"
        apply_sysctl "$network_file"
        network_applied=y
        ok 'Network hardening'
    fi
fi
if [[ $self_hosted == y ]]; then
    printf 'Installing HTTPS site...\n'
    touch "$state_dir/site-started"
    ensure_packages nginx libnginx-mod-stream certbot
    require_commands nginx certbot
    [[ -d /etc/nginx/conf.d && -d /etc/nginx/modules-enabled && -f /usr/lib/nginx/modules/ngx_stream_module.so ]] || die 'Nginx stream module unavailable.'
    if [[ -e /etc/nginx/sites-enabled/default || -L /etc/nginx/sites-enabled/default ]]; then
        [[ -L /etc/nginx/sites-enabled/default && $(readlink -f /etc/nginx/sites-enabled/default) == /etc/nginx/sites-available/default ]] || die 'Unexpected Nginx default site; inspect manually.'
        run systemctl stop nginx.service
        rm -f /etc/nginx/sites-enabled/default
    fi
    [[ -z $(find /etc/nginx/sites-enabled -mindepth 1 -maxdepth 1 -print -quit) ]] || die 'Other Nginx sites detected.'
    for path in /etc/nginx/conf.d/*.conf; do
        [[ ! -e $path || $path == "$site_conf" ]] || die "Other Nginx configuration: $path."
    done
    for path in "$site_root" "$acme_root"; do
        if [[ -e $path || -L $path ]]; then
            [[ -d $path && ! -L $path && $(stat -c '%u:%a' "$path") == 0:755 ]] || die "Untrusted $path."
        else
            install -d -m 0755 "$path"
        fi
    done
    if [[ -e $site_root/index.html || -L $site_root/index.html ]]; then
        [[ -f $site_root/index.html && ! -L $site_root/index.html && -r $site_root/index.html ]] || die 'Untrusted index.html.'
    else
        install -m 0644 "$source_dir/index.html" "$site_root/index.html"
    fi
    write_config "$work/site-http.conf" <<SITE
server {
    listen $server:80;
    server_name $fake_tls_domain;
    location ^~ /.well-known/acme-challenge/ {
        root $acme_root;
        default_type text/plain;
        try_files \$uri =404;
    }
    location / {
        return 301 https://$fake_tls_domain\$request_uri;
    }
}
SITE
    cert_dir=/etc/letsencrypt/live/$fake_tls_domain
    if [[ ! -s $cert_dir/fullchain.pem || ! -s $cert_dir/privkey.pem ]]; then
        [[ ! -e $stream_conf && ! -L $stream_conf ]] || die 'Existing stream configuration without a certificate; inspect manually.'
        write_config "$site_conf" <"$work/site-http.conf"
        run nginx -t
        run systemctl enable --now nginx.service
        run systemctl reload nginx.service
    fi
    run certbot certonly --webroot -w "$acme_root" --cert-name "$fake_tls_domain" -d "$fake_tls_domain" --email "$email" --agree-tos --non-interactive --keep-until-expiring
    [[ -s $cert_dir/fullchain.pem && -s $cert_dir/privkey.pem ]] || die 'Certificate files missing.'
    {
        cat "$work/site-http.conf"
        cat <<SITE
server {
    listen 127.0.0.1:443 ssl;
    server_name $fake_tls_domain;
    root $site_root;
    index index.html;
    ssl_certificate $cert_dir/fullchain.pem;
    ssl_certificate_key $cert_dir/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    location / {
        try_files \$uri \$uri/ =404;
    }
}
SITE
    } | write_config "$site_conf"
    write_config "$stream_conf" <<STREAM
stream {
    server {
        listen $server:443;
        proxy_pass 127.0.0.1:1443;
        proxy_protocol on;
        proxy_connect_timeout 5s;
        proxy_timeout 1h;
    }
}
STREAM
    install -d -m 0755 /etc/systemd/system/nginx.service.d
    write_config "$nginx_dropin" <<'UNIT'
[Unit]
After=network-online.target
Wants=network-online.target
[Service]
Restart=on-failure
RestartSec=3s
UNIT
    run systemctl daemon-reload
    run nginx -t
    run systemctl enable --now nginx.service
    run systemctl reload nginx.service
    if [[ -e $renew_hook || -L $renew_hook ]]; then
        [[ -f $renew_hook && ! -L $renew_hook ]] || die 'Existing renewal hook is unsafe.'
    fi
    install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
    write_config "$renew_hook" <<'HOOK'
#!/bin/sh
systemctl reload nginx.service
HOOK
    chmod 0755 "$renew_hook"
    run systemctl enable --now certbot.timer
    active nginx.service && systemctl is-enabled --quiet nginx.service || die 'Nginx did not start or enable.'
    active certbot.timer && systemctl is-enabled --quiet certbot.timer || die 'Certificate renewal timer is not active and enabled.'
    site_ready=n
    for ((attempt=0;attempt<10;attempt++)); do
        if curl --noproxy '*' -fsS --connect-timeout 3 --max-time 5 --resolve "$fake_tls_domain:443:127.0.0.1" "https://$fake_tls_domain/" -o "$work/site-local.html" 2>>"$log" && cmp -s "$work/site-local.html" "$site_root/index.html"; then
            site_ready=y
            break
        fi
        sleep 1
    done
    [[ $site_ready == y ]] || die 'Local HTTPS site verification failed.'
    ok 'HTTPS site and certificate renewal'
fi

printf 'Installing TG WS Proxy (this may take a few minutes)...\n'
cat >"$work/launch.py" <<'PYTHON'
import logging
import os
import re
import socket
import sys
from pathlib import Path

from proxy.tg_ws_proxy import main

secret = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "proxy-secret").read_text().strip()
if re.fullmatch(r"[0-9a-f]{32}", secret) is None:
    raise SystemExit("Invalid proxy credential")
factory = logging.getLogRecordFactory()


def redact(*args, **kwargs):
    record = factory(*args, **kwargs)
    record.msg = record.getMessage().replace(secret, "[REDACTED]")
    record.args = ()
    return record


logging.setLogRecordFactory(redact)
PYTHON
printf 'sys.argv = [sys.argv[0], "--host", "%s", "--port", "%s", "--secret", secret]\n' "$proxy_host" "$proxy_port" >>"$work/launch.py"
if [[ $self_hosted == y ]]; then
    printf 'domain = "%s"\n' "$fake_tls_domain" >>"$work/launch.py"
    cat >>"$work/launch.py" <<'PYTHON'
if {item[4][0] for item in socket.getaddrinfo(domain, 443, type=socket.SOCK_STREAM)} != {"127.0.0.1"}:
    raise SystemExit("Unsafe masking hostname resolution")
sys.argv.extend(["--fake-tls-domain", domain, "--proxy-protocol"])
PYTHON
fi
printf 'main()\n' >>"$work/launch.py"
if [[ ! -f $state_dir/runtime-ready ]]; then
    if [[ -e $runtime || -L $runtime ]]; then
        [[ -f $state_dir/runtime-started && -d $runtime && ! -L $runtime && $(stat -c '%u:%a' "$runtime") == 0:755 ]] || die 'Untrusted existing runtime; inspect manually.'
        ! active "$service" || die 'Partial runtime is active; inspect manually.'
        rm -rf -- "$runtime"
    fi
    touch "$state_dir/runtime-started"
    install -d -m 0755 "$runtime"
    run git init --quiet "$work/upstream"
    run git -C "$work/upstream" remote add origin https://github.com/Flowseal/tg-ws-proxy.git
    run git -C "$work/upstream" -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=90 fetch --quiet --depth 1 origin "$UPSTREAM"
    run git -C "$work/upstream" checkout --quiet --detach FETCH_HEAD
    [[ $(git -C "$work/upstream" rev-parse HEAD) == "$UPSTREAM" ]] || die 'Upstream revision mismatch.'
    cp -R "$work/upstream/proxy" "$work/upstream/utils" "$work/upstream/LICENSE" "$runtime/"
    chmod -R a+rX,go-w "$runtime"
    run python3 -m venv "$runtime/venv"
    run env PIP_CONFIG_FILE=/dev/null "$runtime/venv/bin/python" -m pip --isolated --disable-pip-version-check --no-cache-dir install --timeout 30 --retries 3 --only-binary=:all: 'cryptography==46.0.5' certifi 'httpx[http2]==0.28.1'
    run "$runtime/venv/bin/python" -m pip check
    printf '%s\n' "$UPSTREAM" >"$runtime/revision"
    chmod 0644 "$runtime/revision"
    chmod -R a+rX,go-w "$runtime"
    install -m 0644 "$work/launch.py" "$runtime/launch.py"
    run "$runtime/venv/bin/python" "$runtime/proxy/tg_ws_proxy.py" --help
    touch "$state_dir/runtime-ready"
fi
[[ -d $runtime && ! -L $runtime && $(stat -c '%u:%a' "$runtime") == 0:755 && -x $runtime/venv/bin/python && -f $runtime/launch.py && -f $runtime/revision && $(cat "$runtime/revision") == "$UPSTREAM" ]] || die 'Runtime is incomplete; inspect manually.'
[[ ! -L $runtime/launch.py && $(stat -c '%u:%a' "$runtime/launch.py") == 0:644 ]] && cmp -s "$runtime/launch.py" "$work/launch.py" || die 'Existing launcher differs from pending proxy mode; inspect manually.'
if [[ -e $config_dir || -L $config_dir ]]; then
    [[ -d $config_dir && ! -L $config_dir && $(stat -c '%u:%a' "$config_dir") == 0:700 && -f $state_dir/config-started ]] || die 'Untrusted existing configuration; inspect manually.'
else
    touch "$state_dir/config-started"
    install -d -m 0700 "$config_dir"
fi
if [[ -e $config_dir/secret || -L $config_dir/secret ]]; then
    [[ -f $config_dir/secret && ! -L $config_dir/secret && $(stat -c '%u:%a' "$config_dir/secret") == 0:600 && $(cat "$config_dir/secret") == "$secret" ]] || die 'Existing credential differs or has unsafe permissions.'
else
    credential_tmp=$(mktemp "$config_dir/.secret.XXXXXXXX")
    printf '%s\n' "$secret" >"$credential_tmp"
    mv -T -- "$credential_tmp" "$config_dir/secret"
fi
if [[ $self_hosted == y ]]; then
    run python3 -I - "$fake_tls_domain" "$work/hosts" <<'PYTHON'
from pathlib import Path
import sys
domain, output = sys.argv[1:]
lines = []
for line in Path("/etc/hosts").read_text().splitlines():
    body, sep, comment = line.partition("#")
    fields = body.split()
    if not fields:
        lines.append(line)
        continue
    names = [name for name in fields[1:] if name.rstrip(".").lower() != domain]
    if names:
        lines.append(" ".join([fields[0], *names]))
lines.append("127.0.0.1 " + domain)
Path(output).write_text("\n".join(lines) + "\n")
PYTHON
    if [[ -e $config_dir/hosts || -L $config_dir/hosts ]]; then
        [[ -f $config_dir/hosts && ! -L $config_dir/hosts && $(stat -c '%u:%a' "$config_dir/hosts") == 0:644 ]] || die 'Untrusted proxy hosts file.'
        cmp -s "$config_dir/hosts" "$work/hosts" || die 'Existing service-local hosts configuration differs; inspect manually.'
    else
        write_config "$config_dir/hosts" <"$work/hosts"
    fi
fi
cat >"$work/proxy.service" <<'UNIT'
[Unit]
Description=Telegram MTProto WebSocket Proxy
After=network-online.target
Wants=network-online.target
UNIT
if [[ $self_hosted == y ]]; then
    printf 'After=nginx.service\nWants=nginx.service\n' >>"$work/proxy.service"
fi
cat >>"$work/proxy.service" <<'UNIT'

[Service]
Type=simple
DynamicUser=yes
WorkingDirectory=/opt/tg-ws-guard
LoadCredential=proxy-secret:/etc/tg-ws-guard/secret
ExecStart=/opt/tg-ws-guard/venv/bin/python -u /opt/tg-ws-guard/launch.py
Environment=PYTHONDONTWRITEBYTECODE=1
Restart=always
RestartSec=3s
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
UNIT
if [[ $self_hosted == y ]]; then
    printf 'CapabilityBoundingSet=\nAmbientCapabilities=\nBindReadOnlyPaths=/etc/tg-ws-guard/hosts:/etc/hosts\n' >>"$work/proxy.service"
else
    printf 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n' >>"$work/proxy.service"
fi
cat >>"$work/proxy.service" <<'UNIT'

[Install]
WantedBy=multi-user.target
UNIT
if [[ -e $unit || -L $unit ]]; then
    [[ -f $unit && ! -L $unit && $(stat -c '%u:%a' "$unit") == 0:644 ]] && cmp -s "$unit" "$work/proxy.service" || die 'Existing service file differs; inspect manually.'
else
    write_config "$unit" <"$work/proxy.service"
fi
run systemctl daemon-reload
run systemctl enable --now "$service"
ok 'TG WS Proxy'

if [[ $ping == y ]]; then
    file=/etc/sysctl.d/90-tg-ws-guard-ping.conf
    {
        printf 'net.ipv4.icmp_echo_ignore_all = 1\n'
        if [[ -e /proc/sys/net/ipv6/icmp/echo_ignore_all ]]; then printf 'net.ipv6.icmp.echo_ignore_all = 1\n'; fi
    } | write_config "$file"
    apply_sysctl "$file"
    if [[ -e /proc/sys/net/ipv6/conf/all/disable_ipv6 && $(sysctl -n net.ipv6.conf.all.disable_ipv6) == 0 && ! -e /proc/sys/net/ipv6/icmp/echo_ignore_all ]]; then
        warn 'This kernel does not expose the IPv6 echo setting; only IPv4 ping was blocked.'
    fi
    ok 'Ping settings applied'
fi
if [[ $ban == y ]]; then
    existing_jail=n
    jail=/etc/fail2ban/jail.d/90-tg-ws-guard.local
    if [[ ! -e $state_dir/pending-jail ]] && command -v fail2ban-client >/dev/null && fail2ban-client status sshd >/dev/null 2>&1; then
        existing_jail=y
    elif [[ ! -e $jail ]]; then
        touch "$state_dir/pending-jail"
    fi
    ensure_packages fail2ban python3-systemd iptables
    require_commands fail2ban-client
    if [[ $existing_jail == n && ! -e $jail ]]; then
        ports=$(IFS=,; printf '%s' "${ssh_ports[*]}")
        write_config "$jail" <<JAIL
[sshd]
enabled = true
backend = systemd
port = $ports
maxretry = 5
findtime = 10m
bantime = 1h
JAIL
        if ! fail2ban-client -t >"$work/command.log" 2>&1; then
            cat "$work/command.log" >>"$log"
            rm -f -- "$jail"
            die 'Fail2Ban configuration rejected; change removed.'
        fi
    elif [[ $existing_jail == y ]]; then
        warn 'Existing SSH jail preserved.'
    fi
    run systemctl enable --now fail2ban.service
    for ((i=0;i<10;i++)); do
        if fail2ban-client ping >/dev/null 2>&1; then break; fi
        sleep 1
    done
    run fail2ban-client ping
    if [[ $existing_jail == n ]]; then
        run fail2ban-client -t
        run fail2ban-client reload
    fi
    run fail2ban-client status sshd
    rm -f -- "$state_dir/pending-jail"
    ok 'Fail2Ban'
fi
if [[ $ssh == y ]]; then
    file=/etc/ssh/sshd_config.d/00-tg-ws-guard.conf
    effective=$(/usr/sbin/sshd -T) || die 'Cannot read current SSH settings.'
    tries=$(awk '$1=="maxauthtries" {print $2}' <<<"$effective")
    grace=$(awk '$1=="logingracetime" {print $2}' <<<"$effective")
    [[ $tries =~ ^[0-9]+$ && $grace =~ ^[0-9]+$ ]] || die 'Cannot determine current SSH limits.'
    if ((tries > 4)); then tries=4; fi
    if ((grace == 0 || grace > 45)); then grace=45; fi
    printf 'MaxAuthTries %s\nLoginGraceTime %s\nPermitEmptyPasswords no\n' "$tries" "$grace" >"$work/ssh.conf"
    new_ssh_file=n
    if [[ -e $file ]]; then
        cmp -s "$file" "$work/ssh.conf" || die 'Existing SSH hardening file differs; inspect it manually.'
    else
        new_ssh_file=y
        write_config "$file" <"$work/ssh.conf"
    fi
    effective=$(/usr/sbin/sshd -T 2>/dev/null) || effective=''
    if ! /usr/sbin/sshd -t || ! grep -Fxq "maxauthtries $tries" <<<"$effective" || ! grep -Fxq "logingracetime $grace" <<<"$effective" || ! grep -Fxq 'permitemptypasswords no' <<<"$effective" || ! systemctl reload ssh.service; then
        if [[ $new_ssh_file == y ]]; then
            rm -f "$file"
            systemctl reload ssh.service || true
            die 'SSH configuration rejected; change removed.'
        fi
        die 'Existing SSH hardening configuration could not be verified; inspect manually.'
    fi
    ok 'SSH hardening (authentication methods unchanged)'
fi
if [[ $updates == y ]]; then
    ensure_packages unattended-upgrades
    require_commands unattended-upgrade
    cat >"$work/security.conf" <<'APT'
#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
Unattended-Upgrade::Remove-New-Unused-Dependencies "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
APT
    if [[ $ID == ubuntu ]]; then
        printf '%s\n' 'Unattended-Upgrade::Allowed-Origins { "${distro_id}:${distro_codename}-security"; };' >>"$work/security.conf"
    else
        printf '%s\n' 'Unattended-Upgrade::Origins-Pattern { "origin=Debian,codename=${distro_codename}-security,label=Debian-Security"; "origin=Debian,codename=${distro_codename},label=Debian-Security"; };' >>"$work/security.conf"
    fi
    write_config /etc/apt/apt.conf.d/99-tg-ws-guard-security <"$work/security.conf"
    printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' | write_config /etc/apt/apt.conf.d/90-tg-ws-guard-periodic
fi

protected_package() {
    local kernel=$2
    [[ ${checked_packages[$1]:-} != keep ]] || return 0
    case $1 in
        linux-*"$kernel"*|linux-base|linux-firmware*|initramfs-tools*) return 0;;
        linux-image-[0-9]*|linux-image-unsigned-[0-9]*) return 1;;
        linux-image-*|linux-generic*|linux-virtual*|grub*|shim*) return 0;;
        libc6-dev|libssl-dev|zlib1g-dev|libgcc-*-dev|libstdc++-*-dev) return 1;;
        cloud-init*|openssh-*|systemd*|libsystemd*|udev|libudev*|libc6*|libssl*|libgcc*|libstdc++*|libpam*|libnss*|libcap*|zlib*|bash|sudo|apt|dpkg|ca-certificates|curl|tar|gzip|util-linux|python3*|libpython3*|openssl|nftables|iptables|ufw|fail2ban|unattended-upgrades|nginx*|libnginx-mod-*|certbot|dnsutils|bind9-dnsutils) return 0;;
        *) return 1;;
    esac
}
remove_unused() {
    local pass action pkg name pattern running_kernel
    local -a candidates protected
    local -A excluded=()
    local -a apt_cmd=(apt-get -o DPkg::Lock::Timeout=120 -o APT::Get::Remove=true -o APT::Get::Assume-No=false -o APT::Get::Purge=false -o APT::Get::AutomaticRemove=false)
    running_kernel=$(uname -r) || return 1
    [[ -n $running_kernel ]] || return 1
    for ((pass=1;pass<=8;pass++)); do
        "${apt_cmd[@]}" -s autoremove >"$work/autoremove.plan" 2>&1 || return 1
        candidates=()
        protected=()
        while read -r action pkg _; do
            case $action in
                Inst|Conf|Purg) warn "Unexpected APT action: $action $pkg"; return 1;;
                Remv) ;;
                *) continue;;
            esac
            [[ $pkg =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9-]+)?$ ]] || return 1
            name=${pkg%%:*}
            if protected_package "$name" "$running_kernel"; then
                if [[ -v excluded[$name] ]]; then
                    warn "APT still selects protected package: $name"
                    return 1
                fi
                protected+=("$name")
                excluded[$name]=1
                pattern=${name//+/[+]}; pattern=${pattern//./[.]}
                apt_cmd+=(-o "APT::NeverAutoRemove::=^$pattern$")
            else
                candidates+=("$pkg")
            fi
        done <"$work/autoremove.plan"
        if ((${#protected[@]} == 0)); then break; fi
        warn "Keeping protected packages: ${protected[*]}"
        if ((pass == 8)); then return 1; fi
    done
    if ((${#candidates[@]} == 0)); then return 0; fi
    dpkg-query -W -f='${Package} ${Version} ${Architecture}\n' "${candidates[@]}" >"$work/removal.expected" 2>>"$log" || return 1
    [[ $(wc -l <"$work/removal.expected") == "${#candidates[@]}" ]] || return 1
    cat >"$work/removal-guard" <<'PY' || return 1
#!/usr/bin/python3 -I
from collections import Counter
from pathlib import Path
import sys

def abort():
    raise SystemExit("APT removal plan changed; refusing package changes.")

lines = sys.stdin.read().splitlines()
if not lines or lines[0] != "VERSION 3":
    abort()
try:
    start = lines.index("", 1) + 1
except ValueError:
    abort()
expected = Counter(Path(__file__).with_name("removal.expected").read_text().splitlines())
actual = Counter()
for line in lines[start:]:
    fields = line.split()
    if len(fields) != 9 or fields[-1] != "**REMOVE**" or fields[5] != "-":
        abort()
    name = fields[0].split(":", 1)[0]
    actual[f"{name} {fields[1]} {fields[2]}"] += 1
if not expected or actual != expected:
    abort()
PY
    chmod 0700 "$work/removal-guard" || return 1
    printf 'Removing unused packages: %s\n' "${candidates[*]}"
    "${apt_cmd[@]}" -o "DPkg::Pre-Install-Pkgs::=$work/removal-guard" \
        -o "DPkg::Tools::Options::$work/removal-guard::Version=3" \
        -y autoremove >>"$log" 2>&1
}

if [[ $tidy == y ]]; then
    printf 'Cleaning up system...\n'
    if ! remove_unused; then
        if [[ -f $work/autoremove.plan ]]; then cat "$work/autoremove.plan" >>"$log"; fi
        warn 'Package removal skipped or failed. Check the diagnostic log.'
        keep_log=y
    fi
    run apt-get check
    if apt-get -o DPkg::Lock::Timeout=120 clean >>"$log" 2>&1; then
        ok 'APT cache cleaned'
    else
        warn 'APT cache cleanup failed.'
        keep_log=y
    fi
    if apt-get -o APT::Get::Remove=true -s autoremove >"$work/remaining" 2>&1; then
        remaining=$(awk '$1 == "Remv" {print $2}' "$work/remaining" | paste -sd ' ' -)
        if [[ -n $remaining ]]; then warn "APT still lists unused packages: $remaining"; else ok 'No unused APT packages remain'; fi
    else
        cat "$work/remaining" >>"$log"
        warn 'Could not verify remaining packages.'
        keep_log=y
    fi
fi

if [[ $updates == y ]]; then
    run systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
    for timer in apt-daily.timer apt-daily-upgrade.timer; do
        active "$timer" && systemctl is-enabled --quiet "$timer" || die "$timer is not enabled and active."
    done
    ok 'Security updates'
fi

ready=n
for ((i=0;i<30;i++)); do
    main_pid=$(systemctl show -p MainPID --value "$service")
    if [[ $main_pid =~ ^[1-9][0-9]*$ ]] && active "$service" && ss -H -ltnp | awk -v pid="$main_pid" -v addr="$proxy_host:$proxy_port" '$4 == addr && $0 ~ ("pid=" pid "[,)]") {found=1} END {exit !found}'; then
        if python3 -I -c 'import socket,sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=3).close()' "$proxy_port" >/dev/null 2>&1; then ready=y; break; fi
    fi
    sleep 1
done
[[ $ready == y ]] || die 'Proxy listener check failed; inspect journalctl -u tg-ws-proxy.service.'
active "$service" && systemctl is-enabled --quiet "$service" || die 'Proxy service is not active and enabled at boot.'
if [[ $ufw_mode != none ]]; then check_ufw; fi
if [[ $ban == y ]]; then active fail2ban.service && systemctl is-enabled --quiet fail2ban.service || die 'Fail2Ban is not enabled and active.'; fi
[[ $(stat -c '%u:%a' "$config_dir/secret") == 0:600 ]] || die 'Unexpected proxy credential file permissions.'
ok 'Secret file permissions'
if [[ $network_applied == y ]]; then verify_sysctl "$network_file"; fi
if [[ $ping == y ]]; then verify_sysctl /etc/sysctl.d/90-tg-ws-guard-ping.conf; fi
if [[ $self_hosted == y ]]; then
    site_ready=n
    for ((attempt=0;attempt<5;attempt++)); do
        if curl --noproxy '*' -fsS --connect-timeout 5 --max-time 10 --resolve "$fake_tls_domain:443:$server" "https://$fake_tls_domain/" -o "$work/site-public.html" 2>>"$log" && cmp -s "$work/site-public.html" "$site_root/index.html"; then
            site_ready=y
            break
        fi
        sleep 1
    done
    [[ $site_ready == y ]] || die 'HTTPS via proxy did not return the site.'
    ok 'HTTPS through proxy'
fi
ok 'Service checks'
if [[ $dpi == y ]]; then
    printf 'Configuring experimental DPI bypass...\n'
    dpi_dst=''; dpi_src=''
    if [[ $self_hosted == y ]]; then
        dpi_dst="ip daddr $server "
        dpi_src="ip saddr $server "
    fi
    cat >"$work/dpi.nft" <<NFT
add table ip $dpi_table
delete table ip $dpi_table
table ip $dpi_table {
    set recent_ipv4 {
        type ipv4_addr
        flags dynamic,timeout
        timeout 1s
        size 65535
    }
    chain input {
        type filter hook input priority -5; policy accept;
        iifname != "lo" ${dpi_dst}tcp dport 443 tcp flags & (syn | ack) == syn counter
        iifname != "lo" ${dpi_dst}tcp dport 443 tcp flags & (syn | ack) == syn ip saddr @recent_ipv4 counter drop
        iifname != "lo" ${dpi_dst}tcp dport 443 tcp flags & (syn | ack) == syn add @recent_ipv4 { ip saddr }
    }
    chain output {
        type filter hook output priority mangle; policy accept;
        oifname != "lo" ${dpi_src}tcp sport 443 tcp flags & (syn | ack) == syn | ack tcp option maxseg size 97-65535 counter tcp option maxseg size set 96
    }
}
NFT
    cat >"$work/dpi.service" <<'UNIT'
[Unit]
Description=TG WS Guard experimental DPI bypass
After=network-pre.target ufw.service nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=/usr/sbin/nft -c -f /etc/tg-ws-guard/dpi.nft
ExecStart=/usr/sbin/nft -f /etc/tg-ws-guard/dpi.nft
ExecReload=/usr/sbin/nft -f /etc/tg-ws-guard/dpi.nft
ExecStop=-/usr/sbin/nft delete table ip tg_ws_guard_dpi

[Install]
WantedBy=multi-user.target
UNIT
    [[ -x /usr/sbin/nft ]] || die 'nft executable not found.'
    run nft -c -f "$work/dpi.nft"
    if [[ -e $dpi_unit || -L $dpi_unit ]]; then
        [[ -f $state_dir/dpi-started && -f $dpi_unit && ! -L $dpi_unit && $(stat -c '%u:%a' "$dpi_unit") == 0:644 ]] && cmp -s "$dpi_unit" "$work/dpi.service" || die 'Existing DPI service differs; inspect manually.'
    fi
    if [[ -e $dpi_file || -L $dpi_file ]]; then
        [[ -f $state_dir/dpi-started && -f $dpi_file && ! -L $dpi_file && $(stat -c '%u:%a' "$dpi_file") == 0:644 ]] && cmp -s "$dpi_file" "$work/dpi.nft" || die 'Existing DPI rules differ; inspect manually.'
    fi
    touch "$state_dir/dpi-started"
    write_config "$dpi_file" <"$work/dpi.nft"
    write_config "$dpi_unit" <"$work/dpi.service"
    if ! {
        systemctl daemon-reload &&
        systemctl enable "$dpi_service" &&
        if active "$dpi_service"; then systemctl reload "$dpi_service"; else systemctl start "$dpi_service"; fi &&
        active "$dpi_service" &&
        systemctl is-enabled --quiet "$dpi_service" &&
        nft list table ip "$dpi_table"
    } >"$work/command.log" 2>&1; then
        cat "$work/command.log" >>"$log"
        systemctl disable --now "$dpi_service" >>"$log" 2>&1 || true
        nft delete table ip "$dpi_table" >>"$log" 2>&1 || true
        die 'DPI bypass activation failed. Resume without it or inspect the diagnostic log.'
    fi
    ok 'Experimental DPI bypass (MSS 96 + SYN limiting)'
elif [[ -f $state_dir/dpi-started ]]; then
    if [[ -f $dpi_unit ]]; then run systemctl disable --now "$dpi_service"; fi
    dpi_tables=$(nft list tables) || die 'Cannot inspect nftables.'
    if grep -Fxq "table ip $dpi_table" <<<"$dpi_tables"; then run nft delete table ip "$dpi_table"; fi
    rm -f -- "$dpi_unit" "$dpi_file"
    run systemctl daemon-reload
fi
warn 'Local checks passed. Test Telegram from another network.'
if [[ -z $server || $server == SERVER_IP ]]; then
    server=$(public_address) || { server=SERVER_IP; warn 'Public IPv4 unavailable; replace SERVER_IP in the link with your VPS public address.'; }
fi
proxy_mode=MTProto
link_host=$server
link_secret="dd$secret"
if [[ $self_hosted == y ]]; then
    proxy_mode='Self-hosted'
    link_host=$fake_tls_domain
    domain_hex=$(python3 -I -c 'import sys; print(sys.argv[1].encode("ascii").hex())' "$fake_tls_domain")
    link_secret="ee$secret$domain_hex"
fi
rm -rf -- "$state_dir/ufw-confirmed"
rm -f -- "$state" "$state_dir/dpi-started" "$state_dir/pending-jail" "$state_dir/runtime-started" "$state_dir/runtime-ready" "$state_dir/config-started" "$state_dir/site-started"
rmdir "$state_dir" || warn "Installation state directory is not empty: $state_dir"
printf '\n%sInstallation complete.%s\nServer: %s\nPort: 443\nMode: %s\n' "$green" "$reset" "$server" "$proxy_mode"
if [[ $self_hosted == y ]]; then printf 'Domain: %s\nWebsite: https://%s/\n' "$fake_tls_domain" "$fake_tls_domain"; fi
if [[ $dpi == y ]]; then printf 'DPI bypass: enabled (experimental)\n'; fi
printf '\nProxy link:\ntg://proxy?server=%s&port=443&secret=%s\n' "$link_host" "$link_secret"
printf '\nUse an MTProto-compatible Telegram client. Keep the link private.\n'
