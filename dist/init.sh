#!/usr/bin/env bash
# VPS Initialization Script (Debian / Ubuntu)
# Modular source entrypoint; bundled into dist/init.sh by scripts/build.sh

set -Eeuo pipefail

# Injected by scripts/build.sh when bundled
VPS_INIT_VERSION="${VPS_INIT_VERSION:-0.1.0-rc.2}"

# Resolve directory when running directly from src/main.sh (not used in bundled dist/init.sh)
_resolve_script_dir() {
    local src="${BASH_SOURCE[0]:-}"
    if [[ -n "$src" && -e "$src" ]]; then
        cd -P -- "$(dirname -- "$src")" && pwd
    else
        pwd
    fi
}

# ============================================================================
# BUNDLED: src/lib/core.sh
# ============================================================================
# Core utilities: logging, color output, OS detection, backup, idempotent file helpers

# --- Colors (disabled automatically when not a tty) ---
if [[ -t 1 || -t 2 ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'
    C_CYAN=$'\033[36m'
else
    C_RESET=""
    C_BOLD=""
    C_RED=""
    C_GREEN=""
    C_YELLOW=""
    C_BLUE=""
    C_CYAN=""
fi

# --- Global runtime state ---
VPS_INIT_VERSION="${VPS_INIT_VERSION:-dev}"
VPS_INIT_START_TS="${VPS_INIT_START_TS:-$(date -u +%Y%m%d-%H%M%S)}"
VPS_INIT_BACKUP_DIR=""
VPS_INIT_WARNINGS=()
VPS_INIT_SUMMARY=()
OS_ID=""
OS_VERSION_ID=""
OS_CODENAME=""
OS_PRETTY_NAME=""
APT_UPDATED=0

# --- Logging ---
_write_log_file() {
    local msg="$1"
    if [[ -n "${VPS_INIT_LOG_FILE:-}" && "${VPS_INIT_DRY_RUN:-0}" -eq 0 ]]; then
        local log_dir
        log_dir="$(dirname "$VPS_INIT_LOG_FILE")"
        if [[ -d "$log_dir" && -w "$log_dir" ]] || [[ -w "$VPS_INIT_LOG_FILE" ]]; then
            printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$msg" >> "$VPS_INIT_LOG_FILE" 2>/dev/null || true
        fi
    fi
}

log_info() {
    printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"
    _write_log_file "[INFO] $*"
}

log_ok() {
    printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"
    _write_log_file "[OK] $*"
}

log_warn() {
    printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2
    _write_log_file "[WARN] $*"
    VPS_INIT_WARNINGS+=("$*")
}

log_error() {
    printf '%s[ERR ]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2
    _write_log_file "[ERR] $*"
}

log_step() {
    printf '\n%s%s==> %s%s\n' "$C_BOLD" "$C_CYAN" "$*" "$C_RESET"
    _write_log_file "==> $*"
}

add_summary() {
    VPS_INIT_SUMMARY+=("$*")
}

die() {
    log_error "$*"
    exit 1
}

# --- Execution helpers (dry-run aware) ---
is_dry_run() {
    [[ "${VPS_INIT_DRY_RUN:-0}" -eq 1 ]]
}

run_cmd() {
    if is_dry_run; then
        log_info "[dry-run] $*"
        return 0
    fi
    "$@"
}

# --- Privilege & OS checks ---
require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        if is_dry_run; then
            log_warn "Not running as root (allowed only in --dry-run mode)."
            return 0
        fi
        die "This script must be run as root (e.g. curl -fsSL <url> | sudo bash)."
    fi
}

detect_os() {
    if [[ ! -r /etc/os-release ]]; then
        die "Cannot detect operating system: /etc/os-release not found."
    fi
    # shellcheck disable=SC1091
    source /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION_ID="${VERSION_ID:-unknown}"
    OS_CODENAME="${VERSION_CODENAME:-}"
    OS_PRETTY_NAME="${PRETTY_NAME:-$OS_ID $OS_VERSION_ID}"

    case "$OS_ID" in
        debian|ubuntu)
            ;;
        *)
            if [[ "${ID_LIKE:-}" == *debian* ]]; then
                log_warn "Detected Debian-like OS (${OS_PRETTY_NAME}); proceeding with APT mode."
            else
                die "Unsupported OS: ${OS_PRETTY_NAME}. This script supports Debian and Ubuntu."
            fi
            ;;
    esac

    if ! command -v apt-get >/dev/null 2>&1; then
        die "apt-get not found. This script requires an APT-based Debian/Ubuntu system."
    fi
}

has_systemd() {
    [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1
}

# --- APT helpers ---
apt_update_once() {
    if [[ "$APT_UPDATED" -eq 1 ]]; then
        return 0
    fi
    log_info "Updating APT package index..."
    if is_dry_run; then
        log_info "[dry-run] apt-get update -qq"
        APT_UPDATED=1
        return 0
    fi
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    APT_UPDATED=1
}

apt_install() {
    local pkgs=("$@")
    [[ ${#pkgs[@]} -eq 0 ]] && return 0
    apt_update_once
    log_info "Installing packages: ${pkgs[*]}"
    if is_dry_run; then
        log_info "[dry-run] apt-get install -y --no-install-recommends ${pkgs[*]}"
        return 0
    fi
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        "${pkgs[@]}"
}

# --- Backup helpers (idempotent per run, preserves directory structure) ---
init_backup_dir() {
    if [[ -n "$VPS_INIT_BACKUP_DIR" ]]; then
        return 0
    fi
    local root="${VPS_INIT_BACKUP_ROOT:-/var/backups/vps-init}"
    if is_dry_run; then
        VPS_INIT_BACKUP_DIR="$root/$VPS_INIT_START_TS"
    else
        (umask 077 && mkdir -p "$root")
        VPS_INIT_BACKUP_DIR="$(mktemp -d "$root/$VPS_INIT_START_TS.XXXXXXXX")"
    fi
}

backup_file() {
    local src="$1"
    [[ -e "$src" ]] || return 0
    init_backup_dir
    local rel="${src#/}"
    local dest="${VPS_INIT_BACKUP_DIR}/${rel}"

    if is_dry_run; then
        log_info "[dry-run] Backup ${src} -> ${dest}"
        return 0
    fi

    # Never overwrite an existing backup within the same run
    if [[ -e "$dest" ]]; then
        return 0
    fi

    mkdir -p "$(dirname "$dest")"
    cp -a "$src" "$dest"
    log_info "Backed up ${src} -> ${dest}"
}

# A failed service reconfiguration must also undo newly created files. Keep
# the on-disk backups for inspection even after a successful rollback.
CHANGE_FILES=()
CHANGE_RECOVER=""

begin_config_change() {
    local recover="$1" file
    shift
    [[ -z "$CHANGE_RECOVER" ]] || die "Nested configuration changes are unsupported."
    init_backup_dir
    CHANGE_FILES=()
    for file in "$@"; do
        [[ "$file" == /* && ! -L "$file" && ( ! -e "$file" || -f "$file" ) ]] \
            || die "Refusing to replace non-regular file: $file"
        backup_file "$file"
        CHANGE_FILES+=("$file")
    done
    CHANGE_RECOVER="$recover"
    trap 'rollback_config_change "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
}

commit_config_change() {
    trap - EXIT INT TERM HUP
    CHANGE_RECOVER=""
    CHANGE_FILES=()
}

rollback_config_change() {
    local status="$1" file saved failed=0
    trap - EXIT INT TERM HUP
    set +e
    log_error "Configuration failed. Restoring files from $VPS_INIT_BACKUP_DIR"
    for file in "${CHANGE_FILES[@]}"; do
        saved="${VPS_INIT_BACKUP_DIR}${file}"
        if [[ -f "$saved" ]]; then
            cp -a "$saved" "$file" || failed=1
        else
            rm -f -- "$file" || failed=1
        fi
    done
    "$CHANGE_RECOVER" || failed=1
    if (( failed )); then
        log_error "Rollback incomplete! Keep this session open and check the service and backups."
    fi
    (( status != 0 )) || status=1
    exit "$status"
}

# --- Idempotent file write helpers ---
# Write full file atomically with backup if changed
write_managed_file() {
    local target="$1"
    local mode="$2"
    local content="$3"

    if is_dry_run; then
        log_info "[dry-run] Write managed file ${target} (mode ${mode})"
        return 0
    fi

    local tmp
    mkdir -p "$(dirname "$target")"
    tmp="$(mktemp "${target}.tmp.XXXXXXXX")"
    printf '%s\n' "$content" > "$tmp"

    if [[ -f "$target" ]] && cmp -s "$tmp" "$target"; then
        rm -f "$tmp"
        chmod "$mode" "$target"
        log_info "No change needed for ${target}"
        return 0
    fi

    if [[ -e "$target" ]]; then
        backup_file "$target"
    fi

    chmod "$mode" "$tmp"
    mv "$tmp" "$target"
    log_ok "Updated ${target}"
}

# Idempotently insert or replace a marked block in a config file
# Markers:
#   # >>> vps-init: <block_id> >>>
#   ...
#   # <<< vps-init: <block_id> <<<
ensure_managed_block() {
    local target="$1"
    local block_id="$2"
    local content="$3"
    local owner="${4:-}"
    local prefix="${5:-#}"

    local start_marker="$prefix >>> vps-init: ${block_id} >>>"
    local end_marker="$prefix <<< vps-init: ${block_id} <<<"
    local old_start="# >>> vps-init: ${block_id} >>>"
    local old_end="# <<< vps-init: ${block_id} <<<"

    if is_dry_run; then
        log_info "[dry-run] Ensure managed block '${block_id}' in ${target}"
        return 0
    fi

    mkdir -p "$(dirname "$target")"
    if [[ ! -f "$target" ]]; then
        touch "$target"
    fi

    local tmp_out tmp_block
    tmp_out="$(mktemp)"
    tmp_block="$(mktemp)"
    {
        printf '%s\n' "$start_marker"
        printf '%s\n' "$content"
        printf '%s\n' "$end_marker"
    } > "$tmp_block"

    # Migrate old Vim blocks that used invalid shell-style comments.
    if grep -Fqx "$old_start" "$target" && grep -Fqx "$old_end" "$target"; then
        start_marker="$old_start"
        end_marker="$old_end"
    fi
    if grep -Fqx "$start_marker" "$target" && grep -Fqx "$end_marker" "$target"; then
        awk -v start="$start_marker" -v end="$end_marker" -v block_file="$tmp_block" '
            $0 == start {
                while ((getline line < block_file) > 0) print line
                close(block_file)
                in_block = 1
                next
            }
            $0 == end {
                in_block = 0
                next
            }
            !in_block { print }
        ' "$target" > "$tmp_out"
    else
        cat "$target" > "$tmp_out"
        # Ensure blank line separation if file is non-empty
        if [[ -s "$tmp_out" ]]; then
            printf '\n' >> "$tmp_out"
        fi
        cat "$tmp_block" >> "$tmp_out"
    fi

    rm -f "$tmp_block"

    if cmp -s "$tmp_out" "$target"; then
        rm -f "$tmp_out"
    else
        backup_file "$target"
        mv "$tmp_out" "$target"
        log_ok "Updated managed block '${block_id}' in ${target}"
    fi

    if [[ -n "$owner" ]]; then
        chown "$owner" "$target"
    fi
}

# Detect current active SSH port (for display & default value)
detect_current_ssh_port() {
    local port="" ports
    if has_systemd && systemctl is-active --quiet ssh.socket 2>/dev/null; then
        ports="$(_ssh_socket_ports)" || die "Cannot read the active ssh.socket listeners."
        port="${ports%% *}"
        validate_port "$port" || die "Cannot determine the port of the active ssh.socket."
        printf '%s\n' "$port"
        return 0
    fi
    if [[ -f /etc/ssh/sshd_config ]]; then
        # Check sshd -T if available and running as root
        if command -v sshd >/dev/null 2>&1 && [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
            port="$(sshd -T 2>/dev/null | awk '$1 == "port" && !found++ { print $2 }' || true)"
        fi
        if [[ -z "$port" ]]; then
            port="$(awk 'tolower($1) == "port" && $2 ~ /^[0-9]+$/ { print $2; exit }' /etc/ssh/sshd_config 2>/dev/null || true)"
        fi
    fi
    printf '%s\n' "${port:-22}"
}

# Detect primary public/local IPv4 for final SSH hint
detect_server_ip() {
    local ip=""
    if command -v ip >/dev/null 2>&1; then
        ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}' || true)"
    fi
    if [[ -z "$ip" ]]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    printf '%s\n' "${ip:-<YOUR_VPS_IP>}"
}

# ============================================================================
# BUNDLED: src/lib/validate.sh
# ============================================================================
# Input validation & normalization helpers

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
    (( port >= 1 && port <= 65535 )) || return 1
    return 0
}

validate_ufw_port_spec() {
    local spec="$1"
    # Accept formats: 80, 443/tcp, 51820/udp, 8000:8100/tcp
    if [[ "$spec" =~ ^([0-9]+)(/(tcp|udp))?$ ]]; then
        validate_port "${BASH_REMATCH[1]}"
        return $?
    elif [[ "$spec" =~ ^([0-9]+):([0-9]+)/(tcp|udp)$ ]]; then
        local p1="${BASH_REMATCH[1]}"
        local p2="${BASH_REMATCH[2]}"
        validate_port "$p1" && validate_port "$p2" && (( p1 < p2 ))
        return $?
    fi
    return 1
}

validate_ufw_ports_list() {
    local raw="$1"
    [[ -z "$raw" ]] && return 0
    local items=()
    IFS=',' read -r -a items <<< "$raw"
    local item
    for item in "${items[@]}"; do
        item="$(printf '%s' "$item" | xargs)"
        [[ -z "$item" ]] && continue
        validate_ufw_port_spec "$item" || return 1
    done
    return 0
}

validate_username() {
    local user="$1"
    [[ -n "$user" ]] || return 1
    [[ "$user" != "root" ]] || return 1
    # Standard Linux username: starts with lowercase letter or underscore, max 32 chars
    [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || return 1
    return 0
}

validate_hostname() {
    local hn="$1"
    [[ -n "$hn" ]] || return 1
    (( ${#hn} <= 63 )) || return 1
    [[ "$hn" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || return 1
    return 0
}

validate_timezone() {
    local tz="$1"
    [[ -n "$tz" ]] || return 1
    [[ "/$tz/" != *"/../"* && "/$tz/" != *"/./"* ]] || return 1
    [[ "$tz" =~ ^[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$ ]] || return 1
    if [[ -d /usr/share/zoneinfo ]]; then
        [[ -f "/usr/share/zoneinfo/${tz}" ]] || return 1
    fi
    return 0
}

# Only plain OpenSSH keys can serve as login credentials here. In particular,
# a forced command in authorized_keys need not permit an interactive login.
validate_ssh_pubkey_line() {
    local line="$1"
    [[ "$line" != *$'\n'* && "$line" != *$'\r'* ]] || return 1
    [[ "$line" =~ ^[[:space:]]*(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+([A-Za-z0-9+/]+={0,2})([[:space:]].*)?$ ]] || return 1
    ssh-keygen -l -f - <<< "${BASH_REMATCH[1]} ${BASH_REMATCH[3]}" >/dev/null 2>&1
}

# Both wizards and the CLI validate the same selections. Only normalized
# plain keys reach installation and the later authorized_keys check.
validate_ssh_options() {
    local keys line
    SSH_OPTION_ERROR=""
    if [[ -n "$OPT_SSH_KEYS" ]]; then
        command -v ssh-keygen >/dev/null 2>&1 || die "Public key verification needs ssh-keygen. Install openssh-client and retry."
        keys="$(printf '%s\n' "$OPT_SSH_KEYS" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^#/d' -e '/^$/d')"
        if [[ -z "$keys" ]]; then
            SSH_OPTION_ERROR="No public key found in --ssh-key."
            return 1
        fi
        while IFS= read -r line; do
            if ! validate_ssh_pubkey_line "$line"; then
                SSH_OPTION_ERROR="Invalid SSH public key. Supply a plain OpenSSH public key."
                return 1
            fi
        done <<< "$keys"
        OPT_SSH_KEYS="$keys"
    fi
    if [[ "$OPT_DISABLE_ROOT_SSH" == 1 && "$OPT_INSTALL_ROOT_KEY" == 1 ]]; then
        SSH_OPTION_ERROR="Cannot install a root key and disable root SSH together."
    elif [[ "$OPT_DISABLE_ROOT_SSH" == 1 && -z "$OPT_CREATE_USER" ]]; then
        SSH_OPTION_ERROR="Disabling root SSH requires a non-root sudo user (--user)."
    elif [[ -z "$OPT_SSH_KEYS" && ( "$OPT_DISABLE_ROOT_SSH" == 1 || "$OPT_DISABLE_PASSWORD_AUTH" == 1 || "$OPT_INSTALL_ROOT_KEY" == 1 ) ]]; then
        SSH_OPTION_ERROR="Changing SSH authentication or installing a root key requires an explicit --ssh-key."
    elif [[ -n "$OPT_SSH_KEYS" && -z "$OPT_CREATE_USER" && "$OPT_INSTALL_ROOT_KEY" != 1 ]]; then
        SSH_OPTION_ERROR="Choose a non-root user (--user) or explicitly install the key for root (--install-root-key)."
    fi
    [[ -z "$SSH_OPTION_ERROR" ]]
}

# Normalize swap spec: auto | off | <MB> | <N>M | <N>G  -> prints auto | off | <MB>
normalize_swap_spec() {
    local raw
    raw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | xargs)"
    case "$raw" in
        auto|"")
            printf 'auto\n'
            return 0
            ;;
        off|none|0)
            printf 'off\n'
            return 0
            ;;
    esac
    if [[ "$raw" =~ ^([1-9][0-9]{0,4})[mM]?$ ]]; then
        local mb="${BASH_REMATCH[1]}"
        (( mb >= 128 && mb <= 65536 )) || return 1
        printf '%s\n' "$mb"
        return 0
    elif [[ "$raw" =~ ^([1-9][0-9]?)[gG]$ ]]; then
        local gb="${BASH_REMATCH[1]}"
        local mb=$(( gb * 1024 ))
        (( mb >= 128 && mb <= 65536 )) || return 1
        printf '%s\n' "$mb"
        return 0
    fi
    return 1
}

validate_ipv4() {
    local ip="$1"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local octets=()
        IFS='.' read -r -a octets <<< "$ip"
        local o
        for o in "${octets[@]}"; do
            [[ "$o" == 0 || "$o" != 0* ]] || return 1
            (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
        done
        return 0
    fi
    return 1
}

validate_ip_address() {
    local ip="$1" part compressed=0
    local groups=()
    if [[ "$ip" != *:* ]]; then
        validate_ipv4 "$ip"
        return $?
    fi
    if [[ "$ip" == *.* ]]; then
        validate_ipv4 "${ip##*:}" || return 1
        ip="${ip%:*}:0:0"
    fi
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" != *:::* ]] || return 1
    [[ "$ip" != :* || "$ip" == ::* ]] || return 1
    [[ "$ip" != *: || "$ip" == *:: ]] || return 1
    if [[ "$ip" == *::* ]]; then
        [[ "${ip#*::}" != *::* ]] || return 1
        compressed=1
        ip="${ip/::/:}"
        ip="${ip#:}"
        ip="${ip%:}"
    fi
    [[ -n "$ip" ]] || return 0
    IFS=: read -r -a groups <<< "$ip"
    for part in "${groups[@]}"; do
        [[ "$part" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    done
    (( (compressed && ${#groups[@]} < 8) || (!compressed && ${#groups[@]} == 8) ))
}

validate_dns_list() {
    local raw="$1"
    [[ -z "$raw" ]] && return 0
    [[ "$raw" != *, && "$raw" != *$'\n'* ]] || return 1
    local items=()
    IFS=',' read -r -a items <<< "$raw"
    local item
    for item in "${items[@]}"; do
        item="$(printf '%s' "$item" | xargs)"
        [[ -n "$item" ]] || return 1
        validate_ip_address "$item" || return 1
    done
    return 0
}

# ============================================================================
# BUNDLED: src/lib/ssh.sh
# ============================================================================
# Stage SSH port migrations. No service is restarted until the candidate
# configuration has passed both syntax and effective-policy checks.
SSH_MAIN=/etc/ssh/sshd_config
SSH_DROPIN=/etc/ssh/sshd_config.d/00-vps-init.conf
SSH_SOCKET_FILE=/etc/systemd/system/ssh.socket.d/zz-vps-init.conf
SSHD_BIN=""
SSH_BEFORE=""
SSH_OLD_PORTS=""
SSH_PORTS=""
SSH_PORT_EXPLICIT=0
SSH_SOCKET=0
SSH_PORT_CHANGE=0
SSH_RELOAD_ATTEMPTED=0

_ssh_value() {
    awk -v field="$2" '$1 == field { $1=""; sub(/^ /, ""); print; exit }' <<< "$1"
}

_ssh_ports() {
    awk '$1 == "port" && !seen[$2]++ { print $2 }' <<< "$1" | paste -sd ' ' -
}

_ssh_socket_ports() {
    # systemd reports one or more "address:port (Stream)" pairs.
    systemctl show --property=Listen --value ssh.socket | awk '
        { for (i=2; i<=NF; i++) if ($i=="(Stream)") {
            p=$(i-1); sub(/^.*:/, "", p)
            if (p ~ /^[0-9]+$/ && !seen[p]++) print p
        }}' | paste -sd ' ' -
}

_ssh_listening() {
    local port="$1" listeners
    listeners="$(ss -H -lntp "sport = :$port")" || return 2
    [[ "$listeners" == *'"sshd"'* ]] && return 0
    [[ "$SSH_SOCKET" == 1 && "$listeners" == *'"systemd",pid=1,'* && " $(_ssh_socket_ports) " == *" $port "* ]]
}

_ssh_wait_for_port() {
    local port="$1" state="$2" current
    for _ in 1 2 3 4 5; do
        current=closed
        if _ssh_listening "$port"; then
            current=listening
        elif [[ $? != 1 ]]; then
            log_error "Cannot inspect TCP listeners on $port."
            return 1
        fi
        if [[ "$current" == "$state" ]]; then return 0; fi
        sleep 1
    done
    log_error "Expected SSH port $port to be $state."
    return 1
}

_ssh_plan_ports() {
    local port
    SSH_PORTS="$OPT_SSH_PORT"
    SSH_PORT_CHANGE=0
    for port in $SSH_OLD_PORTS; do
        validate_port "$port" || die "Invalid current SSH port: $port"
        if [[ "$port" != "$OPT_SSH_PORT" ]]; then
            if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]]; then
                SSH_PORT_CHANGE=1
            else
                SSH_PORTS+=" $port"
            fi
        fi
    done
    if [[ " $SSH_OLD_PORTS " != *" $OPT_SSH_PORT "* ]]; then
        [[ "$OPT_FINALIZE_SSH_PORT" != 1 ]] || die "First add and test the new SSH port without --finalize-ssh-port."
        SSH_PORT_CHANGE=1
    fi
}

_ssh_tightening_auth() {
    [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 || "$OPT_DISABLE_ROOT_SSH" == 1 ]]
}

# Require the real connection tuple before retiring any login path. A local
# console or sudo without SSH_CONNECTION can still stage a second listener.
_ssh_check_session() {
    local client client_port server server_port extra
    if [[ -z "${SSH_CONNECTION:-}" ]]; then
        if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]] || _ssh_tightening_auth; then
            local msg="Run from an SSH session on port $OPT_SSH_PORT. With sudo use sudo --preserve-env=SSH_CONNECTION bash init.sh ..."
            if is_dry_run; then
                log_warn "SSH_CONNECTION missing. Real execution will stop. $msg"
            else
                die "SSH_CONNECTION missing. $msg"
            fi
        fi
        return 0
    fi
    read -r client client_port server server_port extra <<< "$SSH_CONNECTION"
    if [[ -n "$extra" || "$SSH_CONNECTION" == *$'\n'* ]] ||
       ! validate_ip_address "$client" || ! validate_ip_address "$server" ||
       ! validate_port "$client_port" || ! validate_port "$server_port"; then
        die "Malformed SSH_CONNECTION. Reconnect before changing SSH."
    fi
    if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]] || _ssh_tightening_auth; then
        [[ "$server_port" == "$OPT_SSH_PORT" ]] || die "Reconnect on port $OPT_SSH_PORT before retiring old access."
    fi
}

# Without PAM, a locked Linux account can be rejected before public-key
# authentication. Inspect only the status, never modify the account password.
_ssh_check_account() {
    local config="$1" user="${OPT_CREATE_USER:-root}" status
    [[ "$(_ssh_value "$config" usepam)" == no ]] || return 0
    status="$(LC_ALL=C passwd -S "$user" 2>/dev/null)" || status=""
    case "$status" in
        "$user P "*|"$user NP "*) return 0 ;;
    esac
    if _ssh_tightening_auth; then
        die "UsePAM no: '$user' is locked or its status is unknown. Refusing to disable existing login methods."
    fi
    log_warn "UsePAM no: '$user' may be locked. Verify key login before closing the current session."
}

_ssh_prepare() {
    SSH_SOCKET=0
    SSH_RELOAD_ATTEMPTED=0
    if is_dry_run; then
        SSH_OLD_PORTS="$(detect_current_ssh_port)"
        SSH_BEFORE=""
        if [[ -f "$SSH_MAIN" && "$EUID" == 0 ]] && command -v sshd >/dev/null; then
            SSH_BEFORE="$(sshd -T 2>/dev/null || true)"
            if [[ -n "$SSH_BEFORE" ]]; then SSH_OLD_PORTS="$(_ssh_ports "$SSH_BEFORE")"; fi
        fi
    else
        SSHD_BIN="$(command -v sshd || true)"
        [[ -x "$SSHD_BIN" && -f "$SSH_MAIN" ]] || die "OpenSSH server is required for the security module."
        mkdir -p /run/sshd
        "$SSHD_BIN" -t || die "Current sshd config is invalid. No SSH or firewall changes made."
        SSH_BEFORE="$("$SSHD_BIN" -T)"
        SSH_OLD_PORTS="$(_ssh_ports "$SSH_BEFORE")"
        if ! command -v ss >/dev/null 2>&1; then apt_install iproute2; fi
    fi
    if has_systemd && systemctl is-active --quiet ssh.socket; then
        SSH_SOCKET=1
        SSH_OLD_PORTS="$(_ssh_socket_ports)"
    fi
    [[ -n "$SSH_OLD_PORTS" ]] || die "Could not determine active SSH ports."
    if [[ "$SSH_PORT_EXPLICIT" == 0 ]]; then
        OPT_SSH_PORT="${SSH_OLD_PORTS%% *}"
    fi
    _ssh_plan_ports
    if [[ "$SSH_PORT_CHANGE" == 1 && "$SSH_SOCKET" == 1 ]]; then
        # Never turn an address-specific socket into a wildcard listener.
        if ! systemctl show --property=Listen --value ssh.socket | awk '
            { for (i=2; i<=NF; i++) if ($i=="(Stream)" && $(i-1) !~ /^((\[::\]|0\.0\.0\.0|\*):)?[0-9]+$/) exit 1 }'; then
            die "Custom ssh.socket listen addresses detected. Change these manually."
        fi
    fi
    if ! is_dry_run; then
        local listeners session_port
        _ssh_check_session
        if [[ -n "${SSH_CONNECTION:-}" ]]; then
            read -r _ _ _ session_port <<< "$SSH_CONNECTION"
            [[ " $SSH_OLD_PORTS " == *" $session_port "* ]] \
                || die "Current session uses a port outside the detected SSH config. Check service overrides first."
        elif [[ "$SSH_PORT_CHANGE" == 1 ]]; then
            log_warn "SSH_CONNECTION missing. Cannot compare this session with the detected listeners."
        fi
        if _ssh_tightening_auth || [[ -n "$OPT_SSH_KEYS" ]]; then
            _ssh_check_account "$SSH_BEFORE"
        fi
        if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]]; then
            _ssh_listening "$OPT_SSH_PORT" || die "Tested SSH port is not listening."
        elif [[ "$SSH_PORT_CHANGE" == 1 ]]; then
            listeners="$(ss -H -lnt "sport = :$OPT_SSH_PORT")"
            [[ -z "$listeners" ]] || die "Port $OPT_SSH_PORT is already in use."
        fi
    fi
    if [[ "$SSH_PORTS" == *" "* ]]; then
        log_warn "Keeping SSH ports $SSH_PORTS. Test $OPT_SSH_PORT before using --finalize-ssh-port."
    fi
}

_ssh_enable_include() {
    # Avoid activating unrelated snippets on systems without the default Include.
    if grep -Fqx "Include $SSH_DROPIN" "$SSH_MAIN" || grep -Eiq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/(\*|00-vps-init)\.conf([[:space:]]|$)' "$SSH_MAIN"; then
        return 0
    fi
    local tmp
    tmp="$(mktemp "${SSH_MAIN}.tmp.XXXXXXXX")"
    cp -p "$SSH_MAIN" "$tmp"
    { printf 'Include %s\n' "$SSH_DROPIN"; cat "$SSH_MAIN"; } > "$tmp"
    mv "$tmp" "$SSH_MAIN"
}

_ssh_render_config() {
    local port kbd=KbdInteractiveAuthentication
    if [[ "$SSH_BEFORE" == *challengeresponseauthentication* && "$SSH_BEFORE" != *kbdinteractiveauthentication* ]]; then
        kbd=ChallengeResponseAuthentication
    fi
    printf '# Managed by vps-init (%s)\n' "$VPS_INIT_VERSION"
    for port in $SSH_PORTS; do printf 'Port %s\n' "$port"; done
    # Preserve earlier managed decisions, including on a plain second run.
    # Unmanaged options stay with the administrator or distribution defaults.
    if [[ -f "$SSH_DROPIN" ]]; then
        awk -v pw="$OPT_DISABLE_PASSWORD_AUTH" -v root="$OPT_DISABLE_ROOT_SSH" '
            tolower($1)=="pubkeyauthentication" ||
            (!pw && tolower($1) ~ /^(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication)$/) ||
            (!root && tolower($1)=="permitrootlogin") { print }
        ' "$SSH_DROPIN"
    fi
    if [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 ]]; then
        printf 'PasswordAuthentication no\n%s no\n' "$kbd"
    fi
    if [[ "$OPT_DISABLE_ROOT_SSH" == 1 ]]; then
        printf 'PermitRootLogin no\n'
    fi
    printf '%s\n' 'MaxAuthTries 4' 'ClientAliveInterval 300' 'ClientAliveCountMax 2' 'X11Forwarding no'
}

_ssh_verify_policy() {
    local after="$1" field expected port ports
    ports="$(_ssh_ports "$after")"
    for port in $SSH_PORTS; do
        [[ " $ports " == *" $port "* ]] || die "sshd ignored requested Port $port."
    done
    if [[ "$OPT_FINALIZE_SSH_PORT" == 1 && "$ports" != "$OPT_SSH_PORT" ]]; then
        die "Another SSH config still sets Port ($ports). Review it before retiring old listeners."
    fi
    for field in passwordauthentication kbdinteractiveauthentication challengeresponseauthentication permitrootlogin pubkeyauthentication; do
        expected="$(_ssh_value "$SSH_BEFORE" "$field")"
        [[ -n "$expected" ]] || continue
        case "$field" in
            passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication)
                if [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 ]]; then expected=no; fi ;;
            permitrootlogin)
                if [[ "$OPT_DISABLE_ROOT_SSH" == 1 ]]; then expected=no; fi ;;
        esac
        [[ "$(_ssh_value "$after" "$field")" == "$expected" ]] || die "Unexpected effective SSH setting: $field. Check Include order."
    done
}

_ssh_verify_key_login() {
    local user="${OPT_CREATE_USER:-root}" addr laddr cfg paths home methods
    _ssh_check_session
    _sec_user_has_valid_key "$user" || die "No verified supplied key in $user's authorized_keys."
    read -r addr _ laddr _ <<< "$SSH_CONNECTION"
    cfg="$("$SSHD_BIN" -T -C "user=$user,host=$addr,addr=$addr,laddr=$laddr,lport=$OPT_SSH_PORT")"
    _ssh_check_account "$cfg"
    [[ "$(_ssh_value "$cfg" pubkeyauthentication)" == yes ]] || die "Public key login is disabled for $user."
    methods="$(_ssh_value "$cfg" authenticationmethods)"
    [[ "$methods" == any || " $methods " == *" publickey "* ]] || die "Additional authentication is required for $user."
    paths=" $(_ssh_value "$cfg" authorizedkeysfile) "
    home="$(_sec_get_home_dir "$user")"
    [[ "$paths" == *" .ssh/authorized_keys "* || "$paths" == *" %h/.ssh/authorized_keys "* || "$paths" == *" $home/.ssh/authorized_keys "* ]] \
        || die "sshd does not read the installed authorized_keys for $user."
    if [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 ]]; then
        [[ "$(_ssh_value "$cfg" passwordauthentication)" == no ]] || die "A Match block overrides password policy."
        if grep -Eq '^(kbdinteractiveauthentication|challengeresponseauthentication) yes$' <<< "$cfg"; then
            die "A Match block overrides keyboard-interactive policy."
        fi
    fi
    if [[ "$user" == root ]]; then
        case "$(_ssh_value "$cfg" permitrootlogin)" in
            yes|without-password|prohibit-password) ;;
            *) die "Root cannot log in with this key. Use a non-root user instead." ;;
        esac
    elif [[ "$OPT_DISABLE_ROOT_SSH" == 1 ]]; then
        local true_bin
        true_bin="$(type -P true)" || die "Missing true executable for sudo verification."
        sudo -n -u "$user" -- /usr/bin/sudo -n "$true_bin" || die "Passwordless sudo check failed for $user."
        local root_cfg
        root_cfg="$("$SSHD_BIN" -T -C "user=root,host=$addr,addr=$addr,laddr=$laddr,lport=$OPT_SSH_PORT")"
        [[ "$(_ssh_value "$root_cfg" permitrootlogin)" == no ]] || die "A Match block overrides root login policy."
    fi
    if grep -Eq '^(allowusers|denyusers|allowgroups|denygroups) ' <<< "$cfg" || [[ "$(_ssh_value "$cfg" forcecommand)" != none ]]; then
        die "Custom SSH access restrictions require manual review before disabling login methods."
    fi
}

_ssh_reload() {
    if has_systemd; then
        if [[ "$SSH_SOCKET" == 1 && "$SSH_PORT_CHANGE" == 1 ]]; then
            systemctl daemon-reload && systemctl restart ssh.socket ssh.service
        else
            systemctl reload-or-restart ssh.service
        fi
    else
        service ssh reload || service ssh restart
    fi
}

_ssh_recover() {
    local failed=0 port
    if [[ "$SSH_RELOAD_ATTEMPTED" == 1 ]]; then
        "$SSHD_BIN" -t && _ssh_reload || failed=1
        for port in $SSH_OLD_PORTS; do
            _ssh_wait_for_port "$port" listening || failed=1
        done
    fi
    if [[ "$OPT_ENABLE_UFW" == 1 && "$UFW_CHANGED" == 1 ]]; then
        if [[ "$UFW_WAS_ACTIVE" == 1 ]]; then
            ufw reload || failed=1
        elif [[ "$UFW_ENABLE_ATTEMPTED" == 1 ]]; then
            ufw --force disable || failed=1
        fi
    fi
    return "$failed"
}

_ssh_apply() {
    local content port socket_cfg after
    content="$(_ssh_render_config)"
    if ! is_dry_run; then _ssh_enable_include; fi
    write_managed_file "$SSH_DROPIN" 0644 "$content"
    if [[ "$SSH_SOCKET" == 1 && "$SSH_PORT_CHANGE" == 1 ]]; then
        socket_cfg=$'[Socket]\nListenStream='
        for port in $SSH_PORTS; do socket_cfg+=$'\n'"ListenStream=$port"; done
        write_managed_file "$SSH_SOCKET_FILE" 0644 "$socket_cfg"
    fi
    if is_dry_run; then
        log_info "[dry-run] Validate sshd -t / -T, reload SSH and verify listeners: $SSH_PORTS"
    else
        "$SSHD_BIN" -t || die "sshd configuration test failed."
        after="$("$SSHD_BIN" -T)"
        _ssh_verify_policy "$after"
        if _ssh_tightening_auth; then
            _ssh_verify_key_login
        fi
        SSH_RELOAD_ATTEMPTED=1
        _ssh_reload || die "SSH reload failed."
        for port in $SSH_PORTS; do
            _ssh_wait_for_port "$port" listening
        done
        if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]]; then
            for port in $SSH_OLD_PORTS; do
                if [[ "$port" != "$OPT_SSH_PORT" ]]; then
                    _ssh_wait_for_port "$port" closed
                fi
            done
        fi
    fi
    local pw=unchanged root=unchanged
    if [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 ]]; then pw=no; fi
    if [[ "$OPT_DISABLE_ROOT_SSH" == 1 ]]; then root=no; fi
    add_summary "SSH      : Port $SSH_PORTS | PasswordAuth=$pw | PermitRootLogin=$root"
}

# ============================================================================
# BUNDLED: src/lib/ui.sh
# ============================================================================
# Interactive TUI (whiptail graphical checklists/inputboxes with safe /dev/tty handling
# and graceful pure-text fallback when whiptail is unavailable)

TUI_TITLE="VPS Init (${VPS_INIT_VERSION})"
TUI_HEIGHT=20
TUI_WIDTH=74

has_tty() {
    [[ -r /dev/tty && -w /dev/tty ]]
}

can_use_whiptail() {
    has_tty && command -v whiptail >/dev/null 2>&1 && [[ "${TERM:-dumb}" != "dumb" ]]
}

ensure_whiptail_if_possible() {
    if can_use_whiptail; then
        return 0
    fi
    if ! has_tty || [[ "${TERM:-dumb}" == "dumb" ]]; then
        return 1
    fi
    # On Debian/Ubuntu, whiptail is normally preinstalled. Attempt install if root & not dry-run.
    if [[ "${EUID:-$(id -u)}" -eq 0 ]] && ! is_dry_run && command -v apt-get >/dev/null 2>&1; then
        log_info "whiptail not found; installing whiptail for graphical TUI..."
        apt_install whiptail || true
    fi
    can_use_whiptail
}

# Wrapper so whiptail works reliably even when executed via `curl ... | sudo bash`
_whiptail() {
    whiptail --title "$TUI_TITLE" "$@" </dev/tty 3>&1 1>/dev/tty 2>&3
}

_tui_msgbox() {
    local msg="$1"
    _whiptail --msgbox "$msg" 12 "$TUI_WIDTH"
}

_tui_cancel_abort() {
    log_warn "Operation cancelled by user."
    exit 0
}

# --- Whiptail graphical wizard ---
run_whiptail_wizard() {
    local selection=""
    local val=""

    # 1. Module checklist
    local st_sys="OFF" st_sec="OFF" st_net="OFF" st_tools="OFF" st_docker="OFF"
    [[ "$MOD_SYSTEM" -eq 1 ]] && st_sys="ON"
    [[ "$MOD_SECURITY" -eq 1 ]] && st_sec="ON"
    [[ "$MOD_NETWORK" -eq 1 ]] && st_net="ON"
    [[ "$MOD_TOOLS" -eq 1 ]] && st_tools="ON"
    [[ "$MOD_DOCKER" -eq 1 ]] && st_docker="ON"

    selection="$(_whiptail --checklist \
        "Select initialization modules (Space: toggle, Enter: confirm, Esc: cancel):\nSystem: ${OS_PRETTY_NAME}" \
        "$TUI_HEIGHT" "$TUI_WIDTH" 6 \
        "system"   "System base (APT upgrade, UTC timezone, hostname, Swap)" "$st_sys" \
        "security" "Security (SSH port/keys, sudo user, UFW, Fail2ban)" "$st_sec" \
        "network"  "Network tuning (BBR + fq, sysctl TCP, optional DNS)" "$st_net" \
        "tools"    "Common CLI tools & lightweight Bash / vim / tmux" "$st_tools" \
        "docker"   "Docker Engine + Compose v2 + log rotation" "$st_docker")" \
        || _tui_cancel_abort

    MOD_SYSTEM=0; MOD_SECURITY=0; MOD_NETWORK=0; MOD_TOOLS=0; MOD_DOCKER=0
    [[ "$selection" == *'"system"'* ]] && MOD_SYSTEM=1
    [[ "$selection" == *'"security"'* ]] && MOD_SECURITY=1
    [[ "$selection" == *'"network"'* ]] && MOD_NETWORK=1
    [[ "$selection" == *'"tools"'* ]] && MOD_TOOLS=1
    [[ "$selection" == *'"docker"'* ]] && MOD_DOCKER=1

    if (( MOD_SYSTEM + MOD_SECURITY + MOD_NETWORK + MOD_TOOLS + MOD_DOCKER == 0 )); then
        _tui_msgbox "No modules selected. Nothing to do."
        exit 0
    fi

    # 2. System base options
    if [[ "$MOD_SYSTEM" -eq 1 ]]; then
        while true; do
            val="$(_whiptail --inputbox \
                "Timezone (default: UTC, e.g. UTC, Etc/UTC, America/Los_Angeles):" \
                11 "$TUI_WIDTH" "$OPT_TIMEZONE")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | xargs)"
            [[ -z "$val" ]] && val="UTC"
            if validate_timezone "$val"; then
                OPT_TIMEZONE="$val"
                break
            fi
            _tui_msgbox "Invalid timezone: '${val}'. Please enter a valid tzdata name (e.g. UTC)."
        done

        local cur_hn
        cur_hn="$(hostname 2>/dev/null || printf 'unknown')"
        while true; do
            val="$(_whiptail --inputbox \
                "Hostname (leave empty to keep current: ${cur_hn}):" \
                11 "$TUI_WIDTH" "$OPT_HOSTNAME")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | xargs)"
            if [[ -z "$val" ]] || validate_hostname "$val"; then
                OPT_HOSTNAME="$val"
                break
            fi
            _tui_msgbox "Invalid hostname: '${val}'. Use letters, digits, and hyphens (1-63 chars)."
        done

        local sw_auto="OFF" sw_1g="OFF" sw_2g="OFF" sw_4g="OFF" sw_off="OFF"
        case "$OPT_SWAP_MODE" in
            auto) sw_auto="ON" ;;
            1024) sw_1g="ON" ;;
            2048) sw_2g="ON" ;;
            4096) sw_4g="ON" ;;
            off)  sw_off="ON" ;;
            *)    sw_auto="ON" ;;
        esac
        val="$(_whiptail --radiolist \
            "Swap file strategy (skipped automatically if swap already exists):" \
            16 "$TUI_WIDTH" 5 \
            "auto" "Automatic based on RAM (recommended)" "$sw_auto" \
            "1024" "1 GB swapfile" "$sw_1g" \
            "2048" "2 GB swapfile" "$sw_2g" \
            "4096" "4 GB swapfile" "$sw_4g" \
            "off"  "Do not create swapfile" "$sw_off")" || _tui_cancel_abort
        OPT_SWAP_MODE="$val"
    fi

    # 3. Security options (SSH, UFW and Fail2ban)
    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        while true; do
            val="$(_whiptail --inputbox \
                "SSH Port (1-65535).\nCurrent SSH listeners stay active during migration." \
                12 "$TUI_WIDTH" "$OPT_SSH_PORT")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | xargs)"
            if validate_port "$val"; then
                OPT_SSH_PORT="$val"
                break
            fi
            _tui_msgbox "Invalid SSH port: '${val}'. Enter a number between 1 and 65535."
        done

        while true; do
            while true; do
                val="$(_whiptail --inputbox \
                    "Create a non-root sudo user (optional, leave empty to skip, e.g. ops):" \
                    11 "$TUI_WIDTH" "$OPT_CREATE_USER")" || _tui_cancel_abort
                val="$(printf '%s' "$val" | xargs)"
                if [[ -z "$val" ]] || validate_username "$val"; then
                    OPT_CREATE_USER="$val"
                    break
                fi
                _tui_msgbox "Invalid username: '${val}'. Use lowercase letters/digits/_/- (not 'root')."
            done

            OPT_SSH_KEYS="$(_whiptail --inputbox \
                "Paste a plain OpenSSH public key (optional).\nFor root only, also select root_key on the next screen." \
                13 "$TUI_WIDTH" "$OPT_SSH_KEYS")" || _tui_cancel_abort

            local st_ufw="OFF" st_f2b="OFF" st_nopw="OFF" st_noroot="OFF" st_rootkey="OFF"
            [[ "$OPT_INSTALL_ROOT_KEY" -eq 1 ]] && st_rootkey="ON"
            [[ "$OPT_ENABLE_UFW" -eq 1 ]] && st_ufw="ON"
            [[ "$OPT_ENABLE_FAIL2BAN" -eq 1 ]] && st_f2b="ON"
            [[ "$OPT_DISABLE_PASSWORD_AUTH" -eq 1 ]] && st_nopw="ON"
            [[ "$OPT_DISABLE_ROOT_SSH" -eq 1 ]] && st_noroot="ON"

            selection="$(_whiptail --checklist \
                "Security hardening options (Space: toggle):" \
                18 "$TUI_WIDTH" 5 \
                "ufw"         "Enable UFW firewall (auto-allows SSH port ${OPT_SSH_PORT})" "$st_ufw" \
                "fail2ban"    "Install & enable Fail2ban (protects SSH port ${OPT_SSH_PORT})" "$st_f2b" \
                "root_key"    "Also install the supplied public key for root" "$st_rootkey" \
                "no_password" "Disable passwords (test supplied key first)" "$st_nopw" \
                "no_root_ssh" "Completely disable root SSH login (requires sudo user + key)" "$st_noroot")" \
                || _tui_cancel_abort

            OPT_ENABLE_UFW=0; OPT_ENABLE_FAIL2BAN=0; OPT_DISABLE_PASSWORD_AUTH=0; OPT_DISABLE_ROOT_SSH=0; OPT_INSTALL_ROOT_KEY=0
            [[ "$selection" == *'"root_key"'* ]] && OPT_INSTALL_ROOT_KEY=1
            [[ "$selection" == *'"ufw"'* ]] && OPT_ENABLE_UFW=1
            [[ "$selection" == *'"fail2ban"'* ]] && OPT_ENABLE_FAIL2BAN=1
            [[ "$selection" == *'"no_password"'* ]] && OPT_DISABLE_PASSWORD_AUTH=1
            [[ "$selection" == *'"no_root_ssh"'* ]] && OPT_DISABLE_ROOT_SSH=1

            if validate_ssh_options; then break; fi
            _tui_msgbox "$SSH_OPTION_ERROR"
        done
        if ! is_dry_run; then _ssh_check_session; fi

        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            _sec_ufw_defaults "$(_sec_ufw_state)"
            while true; do
                val="$(_whiptail --inputbox \
                    "Additional ports open to all sources (e.g. 80,443).\nLeave empty to add no extra rules." \
                    12 "$TUI_WIDTH" "$OPT_UFW_PORTS")" || _tui_cancel_abort
                val="$(printf '%s' "$val" | xargs)"
                if validate_ufw_ports_list "$val"; then
                    _ui_set_ufw_ports "$val"
                    break
                fi
                _tui_msgbox "Invalid port list: '${val}'. Use comma-separated ports like 80,443,8080/tcp."
            done
        fi
    fi

    # 4. Network options
    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        while true; do
            val="$(_whiptail --inputbox \
                "Custom DNS servers (optional, comma-separated, e.g. 1.1.1.1,8.8.8.8).\nLeave empty to keep provider DNS:" \
                12 "$TUI_WIDTH" "$OPT_DNS_SERVERS")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | xargs)"
            if validate_dns_list "$val"; then
                OPT_DNS_SERVERS="$val"
                break
            fi
            _tui_msgbox "Invalid DNS IP list: '${val}'. Enter valid IPv4/IPv6 addresses separated by commas."
        done
    fi

    if _ui_existing_user_needs_consent; then
        _whiptail --defaultno --yesno "Account $OPT_CREATE_USER exists. Allow changes including passwordless sudo (security) or Docker access (docker)?" 12 "$TUI_WIDTH" || _tui_cancel_abort
        OPT_ALLOW_EXISTING_USER=1
    fi

    # 5. Final confirmation summary
    local summary
    summary="$(format_plan_summary)"
    if ! _whiptail --yesno "${summary}\n\nProceed with initialization?" 22 "$TUI_WIDTH"; then
        _tui_cancel_abort
    fi
}

# --- Pure-text fallback wizard (if whiptail is unavailable) ---
_prompt_line() {
    local prompt="$1"
    local default="$2"
    local reply=""
    if [[ -n "$default" ]]; then
        printf '%s [%s]: ' "$prompt" "$default" >/dev/tty
    else
        printf '%s: ' "$prompt" >/dev/tty
    fi
    IFS= read -r reply </dev/tty || _tui_cancel_abort
    if [[ -z "$reply" ]]; then
        printf '%s\n' "$default"
    else
        printf '%s\n' "$reply"
    fi
}

_prompt_yn() {
    local prompt="$1"
    local default="$2" # y or n
    local hint="y/N"
    [[ "$default" == "y" ]] && hint="Y/n"
    local reply=""
    printf '%s (%s): ' "$prompt" "$hint" >/dev/tty
    IFS= read -r reply </dev/tty || _tui_cancel_abort
    reply="$(printf '%s' "$reply" | tr '[:upper:]' '[:lower:]')"
    [[ -z "$reply" ]] && reply="$default"
    [[ "$reply" == "y" || "$reply" == "yes" ]]
}

run_text_wizard() {
    log_warn "whiptail not available; falling back to text interactive mode."
    printf '\n=== %s (%s) ===\n' "$TUI_TITLE" "$OS_PRETTY_NAME" >/dev/tty

    _prompt_yn "Run [1] System base (APT, UTC timezone, hostname, Swap)?" "$( [[ "$MOD_SYSTEM" -eq 1 ]] && echo y || echo n )" && MOD_SYSTEM=1 || MOD_SYSTEM=0
    _prompt_yn "Run [2] Security (SSH port/keys, sudo user, UFW, Fail2ban)?" "$( [[ "$MOD_SECURITY" -eq 1 ]] && echo y || echo n )" && MOD_SECURITY=1 || MOD_SECURITY=0
    _prompt_yn "Run [3] Network tuning (BBR + fq, sysctl TCP, optional DNS)?" "$( [[ "$MOD_NETWORK" -eq 1 ]] && echo y || echo n )" && MOD_NETWORK=1 || MOD_NETWORK=0
    _prompt_yn "Run [4] Common tools & lightweight Bash/vim/tmux?" "$( [[ "$MOD_TOOLS" -eq 1 ]] && echo y || echo n )" && MOD_TOOLS=1 || MOD_TOOLS=0
    _prompt_yn "Run [5] Docker Engine + Compose v2?" "$( [[ "$MOD_DOCKER" -eq 1 ]] && echo y || echo n )" && MOD_DOCKER=1 || MOD_DOCKER=0

    if [[ "$MOD_SYSTEM" -eq 1 ]]; then
        local tz
        while true; do
            tz="$(_prompt_line "Timezone" "$OPT_TIMEZONE")"
            validate_timezone "$tz" && { OPT_TIMEZONE="$tz"; break; }
            printf 'Invalid timezone: %s\n' "$tz" >/dev/tty
        done
        OPT_HOSTNAME="$(_prompt_line "Hostname (empty = keep current)" "$OPT_HOSTNAME")"
        local sw
        while true; do
            sw="$(_prompt_line "Swap (auto | off | 1G | 2G | 2048)" "$OPT_SWAP_MODE")"
            if sw="$(normalize_swap_spec "$sw")"; then
                OPT_SWAP_MODE="$sw"
                break
            fi
            printf 'Invalid swap value.\n' >/dev/tty
        done
    fi

    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        local port
        while true; do
            port="$(_prompt_line "SSH port (auto-allowed in UFW & Fail2ban)" "$OPT_SSH_PORT")"
            validate_port "$port" && { OPT_SSH_PORT="$port"; break; }
            printf 'Invalid port: %s\n' "$port" >/dev/tty
        done
        while true; do
            local usr
            while true; do
                usr="$(_prompt_line "Create non-root sudo user (empty = skip)" "$OPT_CREATE_USER")"
                if [[ -z "$usr" ]] || validate_username "$usr"; then
                    OPT_CREATE_USER="$usr"
                    break
                fi
                printf 'Invalid username: %s\n' "$usr" >/dev/tty
            done
            OPT_SSH_KEYS="$(_prompt_line "SSH public key (type - to skip)" "$OPT_SSH_KEYS")"
            [[ "$OPT_SSH_KEYS" == - ]] && OPT_SSH_KEYS=""
            if [[ -n "$OPT_SSH_KEYS" ]]; then
                _prompt_yn "Install the public key for root?" "$( [[ "$OPT_INSTALL_ROOT_KEY" -eq 1 ]] && echo y || echo n )" && OPT_INSTALL_ROOT_KEY=1 || OPT_INSTALL_ROOT_KEY=0
            else
                OPT_INSTALL_ROOT_KEY=0
            fi
            _prompt_yn "Disable SSH passwords (test the supplied key first)?" "$( [[ "$OPT_DISABLE_PASSWORD_AUTH" -eq 1 ]] && echo y || echo n )" && OPT_DISABLE_PASSWORD_AUTH=1 || OPT_DISABLE_PASSWORD_AUTH=0
            _prompt_yn "Completely disable root SSH login?" "$( [[ "$OPT_DISABLE_ROOT_SSH" -eq 1 ]] && echo y || echo n )" && OPT_DISABLE_ROOT_SSH=1 || OPT_DISABLE_ROOT_SSH=0
            if validate_ssh_options; then break; fi
            printf '%s\n' "$SSH_OPTION_ERROR" >/dev/tty
        done
        if ! is_dry_run; then _ssh_check_session; fi
        _prompt_yn "Enable UFW firewall?" "$( [[ "$OPT_ENABLE_UFW" -eq 1 ]] && echo y || echo n )" && OPT_ENABLE_UFW=1 || OPT_ENABLE_UFW=0
        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            _sec_ufw_defaults "$(_sec_ufw_state)"
            local ports
            while true; do
                ports="$(_prompt_line "Extra UFW ports open to all (type - for none)" "$OPT_UFW_PORTS")"
                [[ "$ports" == - ]] && ports=""
                validate_ufw_ports_list "$ports" && { _ui_set_ufw_ports "$ports"; break; }
                printf 'Invalid port list.\n' >/dev/tty
            done
        fi
        _prompt_yn "Install & enable Fail2ban?" "$( [[ "$OPT_ENABLE_FAIL2BAN" -eq 1 ]] && echo y || echo n )" && OPT_ENABLE_FAIL2BAN=1 || OPT_ENABLE_FAIL2BAN=0
    fi

    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        local dns
        while true; do
            dns="$(_prompt_line "Custom DNS servers (comma-separated, empty = keep default)" "$OPT_DNS_SERVERS")"
            validate_dns_list "$dns" && { OPT_DNS_SERVERS="$dns"; break; }
            printf 'Invalid DNS IP list.\n' >/dev/tty
        done
    fi

    if _ui_existing_user_needs_consent; then
        _prompt_yn "Modify existing $OPT_CREATE_USER including passwordless sudo (security) or Docker access (docker)?" n || _tui_cancel_abort
        OPT_ALLOW_EXISTING_USER=1
    fi
    printf '\n%s\n\n' "$(format_plan_summary)" >/dev/tty
    _prompt_yn "Proceed with initialization?" "y" || _tui_cancel_abort
}

_ui_set_ufw_ports() {
    # Accepting a suggested default must not count as an explicit request
    # to open web ports if UFW becomes active before the actual change.
    if [[ -z "$1" || "$1" != "$OPT_UFW_PORTS" ]]; then UFW_PORTS_EXPLICIT=1; fi
    OPT_UFW_PORTS="$1"
}

_ui_existing_user_needs_consent() {
    [[ -n "$OPT_CREATE_USER" && "$OPT_ALLOW_EXISTING_USER" != 1 ]] && validate_username "$OPT_CREATE_USER" && id "$OPT_CREATE_USER" >/dev/null 2>&1
}

run_interactive_ui() {
    if ! has_tty; then
        die "No TTY available for interactive mode. Re-run with --yes / -y for non-interactive execution."
    fi
    if ensure_whiptail_if_possible; then
        run_whiptail_wizard
    else
        run_text_wizard
    fi
}

format_plan_summary() {
    local mods=()
    [[ "$MOD_SYSTEM" -eq 1 ]] && mods+=("system")
    [[ "$MOD_SECURITY" -eq 1 ]] && mods+=("security")
    [[ "$MOD_NETWORK" -eq 1 ]] && mods+=("network")
    [[ "$MOD_TOOLS" -eq 1 ]] && mods+=("tools")
    [[ "$MOD_DOCKER" -eq 1 ]] && mods+=("docker")

    local out=""
    out+="Execution Plan (${OS_PRETTY_NAME}):"
    [[ "${VPS_INIT_DRY_RUN:-0}" -eq 1 ]] && out+="\n  Mode      : DRY-RUN (no system changes)"
    out+="\n  Modules   : ${mods[*]:-none}"
    if [[ "$MOD_SYSTEM" -eq 1 ]]; then
        out+="\n  System    : TZ=${OPT_TIMEZONE}, Hostname=${OPT_HOSTNAME:-<keep>}, Swap=${OPT_SWAP_MODE}"
    fi
    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        local ufw_desc="off"
        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            ufw_desc="ON (SSH:${OPT_SSH_PORT}/tcp${OPT_UFW_PORTS:+, ${OPT_UFW_PORTS}})"
        fi
        local f2b_desc="off"
        [[ "$OPT_ENABLE_FAIL2BAN" -eq 1 ]] && f2b_desc="ON (SSH:${OPT_SSH_PORT})"
        out+="\n  SSH       : Port=${OPT_SSH_PORT}, User=${OPT_CREATE_USER:-<none>}, Key=$( [[ -n "$OPT_SSH_KEYS" ]] && echo provided || echo existing )"
        out+="\n  Auth      : DisablePass=$OPT_DISABLE_PASSWORD_AUTH, DisableRoot=$OPT_DISABLE_ROOT_SSH, RootKey=$OPT_INSTALL_ROOT_KEY"
        out+="\n  Access    : FinalizePort=$OPT_FINALIZE_SSH_PORT, ExistingUser=$OPT_ALLOW_EXISTING_USER"
        out+="\n  Firewall  : UFW=${ufw_desc}, Fail2ban=${f2b_desc}"
    fi
    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        out+="\n  Network   : BBR=$( [[ "$OPT_ENABLE_BBR" -eq 1 ]] && echo ON || echo off ), DNS=${OPT_DNS_SERVERS:-<keep>}"
    fi
    if [[ "$MOD_TOOLS" -eq 1 ]]; then
        out+="\n  Tools     : Core CLI + lightweight Bash/vim/tmux (no Zsh)"
    fi
    if [[ "$MOD_DOCKER" -eq 1 ]]; then
        out+="\n  Docker    : Docker CE + Compose v2 (log max ${OPT_DOCKER_LOG_MAX_SIZE} x ${OPT_DOCKER_LOG_MAX_FILE})"
    fi
    printf '%b' "$out"
}

# ============================================================================
# BUNDLED: src/modules/01_system.sh
# ============================================================================
# Module 01: System base (APT upgrade, UTC timezone, hostname, automatic Swap)

_system_apt_upgrade() {
    if [[ "${OPT_APT_UPGRADE:-1}" -ne 1 ]]; then
        log_info "Skipping APT upgrade (--no-apt-upgrade)."
        return 0
    fi
    apt_update_once
    log_info "Upgrading installed packages (non-interactive)..."
    if is_dry_run; then
        log_info "[dry-run] apt-get upgrade -y"
        return 0
    fi
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold"
    log_ok "System packages upgraded."
}

_system_set_timezone() {
    local tz="${OPT_TIMEZONE:-UTC}"
    validate_timezone "$tz" || die "Invalid timezone: ${tz}"

    local current_tz=""
    if command -v timedatectl >/dev/null 2>&1 && has_systemd; then
        current_tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    elif [[ -f /etc/timezone ]]; then
        current_tz="$(tr -d '[:space:]' < /etc/timezone)"
    fi

    if [[ "$current_tz" == "$tz" ]]; then
        log_info "Timezone already set to ${tz}."
        add_summary "Timezone : ${tz} (unchanged)"
        return 0
    fi

    log_info "Setting timezone to ${tz}..."
    if is_dry_run; then
        log_info "[dry-run] Set timezone to ${tz}"
        add_summary "Timezone : ${tz} (dry-run)"
        return 0
    fi

    if command -v timedatectl >/dev/null 2>&1 && has_systemd; then
        timedatectl set-timezone "$tz"
    else
        ln -snf "/usr/share/zoneinfo/${tz}" /etc/localtime
        printf '%s\n' "$tz" > /etc/timezone
    fi
    log_ok "Timezone set to ${tz}."
    add_summary "Timezone : ${tz}"
}

_system_set_hostname() {
    local target_hn="${OPT_HOSTNAME:-}"
    if [[ -z "$target_hn" ]]; then
        local cur_hn
        cur_hn="$(hostname 2>/dev/null || printf 'unknown')"
        log_info "Keeping current hostname (${cur_hn})."
        return 0
    fi

    validate_hostname "$target_hn" || die "Invalid hostname: ${target_hn}"

    local current_hn
    current_hn="$(hostname 2>/dev/null || true)"
    if [[ "$current_hn" != "$target_hn" ]]; then
        log_info "Setting hostname to ${target_hn}..."
        if is_dry_run; then
            log_info "[dry-run] hostnamectl set-hostname ${target_hn}"
        elif command -v hostnamectl >/dev/null 2>&1 && has_systemd; then
            hostnamectl set-hostname "$target_hn"
        else
            backup_file /etc/hostname
            printf '%s\n' "$target_hn" > /etc/hostname
            hostname "$target_hn"
        fi
        log_ok "Hostname set to ${target_hn}."
    else
        log_info "Hostname already set to ${target_hn}."
    fi

    # Keep /etc/hosts in sync to avoid `sudo: unable to resolve host`
    if is_dry_run; then
        log_info "[dry-run] Ensure '127.0.1.1 ${target_hn}' in /etc/hosts"
    else
        if [[ ! -f /etc/hosts ]]; then
            printf '127.0.0.1 localhost\n127.0.1.1 %s\n' "$target_hn" > /etc/hosts
        elif grep -Eq '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
            if ! grep -Eq "^127\.0\.1\.1[[:space:]]+${target_hn}([[:space:]]|\$)" /etc/hosts; then
                backup_file /etc/hosts
                sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 ${target_hn}/" /etc/hosts
                log_ok "Updated 127.0.1.1 entry in /etc/hosts."
            fi
        else
            backup_file /etc/hosts
            printf '127.0.1.1 %s\n' "$target_hn" >> /etc/hosts
            log_ok "Added 127.0.1.1 ${target_hn} to /etc/hosts."
        fi
    fi
    add_summary "Hostname : ${target_hn}"
}

_system_calc_auto_swap_mb() {
    local ram_kb ram_mb target_mb avail_mb max_safe_mb
    ram_kb="$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null || echo 1048576)"
    ram_mb=$(( ram_kb / 1024 ))

    if (( ram_mb <= 2048 )); then
        target_mb=2048
    elif (( ram_mb <= 4096 )); then
        target_mb=4096
    else
        target_mb=2048
    fi

    # Safety cap: never consume more than 25% of free space on /
    avail_mb="$(df -Pm / 2>/dev/null | awk 'NR==2 { print $4 }')"
    if [[ "$avail_mb" =~ ^[0-9]+$ ]]; then
        max_safe_mb=$(( avail_mb / 4 ))
        if (( max_safe_mb < 512 )); then
            printf '0\n'
            return 0
        fi
        if (( target_mb > max_safe_mb )); then
            target_mb="$max_safe_mb"
        fi
    fi

    printf '%s\n' "$target_mb"
}

_system_create_swapfile() {
    local fstype="$1" size_mb="$2" file="$3"
    # btrfs-progs creates a preallocated NOCOW file and formats it as swap.
    if [[ "$fstype" == btrfs ]]; then
        if ! command -v btrfs >/dev/null || ! btrfs filesystem mkswapfile --size "${size_mb}M" "$file"; then
            log_warn "Btrfs swap requires a supported filesystem and 'btrfs filesystem mkswapfile'."
            return 1
        fi
        return 0
    fi
    if ! command -v fallocate >/dev/null || ! fallocate -l "${size_mb}M" "$file" 2>/dev/null; then
        dd if=/dev/zero of="$file" bs=1M count="$size_mb" status=none || return 1
    fi
    chmod 0600 "$file" && mkswap "$file" >/dev/null
}

_system_setup_swap() {
    local mode="${OPT_SWAP_MODE:-auto}"
    if [[ "$mode" == "off" ]]; then
        log_info "Swap setup disabled (--swap off)."
        add_summary "Swap     : skipped (off)"
        return 0
    fi

    # Idempotency: if swap is already active (partition, zram, or swapfile), keep it
    if swapon --show --noheadings 2>/dev/null | grep -q .; then
        local existing
        existing="$(swapon --show --noheadings --bytes 2>/dev/null | awk '{sum+=$3} END {printf "%dMB", sum/1048576}')"
        log_info "Swap already active (${existing}); skipping creation."
        add_summary "Swap     : already active (${existing})"
        return 0
    fi

    if [[ -L /swapfile || ( -e /swapfile && ! -f /swapfile ) ]]; then
        log_warn "Refusing to touch a non-regular /swapfile."
        return 0
    fi
    if [[ -f /swapfile ]]; then
        log_info "/swapfile already exists; activating if needed."
        if ! is_dry_run; then
            chmod 0600 /swapfile
            if ! swapon /swapfile; then
                log_warn "Existing /swapfile could not be activated. Preserved it unchanged."
                add_summary "Swap     : existing file inactive"
                return 0
            fi
        fi
        add_summary "Swap     : existing /swapfile"
        return 0
    fi

    local size_mb
    if [[ "$mode" == "auto" ]]; then
        size_mb="$(_system_calc_auto_swap_mb)"
        if (( size_mb <= 0 )); then
            log_warn "Insufficient free disk space on / for swapfile; skipping."
            add_summary "Swap     : skipped (low disk space)"
            return 0
        fi
    else
        size_mb="$mode"
    fi

    log_info "Creating ${size_mb}MB swapfile at /swapfile..."
    if is_dry_run; then
        log_info "[dry-run] Create ${size_mb}MB /swapfile, mkswap, swapon, add to /etc/fstab"
        add_summary "Swap     : ${size_mb}MB /swapfile (dry-run)"
        return 0
    fi

    local fstype
    fstype="$(stat -f -c %T / 2>/dev/null || echo unknown)"
    if ! _system_create_swapfile "$fstype" "$size_mb" /swapfile; then
        rm -f /swapfile
        log_warn "Unable to create a usable swapfile. Skipping swap."
        add_summary "Swap     : unsupported in this environment"
        return 0
    fi

    chmod 0600 /swapfile
    if ! swapon /swapfile 2>/dev/null; then
        rm -f /swapfile
        log_warn "swapon failed (container/VZ kernel may forbid swap); removed /swapfile."
        add_summary "Swap     : unsupported in this environment"
        return 0
    fi

    if ! grep -Eq '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
        backup_file /etc/fstab
        printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
    fi

    log_ok "Enabled ${size_mb}MB swapfile at /swapfile."
    add_summary "Swap     : ${size_mb}MB /swapfile"
}

run_module_system() {
    log_step "Module 1/5: System Base"
    _system_apt_upgrade
    _system_set_timezone
    _system_set_hostname
    _system_setup_swap
}

# ============================================================================
# BUNDLED: src/modules/02_security.sh
# ============================================================================
# Module 02: Security hardening
# - Optional non-root sudo user (passwordless sudo validated via visudo)
# - SSH public key import (manual paste / CLI / env) with deduplication
# - Anti-lockout SSH hardening (00-vps-init.conf + Ubuntu ssh.socket support + sshd -t rollback)
# - UFW firewall with optional extra ports (80,443 only on initial enable)
# - Fail2ban enabled by default (synced with chosen SSH port, systemd backend on Debian 12+/Ubuntu 24.04)

_sec_get_home_dir() {
    local user="$1"
    if [[ "$user" == "root" ]]; then
        printf '/root\n'
        return 0
    fi
    local home=""
    home="$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)"
    if [[ -n "$home" ]]; then
        printf '%s\n' "$home"
    else
        printf '/home/%s\n' "$user"
    fi
}

_sec_check_existing_user() {
    local user="$1" uid shell
    [[ "$OPT_ALLOW_EXISTING_USER" == 1 ]] \
        || die "User '$user' already exists. Confirm the account before using --allow-existing-user (NOPASSWD sudo with security)."
    uid="$(id -u "$user")"
    shell="$(getent passwd "$user" | cut -d: -f7)"
    [[ "$uid" -ge 1000 && "$uid" -ne 65534 && -x "$shell" && "$shell" != */nologin && "$shell" != */false ]] \
        || die "Refusing to grant privileges to a system or non-login account: $user"
}

_sec_key_present() {
    local file="$1" key="$2" kind blob
    read -r kind blob _ <<< "$key"
    awk -v kind="$kind" -v blob="$blob" '
        $1 == kind && $2 == blob { found=1 }
        END { exit !found }
    ' "$file"
}

_sec_user_has_valid_key() {
    local file line
    file="$(_sec_get_home_dir "$1")/.ssh/authorized_keys"
    [[ -r "$file" && ! -L "$file" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        if validate_ssh_pubkey_line "$line" && _sec_key_present "$file" "$line"; then
            return 0
        fi
    done <<< "$OPT_SSH_KEYS"
    return 1
}

_sec_create_sudo_user() {
    local user="${OPT_CREATE_USER:-}"
    [[ -z "$user" ]] && return 0

    validate_username "$user" || die "Invalid username: ${user}"
    apt_install sudo

    if id "$user" >/dev/null 2>&1; then
        _sec_check_existing_user "$user"
        log_info "User '${user}' already exists; ensuring sudo group membership."
    else
        log_info "Creating user '${user}'..."
        run_cmd useradd -m -s /bin/bash "$user"
        log_ok "Created user '${user}'."
    fi

    run_cmd usermod -aG sudo "$user"

    local sudoers_file="/etc/sudoers.d/90-vps-init-${user}"
    local sudoers_content="${user} ALL=(ALL) NOPASSWD:ALL"

    if is_dry_run; then
        log_info "[dry-run] Write ${sudoers_file} and validate with visudo -cf"
    else
        local tmp
        tmp="$(mktemp)"
        printf '%s\n' "$sudoers_content" > "$tmp"
        chmod 0440 "$tmp"
        if ! visudo -cf "$tmp" >/dev/null 2>&1; then
            rm -f "$tmp"
            die "visudo validation failed for ${sudoers_file}."
        fi
        if [[ ! -f "$sudoers_file" ]] || ! cmp -s "$tmp" "$sudoers_file"; then
            backup_file "$sudoers_file"
            mv "$tmp" "$sudoers_file"
            chmod 0440 "$sudoers_file"
            log_ok "Configured passwordless sudo for '${user}'."
        else
            rm -f "$tmp"
            chmod 0440 "$sudoers_file"
            log_info "Sudoers entry for '${user}' already up to date."
        fi
    fi

    add_summary "SudoUser : ${user} (NOPASSWD sudo)"
}

_sec_install_keys_for_user() {
    local user="$1"
    local keys_raw="$2"
    [[ -z "$keys_raw" ]] && return 0

    local home
    home="$(_sec_get_home_dir "$user")"
    local ssh_dir="${home}/.ssh"
    local auth_file="${ssh_dir}/authorized_keys"

    if is_dry_run; then
        log_info "[dry-run] Install SSH public key(s) into ${auth_file}"
        return 0
    fi

    [[ -d "$home" && ! -L "$home" && ! -L "$ssh_dir" && ! -L "$auth_file" && ( ! -e "$auth_file" || -f "$auth_file" ) ]] \
        || die "Unsafe or missing home/SSH path for '$user'."
    mkdir -p "$ssh_dir"
    chmod 0700 "$ssh_dir"
    touch "$auth_file"
    chmod 0600 "$auth_file"

    local added=0
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        validate_ssh_pubkey_line "$line" || die "Invalid SSH key for '$user'."
        if ! _sec_key_present "$auth_file" "$line"; then
            # Never add an unrestricted duplicate of a key with options.
            local kind blob
            read -r kind blob _ <<< "$line"
            if grep -Fq -- "$blob" "$auth_file"; then
                die "This key already occurs in a restricted or commented entry for '$user'. Review it manually."
            fi
            backup_file "$auth_file"
            if [[ -s "$auth_file" && -n "$(tail -c 1 "$auth_file")" ]]; then
                printf '\n' >> "$auth_file"
            fi
            printf '%s\n' "$line" >> "$auth_file"
            _sec_key_present "$auth_file" "$line" || die "Could not verify the installed key for '$user'."
            added=$(( added + 1 ))
        fi
    done <<< "$keys_raw"

    chown "${user}:" "$ssh_dir" "$auth_file"
    chmod 0700 "$ssh_dir"
    chmod 0600 "$auth_file"

    if (( added > 0 )); then
        log_ok "Added ${added} SSH public key(s) for '${user}'."
    else
        log_info "SSH public key(s) already present for '${user}'."
    fi
}

_sec_configure_ssh_keys() {
    [[ -z "${OPT_SSH_KEYS:-}" ]] && return 0

    if [[ -n "${OPT_CREATE_USER:-}" ]]; then
        _sec_install_keys_for_user "$OPT_CREATE_USER" "$OPT_SSH_KEYS"
    fi

    if [[ "$OPT_INSTALL_ROOT_KEY" == 1 ]]; then
        _sec_install_keys_for_user "root" "$OPT_SSH_KEYS"
    fi
}

UFW_WAS_ACTIVE=0
UFW_CHANGED=0
UFW_ENABLE_ATTEMPTED=0
UFW_ADDED=""
UFW_FILES=(/etc/ufw/user.rules /etc/ufw/user6.rules /etc/ufw/ufw.conf /etc/default/ufw)

_sec_ufw_state() {
    local status
    if ! command -v ufw >/dev/null 2>&1; then
        printf 'inactive\n'
        return
    fi
    status="$(LC_ALL=C ufw status 2>/dev/null)" || status=""
    case "$status" in
        'Status: active'*) printf 'active\n' ;;
        'Status: inactive'*) printf 'inactive\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

_sec_ufw_defaults() {
    [[ "$UFW_PORTS_EXPLICIT" == 0 ]] || return 0
    OPT_UFW_PORTS=""
    if [[ "$1" == inactive && "$OPT_FINALIZE_SSH_PORT" != 1 ]]; then
        OPT_UFW_PORTS="80,443"
    fi
}

_sec_begin_network_change() {
    local files=("$SSH_MAIN" "$SSH_DROPIN") status
    if [[ "$SSH_SOCKET" == 1 && "$SSH_PORT_CHANGE" == 1 ]]; then
        files+=("$SSH_SOCKET_FILE")
    fi
    if [[ "$OPT_ENABLE_UFW" == 1 ]]; then
        apt_install ufw
        files+=("${UFW_FILES[@]}")
        status="$(_sec_ufw_state)"
        case "$status" in
            active) UFW_WAS_ACTIVE=1 ;;
            inactive) UFW_WAS_ACTIVE=0 ;;
            *)
                is_dry_run || die "Cannot determine UFW state."
                log_warn "Cannot read UFW state in dry-run. Assuming active and preserving existing rules."
                UFW_WAS_ACTIVE=1 ;;
        esac
        _sec_ufw_defaults "$status"
        if ! is_dry_run; then
            UFW_ADDED="$(LC_ALL=C ufw show added)"
        fi
    fi
    if ! is_dry_run; then
        begin_config_change _ssh_recover "${files[@]}"
    fi
}

_sec_open_ssh_ports() {
    [[ "$OPT_ENABLE_UFW" == 1 ]] || return 0
    local port
    UFW_CHANGED=1
    for port in $SSH_PORTS; do
        # An active firewall may intentionally restrict the existing SSH port.
        # Do not silently broaden that rule to all sources.
        if [[ "$UFW_WAS_ACTIVE" == 1 && " $SSH_OLD_PORTS " == *" $port "* ]]; then
            log_info "Keeping existing UFW access policy for SSH $port/tcp."
        elif ! grep -Eq "^ufw (allow|limit) $port(/tcp)?( |$)" <<< "$UFW_ADDED"; then
            run_cmd ufw allow "$port/tcp" comment vps-init-ssh
        fi
    done
}

_sec_finish_ufw() {
    if [[ "$OPT_ENABLE_UFW" != 1 ]]; then
        add_summary "UFW      : unchanged (--no-ufw)"
        return 0
    fi
    local port item spec
    local allowed="" items=()
    for port in $SSH_PORTS; do allowed+="${allowed:+ }$port/tcp"; done
    if [[ "$UFW_WAS_ACTIVE" == 0 ]]; then
        run_cmd ufw default deny incoming
        run_cmd ufw default allow outgoing
    fi
    if [[ -n "$OPT_UFW_PORTS" ]]; then
        IFS=',' read -r -a items <<< "$OPT_UFW_PORTS"
        for item in "${items[@]}"; do
            spec="$(printf '%s' "$item" | xargs)"
            [[ -n "$spec" ]] || continue
            if [[ "$spec" == *[!0-9]* ]]; then
                validate_ufw_port_spec "$spec" || die "Invalid UFW port: $spec"
            else
                spec+="/tcp"
            fi
            [[ " $allowed " != *" $spec "* ]] || continue
            run_cmd ufw allow "$spec" comment vps-init
            allowed+=" $spec"
        done
    fi
    if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]]; then
        for port in $SSH_OLD_PORTS; do
            [[ " $allowed " != *" $port/tcp "* ]] || continue
            if grep -Eq "^ufw allow $port/tcp comment '?vps-init-ssh'?$" <<< "$UFW_ADDED"; then
                run_cmd ufw --force delete allow "$port/tcp"
            else
                log_warn "Check existing firewall rules for old port $port. Unmanaged rules are preserved."
            fi
        done
    fi
    if [[ "$UFW_WAS_ACTIVE" == 0 ]]; then
        UFW_ENABLE_ATTEMPTED=1
        run_cmd ufw --force enable
    fi
    if ! is_dry_run; then
        LC_ALL=C ufw status | grep -Fx 'Status: active' >/dev/null || die "UFW did not become active."
    fi
    add_summary "UFW      : enabled (SSH and extra ports: $allowed)"
}

_sec_configure_fail2ban() {
    if [[ "${OPT_ENABLE_FAIL2BAN:-1}" -ne 1 ]]; then
        log_info "Fail2ban disabled (--no-fail2ban)."
        add_summary "Fail2ban : unchanged (--no-fail2ban)"
        return 0
    fi

    apt_install fail2ban
    if has_systemd; then
        # Required on Debian 12+ / Ubuntu 24.04 where /var/log/auth.log is absent by default
        apt_install python3-systemd || log_warn "Could not install python3-systemd; Fail2ban will fall back if needed."
    fi

    local ssh_port="${SSH_PORTS// /,}"
    local backend="auto"
    if has_systemd; then
        if is_dry_run || python3 -c "import systemd.journal" >/dev/null 2>&1; then
            backend="systemd"
        fi
    fi

    local jail_file="/etc/fail2ban/jail.d/99-vps-init.local"
    local jail_content
    jail_content="# Managed by vps-init (${VPS_INIT_VERSION})
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
backend = ${backend}

[sshd]
enabled = true
port = ${ssh_port}"

    write_managed_file "$jail_file" 0644 "$jail_content"

    if has_systemd; then
        run_cmd systemctl enable fail2ban
        run_cmd systemctl restart fail2ban
    elif command -v service >/dev/null 2>&1; then
        run_cmd service fail2ban restart || true
    fi

    log_ok "Fail2ban enabled (sshd port=${ssh_port}, backend=${backend})."
    add_summary "Fail2ban : enabled (sshd port ${ssh_port}, backend=${backend})"
}

run_module_security() {
    log_step "Module 2/5: Security Hardening"
    _ssh_prepare
    _sec_create_sudo_user
    _sec_configure_ssh_keys
    _sec_begin_network_change
    _sec_open_ssh_ports
    _ssh_apply
    _sec_finish_ufw
    if ! is_dry_run; then commit_config_change; fi
    _sec_configure_fail2ban
}

# ============================================================================
# BUNDLED: src/modules/03_network.sh
# ============================================================================
# Module 03: Network tuning (BBR + fq, conservative TCP sysctl, optional DNS)

_net_configure_sysctl_bbr() {
    if [[ "${OPT_ENABLE_BBR:-1}" -ne 1 ]]; then
        log_info "BBR / sysctl tuning disabled (--no-bbr)."
        add_summary "Network  : sysctl tuning skipped"
        return 0
    fi

    local bbr_available=0
    if is_dry_run; then
        bbr_available=1
    else
        modprobe tcp_bbr 2>/dev/null || true
        if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
            bbr_available=1
        fi
    fi

    local bbr_lines=""
    if [[ "$bbr_available" -eq 1 ]]; then
        bbr_lines="net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr"
    else
        log_warn "Kernel does not report BBR support; applying TCP tuning without BBR."
        bbr_lines="# BBR not supported by current kernel"
    fi

    local sysctl_file="/etc/sysctl.d/99-vps-init.conf"
    local sysctl_content
    sysctl_content="# Managed by vps-init (${VPS_INIT_VERSION})
# Congestion control
${bbr_lines}

# Socket & TCP tuning (conservative VPS defaults)
net.core.somaxconn = 4096
net.core.netdev_max_backlog = 4096
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1"

    write_managed_file "$sysctl_file" 0644 "$sysctl_content"

    if is_dry_run; then
        log_info "[dry-run] sysctl --system"
        add_summary "Network  : BBR + fq + TCP sysctl (dry-run)"
        return 0
    fi

    if sysctl -p "$sysctl_file" >/dev/null 2>&1; then
        local active_cc
        active_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
        log_ok "Applied sysctl network tuning (congestion control: ${active_cc})."
        add_summary "Network  : congestion=${active_cc}, sysctl applied"
    else
        log_warn "Some sysctl parameters could not be applied (common in restricted containers)."
        add_summary "Network  : sysctl partially applied (restricted kernel)"
    fi
}

_net_configure_dns() {
    local dns_raw="${OPT_DNS_SERVERS:-}"
    [[ -z "$dns_raw" ]] && return 0

    validate_dns_list "$dns_raw" || die "Invalid DNS list: ${dns_raw}"

    local dns_ips=()
    local raw_items=()
    IFS=',' read -r -a raw_items <<< "$dns_raw"
    local item
    for item in "${raw_items[@]}"; do
        item="$(printf '%s' "$item" | xargs)"
        [[ -n "$item" ]] && dns_ips+=("$item")
    done
    [[ ${#dns_ips[@]} -eq 0 ]] && return 0

    if has_systemd && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        log_info "Configuring DNS via systemd-resolved (${dns_ips[*]})..."
        local conf_file="/etc/systemd/resolved.conf.d/99-vps-init.conf"
        local conf_content
        conf_content="# Managed by vps-init (${VPS_INIT_VERSION})
[Resolve]
DNS=${dns_ips[*]}"
        write_managed_file "$conf_file" 0644 "$conf_content"
        run_cmd systemctl restart systemd-resolved
        log_ok "Updated systemd-resolved DNS to: ${dns_ips[*]}"
        add_summary "DNS      : ${dns_ips[*]} (systemd-resolved)"
    else
        log_info "Configuring DNS via /etc/resolv.conf (${dns_ips[*]})..."
        local resolv_content="# Managed by vps-init (${VPS_INIT_VERSION})"
        local ip
        for ip in "${dns_ips[@]}"; do
            resolv_content+=$'\n'"nameserver ${ip}"
        done
        if [[ -L /etc/resolv.conf ]]; then
            log_warn "/etc/resolv.conf is a symlink ($(readlink -f /etc/resolv.conf)); skipping direct overwrite to avoid breaking network manager."
            add_summary "DNS      : skipped (symlinked /etc/resolv.conf)"
        else
            write_managed_file /etc/resolv.conf 0644 "$resolv_content"
            add_summary "DNS      : ${dns_ips[*]} (/etc/resolv.conf)"
        fi
    fi
}

run_module_network() {
    log_step "Module 3/5: Network Tuning"
    _net_configure_sysctl_bbr
    _net_configure_dns
}

# ============================================================================
# BUNDLED: src/modules/04_tools.sh
# ============================================================================
# Module 04: Common CLI tools & lightweight Bash / vim / tmux configuration (no Zsh)

_tools_install_packages() {
    if [[ "${OPT_INSTALL_TOOLS:-1}" -ne 1 ]]; then
        log_info "Skipping CLI tools installation."
        return 0
    fi

    local core_pkgs=(
        curl
        wget
        git
        vim
        tmux
        htop
        jq
        unzip
        rsync
        ca-certificates
        gnupg
        lsb-release
        net-tools
        dnsutils
    )
    apt_install "${core_pkgs[@]}"

    # Helpful extras (best-effort so minimal mirrors never fail the whole run)
    local extra_pkgs=(ncdu mtr-tiny)
    local pkg
    for pkg in "${extra_pkgs[@]}"; do
        apt_install "$pkg" || log_warn "Optional package '${pkg}' unavailable; skipped."
    done

    log_ok "Common CLI tools installed."
    add_summary "Tools    : curl, git, vim, tmux, htop, jq, rsync, dnsutils, ..."
}

_tools_apply_configs_for_home() {
    local user="$1"
    local home="$2"
    local owner="${user}:"

    local bash_block
    bash_block='export HISTSIZE=10000
export HISTFILESIZE=20000
export HISTCONTROL=ignoreboth:erasedups
export HISTTIMEFORMAT="%F %T "
shopt -s histappend checkwinsize 2>/dev/null || true

if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    PS1="\[\033[01;31m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]# "
else
    PS1="\[\033[01;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ "
fi

alias ll="ls -alFh --color=auto"
alias la="ls -A --color=auto"
alias l="ls -CF --color=auto"
alias grep="grep --color=auto"
alias gs="git status -sb"
alias dps="docker ps --format \"table {{.Names}}\t{{.Status}}\t{{.Ports}}\""
alias ports="ss -tulnp"'

    local vim_block
    vim_block='set nocompatible
syntax on
set number
set encoding=utf-8
set tabstop=4
set shiftwidth=4
set expandtab
set autoindent
set hlsearch
set incsearch
set ignorecase
set smartcase
set showcmd
set laststatus=2
set pastetoggle=<F2>'

    local tmux_block
    tmux_block='set -g mouse on
set -g default-terminal "screen-256color"
set -g history-limit 20000
set -g base-index 1
setw -g pane-base-index 1
set -g renumber-windows on
bind | split-window -h -c "#{pane_current_path}"
bind - split-window -v -c "#{pane_current_path}"
set -g status-bg colour235
set -g status-fg colour136
set -g status-right "%Y-%m-%d %H:%M %Z"'

    ensure_managed_block "${home}/.bashrc" "bash" "$bash_block" "$owner"
    ensure_managed_block "${home}/.vimrc" "vim" "$vim_block" "$owner" '"'
    ensure_managed_block "${home}/.tmux.conf" "tmux" "$tmux_block" "$owner"
}

_tools_configure_shell() {
    if [[ "${OPT_CONFIGURE_SHELL:-1}" -ne 1 ]]; then
        log_info "Skipping lightweight Bash/vim/tmux configuration (--no-shell-config)."
        return 0
    fi

    local targets=("root")
    if [[ -n "${OPT_CREATE_USER:-}" ]]; then
        if is_dry_run || id "$OPT_CREATE_USER" >/dev/null 2>&1; then
            targets+=("$OPT_CREATE_USER")
        fi
    fi

    local user home
    for user in "${targets[@]}"; do
        if [[ "$user" == "root" ]]; then
            home="/root"
        else
            home="$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || printf '/home/%s' "$user")"
        fi
        log_info "Applying lightweight Bash / vim / tmux config for '${user}' (${home})..."
        _tools_apply_configs_for_home "$user" "$home"
    done

    log_ok "Lightweight Bash / vim / tmux configuration applied (for: ${targets[*]})."
    add_summary "Shell    : lightweight Bash + vim + tmux (users: ${targets[*]})"
}

run_module_tools() {
    log_step "Module 4/5: Common CLI Tools & Lightweight Shell"
    _tools_install_packages
    _tools_configure_shell
}

# ============================================================================
# BUNDLED: src/modules/05_docker.sh
# ============================================================================
# Module 05: Docker Engine + Docker Compose v2 + daemon.json log rotation

_docker_install_engine() {
    if command -v docker >/dev/null 2>&1; then
        log_info "Docker is already installed ($(docker --version 2>/dev/null || echo present)); skipping engine install."
        # Ensure compose plugin is present if apt repo is configured
        if ! docker compose version >/dev/null 2>&1; then
            log_info "Installing docker-compose-plugin..."
            apt_install docker-compose-plugin || log_warn "Could not install docker-compose-plugin automatically."
        fi
        return 0
    fi

    local distro="$OS_ID"
    if [[ "$distro" != "debian" && "$distro" != "ubuntu" ]]; then
        distro="debian"
    fi

    local codename="${OS_CODENAME:-}"
    if [[ -z "$codename" ]] && command -v lsb_release >/dev/null 2>&1; then
        codename="$(lsb_release -cs 2>/dev/null || true)"
    fi
    [[ -n "$codename" ]] || die "Cannot determine OS codename for Docker repository."

    local arch
    arch="$(dpkg --print-architecture)"

    log_info "Adding official Docker APT repository (${distro} ${codename} ${arch})..."
    apt_install ca-certificates curl gnupg

    local keyring="/etc/apt/keyrings/docker.asc"
    local repo_file="/etc/apt/sources.list.d/docker.list"
    local repo_line="deb [arch=${arch} signed-by=${keyring}] https://download.docker.com/linux/${distro} ${codename} stable"

    if is_dry_run; then
        log_info "[dry-run] Fetch Docker GPG key -> ${keyring}"
        log_info "[dry-run] Write ${repo_file}: ${repo_line}"
        log_info "[dry-run] Install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin"
        return 0
    fi

    install -m 0755 -d /etc/apt/keyrings
    if [[ ! -f "$keyring" ]]; then
        curl -fsSL "https://download.docker.com/linux/${distro}/gpg" -o "$keyring"
        chmod a+r "$keyring"
    fi

    write_managed_file "$repo_file" 0644 "$repo_line"

    # Force APT update to load the newly added Docker repo
    APT_UPDATED=0
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    log_ok "Docker Engine and Compose v2 installed."
}

DOCKER_DAEMON_FILE=/etc/docker/daemon.json
DOCKER_WAS_ACTIVE=0
DOCKER_LOG_RESULT=""

_docker_recover() {
    if [[ "$DOCKER_WAS_ACTIVE" == 1 ]]; then
        systemctl restart docker && systemctl is-active --quiet docker
    fi
}

_docker_configure_daemon() {
    local max_size="$OPT_DOCKER_LOG_MAX_SIZE" max_file="$OPT_DOCKER_LOG_MAX_FILE"
    local daemon_file="$DOCKER_DAEMON_FILE" base_json='{}' driver merged_json tmp
    apt_install jq
    DOCKER_LOG_RESULT="logs ${max_size}x${max_file} for new containers"
    if is_dry_run; then
        log_info "[dry-run] Configure json-file log rotation if compatible ($max_size x $max_file)"
        return 0
    fi

    if [[ -s "$daemon_file" ]]; then
        base_json="$(jq -e -s 'if length == 1 and (.[0] | type == "object") then .[0] else error("Expected one JSON object") end' "$daemon_file")" \
            || die "Invalid $daemon_file. Existing file left untouched."
    fi
    driver="$(jq -r '.["log-driver"] // "json-file"' <<< "$base_json")"
    if [[ "$driver" != json-file ]]; then
        DOCKER_LOG_RESULT="preserved $driver logging"
        log_warn "Docker uses $driver. Keeping its existing driver and options."
        return 0
    fi
    merged_json="$(jq --arg ms "$max_size" --arg mf "$max_file" '
        .["log-driver"] = "json-file" |
        .["log-opts"] = ((.["log-opts"] // {}) + {"max-size": $ms, "max-file": $mf})
    ' <<< "$base_json")" || die "Invalid Docker logging options. File left untouched."
    if [[ -f "$daemon_file" ]] && jq -e --argjson wanted "$merged_json" '. == $wanted' "$daemon_file" >/dev/null; then
        log_info "Docker logging already configured."
        if has_systemd; then systemctl enable --now docker; fi
        return 0
    fi

    mkdir -p "$(dirname "$daemon_file")"
    tmp="$(mktemp "${daemon_file}.tmp.XXXXXXXX")"
    if [[ -f "$daemon_file" ]]; then
        cp -p "$daemon_file" "$tmp"
    fi
    printf '%s\n' "$merged_json" > "$tmp"
    if command -v dockerd >/dev/null && dockerd --help 2>&1 | grep -F -- '--validate' >/dev/null; then
        if ! dockerd --validate --config-file "$tmp"; then
            rm -f "$tmp"
            die "Docker rejected the candidate config. Existing file left untouched."
        fi
    fi

    DOCKER_WAS_ACTIVE=0
    if has_systemd && systemctl is-active --quiet docker; then DOCKER_WAS_ACTIVE=1; fi
    begin_config_change _docker_recover "$daemon_file"
    mv "$tmp" "$daemon_file"
    if has_systemd; then
        systemctl restart docker
        systemctl is-active --quiet docker || die "Docker did not become active."
        systemctl enable docker
    fi
    commit_config_change
    log_ok "Configured Docker log rotation for new containers ($max_size x $max_file)."
}

_docker_grant_user_access() {
    local user="${OPT_CREATE_USER:-}"
    [[ -z "$user" ]] && return 0

    if is_dry_run; then
        log_info "[dry-run] usermod -aG docker ${user}"
        return 0
    fi

    if id "$user" >/dev/null 2>&1 && getent group docker >/dev/null 2>&1; then
        usermod -aG docker "$user"
        log_ok "Added '${user}' to docker group."
    fi
}

run_module_docker() {
    log_step "Module 5/5: Docker Engine & Compose v2"
    _docker_install_engine
    _docker_configure_daemon
    _docker_grant_user_access

    if is_dry_run; then
        add_summary "Docker   : Engine + Compose v2 + log rotation ${OPT_DOCKER_LOG_MAX_SIZE}x${OPT_DOCKER_LOG_MAX_FILE} (dry-run)"
    else
        local ver compose_ver
        ver="$(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',' || echo installed)"
        compose_ver="$(docker compose version --short 2>/dev/null || echo unavailable)"
        add_summary "Docker   : ${ver} | Compose ${compose_ver} | $DOCKER_LOG_RESULT"
    fi
}


# --- Default configuration (all overridable via VPS_INIT_* env vars or CLI flags) ---
VPS_INIT_YES="${VPS_INIT_YES:-0}"
VPS_INIT_DRY_RUN="${VPS_INIT_DRY_RUN:-0}"
VPS_INIT_LOG_FILE="${VPS_INIT_LOG_FILE:-/var/log/vps-init.log}"
VPS_INIT_BACKUP_ROOT="${VPS_INIT_BACKUP_ROOT:-/var/backups/vps-init}"

MOD_SYSTEM="${VPS_INIT_MOD_SYSTEM:-1}"
MOD_SECURITY="${VPS_INIT_MOD_SECURITY:-1}"
MOD_NETWORK="${VPS_INIT_MOD_NETWORK:-1}"
MOD_TOOLS="${VPS_INIT_MOD_TOOLS:-1}"
MOD_DOCKER="${VPS_INIT_MOD_DOCKER:-1}"

OPT_APT_UPGRADE="${VPS_INIT_APT_UPGRADE:-1}"
OPT_TIMEZONE="${VPS_INIT_TIMEZONE:-UTC}"
OPT_HOSTNAME="${VPS_INIT_HOSTNAME:-}"
OPT_SWAP_MODE="${VPS_INIT_SWAP:-auto}"

OPT_CREATE_USER="${VPS_INIT_USER:-}"
OPT_ALLOW_EXISTING_USER="${VPS_INIT_ALLOW_EXISTING_USER:-0}"
OPT_SSH_PORT="${VPS_INIT_SSH_PORT:-}"
OPT_SSH_KEYS="${VPS_INIT_SSH_KEY:-}"
OPT_INSTALL_ROOT_KEY="${VPS_INIT_INSTALL_ROOT_KEY:-0}"
OPT_DISABLE_PASSWORD_AUTH="${VPS_INIT_DISABLE_PASSWORD_AUTH:-0}"
OPT_DISABLE_ROOT_SSH="${VPS_INIT_DISABLE_ROOT_SSH:-0}"
OPT_FINALIZE_SSH_PORT="${VPS_INIT_FINALIZE_SSH_PORT:-0}"
OPT_ENABLE_UFW="${VPS_INIT_ENABLE_UFW:-1}"
OPT_UFW_PORTS="${VPS_INIT_UFW_PORTS-}"
UFW_PORTS_EXPLICIT=0
if [[ -n "${VPS_INIT_UFW_PORTS+x}" ]]; then UFW_PORTS_EXPLICIT=1; fi
OPT_ENABLE_FAIL2BAN="${VPS_INIT_ENABLE_FAIL2BAN:-1}"

OPT_ENABLE_BBR="${VPS_INIT_ENABLE_BBR:-1}"
OPT_DNS_SERVERS="${VPS_INIT_DNS:-}"

OPT_INSTALL_TOOLS="${VPS_INIT_INSTALL_TOOLS:-1}"
OPT_CONFIGURE_SHELL="${VPS_INIT_CONFIGURE_SHELL:-1}"

OPT_DOCKER_LOG_MAX_SIZE="${VPS_INIT_DOCKER_LOG_MAX_SIZE:-20m}"
OPT_DOCKER_LOG_MAX_FILE="${VPS_INIT_DOCKER_LOG_MAX_FILE:-3}"

print_usage() {
    cat <<'EOF'
VPS Init - Modular Debian/Ubuntu VPS Initialization Script

Usage:
  Interactive (whiptail TUI):
    curl -fsSL https://<your-site>/init.sh | sudo bash

  Unattended (CLI flags / env vars):
    curl -fsSL https://<your-site>/init.sh | sudo bash -s -- [OPTIONS]

General Options:
  -y, --yes                  Non-interactive mode (use defaults/flags/env vars)
      --dry-run              Simulate all steps without modifying the system
      --log-file PATH        Log file path (default: /var/log/vps-init.log)
      --modules LIST         Run only listed modules: system,security,network,tools,docker
      --skip-system          Skip Module 1 (system base)
      --skip-security        Skip Module 2 (security hardening)
      --skip-network         Skip Module 3 (network tuning)
      --skip-tools           Skip Module 4 (CLI tools & shell config)
      --skip-docker          Skip Module 5 (Docker & Compose)
  -v, --version              Show version
  -h, --help                 Show this help message

Module 1 - System Base:
      --timezone TZ          System timezone (default: UTC)
      --hostname NAME        Set system hostname (default: keep current)
      --swap SPEC            Swap strategy: auto | off | 1G | 2G | <MB> (default: auto)
      --no-apt-upgrade       Skip apt-get upgrade

Module 2 - Security Hardening:
      --ssh-port PORT        Add SSH port and keep current ports during migration
      --finalize-ssh-port    Retire old managed listeners from the tested SSH port
      --user NAME            Create non-root user with passwordless sudo
      --allow-existing-user  Permit changes to an existing user, including NOPASSWD sudo
      --ssh-key KEY          Plain OpenSSH public key (repeatable, targets --user)
      --install-root-key     Explicitly install --ssh-key for root too
      --keep-password-auth   Preserve current authentication settings (default)
      --disable-password-auth  Disable password and keyboard-interactive with --ssh-key
      --disable-root-ssh     Set PermitRootLogin no (requires --user and --ssh-key)
      --ufw-ports LIST       Extra ports (80,443 on first enable only, empty for SSH only)
      --no-ufw               Disable UFW firewall setup
      --no-fail2ban          Disable Fail2ban installation & setup

  To retire a port or disable a login method, reconnect on the target port.
  When using sudo, run sudo --preserve-env=SSH_CONNECTION bash init.sh ...

Module 3 - Network Tuning:
      --no-bbr               Skip BBR & sysctl TCP tuning
      --dns LIST             Custom DNS IPs, comma-separated (e.g. 1.1.1.1,8.8.8.8)

Module 4 - Tools & Shell:
      --no-shell-config      Install tools without modifying .bashrc / .vimrc / .tmux.conf

Module 5 - Docker:
      --docker-log-size SZ   Docker json-file max-size (default: 20m)
      --docker-log-files N   Docker json-file max-file (default: 3)

Environment Variables:
  VPS_INIT_YES, VPS_INIT_DRY_RUN, VPS_INIT_TIMEZONE, VPS_INIT_HOSTNAME,
  VPS_INIT_SWAP, VPS_INIT_SSH_PORT, VPS_INIT_USER, VPS_INIT_SSH_KEY,
  VPS_INIT_UFW_PORTS, VPS_INIT_DNS, etc.
EOF
}

_apply_modules_csv() {
    local csv="$1"
    MOD_SYSTEM=0; MOD_SECURITY=0; MOD_NETWORK=0; MOD_TOOLS=0; MOD_DOCKER=0
    local items=()
    IFS=',' read -r -a items <<< "$csv"
    local item
    for item in "${items[@]}"; do
        item="$(printf '%s' "$item" | tr '[:upper:]' '[:lower:]' | xargs)"
        case "$item" in
            system)   MOD_SYSTEM=1 ;;
            security) MOD_SECURITY=1 ;;
            network)  MOD_NETWORK=1 ;;
            tools)    MOD_TOOLS=1 ;;
            docker)   MOD_DOCKER=1 ;;
            "")       ;;
            *)        die "Unknown module in --modules: '${item}'. Valid: system,security,network,tools,docker" ;;
        esac
    done
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes)
                VPS_INIT_YES=1
                shift
                ;;
            --dry-run)
                VPS_INIT_DRY_RUN=1
                shift
                ;;
            --log-file)
                [[ $# -ge 2 ]] || die "--log-file requires a value"
                VPS_INIT_LOG_FILE="$2"
                shift 2
                ;;
            --modules)
                [[ $# -ge 2 ]] || die "--modules requires a comma-separated list"
                _apply_modules_csv "$2"
                shift 2
                ;;
            --skip-system)   MOD_SYSTEM=0; shift ;;
            --skip-security) MOD_SECURITY=0; shift ;;
            --skip-network)  MOD_NETWORK=0; shift ;;
            --skip-tools)    MOD_TOOLS=0; shift ;;
            --skip-docker)   MOD_DOCKER=0; shift ;;

            --timezone)
                [[ $# -ge 2 ]] || die "--timezone requires a value"
                OPT_TIMEZONE="$2"
                shift 2
                ;;
            --hostname)
                [[ $# -ge 2 ]] || die "--hostname requires a value"
                OPT_HOSTNAME="$2"
                shift 2
                ;;
            --swap)
                [[ $# -ge 2 ]] || die "--swap requires a value"
                OPT_SWAP_MODE="$2"
                shift 2
                ;;
            --no-apt-upgrade)
                OPT_APT_UPGRADE=0
                shift
                ;;

            --ssh-port)
                [[ $# -ge 2 ]] || die "--ssh-port requires a value"
                OPT_SSH_PORT="$2"
                shift 2
                ;;
            --finalize-ssh-port) OPT_FINALIZE_SSH_PORT=1; shift ;;
            --allow-existing-user) OPT_ALLOW_EXISTING_USER=1; shift ;;
            --install-root-key) OPT_INSTALL_ROOT_KEY=1; shift ;;
            --disable-password-auth) OPT_DISABLE_PASSWORD_AUTH=1; shift ;;
            --user)
                [[ $# -ge 2 ]] || die "--user requires a value"
                OPT_CREATE_USER="$2"
                shift 2
                ;;
            --ssh-key)
                [[ $# -ge 2 ]] || die "--ssh-key requires a value"
                [[ -n "$2" ]] || die "--ssh-key is empty. Check the public key file."
                if [[ -n "$OPT_SSH_KEYS" ]]; then
                    OPT_SSH_KEYS+=$'\n'"$2"
                else
                    OPT_SSH_KEYS="$2"
                fi
                shift 2
                ;;
            --keep-password-auth)
                OPT_DISABLE_PASSWORD_AUTH=0
                shift
                ;;
            --disable-root-ssh)
                OPT_DISABLE_ROOT_SSH=1
                shift
                ;;
            --ufw-ports)
                [[ $# -ge 2 ]] || die "--ufw-ports requires a value"
                OPT_UFW_PORTS="$2"
                UFW_PORTS_EXPLICIT=1
                shift 2
                ;;
            --no-ufw)
                OPT_ENABLE_UFW=0
                shift
                ;;
            --no-fail2ban)
                OPT_ENABLE_FAIL2BAN=0
                shift
                ;;

            --no-bbr)
                OPT_ENABLE_BBR=0
                shift
                ;;
            --dns)
                [[ $# -ge 2 ]] || die "--dns requires a value"
                OPT_DNS_SERVERS="$2"
                shift 2
                ;;

            --no-shell-config)
                OPT_CONFIGURE_SHELL=0
                shift
                ;;

            --docker-log-size)
                [[ $# -ge 2 ]] || die "--docker-log-size requires a value"
                OPT_DOCKER_LOG_MAX_SIZE="$2"
                shift 2
                ;;
            --docker-log-files)
                [[ $# -ge 2 ]] || die "--docker-log-files requires a value"
                OPT_DOCKER_LOG_MAX_FILE="$2"
                shift 2
                ;;

            -v|--version)
                printf 'vps-init %s\n' "$VPS_INIT_VERSION"
                exit 0
                ;;
            -h|--help)
                print_usage
                exit 0
                ;;
            --)
                shift
                break
                ;;
            *)
                die "Unknown option: $1 (use --help for usage)"
                ;;
        esac
    done
}

validate_all_options() {
    # Fill default SSH port from current sshd config (fallback 22)
    if [[ -z "${OPT_SSH_PORT:-}" ]]; then
        OPT_SSH_PORT="$(detect_current_ssh_port)"
    fi

    if [[ "$MOD_SYSTEM" -eq 1 ]]; then
        validate_timezone "$OPT_TIMEZONE" || die "Invalid timezone: '${OPT_TIMEZONE}'"
        if [[ -n "$OPT_HOSTNAME" ]]; then
            validate_hostname "$OPT_HOSTNAME" || die "Invalid hostname: '${OPT_HOSTNAME}'"
        fi
        OPT_SWAP_MODE="$(normalize_swap_spec "$OPT_SWAP_MODE")" \
            || die "Invalid --swap value: '${OPT_SWAP_MODE}' (use auto, off, 1G, 2G, or MB 128-65536)"
    fi

    if [[ -n "$OPT_CREATE_USER" ]]; then
        validate_username "$OPT_CREATE_USER" || die "Invalid --user: '${OPT_CREATE_USER}'"
        if id "$OPT_CREATE_USER" >/dev/null 2>&1; then
            _sec_check_existing_user "$OPT_CREATE_USER"
        elif [[ "$MOD_SECURITY" -ne 1 ]]; then
            die "--user requires the security module to create a new account."
        elif [[ -z "$OPT_SSH_KEYS" ]]; then
            log_warn "No public key supplied. The new account will have no password. Keep using your current login."
        fi
    fi

    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        validate_port "$OPT_SSH_PORT" || die "Invalid --ssh-port: '${OPT_SSH_PORT}'"
        validate_ssh_options || die "$SSH_OPTION_ERROR"
        _ssh_check_session
        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            validate_ufw_ports_list "$OPT_UFW_PORTS" || die "Invalid --ufw-ports: '${OPT_UFW_PORTS}'"
        fi
    fi

    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        validate_dns_list "$OPT_DNS_SERVERS" || die "Invalid --dns list: '${OPT_DNS_SERVERS}'"
    fi
    if [[ "$MOD_DOCKER" -eq 1 ]]; then
        [[ "$OPT_DOCKER_LOG_MAX_SIZE" =~ ^[1-9][0-9]{0,8}[kKmMgG]?$ ]] \
            || die "--docker-log-size requires a positive size such as 20m."
        [[ "$OPT_DOCKER_LOG_MAX_FILE" =~ ^[1-9][0-9]{0,8}$ ]] \
            || die "--docker-log-files requires a positive integer."
    fi
}

print_final_report() {
    local ip
    ip="$(detect_server_ip)"
    local login_user="${SUDO_USER:-root}"
    if [[ -n "$OPT_SSH_KEYS" ]]; then
        login_user="${OPT_CREATE_USER:-root}"
    fi

    printf '\n%s============================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%s VPS Initialization Complete (%s)%s\n' "$C_BOLD" "$VPS_INIT_VERSION" "$C_RESET"
    printf '%s============================================================%s\n' "$C_GREEN" "$C_RESET"

    local item
    for item in ${VPS_INIT_SUMMARY[@]+"${VPS_INIT_SUMMARY[@]}"}; do
        printf '  %s\n' "$item"
    done

    if [[ -n "${VPS_INIT_BACKUP_DIR:-}" && -d "${VPS_INIT_BACKUP_DIR:-}" ]]; then
        printf '  Backups  : %s\n' "$VPS_INIT_BACKUP_DIR"
    fi
    if [[ "${VPS_INIT_DRY_RUN:-0}" -eq 0 && -f "${VPS_INIT_LOG_FILE:-}" ]]; then
        printf '  Log File : %s\n' "$VPS_INIT_LOG_FILE"
    fi

    if [[ ${#VPS_INIT_WARNINGS[@]} -gt 0 ]]; then
        printf '\n%sWarnings:%s\n' "$C_YELLOW" "$C_RESET"
        local w
        for w in "${VPS_INIT_WARNINGS[@]}"; do
            printf '  - %s\n' "$w"
        done
    fi

    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        printf '\n%sIMPORTANT - Verify SSH in a NEW terminal BEFORE closing this session:%s\n' "$C_CYAN" "$C_RESET"
        printf '  ssh -p %s %s@%s\n' "$OPT_SSH_PORT" "$login_user" "$ip"
    fi
    printf '\n'
}

main() {
    parse_args "$@"
    SSH_PORT_EXPLICIT=0
    if [[ -n "$OPT_SSH_PORT" ]]; then SSH_PORT_EXPLICIT=1; fi
    if [[ "$OPT_FINALIZE_SSH_PORT" == 1 && -z "$OPT_SSH_PORT" ]]; then
        die "Specify the tested --ssh-port explicitly when using --finalize-ssh-port."
    fi
    detect_os
    require_root

    # Ensure TUI title reflects runtime version & SSH port default is populated
    TUI_TITLE="VPS Init (${VPS_INIT_VERSION})"
    if [[ -z "${OPT_SSH_PORT:-}" ]]; then
        OPT_SSH_PORT="$(detect_current_ssh_port)"
    fi

    if [[ "$VPS_INIT_YES" -ne 1 ]]; then
        run_interactive_ui
        if [[ "$MOD_SECURITY" == 1 ]]; then SSH_PORT_EXPLICIT=1; fi
    fi

    validate_all_options

    log_info "Starting VPS Init ${VPS_INIT_VERSION} on ${OS_PRETTY_NAME}..."
    if is_dry_run; then
        log_warn "DRY-RUN mode enabled: no changes will be written to the system."
    fi

    [[ "$MOD_SYSTEM" -eq 1 ]]   && run_module_system
    [[ "$MOD_SECURITY" -eq 1 ]] && run_module_security
    [[ "$MOD_NETWORK" -eq 1 ]]  && run_module_network
    [[ "$MOD_TOOLS" -eq 1 ]]    && run_module_tools
    [[ "$MOD_DOCKER" -eq 1 ]]   && run_module_docker

    print_final_report
}

# Only execute main when run directly (allows sourcing for unit tests)
if [[ "${VPS_INIT_TESTING:-0}" -ne 1 ]]; then
    main "$@"
fi
