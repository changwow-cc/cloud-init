#!/usr/bin/env bash
# VPS Initialization Script (Debian / Ubuntu)
# Modular source entrypoint; bundled into dist/init.sh by scripts/build.sh

set -Eeuo pipefail

# Injected by scripts/build.sh when bundled
VPS_INIT_VERSION="${VPS_INIT_VERSION:-3ebc97c}"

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
    VPS_INIT_BACKUP_DIR="${VPS_INIT_BACKUP_ROOT:-/var/backups/vps-init}/${VPS_INIT_START_TS}"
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
    tmp="$(mktemp)"
    printf '%s\n' "$content" > "$tmp"

    if [[ -f "$target" ]] && cmp -s "$tmp" "$target"; then
        rm -f "$tmp"
        chmod "$mode" "$target"
        log_info "No change needed for ${target}"
        return 0
    fi

    if [[ -e "$target" ]]; then
        backup_file "$target"
    else
        mkdir -p "$(dirname "$target")"
    fi

    mv "$tmp" "$target"
    chmod "$mode" "$target"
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

    local start_marker="# >>> vps-init: ${block_id} >>>"
    local end_marker="# <<< vps-init: ${block_id} <<<"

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
    local port=""
    if [[ -f /etc/ssh/sshd_config ]]; then
        # Check sshd -T if available and running as root
        if command -v sshd >/dev/null 2>&1 && [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
            port="$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2; exit }')"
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
        ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}')"
    fi
    if [[ -z "$ip" ]]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    fi
    printf '%s\n' "${ip:-<YOUR_VPS_IP>}"
}

# ============================================================================
# BUNDLED: src/lib/validate.sh
# ============================================================================
# Input validation & normalization helpers

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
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
    [[ "$tz" =~ ^[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$ ]] || return 1
    if [[ -d /usr/share/zoneinfo ]]; then
        [[ -f "/usr/share/zoneinfo/${tz}" ]] || return 1
    fi
    return 0
}

# Validate a single SSH public key line (supports optional key options prefix)
validate_ssh_pubkey_line() {
    local line="$1"
    # Trim leading/trailing spaces
    line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$line" || "$line" == \#* ]] && return 1

    # Match standard OpenSSH public key type + base64 blob
    if [[ "$line" =~ (^|[[:space:]])(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/]{16,}={0,3}([[:space:]].*)?$ ]]; then
        return 0
    fi
    return 1
}

# Normalize swap spec: auto | off | <MB> | <N>M | <N>G  -> prints auto | off | <MB>
normalize_swap_spec() {
    local raw="${1,,}"
    raw="$(printf '%s' "$raw" | xargs)"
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
    if [[ "$raw" =~ ^([0-9]+)[mM]?$ ]]; then
        local mb="${BASH_REMATCH[1]}"
        (( mb >= 128 && mb <= 65536 )) || return 1
        printf '%s\n' "$mb"
        return 0
    elif [[ "$raw" =~ ^([0-9]+)[gG]$ ]]; then
        local gb="${BASH_REMATCH[1]}"
        local mb=$(( gb * 1024 ))
        (( mb >= 128 && mb <= 65536 )) || return 1
        printf '%s\n' "$mb"
        return 0
    fi
    return 1
}

validate_ip_address() {
    local ip="$1"
    # IPv4 check
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local octets=()
        IFS='.' read -r -a octets <<< "$ip"
        local o
        for o in "${octets[@]}"; do
            (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
        done
        return 0
    fi
    # Basic IPv6 check (contains at least two colons and valid hex/colon chars)
    if [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" == *:*:* ]]; then
        return 0
    fi
    return 1
}

validate_dns_list() {
    local raw="$1"
    [[ -z "$raw" ]] && return 0
    local items=()
    IFS=',' read -r -a items <<< "$raw"
    local item
    for item in "${items[@]}"; do
        item="$(printf '%s' "$item" | xargs)"
        [[ -z "$item" ]] && continue
        validate_ip_address "$item" || return 1
    done
    return 0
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
        "security" "Security (SSH port/keys, sudo user, UFW 80/443, Fail2ban)" "$st_sec" \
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

    # 3. Security options (including SSH port inputbox + UFW 80,443 + Fail2ban)
    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        while true; do
            val="$(_whiptail --inputbox \
                "SSH Port (1-65535).\nUFW firewall and Fail2ban will automatically allow and protect this port:" \
                12 "$TUI_WIDTH" "$OPT_SSH_PORT")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | xargs)"
            if validate_port "$val"; then
                OPT_SSH_PORT="$val"
                break
            fi
            _tui_msgbox "Invalid SSH port: '${val}'. Enter a number between 1 and 65535."
        done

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

        while true; do
            val="$(_whiptail --inputbox \
                "Paste SSH public key (optional, e.g. 'ssh-ed25519 AAAA...').\nLeave empty to use existing authorized_keys.\nAnti-lockout: password login is ONLY disabled if a valid key exists." \
                13 "$TUI_WIDTH" "$OPT_SSH_KEYS")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
            if [[ -z "$val" ]] || validate_ssh_pubkey_line "$val"; then
                OPT_SSH_KEYS="$val"
                break
            fi
            _tui_msgbox "SSH public key format looks invalid.\nExpected ssh-ed25519 / ssh-rsa / ecdsa-sha2-* / sk-* public key."
        done

        local st_ufw="OFF" st_f2b="OFF" st_nopw="OFF" st_noroot="OFF"
        [[ "$OPT_ENABLE_UFW" -eq 1 ]] && st_ufw="ON"
        [[ "$OPT_ENABLE_FAIL2BAN" -eq 1 ]] && st_f2b="ON"
        [[ "$OPT_DISABLE_PASSWORD_AUTH" -eq 1 ]] && st_nopw="ON"
        [[ "$OPT_DISABLE_ROOT_SSH" -eq 1 ]] && st_noroot="ON"

        selection="$(_whiptail --checklist \
            "Security hardening options (Space: toggle):" \
            16 "$TUI_WIDTH" 4 \
            "ufw"         "Enable UFW firewall (auto-allows SSH port ${OPT_SSH_PORT})" "$st_ufw" \
            "fail2ban"    "Install & enable Fail2ban (protects SSH port ${OPT_SSH_PORT})" "$st_f2b" \
            "no_password" "Disable SSH password login (only if valid key confirmed)" "$st_nopw" \
            "no_root_ssh" "Completely disable root SSH login (requires sudo user + key)" "$st_noroot")" \
            || _tui_cancel_abort

        OPT_ENABLE_UFW=0; OPT_ENABLE_FAIL2BAN=0; OPT_DISABLE_PASSWORD_AUTH=0; OPT_DISABLE_ROOT_SSH=0
        [[ "$selection" == *'"ufw"'* ]] && OPT_ENABLE_UFW=1
        [[ "$selection" == *'"fail2ban"'* ]] && OPT_ENABLE_FAIL2BAN=1
        [[ "$selection" == *'"no_password"'* ]] && OPT_DISABLE_PASSWORD_AUTH=1
        [[ "$selection" == *'"no_root_ssh"'* ]] && OPT_DISABLE_ROOT_SSH=1

        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            while true; do
                val="$(_whiptail --inputbox \
                    "Additional UFW ports to allow (comma-separated, e.g. 80,443).\nNote: SSH port ${OPT_SSH_PORT}/tcp is ALWAYS allowed automatically." \
                    12 "$TUI_WIDTH" "$OPT_UFW_PORTS")" || _tui_cancel_abort
                val="$(printf '%s' "$val" | xargs)"
                if validate_ufw_ports_list "$val"; then
                    OPT_UFW_PORTS="$val"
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
    reply="${reply,,}"
    [[ -z "$reply" ]] && reply="$default"
    [[ "$reply" == "y" || "$reply" == "yes" ]]
}

run_text_wizard() {
    log_warn "whiptail not available; falling back to text interactive mode."
    printf '\n=== %s (%s) ===\n' "$TUI_TITLE" "$OS_PRETTY_NAME" >/dev/tty

    _prompt_yn "Run [1] System base (APT, UTC timezone, hostname, Swap)?" "$( [[ "$MOD_SYSTEM" -eq 1 ]] && echo y || echo n )" && MOD_SYSTEM=1 || MOD_SYSTEM=0
    _prompt_yn "Run [2] Security (SSH port/keys, sudo user, UFW 80/443, Fail2ban)?" "$( [[ "$MOD_SECURITY" -eq 1 ]] && echo y || echo n )" && MOD_SECURITY=1 || MOD_SECURITY=0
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
        local usr
        while true; do
            usr="$(_prompt_line "Create non-root sudo user (empty = skip)" "$OPT_CREATE_USER")"
            if [[ -z "$usr" ]] || validate_username "$usr"; then
                OPT_CREATE_USER="$usr"
                break
            fi
            printf 'Invalid username: %s\n' "$usr" >/dev/tty
        done
        local key
        while true; do
            key="$(_prompt_line "SSH public key (empty = keep existing)" "$OPT_SSH_KEYS")"
            if [[ -z "$key" ]] || validate_ssh_pubkey_line "$key"; then
                OPT_SSH_KEYS="$key"
                break
            fi
            printf 'Invalid SSH public key format.\n' >/dev/tty
        done
        _prompt_yn "Enable UFW firewall?" "$( [[ "$OPT_ENABLE_UFW" -eq 1 ]] && echo y || echo n )" && OPT_ENABLE_UFW=1 || OPT_ENABLE_UFW=0
        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            local ports
            while true; do
                ports="$(_prompt_line "Additional UFW ports (SSH ${OPT_SSH_PORT}/tcp auto-allowed)" "$OPT_UFW_PORTS")"
                validate_ufw_ports_list "$ports" && { OPT_UFW_PORTS="$ports"; break; }
                printf 'Invalid port list.\n' >/dev/tty
            done
        fi
        _prompt_yn "Install & enable Fail2ban?" "$( [[ "$OPT_ENABLE_FAIL2BAN" -eq 1 ]] && echo y || echo n )" && OPT_ENABLE_FAIL2BAN=1 || OPT_ENABLE_FAIL2BAN=0
        _prompt_yn "Disable SSH password auth (only if valid key confirmed)?" "$( [[ "$OPT_DISABLE_PASSWORD_AUTH" -eq 1 ]] && echo y || echo n )" && OPT_DISABLE_PASSWORD_AUTH=1 || OPT_DISABLE_PASSWORD_AUTH=0
        _prompt_yn "Completely disable root SSH login?" "$( [[ "$OPT_DISABLE_ROOT_SSH" -eq 1 ]] && echo y || echo n )" && OPT_DISABLE_ROOT_SSH=1 || OPT_DISABLE_ROOT_SSH=0
    fi

    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        local dns
        while true; do
            dns="$(_prompt_line "Custom DNS servers (comma-separated, empty = keep default)" "$OPT_DNS_SERVERS")"
            validate_dns_list "$dns" && { OPT_DNS_SERVERS="$dns"; break; }
            printf 'Invalid DNS IP list.\n' >/dev/tty
        done
    fi

    printf '\n%s\n\n' "$(format_plan_summary)" >/dev/tty
    _prompt_yn "Proceed with initialization?" "y" || _tui_cancel_abort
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
        out+="\n  Auth      : DisablePass=$( [[ "$OPT_DISABLE_PASSWORD_AUTH" -eq 1 ]] && echo yes-if-key || echo no ), DisableRoot=$( [[ "$OPT_DISABLE_ROOT_SSH" -eq 1 ]] && echo yes-if-user+key || echo no )"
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

    if [[ -f /swapfile ]]; then
        log_info "/swapfile already exists; activating if needed."
        if ! is_dry_run; then
            chmod 0600 /swapfile
            swapon /swapfile 2>/dev/null || true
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
    local created=0

    # On btrfs, fallocate swapfiles need NOCOW; dd is safest across virtualized filesystems
    if [[ "$fstype" != "btrfs" ]] && command -v fallocate >/dev/null 2>&1; then
        if fallocate -l "${size_mb}M" /swapfile 2>/dev/null; then
            created=1
        fi
    fi

    if [[ "$created" -eq 0 ]]; then
        dd if=/dev/zero of=/swapfile bs=1M count="$size_mb" status=none
    fi

    chmod 0600 /swapfile
    if ! mkswap /swapfile >/dev/null; then
        rm -f /swapfile
        log_warn "mkswap failed on /swapfile (container/VZ environment may restrict swap); skipping."
        add_summary "Swap     : unsupported in this environment"
        return 0
    fi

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
# - UFW firewall enabled by default (auto-allows chosen SSH port + default 80,443)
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

_sec_user_has_valid_key() {
    local user="$1"
    local home
    home="$(_sec_get_home_dir "$user")"
    local auth_file="${home}/.ssh/authorized_keys"

    if [[ -r "$auth_file" ]]; then
        local line
        while IFS= read -r line || [[ -n "$line" ]]; do
            if validate_ssh_pubkey_line "$line"; then
                return 0
            fi
        done < "$auth_file"
    fi

    # In dry-run mode, if user passed a valid key that would be written to this user, count it
    if is_dry_run && [[ -n "${OPT_SSH_KEYS:-}" ]]; then
        local kline
        while IFS= read -r kline || [[ -n "$kline" ]]; do
            if validate_ssh_pubkey_line "$kline"; then
                return 0
            fi
        done <<< "$OPT_SSH_KEYS"
    fi

    return 1
}

_sec_create_sudo_user() {
    local user="${OPT_CREATE_USER:-}"
    [[ -z "$user" ]] && return 0

    validate_username "$user" || die "Invalid username: ${user}"
    apt_install sudo

    if id "$user" >/dev/null 2>&1; then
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

    mkdir -p "$ssh_dir"
    chmod 0700 "$ssh_dir"
    touch "$auth_file"
    chmod 0600 "$auth_file"

    local added=0
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if ! validate_ssh_pubkey_line "$line"; then
            log_warn "Skipping invalid SSH public key line."
            continue
        fi
        if ! grep -Fqx "$line" "$auth_file"; then
            backup_file "$auth_file"
            printf '%s\n' "$line" >> "$auth_file"
            added=$(( added + 1 ))
        fi
    done <<< "$keys_raw"

    chown -R "${user}:${user}" "$ssh_dir"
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

    # Install for root as well unless root SSH is explicitly disabled with a valid sudo user
    if [[ "${OPT_DISABLE_ROOT_SSH:-0}" -ne 1 || -z "${OPT_CREATE_USER:-}" ]]; then
        _sec_install_keys_for_user "root" "$OPT_SSH_KEYS"
    fi
}

_sec_find_sshd_bin() {
    if command -v sshd >/dev/null 2>&1; then
        command -v sshd
    elif [[ -x /usr/sbin/sshd ]]; then
        printf '/usr/sbin/sshd\n'
    elif [[ -x /sbin/sshd ]]; then
        printf '/sbin/sshd\n'
    fi
}

_sec_sshd_supports_kbd_interactive() {
    # OpenSSH 8.7+ replaced ChallengeResponseAuthentication with KbdInteractiveAuthentication
    local sshd_bin
    sshd_bin="$(_sec_find_sshd_bin)"
    if [[ -n "$sshd_bin" ]]; then
        if "$sshd_bin" -T 2>/dev/null | grep -qi '^kbdinteractiveauthentication '; then
            return 0
        fi
    fi
    return 1
}

_sec_ensure_sshd_include() {
    local main_cfg="/etc/ssh/sshd_config"
    [[ -f "$main_cfg" ]] || return 0

    if grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$main_cfg"; then
        return 0
    fi

    if is_dry_run; then
        log_info "[dry-run] Prepend 'Include /etc/ssh/sshd_config.d/*.conf' to ${main_cfg}"
        return 0
    fi

    backup_file "$main_cfg"
    local tmp
    tmp="$(mktemp)"
    {
        printf 'Include /etc/ssh/sshd_config.d/*.conf\n'
        cat "$main_cfg"
    } > "$tmp"
    mv "$tmp" "$main_cfg"
    chmod 0644 "$main_cfg"
    log_ok "Enabled /etc/ssh/sshd_config.d/*.conf include in ${main_cfg}."
}

_sec_configure_ssh_socket_if_needed() {
    local port="$1"
    has_systemd || return 0

    local socket_active=0
    if systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
        socket_active=1
    fi
    [[ "$socket_active" -eq 1 ]] || return 0

    log_info "Detected systemd ssh.socket activation; configuring override for port ${port}..."
    local override_file="/etc/systemd/system/ssh.socket.d/override.conf"
    local override_content
    override_content="[Socket]
ListenStream=
ListenStream=${port}"

    write_managed_file "$override_file" 0644 "$override_content"
    run_cmd systemctl daemon-reload
    run_cmd systemctl restart ssh.socket
    log_ok "Updated ssh.socket to listen on port ${port}."
}

_sec_configure_sshd() {
    local sshd_bin
    sshd_bin="$(_sec_find_sshd_bin)"
    if ! is_dry_run && [[ -z "$sshd_bin" && ! -f /etc/ssh/sshd_config ]]; then
        log_warn "OpenSSH server not found; skipping SSH hardening."
        return 0
    fi

    local port="${OPT_SSH_PORT:-22}"
    validate_port "$port" || die "Invalid SSH port: ${port}"

    local has_user_key=0
    local has_root_key=0
    if [[ -n "${OPT_CREATE_USER:-}" ]] && _sec_user_has_valid_key "$OPT_CREATE_USER"; then
        has_user_key=1
    fi
    if _sec_user_has_valid_key "root"; then
        has_root_key=1
    fi

    # Anti-lockout check 1: PermitRootLogin
    local permit_root="prohibit-password"
    if [[ "${OPT_DISABLE_ROOT_SSH:-0}" -eq 1 ]]; then
        if [[ -n "${OPT_CREATE_USER:-}" && "$has_user_key" -eq 1 ]]; then
            permit_root="no"
        else
            log_warn "Anti-lockout: refusing to disable root SSH (requires sudo user with valid SSH key). Keeping PermitRootLogin prohibit-password."
            permit_root="prohibit-password"
        fi
    fi

    # Anti-lockout check 2: PasswordAuthentication
    local password_auth="yes"
    if [[ "${OPT_DISABLE_PASSWORD_AUTH:-1}" -eq 1 ]]; then
        local can_login_with_key=0
        if [[ "$has_user_key" -eq 1 ]]; then
            can_login_with_key=1
        elif [[ "$permit_root" != "no" && "$has_root_key" -eq 1 ]]; then
            can_login_with_key=1
        fi

        if [[ "$can_login_with_key" -eq 1 ]]; then
            password_auth="no"
        else
            log_warn "Anti-lockout: NO valid SSH public key confirmed for login user(s). Keeping PasswordAuthentication yes!"
            password_auth="yes"
        fi
    fi

    # If PermitRootLogin is prohibit-password while password_auth had to stay yes and root has no key,
    # allow root password login if no non-root sudo user exists, preventing lockout on fresh root-only VPS
    if [[ "$password_auth" == "yes" && "$has_root_key" -eq 0 && -z "${OPT_CREATE_USER:-}" ]]; then
        permit_root="yes"
        log_warn "Anti-lockout: fresh root-only VPS without SSH key; keeping PermitRootLogin yes until a key is added."
    fi

    _sec_ensure_sshd_include

    local kbd_directive="ChallengeResponseAuthentication"
    if _sec_sshd_supports_kbd_interactive; then
        kbd_directive="KbdInteractiveAuthentication"
    fi

    # 00- prefix ensures first-match-wins overrides vendor cloud-init drop-ins (e.g. 50-cloud-init.conf)
    local dropin="/etc/ssh/sshd_config.d/00-vps-init.conf"
    local cfg_content
    cfg_content="# Managed by vps-init (${VPS_INIT_VERSION})
Port ${port}
PubkeyAuthentication yes
PasswordAuthentication ${password_auth}
${kbd_directive} ${password_auth}
PermitRootLogin ${permit_root}
MaxAuthTries 4
ClientAliveInterval 300
ClientAliveCountMax 2
X11Forwarding no"

    local had_prev=0
    local prev_tmp=""
    if ! is_dry_run && [[ -f "$dropin" ]]; then
        had_prev=1
        prev_tmp="$(mktemp)"
        cp -a "$dropin" "$prev_tmp"
    fi

    write_managed_file "$dropin" 0644 "$cfg_content"

    if ! is_dry_run; then
        # Ensure privilege separation directory exists before sshd -t
        mkdir -p /run/sshd
        if [[ -n "$sshd_bin" ]] && ! "$sshd_bin" -t 2>/dev/null; then
            log_error "sshd -t configuration test FAILED! Rolling back ${dropin}..."
            if [[ "$had_prev" -eq 1 && -f "$prev_tmp" ]]; then
                mv "$prev_tmp" "$dropin"
            else
                rm -f "$dropin"
            fi
            die "Aborted SSH reconfiguration to protect active access."
        fi
        [[ -n "$prev_tmp" ]] && rm -f "$prev_tmp"
    else
        log_info "[dry-run] Validate with sshd -t"
    fi

    _sec_configure_ssh_socket_if_needed "$port"

    # Restart/reload SSH daemon
    if has_systemd; then
        if systemctl list-unit-files ssh.service >/dev/null 2>&1; then
            run_cmd systemctl reload-or-restart ssh.service
        elif systemctl list-unit-files sshd.service >/dev/null 2>&1; then
            run_cmd systemctl reload-or-restart sshd.service
        fi
    elif command -v service >/dev/null 2>&1; then
        run_cmd service ssh restart || run_cmd service sshd restart || true
    fi

    log_ok "OpenSSH configured (Port=${port}, PasswordAuth=${password_auth}, PermitRootLogin=${permit_root})."
    add_summary "SSH      : Port ${port} | PasswordAuth=${password_auth} | PermitRootLogin=${permit_root}"
}

_sec_configure_ufw() {
    if [[ "${OPT_ENABLE_UFW:-1}" -ne 1 ]]; then
        log_info "UFW firewall disabled (--no-ufw)."
        add_summary "UFW      : disabled"
        return 0
    fi

    apt_install ufw

    local ssh_port="${OPT_SSH_PORT:-22}"
    validate_port "$ssh_port" || die "Invalid SSH port for UFW: ${ssh_port}"

    log_info "Configuring UFW rules (SSH ${ssh_port}/tcp + extra ports: ${OPT_UFW_PORTS:-none})..."

    run_cmd ufw default deny incoming
    run_cmd ufw default allow outgoing

    # Always allow chosen SSH port FIRST before enabling UFW
    run_cmd ufw allow "${ssh_port}/tcp" comment "SSH (vps-init)"

    local allowed_list=("${ssh_port}/tcp")
    if [[ -n "${OPT_UFW_PORTS:-}" ]]; then
        local ufw_items=()
        IFS=',' read -r -a ufw_items <<< "$OPT_UFW_PORTS"
        local item spec
        for item in "${ufw_items[@]}"; do
            item="$(printf '%s' "$item" | xargs)"
            [[ -z "$item" ]] && continue
            validate_ufw_port_spec "$item" || die "Invalid UFW port spec: ${item}"
            if [[ "$item" =~ ^[0-9]+$ ]]; then
                spec="${item}/tcp"
            else
                spec="$item"
            fi
            run_cmd ufw allow "$spec" comment "vps-init"
            allowed_list+=("$spec")
        done
    fi

    run_cmd ufw --force enable
    log_ok "UFW enabled. Allowed incoming: ${allowed_list[*]}"
    add_summary "UFW      : enabled (allowed: ${allowed_list[*]})"
}

_sec_configure_fail2ban() {
    if [[ "${OPT_ENABLE_FAIL2BAN:-1}" -ne 1 ]]; then
        log_info "Fail2ban disabled (--no-fail2ban)."
        add_summary "Fail2ban : disabled"
        return 0
    fi

    apt_install fail2ban
    if has_systemd; then
        # Required on Debian 12+ / Ubuntu 24.04 where /var/log/auth.log is absent by default
        apt_install python3-systemd || log_warn "Could not install python3-systemd; Fail2ban will fall back if needed."
    fi

    local ssh_port="${OPT_SSH_PORT:-22}"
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
    _sec_create_sudo_user
    _sec_configure_ssh_keys
    _sec_configure_sshd
    _sec_configure_ufw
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
    local owner="${user}:${user}"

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
    ensure_managed_block "${home}/.vimrc" "vim" "$vim_block" "$owner"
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

_docker_configure_daemon() {
    local max_size="${OPT_DOCKER_LOG_MAX_SIZE:-20m}"
    local max_file="${OPT_DOCKER_LOG_MAX_FILE:-3}"
    local daemon_file="/etc/docker/daemon.json"

    apt_install jq

    if is_dry_run; then
        log_info "[dry-run] Merge log-driver=json-file (max-size=${max_size}, max-file=${max_file}) into ${daemon_file}"
        return 0
    fi

    mkdir -p /etc/docker
    local base_json="{}"
    if [[ -s "$daemon_file" ]]; then
        if jq empty "$daemon_file" >/dev/null 2>&1; then
            base_json="$(cat "$daemon_file")"
        else
            log_warn "Existing ${daemon_file} is not valid JSON; backing up and replacing."
            backup_file "$daemon_file"
            base_json="{}"
        fi
    fi

    local merged_json
    merged_json="$(printf '%s\n' "$base_json" | jq \
        --arg ms "$max_size" \
        --arg mf "$max_file" \
        '. + {"log-driver": "json-file", "log-opts": ((.["log-opts"] // {}) + {"max-size": $ms, "max-file": $mf})}')"

    local changed=0
    local tmp
    tmp="$(mktemp)"
    printf '%s\n' "$merged_json" > "$tmp"
    if [[ ! -f "$daemon_file" ]] || ! cmp -s "$tmp" "$daemon_file"; then
        backup_file "$daemon_file"
        mv "$tmp" "$daemon_file"
        chmod 0644 "$daemon_file"
        changed=1
        log_ok "Configured Docker log rotation in ${daemon_file} (${max_size} x ${max_file})."
    else
        rm -f "$tmp"
        log_info "Docker daemon.json already configured."
    fi

    if has_systemd; then
        run_cmd systemctl enable docker
        if [[ "$changed" -eq 1 ]] || ! systemctl is-active --quiet docker 2>/dev/null; then
            run_cmd systemctl restart docker
        fi
    fi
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
        compose_ver="$(docker compose version --short 2>/dev/null || echo installed)"
        add_summary "Docker   : ${ver} | Compose ${compose_ver} | logs ${OPT_DOCKER_LOG_MAX_SIZE}x${OPT_DOCKER_LOG_MAX_FILE}"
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
OPT_SSH_PORT="${VPS_INIT_SSH_PORT:-}"
OPT_SSH_KEYS="${VPS_INIT_SSH_KEY:-}"
OPT_DISABLE_PASSWORD_AUTH="${VPS_INIT_DISABLE_PASSWORD_AUTH:-1}"
OPT_DISABLE_ROOT_SSH="${VPS_INIT_DISABLE_ROOT_SSH:-0}"
OPT_ENABLE_UFW="${VPS_INIT_ENABLE_UFW:-1}"
OPT_UFW_PORTS="${VPS_INIT_UFW_PORTS:-80,443}"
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
      --ssh-port PORT        SSH listen port (auto-allowed in UFW & synced to Fail2ban)
      --user NAME            Create non-root user with passwordless sudo
      --ssh-key KEY          SSH public key string (repeatable)
      --keep-password-auth   Do not disable SSH password authentication
      --disable-root-ssh     Set PermitRootLogin no (requires --user and valid SSH key)
      --ufw-ports LIST       Extra UFW ports besides SSH (default: 80,443; empty for SSH only)
      --no-ufw               Disable UFW firewall setup
      --no-fail2ban          Disable Fail2ban installation & setup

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
        item="$(printf '%s' "${item,,}" | xargs)"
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
            --user)
                [[ $# -ge 2 ]] || die "--user requires a value"
                OPT_CREATE_USER="$2"
                shift 2
                ;;
            --ssh-key)
                [[ $# -ge 2 ]] || die "--ssh-key requires a value"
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

    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        validate_port "$OPT_SSH_PORT" || die "Invalid --ssh-port: '${OPT_SSH_PORT}'"
        if [[ -n "$OPT_CREATE_USER" ]]; then
            validate_username "$OPT_CREATE_USER" || die "Invalid --user: '${OPT_CREATE_USER}'"
        fi
        if [[ -n "$OPT_SSH_KEYS" ]]; then
            local line has_any_valid=0
            while IFS= read -r line || [[ -n "$line" ]]; do
                line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
                [[ -z "$line" || "$line" == \#* ]] && continue
                validate_ssh_pubkey_line "$line" || die "Invalid SSH public key provided."
                has_any_valid=1
            done <<< "$OPT_SSH_KEYS"
            [[ "$has_any_valid" -eq 1 ]] || die "No valid SSH public key found in --ssh-key."
        fi
        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            validate_ufw_ports_list "$OPT_UFW_PORTS" || die "Invalid --ufw-ports: '${OPT_UFW_PORTS}'"
        fi
    fi

    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        validate_dns_list "$OPT_DNS_SERVERS" || die "Invalid --dns list: '${OPT_DNS_SERVERS}'"
    fi
}

print_final_report() {
    local ip
    ip="$(detect_server_ip)"
    local login_user="${OPT_CREATE_USER:-root}"

    printf '\n%s============================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%s VPS Initialization Complete (%s)%s\n' "$C_BOLD" "$VPS_INIT_VERSION" "$C_RESET"
    printf '%s============================================================%s\n' "$C_GREEN" "$C_RESET"

    local item
    for item in "${VPS_INIT_SUMMARY[@]}"; do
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
    detect_os
    require_root

    # Ensure TUI title reflects runtime version & SSH port default is populated
    TUI_TITLE="VPS Init (${VPS_INIT_VERSION})"
    if [[ -z "${OPT_SSH_PORT:-}" ]]; then
        OPT_SSH_PORT="$(detect_current_ssh_port)"
    fi

    if [[ "$VPS_INIT_YES" -ne 1 ]]; then
        run_interactive_ui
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
